use std::collections::{HashMap, HashSet};

use mupdf::pdf::{
    AnnotationFlags, PdfDestination, PdfDocument, PdfGraftMap, PdfObject, Permission,
};
use mupdf::{Error, Rect};

mod delete;
pub(crate) use delete::unlink_annotations;

#[derive(Debug, Clone)]
pub enum PageEdit {
    Rotate { pages: Vec<usize>, clockwise: bool },
    Crop { page: usize, rect: [f32; 4] },
    Reorder { order: Vec<usize> },
    Delete { pages: Vec<usize> },
    Merge { pdf: Vec<u8>, at: usize },
}

pub fn apply_page_edit(doc: &mut PdfDocument, operation: PageEdit) -> Result<(), String> {
    edit_pages(doc, operation).map_err(|error| error.to_string())
}

pub fn extract_pages(doc: &PdfDocument, pages: &[usize]) -> Result<Vec<u8>, String> {
    extract(doc, pages).map_err(|error| error.to_string())
}

fn edit_pages(doc: &mut PdfDocument, operation: PageEdit) -> Result<(), Error> {
    let count = doc.page_count()? as usize;
    match operation {
        PageEdit::Rotate { pages, clockwise } => {
            check_pages(&pages, count)?;
            let angle = if clockwise { 90 } else { -90 };
            for page in pages {
                let mut page = doc.load_pdf_page(page as i32)?;
                // /Rotate 可能是非 90 倍数的畸形值；MuPDF 渲染会吸附到最近的
                // 90°（pdf-page.c），叠加旋转前必须按同一规则吸附，否则旋转
                // 结果会差一整档或不产生视觉效果（E-1）。
                let existing = page.rotation()?;
                let normalized = (existing.rem_euclid(360) + 45) / 90 * 90 % 360;
                page.set_rotation((normalized + angle).rem_euclid(360))?;
            }
        }
        PageEdit::Crop { page, rect } => {
            check_pages(&[page], count)?;
            crop_page(doc, page, rect)?;
        }
        PageEdit::Reorder { order } => {
            check_pages(&order, count)?;
            if order.len() != count {
                return Err(invalid("新顺序必须包含全部页面"));
            }
            reorder_pages(doc, &order)?;
        }
        PageEdit::Delete { pages } => {
            check_pages(&pages, count)?;
            if pages.len() == count {
                return Err(invalid("PDF 至少要保留一页"));
            }
            delete::delete_pages(doc, pages)?;
        }
        PageEdit::Merge { pdf, at } => {
            if at > count {
                return Err(invalid("插入位置超出页码范围"));
            }
            let source = PdfDocument::from_bytes(&pdf)?;
            if source.needs_password()?
                || source.trailer()?.get_dict("Encrypt")?.is_some()
                || !source.permissions().contains(Permission::COPY)
            {
                return Err(invalid("无法合并加密或禁止复制的 PDF"));
            }
            let source_count = source.page_count()? as usize;
            if source_count == 0 {
                return Err(invalid("要合并的 PDF 没有页面"));
            }
            let pages: Vec<_> = (0..source_count).collect();
            update_form_appearances(&source, &pages)?;
            copy_pages(doc, &source, &pages, at)?;
        }
    }
    Ok(())
}

fn invalid(message: &str) -> Error {
    Error::InvalidArgument(message.to_owned())
}

fn check_pages(pages: &[usize], count: usize) -> Result<(), Error> {
    if pages.is_empty() {
        return Err(invalid("请选择页面"));
    }
    let mut seen = HashSet::with_capacity(pages.len());
    if pages
        .iter()
        .any(|&page| page >= count || !seen.insert(page))
    {
        return Err(invalid("页码超出范围或重复"));
    }
    Ok(())
}

fn crop_page(doc: &PdfDocument, index: usize, rect: [f32; 4]) -> Result<(), Error> {
    if !rect.iter().all(|value| value.is_finite()) {
        return Err(invalid("裁剪范围无效"));
    }
    let page = doc.load_pdf_page(index as i32)?;
    let bounds = Rect::new(rect[0], rect[1], rect[2], rect[3]).intersect(&page.bounds()?);
    if bounds.width() < 1.0 || bounds.height() < 1.0 {
        return Err(invalid("裁剪范围太小"));
    }
    // The UI reports points on the visible page. The PDF expects its original, unrotated units.
    let inverse = page
        .ctm()?
        .invert()
        .ok_or_else(|| invalid("无法转换裁剪坐标"))?;
    let pdf_rect = bounds.transform(&inverse);
    if pdf_rect.width() < 1.0 || pdf_rect.height() < 1.0 {
        return Err(invalid("裁剪范围太小"));
    }
    let mut crop = doc.new_array_with_capacity(4)?;
    pdf_rect.encode_into(&mut crop)?;
    page.object().dict_put("CropBox", crop)
}

const INHERITED_PAGE_KEYS: &[&str] = &["MediaBox", "CropBox", "Rotate", "Resources"];

fn effective_page_entry(
    doc: &PdfDocument,
    page: &PdfObject,
    key: &str,
) -> Result<Option<PdfObject>, Error> {
    if let Some(value) = page.get_dict_inheritable(key)?
        && !value.is_null()?
    {
        return Ok(Some(value));
    }
    match key {
        "Rotate" => doc.new_int(0).map(Some),
        "Resources" => doc.new_dict().map(Some),
        "CropBox" => effective_page_entry(doc, page, "MediaBox"),
        "MediaBox" => doc.new_object_from_str("[0 0 612 792]").map(Some),
        _ => Ok(None),
    }
}

