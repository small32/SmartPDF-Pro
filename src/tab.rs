//! 标签页层：一个文档一个标签，维护当前页、缩放与多页渲染缓存。
//!
//! 页面在后台线程渲染。结果到达后唤醒 UI 线程，由 UI 上传 GPU 纹理。

use std::collections::{BTreeSet, HashMap};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::mpsc::{Receiver, Sender, TryRecvError, channel};
use std::thread;
use std::time::{Duration, Instant};

use egui::{ColorImage, Context, TextureHandle, TextureId, TextureOptions};

use crate::annotations::{
    Annotation, AnnotationCommand, AnnotationKind, AnnotationState, PageChange, PdfEditor,
};
use crate::document::{
    Document, DocumentSource, RenderedPage, clamp_render_scale, render_mu_page, scale_px_per_pt,
};
use crate::page_edit::PageEdit;
use crate::skim_notes::parse_notes;
use crate::text_selection::{TextSelection, select_text};

/// 正文和缩略图各自使用缓存预算，避免大图和小图互相驱逐。
#[derive(Clone, Copy, Debug, Eq, Hash, PartialEq)]
pub enum RenderLayer {
    Document,
    Thumbnail,
}

impl RenderLayer {
    fn index(self) -> usize {
        match self {
            Self::Document => 0,
            Self::Thumbnail => 1,
        }
    }

    fn pixel_budget(self) -> u64 {
        match self {
            Self::Document => 20_000_000,
            Self::Thumbnail => 4_000_000,
        }
    }

    fn max_page_pixels(self) -> u64 {
        match self {
            // 连续模式可能同时用到两张可见大图和前后各一张预取图。
            Self::Document => self.pixel_budget() / 4,
            Self::Thumbnail => self.pixel_budget() / 8,
        }
    }
}

#[derive(Clone, Copy, Debug, Eq, Hash, PartialEq)]
struct RenderKey {
    layer: RenderLayer,
    page: usize,
    zoom_permille: u32,
}

impl RenderKey {
    fn new(page: usize, zoom: f32, layer: RenderLayer) -> Self {
        Self {
            layer,
            page,
            zoom_permille: (zoom * 1000.0).round() as u32,
        }
    }
}

struct RenderRequest {
    id: u64,
    key: RenderKey,
    layout_revision: u64,
    revision: u64,
    scale: f32,
    /// 视线中心的页面优先于预取和缩略图。
    priority: bool,
    ctx: Context,
}

struct RenderResult {
    id: u64,
    key: RenderKey,
    rendered: Result<RenderedPage, String>,
}

type PdfSnapshot = Result<Arc<[u8]>, String>;

enum WorkerRequest {
    Render(RenderRequest),
    LoadAnnotations(Context),
    EditAnnotation(AnnotationCommand, Context),
    ImportSkimNotes(PathBuf, Context),
    EditPages(PageEdit, Context),
    ExtractPages(Vec<usize>, PathBuf, Context),
    MergePdf(PathBuf, usize, Context),
    SaveAnnotatedPdf(PathBuf, Context),
    PdfSnapshot(Sender<PdfSnapshot>, bool),
    MarkText(usize, [f32; 2], [f32; 2], AnnotationKind, Context),
    ContinueInk(AnnotationCommand, Context),
    SelectText {
        page: usize,
        start: [f32; 2],
        end: [f32; 2],
        reply: Sender<Result<TextSelection, String>>,
        ctx: Context,
    },
}

struct AnnotationUpdate {
    state: AnnotationState,
    changed_pages: BTreeSet<usize>,
    page_change: Option<PageChange>,
    message: Option<String>,
}

type AnnotationResult = Result<AnnotationUpdate, String>;

struct CachedPage {
    handle: TextureHandle,
    pixels: u64,
}

struct FailedRender {
    attempts: u8,
    retry_at: Instant,
}

struct WorkerDocument {
    source: DocumentSource,
    original_pdf: Option<Arc<[u8]>>,
    reader: Option<Document>,
    editor: Option<PdfEditor>,
    layout_revision: u64,
    revisions: HashMap<usize, u64>,
}

impl WorkerDocument {
    fn new(source: DocumentSource, original_pdf: Option<Arc<[u8]>>) -> Self {
        Self {
            source,
            original_pdf,
            reader: None,
            editor: None,
            layout_revision: 0,
            revisions: HashMap::new(),
        }
    }

    fn editor(&mut self) -> Result<&mut PdfEditor, String> {
        if self.editor.is_none() {
            let bytes = self
                .original_pdf
                .as_ref()
                .ok_or("当前文档不支持 PDF 编辑")?;
            self.editor = Some(PdfEditor::open_shared(Arc::clone(bytes))?);
            // 编辑器接管渲染，释放后台的只读文档实例。
            self.reader = None;
        }
        Ok(self.editor.as_mut().unwrap())
    }

    fn render(&mut self, page: usize, scale: f32) -> Result<RenderedPage, String> {
        if let Some(editor) = &self.editor {
            return render_mu_page(editor.pdf(), page, scale);
        }
        if self.reader.is_none() {
            self.reader = Some(self.source.open()?);
        }
        self.reader.as_ref().unwrap().render_page(page, scale)
    }

    fn select_text(
        &mut self,
        page: usize,
        start: [f32; 2],
        end: [f32; 2],
    ) -> Result<TextSelection, String> {
        if let Some(editor) = &self.editor {
            return select_text(editor.pdf(), page, start, end);
        }
        if self.reader.is_none() {
            self.reader = Some(self.source.open()?);
        }
        let pdf = self
            .reader
            .as_ref()
            .and_then(Document::mupdf_pdf)
            .ok_or("只有 PDF 支持文字选择")?;
        // 密码为空的 PDF 也可能有 Encrypt 字典和复制限制。
        if pdf
            .trailer()
            .and_then(|trailer| trailer.get_dict("Encrypt"))
            .map_err(|error| error.to_string())?
            .is_some()
        {
            return Err("暂不支持选择加密 PDF 的文字".into());
        }
        select_text(pdf, page, start, end)
    }

    fn load_annotations(&mut self) -> AnnotationResult {
        Ok(AnnotationUpdate {
            state: self.editor()?.state(),
            changed_pages: BTreeSet::new(),
            page_change: None,
            message: None,
        })
    }

    // 解析和写入属于同一个编辑请求，不能让另存或打印插到两步之间。
    fn mark_text(
        &mut self,
        page: usize,
        start: [f32; 2],
        end: [f32; 2],
        kind: AnnotationKind,
    ) -> AnnotationResult {
        let selection = self.select_text(page, start, end)?;
        if selection.quads.is_empty() || selection.text.trim().is_empty() {
            return Err("未选中文字。没有文字层的页面可以使用画笔或矩形".into());
        }
        self.edit_annotation(AnnotationCommand::AddMarkup {
            page,
            kind,
            quads: selection.quads,
            text: selection.text,
        })
    }

    fn edit_annotation(&mut self, command: AnnotationCommand) -> AnnotationResult {
        let editor = self.editor()?;
        let before = editor.state();
        let page_change = editor.apply(command)?;
        let state = editor.state();
        let changed_pages = if page_change.is_some() {
            self.advance_page_layout();
            BTreeSet::new()
        } else {
            self.invalidate_annotation_renders(&before, &state)
        };
        Ok(AnnotationUpdate {
            state,
            changed_pages,
            page_change,
            message: None,
        })
    }

