//! 无界面的渲染验证：直接把样本文档渲染成 PNG，确认 MuPDF 链路可用。

use std::error::Error;
use std::process::ExitCode;

use mupdf::{Colorspace, Document, ImageFormat, Matrix};

fn render_all(path: &str, out_prefix: &str) -> Result<(), Box<dyn Error>> {
    let doc = Document::open(path)?;
    let page_count = doc.page_count()?;
    println!("{path}\n  页数 = {page_count}");
    if page_count <= 0 {
        return Err(std::io::Error::other("文档没有可渲染的页面").into());
    }
    // 渲染前 2 页（EPUB 等动态排版的文档页数可能很多）
    let pages = page_count.min(2);
    for i in 0..pages {
        let page = doc.load_page(i)?;
        let bounds = page.bounds()?;
        println!(
            "  第 {} 页尺寸 = {:.0} x {:.0} pt",
            i + 1,
            bounds.width(),
            bounds.height()
        );
        let pixmap = page.to_pixmap(
            &Matrix::new_scale(1.5, 1.5),
            &Colorspace::device_rgb(),
            true,
            true,
        )?;
        let out = format!("{out_prefix}-p{i}.png");
        pixmap.save_as(&out, ImageFormat::PNG)?;
        println!("  已渲染 {} ({}x{})", out, pixmap.width(), pixmap.height());
    }
    Ok(())
}

fn main() -> ExitCode {
    let mut failed = false;
    for (path, prefix) in [
        ("samples/demo.pdf", "samples/out-pdf"),
        ("samples/demo.epub", "samples/out-epub"),
        ("samples/demo.cbz", "samples/out-cbz"),
    ] {
        if let Err(error) = render_all(path, prefix) {
            eprintln!("  !! {path} 渲染失败：{error}");
            failed = true;
        }
    }
    if failed {
        ExitCode::FAILURE
    } else {
        ExitCode::SUCCESS
    }
}
