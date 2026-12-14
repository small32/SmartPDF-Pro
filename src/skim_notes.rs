//! Read Skim's note dictionaries without instantiating archived Objective-C objects.

use std::io::Cursor;

use plist::{Dictionary, Value};

use crate::annotations::AnnotationKind;

pub(crate) struct SkimImport {
    pub notes: Vec<SkimNote>,
    pub skipped: usize,
    pub unreadable_bodies: usize,
}

pub(crate) struct SkimNote {
    pub page: usize,
    pub kind: AnnotationKind,
    /// Absolute PDF coordinates, lower-left and upper-right.
    pub bounds: [f32; 4],
    pub text: String,
    pub geometry: SkimGeometry,
    pub color: Option<[f32; 4]>,
}

pub(crate) enum SkimGeometry {
    Bounds,
    /// Absolute PDF coordinates, in PDFKit's zigzag order.
    Markup(Vec<[f32; 8]>),
    Ink(Vec<Vec<[f32; 2]>>),
}

pub(crate) fn parse_notes(bytes: &[u8]) -> Result<SkimImport, String> {
    let value = Value::from_reader(Cursor::new(bytes))
        .map_err(|e| format!("无法读取 Skim 批注文件：{e}"))?;
    let (archive, root) = match value.as_dictionary() {
        Some(dict) => NoteValues::read_archive(dict).ok_or("无效的 Skim 批注归档")?,
        None => (NoteValues { objects: None }, &value),
    };
    let notes = archive.array(root).ok_or("Skim 批注文件应包含批注列表")?;
    let mut imported = SkimImport {
        notes: Vec::with_capacity(notes.len()),
        skipped: 0,
        unreadable_bodies: 0,
    };
    for note in notes {
        if let Some(note) = archive.read_note(note, &mut imported.unreadable_bodies) {
            imported.notes.push(note);
        } else {
            imported.skipped += 1;
        }
    }
    Ok(imported)
}

struct NoteValues<'a> {
    objects: Option<&'a [Value]>,
}

impl<'a> NoteValues<'a> {
    fn read_archive(dict: &'a Dictionary) -> Option<(Self, &'a Value)> {
        if dict.get("$archiver")?.as_string()? != "NSKeyedArchiver" {
            return None;
        }
        let objects = dict.get("$objects")?.as_array()?.as_slice();
        let top = dict.get("$top")?.as_dictionary()?;
        let root = top
            .get("root")
            .or_else(|| top.get("NSKeyedArchiveRootObjectKey"))?;
        Some((
            Self {
                objects: Some(objects),
            },
            root,
        ))
    }