    fn import_skim_notes(&mut self, path: &Path) -> AnnotationResult {
        let bytes = std::fs::read(path).map_err(|e| format!("无法读取 Skim 批注文件：{e}"))?;
        let notes = parse_notes(&bytes)?;
        let unreadable_bodies = notes.unreadable_bodies;
        let editor = self.editor()?;
        let before = editor.state();
        let report = editor.import_skim_notes(notes)?;
        let state = editor.state();
        let changed_pages = self.invalidate_annotation_renders(&before, &state);
        let mut message = if report.skipped > 0 {
            format!(
                "已导入 {} 条 Skim 批注，跳过 {} 条",
                report.imported, report.skipped
            )
        } else if report.imported > 0 {
            format!("已导入 {} 条 Skim 批注", report.imported)
        } else {
            "Skim 文件中没有批注".to_owned()
        };
        if unreadable_bodies > 0 {
            message.push_str(&format!("。{} 条便笺的正文未能读取", unreadable_bodies));
        }
        Ok(AnnotationUpdate {
            state,
            changed_pages,
            page_change: None,
            message: Some(message),
        })
    }

    fn invalidate_annotation_renders(
        &mut self,
        before: &AnnotationState,
        after: &AnnotationState,
    ) -> BTreeSet<usize> {
        let pages = changed_annotation_pages(&before.items, &after.items);
        for page in &pages {
            *self.revisions.entry(*page).or_default() += 1;
        }
        pages
    }

    fn edit_pages(&mut self, operation: PageEdit) -> AnnotationResult {
        let is_merge = matches!(operation, PageEdit::Merge { .. });
        let editor = self.editor()?;
        let page_change = editor.apply_page_edit(operation)?;
        let state = editor.state();
        let message = page_change.as_ref().map(|change| {
            self.advance_page_layout();
            if is_merge {
                format!(
                    "已合并 {} 页",
                    change.page_sizes.len() - change.old_to_new.len()
                )
            } else {
                "已应用页面编辑".to_owned()
            }
        });
        Ok(AnnotationUpdate {
            state,
            changed_pages: BTreeSet::new(),
            page_change,
            message,
        })
    }

    fn advance_page_layout(&mut self) {
        self.layout_revision += 1;
        self.revisions.clear();
    }

    fn extract_pages(&mut self, pages: Vec<usize>, path: PathBuf) -> AnnotationResult {
        let editor = self.editor()?;
        let bytes = editor.extract_pages(&pages)?;
        save_pdf_copy(&path, &bytes)?;
        Ok(AnnotationUpdate {
            state: editor.state(),
            changed_pages: BTreeSet::new(),
            page_change: None,
            message: Some(format!("已提取 {} 页到 {}", pages.len(), path.display())),
        })
    }

    fn merge_pdf(&mut self, path: &Path, at: usize) -> AnnotationResult {
        let pdf = std::fs::read(path).map_err(|e| format!("无法读取要合并的 PDF：{e}"))?;
        self.edit_pages(PageEdit::Merge { pdf, at })
    }

    fn snapshot(&self) -> PdfSnapshot {
        if let Some(editor) = &self.editor
            && editor.has_edits()
        {
            return editor.snapshot().map(Into::into);
        }
        self.original_pdf
            .clone()
            .ok_or_else(|| "当前文档不是 PDF".into())
    }

    fn save_annotated_pdf(&mut self, path: PathBuf) -> AnnotationResult {
        self.editor()?;
        save_pdf_copy(&path, &self.snapshot()?)?;
        let editor = self.editor()?;
        editor.mark_saved();
        Ok(AnnotationUpdate {
            state: editor.state(),
            changed_pages: BTreeSet::new(),
            page_change: None,
            message: Some(format!("已另存 PDF 副本：{}", path.display())),
        })
    }
}

fn changed_annotation_pages(before: &[Annotation], after: &[Annotation]) -> BTreeSet<usize> {
    let collect = |items: &[Annotation], other: &[Annotation], pages: &mut BTreeSet<usize>| {
        let other: HashMap<_, _> = other.iter().map(|item| (item.id, item)).collect();
        for item in items {
            let same = other.get(&item.id).is_some_and(|previous| {
                previous.page == item.page
                    && previous.kind == item.kind
                    && previous.rect == item.rect
                    && previous.display_rect == item.display_rect
                    && previous.hit_geometry == item.hit_geometry
                    && previous.text == item.text
            });
            if !same {
                pages.insert(item.page);
            }
        }
    };
    let mut pages = BTreeSet::new();
    collect(before, after, &mut pages);
    collect(after, before, &mut pages);
    pages
}

/// 先在同目录写完整副本。目标存在时拒绝覆盖，包括原始 PDF 和其硬链接。
fn save_pdf_copy(path: &Path, bytes: &[u8]) -> Result<(), String> {
    let parent = path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or(Path::new("."));
    let mut file = tempfile::NamedTempFile::new_in(parent)
        .map_err(|e| format!("无法创建 PDF 临时文件：{e}"))?;
    file.write_all(bytes)
        .and_then(|()| file.as_file().sync_all())
        .map_err(|e| format!("无法写入 PDF 副本：{e}"))?;
    file.persist_noclobber(path).map_err(|e| {
        if e.error.kind() == std::io::ErrorKind::AlreadyExists {
            "目标文件已存在，请为 PDF 副本选择新文件名".into()
        } else {
            format!("无法另存 PDF：{}", e.error)
        }
    })?;
    Ok(())
}

