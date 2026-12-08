use std::collections::HashSet;

use mupdf::Error;
use mupdf::pdf::{PageSelection, PdfDocument, PdfObject};

pub(super) fn delete_pages(doc: &mut PdfDocument, pages: Vec<usize>) -> Result<(), Error> {
    let removed = pages
        .iter()
        .map(|&page| doc.find_page(page as i32)?.as_indirect())
        .collect::<Result<HashSet<_>, _>>()?;
    doc.delete_pages(PageSelection::Pages(pages))?;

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
