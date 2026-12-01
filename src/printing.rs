//! macOS 原生打印（⌘P）。
//!
//! - PDF：直接把原始文件交给 PDFKit 的 `PDFDocument`，矢量输出、支持打印面板的页码范围与缩放。
//! - EPUB/CBZ/OFD 等非 PDF：按 144 DPI 逐页渲染成位图，用仓库已有的 MuPDF 合成临时 PDF，
//!   再走同一条 PDFKit 打印链路（这些格式本身没有可交给系统的 PDF 数据流）。
//!
//! 打印面板由 AppKit 在主线程呈现；本模块的函数只能在 UI 线程（egui 回调）中调用。

use std::cell::RefCell;

use mupdf::{ColorParams, Colorspace, DocumentWriter, Image, Matrix, Pixmap, Rect};
use objc2::rc::Retained;
use objc2::{AnyThread, MainThreadMarker, MainThreadOnly};
use objc2_app_kit::{
    NSBackingStoreType, NSPrintInfo, NSWindow, NSWindowStyleMask,
};
use objc2_foundation::{NSData, NSString, NSPoint, NSRect, NSSize};
use objc2_pdf_kit::{PDFDocument, PDFPrintScalingMode, PDFView};

use crate::document::RenderedPage;
use crate::tab::DocTab;

/// 非 PDF 格式打印时的渲染倍率：2 px/pt = 144 DPI，兼顾清晰度与内存。
const PRINT_SCALE: f32 = 2.0;

// 预览窗口（仅主线程）：持有窗口避免其被释放，同时记住 PDFDocument 供后续打印复用。
thread_local! {
    static PREVIEW: RefCell<Option<(Retained<NSWindow>, Retained<PDFDocument>)>> =
        const { RefCell::new(None) };
}

/// 打印当前标签页。出错时返回可直接显示给用户的中文说明。
pub fn print_tab(tab: &DocTab) -> Result<(), String> {
    let bytes = printable_bytes(tab)?;
    let pdf_doc = pdf_document(&bytes)?;
    print_document(&pdf_doc);
    Ok(())
}

/// 打开原生打印预览窗口（⌥⌘P）。窗口内容是「将要打印的那份 PDF」，与实际打印一致。
pub fn print_preview(tab: &DocTab) -> Result<(), String> {
    let bytes = printable_bytes(tab)?;
    let pdf_doc = pdf_document(&bytes)?;
    let mtm = unsafe { MainThreadMarker::new_unchecked() };

    let view = unsafe { PDFView::new(mtm) };
    unsafe {
        view.setDocument(Some(&pdf_doc));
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
    window.setTitle(&NSString::from_str(&format!("打印预览 — {}", tab.title)));
    window.setContentView(Some(&view));
    window.makeKeyAndOrderFront(None);

    PREVIEW.with(|p| *p.borrow_mut() = Some((window, pdf_doc)));
    Ok(())
}

fn printable_bytes(tab: &DocTab) -> Result<Vec<u8>, String> {
    if is_pdf_path(&tab.path) {
        std::fs::read(&tab.path).map_err(|e| format!("读取文档失败：{e}"))
    } else {
        raster_pdf(&tab.doc, tab.doc.page_count)
    }
}

fn pdf_document(bytes: &[u8]) -> Result<Retained<PDFDocument>, String> {
    let data = NSData::with_bytes(bytes);
    unsafe { PDFDocument::initWithData(PDFDocument::alloc(), &data) }
        .ok_or_else(|| "系统无法打开该文档进行打印（文件可能已损坏或加密）".to_string())
}

fn print_document(pdf_doc: &PDFDocument) {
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
}

fn is_pdf_path(path: &std::path::Path) -> bool {
    path.extension()
        .and_then(|e| e.to_str())
        .map(|e| e.eq_ignore_ascii_case("pdf"))
        .unwrap_or(false)
}

/// 把任意已打开文档按页渲染后合成为单份 PDF（仅用于打印）。
fn raster_pdf(doc: &crate::document::Document, page_count: usize) -> Result<Vec<u8>, String> {
    if page_count == 0 {
        return Err("文档没有可打印的页面".to_string());
    }
    let stamp = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let tmp = std::env::temp_dir().join(format!("smartpdf-print-{}-{stamp}.pdf", std::process::id()));
    let result = (|| -> Result<Vec<u8>, String> {
        let mut writer = DocumentWriter::new(tmp.as_path(), "pdf", "").map_err(|e| e.to_string())?;
        let ctm = Matrix::new_scale(1.0 / PRINT_SCALE, 1.0 / PRINT_SCALE);

        for page_idx in 0..page_count {
            let RenderedPage { rgba, width, height } = doc.render_page(page_idx, PRINT_SCALE)?;
            // MuPDF 的 device_rgb + alpha 与我们的 RGBA 输出逐字节同构。
            let mut pix = Pixmap::new_with_w_h(
                &Colorspace::device_rgb(),
                width as i32,
                height as i32,
                true,
            )
            .map_err(|e| e.to_string())?;
            pix.samples_mut().copy_from_slice(&rgba);
            let image = Image::from_pixmap(&pix).map_err(|e| e.to_string())?;

            let (w_pt, h_pt) = doc.page_size_pt(page_idx);
            let device = writer
                .begin_page(Rect::new(0.0, 0.0, w_pt, h_pt))
                .map_err(|e| e.to_string())?;
            device
                .fill_image(&image, &ctm, 1.0, ColorParams::default())
                .map_err(|e| e.to_string())?;
            writer.end_page(device).map_err(|e| e.to_string())?;
        }
        drop(writer); // 写完并 flush
        std::fs::read(&tmp).map_err(|e| format!("读取临时打印文件失败：{e}"))
    })();
    let _ = std::fs::remove_file(&tmp);
    result
}

#[cfg(test)]
mod tests {
    use super::is_pdf_path;
    use std::path::Path;

    #[test]
    fn recognizes_pdf_extension_case_insensitively() {
        assert!(is_pdf_path(Path::new("/tmp/a.pdf")));
        assert!(is_pdf_path(Path::new("/tmp/A.PDF")));
        assert!(!is_pdf_path(Path::new("/tmp/a.epub")));
        assert!(!is_pdf_path(Path::new("/tmp/noext")));
    }
}
