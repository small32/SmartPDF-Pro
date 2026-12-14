//! PDF 编辑会话。所有 MuPDF 对象都留在负责文档的工作线程中。

use std::collections::btree_map::Entry as MapEntry;
use std::collections::{BTreeMap, BTreeSet};
use std::sync::Arc;

use mupdf::color::AnnotationColor;
use mupdf::pdf::{
    AnnotationFlags, PdfAnnotation, PdfAnnotationType, PdfDocument, PdfPage, PdfWriteOptions,
    Permission, WidgetType,
};
use mupdf::{Matrix, Point, Quad, Rect};
use tempfile::TempPath;

use crate::page_edit::{self, PageEdit};
use crate::skim_notes::{SkimGeometry, SkimImport, SkimNote};

/// mupdf-sys 构建时固定启用 TOFU_CJK，内置 CJK 字体没有编入库中。MuPDF 合成
/// FreeText 外观流遇到汉字时找不到字形，会静默放弃（只留下 warning），另存后
/// 批注没有 /AP，文字不可见。注册字体加载器，让 MuPDF 从系统字体取得字形。
struct SystemCjkFontLoader;

const CJK_FONT_PATHS: &[&str] = &[
    "/System/Library/Fonts/PingFang.ttc",
    "/System/Library/Fonts/STHeiti Light.ttc",
    "/System/Library/Fonts/Supplemental/Songti.ttc",
    "/Library/Fonts/Arial Unicode.ttf",
    "/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc",
];

static CJK_FONT_DATA: std::sync::OnceLock<Option<Vec<u8>>> = std::sync::OnceLock::new();

impl mupdf::FontLoader for SystemCjkFontLoader {
    fn load_cjk_font(
        &self,
        _name: &str,
        _ordering: mupdf::CjkFontOrdering,
        _serif: bool,
    ) -> Option<mupdf::Font> {
        // 逐个尝试：某些路径可能是 0 字节占位文件或损坏字体，读取成功不等于能解析。
        CJK_FONT_DATA
            .get_or_init(|| {
                CJK_FONT_PATHS
                    .iter()
                    .filter_map(|path| std::fs::read(path).ok())
                    .find(|data| mupdf::Font::from_bytes("SmartPdfCjk", data).is_ok())
            })
            .as_ref()
            .and_then(|data| mupdf::Font::from_bytes("SmartPdfCjk", data).ok())
    }
}

