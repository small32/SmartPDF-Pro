use std::collections::HashSet;

use mupdf::Error;
use mupdf::pdf::{PageSelection, PdfDocument, PdfObject};

pub(super) fn delete_pages(doc: &mut PdfDocument, pages: Vec<usize>) -> Result<(), Error> {
    let removed = pages
        .iter()
        .map(|&page| doc.find_page(page as i32)?.as_indirect())
        .collect::<Result<HashSet<_>, _>>()?;
    let (mut deleted, kept) = page_annotation_ids(doc, &removed)?;
    prune_deleted_widgets(doc, &removed, &kept, &mut deleted)?;
    doc.delete_pages(PageSelection::Pages(pages))?;
    unlink_annotations(doc, &deleted)?;

    // Destinations, form fields and tags can reference a page outside the page tree.
    // Unlink those objects so PDF garbage collection can discard the deleted page.
    let mut pending = vec![doc.trailer()?];
    let mut visited = HashSet::new();
    while let Some(mut object) = pending.pop() {
        let xref = object.as_indirect()?;
        if xref > 0 && !visited.insert(xref) {
            continue;
        }
        if object.is_dict()? {
            for index in (0..object.dict_len()? as i32).rev() {
                let (Some(key), Some(value)) =
                    (object.get_dict_key(index)?, object.get_dict_val(index)?)
                else {
                    continue;
                };
                // 损坏 PDF 可能存在非 Name 的字典键：跳过该键而非中止整个删页操作。
                let Ok(name) = key.as_name() else {
                    continue;
                };
                let has_removed_destination = match name.as_slice() {
                    b"Dest" => destination_removed(&value, &removed)?,
                    b"A" if is_go_to(&value)? => match value.get_dict("D")? {
                        Some(dest) => destination_removed(&dest, &removed)?,
                        None => false,
                    },
                    b"D" if is_go_to(&object)? => destination_removed(&value, &removed)?,
                    _ => false,
                };
                if removed_reference(&value, &removed)? || has_removed_destination {
                    object.dict_delete(key)?;
                } else {
                    pending.push(value);
                }
            }
        } else if object.is_array()? {
            for index in 0..object.len()? as i32 {
                if let Some(value) = object.get_array(index)? {
                    if removed_reference(&value, &removed)? {
                        // Retain the indexes of unrelated entries in fixed-layout arrays.
                        object.array_put(index, PdfObject::new_null())?;
                    } else {
                        pending.push(value);
                    }
                }
            }
        }
    }
    Ok(())
}

// Widget 的 /P 可省略，优先按各页 Annots 判定归属。
fn page_annotation_ids(
    doc: &PdfDocument,
    removed: &HashSet<i32>,
) -> Result<(HashSet<i32>, HashSet<i32>), Error> {
    let mut deleted = HashSet::new();
    let mut kept = HashSet::new();
    for index in 0..doc.page_count()? {
        let page = doc.find_page(index)?;
        let Some(annots) = page.get_dict("Annots")? else {
            continue;
        };
        if !annots.is_array()? {
            continue;
        }
        let ids = if removed_reference(&page, removed)? {
            &mut deleted
        } else {
            &mut kept
        };
        for annot in annots.array_iter()? {
            let id = annot?.as_indirect()?;
            if id > 0 {
                ids.insert(id);
            }
        }
    }
    deleted.retain(|id| !kept.contains(id));
    Ok((deleted, kept))
}

