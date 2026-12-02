//! macOS 原生打印（⌘P）。
//!
//! - PDF：直接把原始文件交给 PDFKit 的 `PDFDocument`，矢量输出、支持打印面板的页码范围与缩放。
//! - EPUB/CBZ/OFD 等非 PDF：按 144 DPI 逐页渲染成位图，用仓库已有的 MuPDF 合成内存中的 PDF，
//!   再走同一条 PDFKit 打印链路（这些格式本身没有可交给系统的 PDF 数据流）。
//!
//! 准备打印数据（非 PDF 的整本栅格化）在后台线程完成，避免阻塞 egui UI；
//! 打印面板与预览窗口仍只在主线程（egui 回调）中创建。

use std::cell::RefCell;
use std::collections::VecDeque;
use std::sync::Arc;
use std::sync::mpsc::{Receiver, TryRecvError, channel};
use std::thread;

use block2::RcBlock;
use eframe::egui::Context;
use mupdf::pdf::{InsertImageOptions, PageImageSource, PdfDocument, PdfWriteOptions};
use mupdf::{Colorspace, Pixmap, Rect, Size};
use objc2::rc::Retained;
use objc2::runtime::{NSObjectProtocol, ProtocolObject};
use objc2::{AnyThread, MainThreadMarker, MainThreadOnly};
use objc2_app_kit::{
    NSApplication, NSBackingStoreType, NSPrintInfo, NSWindow, NSWindowStyleMask,
    NSWindowWillCloseNotification,
};
use objc2_foundation::{NSData, NSNotificationCenter, NSPoint, NSRect, NSSize, NSString};
use objc2_pdf_kit::{PDFDocument, PDFPrintScalingMode, PDFView};

use crate::document::{Document, DocumentSource, RenderedPage};
use crate::tab::DocTab;

/// 非 PDF 格式打印时的渲染倍率：2 px/pt = 144 DPI，兼顾清晰度与内存。
const PRINT_SCALE: f32 = 2.0;

struct PreviewWindow {
    window: Retained<NSWindow>,
    _document: Retained<PDFDocument>,
    close_observer: Retained<ProtocolObject<dyn NSObjectProtocol>>,
    closed: Receiver<()>,
}

thread_local! {
    static PREVIEW: RefCell<Vec<PreviewWindow>> = const { RefCell::new(Vec::new()) };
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

enum PrintSource {
    Pdf(Arc<[u8]>),
    Raster(DocumentSource),
}

/// 后台准备中的打印任务（仅主线程访问）。
struct PrintTask {
    rx: Receiver<Result<Arc<[u8]>, String>>,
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
    let source = match tab.doc.original_pdf() {
        Some(pdf) => PrintSource::Pdf(pdf),
        None => PrintSource::Raster(tab.doc.source()),
    };
    let title = tab.title.clone();
    let (tx, rx) = channel();
    let worker_ctx = ctx.clone();
    thread::Builder::new()
        .name("print-prepare".into())
        .spawn(move || {
            let result = prepare_bytes(source);
            let _ = tx.send(result);
            worker_ctx.request_repaint();
        })
        .map_err(|e| format!("创建打印任务失败：{e}"))?;
    PENDING_PRINT.with(|p| p.borrow_mut().push_back(PrintTask { rx, preview, title }));
    ctx.request_repaint();
    Ok(())
}

/// 每帧由 UI 调用：数据准备好后在主线程弹出打印面板或预览窗口。
pub fn poll(ctx: &Context) -> Option<String> {
    remove_closed_previews();
    let task = PENDING_PRINT.with(|p| p.borrow_mut().pop_front())?;
    let result = match task.rx.try_recv() {
        Ok(bytes) => bytes
            .and_then(|bytes| pdf_document(&bytes))
            .and_then(|doc| {
                if task.preview {
                    show_preview(&doc, &task.title, ctx);
                    Ok(())
                } else {
                    print_document(&doc)
                }
            }),
        Err(TryRecvError::Empty) => {
            PENDING_PRINT.with(|p| p.borrow_mut().push_front(task));
            ctx.request_repaint_after(std::time::Duration::from_millis(50));
            return None;
        }
        Err(TryRecvError::Disconnected) => Err("打印任务线程已退出".into()),
    };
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

fn prepare_bytes(source: PrintSource) -> Result<Arc<[u8]>, String> {
    match source {
        PrintSource::Pdf(bytes) => Ok(bytes),
        PrintSource::Raster(source) => raster_pdf(&source.open()?).map(Into::into),
    }
}

fn pdf_document(bytes: &[u8]) -> Result<Retained<PDFDocument>, String> {
    let data = NSData::with_bytes(bytes);
    let document = unsafe { PDFDocument::initWithData(PDFDocument::alloc(), &data) }
        .ok_or_else(|| "系统无法打开该文档进行打印".to_string())?;
    if unsafe { document.isLocked() } {
        return Err("该 PDF 已加密，系统无法打开".into());
    }
    Ok(document)
}

fn print_document(pdf_doc: &PDFDocument) -> Result<(), String> {
    if !unsafe { pdf_doc.allowsPrinting() } {
        return Err("该 PDF 禁止打印".into());
    }
    let mtm = unsafe { MainThreadMarker::new_unchecked() };
    let view = unsafe { PDFView::new(mtm) };
    unsafe {
        view.setDocument(Some(pdf_doc));
        view.setAutoScales(true);
    }
    let info = NSPrintInfo::sharedPrintInfo();
    unsafe {
        view.printWithInfo_autoRotate_pageScaling(&info, true, PDFPrintScalingMode::PageScaleToFit);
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
            _document: pdf_doc.clone(),
            close_observer,
            closed,
        })
    });
}