/// 编辑、另存和打印快照按提交顺序执行。渲染预取不会挡在同批编辑前面。
fn render_worker(
    mut doc: WorkerDocument,
    rx: Receiver<WorkerRequest>,
    tx: Sender<RenderResult>,
    annotation_tx: Sender<AnnotationResult>,
) {
    let mut edit_error: Option<String> = None;
    while let Ok(first) = rx.recv() {
        let mut renders = Vec::new();
        for request in std::iter::once(first).chain(rx.try_iter()) {
            // 同一批连续笔画中任意一笔失败，后续成功的笔画也不能覆盖错误。
            let continuation = matches!(request, WorkerRequest::ContinueInk(..));
            let edits_pdf = matches!(
                request,
                WorkerRequest::MarkText(..)
                    | WorkerRequest::EditAnnotation(..)
                    | WorkerRequest::ContinueInk(..)
                    | WorkerRequest::EditPages(..)
                    | WorkerRequest::MergePdf(..)
                    | WorkerRequest::ImportSkimNotes(..)
            );
            let (update, ctx) = match request {
                WorkerRequest::Render(render) => {
                    renders.push(render);
                    continue;
                }
                WorkerRequest::PdfSnapshot(reply, pending) => {
                    let result = match &edit_error {
                        Some(error) if pending => {
                            Err(format!("前置 PDF 操作失败，已取消打印：{error}"))
                        }
                        _ => doc.snapshot(),
                    };
                    let _ = reply.send(result);
                    continue;
                }
                WorkerRequest::SelectText {
                    page,
                    start,
                    end,
                    reply,
                    ctx,
                } => {
                    let _ = reply.send(doc.select_text(page, start, end));
                    ctx.request_repaint();
                    continue;
                }
                WorkerRequest::LoadAnnotations(ctx) => (doc.load_annotations(), ctx),
                WorkerRequest::MarkText(page, start, end, kind, ctx) => {
                    (doc.mark_text(page, start, end, kind), ctx)
                }
                WorkerRequest::ContinueInk(command, ctx)
                | WorkerRequest::EditAnnotation(command, ctx) => {
                    (doc.edit_annotation(command), ctx)
                }
                WorkerRequest::ImportSkimNotes(path, ctx) => (doc.import_skim_notes(&path), ctx),
                WorkerRequest::EditPages(operation, ctx) => (doc.edit_pages(operation), ctx),
                WorkerRequest::ExtractPages(pages, path, ctx) => {
                    (doc.extract_pages(pages, path), ctx)
                }
                WorkerRequest::MergePdf(path, at, ctx) => (doc.merge_pdf(&path, at), ctx),
                WorkerRequest::SaveAnnotatedPdf(path, ctx) => (doc.save_annotated_pdf(path), ctx),
            };
            if !edits_pdf {
                edit_error = None;
            } else if !continuation || update.is_err() {
                edit_error = update.as_ref().err().cloned();
            }
            let _ = annotation_tx.send(update);
            ctx.request_repaint();
        }

        renders.sort_by_key(|request| !request.priority);
        for RenderRequest {
            id,
            key,
            layout_revision,
            revision,
            scale,
            ctx,
            ..
        } in renders
        {
            if layout_revision != doc.layout_revision
                || revision != doc.revisions.get(&key.page).copied().unwrap_or_default()
            {
                // 相应的编辑消息会让 UI 删除该页的在途请求。
                continue;
            }
            let rendered = doc.render(key.page, scale);
            if tx.send(RenderResult { id, key, rendered }).is_err() {
                // 标签已关闭。外层循环仍处理关闭前已排队的打印快照。
                break;
            }
            ctx.request_repaint();
        }
    }
}

/// 每个打开的文档对应一个标签页。
pub struct DocTab {
    pub path: PathBuf,
    pub title: String,
    pub doc: Document,
    /// 当前页（0 基）。
    pub page: usize,
    /// 逻辑缩放，1.0 = 100%。
    pub zoom: f32,
    /// 是否处于"适应宽度"模式。
    pub fit_width: bool,
    /// 上次计算 fit_width 时的文档区域宽度（用于避免每帧振荡重算；不含左侧缩略图栏）。
    pub fit_width_viewport: f32,
    pub fit_width_page_width: f32,
    pub fit_width_ppp: f32,
    caches: HashMap<RenderKey, CachedPage>,
    /// 每层独立维护 LRU 顺序（最旧在前）与已用像素数。
    order: [Vec<RenderKey>; 2],
    cached_pixels: [u64; 2],
    req_tx: Sender<WorkerRequest>,
    supports_annotations: bool,
    annotation_rx: Receiver<AnnotationResult>,
    annotation_state: Option<AnnotationState>,
    pending_edits: usize,
    writing_ink: bool,
    annotation_messages: std::collections::VecDeque<Result<String, String>>,
    /// 最近一次批注加载/操作失败的原因。状态栏消息只显示 5 秒，
    /// 批注面板需要持续展示具体原因，否则用户只看到「批注编辑不可用」。
    annotation_error: Option<String>,
    layout_revision: u64,
    page_layout_change: Option<Vec<Option<usize>>>,
    page_revisions: HashMap<usize, u64>,
    res_rx: Receiver<RenderResult>,
    pending: HashMap<RenderKey, u64>,
    next_req_id: u64,
    failed: HashMap<RenderKey, FailedRender>,
    worker_disconnected: bool,
}

impl DocTab {
    const CACHE_LIMIT_PER_LAYER: usize = 16;
    const RETRY_DELAY: Duration = Duration::from_secs(1);
    const MAX_RETRIES: u8 = 3;

    pub fn open(path: &Path) -> Result<Self, String> {
        let doc = Document::open(path)?;
        let title = doc.title.clone();

        let (req_tx, req_rx) = channel();
        let (res_tx, res_rx) = channel();
        let (annotation_tx, annotation_rx) = channel();
        let original_pdf = doc.original_pdf();
        let supports_annotations = original_pdf.is_some() && doc.page_count > 0;
        let source = doc.source();
        thread::Builder::new()
            .name("render-worker".into())
            .spawn(move || {
                let worker = WorkerDocument::new(source, original_pdf);
                render_worker(worker, req_rx, res_tx, annotation_tx);
            })
            .map_err(|e| format!("创建渲染线程失败: {e}"))?;

        Ok(Self {
            path: path.to_path_buf(),
            title,
            doc,
            page: 0,
            zoom: 1.0,
            fit_width: true,
            fit_width_viewport: 0.0,
            fit_width_page_width: 0.0,
            fit_width_ppp: 0.0,
            caches: HashMap::new(),
            order: Default::default(),
            cached_pixels: [0; 2],
            req_tx,
            supports_annotations,
            annotation_rx,
            annotation_state: None,
            pending_edits: 0,
            writing_ink: false,
            annotation_messages: Default::default(),
            annotation_error: None,
            layout_revision: 0,
            page_layout_change: None,
            page_revisions: HashMap::new(),
            res_rx,
            pending: HashMap::new(),
            next_req_id: 0,
            failed: HashMap::new(),
            worker_disconnected: false,
        })
    }

    pub fn page_size_pt(&self) -> (f32, f32) {
        self.doc.page_size_pt(self.page)
    }

    /// 跳转页码（0 基，越界自动钳制）。
    pub fn goto(&mut self, page: usize) {
        let clamped = page.min(self.doc.page_count.saturating_sub(1));
        if clamped != self.page {
            self.page = clamped;
        }
    }

    pub fn supports_annotations(&self) -> bool {
        self.supports_annotations
    }

    pub fn annotation_state(&self) -> Option<&AnnotationState> {
        self.annotation_state.as_ref()
    }

    pub fn annotation_busy(&self) -> bool {
        self.pending_edits > 0
    }

    pub fn take_annotation_message(&mut self) -> Option<Result<String, String>> {
        self.annotation_messages.pop_front()
    }

    /// 最近一次批注失败的原因，供面板持续展示（状态栏消息会自动消失）。
    pub fn annotation_error(&self) -> Option<&str> {
        self.annotation_error.as_deref()
    }

    pub fn load_annotations(&mut self, ctx: &Context) -> Result<(), String> {
        if self.annotation_state.is_some() || self.annotation_busy() {
            return Ok(());
        }
        self.send_annotation_request(WorkerRequest::LoadAnnotations(ctx.clone()))
    }

    pub fn mark_text(
        &mut self,
        page: usize,
        start: [f32; 2],
        end: [f32; 2],
        kind: AnnotationKind,
        ctx: &Context,
    ) -> Result<(), String> {
        self.send_annotation_request(WorkerRequest::MarkText(page, start, end, kind, ctx.clone()))
    }

    pub fn writing_ink(&self) -> bool {
        self.writing_ink
    }