fn reorder_pages(doc: &mut PdfDocument, order: &[usize]) -> Result<(), Error> {
    let mut current: Vec<_> = (0..order.len()).collect();
    for (target, &original) in order.iter().enumerate() {
        if current[target] == original {
            continue;
        }
        let offset = current[target..]
            .iter()
            .position(|&page| page == original)
            .ok_or_else(|| invalid("新顺序必须包含全部页面"))?;
        let source = target + offset;
        let mut page = doc.find_page(source as i32)?;
        // Moving across page-tree branches changes the parent. Keep effective inherited values.
        for &key in INHERITED_PAGE_KEYS {
            if let Some(value) = effective_page_entry(doc, &page, key)? {
                page.dict_put(key, value)?;
            }
        }
        doc.move_page(source, target)?;
        current[target..=source].rotate_right(1);
    }
    Ok(())
}

fn update_form_appearances(doc: &PdfDocument, pages: &[usize]) -> Result<(), Error> {
    // Work on an independent document so synthesizing missing appearances cannot edit the source.
    if doc.catalog()?.get_dict("AcroForm")?.is_some() {
        for &index in pages {
            let mut page = doc.load_pdf_page(index as i32)?;
            if page.widgets().next().is_some() {
                page.update()?;
            }
        }
    }
    Ok(())
}

fn extract(source: &PdfDocument, pages: &[usize]) -> Result<Vec<u8>, Error> {
    check_pages(pages, source.page_count()? as usize)?;
    let mut destination = PdfDocument::new();
    // 只有在待提取的页确实含 widget 时才需要副本：page.update() 会写回文档，
    // 不能直接改只读的 source。AcroForm 字典存在但 Fields 为空的文档很常见，
    // 此时整本序列化再反序列化纯属浪费（P2-6）。
    let mut source_copy = None;
    if source.catalog()?.get_dict("AcroForm")?.is_some() {
        let mut has_widget = false;
        for &index in pages {
            let page = source.load_pdf_page(index as i32)?;
            if page.widgets().next().is_some() {
                has_widget = true;
                break;
            }
        }
        if has_widget {
            let mut source_bytes = Vec::new();
            source.write_to(&mut source_bytes)?;
            source_copy = Some(PdfDocument::from_bytes(&source_bytes)?);
        }
    }
    if let Some(copy) = source_copy.as_ref() {
        update_form_appearances(copy, pages)?;
    }
    let page_source = source_copy.as_ref().unwrap_or(source);
    copy_pages(&mut destination, page_source, pages, 0)?;
    let mut bytes = Vec::new();
    destination.write_to(&mut bytes)?;
    Ok(bytes)
}

struct PageCopy {
    source: PdfObject,
    destination: PdfObject,
}

const LOCAL_PAGE_KEYS: &[&str] = &[
    "Contents", "BleedBox", "TrimBox", "ArtBox", "UserUnit", "Group", "Metadata", "Thumb", "Dur",
    "Trans",
];

fn copy_pages(
    destination: &mut PdfDocument,
    source: &PdfDocument,
    pages: &[usize],
    at: usize,
) -> Result<(), Error> {
    let mut graft = destination.new_graft_map()?;
    let mut copies = Vec::with_capacity(pages.len());
    let mut copied_pages = HashMap::with_capacity(pages.len());
    // Build page references first so links can target any copied page, including later pages.
    for (offset, &index) in pages.iter().enumerate() {
        let source_page = source.find_page(index as i32)?;
        let mut page = destination.new_dict()?;
        page.dict_put("Type", destination.new_name("Page")?)?;
        for &key in INHERITED_PAGE_KEYS {
            if let Some(value) = effective_page_entry(source, &source_page, key)? {
                page.dict_put(key, graft.graft_object(&value)?)?;
            }
        }
        for &key in LOCAL_PAGE_KEYS {
            if let Some(value) = source_page.get_dict(key)? {
                page.dict_put(key, graft.graft_object(&value)?)?;
            }
        }
        let dest_page = destination.add_object(&page)?;
        destination.insert_page((at + offset) as i32, &dest_page)?;
        copied_pages.insert(index as i32, dest_page.clone());
        copies.push(PageCopy {
            source: source_page,
            destination: dest_page,
        });
    }
    // 先为本次复制的所有批注预留目标对象，Popup/Parent/IRT 才能跨页互指。
    let mut annotation_refs = HashMap::new();
    for page in &copies {
        let Some(source_annotations) = page.source.get_dict("Annots")? else {
            continue;
        };
        if !source_annotations.is_array()? {
            continue;
        }
        for source_annotation in source_annotations.array_iter()? {
            let source_annotation = source_annotation?;
            if !source_annotation.is_dict()? {
                continue;
            }
            if name_is(source_annotation.get_dict("Subtype")?.as_ref(), b"Widget")? {
                continue;
            }
            let xref = source_annotation.as_indirect()?;
            if xref > 0 && !annotation_refs.contains_key(&xref) {
                let raw = destination.new_dict()?;
                annotation_refs.insert(xref, destination.add_object(&raw)?);
            }
        }
    }
    for page in copies {
        copy_annotations(
            destination,
            source,
            &mut graft,
            &copied_pages,
            &annotation_refs,
            page,
        )?;
    }
    copy_optional_content(destination, source, &mut graft)?;
    Ok(())
}