// 仍被回复引用的批注不会被垃圾回收。保留回复正文，解除失效的关联。
pub(crate) fn unlink_annotations(doc: &PdfDocument, deleted: &HashSet<i32>) -> Result<(), Error> {
    if deleted.is_empty() {
        return Ok(());
    }
    for page in 0..doc.page_count()? {
        let Some(mut annots) = doc.find_page(page)?.get_dict("Annots")? else {
            continue;
        };
        if !annots.is_array()? {
            continue;
        }
        for i in (0..annots.len()? as i32).rev() {
            let Some(mut annotation) = annots.get_array(i)? else {
                continue;
            };
            if !annotation.is_dict()? {
                continue;
            }
            if removed_reference(&annotation, deleted)? {
                // 同一个间接对象仍在另一页上使用时，不要悄悄删除另一页的批注。
                return Err(super::invalid("多个页面共享同一批注，无法单独删除"));
            }
            for key in ["IRT", "Popup", "Parent"] {
                if let Some(target) = annotation.get_dict(key)?
                    && removed_reference(&target, deleted)?
                {
                    if key == "Parent"
                        && super::name_is(annotation.get_dict("Subtype")?.as_ref(), b"Popup")?
                    {
                        annots.array_delete(i)?;
                        break;
                    }
                    annotation.dict_delete(key)?;
                    if key == "IRT" {
                        annotation.dict_delete("RT")?;
                    }
                }
            }
        }
    }
    Ok(())
}

fn prune_deleted_widgets(
    doc: &PdfDocument,
    removed: &HashSet<i32>,
    kept: &HashSet<i32>,
    deleted: &mut HashSet<i32>,
) -> Result<(), Error> {
    let Some(form) = doc.catalog()?.get_dict("AcroForm")? else {
        return Ok(());
    };
    let Some(mut fields) = form.get_dict("Fields")? else {
        return Ok(());
    };
    prune_fields(&mut fields, removed, kept, deleted, 0)?;
    if let Some(mut order) = form.get_dict("CO")? {
        for index in (0..order.len()? as i32).rev() {
            if let Some(field) = order.get_array(index)?
                && removed_reference(&field, deleted)?
            {
                order.array_delete(index)?;
            }
        }
    }
    Ok(())
}

// 仅移除本次删除导致的空父节点，保留共享字段和原有的无界面字段。
fn prune_fields(
    fields: &mut PdfObject,
    removed: &HashSet<i32>,
    kept: &HashSet<i32>,
    deleted: &mut HashSet<i32>,
    depth: usize,
) -> Result<(), Error> {
    if depth > 128 {
        return Err(super::invalid("PDF 表单层级过深或存在循环"));
    }
    for index in (0..fields.len()? as i32).rev() {
        let Some(field) = fields.get_array(index)? else {
            continue;
        };
        let id = field.as_indirect()?;
        let drop_field = if let Some(mut kids) = field.get_dict("Kids")?
            && kids.len()? > 0
        {
            prune_fields(&mut kids, removed, kept, deleted, depth + 1)?;
            kids.len()? == 0
        } else {
            !kept.contains(&id)
                && (deleted.contains(&id)
                    || (super::name_is(field.get_dict("Subtype")?.as_ref(), b"Widget")?
                        && match field.get_dict("P")? {
                            Some(page) => removed_reference(&page, removed)?,
                            None => false,
                        }))
        };
        if drop_field {
            fields.array_delete(index)?;
            if id > 0 {
                deleted.insert(id);
            }
        }
    }
    Ok(())
}

fn removed_reference(object: &PdfObject, removed: &HashSet<i32>) -> Result<bool, Error> {
    let xref = object.as_indirect()?;
    Ok(xref > 0 && removed.contains(&xref))
}

/// 判断 GoTo 目标是否引用了被删除的页。
/// 仅处理数组形式目标（[page_ref ...]）；名字字符串形式目标（命名目标）
/// 无需在此清理：该名字若在 catalog /Dests 中有定义，上方数组分支已把
/// 被删页引用置 null（点击解析为 no-op）；若名字无定义，删页前它本就
/// 不可解析，不清理无害。
fn destination_removed(destination: &PdfObject, removed: &HashSet<i32>) -> Result<bool, Error> {
    if let Some(target) = destination.get_array(0)? {
        return removed_reference(&target, removed);
    }
    Ok(false)
}

fn is_go_to(action: &PdfObject) -> Result<bool, Error> {
    if let Some(kind) = action.get_dict("S")? {
        return Ok(kind.is_name()? && kind.as_name()?.as_slice() == b"GoTo");
    }
    Ok(false)
}