fn ensure_cjk_font_loader() {
    static ONCE: std::sync::Once = std::sync::Once::new();
    ONCE.call_once(|| mupdf::set_font_loader(SystemCjkFontLoader));
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum AnnotationKind {
    Note,
    Rectangle,
    Highlight,
    Underline,
    StrikeOut,
    Ink,
    FreeText,
}

impl AnnotationKind {
    pub fn has_editable_bounds(self) -> bool {
        matches!(self, Self::Note | Self::Rectangle | Self::FreeText)
    }

    fn is_markup(self) -> bool {
        matches!(self, Self::Highlight | Self::Underline | Self::StrikeOut)
    }
}

#[derive(Clone, Debug)]
pub struct Annotation {
    pub id: u64,
    pub page: usize,
    pub kind: AnnotationKind,
    /// MuPDF 页面坐标，左上角和右下角。
    pub rect: [f32; 4],
    pub display_rect: [f32; 4],
    pub hit_geometry: AnnotationHitGeometry,
    pub text: String,
}

impl Annotation {
    pub fn edit_bounds(&self) -> [f32; 4] {
        if self.kind == AnnotationKind::Note {
            self.display_rect
        } else {
            self.rect
        }
    }
}

#[derive(Clone, Debug, PartialEq)]
pub enum AnnotationHitGeometry {
    Bounds,
    Quads(Arc<[[f32; 8]]>),
    Ink {
        strokes: Arc<[Vec<[f32; 2]>]>,
        radius: f32,
    },
}

#[derive(Clone, Debug)]
pub enum AnnotationCommand {
    Add {
        page: usize,
        kind: AnnotationKind,
        rect: [f32; 4],
        text: String,
    },
    AddMarkup {
        page: usize,
        kind: AnnotationKind,
        /// MuPDF 页面坐标，顶边左/右、底边左/右。
        quads: Vec<[f32; 8]>,
        text: String,
    },
    AddInk {
        page: usize,
        strokes: Vec<Vec<[f32; 2]>>,
    },
    Update {
        id: u64,
        rect: [f32; 4],
        text: String,
    },
    Delete {
        id: u64,
    },
    Undo,
    Redo,
}

#[derive(Clone, Debug, Default)]
pub struct AnnotationState {
    pub items: Vec<Annotation>,
    pub can_undo: bool,
    pub can_redo: bool,
    pub dirty: bool,
}

#[derive(Clone, Debug)]
pub(crate) struct PageChange {
    pub old_to_new: Vec<Option<usize>>,
    pub page_sizes: Vec<(f32, f32)>,
}

pub(crate) struct SkimImportReport {
    pub imported: usize,
    pub skipped: usize,
}

struct Entry {
    annotation: Annotation,
    /// PDF 对象号只对当前打开的 MuPDF 文档有效，重放时重新取得。
    xref: i32,
}

enum AddGeometry {
    Rect(Rect),
    NoteAt(Rect),
    Markup(Vec<Quad>),
    Ink(Vec<Vec<Point>>),
}

enum Edit {
    Add {
        id: u64,
        page: usize,
        kind: AnnotationKind,
        geometry: AddGeometry,
        text: String,
        color: Option<[f32; 4]>,
    },
    Update {
        id: u64,
        rect: [f32; 4],
        text: String,
    },
    Delete(u64),
}

struct Revision {
    number: u64,
    edit: RevisionEdit,
}

enum RevisionEdit {
    Annotation(Edit),
    ImportedAnnotations(Vec<Edit>),
    Pages(PageRevision),
}

struct PageRevision {
    checkpoint: TempPath,
    annotation_ids: BTreeMap<(usize, i32), u64>,
    old_to_new: Vec<Option<usize>>,
}

struct EditableDocument {
    pdf: PdfDocument,
    entries: Vec<Entry>,
}

pub(crate) struct PdfEditor {
    original: Arc<[u8]>,
    document: EditableDocument,
    history: Vec<Revision>,
    cursor: usize,
    sequence: u64,
    saved_revision: u64,
}

impl PdfEditor {
    #[cfg(test)]
    pub(crate) fn open(bytes: &[u8]) -> Result<Self, String> {
        Self::open_shared(Arc::from(bytes))
    }

    pub(crate) fn open_shared(original: Arc<[u8]>) -> Result<Self, String> {
        ensure_cjk_font_loader();
        let document = EditableDocument::open(&original)?;
        // 已有批注和新批注使用同一递增序列，在工作会话中维持独立于 xref 的 ID。
        let sequence = document.entries.len() as u64;
        Ok(Self {
            original,
            document,
            history: Vec::new(),
            cursor: 0,
            sequence,
            saved_revision: 0,
        })
    }

    pub(crate) fn pdf(&self) -> &PdfDocument {
        &self.document.pdf
    }

    fn current_revision(&self) -> u64 {
        if self.cursor == 0 {
            0
        } else {
            self.history[self.cursor - 1].number
        }
    }

    pub(crate) fn state(&self) -> AnnotationState {
        let mut items: Vec<_> = self
            .document
            .entries
            .iter()
            .map(|entry| entry.annotation.clone())
            .collect();
        items.sort_by_key(|item| (item.page, item.id));
        AnnotationState {
            items,
            can_undo: self.cursor > 0,
            can_redo: self.cursor < self.history.len(),
            dirty: self.current_revision() != self.saved_revision,
        }
    }

    pub(crate) fn has_edits(&self) -> bool {
        self.cursor != 0
    }

    pub(crate) fn mark_saved(&mut self) {
        self.saved_revision = self.current_revision();
    }

    pub(crate) fn snapshot(&self) -> Result<Vec<u8>, String> {
        match self.history[..self.cursor].last() {
            None => return Ok(self.original.to_vec()),
            Some(Revision {
                edit: RevisionEdit::Pages(revision),
                ..
            }) => return std::fs::read(&revision.checkpoint).map_err(checkpoint_error),
            _ => {}
        }
        let mut bytes = Vec::new();
        // 删除批注只解除页面引用，导出时清除孤立对象并保留现有对象号。
        let mut options = PdfWriteOptions::default();
        options.set_garbage_level(1);
        self.pdf()
            .write_to_with_options(&mut bytes, options)
            .map_err(pdf_error)?;
        Ok(bytes)
    }

    pub(crate) fn apply(
        &mut self,
        command: AnnotationCommand,
    ) -> Result<Option<PageChange>, String> {
        let number = self.sequence + 1;
        let edit = match command {
            AnnotationCommand::Undo if self.cursor > 0 => {
                return self.restore(self.cursor - 1);
            }
            AnnotationCommand::Redo if self.cursor < self.history.len() => {
                return self.restore(self.cursor + 1);
            }
            AnnotationCommand::Undo | AnnotationCommand::Redo => return Ok(None),
            AnnotationCommand::Add {
                page,
                kind,
                rect,
                text,
            } => {
                if !kind.has_editable_bounds() {
                    return Err("这种批注需要文字选区或画笔轨迹".into());
                }
                let rect = input_rect(rect)?;
                Edit::Add {
                    id: number,
                    page,
                    kind,
                    geometry: if kind == AnnotationKind::Note {
                        AddGeometry::NoteAt(rect)
                    } else {
                        AddGeometry::Rect(rect)
                    },
                    text,
                    color: None,
                }
            }
            AnnotationCommand::AddMarkup {
                page,
                kind,
                quads,
                text,
            } => {
                if !kind.is_markup() {
                    return Err("这种批注不支持文字选区".into());
                }
                Edit::Add {
                    id: number,
                    page,
                    kind,
                    geometry: AddGeometry::Markup(input_quads(quads)?),
                    text,
                    color: None,
                }
            }
            AnnotationCommand::AddInk { page, strokes } => Edit::Add {
                id: number,
                page,
                kind: AnnotationKind::Ink,
                geometry: AddGeometry::Ink(input_strokes(strokes)?),
                text: String::new(),
                color: None,
            },
            AnnotationCommand::Update { id, rect, text } => Edit::Update { id, rect, text },
            AnnotationCommand::Delete { id } => Edit::Delete(id),
        };

        // 校验失败发生在修改之前。只有原生写入报错时才需要重建旧状态。
        if !self.document.check(&edit)? {
            return Ok(None);
        }
        if let Err(error) = self.document.apply(&edit) {
            self.document = self
                .document_at(self.cursor)
                .map_err(|rollback| format!("{error}；恢复编辑状态也失败：{rollback}"))?;
            return Err(error);
        }
        self.push_revision(number, RevisionEdit::Annotation(edit));
        self.sequence = number;
        Ok(None)
    }

    pub(crate) fn import_skim_notes(
        &mut self,
        import: SkimImport,
    ) -> Result<SkimImportReport, String> {
        let mut skipped = import.skipped;
        let page_count = self.document.page_count()?;
        let mut matrices = BTreeMap::new();
        let mut edits = Vec::new();
        let number = self.sequence + 1;
        for note in import.notes {
            if note.page >= page_count || check_text(&note.text).is_err() {
                skipped += 1;
                continue;
            }
            let matrix = match matrices.entry(note.page) {
                MapEntry::Occupied(entry) => entry.into_mut(),
                MapEntry::Vacant(entry) => entry.insert(
                    self.document
                        .load_page(note.page)?
                        .ctm()
                        .map_err(pdf_error)?,
                ),
            };
            match skim_edit(note, number + edits.len() as u64, matrix) {
                Ok(edit) => edits.push(edit),
                Err(_) => skipped += 1,
            }
        }

        let imported = edits.len();
        if imported > 0 {
            let mut draft = self.document_at(self.cursor)?;
            for edit in &edits {
                draft.apply(edit)?;
            }
            self.document = draft;
            self.push_revision(number, RevisionEdit::ImportedAnnotations(edits));
            self.sequence += imported as u64;
        }
        Ok(SkimImportReport { imported, skipped })
    }

    pub(crate) fn apply_page_edit(
        &mut self,
        operation: PageEdit,
    ) -> Result<Option<PageChange>, String> {
        let old_count = self.document.page_count()?;
        if matches!(&operation, PageEdit::Reorder { order } if order.iter().copied().eq(0..old_count))
        {
            return Ok(None);
        }
        let mut draft = self.document_at(self.cursor)?;
        let (mut old_to_new, insert_at) = page_mapping(&operation, old_count)?;
        page_edit::apply_page_edit(&mut draft.pdf, operation)?;
        if let Some(at) = insert_at {
            let added = draft.page_count()? - old_count;
            for index in old_to_new
                .iter_mut()
                .flatten()
                .filter(|index| **index >= at)
            {
                *index += added;
            }
        }

        let previous_ids: BTreeMap<_, _> = draft
            .entries
            .iter()
            .filter_map(|entry| {
                let page = old_to_new[entry.annotation.page]?;
                Some(((page, entry.xref), entry.annotation.id))
            })
            .collect();
        let mut checkpoint = tempfile::Builder::new()
            .suffix(".pdf")
            .tempfile()
            .map_err(checkpoint_error)?;
        let mut options = PdfWriteOptions::default();
        // 清除已删除页的无引用对象，同时让仍在使用的 PDF 对象保留编号。
        options.set_garbage_level(1);
        draft
            .pdf
            .write_to_with_options(checkpoint.as_file_mut(), options)
            .map_err(pdf_error)?;
        // Historical revisions only need their paths. MuPDF opens the active one on demand.
        let checkpoint = checkpoint.into_temp_path();

        let mut document = EditableDocument::open_checkpoint(&checkpoint)?;
        let page_sizes = document.page_sizes()?;
        let number = self.sequence + 1;
        let mut sequence = number;
        let mut annotation_ids = BTreeMap::new();
        for entry in &mut document.entries {
            let key = (entry.annotation.page, entry.xref);
            entry.annotation.id = previous_ids.get(&key).copied().unwrap_or_else(|| {
                sequence += 1;
                sequence
            });
            annotation_ids.insert(key, entry.annotation.id);
        }

        self.document = document;
        self.push_revision(
            number,
            RevisionEdit::Pages(PageRevision {
                checkpoint,
                annotation_ids,
                old_to_new: old_to_new.clone(),
            }),
        );
        self.sequence = sequence;
        Ok(Some(PageChange {
            old_to_new,
            page_sizes,
        }))
    }

    pub(crate) fn extract_pages(&self, pages: &[usize]) -> Result<Vec<u8>, String> {
        page_edit::extract_pages(self.pdf(), pages)
    }

    fn push_revision(&mut self, number: u64, edit: RevisionEdit) {
        self.history.truncate(self.cursor);
        self.history.push(Revision { number, edit });
        self.cursor = self.history.len();
    }

    fn restore(&mut self, cursor: usize) -> Result<Option<PageChange>, String> {
        let document = self.document_at(cursor)?;
        let change = match &self.history[self.cursor.min(cursor)].edit {
            RevisionEdit::Pages(revision) => {
                let old_to_new = if cursor < self.cursor {
                    let mut reverse = vec![None; self.document.page_count()?];
                    for (old, new) in revision.old_to_new.iter().enumerate() {
                        if let Some(new) = new {
                            reverse[*new] = Some(old);
                        }
                    }
                    reverse
                } else {
                    revision.old_to_new.clone()
                };
                Some(PageChange {
                    old_to_new,
                    page_sizes: document.page_sizes()?,
                })
            }
            RevisionEdit::Annotation(_) | RevisionEdit::ImportedAnnotations(_) => None,
        };
        self.document = document;
        self.cursor = cursor;
        Ok(change)
    }

    fn document_at(&self, cursor: usize) -> Result<EditableDocument, String> {
        // 从最近的磁盘检查点恢复页面，再重放普通批注。
        let history = &self.history[..cursor];
        let mut start = 0;
        let mut document = match history
            .iter()
            .enumerate()
            .rfind(|(_, revision)| matches!(revision.edit, RevisionEdit::Pages(_)))
        {
            Some((
                index,
                Revision {
                    edit: RevisionEdit::Pages(revision),
                    ..
                },
            )) => {
                start = index + 1;
                let mut document = EditableDocument::open_checkpoint(&revision.checkpoint)?;
                for entry in &mut document.entries {
                    entry.annotation.id = *revision
                        .annotation_ids
                        .get(&(entry.annotation.page, entry.xref))
                        .ok_or("无法恢复该 PDF 版本的批注")?;
                }
                document
            }
            _ => EditableDocument::open(&self.original)?,
        };
        for revision in &history[start..] {
            match &revision.edit {
                RevisionEdit::Annotation(edit) => document.apply(edit)?,
                RevisionEdit::ImportedAnnotations(edits) => {
                    for edit in edits {
                        document.apply(edit)?;
                    }
                }
                RevisionEdit::Pages(_) => {}
            }
        }
        Ok(document)
    }
}

fn skim_edit(note: SkimNote, id: u64, matrix: &Matrix) -> Result<Edit, String> {
    // Skim 存的是 PDF 原始用户坐标，MuPDF 批注接口用旋转、裁剪后的页面坐标。
    let transform = |[x, y]: [f32; 2]| {
        let point = Point::new(x, y).transform(matrix);
        [point.x, point.y]
    };
    let geometry = match note.geometry {
        SkimGeometry::Bounds if note.kind.has_editable_bounds() => {
            let rect = input_rect(note.bounds)?.transform(matrix);
            AddGeometry::Rect(input_rect([rect.x0, rect.y0, rect.x1, rect.y1])?)
        }
        SkimGeometry::Markup(quads) if note.kind.is_markup() => {
            let quads = quads
                .into_iter()
                .map(|[ulx, uly, urx, ury, llx, lly, lrx, lry]| {
                    let [ulx, uly] = transform([ulx, uly]);
                    let [urx, ury] = transform([urx, ury]);
                    let [llx, lly] = transform([llx, lly]);
                    let [lrx, lry] = transform([lrx, lry]);
                    [ulx, uly, urx, ury, llx, lly, lrx, lry]
                })
                .collect();
            AddGeometry::Markup(input_quads(quads)?)
        }
        SkimGeometry::Ink(strokes) if note.kind == AnnotationKind::Ink => {
            let strokes = strokes
                .into_iter()
                .map(|stroke| stroke.into_iter().map(transform).collect())
                .collect();
            AddGeometry::Ink(input_strokes(strokes)?)
        }
        _ => return Err("批注的类型与坐标不匹配".into()),
    };
    let color = note
        .color
        .filter(|rgba| rgba.iter().all(|value| (0.0..=1.0).contains(value)))
        .filter(|rgba| note.kind != AnnotationKind::FreeText || rgba[3] > 0.0);
    Ok(Edit::Add {
        id,
        page: note.page,
        kind: note.kind,
        geometry,
        text: note.text,
        color,
    })
}

fn page_mapping(
    operation: &PageEdit,
    old_count: usize,
) -> Result<(Vec<Option<usize>>, Option<usize>), String> {
    let mut old_to_new: Vec<_> = (0..old_count).map(Some).collect();
    let mut insert_at = None;
    match operation {
        PageEdit::Reorder { order } => {
            for (new, &old) in order.iter().enumerate() {
                let slot = old_to_new.get_mut(old).ok_or("页码超出范围")?;
                *slot = Some(new);
            }
        }
        PageEdit::Delete { pages } => {
            let pages: BTreeSet<_> = pages.iter().copied().collect();
            let mut kept = 0;
            for (old, new) in old_to_new.iter_mut().enumerate() {
                if pages.contains(&old) {
                    *new = None;
                } else {
                    *new = Some(kept);
                    kept += 1;
                }
            }
        }
        PageEdit::Merge { at, .. } => insert_at = Some(*at),
        PageEdit::Rotate { .. } | PageEdit::Crop { .. } => {}
    }
    Ok((old_to_new, insert_at))
}

fn pdf_error(error: mupdf::Error) -> String {
    error.to_string()
}

fn checkpoint_error(error: std::io::Error) -> String {
    format!("无法读取或保存页面编辑的临时版本：{error}")
}

fn has_signed_form_field(pdf: &PdfDocument) -> Result<bool, mupdf::Error> {
    let Some(form) = pdf.catalog()?.get_dict("AcroForm")? else {
        return Ok(false);
    };
    let Some(fields) = form.get_dict("Fields")? else {
        return Ok(false);
    };
    let mut pending = vec![fields];
    let mut visited = BTreeSet::new();
    while let Some(fields) = pending.pop() {
        for field in fields.array_iter()? {
            let field = field?;
            let xref = field.as_indirect()?;
            if xref > 0 && !visited.insert(xref) {
                continue;
            }
            // Approval signatures may belong to fields without a page widget.
            if let Some(field_type) = field.get_dict_inheritable("FT")?
                && field_type.as_name()? == b"Sig"
                && let Some(value) = field.get_dict_inheritable("V")?
                && value.is_dict()?
            {
                return Ok(true);
            }
            if let Some(kids) = field.get_dict("Kids")? {
                // 防御性去重：Kids 数组通常为直接对象，但间接 Kids 可能被
                // 共享或成环引用；xref 编号全局唯一，与 field 共用同一
                // visited 不会误伤。
                let kids_xref = kids.as_indirect()?;
                if kids_xref <= 0 || visited.insert(kids_xref) {
                    pending.push(kids);
                }
            }
        }
    }
    Ok(false)
}

impl EditableDocument {
    fn open(bytes: &[u8]) -> Result<Self, String> {
        Self::read(PdfDocument::from_bytes(bytes).map_err(pdf_error)?)
    }

    fn open_checkpoint(path: &std::path::Path) -> Result<Self, String> {
        #[cfg(windows)]
        let path = path.to_str().ok_or("临时版本路径不是有效的 UTF-8")?;
        Self::read(PdfDocument::open(path).map_err(pdf_error)?)
    }

    fn read(pdf: PdfDocument) -> Result<Self, String> {
        if pdf.needs_password().map_err(pdf_error)?
            || pdf
                .trailer()
                .and_then(|trailer| trailer.get_dict("Encrypt"))
                .map_err(pdf_error)?
                .is_some()
        {
            return Err("暂不支持编辑加密 PDF".into());
        }
        if !pdf.permissions().contains(Permission::ANNOTATE) {
            return Err("该 PDF 不允许编辑批注".into());
        }
        if let Some(perms) = pdf
            .catalog()
            .and_then(|catalog| catalog.get_dict("Perms"))
            .map_err(pdf_error)?
            && perms.get_dict("DocMDP").map_err(pdf_error)?.is_some()
        {
            return Err("暂不支持编辑已签名的 PDF".into());
        }
        if has_signed_form_field(&pdf).map_err(pdf_error)? {
            return Err("暂不支持编辑已签名的 PDF".into());
        }
        let mut entries = Vec::new();
        for page_number in 0..pdf.page_count().map_err(pdf_error)? {
            let page = pdf.load_pdf_page(page_number).map_err(pdf_error)?;
            for widget in page.widgets() {
                if widget.r#type().map_err(pdf_error)? == WidgetType::Signature
                    && widget.is_signed().map_err(pdf_error)?
                {
                    return Err("暂不支持编辑已签名的 PDF".into());
                }
            }
            for object in page.annotations() {
                let kind = match object.r#type().map_err(pdf_error)? {
                    PdfAnnotationType::Text => AnnotationKind::Note,
                    PdfAnnotationType::Square => AnnotationKind::Rectangle,
                    PdfAnnotationType::Highlight => AnnotationKind::Highlight,
                    PdfAnnotationType::Underline => AnnotationKind::Underline,
                    PdfAnnotationType::StrikeOut => AnnotationKind::StrikeOut,
                    PdfAnnotationType::Ink => AnnotationKind::Ink,
                    PdfAnnotationType::FreeText => AnnotationKind::FreeText,
                    _ => continue,
                };
                // 没有有效对象号的批注仍会被渲染并原样保留，不能通过编辑器修改。
                let Ok(xref) = object.xref() else { continue };
                if xref <= 0 {
                    continue;
                }
                let annotation = annotation_info(
                    &object,
                    &page,
                    entries.len() as u64 + 1,
                    page_number as usize,
                    kind,
                )?;
                entries.push(Entry { annotation, xref });
            }
        }
        Ok(Self { pdf, entries })
    }

    fn load_page(&self, page: usize) -> Result<PdfPage, String> {
        let number = i32::try_from(page).map_err(|_| "页码超出范围".to_string())?;
        if number >= self.pdf.page_count().map_err(pdf_error)? {
            return Err("页码超出范围".into());
        }
        self.pdf.load_pdf_page(number).map_err(pdf_error)
    }

    fn page_count(&self) -> Result<usize, String> {
        self.pdf
            .page_count()
            .map(|count| count as usize)
            .map_err(pdf_error)
    }

    fn page_sizes(&self) -> Result<Vec<(f32, f32)>, String> {
        (0..self.page_count()?)
            .map(|number| {
                let page = self.load_page(number)?;
                let bounds = page.bounds().map_err(pdf_error)?;
                Ok((bounds.width(), bounds.height()))
            })
            .collect()
    }

    fn find(&self, id: u64) -> Result<usize, String> {
        self.entries
            .iter()
            .position(|entry| entry.annotation.id == id)
            .ok_or_else(|| "该批注已不存在".into())
    }

    fn check(&self, edit: &Edit) -> Result<bool, String> {
        match edit {
            Edit::Add { page, text, .. } => {
                check_text(text)?;
                self.load_page(*page)?;
            }
            Edit::Update { id, rect, text } => {
                check_text(text)?;
                let entry = &self.entries[self.find(*id)?];
                let previous = &entry.annotation;
                if previous.edit_bounds() == *rect && previous.text == *text {
                    return Ok(false);
                }
                if previous.edit_bounds() != *rect {
                    if !previous.kind.has_editable_bounds() {
                        return Err("文字标记和手绘批注的位置由选区或轨迹决定".into());
                    }
                    input_rect(*rect)?;
                }
                let page = self.load_page(previous.page)?;
                check_flags(&find_object(&page, entry.xref)?, previous.text != *text)?;
            }
            Edit::Delete(id) => {
                let entry = &self.entries[self.find(*id)?];
                let page = self.load_page(entry.annotation.page)?;
                check_flags(&find_object(&page, entry.xref)?, false)?;
            }
        }
        Ok(true)
    }

    fn apply(&mut self, edit: &Edit) -> Result<(), String> {
        match edit {
            Edit::Add {
                id,
                page,
                kind,
                geometry,
                text,
                color,
            } => {
                let mut pdf_page = self.load_page(*page)?;
                let mut object = match (kind, geometry) {
                    (AnnotationKind::Note, AddGeometry::Rect(rect) | AddGeometry::NoteAt(rect)) => {
                        pdf_page.add_text_annotation(*rect, text)
                    }
                    (AnnotationKind::Rectangle, AddGeometry::Rect(rect)) => {
                        pdf_page.add_rect_annotation(*rect)
                    }
                    (AnnotationKind::FreeText, AddGeometry::Rect(rect)) => {
                        pdf_page.add_free_text_annotation(*rect, text)
                    }
                    (AnnotationKind::Highlight, AddGeometry::Markup(quads)) => {
                        pdf_page.add_highlight_annotation(quads.as_slice())
                    }
                    (AnnotationKind::Underline, AddGeometry::Markup(quads)) => {
                        pdf_page.add_underline_annotation(quads.as_slice())
                    }
                    (AnnotationKind::StrikeOut, AddGeometry::Markup(quads)) => {
                        pdf_page.add_strikeout_annotation(quads.as_slice())
                    }
                    (AnnotationKind::Ink, AddGeometry::Ink(strokes)) => pdf_page
                        .add_ink_annotation(strokes.iter().map(|stroke| stroke.iter().copied())),
                    _ => return Err("批注的类型与坐标不匹配".into()),
                }
                .map_err(pdf_error)?;
                if !text.is_empty()
                    && !matches!(kind, AnnotationKind::Note | AnnotationKind::FreeText)
                {
                    object.set_contents(text).map_err(pdf_error)?;
                }
                if let Some([red, green, blue, opacity]) = *color {
                    object
                        .set_color(AnnotationColor::Rgb { red, green, blue })
                        .map_err(pdf_error)?;
                    // Skim 文本框颜色属于背景，PDF 批注透明度则会同时淡化文字。
                    if *kind != AnnotationKind::FreeText {
                        object.set_opacity(opacity).map_err(pdf_error)?;
                    }
                }
                let flags = object.flags().map_err(pdf_error)?;
                object
                    .set_flags(flags | AnnotationFlags::IS_PRINT)
                    .map_err(pdf_error)?;
                object.update().map_err(pdf_error)?;
                if let AddGeometry::NoteAt(desired) = geometry {
                    align_note(&mut object, *desired)?;
                }
                self.entries.push(Entry {
                    annotation: annotation_info(&object, &pdf_page, *id, *page, *kind)?,
                    xref: object.xref().map_err(pdf_error)?,
                });
            }
            Edit::Update { id, rect, text } => {
                let index = self.find(*id)?;
                let entry = &self.entries[index];
                let previous = &entry.annotation;
                let page = self.load_page(previous.page)?;
                let mut object = find_object(&page, entry.xref)?;
                if previous.edit_bounds() != *rect {
                    object.set_rect(input_rect(*rect)?).map_err(pdf_error)?;
                }
                if previous.text != *text {
                    object.set_contents(text).map_err(pdf_error)?;
                }
                object.update().map_err(pdf_error)?;
                if previous.kind == AnnotationKind::Note && previous.edit_bounds() != *rect {
                    align_note(&mut object, input_rect(*rect)?)?;
                }
                self.entries[index].annotation =
                    annotation_info(&object, &page, *id, previous.page, previous.kind)?;
            }
            Edit::Delete(id) => {
                let index = self.find(*id)?;
                let entry = &self.entries[index];
                let mut page = self.load_page(entry.annotation.page)?;
                let object = find_object(&page, entry.xref)?;
                page.delete_annotation(object).map_err(pdf_error)?;
                page_edit::unlink_annotations(&self.pdf, &[entry.xref].into())
                    .map_err(pdf_error)?;
                self.entries.remove(index);
            }
        }
        Ok(())
    }
}