/// 把每页位图作为图像插入 PDF。通过返回 Result 的 MuPDF API 明确完成写入。
fn raster_pdf(doc: &Document) -> Result<Vec<u8>, String> {
    if doc.page_count == 0 {
        return Err("文档没有可打印的页面".into());
    }
    let mut pdf = PdfDocument::new();
    for page_idx in 0..doc.page_count {
        let RenderedPage {
            rgba,
            width,
            height,
        } = doc.render_page(page_idx, PRINT_SCALE)?;
        let mut pixmap =
            Pixmap::new_with_w_h(&Colorspace::device_rgb(), width as i32, height as i32, true)
                .map_err(|e| e.to_string())?;
        pixmap.samples_mut().copy_from_slice(&rgba);
        let (w_pt, h_pt) = doc.page_size_pt(page_idx);
        let mut page = pdf
            .new_page(Size::new(w_pt, h_pt))
            .map_err(|e| e.to_string())?;
        page.insert_image(
            &mut pdf,
            Rect::new(0.0, 0.0, w_pt, h_pt),
            PageImageSource::Pixmap(&pixmap),
            InsertImageOptions::default(),
        )
        .map_err(|e| e.to_string())?;
    }
    let mut options = PdfWriteOptions::default();
    options.set_compress(true).set_compress_images(true);
    let mut bytes = Vec::new();
    pdf.write_to_with_options(&mut bytes, options)
        .map_err(|e| e.to_string())?;
    Ok(bytes)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::Path;

    #[test]
    fn polling_preserves_all_queued_print_tasks_and_wakes_the_ui() {
        let (tx_a, rx_a) = channel();
        let (tx_b, rx_b) = channel();
        PENDING_PRINT.with(|pending| {
            let mut tasks = pending.borrow_mut();
            tasks.clear();
            tasks.push_back(PrintTask {
                rx: rx_a,
                preview: false,
                title: "A".into(),
            });
            tasks.push_back(PrintTask {
                rx: rx_b,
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
            let mut tasks = pending.borrow_mut();
            assert_eq!(
                tasks
                    .iter()
                    .map(|task| task.title.as_str())
                    .collect::<Vec<_>>(),
                ["A", "B"]
            );
            tasks.clear();
        });
        drop((tx_a, tx_b));
    }

    #[test]
    fn print_preparation_error_is_returned_to_the_reader() {
        let (tx, rx) = channel();
        tx.send(Err("测试错误".into())).unwrap();
        PENDING_PRINT.with(|pending| {
            pending.borrow_mut().push_back(PrintTask {
                rx,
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
    fn raster_print_pdf_preserves_page_sizes_and_embeds_each_image() {
        let doc = Document::open(Path::new("samples/sample.ofd")).unwrap();
        let bytes = raster_pdf(&doc).unwrap();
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
}
