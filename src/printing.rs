//! macOS 原生打印（⌘P）。
//!
//! - PDF：从标签页请求当前 PDF 快照，交给 PDFKit 矢量打印，包含页面编辑和批注。
//! - EPUB/CBZ/OFD 等非 PDF：按位图预算逐页渲染，压缩并写入临时 PDF，
//!   再走同一条 PDFKit 打印链路（这些格式本身没有可交给系统的 PDF 数据流）。
//!
//! 准备打印数据（非 PDF 的整本栅格化）在后台线程完成，避免阻塞 egui UI；
//! 打印面板与预览窗口仍只在主线程（egui 回调）中创建。

use std::cell::Cell;
use std::cell::RefCell;
use std::collections::VecDeque;
use std::ffi::c_void;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{Receiver, TryRecvError, channel};
use std::thread;

use block2::RcBlock;
use eframe::egui::Context;
mod raster;
use objc2::rc::Retained;
use objc2::runtime::{AnyObject, Bool, NSObject, NSObjectProtocol, ProtocolObject};
use objc2::{AnyThread, MainThreadMarker, MainThreadOnly, define_class, msg_send, sel};
use objc2_app_kit::{
    NSApplication, NSBackingStoreType, NSPrintInfo, NSPrintOperation, NSWindow, NSWindowStyleMask,
    NSWindowWillCloseNotification,
};
use objc2_foundation::{NSData, NSNotificationCenter, NSPoint, NSRect, NSSize, NSString};
use objc2_pdf_kit::{PDFDocument, PDFPrintScalingMode, PDFView};
use raster::raster_pdf;

use crate::document::{Document, RenderedPage, clamp_render_scale};
use crate::tab::DocTab;

/// 非 PDF 格式常规页面用 144 DPI，超大页面按位图预算降低分辨率。
const PRINT_SCALE: f32 = 2.0;
const MAX_PRINT_SIDE: usize = 8192;
const MAX_PRINT_PIXELS: u64 = 16_000_000;

struct PreviewWindow {
    window: Retained<NSWindow>,
    document: Retained<PDFDocument>,
    close_observer: Retained<ProtocolObject<dyn NSObjectProtocol>>,
    closed: Receiver<()>,
}

thread_local! {
    static PREVIEW: RefCell<Vec<PreviewWindow>> = const { RefCell::new(Vec::new()) };
}

/// 在菜单事件发生时捕获前台预览，不能等主窗口处理命令后再查询焦点。
pub fn print_key_preview() -> bool {
    let mtm = unsafe { MainThreadMarker::new_unchecked() };
    let Some(window) = NSApplication::sharedApplication(mtm).keyWindow() else {
        return false;
    };
    let document = PREVIEW.with(|previews| {
        previews
            .borrow()
            .iter()
            .find(|preview| Retained::as_ptr(&preview.window) == Retained::as_ptr(&window))
            .map(|preview| preview.document.clone())
    });
    let Some(document) = document else {
        return false;
    };
    if let Err(error) = print_document(&document) {
        PRINT_RESULTS.with(|results| results.borrow_mut().push(format!("打印失败：{error}")));
    }
    true
}

/// 预览位于前台时，由原生菜单关闭预览窗口。
pub fn close_key_preview() -> bool {
    let mtm = unsafe { MainThreadMarker::new_unchecked() };
    let Some(window) = NSApplication::sharedApplication(mtm).keyWindow() else {
        return false;
    };
    let is_preview = PREVIEW.with(|previews| {
        previews
            .borrow()
            .iter()
            .any(|preview| Retained::as_ptr(&preview.window) == Retained::as_ptr(&window))
    });
    if is_preview {
        window.performClose(None);
    }
    is_preview
}

fn remove_closed_previews() {
    PREVIEW.with(|previews| {
        previews.borrow_mut().retain(|preview| {
            if preview.closed.try_recv().is_err() {
                return true;
            }
            unsafe {
                NSNotificationCenter::defaultCenter()
                    .removeObserver(preview.close_observer.as_ref());
            }
            false
        });
    });
}

enum PrintInput {
    Pdf(Receiver<Result<Arc<[u8]>, String>>),
    Raster(
        Receiver<Result<tempfile::NamedTempFile, String>>,
        Arc<AtomicBool>,
    ),
}

enum ReadyData {
    Pdf(Arc<[u8]>),
    Raster(tempfile::NamedTempFile),
}

impl PrintInput {
    fn cancelled(&self) -> bool {
        matches!(self, Self::Raster(_,flag) if flag.load(Ordering::Relaxed))
    }