fn align_note(object: &mut PdfAnnotation, desired: Rect) -> Result<(), String> {
    // MuPDF displays a non-rotating sticky note at its PDF-space anchor.
    let display = object.bounds().map_err(pdf_error)?;
    let offset = [desired.x0 - display.x0, desired.y0 - display.y0];
    if offset != [0.0, 0.0] {
        let design = object.rect().map_err(pdf_error)?;
        object
            .set_rect(design.translate(offset[0], offset[1]))
            .map_err(pdf_error)?;
        object.update().map_err(pdf_error)?;
    }
    Ok(())
}

fn check_text(text: &str) -> Result<(), String> {
    if text.contains('\0') {
        return Err("批注文本包含无效字符".into());
    }
    Ok(())
}

fn input_rect(values: [f32; 4]) -> Result<Rect, String> {
    let [x0, y0, x1, y1] = values;
    if !values.into_iter().all(f32::is_finite) || x1 <= x0 || y1 <= y0 {
        return Err("批注的位置或大小无效".into());
    }
    Ok(Rect::new(x0, y0, x1, y1))
}

fn input_quads(quads: Vec<[f32; 8]>) -> Result<Vec<Quad>, String> {
    if quads.is_empty() {
        return Err("请先选择 PDF 文字".into());
    }
    quads
        .into_iter()
        .map(|quad| {
            let [ulx, uly, urx, ury, llx, lly, lrx, lry] = quad;
            let area = (urx - ulx) * (lly - uly) - (ury - uly) * (llx - ulx);
            // 与 text_selection::usable_quad 同口径：退化或近似退化的
            // 四边形不能交给 MuPDF 生成标记外观。方向翻转仍描述同一凸
            // 多边形，MuPDF 按顶点顺序绘制，不受方向影响，故不校验符号。
            if !quad.into_iter().all(f32::is_finite) || !area.is_finite() || area.abs() < 0.01 {
                return Err("文字选区的坐标无效".into());
            }
            Ok(Quad::new(
                Point::new(ulx, uly),
                Point::new(urx, ury),
                Point::new(llx, lly),
                Point::new(lrx, lry),
            ))
        })
        .collect()
}