fn copy_annotations(
    destination: &mut PdfDocument,
    source: &PdfDocument,
    graft: &mut PdfGraftMap,
    pages: &HashMap<i32, PdfObject>,
    annotation_refs: &HashMap<i32, PdfObject>,
    mut page: PageCopy,
) -> Result<(), Error> {
    let Some(source_annotations) = page.source.get_dict("Annots")? else {
        return Ok(());
    };
    if !source_annotations.is_array()? {
        return Ok(());
    }
    let mut copies = Vec::new();
    let mut annotations = destination.new_array()?;
    for source_annotation in source_annotations.array_iter()? {
        let source_annotation = source_annotation?;
        if !source_annotation.is_dict()? {
            continue;
        }
        if name_is(source_annotation.get_dict("Subtype")?.as_ref(), b"Widget")? {
            if let Some(appearance) =
                copy_widget_appearance(destination, graft, &source_annotation, &page.destination)?
            {
                annotations.array_push(appearance)?;
            }
            continue;
        }
        let xref = source_annotation.as_indirect()?;
        let reference = match annotation_refs.get(&xref) {
            Some(reference) => reference.clone(),
            None => destination.add_object(&destination.new_dict()?)?,
        };
        annotations.array_push(reference.clone())?;
        copies.push((source_annotation, reference));
    }
    for (original, mut annotation) in copies {
        annotation.dict_put("P", page.destination.clone())?;
        for field in original.dict_iter()? {
            let (key, value) = field?;
            let replacement = match key.as_name()?.as_slice() {
                b"P" => continue,
                b"Popup" | b"Parent" | b"IRT" => {
                    let target = value.as_indirect()?;
                    if target > 0 {
                        annotation_refs.get(&target).cloned()
                    } else {
                        None
                    }
                }
                b"Dest" => copy_destination(destination, source, graft, pages, &value)?,
                b"A" => copy_action(destination, source, graft, pages, &value)?,
                _ => Some(graft.graft_object(&value)?),
            };
            if let Some(replacement) = replacement {
                annotation.dict_put(key, replacement)?;
            }
        }
    }
    page.destination.dict_put("Annots", annotations)
}

fn copy_widget_appearance(
    destination: &mut PdfDocument,
    graft: &mut PdfGraftMap,
    widget: &PdfObject,
    page: &PdfObject,
) -> Result<Option<PdfObject>, Error> {
    let flags = widget
        .get_dict("F")?
        .map(|value| value.as_int())
        .transpose()?
        .unwrap_or_default();
    let flags = AnnotationFlags::from_bits_retain(flags);
    if flags.intersects(AnnotationFlags::IS_HIDDEN | AnnotationFlags::IS_INVISIBLE)
        || (flags.contains(AnnotationFlags::NO_VIEW) && !flags.contains(AnnotationFlags::IS_PRINT))
    {
        return Ok(None);
    }
    let Some(rect) = widget.get_dict("Rect")? else {
        return Ok(None);
    };
    let Some(appearance) = widget.get_dict("AP")? else {
        return Ok(None);
    };
    let Some(mut normal) = appearance.get_dict("N")? else {
        return Ok(None);
    };
    if !normal.is_stream()? {
        let Some(state) = widget.get_dict("AS")? else {
            return Ok(None);
        };
        let Some(selected) = normal.get_dict(state)? else {
            return Ok(None);
        };
        normal = selected;
    }
    if !normal.is_stream()? {
        return Ok(None);
    }
    // Keep the field's active appearance and its screen/print flags, without a live form field.
    let mut stamp = destination.new_dict()?;
    stamp.dict_put("Type", destination.new_name("Annot")?)?;
    stamp.dict_put("Subtype", destination.new_name("Stamp")?)?;
    stamp.dict_put("Rect", graft.graft_object(&rect)?)?;
    stamp.dict_put("P", page.clone())?;
    stamp.dict_put("F", destination.new_int(flags.bits())?)?;
    for key in ["OC", "CA"] {
        if let Some(value) = widget.get_dict(key)? {
            stamp.dict_put(key, graft.graft_object(&value)?)?;
        }
    }
    let mut appearances = destination.new_dict()?;
    appearances.dict_put("N", graft.graft_object(&normal)?)?;
    stamp.dict_put("AP", appearances)?;
    destination.add_object(&stamp).map(Some)
}

fn name_is(object: Option<&PdfObject>, name: &[u8]) -> Result<bool, Error> {
    match object {
        Some(object) if object.is_name()? => Ok(object.as_name()? == name),
        _ => Ok(false),
    }
}

fn dictionary_array(dict: &PdfObject, key: &str) -> Result<Vec<PdfObject>, Error> {
    if let Some(array) = dict.get_dict(key)?
        && array.is_array()?
    {
        return array.array_iter()?.collect();
    }
    Ok(Vec::new())
}

fn copy_optional_content(
    destination: &PdfDocument,
    source: &PdfDocument,
    graft: &mut PdfGraftMap,
) -> Result<(), Error> {
    let Some(source_properties) = source.catalog()?.get_dict("OCProperties")? else {
        return Ok(());
    };
    let mut catalog = destination.catalog()?;
    // Catalog and page objects must use the same mapped layer references.
    let incoming = graft.graft_object(&source_properties)?;
    let Some(mut existing) = catalog.get_dict("OCProperties")? else {
        return catalog.dict_put("OCProperties", incoming);
    };
    let previous_groups = dictionary_array(&existing, "OCGs")?;
    let incoming_groups = dictionary_array(&incoming, "OCGs")?;
    if incoming_groups.is_empty() {
        return Ok(());
    }
    if previous_groups.is_empty() {
        return catalog.dict_put("OCProperties", incoming);
    }
    let previous_default = existing.get_dict("D")?.unwrap_or(destination.new_dict()?);
    let incoming_default = incoming.get_dict("D")?.unwrap_or(destination.new_dict()?);
    let defaults = [
        (&previous_default, previous_groups.as_slice()),
        (&incoming_default, incoming_groups.as_slice()),
    ];
    let config = combine_layer_configs(destination, defaults)?;

    // Keep each document's alternate layer configurations scoped to its own groups.
    let mut configs = destination.new_array()?;
    for (properties, groups, other) in [
        (&existing, previous_groups.as_slice(), defaults[1]),
        (&incoming, incoming_groups.as_slice(), defaults[0]),
    ] {
        for alternative in dictionary_array(properties, "Configs")? {
            configs.array_push(combine_layer_configs(
                destination,
                [(&alternative, groups), other],
            )?)?;
        }
    }
    let mut groups = destination.new_array()?;
    for group in previous_groups.into_iter().chain(incoming_groups) {
        groups.array_push(group)?;
    }
    existing.dict_put("OCGs", groups)?;
    existing.dict_put("D", config)?;
    if configs.len()? > 0 {
        existing.dict_put("Configs", configs)?;
    }
    Ok(())
}