#[cfg(test)]
mod tests {
    use mupdf::{Buffer, Size};

    use super::*;
    use crate::{annotations::PdfEditor, page_edit::PageEdit};

    #[test]
    fn reply_does_not_retain_deleted_note_or_page() {
        use crate::annotations::AnnotationCommand;
        let mut pdf = PdfDocument::new();
        for _ in 0..2 {
            pdf.new_page(Size::new(200., 300.)).unwrap();
        }
        let mut original = None;
        for (i, text) in ["private-83271", "reply-83271"].iter().enumerate() {
            let mut note = pdf
                .new_object_from_str(&format!(
                    "<< /Type /Annot /Subtype /Text /Contents ({text}) /Rect [10 10 30 30] >>"
                ))
                .unwrap();
            if let Some(parent) = original.take() {
                note.dict_put("IRT", parent).unwrap();
            }
            let note = pdf.add_object(&note).unwrap();
            let mut annots = pdf.new_array().unwrap();
            annots.array_push(note.clone()).unwrap();
            pdf.find_page(i as i32)
                .unwrap()
                .dict_put("Annots", annots)
                .unwrap();
            original = Some(note);
        }
        let mut bytes = Vec::new();
        pdf.write_to(&mut bytes).unwrap();
        for whole_page in [false, true] {
            let mut editor = PdfEditor::open(&bytes).unwrap();
            if whole_page {
                editor
                    .apply_page_edit(PageEdit::Delete { pages: vec![0] })
                    .unwrap();
            } else {
                let id = editor.state().items[0].id;
                editor.apply(AnnotationCommand::Delete { id }).unwrap();
            }
            let saved = editor.snapshot().unwrap();
            assert!(
                !saved
                    .windows(b"private-83271".len())
                    .any(|w| w == b"private-83271")
            );
            let reopened = PdfEditor::open(&saved).unwrap();
            assert_eq!(reopened.state().items[0].text, "reply-83271");
            editor.apply(AnnotationCommand::Undo).unwrap();
            assert_eq!(editor.state().items.len(), 2);
        }
    }

    #[test]
    fn deletion_prunes_private_fields_and_keeps_shared_widgets() {
        let mut doc = PdfDocument::new();
        for _ in 0..2 {
            doc.new_page(Size::new(100., 100.)).unwrap();
        }
        let mut fields = doc.new_array().unwrap();
        let mut order = doc.new_array().unwrap();
        let mut annots = [doc.new_array().unwrap(), doc.new_array().unwrap()];
        for (name, count) in [("private", 1), ("shared", 2)] {
            let raw = doc
                .new_object_from_str(&format!("<< /FT /Tx /T ({name}) /V ({name}-value) >>"))
                .unwrap();
            let mut parent = doc.add_object(&raw).unwrap();
            let mut kids = doc.new_array().unwrap();
            for page in annots.iter_mut().take(count) {
                let mut widget = doc
                    .new_object_from_str("<< /Subtype /Widget /Rect [0 0 10 10] >>")
                    .unwrap();
                widget.dict_put("Parent", parent.clone()).unwrap();
                let widget = doc.add_object(&widget).unwrap();
                kids.array_push(widget.clone()).unwrap();
                page.array_push(widget).unwrap();
            }
            parent.dict_put("Kids", kids).unwrap();
            fields.array_push(parent.clone()).unwrap();
            order.array_push(parent).unwrap();
        }
        for (i, array) in annots.into_iter().enumerate() {
            doc.find_page(i as i32)
                .unwrap()
                .dict_put("Annots", array)
                .unwrap();
        }
        let mut form = doc.new_dict().unwrap();
        form.dict_put("Fields", fields).unwrap();
        form.dict_put("CO", order).unwrap();
        doc.catalog().unwrap().dict_put("AcroForm", form).unwrap();
        delete_pages(&mut doc, vec![0]).unwrap();
        // MuPDF deep-copies direct arrays, so inspect the document's actual form.
        let form = doc
            .catalog()
            .unwrap()
            .get_dict("AcroForm")
            .unwrap()
            .unwrap();
        let fields = form.get_dict("Fields").unwrap().unwrap();
        let order = form.get_dict("CO").unwrap().unwrap();
        assert_eq!(fields.len().unwrap(), 1);
        assert_eq!(order.len().unwrap(), 1);
        let parent = fields.get_array(0).unwrap().unwrap();
        assert_eq!(parent.get_dict("Kids").unwrap().unwrap().len().unwrap(), 1);
        assert_eq!(
            parent.get_dict("V").unwrap().unwrap().as_string().unwrap(),
            "shared-value"
        );
    }