    pub fn edit_annotation(
        &mut self,
        command: AnnotationCommand,
        ctx: &Context,
    ) -> Result<(), String> {
        self.send_annotation_request(WorkerRequest::EditAnnotation(command, ctx.clone()))
    }

    pub fn save_annotated_pdf(&mut self, path: PathBuf, ctx: &Context) -> Result<(), String> {
        self.send_annotation_request(WorkerRequest::SaveAnnotatedPdf(path, ctx.clone()))
    }

    pub fn request_skim_import(&mut self, path: PathBuf, ctx: &Context) -> Result<(), String> {
        self.send_annotation_request(WorkerRequest::ImportSkimNotes(path, ctx.clone()))
    }

    pub fn request_page_edit(&mut self, operation: PageEdit, ctx: &Context) -> Result<(), String> {
        self.send_annotation_request(WorkerRequest::EditPages(operation, ctx.clone()))
    }

    pub fn request_extract_pages(
        &mut self,
        pages: Vec<usize>,
        path: PathBuf,
        ctx: &Context,
    ) -> Result<(), String> {
        self.send_annotation_request(WorkerRequest::ExtractPages(pages, path, ctx.clone()))
    }

    pub fn request_merge_pdf(
        &mut self,
        path: PathBuf,
        at: usize,
        ctx: &Context,
    ) -> Result<(), String> {
        self.send_annotation_request(WorkerRequest::MergePdf(path, at, ctx.clone()))
    }

    pub fn take_page_layout_change(&mut self) -> Option<Vec<Option<usize>>> {
        self.page_layout_change.take()
    }

    /// 文字几何在负责当前 PDF 的后台线程提取，界面只持有结果。
    pub fn request_text_selection(
        &self,
        page: usize,
        start: [f32; 2],
        end: [f32; 2],
        ctx: &Context,
    ) -> Result<Receiver<Result<TextSelection, String>>, String> {
        if !self.supports_annotations {
            return Err("当前文档不支持 PDF 文字选择".into());
        }
        if self.annotation_busy() {
            return Err("请等当前 PDF 操作完成后再选择文字".into());
        }
        let (reply, receiver) = channel();
        self.req_tx
            .send(WorkerRequest::SelectText {
                page,
                start,
                end,
                reply,
                ctx: ctx.clone(),
            })
            .map_err(|_| "无法从后台线程取得 PDF 文字".to_string())?;
        Ok(receiver)
    }

    /// 即使 UI 尚未收到最近一次编辑的结果，打印快照也排在该编辑之后。
    pub fn request_pdf_snapshot(&self) -> Result<Receiver<PdfSnapshot>, String> {
        let (reply, receiver) = channel();
        self.req_tx
            .send(WorkerRequest::PdfSnapshot(reply, self.annotation_busy()))
            .map_err(|_| "无法从后台线程取得 PDF".to_string())?;
        Ok(receiver)
    }

    fn send_annotation_request(&mut self, request: WorkerRequest) -> Result<(), String> {
        if !self.supports_annotations {
            return Err("当前文档不支持 PDF 编辑".into());
        }
        let ink = matches!(
            request,
            WorkerRequest::EditAnnotation(AnnotationCommand::AddInk { .. }, _)
        );
        let request = match request {
            WorkerRequest::EditAnnotation(command, ctx) if ink && self.writing_ink => {
                WorkerRequest::ContinueInk(command, ctx)
            }
            _ if self.annotation_busy() => return Err("正在处理上一项 PDF 操作".into()),
            other => other,
        };
        self.req_tx
            .send(request)
            .map_err(|_| "PDF 处理线程已退出".to_string())?;
        self.pending_edits += 1;
        self.writing_ink = ink;
        Ok(())
    }

    fn poll_annotation_updates(&mut self) {
        while let Ok(update) = self.annotation_rx.try_recv() {
            self.pending_edits = self.pending_edits.saturating_sub(1);
            if self.pending_edits == 0 {
                self.writing_ink = false;
            }
            match update {
                Ok(update) => {
                    self.annotation_error = None;
                    self.annotation_state = Some(update.state);
                    if let Some(change) = update.page_change {
                        self.update_page_layout(change);
                    } else {
                        self.invalidate_edited_pages(&update.changed_pages);
                    }
                    if let Some(message) = update.message {
                        self.annotation_messages.push_back(Ok(message));
                    }
                }
                Err(error) => {
                    self.annotation_error = Some(error.clone());
                    self.annotation_messages.push_back(Err(error));
                }
            }
        }
    }

    fn update_page_layout(&mut self, change: PageChange) {
        let (before, after) = change
            .old_to_new
            .split_at(self.page.min(change.old_to_new.len()));
        let page = after
            .iter()
            .chain(before.iter().rev())
            .find_map(|&page| page)
            .unwrap_or(0);
        self.doc.page_count = change.page_sizes.len();
        self.doc.page_sizes = change.page_sizes;
        self.goto(page);
        self.fit_width_viewport = f32::INFINITY;
        self.layout_revision += 1;
        self.page_layout_change = Some(change.old_to_new);
        self.page_revisions.clear();
        self.pending.clear();
        self.failed.clear();
        self.order.iter_mut().for_each(Vec::clear);
        self.caches.clear();
        self.cached_pixels = [0; 2];
    }

    fn invalidate_edited_pages(&mut self, pages: &BTreeSet<usize>) {
        if pages.is_empty() {
            return;
        }
        for page in pages {
            *self.page_revisions.entry(*page).or_default() += 1;
        }
        self.pending.retain(|key, _| !pages.contains(&key.page));
        self.failed.retain(|key, _| !pages.contains(&key.page));
        for layer in &mut self.order {
            layer.retain(|key| !pages.contains(&key.page));
        }
        self.caches.retain(|key, cached| {
            if pages.contains(&key.page) {
                self.cached_pixels[key.layer.index()] -= cached.pixels;
                false
            } else {
                true
            }
        });
    }

    // ---- 渲染请求 / 结果收集 ----

    /// 请求可见页或预取页。失败后只在仍有调用方需要该页时重试。
    pub fn request_render(
        &mut self,
        page: usize,
        zoom: f32,
        priority: bool,
        layer: RenderLayer,
        ctx: &Context,
    ) {
        let key = RenderKey::new(page, zoom, layer);
        if self.worker_disconnected
            || self.caches.contains_key(&key)
            || self.pending.contains_key(&key)
        {
            return;
        }
        if let Some(failed) = self.failed.get(&key) {
            if failed.attempts > Self::MAX_RETRIES {
                return;
            }
            if let Some(delay) = failed.retry_at.checked_duration_since(Instant::now()) {
                ctx.request_repaint_after(delay);
                return;
            }
        }
        let id = self.next_req_id;
        self.next_req_id = self.next_req_id.wrapping_add(1);
        let (width_pt, height_pt) = self.doc.page_size_pt(page);
        let scale = clamp_render_scale(
            width_pt,
            height_pt,
            scale_px_per_pt(zoom),
            ctx.input(|input| input.max_texture_side),
            layer.max_page_pixels(),
        );
        let request = RenderRequest {
            id,
            key,
            layout_revision: self.layout_revision,
            revision: self.page_revisions.get(&page).copied().unwrap_or_default(),
            scale,
            priority,
            ctx: ctx.clone(),
        };
        if self.req_tx.send(WorkerRequest::Render(request)).is_ok() {
            self.pending.insert(key, id);
        } else {
            self.disconnect_worker();
        }
    }