fn layer_intents(dict: &PdfObject) -> Result<Vec<Vec<u8>>, Error> {
    let Some(intents) = dict.get_dict("Intent")? else {
        return Ok(vec![b"View".to_vec()]);
    };
    if intents.is_name()? {
        Ok(vec![intents.as_name()?])
    } else if intents.is_array()? {
        intents
            .array_iter()?
            .map(|value| value?.as_name())
            .collect()
    } else {
        Ok(Vec::new())
    }
}

fn combine_layer_configs(
    doc: &PdfDocument,
    configs: [(&PdfObject, &[PdfObject]); 2],
) -> Result<PdfObject, Error> {
    let mut combined = doc.new_dict()?;
    for key in ["Name", "Creator", "ListMode"] {
        if let Some(value) = configs[0].0.get_dict(key)? {
            combined.dict_put(key, value)?;
        }
    }
    let mut all_intents = doc.new_array()?;
    let mut added_intents = HashSet::new();
    let mut enabled = doc.new_array()?;
    // A single inherited BaseState would change the meaning of the other document's groups.
    // Use an explicit set instead, including the original per-document Intent checks.
    for (config, groups) in configs {
        let intents = layer_intents(config)?;
        for intent in &intents {
            if added_intents.insert(intent.clone())
                && let Ok(name) = std::str::from_utf8(intent)
            {
                all_intents.array_push(doc.new_name(name)?)?;
            }
        }
        let default_on = !name_is(config.get_dict("BaseState")?.as_ref(), b"OFF")?;
        let on: HashSet<_> = dictionary_array(config, "ON")?
            .iter()
            .map(PdfObject::as_indirect)
            .collect::<Result<_, _>>()?;
        let off: HashSet<_> = dictionary_array(config, "OFF")?
            .iter()
            .map(PdfObject::as_indirect)
            .collect::<Result<_, _>>()?;
        for group in groups {
            let id = group.as_indirect()?;
            let intent_matches = layer_intents(group)?.iter().any(|intent| {
                intent == b"All" || intents.iter().any(|item| item == b"All" || item == intent)
            });
            if intent_matches && (default_on || on.contains(&id)) && !off.contains(&id) {
                enabled.array_push(group.clone())?;
            }
        }
    }
    combined.dict_put("BaseState", doc.new_name("OFF")?)?;
    combined.dict_put("Intent", all_intents)?;
    combined.dict_put("ON", enabled)?;

    for key in ["Order", "RBGroups", "Locked", "AS"] {
        let mut entries = doc.new_array()?;
        for (config, groups) in configs {
            for item in dictionary_array(config, key)? {
                if key == "AS" && item.is_dict()? && item.get_dict("OCGs")?.is_none() {
                    // An event application without OCGs originally applied only to its document.
                    let mut rule = doc.new_dict()?;
                    for entry in item.dict_iter()? {
                        let (name, value) = entry?;
                        rule.dict_put(name, value)?;
                    }
                    let mut scoped = doc.new_array()?;
                    for group in groups {
                        scoped.array_push(group.clone())?;
                    }
                    rule.dict_put("OCGs", scoped)?;
                    entries.array_push(rule)?;
                } else {
                    entries.array_push(item)?;
                }
            }
        }
        if entries.len()? > 0 {
            combined.dict_put(key, entries)?;
        }
    }
    Ok(combined)
}

fn copy_action(
    destination: &PdfDocument,
    source: &PdfDocument,
    graft: &mut PdfGraftMap,
    pages: &HashMap<i32, PdfObject>,
    action: &PdfObject,
) -> Result<Option<PdfObject>, Error> {
    copy_action_chain(destination, source, graft, pages, action, 0, &mut 4096)
}

// Next 可以是字典或数组。限制深度及总量，避免循环和重复展开共享子树。
fn copy_action_chain(
    destination: &PdfDocument,
    source: &PdfDocument,
    graft: &mut PdfGraftMap,
    pages: &HashMap<i32, PdfObject>,
    action: &PdfObject,
    depth: usize,
    remaining: &mut usize,
) -> Result<Option<PdfObject>, Error> {
    if depth >= 64 || *remaining == 0 {
        return Err(invalid("PDF 链接动作过多或存在循环"));
    }
    *remaining -= 1;
    if action.is_array()? {
        let mut actions = destination.new_array()?;
        for item in action.array_iter()? {
            if let Some(next) = copy_action_chain(
                destination,
                source,
                graft,
                pages,
                &item?,
                depth + 1,
                remaining,
            )? {
                actions.array_push(next)?;
            }
        }
        return Ok((actions.len()? > 0).then_some(actions));
    }
    if !action.is_dict()? {
        return Ok(None);
    }
    let kind = action.get_dict("S")?;
    let goto = name_is(kind.as_ref(), b"GoTo")?;
    let uri_action = name_is(kind.as_ref(), b"URI")?;
    let mut copied = destination.new_dict()?;
    if goto {
        let Some(target) = action.get_dict("D")? else {
            return Ok(None);
        };
        let Some(target) = copy_destination(destination, source, graft, pages, &target)? else {
            return Ok(None);
        };
        copied.dict_put("D", target)?;
    }
    for field in action.dict_iter()? {
        let (key, value) = field?;
        let value = match key.as_name()?.as_slice() {
            b"D" if goto => continue,
            b"Next" => {
                let Some(next) = copy_action_chain(
                    destination,
                    source,
                    graft,
                    pages,
                    &value,
                    depth + 1,
                    remaining,
                )?
                else {
                    continue;
                };
                next
            }
            b"URI" if uri_action && value.is_string()? => {
                let uri = value.as_string()?;
                if url::Url::parse(&uri).is_ok() {
                    graft.graft_object(&value)?
                } else {
                    let base = source
                        .catalog()?
                        .get_dict("URI")?
                        .map(|dict| dict.get_dict("Base"))
                        .transpose()?
                        .flatten()
                        .map(|base| base.as_string())
                        .transpose()?
                        .unwrap_or_else(|| "file:///".into());
                    let joined = resolve_uri(&base, &uri);
                    destination.new_string(&joined)?
                }
            }
            _ => graft.graft_object(&value)?,
        };
        copied.dict_put(key, value)?;
    }
    Ok(Some(copied))
}