    fn receive(&self) -> Result<Result<ReadyData, String>, TryRecvError> {
        match self {
            Self::Pdf(rx) => rx.try_recv().map(|r| r.map(ReadyData::Pdf)),
            Self::Raster(rx, _) => rx.try_recv().map(|r| r.map(ReadyData::Raster)),
        }
    }
}

/// 后台准备中的打印任务（仅主线程访问）。
struct PrintTask {
    rx: PrintInput,
    preview: bool,
    title: String,
}

thread_local! {
    static PENDING_PRINT: RefCell<VecDeque<PrintTask>> = const { RefCell::new(VecDeque::new()) };
}

/// 打印当前标签页：后台准备 PDF 数据，完成后在主线程弹出打印面板。
pub fn print_tab(tab: &DocTab, ctx: &Context) -> Result<(), String> {
    start_print(tab, false, ctx)
}

/// 打开打印预览窗口（⌥⌘P），内容与将要打印的 PDF 完全一致；同样异步准备。
pub fn print_preview(tab: &DocTab, ctx: &Context) -> Result<(), String> {
    start_print(tab, true, ctx)
}

fn start_print(tab: &DocTab, preview: bool, ctx: &Context) -> Result<(), String> {
    let raster = tab.doc.original_pdf().is_none();
    if PENDING_PRINT.with(|p| {
        let tasks = p.borrow();
        tasks.len() >= 4
            || (raster
                && tasks
                    .iter()
                    .any(|task| matches!(task.rx, PrintInput::Raster(..))))
    }) {
        return Err("打印准备队列已满，请等待当前任务完成".into());
    }
    let rx = request_print_data(tab, ctx)?;
    let title = tab.title.clone();
    PENDING_PRINT.with(|p| p.borrow_mut().push_back(PrintTask { rx, preview, title }));
    ctx.request_repaint();
    Ok(())
}

fn request_print_data(tab: &DocTab, ctx: &Context) -> Result<PrintInput, String> {
    if tab.doc.original_pdf().is_some() {
        // 由同一个 worker 按提交顺序处理编辑和快照，刚提交的修改也会被打印。
        return tab.request_pdf_snapshot().map(PrintInput::Pdf);
    }

    let source = tab.doc.source();
    let (tx, rx) = channel();
    let worker_ctx = ctx.clone();
    let cancel = Arc::new(AtomicBool::new(false));
    let flag = cancel.clone();
    thread::Builder::new()
        .name("print-prepare".into())
        .spawn(move || {
            let result = source.open().and_then(|doc| raster_pdf(&doc, &flag));
            let _ = tx.send(result);
            worker_ctx.request_repaint();
        })
        .map_err(|e| format!("创建打印任务失败：{e}"))?;
    Ok(PrintInput::Raster(rx, cancel))
}

pub fn busy() -> bool {
    ACTIVE_PRINT.get().is_some() || PENDING_PRINT.with(|tasks| !tasks.borrow().is_empty())
}

pub fn cancelling() -> bool {
    PENDING_PRINT.with(|tasks| tasks.borrow().iter().any(|t| t.rx.cancelled()))
}

pub fn pending_count() -> usize {
    PENDING_PRINT.with(|p| p.borrow().iter().filter(|t| !t.rx.cancelled()).count())
}

/// 仅取消尚未进入系统面板的任务。转换线程退出前继续保留它的名额。
pub fn cancel_pending() {
    PENDING_PRINT.with(|p| {
        p.borrow_mut().retain(|task| match &task.rx {
            PrintInput::Pdf(_) => false,
            PrintInput::Raster(_, flag) => {
                flag.store(true, Ordering::Relaxed);
                true
            }
        })
    });
}