    fn disconnect_worker(&mut self) {
        if !self.worker_disconnected {
            log::warn!("页面渲染线程已退出");
            self.pending.clear();
            if self.annotation_busy() {
                self.pending_edits = 0;
                self.writing_ink = false;
                self.annotation_messages
                    .push_back(Err("PDF 处理线程意外退出".into()));
            }
            self.worker_disconnected = true;
        }
    }

    /// 收集当前请求的结果。正常渲染可能很慢，应一直等到完成或线程断开；
    /// 把慢请求超时重发只会堆积工作，而且会丢掉最终成功的结果。
    pub fn poll_render(&mut self, ctx: &Context) -> bool {
        self.poll_annotation_updates();
        let mut inserted = false;
        loop {
            let res = match self.res_rx.try_recv() {
                Ok(res) => res,
                Err(TryRecvError::Empty) => break,
                Err(TryRecvError::Disconnected) => {
                    self.disconnect_worker();
                    break;
                }
            };
            if self.pending.get(&res.key) != Some(&res.id) {
                continue;
            }
            self.pending.remove(&res.key);

            match res
                .rendered
                .and_then(|rendered| self.cache_page(ctx, res.key, rendered))
            {
                Ok(()) => {
                    self.failed.remove(&res.key);
                    inserted = true;
                }
                Err(error) => {
                    let attempts = self
                        .failed
                        .get(&res.key)
                        .map_or(1, |last| last.attempts + 1);
                    let delay = Self::RETRY_DELAY * (1 << (attempts - 1));
                    self.failed.insert(
                        res.key,
                        FailedRender {
                            attempts,
                            retry_at: Instant::now() + delay,
                        },
                    );
                    log::warn!(
                        "页面渲染失败（第 {} 次），page={}: {error}",
                        attempts,
                        res.key.page + 1
                    );
                }
            }
        }
        inserted
    }

    fn cache_page(
        &mut self,
        ctx: &Context,
        key: RenderKey,
        rendered: RenderedPage,
    ) -> Result<(), String> {
        let pixels = (rendered.width as u64) * (rendered.height as u64);
        let max_side = ctx.input(|input| input.max_texture_side);
        if pixels == 0
            || pixels > key.layer.pixel_budget()
            || rendered.width > max_side
            || rendered.height > max_side
        {
            return Err(format!(
                "无法缓存 {}×{} 的页面",
                rendered.width, rendered.height
            ));
        }
        let layer = key.layer.index();
        let order = &mut self.order[layer];
        let used_pixels = &mut self.cached_pixels[layer];
        while order.len() >= Self::CACHE_LIMIT_PER_LAYER
            || *used_pixels + pixels > key.layer.pixel_budget()
        {
            let oldest = order.remove(0);
            if let Some(old) = self.caches.remove(&oldest) {
                *used_pixels -= old.pixels;
            }
        }

        let image =
            ColorImage::from_rgba_unmultiplied([rendered.width, rendered.height], &rendered.rgba);
        let handle = ctx.load_texture("page", image, TextureOptions::LINEAR);
        order.push(key);
        *used_pixels += pixels;
        self.caches.insert(key, CachedPage { handle, pixels });
        Ok(())
    }

    pub fn page_render_failed(&self, page: usize, zoom: f32) -> bool {
        let key = RenderKey::new(page, zoom, RenderLayer::Document);
        self.worker_disconnected
            || self
                .failed
                .get(&key)
                .is_some_and(|failure| failure.attempts > Self::MAX_RETRIES)
    }

    /// 正文和缩略图可共用正在显示的旧图，等待各自分辨率的新图。
    pub fn display_texture_for(&mut self, page: usize) -> Option<TextureId> {
        self.display_texture(page, self.zoom, RenderLayer::Document)
    }

    pub fn display_texture_at(&mut self, page: usize, zoom: f32) -> Option<TextureId> {
        self.display_texture(page, zoom, RenderLayer::Thumbnail)
    }

    fn display_texture(&mut self, page: usize, zoom: f32, layer: RenderLayer) -> Option<TextureId> {
        let mut key = RenderKey::new(page, zoom, layer);
        if !self.caches.contains_key(&key) {
            key = self
                .caches
                .keys()
                .filter(|key| key.page == page)
                .max_by_key(|key| (key.zoom_permille, key.layer == layer))
                .copied()?;
        }
        let id = self.caches.get(&key)?.handle.id();
        let order = &mut self.order[key.layer.index()];
        order.retain(|item| *item != key);
        order.push(key);
        Some(id)
    }