fn resolve_uri(base: &str, uri: &str) -> String {
    let mut directory = base.to_owned();
    if !directory.ends_with('/') && !directory.contains(['?', '#']) {
        directory.push('/');
    }
    url::Url::parse(&directory)
        .and_then(|base| base.join(uri))
        .map(|url| url.to_string())
        .unwrap_or_else(|_| uri.to_owned())
}

fn copy_destination(
    destination: &PdfDocument,
    source: &PdfDocument,
    graft: &mut PdfGraftMap,
    pages: &HashMap<i32, PdfObject>,
    target: &PdfObject,
) -> Result<Option<PdfObject>, Error> {
    let mut copied = destination.new_array()?;
    if target.is_array()? {
        let Some(first) = target.get_array(0)? else {
            return Ok(None);
        };
        let index = if first.is_int()? {
            first.as_int()?
        } else if let Ok(index) = source.lookup_page_number(&first) {
            index
        } else {
            return Ok(None);
        };
        let Some(page) = pages.get(&index) else {
            return Ok(None);
        };
        copied.array_push(page.clone())?;
        for parameter in target.array_iter()?.skip(1) {
            copied.array_push(graft.graft_object(&parameter?)?)?;
        }
    } else {
        let name = if target.is_name()? {
            String::from_utf8_lossy(&target.as_name()?).into_owned()
        } else if target.is_string()? {
            target.as_string()?
        } else {
            return Ok(None);
        };
        let destination_uri = format!("#{}", PdfDestination::Named(name));
        let Some(resolved) = source.resolve_link(&destination_uri)? else {
            return Ok(None);
        };
        let Some(page) = pages.get(&(resolved.loc.page_number as i32)) else {
            return Ok(None);
        };
        let inverse = page
            .page_ctm()?
            .invert()
            .ok_or_else(|| invalid("无法转换链接坐标"))?;
        copied.array_push(page.clone())?;
        resolved.kind.transform(&inverse).encode_into(&mut copied)?;
    }
    Ok(Some(copied))
}

#[cfg(test)]
mod tests {
    use mupdf::pdf::{PdfAction, PdfAnnotationType, PdfLink};
    use mupdf::{Buffer, Colorspace, DestinationKind, Matrix, Size};

    use super::*;

    fn document(widths: &[f32]) -> PdfDocument {
        let mut doc = PdfDocument::new();
        for &width in widths {
            doc.new_page(Size::new(width, 200.0)).unwrap();
        }
        doc
    }

    fn round_trip(doc: &PdfDocument) -> PdfDocument {
        PdfDocument::from_bytes(&pdf_bytes(doc)).unwrap()
    }

    fn pdf_bytes(doc: &PdfDocument) -> Vec<u8> {
        let mut bytes = Vec::new();
        doc.write_to(&mut bytes).unwrap();
        bytes
    }

    fn widths(doc: &PdfDocument) -> Vec<f32> {
        (0..doc.page_count().unwrap())
            .map(|page| doc.load_pdf_page(page).unwrap().bounds().unwrap().width())
            .collect()
    }

    #[test]
    fn rotated_crop_uses_visible_coordinates_and_preserves_annotations() {
        let mut doc = document(&[100.0]);
        let mut page = doc.load_pdf_page(0).unwrap();
        let mut note = page.create_annotation(PdfAnnotationType::Square).unwrap();
        note.set_rect(Rect::new(20.0, 60.0, 40.0, 80.0)).unwrap();
        note.set_contents("crop marker").unwrap();
        note.update().unwrap();
        drop(note);
        drop(page);

        apply_page_edit(
            &mut doc,
            PageEdit::Rotate {
                pages: vec![0],
                clockwise: true,
            },
        )
        .unwrap();
        let page = doc.load_pdf_page(0).unwrap();
        let bounds = page.bounds().unwrap();
        assert_eq!((bounds.width(), bounds.height()), (200.0, 100.0));
        let marker = page.annotations().next().unwrap().rect().unwrap();
        drop(page);

        apply_page_edit(
            &mut doc,
            PageEdit::Crop {
                page: 0,
                rect: [30.0, 10.0, 110.0, 60.0],
            },
        )
        .unwrap();
        let doc = round_trip(&doc);
        let page = doc.load_pdf_page(0).unwrap();
        let bounds = page.bounds().unwrap();
        assert_eq!((bounds.width(), bounds.height()), (80.0, 50.0));
        let note = page.annotations().next().unwrap();
        assert_eq!(note.contents().unwrap(), Some("crop marker"));
        let cropped = note.rect().unwrap();
        assert!((cropped.x0 - (marker.x0 - 30.0)).abs() < 0.01);
        assert!((cropped.y0 - (marker.y0 - 10.0)).abs() < 0.01);
    }

    #[test]
    fn malformed_page_rotation_snaps_like_mupdf_rendering() {
        let mut doc = document(&[100.0]);
        doc.find_page(0)
            .unwrap()
            .dict_put("Rotate", doc.new_int(60).unwrap())
            .unwrap();
        apply_page_edit(
            &mut doc,
            PageEdit::Rotate {
                pages: vec![0],
                clockwise: true,
            },
        )
        .unwrap();
        let rotation = doc
            .find_page(0)
            .unwrap()
            .get_dict("Rotate")
            .unwrap()
            .unwrap()
            .as_int()
            .unwrap();
        // /Rotate=60 被 MuPDF 渲染为 90°；顺时针再转 90° → 180°。
        assert_eq!(rotation, 180);
    }