/// 每帧由 UI 调用：数据准备好后在主线程弹出打印面板或预览窗口。
pub fn poll(ctx: &Context) -> Option<String> {
    remove_closed_previews();
    let ready = PENDING_PRINT.with(|p| {
        let mut tasks = p.borrow_mut();
        for _ in 0..tasks.len() {
            let task = tasks.pop_front()?;
            if task.rx.cancelled() {
                if matches!(task.rx.receive(), Err(TryRecvError::Empty)) {
                    tasks.push_back(task);
                }
                continue;
            }
            if !task.preview && ACTIVE_PRINT.get().is_some() {
                tasks.push_back(task);
                continue;
            }
            match task.rx.receive() {
                Ok(result) => return Some((task, result)),
                Err(TryRecvError::Empty) => tasks.push_back(task),
                Err(TryRecvError::Disconnected) => {
                    return Some((task, Err("打印任务线程已退出".into())));
                }
            }
        }
        if !tasks.is_empty() {
            ctx.request_repaint_after(std::time::Duration::from_millis(50));
        }
        None
    });
    let (task, data) = ready?;
    let result = data.and_then(pdf_document).and_then(|doc| {
        if task.preview {
            show_preview(&doc, &task.title, ctx);
            Ok(())
        } else {
            print_document(&doc)
        }
    });
    ctx.request_repaint();
    result.err().map(|error| {
        let action = if task.preview {
            "打印预览"
        } else {
            "打印"
        };
        log::error!("{action}失败：{error}");
        format!("{action}「{}」失败：{error}", task.title)
    })
}

fn pdf_document(input: ReadyData) -> Result<Retained<PDFDocument>, String> {
    let data = match input {
        ReadyData::Pdf(bytes) => NSData::with_bytes(&bytes),
        ReadyData::Raster(file) => {
            let path = file.path().to_str().ok_or("打印临时路径无效")?;
            NSData::dataWithContentsOfFile_options_error(
                &NSString::from_str(path),
                objc2_foundation::NSDataReadingOptions::MappedAlways,
            )
            .map_err(|e| format!("读取打印临时文件失败：{e}"))?
        }
    };
    let document = unsafe { PDFDocument::initWithData(PDFDocument::alloc(), &data) }
        .ok_or_else(|| "系统无法打开该文档进行打印".to_string())?;
    if unsafe { document.isLocked() } {
        return Err("该 PDF 已加密，系统无法打开".into());
    }
    Ok(document)
}

define_class!(
    #[unsafe(super(NSObject))]
    #[thread_kind = MainThreadOnly]
    #[name = "SmartPDFProPrintDelegate"]
    pub struct PrintDelegate;

    impl PrintDelegate {
        #[unsafe(method(printOperationDidRun:success:contextInfo:))]
        fn did_run(&self, _operation: &NSPrintOperation, success: Bool, _context: *mut c_void) {
            // canSpawnSeparateThread=false 保证本回调在主线程执行。
            let current = mark_print_finished(_context.addr());
            let message = if success.as_bool() {
                "打印完成".to_owned()
            } else {
                "打印失败或已取消".to_owned()
            };
            if current {
                PRINT_RESULTS.with(|results| results.borrow_mut().push(message));
                crate::sysmenu::wake_ui();
            }
            PRINT_DELEGATES.with(|delegates| {
                let finished = self as *const Self as *const ();
                delegates
                    .borrow_mut()
                    .retain(|delegate| Retained::as_ptr(delegate) as *const () != finished);
            });
        }
    }
);

thread_local! {
    static PRINT_DELEGATES: RefCell<Vec<Retained<PrintDelegate>>> = const { RefCell::new(Vec::new()) };
}

// 主线程独占。只允许当前任务的回调解除保护，面板可长时间保持打开。
thread_local! {
    static ACTIVE_PRINT: Cell<Option<usize>> = const { Cell::new(None) };
    static NEXT_PRINT: Cell<usize> = const { Cell::new(1) };
}

fn mark_print_started() -> Option<usize> {
    if ACTIVE_PRINT.get().is_some() {
        return None;
    }
    let id = NEXT_PRINT.get();
    NEXT_PRINT.set(id.wrapping_add(1).max(1));
    ACTIVE_PRINT.set(Some(id));
    Some(id)
}

fn mark_print_finished(id: usize) -> bool {
    if ACTIVE_PRINT.get() != Some(id) {
        return false;
    }
    ACTIVE_PRINT.set(None);
    true
}

thread_local! {
    /// did_run 的结果反馈（打印完成/失败/取消），由 UI 每帧取用（D-4）。
    /// canSpawnSeparateThread=false 保证 did_run 在主线程，与取用同线程。
    static PRINT_RESULTS: RefCell<Vec<String>> = const { RefCell::new(Vec::new()) };
}

/// 取出最近一条打印结果反馈（无则 None）。仅主线程（egui 回调）调用。
pub fn take_result_message() -> Option<String> {
    PRINT_RESULTS.with(|results| results.borrow_mut().pop())
}

impl PrintDelegate {
    fn new() -> Retained<Self> {
        unsafe {
            let mtm = MainThreadMarker::new_unchecked();
            let this = mtm.alloc::<Self>().set_ivars(());
            msg_send![super(this), init]
        }
    }
}