    /// 演示只使用当前正文分辨率的纹理。
    pub fn texture_exact(&self, page: usize, zoom: f32) -> Option<TextureId> {
        self.caches
            .get(&RenderKey::new(page, zoom, RenderLayer::Document))
            .map(|page| page.handle.id())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn test_worker(page: usize) -> Result<RenderedPage, String> {
        let source = DocumentSource::read(Path::new("samples/demo.pdf")).unwrap();
        let (req_tx, req_rx) = channel();
        let (res_tx, res_rx) = channel();
        let (annotation_tx, _annotation_rx) = channel();
        thread::spawn(move || {
            let worker = WorkerDocument::new(source, None);
            render_worker(worker, req_rx, res_tx, annotation_tx);
        });
        req_tx
            .send(WorkerRequest::Render(RenderRequest {
                id: 0,
                key: RenderKey::new(page, 1.0, RenderLayer::Document),
                layout_revision: 0,
                revision: 0,
                scale: 1.5,
                priority: false,
                ctx: Context::default(),
            }))
            .unwrap();
        drop(req_tx);
        res_rx
            .recv_timeout(Duration::from_secs(30))
            .unwrap()
            .rendered
    }

    #[test]
    fn annotation_load_error_is_retained_for_the_panel() {
        use mupdf::Size;
        use mupdf::pdf::{Encryption, PdfDocument, PdfWriteOptions, Permission};
        use std::time::Duration;

        // 构造禁止批注的加密 PDF，使 worker 的 LoadAnnotations 真实失败。
        let mut pdf = PdfDocument::new();
        pdf.new_page(Size::new(200.0, 200.0)).unwrap();
        let mut options = PdfWriteOptions::default();
        options
            .set_encryption(Encryption::Aes128)
            .set_owner_password("owner-only")
            .set_permissions(Permission::PRINT);
        let mut bytes = Vec::new();
        pdf.write_to_with_options(&mut bytes, options).unwrap();
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("no-annot.pdf");
        std::fs::write(&path, &bytes).unwrap();

        let mut tab = DocTab::open(&path).unwrap();
        let ctx = Context::default();
        tab.load_annotations(&ctx).unwrap();
        let deadline = std::time::Instant::now() + Duration::from_secs(10);
        while tab.annotation_error().is_none() && std::time::Instant::now() < deadline {
            tab.poll_render(&ctx);
            std::thread::sleep(Duration::from_millis(10));
        }
        assert!(
            tab.annotation_state().is_none(),
            "受限 PDF 不应产生批注状态"
        );
        assert_eq!(
            tab.annotation_error(),
            Some("暂不支持编辑加密 PDF"),
            "面板应能持续展示具体失败原因"
        );
        // 错误不妨碍状态栏消息正常上报。
        assert!(tab.take_annotation_message().is_some());
    }

    #[test]
    fn worker_renders_and_returns_pixels() {
        let rendered = test_worker(0).unwrap();
        assert!(rendered.width > 0 && rendered.height > 0);
        assert_eq!(rendered.rgba.len(), rendered.width * rendered.height * 4);
    }

    #[test]
    fn worker_returns_errors_so_failed_requests_can_be_retried() {
        assert!(test_worker(usize::MAX).is_err());
    }

    #[test]
    fn goto_clamps_bounds() {
        let mut tab = DocTab::open(Path::new("samples/demo.pdf")).unwrap();
        tab.goto(usize::MAX);
        assert_eq!(tab.page, tab.doc.page_count - 1);
        tab.goto(0);
        assert_eq!(tab.page, 0);
    }

    #[test]
    fn stale_result_preserves_the_current_request() {
        let mut tab = DocTab::open(Path::new("samples/demo.pdf")).unwrap();
        let (tx, rx) = channel();
        tab.res_rx = rx;
        let key = RenderKey::new(0, 1.0, RenderLayer::Document);
        tab.pending.insert(key, 2);
        tx.send(RenderResult {
            id: 1,
            key,
            rendered: Err("旧结果".into()),
        })
        .unwrap();
        let ctx = Context::default();
        tab.poll_render(&ctx);
        assert_eq!(tab.pending.get(&key), Some(&2));
        tx.send(RenderResult {
            id: 2,
            key,
            rendered: Err("当前结果".into()),
        })
        .unwrap();
        tab.poll_render(&ctx);
        assert!(!tab.pending.contains_key(&key));
    }

    #[test]
    fn a_failed_visible_request_schedules_its_retry() {
        let mut tab = DocTab::open(Path::new("samples/demo.pdf")).unwrap();
        let (tx, rx) = channel();
        tab.res_rx = rx;
        let key = RenderKey::new(0, 1.0, RenderLayer::Document);
        tab.pending.insert(key, 2);
        tx.send(RenderResult {
            id: 2,
            key,
            rendered: Err("临时失败".into()),
        })
        .unwrap();
        let ctx = Context::default();
        let mut delay = Duration::MAX;
        for _ in 0..4 {
            let mut output = ctx.run_ui(Default::default(), |_| {
                assert!(!tab.poll_render(&ctx));
                tab.request_render(0, 1.0, true, RenderLayer::Document, &ctx);
                assert!(!tab.pending.contains_key(&key));
            });
            delay = output.viewport_output[&egui::ViewportId::ROOT].repaint_delay;
            output.textures_delta.clear();
        }
        assert!(
            delay > Duration::ZERO && delay <= DocTab::RETRY_DELAY,
            "repaint delay {delay:?}"
        );
        tab.failed.get_mut(&key).unwrap().retry_at = Instant::now() - Duration::from_millis(1);
        tab.request_render(0, 1.0, true, RenderLayer::Document, &ctx);
        assert!(tab.pending.contains_key(&key));
        assert!(!tab.page_render_failed(0, 1.0));
        tab.failed.get_mut(&key).unwrap().attempts = DocTab::MAX_RETRIES + 1;
        assert!(tab.page_render_failed(0, 1.0));
    }

    #[test]
    fn an_in_flight_request_remains_pending_until_it_completes() {
        let mut tab = DocTab::open(Path::new("samples/demo.pdf")).unwrap();
        let (tx, rx) = channel();
        tab.res_rx = rx;
        let key = RenderKey::new(0, 1.0, RenderLayer::Document);
        tab.pending.insert(key, 42);
        let ctx = Context::default();
        for _ in 0..3 {
            assert!(!tab.poll_render(&ctx));
            tab.request_render(0, 1.0, true, RenderLayer::Document, &ctx);
            assert_eq!(tab.pending.get(&key), Some(&42));
        }
        tx.send(RenderResult {
            id: 42,
            key,
            rendered: Ok(RenderedPage {
                width: 1,
                height: 1,
                rgba: vec![255; 4],
            }),
        })
        .unwrap();
        let mut output = ctx.run_ui(Default::default(), |_| {
            assert!(tab.poll_render(&ctx));
            assert!(!tab.pending.contains_key(&key));
            assert!(tab.texture_exact(0, 1.0).is_some());
        });
        output.textures_delta.clear();
    }

    #[test]
    fn thumbnails_cannot_evict_a_document_texture() {
        let mut tab = DocTab::open(Path::new("samples/demo.pdf")).unwrap();
        let ctx = Context::default();
        let mut output = ctx.run_ui(Default::default(), |_| {
            let page = |size: usize| RenderedPage {
                width: size,
                height: 1,
                rgba: vec![255; size * 4],
            };
            let body = RenderKey::new(0, 8.0, RenderLayer::Document);
            tab.cache_page(&ctx, body, page(512)).unwrap();
            for n in 0..=DocTab::CACHE_LIMIT_PER_LAYER {
                let thumb = RenderKey::new(n, 0.2, RenderLayer::Thumbnail);
                tab.cache_page(&ctx, thumb, page(16)).unwrap();
            }
            assert!(tab.caches.contains_key(&body));
            assert_eq!(
                tab.order[RenderLayer::Thumbnail.index()].len(),
                DocTab::CACHE_LIMIT_PER_LAYER
            );
        });
        output.textures_delta.clear();
    }

    #[test]
    fn extreme_page_respects_texture_dimension_and_pixel_budget() {
        let max_pixels = RenderLayer::Document.max_page_pixels();
        let scale = clamp_render_scale(2839.5, 20767.5, 1.0, 8192, max_pixels);
        assert!(20767.5 * scale <= 8190.0);
        let scale = clamp_render_scale(612.0, 792.0, 10.0, 8192, max_pixels);
        assert!((612.0 * scale).ceil() as u64 * (792.0 * scale).ceil() as u64 <= max_pixels);
        assert_eq!(clamp_render_scale(612.0, 792.0, 1.0, 8192, max_pixels), 1.0);
    }

    #[test]
    fn failed_edits_cancel_dependent_print_requests() {
        let mut tab = DocTab::open(Path::new("samples/demo.pdf")).unwrap();
        let ctx = Context::default();
        tab.edit_annotation(AnnotationCommand::Delete { id: u64::MAX }, &ctx)
            .unwrap();
        let snapshot = |tab: &DocTab| {
            tab.request_pdf_snapshot()
                .unwrap()
                .recv_timeout(Duration::from_secs(10))
                .unwrap()
        };
        assert!(snapshot(&tab).is_err());
        tab.poll_annotation_updates();
        assert!(snapshot(&tab).is_ok());
        tab.mark_text(
            usize::MAX,
            [0., 0.],
            [10., 10.],
            AnnotationKind::Highlight,
            &ctx,
        )
        .unwrap();
        assert!(tab.annotation_busy());
        assert!(tab.save_annotated_pdf(PathBuf::new(), &ctx).is_err());
        assert!(snapshot(&tab).is_err());
    }

    #[test]
    fn rapid_ink_strokes_reach_same_snapshot() {
        let mut tab = DocTab::open(Path::new("samples/demo.pdf")).unwrap();
        let ctx = Context::default();
        for y in [50., 60., 70.] {
            tab.edit_annotation(
                AnnotationCommand::AddInk {
                    page: 0,
                    strokes: vec![vec![[10., y], [20., y]]],
                },
                &ctx,
            )
            .unwrap();
        }
        let bytes = tab
            .request_pdf_snapshot()
            .unwrap()
            .recv_timeout(Duration::from_secs(10))
            .unwrap()
            .unwrap();
        tab.poll_annotation_updates();
        assert!(!tab.annotation_busy());
        let pdf = PdfEditor::open(&bytes).unwrap();
        assert!(
            pdf.state()
                .items
                .iter()
                .filter(|a| a.kind == AnnotationKind::Ink)
                .count()
                >= 3
        );
    }

    #[test]
    fn save_copy_does_not_overwrite_existing_files() {
        let dir = tempfile::tempdir().unwrap();
        let original = dir.path().join("original.pdf");
        let new_copy = dir.path().join("annotated.pdf");
        std::fs::write(&original, b"original").unwrap();
        assert!(save_pdf_copy(&original, b"annotated").is_err());
        assert_eq!(std::fs::read(&original).unwrap(), b"original");
        save_pdf_copy(&new_copy, b"annotated").unwrap();
        assert_eq!(std::fs::read(&new_copy).unwrap(), b"annotated");
    }

    #[test]
    fn page_edits_refresh_layout_and_extraction_keeps_the_working_pdf() {
        use mupdf::Size;
        use mupdf::pdf::PdfDocument;

        let mut pdf = PdfDocument::new();
        for width in [100.0, 120.0, 140.0] {
            pdf.new_page(Size::new(width, 200.0)).unwrap();
        }
        let mut bytes = Vec::new();
        pdf.write_to(&mut bytes).unwrap();
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("original.pdf");
        let extracted = dir.path().join("extracted.pdf");
        std::fs::write(&path, &bytes).unwrap();
        let ctx = Context::default();
        let mut tab = DocTab::open(&path).unwrap();
        let finish_edit = |tab: &mut DocTab| {
            let bytes = tab
                .request_pdf_snapshot()
                .unwrap()
                .recv_timeout(Duration::from_secs(10))
                .unwrap()
                .unwrap();
            tab.poll_annotation_updates();
            let pdf = PdfDocument::from_bytes(&bytes).unwrap();
            assert_eq!(pdf.page_count().unwrap() as usize, tab.doc.page_count);
        };

        tab.goto(1);
        tab.pending
            .insert(RenderKey::new(1, 1.0, RenderLayer::Document), 42);
        tab.request_page_edit(
            PageEdit::Reorder {
                order: vec![1, 2, 0],
            },
            &ctx,
        )
        .unwrap();
        finish_edit(&mut tab);
        assert_eq!(
            tab.take_page_layout_change(),
            Some(vec![Some(2), Some(0), Some(1)])
        );
        assert!(tab.pending.is_empty());
        assert_eq!(tab.page, 0);
        assert_eq!(
            tab.doc.page_sizes,
            [(120.0, 200.0), (140.0, 200.0), (100.0, 200.0)]
        );

        tab.request_extract_pages(vec![0, 2], extracted.clone(), &ctx)
            .unwrap();
        finish_edit(&mut tab);
        assert!(tab.take_page_layout_change().is_none());
        assert!(tab.annotation_state().unwrap().dirty);
        assert_eq!(
            Document::open(&extracted).unwrap().page_sizes,
            [(120.0, 200.0), (100.0, 200.0)]
        );

        tab.request_merge_pdf(extracted, 1, &ctx).unwrap();
        finish_edit(&mut tab);
        assert!(tab.take_page_layout_change().is_some());
        assert_eq!(tab.doc.page_count, 5);
        tab.request_page_edit(PageEdit::Delete { pages: vec![1, 2] }, &ctx)
            .unwrap();
        finish_edit(&mut tab);
        assert_eq!(tab.doc.page_count, 3);
        tab.edit_annotation(AnnotationCommand::Undo, &ctx).unwrap();
        finish_edit(&mut tab);
        assert_eq!(tab.doc.page_count, 5);
        assert_eq!(std::fs::read(&path).unwrap(), bytes);
    }

    #[test]
    fn edit_and_save_copy_update_the_pdf_snapshot_and_clean_state() {
        use crate::annotations::AnnotationKind;
        let mut tab = DocTab::open(Path::new("samples/demo.pdf")).unwrap();
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("annotated.pdf");
        let ctx = Context::default();
        tab.edit_annotation(
            AnnotationCommand::Add {
                page: 0,
                kind: AnnotationKind::Rectangle,
                rect: [30.0, 50.0, 90.0, 110.0],
                text: "测试矩形".into(),
            },
            &ctx,
        )
        .unwrap();
        // The snapshot is produced after the edit, even before handling its UI response.
        let snapshot = tab.request_pdf_snapshot().unwrap();
        let edited = snapshot
            .recv_timeout(Duration::from_secs(10))
            .unwrap()
            .unwrap();
        let opened = PdfEditor::open_shared(edited).unwrap();
        assert!(
            opened
                .state()
                .items
                .iter()
                .any(|item| item.text == "测试矩形")
        );

        tab.poll_annotation_updates();
        assert!(tab.annotation_state().unwrap().dirty);
        tab.save_annotated_pdf(path.clone(), &ctx).unwrap();
        // A second snapshot request acts as a barrier after saving.
        tab.request_pdf_snapshot()
            .unwrap()
            .recv_timeout(Duration::from_secs(10))
            .unwrap()
            .unwrap();
        tab.poll_annotation_updates();
        assert!(!tab.annotation_state().unwrap().dirty);
        assert!(tab.take_annotation_message().unwrap().is_ok());
        let on_disk = PdfEditor::open_shared(std::fs::read(path).unwrap().into()).unwrap();
        assert!(
            on_disk
                .state()
                .items
                .iter()
                .any(|item| item.text == "测试矩形")
        );
    }

    #[test]
    fn editing_one_page_invalidates_its_textures_and_pending_requests() {
        use crate::annotations::AnnotationKind;
        let mut tab = DocTab::open(Path::new("samples/demo.pdf")).unwrap();
        let ctx = Context::default();
        let body = RenderKey::new(0, 1.0, RenderLayer::Document);
        let thumbnail = RenderKey::new(0, 0.2, RenderLayer::Thumbnail);
        let other = RenderKey::new(1, 1.0, RenderLayer::Document);
        let mut output = ctx.run_ui(Default::default(), |_| {
            for key in [body, thumbnail, other] {
                let pixels = RenderedPage {
                    width: 1,
                    height: 1,
                    rgba: vec![255; 4],
                };
                tab.cache_page(&ctx, key, pixels).unwrap();
            }
            tab.pending.insert(body, 11);
            tab.pending.insert(other, 12);
            tab.edit_annotation(
                AnnotationCommand::Add {
                    page: 0,
                    kind: AnnotationKind::Note,
                    rect: [30.0, 40.0, 50.0, 60.0],
                    text: "更新第一页".into(),
                },
                &ctx,
            )
            .unwrap();
            tab.request_pdf_snapshot()
                .unwrap()
                .recv_timeout(Duration::from_secs(10))
                .unwrap()
                .unwrap();

            tab.poll_render(&ctx);
            assert!(!tab.caches.contains_key(&body));
            assert!(!tab.caches.contains_key(&thumbnail));
            assert!(tab.caches.contains_key(&other));
            assert!(!tab.pending.contains_key(&body));
            assert_eq!(tab.pending.get(&other), Some(&12));
        });
        output.textures_delta.clear();
    }

    #[test]
    fn worker_selects_text_and_exports_its_markup_in_the_current_pdf() {
        use crate::annotations::AnnotationKind;
        use mupdf::pdf::{AnnotationFlags, PdfAnnotationType, PdfDocument};
        use mupdf::{Buffer, Size};

        let mut pdf = PdfDocument::new();
        let page = pdf.new_page(Size::new(200.0, 200.0)).unwrap();
        let resources = pdf
            .new_object_from_str(
                "<< /Font << /F1 << /Type /Font /Subtype /Type1 /BaseFont /Helvetica >> >> >>",
            )
            .unwrap();
        let content = Buffer::from_bytes(b"BT /F1 12 Tf 30 160 Td (Select me) Tj ET").unwrap();
        let stream = pdf.add_stream(&content, None, false).unwrap();
        let mut page_object = page.object();
        page_object.dict_put("Resources", resources).unwrap();
        page_object.dict_put("Contents", stream).unwrap();
        let mut bytes = Vec::new();
        pdf.write_to(&mut bytes).unwrap();

        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("selectable.pdf");
        std::fs::write(&path, bytes).unwrap();
        let mut tab = DocTab::open(&path).unwrap();
        let ctx = Context::default();
        let selection = tab
            .request_text_selection(0, [30.1, 36.0], [82.5, 36.0], &ctx)
            .unwrap()
            .recv_timeout(Duration::from_secs(10))
            .unwrap()
            .unwrap();
        assert_eq!(selection.text, "Select me");
        assert!(!selection.quads.is_empty());
        tab.edit_annotation(
            AnnotationCommand::AddMarkup {
                page: selection.page,
                kind: AnnotationKind::Highlight,
                quads: selection.quads,
                text: selection.text,
            },
            &ctx,
        )
        .unwrap();
        let current = tab
            .request_pdf_snapshot()
            .unwrap()
            .recv_timeout(Duration::from_secs(10))
            .unwrap()
            .unwrap();
        let exported = PdfDocument::from_bytes(&current).unwrap();
        let page = exported.load_pdf_page(0).unwrap();
        let highlight = page.annotations().next().unwrap();
        assert_eq!(highlight.r#type().unwrap(), PdfAnnotationType::Highlight);
        assert_eq!(highlight.contents().unwrap(), Some("Select me"));
        assert!(!highlight.quad_points().unwrap().is_empty());
        assert!(
            highlight
                .flags()
                .unwrap()
                .contains(AnnotationFlags::IS_PRINT)
        );
    }

    #[test]
    fn imports_skim_notes_into_the_queued_snapshot_and_undoes_the_batch() {
        use mupdf::Size;
        use mupdf::pdf::{AnnotationFlags, PdfDocument};

        let mut pdf = PdfDocument::new();
        pdf.new_page(Size::new(180.0, 240.0)).unwrap();
        let mut bytes = Vec::new();
        pdf.write_to(&mut bytes).unwrap();
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("original.pdf");
        let notes = dir.path().join("original.skim");
        std::fs::write(&path, &bytes).unwrap();
        std::fs::write(
            &notes,
            r#"<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><array>
<dict><key>type</key><string>Note</string><key>pageIndex</key><integer>0</integer>
<key>bounds</key><string>{{24, 140}, {18, 18}}</string><key>contents</key><string>从 Skim 导入</string></dict>
<dict><key>type</key><string>Square</string><key>pageIndex</key><integer>0</integer>
<key>bounds</key><string>{{42, 110}, {40, 25}}</string></dict>
<dict><key>type</key><string>Note</string><key>pageIndex</key><integer>0</integer>
<key>bounds</key><string>{{84, 80}, {18, 18}}</string><key>contents</key><string>仅保留标题</string>
<key>text</key><data>AQID</data></dict>
<dict><key>type</key><string>Circle</string><key>pageIndex</key><integer>0</integer>
<key>bounds</key><string>{{24, 60}, {30, 20}}</string></dict>
</array></plist>"#,
        )
        .unwrap();
        let mut tab = DocTab::open(&path).unwrap();
        let ctx = Context::default();
        let snapshot = |tab: &DocTab| {
            tab.request_pdf_snapshot()
                .unwrap()
                .recv_timeout(Duration::from_secs(10))
                .unwrap()
                .unwrap()
        };
        tab.request_skim_import(notes, &ctx).unwrap();
        let imported = PdfDocument::from_bytes(&snapshot(&tab)).unwrap();
        let page = imported.load_pdf_page(0).unwrap();
        let annotations: Vec<_> = page.annotations().collect();
        // 无文字的矩形框仍有可见内容，和两条便笺一同导入。
        assert_eq!(annotations.len(), 3);
        assert!(
            annotations
                .iter()
                .any(|a| a.r#type().unwrap() == mupdf::pdf::PdfAnnotationType::Square)
        );
        assert!(
            annotations
                .iter()
                .any(|a| a.contents().unwrap() == Some("从 Skim 导入"))
        );
        assert!(
            annotations
                .iter()
                .all(|a| a.flags().unwrap().contains(AnnotationFlags::IS_PRINT))
        );
        tab.poll_annotation_updates();
        assert_eq!(
            tab.take_annotation_message().unwrap().unwrap(),
            "已导入 3 条 Skim 批注，跳过 1 条。1 条便笺的正文未能读取"
        );
        assert!(tab.annotation_state().unwrap().dirty);

        tab.edit_annotation(AnnotationCommand::Undo, &ctx).unwrap();
        assert_eq!(&*snapshot(&tab), bytes);
        tab.poll_annotation_updates();
        assert!(!tab.annotation_state().unwrap().dirty);
        assert!(tab.annotation_state().unwrap().items.is_empty());
    }

    #[test]
    fn passwordless_encrypted_pdf_cannot_export_text_through_selection() {
        use mupdf::Size;
        use mupdf::pdf::{Encryption, PdfDocument, PdfWriteOptions, Permission};

        let mut pdf = PdfDocument::new();
        pdf.new_page(Size::new(200.0, 200.0)).unwrap();
        let mut options = PdfWriteOptions::default();
        options
            .set_encryption(Encryption::Aes128)
            .set_owner_password("test-owner-only")
            .set_permissions(Permission::PRINT);
        let mut bytes = Vec::new();
        pdf.write_to_with_options(&mut bytes, options).unwrap();
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("restricted.pdf");
        std::fs::write(&path, bytes).unwrap();

        let tab = DocTab::open(&path).unwrap();
        let result = tab
            .request_text_selection(0, [30.0, 35.0], [80.0, 35.0], &Context::default())
            .unwrap()
            .recv_timeout(Duration::from_secs(10))
            .unwrap();
        assert_eq!(result.unwrap_err(), "暂不支持选择加密 PDF 的文字");
    }
}