    #[test]
    fn reorder_and_delete_keep_page_objects_and_validate_selections() {
        let mut doc = document(&[100.0, 110.0, 120.0, 130.0]);
        let original = doc.find_page(3).unwrap().as_indirect().unwrap();
        assert!(
            apply_page_edit(
                &mut doc,
                PageEdit::Reorder {
                    order: vec![0, 2, 2, 3]
                }
            )
            .is_err()
        );
        assert_eq!(widths(&doc), [100.0, 110.0, 120.0, 130.0]);
        apply_page_edit(
            &mut doc,
            PageEdit::Reorder {
                order: vec![3, 1, 0, 2],
            },
        )
        .unwrap();
        assert_eq!(widths(&doc), [130.0, 110.0, 100.0, 120.0]);
        apply_page_edit(&mut doc, PageEdit::Delete { pages: vec![3, 1] }).unwrap();
        assert_eq!(widths(&doc), [130.0, 100.0]);
        assert!(apply_page_edit(&mut doc, PageEdit::Delete { pages: vec![0, 1] }).is_err());
        assert_eq!(doc.find_page(0).unwrap().as_indirect().unwrap(), original);
        assert_eq!(widths(&round_trip(&doc)), [130.0, 100.0]);
    }

    /// 手工构造两页 PDF：批注引用必须是真正的间接引用，才能覆盖跨页映射。
    fn cross_page_pdf() -> Vec<u8> {
        use std::io::Write;

        let objects: [&[u8]; 6] = [
            b"<< /Type /Catalog /Pages 2 0 R >>",
            b"<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 >>",
            b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 200] /Annots [5 0 R] >>",
            b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 200] /Annots [6 0 R] >>",
            b"<< /Type /Annot /Subtype /Text /Rect [5 5 25 25] /Contents (cross) /Popup 6 0 R >>",
            b"<< /Type /Annot /Subtype /Popup /Rect [0 0 10 10] /Parent 5 0 R >>",
        ];
        let mut bytes = Vec::new();
        bytes.extend_from_slice(b"%PDF-1.7\n");
        let mut offsets = vec![0usize];
        for (index, object) in objects.iter().enumerate() {
            offsets.push(bytes.len());
            writeln!(&mut bytes, "{} 0 obj", index + 1).unwrap();
            bytes.extend_from_slice(object);
            bytes.extend_from_slice(b"\nendobj\n");
        }
        let xref = bytes.len();
        writeln!(&mut bytes, "xref\n0 {}", objects.len() + 1).unwrap();
        bytes.extend_from_slice(b"0000000000 65535 f \n");
        for offset in offsets.iter().skip(1) {
            writeln!(&mut bytes, "{offset:010} 00000 n ").unwrap();
        }
        write!(
            &mut bytes,
            "trailer\n<< /Size {} /Root 1 0 R >>\nstartxref\n{xref}\n%%EOF\n",
            objects.len() + 1
        )
        .unwrap();
        bytes
    }

    #[test]
    fn copied_annotations_keep_cross_page_popup_and_parent_links() {
        let source = PdfDocument::from_bytes(&cross_page_pdf()).unwrap();
        let extracted = PdfDocument::from_bytes(&extract_pages(&source, &[0, 1]).unwrap()).unwrap();

        let annots = |doc: &PdfDocument, page: i32| {
            doc.find_page(page)
                .unwrap()
                .get_dict("Annots")
                .unwrap()
                .unwrap()
                .array_iter()
                .unwrap()
                .next()
                .unwrap()
                .unwrap()
        };
        let note = annots(&extracted, 0);
        let note_xref = note.as_indirect().unwrap();
        let popup_xref = note
            .get_dict("Popup")
            .unwrap()
            .unwrap()
            .as_indirect()
            .unwrap();
        let popup = extracted.xref_object(popup_xref).unwrap().unwrap();
        assert_eq!(
            popup
                .get_dict("Parent")
                .unwrap()
                .unwrap()
                .as_indirect()
                .unwrap(),
            note_xref
        );
        assert_eq!(annots(&extracted, 1).as_indirect().unwrap(), popup_xref);

        // 未复制页面上的关联对象仍应丢弃，不能留下悬空引用。
        let single = PdfDocument::from_bytes(&extract_pages(&source, &[0]).unwrap()).unwrap();
        assert!(annots(&single, 0).get_dict("Popup").unwrap().is_none());
    }

    #[test]
    fn extracted_and_merged_pages_keep_annotations_and_remap_internal_links() {
        let mut source = document(&[100.0, 120.0, 140.0]);
        let mut page = source.load_pdf_page(0).unwrap();
        let mut note = page.create_annotation(PdfAnnotationType::Text).unwrap();
        note.set_contents("copied note").unwrap();
        note.set_flags(AnnotationFlags::IS_PRINT).unwrap();
        note.update().unwrap();
        drop(note);
        page.add_links(
            &mut source,
            &[
                PdfLink {
                    bounds: Rect::new(5.0, 5.0, 50.0, 20.0),
                    action: PdfAction::GoTo(PdfDestination::Page {
                        page: 2,
                        kind: DestinationKind::Fit,
                    })
                    .into(),
                },
                PdfLink {
                    bounds: Rect::new(5.0, 25.0, 50.0, 40.0),
                    action: PdfAction::Uri("https://example.org/".into()).into(),
                },
            ],
        )
        .unwrap();
        drop(page);
        let source = round_trip(&source);

        let check_copy = |doc: &PdfDocument, source_page: i32, target_page: u32| {
            let page = doc.load_pdf_page(source_page).unwrap();
            let note = page
                .annotations()
                .find(|a| a.contents().ok().flatten() == Some("copied note"))
                .unwrap();
            assert!(note.flags().unwrap().contains(AnnotationFlags::IS_PRINT));
            let links: Vec<_> = page.links().unwrap().collect();
            assert_eq!(links.len(), 2);
            assert!(links.iter().any(|link| link.uri == "https://example.org/"));
            let dest = links.iter().filter_map(|link| link.dest).next().unwrap();
            assert_eq!(dest.loc.page_number, target_page);
        };

        let bytes = extract_pages(&source, &[2, 0]).unwrap();
        let extracted = PdfDocument::from_bytes(&bytes).unwrap();
        assert_eq!(widths(&extracted), [140.0, 100.0]);
        check_copy(&extracted, 1, 0);
        let mut merged = document(&[200.0]);
        apply_page_edit(&mut merged, PageEdit::Merge { pdf: bytes, at: 1 }).unwrap();
        let merged = round_trip(&merged);
        assert_eq!(widths(&merged), [200.0, 140.0, 100.0]);
        check_copy(&merged, 2, 1);
    }

    fn rgb(doc: &PdfDocument, page: i32, x: usize, y: usize) -> [u8; 3] {
        let pixmap = doc
            .load_pdf_page(page)
            .unwrap()
            .to_pixmap(&Matrix::IDENTITY, &Colorspace::device_rgb(), false, true)
            .unwrap();
        let offset = y * pixmap.stride() as usize + x * 3;
        pixmap.samples()[offset..offset + 3].try_into().unwrap()
    }

    fn document_with_layers(base: &str, toggle: &str) -> PdfDocument {
        let mut doc = document(&[100.0]);
        let mut groups = Vec::new();
        for label in ["First", "Second"] {
            let group = doc
                .new_object_from_str(&format!("<< /Type /OCG /Name ({label}) >>"))
                .unwrap();
            groups.push(doc.add_object(&group).unwrap().as_indirect().unwrap());
        }
        let [first, second] = groups[..] else {
            unreachable!()
        };
        let config = format!(
            "<< /OCGs [{first} 0 R {second} 0 R] /D << /BaseState /{base} /{toggle} [{first} 0 R] >> >>"
        );
        doc.catalog()
            .unwrap()
            .dict_put("OCProperties", doc.new_object_from_str(&config).unwrap())
            .unwrap();
        let mut page = doc.find_page(0).unwrap();
        let resources = format!("<< /Properties << /First {first} 0 R /Second {second} 0 R >> >>");
        page.dict_put("Resources", doc.new_object_from_str(&resources).unwrap())
            .unwrap();
        let body = Buffer::from_bytes(b"/OC /First BDC 1 0 0 rg 0 0 50 200 re f EMC /OC /Second BDC 0 1 0 rg 50 0 50 200 re f EMC").unwrap();
        page.dict_put("Contents", doc.add_stream(&body, None, false).unwrap())
            .unwrap();
        round_trip(&doc)
    }

    #[test]
    fn extract_and_merge_preserve_each_documents_layer_visibility() {
        let source = document_with_layers("ON", "OFF");
        let extracted = PdfDocument::from_bytes(&extract_pages(&source, &[0]).unwrap()).unwrap();
        for doc in [&source, &extracted] {
            assert_eq!(rgb(doc, 0, 10, 10), [255, 255, 255]);
            assert_eq!(rgb(doc, 0, 60, 10), [0, 255, 0]);
        }

        let mut destination = document_with_layers("OFF", "ON");
        assert_eq!(rgb(&destination, 0, 10, 10), [255, 0, 0]);
        assert_eq!(rgb(&destination, 0, 60, 10), [255, 255, 255]);
        apply_page_edit(
            &mut destination,
            PageEdit::Merge {
                pdf: pdf_bytes(&source),
                at: 1,
            },
        )
        .unwrap();
        let merged = round_trip(&destination);
        assert_eq!(rgb(&merged, 0, 10, 10), [255, 0, 0]);
        assert_eq!(rgb(&merged, 0, 60, 10), [255, 255, 255]);
        assert_eq!(rgb(&merged, 1, 10, 10), [255, 255, 255]);
        assert_eq!(rgb(&merged, 1, 60, 10), [0, 255, 0]);
    }

    #[test]
    fn extract_and_merge_keep_form_appearance_screen_and_print_flags() {
        let mut source = document(&[100.0]);
        let mut widgets = source.new_array().unwrap();
        let appearance = Buffer::from_bytes(b"1 0 0 rg 0 0 20 200 re f").unwrap();
        let appearance_dict = source
            .new_object_from_str("<< /Type /XObject /Subtype /Form /BBox [0 0 20 200] >>")
            .unwrap();
        let appearance = source
            .add_stream(&appearance, Some(&appearance_dict), false)
            .unwrap();
        let appearance_ref = appearance.as_indirect().unwrap();
        for (index, flags) in [
            AnnotationFlags::NO_VIEW,
            AnnotationFlags::NO_VIEW | AnnotationFlags::IS_PRINT,
            AnnotationFlags::empty(),
            AnnotationFlags::IS_PRINT,
        ]
        .into_iter()
        .enumerate()
        {
            let x = index * 20;
            let widget = source.new_object_from_str(&format!("<< /Type /Annot /Subtype /Widget /FT /Tx /T (F{index}) /V (value) /Rect [{x} 0 {} 200] /F {} /AP << /N {appearance_ref} 0 R >> >>", x + 20, flags.bits())).unwrap();
            widgets
                .array_push(source.add_object(&widget).unwrap())
                .unwrap();
        }
        source
            .find_page(0)
            .unwrap()
            .dict_put("Annots", widgets.clone())
            .unwrap();
        let mut form = source.new_dict().unwrap();
        form.dict_put("Fields", widgets).unwrap();
        source
            .catalog()
            .unwrap()
            .dict_put("AcroForm", form)
            .unwrap();
        let source = round_trip(&source);

        let check = |doc: &PdfDocument, index| {
            for (x, expected) in [
                (10, [255, 255, 255]),
                (30, [255, 255, 255]),
                (50, [255, 0, 0]),
                (70, [255, 0, 0]),
            ] {
                assert_eq!(rgb(doc, index, x, 10), expected);
            }
        };
        check(&source, 0);
        let extracted = PdfDocument::from_bytes(&extract_pages(&source, &[0]).unwrap()).unwrap();
        let mut destination = document(&[100.0]);
        apply_page_edit(
            &mut destination,
            PageEdit::Merge {
                pdf: pdf_bytes(&source),
                at: 1,
            },
        )
        .unwrap();
        let merged = round_trip(&destination);
        for (doc, index) in [(&extracted, 0), (&merged, 1)] {
            check(doc, index);
            let page = doc.load_pdf_page(index).unwrap();
            assert_eq!(page.widgets().count(), 0);
            let annotations: Vec<_> = page
                .annotations()
                .map(|annot| (annot.r#type().unwrap(), annot.flags().unwrap().bits()))
                .collect();
            assert_eq!(
                annotations,
                [
                    (
                        PdfAnnotationType::Stamp,
                        (AnnotationFlags::NO_VIEW | AnnotationFlags::IS_PRINT).bits()
                    ),
                    (PdfAnnotationType::Stamp, AnnotationFlags::empty().bits()),
                    (PdfAnnotationType::Stamp, AnnotationFlags::IS_PRINT.bits()),
                ]
            );
        }
    }

    #[test]
    fn merge_materializes_source_page_geometry_and_empty_resources() {
        let mut target = document(&[170.0]);
        let mut pages = target
            .catalog()
            .unwrap()
            .get_dict("Pages")
            .unwrap()
            .unwrap();
        pages
            .dict_put("Rotate", target.new_int(90).unwrap())
            .unwrap();
        pages
            .dict_put(
                "CropBox",
                target.new_object_from_str("[0 0 60 100]").unwrap(),
            )
            .unwrap();
        pages
            .dict_put(
                "Resources",
                target
                    .new_object_from_str("<< /Properties << >> >>")
                    .unwrap(),
            )
            .unwrap();
        target.find_page(0).unwrap().dict_delete("Rotate").unwrap();
        let source = document(&[120.0]);
        let mut page = source.find_page(0).unwrap();
        for key in ["Rotate", "CropBox", "Resources"] {
            page.dict_delete(key).unwrap();
        }
        apply_page_edit(
            &mut target,
            PageEdit::Merge {
                pdf: pdf_bytes(&source),
                at: 1,
            },
        )
        .unwrap();
        let target = round_trip(&target);
        let merged = target.load_pdf_page(1).unwrap().bounds().unwrap();
        assert_eq!((merged.width(), merged.height()), (120.0, 200.0));
        let resources = target
            .find_page(1)
            .unwrap()
            .get_dict("Resources")
            .unwrap()
            .unwrap();
        assert_eq!(resources.dict_len().unwrap(), 0);
    }

    #[test]
    fn action_chain_remaps_destinations_and_resolves_relative_urls() {
        let source = document(&[100., 110.]);
        let target = document(&[110., 100.]);
        let pages = HashMap::from([
            (0, target.find_page(1).unwrap()),
            (1, target.find_page(0).unwrap()),
        ]);
        let action = source.new_object_from_str("<< /S /GoTo /D [0 /Fit] /Next [<< /S /GoTo /D [1 /Fit] >> << /S /URI /URI (/help.html) >>] >>").unwrap();
        let base = source
            .new_object_from_str("<< /Base (https://example.test/docs/) >>")
            .unwrap();
        source.catalog().unwrap().dict_put("URI", base).unwrap();
        let mut graft = target.new_graft_map().unwrap();
        let copied = copy_action(&target, &source, &mut graft, &pages, &action)
            .unwrap()
            .unwrap();
        let next = copied.get_dict("Next").unwrap().unwrap();
        assert_eq!(next.len().unwrap(), 2);
        let page = next
            .get_array(0)
            .unwrap()
            .unwrap()
            .get_dict("D")
            .unwrap()
            .unwrap()
            .get_array(0)
            .unwrap()
            .unwrap();
        assert_eq!(
            page.as_indirect().unwrap(),
            pages[&1].as_indirect().unwrap()
        );
        let uri = next
            .get_array(1)
            .unwrap()
            .unwrap()
            .get_dict("URI")
            .unwrap()
            .unwrap();
        assert_eq!(uri.as_string().unwrap(), "https://example.test/help.html");
        assert_eq!(
            resolve_uri("https://example.test/docs/sub/", "../a"),
            "https://example.test/docs/a"
        );
    }

    #[test]
    fn copied_relative_uri_uses_the_source_document_base() {
        let mut source = document(&[100.0]);
        let mut target = document(&[100.0]);
        for (doc, base) in [
            (&mut source, "https://example.test/docs/"),
            (&mut target, "https://target.test/"),
        ] {
            let uri = doc
                .new_object_from_str(&format!("<< /Base ({base}) >>"))
                .unwrap();
            doc.catalog().unwrap().dict_put("URI", uri).unwrap();
            doc.load_pdf_page(0)
                .unwrap()
                .add_links(
                    doc,
                    &[PdfLink {
                        bounds: Rect::new(5.0, 5.0, 50.0, 20.0),
                        action: PdfAction::Uri("guide.html".into()).into(),
                    }],
                )
                .unwrap();
        }
        let link = |doc: &PdfDocument, page| {
            doc.load_pdf_page(page)
                .unwrap()
                .links()
                .unwrap()
                .next()
                .unwrap()
                .uri
        };
        let source = round_trip(&source);
        let extracted = PdfDocument::from_bytes(&extract_pages(&source, &[0]).unwrap()).unwrap();
        assert_eq!(link(&source, 0), "https://example.test/docs/guide.html");
        assert_eq!(link(&extracted, 0), link(&source, 0));
        apply_page_edit(
            &mut target,
            PageEdit::Merge {
                pdf: pdf_bytes(&source),
                at: 1,
            },
        )
        .unwrap();
        let merged = round_trip(&target);
        assert_eq!(link(&merged, 0), "https://target.test/guide.html");
        assert_eq!(link(&merged, 1), link(&source, 0));
    }
}