fn print_document(pdf_doc: &PDFDocument) -> Result<(), String> {
    if !unsafe { pdf_doc.allowsPrinting() } {
        return Err("该 PDF 禁止打印".into());
    }
    // P1-4：打印操作进行中时再创建 NSPrintOperation 会抛
    // NSPrintOperationExistsException（objc2 默认让 ObjC 异常 abort），
    // 这里直接拒绝。did_run 在操作结束（含取消）时清除标志。
    let mtm = unsafe { MainThreadMarker::new_unchecked() };
    let busy = "已有打印操作正在进行，请等待其完成";
    if NSPrintOperation::currentOperation(mtm).is_some() {
        return Err(busy.into());
    }
    let id = mark_print_started().ok_or_else(|| busy.to_owned())?;
    let info = NSPrintInfo::sharedPrintInfo();
    // D-3：用 PDFDocument 的打印操作工厂保留自动旋转与「缩放ToFit 纸张」
    // （原 printWithInfo_autoRotate_pageScaling 的能力，9bdc262 改裸
    // NSPrintOperation 时丢失）。
    let Some(operation) = (unsafe {
        pdf_doc.printOperationForPrintInfo_scalingMode_autoRotate(
            Some(&info),
            PDFPrintScalingMode::PageScaleToFit,
            true,
            mtm,
        )
    }) else {
        mark_print_finished(id);
        return Err("系统无法创建打印操作".into());
    };
    // 打印面板的其余标签由 AppKit 按系统语言本地化，应用无法逐项覆盖；
    // 默认按钮标题可显式设为中文，避免系统为英文时按钮显示 "Print"。
    operation
        .printPanel()
        .setDefaultButtonTitle(Some(&NSString::from_str("打印")));
    // D-1：委托回调必须留在主线程（objc2 MainThreadOnly 类契约与 thread_local
    // 委托注册表）；派生独立线程会让 did_run 在后台线程执行导致委托泄漏。
    operation.setCanSpawnSeparateThread(false);

    // 打印面板以 sheet 方式异步显示，避免 runOperation 阻塞 egui 的帧循环。
    let app = NSApplication::sharedApplication(mtm);
    if let Some(window) = app.keyWindow().or_else(|| app.mainWindow()) {
        let delegate = PrintDelegate::new();
        let delegate_ptr = Retained::as_ptr(&delegate) as *const AnyObject;
        PRINT_DELEGATES.with(|delegates| delegates.borrow_mut().push(delegate));
        unsafe {
            operation.runOperationModalForWindow_delegate_didRunSelector_contextInfo(
                &window,
                Some(&*delegate_ptr),
                Some(sel!(printOperationDidRun:success:contextInfo:)),
                std::ptr::without_provenance_mut(id),
            );
        }
    } else {
        // 没有可用窗口时退回同步打印，保证功能仍可用。
        // D-2：检查返回值，失败/取消时上报而不是静默吞掉。
        let ok = operation.runOperation();
        mark_print_finished(id);
        if !ok {
            return Err("打印未完成（可能被取消或失败）".into());
        }
    }
    Ok(())
}

fn show_preview(pdf_doc: &Retained<PDFDocument>, title: &str, ctx: &Context) {
    let mtm = unsafe { MainThreadMarker::new_unchecked() };
    let view = unsafe { PDFView::new(mtm) };
    unsafe {
        view.setDocument(Some(pdf_doc));
        view.setAutoScales(true);
    }

    let rect = NSRect::new(NSPoint::new(120.0, 120.0), NSSize::new(900.0, 720.0));
    let style = NSWindowStyleMask::Titled
        | NSWindowStyleMask::Closable
        | NSWindowStyleMask::Miniaturizable
        | NSWindowStyleMask::Resizable;
    // NSBackingStoreBuffered = 2（objc2 0.3 只暴露了已废弃的具名常量）。
    let window = unsafe {
        NSWindow::initWithContentRect_styleMask_backing_defer(
            NSWindow::alloc(mtm),
            rect,
            style,
            NSBackingStoreType(2),
            false,
        )
    };
    // 由 Rust 管理窗口生命周期。关闭通知只标记，待返回 egui 后再释放。
    unsafe { window.setReleasedWhenClosed(false) };
    let (close_tx, closed) = channel();
    let preview_ctx = ctx.clone();
    let on_close = RcBlock::new(move |_| {
        let _ = close_tx.send(());
        preview_ctx.request_repaint();
    });
    let close_observer = unsafe {
        NSNotificationCenter::defaultCenter().addObserverForName_object_queue_usingBlock(
            Some(NSWindowWillCloseNotification),
            Some(window.as_ref()),
            None,
            &on_close,
        )
    };
    window.setTitle(&NSString::from_str(&format!("打印预览 — {title}")));
    window.setContentView(Some(&view));
    window.makeKeyAndOrderFront(None);
    PREVIEW.with(|p| {
        p.borrow_mut().push(PreviewWindow {
            window,
            document: pdf_doc.clone(),
            close_observer,
            closed,
        })
    });
}