    fn resolve(&self, value: &'a Value) -> Option<&'a Value> {
        let Some(objects) = self.objects else {
            return Some(value);
        };
        // XML copies of keyed archives use CF$UID dictionaries in place of binary UIDs.
        let index = value.as_uid().map(|uid| uid.get()).or_else(|| {
            let dict = value.as_dictionary()?;
            if dict.len() != 1 {
                return None;
            }
            dict.get("CF$UID")?.as_unsigned_integer()
        });
        match index {
            Some(0) => None,
            Some(index) => objects.get(usize::try_from(index).ok()?),
            None => Some(value),
        }
    }

    fn array(&self, value: &'a Value) -> Option<&'a [Value]> {
        let value = self.resolve(value)?;
        if let Some(array) = value.as_array() {
            return Some(array);
        }
        let members = value.as_dictionary()?.get("NS.objects")?;
        self.resolve(members)?.as_array().map(Vec::as_slice)
    }

    fn field(&self, note: &'a Dictionary, key: &str) -> Option<&'a Value> {
        if self.objects.is_none() {
            return note.get(key);
        }
        let keys = self.array(note.get("NS.keys")?)?;
        let values = self.array(note.get("NS.objects")?)?;
        keys.iter()
            .zip(values)
            .find_map(|(stored_key, value)| (self.string(stored_key)? == key).then_some(value))
    }

    fn string(&self, value: &'a Value) -> Option<&'a str> {
        let mut value = self.resolve(value)?;
        for _ in 0..2 {
            if let Some(string) = value.as_string() {
                return Some(string);
            }
            let dict = value.as_dictionary()?;
            value = self.resolve(dict.get("NS.string").or_else(|| dict.get("NSString"))?)?;
        }
        value.as_string()
    }

    fn read_page(&self, value: &'a Value) -> Option<usize> {
        let value = self.resolve(value)?;
        let number = value.as_unsigned_integer().or_else(|| {
            self.resolve(value.as_dictionary()?.get("NS.intval")?)?
                .as_unsigned_integer()
        })?;
        usize::try_from(number).ok()
    }

    fn read_note(&self, value: &'a Value, unreadable_bodies: &mut usize) -> Option<SkimNote> {
        let dict = self.resolve(value)?.as_dictionary()?;
        let get = |key| self.field(dict, key);
        let page = self.read_page(get("pageIndex")?)?;
        let kind = match self.string(get("type")?)?.trim_start_matches('/') {
            "Note" | "Text" => AnnotationKind::Note,
            "Square" => AnnotationKind::Rectangle,
            "Highlight" => AnnotationKind::Highlight,
            "Underline" => AnnotationKind::Underline,
            "StrikeOut" => AnnotationKind::StrikeOut,
            "Ink" => AnnotationKind::Ink,
            "FreeText" => AnnotationKind::FreeText,
            _ => return None,
        };
        let [x, y, width, height] = geometry_numbers(self.string(get("bounds")?)?)?;
        let bounds = [x, y, x + width, y + height];
        if !bounds.into_iter().all(f32::is_finite) || bounds[2] <= x || bounds[3] <= y {
            return None;
        }
        let point = |value| {
            // Skim stores quad and ink points relative to the annotation's lower-left corner.
            let [local_x, local_y] = geometry_numbers(self.string(value)?)?;
            let point = [local_x + x, local_y + y];
            point.into_iter().all(f32::is_finite).then_some(point)
        };
        let geometry = match kind {
            AnnotationKind::Highlight | AnnotationKind::Underline | AnnotationKind::StrikeOut => {
                let points = self.array(get("quadrilateralPoints")?)?;
                if points.is_empty() || points.len() % 4 != 0 {
                    return None;
                }
                let quads = points
                    .as_chunks::<4>()
                    .0
                    .iter()
                    .map(|quad| {
                        normalize_quad_order([
                            point(&quad[0])?,
                            point(&quad[1])?,
                            point(&quad[2])?,
                            point(&quad[3])?,
                        ])
                    })
                    .collect::<Option<Vec<_>>>()?;
                SkimGeometry::Markup(quads)
            }
            AnnotationKind::Ink => {
                let mut strokes = Vec::new();
                for stroke in self.array(get("pointLists")?)? {
                    let points = self
                        .array(stroke)?
                        .iter()
                        .map(point)
                        .collect::<Option<Vec<_>>>()?;
                    if points
                        .first()
                        .is_some_and(|first| points.iter().any(|p| p != first))
                    {
                        strokes.push(points);
                    }
                }
                if strokes.is_empty() {
                    return None;
                }
                SkimGeometry::Ink(strokes)
            }
            _ => SkimGeometry::Bounds,
        };
        let title = get("contents")
            .or_else(|| get("string"))
            .and_then(|v| self.string(v))
            .unwrap_or("");
        // Square/Markup/Ink 的几何本身就是笔记内容，这类空文本笔记仍需导入（E-2）。
        let has_geometry =
            kind == AnnotationKind::Rectangle || !matches!(geometry, SkimGeometry::Bounds);
        let body = match get("text").map_or(Ok(None), |value| self.note_body(value)) {
            Ok(body) => body,
            Err(()) => {
                *unreadable_bodies += 1;
                if title.trim().is_empty() && !has_geometry {
                    return None;
                }
                None
            }
        };
        let text = match body.filter(|body| !body.trim().is_empty()) {
            Some(body) if title.trim().is_empty() => body,
            Some(body) if body.trim() != title.trim() => format!("{title}\n\n{body}"),
            _ => title.to_owned(),
        };
        // 无任何内容的笔记不导入：标题与正文均空的文本笔记（与正文解析失败
        // 分支语义对齐），矩形框本身也属于可见内容；含 NUL 的
        // 笔记同样跳过。
        if text.contains('\0') || (text.trim().is_empty() && !has_geometry) {
            return None;
        }
        Some(SkimNote {
            page,
            kind,
            bounds,
            text,
            geometry,
            color: get("color").and_then(|value| self.color(value)),
        })
    }

    fn note_body(&self, value: &'a Value) -> Result<Option<String>, ()> {
        let body = if let Some(string) = self.string(value) {
            string.to_owned()
        } else {
            let data = self
                .resolve(value)
                .and_then(|value| {
                    value.as_data().or_else(|| {
                        self.resolve(value.as_dictionary()?.get("NS.data")?)?
                            .as_data()
                    })
                })
                .ok_or(())?;
            if data.is_empty() {
                return Ok(None);
            }
            rich_text_body(data).ok_or(())?
        };
        if body.contains('\0') {
            return Err(());
        }
        Ok(Some(body))
    }

    fn color(&self, value: &'a Value) -> Option<[f32; 4]> {
        if let Some(array) = self.array(value) {
            let components = array
                .iter()
                .map(|value| {
                    let value = self.resolve(value)?;
                    Some(
                        value
                            .as_real()
                            .or_else(|| value.as_signed_integer().map(|n| n as f64))?
                            as f32,
                    )
                })
                .collect::<Option<Vec<_>>>()?;
            return rgba(&components);
        }
        let dict = self.resolve(value)?.as_dictionary()?;
        let components = self.resolve(dict.get("NSRGB").or_else(|| dict.get("NSWhite"))?)?;
        let text = match components.as_data() {
            Some(data) => std::str::from_utf8(data).ok()?.trim_matches('\0'),
            None => components.as_string()?,
        };
        let components = text
            .split_whitespace()
            .map(str::parse::<f32>)
            .collect::<Result<Vec<_>, _>>()
            .ok()?;
        rgba(&components)
    }
}

fn geometry_numbers<const N: usize>(value: &str) -> Option<[f32; N]> {
    let value = value.trim();
    if !value.starts_with('{') || !value.ends_with('}') {
        return None;
    }
    let mut parts = value
        .split(|c: char| matches!(c, '{' | '}' | ',') || c.is_ascii_whitespace())
        .filter(|part| !part.is_empty());
    let mut floats = [0.0; N];
    for number in &mut floats {
        *number = parts.next()?.parse::<f32>().ok()?;
        if !number.is_finite() {
            return None;
        }
    }
    parts.next().is_none().then_some(floats)
}

fn normalize_quad_order(mut points: [[f32; 2]; 4]) -> Option<[f32; 8]> {
    // Older Skim versions could write the far edge in the opposite direction.
    let [x0, y0] = points[0];
    let [x1, y1] = points[1];
    let [x2, y2] = points[2];
    let [x3, y3] = points[3];
    let direction = (x1 - x0) * (x3 - x2) + (y1 - y0) * (y3 - y2);
    if direction < 0.0 {
        points.swap(2, 3);
    }
    let [x2, y2] = points[2];
    let cross = (x1 - x0) * (y2 - y0) - (y1 - y0) * (x2 - x0);
    if !cross.is_finite() || cross == 0.0 {
        return None;
    }
    // Retain the reading direction. A PDF's positive y axis points up.
    if cross > 0.0 {
        points.swap(0, 2);
        points.swap(1, 3);
    }
    let [[x0, y0], [x1, y1], [x2, y2], [x3, y3]] = points;
    Some([x0, y0, x1, y1, x2, y2, x3, y3])
}

fn rgba(components: &[f32]) -> Option<[f32; 4]> {
    if !components.iter().all(|c| (0.0..=1.0).contains(c)) {
        return None;
    }
    match *components {
        [gray] => Some([gray, gray, gray, 1.0]),
        [gray, alpha] => Some([gray, gray, gray, alpha]),
        [r, g, b] => Some([r, g, b, 1.0]),
        [r, g, b, alpha] => Some([r, g, b, alpha]),
        _ => None,
    }
}

#[cfg(target_os = "macos")]
fn rich_text_body(bytes: &[u8]) -> Option<String> {
    use objc2::AnyThread;
    use objc2::rc::autoreleasepool;
    use objc2_app_kit::NSAttributedStringAppKitDocumentFormats;
    use objc2_foundation::{NSAttributedString, NSData};

    autoreleasepool(|_| {
        let first = bytes.iter().position(|byte| !byte.is_ascii_whitespace())?;
        // Skim writes RTF when there are no attachments and flat RTFD otherwise.
        // Dispatch to these two explicit decoders on the PDF worker.
        if bytes[first..].starts_with(br"{\rtf") {
            let data = NSData::with_bytes(&bytes[first..]);
            let attributed = unsafe {
                NSAttributedString::initWithRTF_documentAttributes(
                    NSAttributedString::alloc(),
                    &data,
                    None,
                )
            }?;
            return Some(attributed.string().to_string());
        }
        let data = NSData::with_bytes(bytes);
        let attributed = unsafe {
            NSAttributedString::initWithRTFD_documentAttributes(
                NSAttributedString::alloc(),
                &data,
                None,
            )
        }?;
        // RTFD attachments are represented by U+FFFC in NSString's plain text.
        Some(attributed.string().to_string().replace('\u{fffc}', ""))
    })
}

// The headless Windows test harness still exercises the plist and archive handling.
#[cfg(not(target_os = "macos"))]
fn rich_text_body(_: &[u8]) -> Option<String> {
    None
}

#[cfg(test)]
mod tests {
    use super::*;
    use plist::Uid;

    fn string(text: &str) -> Value {
        Value::String(text.into())
    }

    fn dict(entries: impl IntoIterator<Item = (&'static str, Value)>) -> Value {
        Value::Dictionary(entries.into_iter().collect())
    }

    fn strings(entries: &[&str]) -> Value {
        Value::Array(entries.iter().map(|text| string(text)).collect())
    }

    fn binary(value: Value) -> Vec<u8> {
        let mut bytes = Vec::new();
        value.to_writer_binary(&mut bytes).unwrap();
        bytes
    }

    fn note_fields(title: &str, body: Vec<u8>) -> Value {
        dict([
            ("type", string("Note")),
            ("pageIndex", Value::Integer(0.into())),
            ("bounds", string("{{1, 2}, {16, 16}}")),
            ("contents", string(title)),
            ("text", Value::Data(body)),
        ])
    }

    #[test]
    fn reads_binary_skim_notes_with_relative_paths_and_legacy_quads() {
        let highlight = dict([
            ("type", string("Highlight")),
            ("pageIndex", Value::Integer(2.into())),
            ("bounds", string("{{20, 80}, {60, 12}}")),
            ("contents", string("选中文字")),
            (
                "quadrilateralPoints",
                strings(&["{0, 12}", "{60, 12}", "{60, 0}", "{0, 0}"]),
            ),
            (
                "color",
                Value::Array(vec![Value::Real(0.25), Value::Real(0.5)]),
            ),
        ]);
        let ink = dict([
            ("type", string("Ink")),
            ("pageIndex", Value::Integer(0.into())),
            ("bounds", string("{{50, -20}, {80, 40}}")),
            ("contents", string("手写笔迹")),
            (
                "pointLists",
                Value::Array(vec![
                    strings(&["{12, 15}", "{40, 30}"]),
                    strings(&["{1, 1}"]),
                ]),
            ),
        ]);
        let unsupported = dict([("type", string("Circle"))]);
        let imported =
            parse_notes(&binary(Value::Array(vec![highlight, ink, unsupported]))).unwrap();
        assert_eq!(imported.notes.len(), 2);
        assert_eq!(imported.skipped, 1);
        let highlight = &imported.notes[0];
        assert_eq!(highlight.page, 2);
        assert_eq!(highlight.kind, AnnotationKind::Highlight);
        assert_eq!(highlight.color, Some([0.25, 0.25, 0.25, 0.5]));
        assert_eq!(highlight.bounds, [20.0, 80.0, 80.0, 92.0]);
        let SkimGeometry::Markup(quads) = &highlight.geometry else {
            panic!("expected markup geometry");
        };
        assert_eq!(quads, &[[20.0, 92.0, 80.0, 92.0, 20.0, 80.0, 80.0, 80.0]]);
        let SkimGeometry::Ink(strokes) = &imported.notes[1].geometry else {
            panic!("expected ink geometry");
        };
        assert_eq!(strokes, &[vec![[62.0, -5.0], [90.0, 10.0]]]);
    }

    #[test]
    fn empty_square_is_visible_geometry() {
        let square = dict([
            ("type", string("Square")),
            ("pageIndex", Value::Integer(0.into())),
            ("bounds", string("{{0,0},{120,50}}")),
        ]);
        let imported = parse_notes(&binary(Value::Array(vec![square]))).unwrap();
        assert_eq!(imported.notes[0].kind, AnnotationKind::Rectangle);
        assert_eq!(imported.skipped, 0);
    }

    #[test]
    fn geometry_only_notes_are_imported_without_text() {
        let ink = dict([
            ("type", string("Ink")),
            ("pageIndex", Value::Integer(0.into())),
            ("bounds", string("{{50, -20}, {80, 40}}")),
            (
                "pointLists",
                Value::Array(vec![strings(&["{12, 15}", "{40, 30}"])]),
            ),
        ]);
        let blank_note = dict([
            ("type", string("Note")),
            ("pageIndex", Value::Integer(0.into())),
            ("bounds", string("{{0, 0}, {10, 10}}")),
        ]);
        let imported = parse_notes(&binary(Value::Array(vec![ink, blank_note]))).unwrap();
        assert_eq!(imported.notes.len(), 1);
        assert_eq!(imported.notes[0].kind, AnnotationKind::Ink);
        assert_eq!(imported.notes[0].text, "");
        // 空白便笺（无文本、仅矩形 bounds）仍被跳过。
        assert_eq!(imported.skipped, 1);
    }

    #[test]
    fn reads_a_foundation_keyed_archive_with_attributed_text_and_color() {
        let uid = |index| Value::Uid(Uid::new(index));
        let objects = Value::Array(vec![
            string("$null"),
            dict([
                ("NS.objects", Value::Array(vec![uid(2), uid(99)])),
                ("$class", uid(15)),
            ]),
            dict([
                ("NS.keys", Value::Array((3..9).map(uid).collect())),
                ("NS.objects", Value::Array((9..15).map(uid).collect())),
                ("$class", uid(16)),
            ]),
            string("type"),
            string("pageIndex"),
            string("bounds"),
            string("contents"),
            string("text"),
            string("color"),
            string("Note"),
            Value::Integer(0.into()),
            string("{{7, 27}, {16, 16}}"),
            string("标题"),
            dict([("NSString", uid(17)), ("$class", uid(18))]),
            dict([("NSRGB", Value::Data(b"0.2 0.4 0.6 1\0".to_vec()))]),
            dict([
                ("$classname", string("NSArray")),
                ("$classes", strings(&["NSArray", "NSObject"])),
            ]),
            dict([
                ("$classname", string("NSDictionary")),
                ("$classes", strings(&["NSDictionary", "NSObject"])),
            ]),
            string("这是旧版归档便笺的正文。"),
            dict([
                ("$classname", string("NSAttributedString")),
                ("$classes", strings(&["NSAttributedString", "NSObject"])),
            ]),
        ]);
        let archive = dict([
            ("$archiver", string("NSKeyedArchiver")),
            ("$version", Value::Integer(100_000.into())),
            ("$top", dict([("root", uid(1))])),
            ("$objects", objects),
        ]);
        let imported = parse_notes(&binary(archive)).unwrap();
        assert_eq!(imported.skipped, 1);
        let [note] = imported.notes.as_slice() else {
            panic!("expected one note");
        };
        assert_eq!(note.text, "标题\n\n这是旧版归档便笺的正文。");
        assert_eq!(note.color, Some([0.2, 0.4, 0.6, 1.0]));
        assert_eq!(note.bounds, [7.0, 27.0, 23.0, 43.0]);
    }

    #[test]
    fn unreadable_note_bodies_preserve_the_title_without_importing_blank_notes() {
        let corrupted = b"not an RTFD document".to_vec();
        let bytes = binary(Value::Array(vec![
            note_fields("题目", corrupted.clone()),
            note_fields("", corrupted),
            note_fields("只有标题", Vec::new()),
        ]));
        let imported = parse_notes(&bytes).unwrap();
        assert_eq!(imported.notes.len(), 2);
        assert_eq!(imported.notes[0].text, "题目");
        assert_eq!(imported.notes[1].text, "只有标题");
        assert_eq!(imported.skipped, 1);
        assert_eq!(imported.unreadable_bodies, 2);
        assert!(parse_notes(b"not a property list").is_err());
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn imports_rtf_code_pages_unicode_fallback_and_paragraphs() {
        let cp_1252 = br"{\rtf1\ansi\ansicpg1252\deff0{\fonttbl{\f0\fnil\fcharset0 Helvetica;}}\f0 \'93Hi\'94 \'80\par\uc1\u20013?\u25991? \u-10179?\u-8704?}";
        let cp_1251 = br"{\rtf1\ansi\ansicpg1251\deff0{\fonttbl{\f0\fnil\fcharset204 Arial;}}\f0 \'cf\'f0\'e8\'e2\'e5\'f2}";
        let bytes = binary(Value::Array(vec![
            note_fields("题目", cp_1252.to_vec()),
            note_fields("", cp_1251.to_vec()),
        ]));
        let imported = parse_notes(&bytes).unwrap();
        assert_eq!(imported.notes[0].text.trim_end(), "题目\n\n“Hi” €\n中文 😀");
        assert_eq!(imported.notes[1].text.trim_end(), "Привет");
        assert_eq!(imported.skipped, 0);
        assert_eq!(imported.unreadable_bodies, 0);
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn imports_the_text_on_both_sides_of_a_flat_rtfd_attachment() {
        use objc2::AnyThread;
        use objc2::rc::autoreleasepool;
        use objc2_app_kit::{
            NSAttributedStringAppKitDocumentFormats, NSAttributedStringAttachmentConveniences,
            NSTextAttachment,
        };
        use objc2_foundation::{
            NSAttributedString, NSData, NSDictionary, NSFileWrapper, NSMutableAttributedString,
            NSRange, NSString,
        };

        let rtfd = autoreleasepool(|_| {
            let content = NSMutableAttributedString::initWithString(
                NSMutableAttributedString::alloc(),
                &NSString::from_str("附件前 "),
            );
            let attached_data = NSData::with_bytes(b"sample attachment");
            let wrapper =
                NSFileWrapper::initRegularFileWithContents(NSFileWrapper::alloc(), &attached_data);
            wrapper.setPreferredFilename(Some(&NSString::from_str("sample.txt")));
            let attachment =
                NSTextAttachment::initWithFileWrapper(NSTextAttachment::alloc(), Some(&wrapper));
            content.appendAttributedString(&NSAttributedString::attributedStringWithAttachment(
                &attachment,
            ));
            content.appendAttributedString(&NSAttributedString::initWithString(
                NSAttributedString::alloc(),
                &NSString::from_str(" 附件后"),
            ));
            let attributes = NSDictionary::new();
            unsafe {
                content.RTFDFromRange_documentAttributes(
                    NSRange::new(0, content.length()),
                    &attributes,
                )
            }
            .expect("AppKit should encode the attached file as flat RTFD")
            .to_vec()
        });
        let bytes = binary(Value::Array(vec![note_fields("", rtfd)]));
        let imported = parse_notes(&bytes).unwrap();
        let plain = imported.notes[0]
            .text
            .split_whitespace()
            .collect::<Vec<_>>();
        assert_eq!(plain, ["附件前", "附件后"]);
        assert_eq!(imported.skipped, 0);
        assert_eq!(imported.unreadable_bodies, 0);
    }
}