fn input_strokes(strokes: Vec<Vec<[f32; 2]>>) -> Result<Vec<Vec<Point>>, String> {
    if strokes.is_empty() {
        return Err("请至少绘制一笔".into());
    }
    strokes
        .into_iter()
        .map(|stroke| {
            let Some(first) = stroke.first().copied() else {
                return Err("画笔轨迹需要至少两个不同的点".into());
            };
            if !stroke.iter().any(|point| *point != first) {
                return Err("画笔轨迹需要至少两个不同的点".into());
            }
            if !stroke.iter().flatten().copied().all(f32::is_finite) {
                return Err("画笔轨迹的坐标无效".into());
            }
            Ok(stroke.into_iter().map(|[x, y]| Point::new(x, y)).collect())
        })
        .collect()
}

fn annotation_info(
    object: &PdfAnnotation,
    pdf_page: &PdfPage,
    id: u64,
    page: usize,
    kind: AnnotationKind,
) -> Result<Annotation, String> {
    let rect = object.rect().map_err(pdf_error)?;
    let display = object.bounds().map_err(pdf_error)?;
    let hit_geometry = if kind.is_markup() {
        let quads = object.quad_points().map_err(pdf_error)?;
        AnnotationHitGeometry::Quads(
            quads
                .into_iter()
                .map(|Quad { ul, ur, ll, lr }| [ul.x, ul.y, ur.x, ur.y, ll.x, ll.y, lr.x, lr.y])
                .collect(),
        )
    } else if kind == AnnotationKind::Ink {
        let matrix = pdf_page.ctm().map_err(pdf_error)?;
        let width = object.border_width().map_err(pdf_error)? * matrix.a.hypot(matrix.b);
        AnnotationHitGeometry::Ink {
            strokes: object
                .ink_list()
                .map_err(pdf_error)?
                .into_iter()
                .map(|stroke| stroke.into_iter().map(|point| [point.x, point.y]).collect())
                .collect(),
            radius: width.max(0.0) * 0.5,
        }
    } else {
        AnnotationHitGeometry::Bounds
    };
    Ok(Annotation {
        id,
        page,
        kind,
        rect: [rect.x0, rect.y0, rect.x1, rect.y1],
        display_rect: [display.x0, display.y0, display.x1, display.y1],
        hit_geometry,
        text: object
            .contents()
            .map_err(pdf_error)?
            .unwrap_or_default()
            .to_string(),
    })
}