#[cfg(test)]
mod tests {
    use super::*;
    use mupdf::{Size, pdf::PdfDocument};
    use std::path::Path;

    #[test]
    fn reentry_and_stale_print_callbacks_are_rejected() {
        let first = mark_print_started().unwrap();
        assert!(mark_print_started().is_none());
        assert!(mark_print_finished(first));
        let second = mark_print_started().unwrap();
        assert!(!mark_print_finished(first));
        assert!(mark_print_started().is_none());
        assert!(mark_print_finished(second));
    }

    #[test]
    fn polling_preserves_all_queued_print_tasks_and_wakes_the_ui() {
        let (tx_a, rx_a) = channel();
        let (tx_b, rx_b) = channel();
        PENDING_PRINT.with(|pending| {
            let mut tasks = pending.borrow_mut();
            tasks.clear();
            tasks.push_back(PrintTask {
                rx: PrintInput::Pdf(rx_a),
                preview: false,
                title: "A".into(),
            });
            tasks.push_back(PrintTask {
                rx: PrintInput::Pdf(rx_b),
                preview: true,
                title: "B".into(),
            });
        });
        let ctx = Context::default();
        let mut output = ctx.run_ui(Default::default(), |_| assert!(poll(&ctx).is_none()));
        assert!(
            output
                .viewport_output
                .values()
                .any(|v| v.repaint_delay <= std::time::Duration::from_millis(50))
        );
        output.textures_delta.clear();
        PENDING_PRINT.with(|pending| {
            let tasks = pending.borrow();
            assert_eq!(
                tasks
                    .iter()
                    .map(|task| task.title.as_str())
                    .collect::<Vec<_>>(),
                ["A", "B"]
            );
        });
        tx_b.send(Err("ready".into())).unwrap();
        assert!(poll(&ctx).unwrap().contains("ready"));
        assert_eq!(PENDING_PRINT.with(|p| p.borrow().len()), 1);
        PENDING_PRINT.with(|p| p.borrow_mut().clear());
        drop((tx_a, tx_b));
    }

    #[test]
    fn cancelling_pending_print_releases_slot_after_worker_exits() {
        let (tx, rx) = channel();
        let flag = Arc::new(AtomicBool::new(false));
        PENDING_PRINT.with(|p| {
            p.borrow_mut().push_back(PrintTask {
                rx: PrintInput::Raster(rx, flag.clone()),
                preview: false,
                title: "cancel".into(),
            })
        });
        cancel_pending();
        assert_eq!(pending_count(), 0);
        assert!(cancelling());
        assert!(flag.load(Ordering::Relaxed));
        tx.send(Err("cancelled".into())).unwrap();
        assert!(poll(&Context::default()).is_none());
        assert!(PENDING_PRINT.with(|p| p.borrow().is_empty()));
        assert!(!cancelling());
    }

    #[test]
    fn print_preparation_error_is_returned_to_the_reader() {
        let (tx, rx) = channel();
        tx.send(Err("测试错误".into())).unwrap();
        PENDING_PRINT.with(|pending| {
            pending.borrow_mut().push_back(PrintTask {
                rx: PrintInput::Pdf(rx),
                preview: true,
                title: "示例".into(),
            })
        });
        let ctx = Context::default();
        let mut output = ctx.run_ui(Default::default(), |_| {
            assert_eq!(
                poll(&ctx).as_deref(),
                Some("打印预览「示例」失败：测试错误")
            );
        });
        output.textures_delta.clear();
    }