    #[test]
    fn deleting_destination_removes_its_contents_from_the_exported_pdf() {
        let mut source = PdfDocument::new();
        for _ in 0..3 {
            source.new_page(Size::new(200.0, 300.0)).unwrap();
        }
        let mut removed = source.find_page(1).unwrap();
        let kept = source.find_page(2).unwrap();
        let kept_xref = kept.as_indirect().unwrap();
        let content = b"0.2 0.4 0.8 rg 30 40 50 60 re f";
        let stream = source
            .add_stream(&Buffer::from_bytes(content).unwrap(), None, false)
            .unwrap();
        let stream_xref = stream.as_indirect().unwrap();
        removed.dict_put("Contents", stream).unwrap();

        let mut links = source.new_array().unwrap();
        for target in [removed.clone(), kept] {
            let mut link = source
                .new_object_from_str("<< /Type /Annot /Subtype /Link /Rect [10 10 90 30] >>")
                .unwrap();
            let mut dest = source.new_array().unwrap();
            dest.array_push(target).unwrap();
            dest.array_push(source.new_name("Fit").unwrap()).unwrap();
            link.dict_put("Dest", dest).unwrap();
            links.array_push(source.add_object(&link).unwrap()).unwrap();
        }
        source
            .find_page(0)
            .unwrap()
            .dict_put("Annots", links)
            .unwrap();

        // An independent reference from the catalog should also be cleared.
        let mut named_dest = source.new_array().unwrap();
        named_dest.array_push(removed).unwrap();
        named_dest
            .array_push(source.new_name("Fit").unwrap())
            .unwrap();
        let mut destinations = source.new_dict().unwrap();
        destinations.dict_put("Removed", named_dest).unwrap();
        source
            .catalog()
            .unwrap()
            .dict_put("Dests", destinations)
            .unwrap();

        let mut original = Vec::new();
        source.write_to(&mut original).unwrap();
        let mut editor = PdfEditor::open(&original).unwrap();
        editor
            .apply_page_edit(PageEdit::Delete { pages: vec![1] })
            .unwrap();
        let exported = PdfDocument::from_bytes(&editor.snapshot().unwrap()).unwrap();
        assert_eq!(exported.page_count().unwrap(), 2);
        let annotations = exported
            .find_page(0)
            .unwrap()
            .get_dict("Annots")
            .unwrap()
            .unwrap();
        let deleted_link = annotations.get_array(0).unwrap().unwrap();
        assert!(deleted_link.get_dict("Dest").unwrap().is_none());
        let preserved_link = annotations.get_array(1).unwrap().unwrap();
        let destination = preserved_link.get_dict("Dest").unwrap().unwrap();
        assert_eq!(
            destination
                .get_array(0)
                .unwrap()
                .unwrap()
                .as_indirect()
                .unwrap(),
            kept_xref
        );
        assert!(exported.xref_raw_stream(stream_xref).is_err());
        let named = exported
            .catalog()
            .unwrap()
            .get_dict("Dests")
            .unwrap()
            .unwrap();
        let missing = named.get_dict("Removed").unwrap().unwrap();
        if let Some(target) = missing.get_array(0).unwrap() {
            assert!(target.is_null().unwrap());
        }
    }
}