fn find_object(page: &PdfPage, xref: i32) -> Result<PdfAnnotation, String> {
    page.annotations()
        .find(|object| object.xref().ok() == Some(xref))
        .ok_or_else(|| "该批注在 PDF 页面中已不存在".into())
}

fn check_flags(object: &PdfAnnotation, changing_text: bool) -> Result<(), String> {
    let flags = object.flags().map_err(pdf_error)?;
    if flags.intersects(AnnotationFlags::IS_READ_ONLY | AnnotationFlags::IS_LOCKED)
        || (changing_text && flags.contains(AnnotationFlags::IS_LOCKED_CONTENTS))
    {
        return Err("该批注已锁定".into());
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use mupdf::Size;

    fn fixture() -> Vec<u8> {
        let mut pdf = PdfDocument::new();
        let mut page = pdf.new_page(Size::new(400.0, 600.0)).unwrap();
        let mut rect = page
            .add_rect_annotation(Rect::new(40.0, 50.0, 90.0, 100.0))
            .unwrap();
        rect.set_contents("现有框").unwrap();
        rect.set_border_width(3.0).unwrap();
        rect.update().unwrap();
        let mut unsupported = page
            .add_circle_annotation(Rect::new(100.0, 50.0, 160.0, 100.0))
            .unwrap();
        unsupported.set_contents("untouched").unwrap();
        unsupported.update().unwrap();
        let mut bytes = Vec::new();
        pdf.write_to(&mut bytes).unwrap();
        bytes
    }

    #[test]
    fn input_quads_rejects_degenerate_areas() {
        // 正常四边形（左上→右上→左下→右下）面积为正。
        assert!(input_quads(vec![[0.0, 0.0, 10.0, 0.0, 0.0, 10.0, 10.0, 10.0]]).is_ok());
        // 方向翻转仍描述同一凸四边形，MuPDF 按顶点顺序绘制，结果不变。
        assert!(input_quads(vec![[10.0, 0.0, 0.0, 0.0, 10.0, 10.0, 0.0, 10.0]]).is_ok());
        // 退化成一条线：面积为零。
        assert!(input_quads(vec![[0.0, 0.0, 10.0, 0.0, 0.0, 0.0, 10.0, 0.0]]).is_err());
        // 近似退化：与 text_selection::usable_quad 的 0.01 阈值对齐。
        assert!(input_quads(vec![[0.0, 0.0, 0.001, 0.0, 0.0, 0.001, 0.001, 0.001]]).is_err());
        // NaN 坐标必须在有限性检查处被拒绝。
        assert!(input_quads(vec![[f32::NAN, 0.0, 10.0, 0.0, 0.0, 10.0, 10.0, 10.0]]).is_err());
    }

    #[test]
    fn off_page_signature_inherits_its_type_from_the_form_field_tree() {
        let mut pdf = PdfDocument::new();
        pdf.new_page(Size::new(400.0, 600.0)).unwrap();
        let mut parent = pdf
            .add_object(&pdf.new_object_from_str("<< /FT /Sig /T (Sign) >>").unwrap())
            .unwrap();
        let mut widget = pdf
            .new_object_from_str("<< /Subtype /Widget /Rect [0 0 0 0] >>")
            .unwrap();
        widget.dict_put("Parent", parent.clone()).unwrap();
        let mut widget = pdf.add_object(&widget).unwrap();
        let mut kids = pdf.new_array().unwrap();
        kids.array_push(widget.clone()).unwrap();
        parent.dict_put("Kids", kids).unwrap();
        let mut fields = pdf.new_array().unwrap();
        fields.array_push(parent).unwrap();
        let mut form = pdf.new_dict().unwrap();
        form.dict_put("Fields", fields).unwrap();
        pdf.catalog().unwrap().dict_put("AcroForm", form).unwrap();

        let mut unsigned = Vec::new();
        pdf.write_to(&mut unsigned).unwrap();
        assert!(PdfEditor::open(&unsigned).is_ok());

        let signature = pdf
            .new_object_from_str("<< /Type /Sig /ByteRange [0 10 20 30] /Contents <0000> >>")
            .unwrap();
        widget.dict_put("V", signature).unwrap();
        let mut signed = Vec::new();
        pdf.write_to(&mut signed).unwrap();
        let loaded = PdfDocument::from_bytes(&signed).unwrap();
        assert_eq!(loaded.load_pdf_page(0).unwrap().widgets().count(), 0);
        assert!(matches!(PdfEditor::open(&signed), Err(error) if error.contains("已签名")));
    }

    #[test]
    fn note_uses_visible_bounds_and_placement_on_rotated_pages() {
        for angle in [90, 180, 270] {
            let mut pdf = PdfDocument::new();
            let mut page = pdf.new_page(Size::new(400.0, 600.0)).unwrap();
            page.set_rotation(angle).unwrap();
            let mut old = page
                .add_text_annotation(Rect::new(50.0, 50.0, 74.0, 74.0), "原有便笺")
                .unwrap();
            old.update().unwrap();
            let mut bytes = Vec::new();
            pdf.write_to(&mut bytes).unwrap();

            let mut editor = PdfEditor::open(&bytes).unwrap();
            let old = &editor.state().items[0];
            assert_ne!(old.display_rect, old.rect);
            editor
                .apply(AnnotationCommand::Add {
                    page: 0,
                    kind: AnnotationKind::Note,
                    rect: [90.0, 110.0, 114.0, 134.0],
                    text: "新便笺".into(),
                })
                .unwrap();
            let revised = PdfEditor::open(&editor.snapshot().unwrap()).unwrap();
            let anchor = revised.state().items[1].display_rect;
            assert_eq!(&anchor[..2], &[90.0, 110.0], "rotation {angle}");
            let id = editor.state().items[1].id;
            editor
                .apply(AnnotationCommand::Update {
                    id,
                    rect: [120., 160., 144., 184.],
                    text: "Moved".into(),
                })
                .unwrap();
            let moved = PdfEditor::open(&editor.snapshot().unwrap()).unwrap();
            assert_eq!(&moved.state().items[1].display_rect[..2], &[120., 160.]);
        }
    }

    #[test]
    fn page_history_keeps_checkpoints_on_disk_and_drops_abandoned_versions() {
        let mut editor = PdfEditor::open(&fixture()).unwrap();
        let spin = || PageEdit::Rotate {
            pages: vec![0],
            clockwise: true,
        };
        editor.apply_page_edit(spin()).unwrap();
        let first = editor.snapshot().unwrap();
        editor.apply_page_edit(spin()).unwrap();
        let second = editor.snapshot().unwrap();
        let RevisionEdit::Pages(revision) = &editor.history[1].edit else {
            panic!("missing page revision")
        };
        let path = revision.checkpoint.to_path_buf();
        assert_eq!(std::fs::metadata(&path).unwrap().len(), second.len() as u64);

        editor.apply(AnnotationCommand::Undo).unwrap();
        assert_eq!(editor.snapshot().unwrap(), first);
        editor.apply(AnnotationCommand::Redo).unwrap();
        assert_eq!(editor.snapshot().unwrap(), second);
        editor.apply(AnnotationCommand::Undo).unwrap();
        editor.apply_page_edit(spin()).unwrap();
        assert!(!path.exists());
    }

    #[test]
    fn snapshot_collects_deleted_notes_and_undo_restores_them() {
        let mut editor = PdfEditor::open(&fixture()).unwrap();
        let marker = "private-note-48201";
        editor
            .apply(AnnotationCommand::Add {
                page: 0,
                kind: AnnotationKind::Note,
                rect: [25.0, 30.0, 45.0, 50.0],
                text: marker.into(),
            })
            .unwrap();
        let contains = |data: &[u8]| data.windows(marker.len()).any(|w| w == marker.as_bytes());
        let original = editor.snapshot().unwrap();
        assert!(contains(&original));
        let mut editor = PdfEditor::open(&original).unwrap();
        let id = editor
            .state()
            .items
            .iter()
            .find(|a| a.text == marker)
            .unwrap()
            .id;
        editor.apply(AnnotationCommand::Delete { id }).unwrap();
        assert!(!contains(&editor.snapshot().unwrap()));
        editor.apply(AnnotationCommand::Undo).unwrap();
        assert!(contains(&editor.snapshot().unwrap()));
    }

    #[test]
    fn annotations_round_trip_without_overwriting_other_types() {
        let original = fixture();
        let mut editor = PdfEditor::open(&original).unwrap();
        let existing = editor.state().items[0].id;
        editor
            .apply(AnnotationCommand::Add {
                page: 0,
                kind: AnnotationKind::Note,
                rect: [25.0, 30.0, 45.0, 50.0],
                text: "新便笺".into(),
            })
            .unwrap();
        editor
            .apply(AnnotationCommand::Update {
                id: existing,
                rect: [40.0, 50.0, 100.0, 110.0],
                text: "改过的框".into(),
            })
            .unwrap();

        let bytes = editor.snapshot().unwrap();
        let reopened = PdfEditor::open(&bytes).unwrap();
        let state = reopened.state();
        assert_eq!(state.items.len(), 2);
        assert_eq!(state.items[0].text, "改过的框");
        assert_eq!(state.items[1].text, "新便笺");
        let page = reopened.pdf().load_pdf_page(0).unwrap();
        let mut objects = page.annotations();
        let square = objects
            .find(|a| a.r#type().unwrap() == PdfAnnotationType::Square)
            .unwrap();
        assert!((square.border_width().unwrap() - 3.0).abs() < 0.01);
        assert!(
            page.annotations()
                .any(|a| a.contents().unwrap() == Some("untouched"))
        );

        editor
            .apply(AnnotationCommand::Delete { id: existing })
            .unwrap();
        assert_eq!(editor.state().items.len(), 1);
        editor.apply(AnnotationCommand::Undo).unwrap();
        assert_eq!(editor.state().items[0].id, existing);
        assert_eq!(editor.state().items[0].text, "改过的框");
        editor.apply(AnnotationCommand::Redo).unwrap();
        assert_eq!(editor.state().items.len(), 1);
    }

    #[test]
    fn dirty_state_tracks_the_saved_edit_and_history_branches() {
        let original = fixture();
        let mut editor = PdfEditor::open(&original).unwrap();
        let id = editor.state().items[0].id;
        let change = |text: &str| AnnotationCommand::Update {
            id,
            rect: [40.0, 50.0, 90.0, 100.0],
            text: text.into(),
        };
        editor.apply(change("保存的修改")).unwrap();
        assert!(editor.state().dirty);
        editor.mark_saved();
        assert!(!editor.state().dirty && editor.has_edits());
        editor.apply(AnnotationCommand::Undo).unwrap();
        assert!(editor.state().dirty && !editor.has_edits());
        assert_eq!(editor.snapshot().unwrap(), original);
        editor.apply(AnnotationCommand::Redo).unwrap();
        assert!(!editor.state().dirty);
        editor.apply(AnnotationCommand::Undo).unwrap();
        editor.apply(change("另一条修改路径")).unwrap();
        assert!(editor.state().dirty);
        assert!(!editor.state().can_redo);
    }

    #[test]
    fn page_and_annotation_edits_share_history_and_keep_annotation_ids() {
        let mut pdf = PdfDocument::from_bytes(&fixture()).unwrap();
        pdf.new_page(Size::new(200.0, 300.0)).unwrap();
        pdf.new_page(Size::new(250.0, 350.0)).unwrap();
        let mut original = Vec::new();
        pdf.write_to(&mut original).unwrap();
        let mut editor = PdfEditor::open(&original).unwrap();
        let existing = editor.state().items[0].id;
        editor
            .apply(AnnotationCommand::Add {
                page: 2,
                kind: AnnotationKind::Rectangle,
                rect: [20.0, 40.0, 60.0, 80.0],
                text: "排序前添加".into(),
            })
            .unwrap();
        let added = editor.state().items[1].id;

        let change = editor
            .apply_page_edit(PageEdit::Reorder {
                order: vec![2, 0, 1],
            })
            .unwrap()
            .unwrap();
        assert_eq!(change.old_to_new, [Some(1), Some(2), Some(0)]);
        assert_eq!(
            change.page_sizes,
            [(250.0, 350.0), (400.0, 600.0), (200.0, 300.0)]
        );
        assert_eq!(editor.state().items[0].id, added);
        assert_eq!(editor.state().items[1].id, existing);
        editor.mark_saved();

        editor
            .apply(AnnotationCommand::Update {
                id: added,
                rect: [20.0, 40.0, 60.0, 80.0],
                text: "排序后修改".into(),
            })
            .unwrap();
        assert!(editor.state().dirty);
        assert!(editor.apply(AnnotationCommand::Undo).unwrap().is_none());
        assert!(!editor.state().dirty);
        assert_eq!(editor.state().items[0].text, "排序前添加");
        let reverse = editor.apply(AnnotationCommand::Undo).unwrap().unwrap();
        assert_eq!(reverse.old_to_new, [Some(2), Some(0), Some(1)]);
        assert_eq!(editor.state().items[1].id, added);
        assert!(editor.state().dirty);

        let checkpoint = editor.snapshot().unwrap();
        assert!(
            editor
                .apply_page_edit(PageEdit::Delete {
                    pages: vec![0, 1, 2],
                })
                .is_err()
        );
        assert_eq!(editor.snapshot().unwrap(), checkpoint);
        assert!(editor.state().can_redo);
        assert_eq!(
            editor
                .apply(AnnotationCommand::Redo)
                .unwrap()
                .unwrap()
                .old_to_new,
            change.old_to_new
        );
        assert!(!editor.state().dirty);
        assert!(editor.apply(AnnotationCommand::Redo).unwrap().is_none());
        assert_eq!(editor.state().items[0].id, added);
        assert_eq!(editor.state().items[0].text, "排序后修改");
        assert!(editor.state().dirty);
    }

    #[test]
    fn failed_validation_leaves_the_document_and_history_unchanged() {
        let original = fixture();
        let mut editor = PdfEditor::open(&original).unwrap();
        assert!(
            editor
                .apply(AnnotationCommand::Add {
                    page: 0,
                    kind: AnnotationKind::Rectangle,
                    rect: [0.0, 0.0, f32::NAN, 20.0],
                    text: String::new(),
                })
                .is_err()
        );
        let state = editor.state();
        assert_eq!(state.items.len(), 1);
        assert!(!state.can_undo && !state.dirty);
        assert_eq!(editor.snapshot().unwrap(), original);
    }

    #[test]
    fn skim_import_keeps_native_geometry_and_is_one_undo_step() {
        let mut pdf = PdfDocument::from_bytes(&fixture()).unwrap();
        let mut second = pdf.new_page(Size::new(400.0, 500.0)).unwrap();
        second
            .set_crop_box(Rect::new(30.0, 70.0, 350.0, 430.0))
            .unwrap();
        second.set_rotation(90).unwrap();
        let mut original = Vec::new();
        pdf.write_to(&mut original).unwrap();
        let mut editor = PdfEditor::open(&original).unwrap();
        let existing = editor.state().items[0].id;
        let bounds = [45.0, 115.0, 95.0, 165.0];
        let note = |page, kind, geometry, color, text: &str| SkimNote {
            page,
            kind,
            bounds,
            geometry,
            color,
            text: text.into(),
        };
        let imported = editor
            .import_skim_notes(SkimImport {
                notes: vec![
                    note(
                        0,
                        AnnotationKind::Note,
                        SkimGeometry::Bounds,
                        None,
                        "迁移便笺",
                    ),
                    note(
                        1,
                        AnnotationKind::Rectangle,
                        SkimGeometry::Bounds,
                        None,
                        "旋转页矩形",
                    ),
                    note(
                        1,
                        AnnotationKind::Highlight,
                        SkimGeometry::Markup(vec![[
                            45.0, 165.0, 95.0, 165.0, 45.0, 152.0, 95.0, 152.0,
                        ]]),
                        Some([0.0, 1.0, 0.0, 0.5]),
                        "文字标记",
                    ),
                    note(
                        1,
                        AnnotationKind::Ink,
                        SkimGeometry::Ink(vec![vec![[70.0, 120.0], [75.0, 140.0], [90.0, 150.0]]]),
                        None,
                        "手绘",
                    ),
                    note(
                        1,
                        AnnotationKind::FreeText,
                        SkimGeometry::Bounds,
                        Some([0.0; 4]),
                        "透明背景",
                    ),
                    note(
                        9,
                        AnnotationKind::Note,
                        SkimGeometry::Bounds,
                        None,
                        "缺失页",
                    ),
                ],
                skipped: 2,
                unreadable_bodies: 0,
            })
            .unwrap();
        assert_eq!((imported.imported, imported.skipped), (5, 3));
        assert!(editor.state().dirty);
        let ids: Vec<_> = editor.state().items.iter().map(|item| item.id).collect();

        let reopened = PdfEditor::open(&editor.snapshot().unwrap()).unwrap();
        let page = reopened.pdf().load_pdf_page(1).unwrap();
        let numbers = |object: &PdfAnnotation, key| {
            object
                .object()
                .get_dict(key)
                .unwrap()
                .unwrap()
                .array_iter()
                .unwrap()
                .map(|value| value.unwrap().as_float().unwrap())
                .collect::<Vec<_>>()
        };
        for annotation in page.annotations() {
            assert!(
                annotation
                    .flags()
                    .unwrap()
                    .contains(AnnotationFlags::IS_PRINT)
            );
            match annotation.r#type().unwrap() {
                PdfAnnotationType::Square => {
                    // MuPDF 扩大 /Rect 以容纳默认边框的外沿。
                    assert_eq!(numbers(&annotation, "Rect"), [44.0, 114.0, 96.0, 166.0]);
                }
                PdfAnnotationType::Highlight => {
                    assert_eq!(
                        numbers(&annotation, "QuadPoints"),
                        [45.0, 165.0, 95.0, 165.0, 45.0, 152.0, 95.0, 152.0]
                    );
                    assert_eq!(annotation.opacity().unwrap(), 0.5);
                    assert_eq!(
                        annotation.color().unwrap(),
                        Some(AnnotationColor::Rgb {
                            red: 0.0,
                            green: 1.0,
                            blue: 0.0,
                        })
                    );
                }
                PdfAnnotationType::Ink => {
                    assert_eq!(annotation.contents().unwrap(), Some("手绘"));
                    let strokes = annotation.object().get_dict("InkList").unwrap().unwrap();
                    let points = strokes.get_array(0).unwrap().unwrap();
                    let points: Vec<_> = points
                        .array_iter()
                        .unwrap()
                        .map(|value| value.unwrap().as_float().unwrap())
                        .collect();
                    assert_eq!(points, [70.0, 120.0, 75.0, 140.0, 90.0, 150.0]);
                }
                PdfAnnotationType::FreeText => {
                    assert_eq!(annotation.contents().unwrap(), Some("透明背景"));
                    assert_eq!(annotation.color().unwrap(), None);
                    assert_eq!(annotation.opacity().unwrap(), 1.0);
                }
                kind => panic!("unexpected annotation type {kind:?}"),
            }
        }

        editor.apply(AnnotationCommand::Undo).unwrap();
        let before = editor.state();
        assert_eq!(before.items.len(), 1);
        assert_eq!(before.items[0].id, existing);
        assert!(!before.dirty);
        let empty = editor
            .import_skim_notes(SkimImport {
                notes: vec![note(
                    9,
                    AnnotationKind::Note,
                    SkimGeometry::Bounds,
                    None,
                    "缺失页",
                )],
                skipped: 0,
                unreadable_bodies: 0,
            })
            .unwrap();
        assert_eq!((empty.imported, empty.skipped), (0, 1));
        assert!(editor.state().can_redo);
        editor.apply(AnnotationCommand::Redo).unwrap();
        assert_eq!(
            editor
                .state()
                .items
                .iter()
                .map(|item| item.id)
                .collect::<Vec<_>>(),
            ids
        );
    }

    #[test]
    fn page_geometry_changes_update_annotation_coordinates_on_reopen_and_undo() {
        let original = fixture();
        let mut editor = PdfEditor::open(&original).unwrap();
        let before = editor.state().items.remove(0);
        editor
            .apply_page_edit(PageEdit::Crop {
                page: 0,
                rect: [10.0, 20.0, 190.0, 280.0],
            })
            .unwrap();
        let cropped = editor.state().items.remove(0);
        assert_eq!(cropped.id, before.id);
        let [x0, y0, x1, y1] = before.rect;
        assert_eq!(cropped.rect, [x0 - 10.0, y0 - 20.0, x1 - 10.0, y1 - 20.0]);

        editor
            .apply_page_edit(PageEdit::Rotate {
                pages: vec![0],
                clockwise: true,
            })
            .unwrap();
        let rotated = editor.state().items.remove(0);
        let [x0, y0, x1, y1] = cropped.rect;
        assert_eq!(rotated.id, before.id);
        assert_eq!(rotated.rect, [260.0 - y1, x0, 260.0 - y0, x1]);
        let reopened = PdfEditor::open(&editor.snapshot().unwrap()).unwrap();
        assert_eq!(reopened.state().items[0].rect, rotated.rect);

        editor.apply(AnnotationCommand::Undo).unwrap();
        assert_eq!(editor.state().items[0].rect, cropped.rect);
        editor.apply(AnnotationCommand::Undo).unwrap();
        assert_eq!(editor.state().items[0].rect, before.rect);
    }

    #[test]
    fn square_round_trips_in_rotated_crop_box_coordinates() {
        let mut pdf = PdfDocument::new();
        let mut page = pdf.new_page(Size::new(400.0, 500.0)).unwrap();
        page.set_crop_box(Rect::new(30.0, 70.0, 350.0, 430.0))
            .unwrap();
        page.set_rotation(90).unwrap();
        let mut source = Vec::new();
        pdf.write_to(&mut source).unwrap();

        let mut editor = PdfEditor::open(&source).unwrap();
        let target = [35.0, 40.0, 95.0, 110.0];
        editor
            .apply(AnnotationCommand::Add {
                page: 0,
                kind: AnnotationKind::Rectangle,
                rect: target,
                text: "旋转裁剪页".into(),
            })
            .unwrap();
        let saved = editor.snapshot().unwrap();
        let reopened = PdfEditor::open(&saved).unwrap();
        let state = reopened.state();
        assert_eq!(state.items.len(), 1);
        for (actual, expected) in state.items[0].rect.into_iter().zip(target) {
            assert!((actual - expected).abs() < 0.1, "{actual} != {expected}");
        }
    }

    #[test]
    fn markup_and_ink_remain_printable_and_keep_their_geometry() {
        let original = fixture();
        let mut editor = PdfEditor::open(&original).unwrap();
        let quads = vec![
            [25.0, 150.0, 85.0, 150.0, 25.0, 162.0, 85.0, 162.0],
            [25.0, 166.0, 69.0, 166.0, 25.0, 178.0, 69.0, 178.0],
        ];
        let kinds = [
            (AnnotationKind::Highlight, PdfAnnotationType::Highlight),
            (AnnotationKind::Underline, PdfAnnotationType::Underline),
            (AnnotationKind::StrikeOut, PdfAnnotationType::StrikeOut),
        ];
        for (kind, _) in kinds {
            editor
                .apply(AnnotationCommand::AddMarkup {
                    page: 0,
                    kind,
                    quads: quads.clone(),
                    text: "Selected text".into(),
                })
                .unwrap();
        }
        let strokes = vec![vec![[160.0, 125.0], [175.0, 150.0], [205.0, 135.0]]];
        editor
            .apply(AnnotationCommand::AddInk {
                page: 0,
                strokes: strokes.clone(),
            })
            .unwrap();
        let ink = editor
            .state()
            .items
            .into_iter()
            .find(|item| item.kind == AnnotationKind::Ink)
            .unwrap();
        let mut moved = ink.rect;
        moved[0] -= 4.0;
        assert!(
            editor
                .apply(AnnotationCommand::Update {
                    id: ink.id,
                    rect: moved,
                    text: "Attempted move".into(),
                })
                .is_err()
        );
        editor
            .apply(AnnotationCommand::Update {
                id: ink.id,
                rect: ink.rect,
                text: "手绘说明".into(),
            })
            .unwrap();
        editor.apply(AnnotationCommand::Undo).unwrap();
        assert!(
            editor
                .state()
                .items
                .iter()
                .any(|item| item.id == ink.id && item.text.is_empty())
        );
        editor.apply(AnnotationCommand::Redo).unwrap();

        let reopened = PdfEditor::open(&editor.snapshot().unwrap()).unwrap();
        let state = reopened.state();
        let page = reopened.pdf().load_pdf_page(0).unwrap();
        for (kind, subtype) in kinds {
            assert!(
                state
                    .items
                    .iter()
                    .any(|item| item.kind == kind && item.text == "Selected text")
            );
            let mark = page
                .annotations()
                .find(|annot| annot.r#type().unwrap() == subtype)
                .unwrap();
            assert_eq!(
                mark.quad_points().unwrap(),
                input_quads(quads.clone()).unwrap()
            );
            assert!(mark.flags().unwrap().contains(AnnotationFlags::IS_PRINT));
        }
        let ink = page
            .annotations()
            .find(|annot| annot.r#type().unwrap() == PdfAnnotationType::Ink)
            .unwrap();
        assert_eq!(ink.ink_list().unwrap(), input_strokes(strokes).unwrap());
        assert_eq!(ink.contents().unwrap(), Some("手绘说明"));
        assert!(ink.flags().unwrap().contains(AnnotationFlags::IS_PRINT));
    }

    #[test]
    fn chinese_free_text_remains_visible_after_reopening() {
        use mupdf::{Colorspace, Matrix, TextPageFlags};
        let original = fixture();
        let mut editor = PdfEditor::open(&original).unwrap();
        let text = "中文文本框
Latin text";
        editor
            .apply(AnnotationCommand::Add {
                page: 0,
                kind: AnnotationKind::FreeText,
                rect: [35.0, 225.0, 220.0, 275.0],
                text: text.into(),
            })
            .unwrap();

        let reopened = PdfEditor::open(&editor.snapshot().unwrap()).unwrap();
        let page = reopened.pdf().load_pdf_page(0).unwrap();
        let textbox = reopened
            .state()
            .items
            .into_iter()
            .find(|item| item.kind == AnnotationKind::FreeText)
            .unwrap();
        assert_eq!(textbox.text, text);
        let displayed = page
            .to_display_list(true)
            .unwrap()
            .to_text_page(TextPageFlags::empty())
            .unwrap()
            .to_text()
            .unwrap();
        assert!(displayed.contains("中文文本框"), "{displayed:?}");
        let image = page
            .to_pixmap(
                &Matrix::new_scale(1.0, 1.0),
                &Colorspace::device_gray(),
                false,
                true,
            )
            .unwrap();
        assert!((228..252).any(|row| {
            (40..115).any(|column| image.samples()[row * image.stride() as usize + column] < 128)
        }));
    }
}