    #[test]
    fn pdf_print_uses_unsaved_annotations_queued_before_the_request() {
        use crate::annotations::{AnnotationCommand, AnnotationKind};
        use mupdf::pdf::AnnotationFlags;
        use std::time::Duration;

        let mut tab = DocTab::open(Path::new("samples/demo.pdf")).unwrap();
        let ctx = Context::default();
        let note = "Unsaved note for printing";
        tab.edit_annotation(
            AnnotationCommand::Add {
                page: 0,
                kind: AnnotationKind::Note,
                rect: [50.0, 60.0, 70.0, 80.0],
                text: note.into(),
            },
            &ctx,
        )
        .unwrap();

        // UI 尚未取走编辑结果，快照也必须包含刚提交的批注。
        let PrintInput::Pdf(receiver) = request_print_data(&tab, &ctx).unwrap() else {
            panic!()
        };
        let bytes = receiver
            .recv_timeout(Duration::from_secs(15))
            .unwrap()
            .unwrap();
        let pdf = PdfDocument::from_bytes(&bytes).unwrap();
        let page = pdf.load_pdf_page(0).unwrap();
        let annotation = page
            .annotations()
            .find(|annotation| annotation.contents().ok().flatten() == Some(note))
            .expect("打印快照应包含未另存的便笺");
        assert!(
            annotation
                .flags()
                .unwrap()
                .contains(AnnotationFlags::IS_PRINT)
        );
    }

    #[test]
    fn pdf_print_uses_the_current_page_layout() {
        use crate::page_edit::PageEdit;
        use std::time::Duration;

        let mut source = PdfDocument::new();
        source.new_page(Size::new(100.0, 200.0)).unwrap();
        source.new_page(Size::new(150.0, 250.0)).unwrap();
        let mut bytes = Vec::new();
        source.write_to(&mut bytes).unwrap();
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("original.pdf");
        std::fs::write(&path, &bytes).unwrap();
        let mut tab = DocTab::open(&path).unwrap();
        let ctx = Context::default();

        // The pending rotation already applies to printing before the UI is updated.
        tab.request_page_edit(
            PageEdit::Rotate {
                pages: vec![1],
                clockwise: true,
            },
            &ctx,
        )
        .unwrap();
        let PrintInput::Pdf(receiver) = request_print_data(&tab, &ctx).unwrap() else {
            panic!()
        };
        let bytes = receiver
            .recv_timeout(Duration::from_secs(15))
            .unwrap()
            .unwrap();
        let pdf = PdfDocument::from_bytes(&bytes).unwrap();
        let bounds = pdf.load_pdf_page(1).unwrap().bounds().unwrap();
        assert_eq!((bounds.width(), bounds.height()), (250.0, 150.0));
    }

    #[test]
    fn raster_print_pdf_preserves_page_sizes_and_embeds_each_image() {
        let doc = Document::open(Path::new("samples/sample.ofd")).unwrap();
        assert!(raster_pdf(&doc, &AtomicBool::new(true)).is_err());
        let file = raster_pdf(&doc, &AtomicBool::new(false)).unwrap();
        let bytes = std::fs::read(file.path()).unwrap();
        let pdf = PdfDocument::from_bytes(&bytes).unwrap();
        assert_eq!(pdf.page_count().unwrap() as usize, doc.page_count);
        for index in 0..doc.page_count {
            let page = pdf.load_pdf_page(index as i32).unwrap();
            let bounds = page.bounds().unwrap();
            let (width, height) = doc.page_size_pt(index);
            assert!((bounds.width() - width).abs() < 0.1);
            assert!((bounds.height() - height).abs() < 0.1);
            assert_eq!(page.images().unwrap().len(), 1);
        }
    }

    #[test]
    fn oversized_svg_print_keeps_paper_size_and_bounds_the_bitmap() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("poster.svg");
        std::fs::write(
            &path,
            r#"<svg xmlns="http://www.w3.org/2000/svg" width="20000pt" height="10000pt">
            <rect width="100%" height="100%" fill="navy"/>
            </svg>"#,
        )
        .unwrap();
        let doc = Document::open(&path).unwrap();
        assert!(doc.original_pdf().is_none());
        let (width, height) = doc.page_size_pt(0);
        assert!(f64::from(width * height * PRINT_SCALE.powi(2)) > MAX_PRINT_PIXELS as f64);

        let file = raster_pdf(&doc, &AtomicBool::new(false)).unwrap();
        let bytes = std::fs::read(file.path()).unwrap();
        let pdf = PdfDocument::from_bytes(&bytes).unwrap();
        let page = pdf.load_pdf_page(0).unwrap();
        let bounds = page.bounds().unwrap();
        assert_eq!((bounds.width(), bounds.height()), (width, height));
        let image = &page.images().unwrap()[0];
        assert!(image.width.max(image.height) as usize <= MAX_PRINT_SIDE);
        assert!(u64::from(image.width) * u64::from(image.height) <= MAX_PRINT_PIXELS);
    }
}
