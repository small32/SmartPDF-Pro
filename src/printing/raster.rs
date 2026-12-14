//! 逐页写入可映射的临时 PDF。只缓存当前位图、压缩缓冲区和对象偏移。
use super::{
    Document, MAX_PRINT_PIXELS, MAX_PRINT_SIDE, PRINT_SCALE, RenderedPage, clamp_render_scale,
};
use flate2::{Compression, write::ZlibEncoder};
use std::io::{self, BufWriter, Seek, Write};
use std::sync::atomic::{AtomicBool, Ordering};
use tempfile::NamedTempFile;

pub(super) fn raster_pdf(doc: &Document, cancel: &AtomicBool) -> Result<NamedTempFile, String> {
    if doc.page_count == 0 {
        return Err("文档没有可打印的页面".into());
    }
    let mut file = NamedTempFile::new().map_err(|e| e.to_string())?;
    write_pdf(doc, cancel, BufWriter::new(file.as_file_mut()))
        .map_err(|e| format!("生成打印文件失败：{e}"))?;
    Ok(file)
}

fn write_pdf(doc: &Document, cancel: &AtomicBool, mut out: impl Write + Seek) -> io::Result<()> {
    let mut offsets = Vec::new();
    out.write_all(b"%PDF-1.5\n%\xe2\xe3\xcf\xd3\n")?;
    let mut object = |out: &mut dyn Output| -> io::Result<()> {
        let offset = out.stream_position()?;
        if offset >= 10_000_000_000 {
            return Err(io::Error::other("打印文件过大，请分段打印"));
        }
        offsets.push(offset);
        writeln!(out, "{} 0 obj", offsets.len())
    };
    object(&mut out)?;
    writeln!(out, "<< /Type /Catalog /Pages 2 0 R >>\nendobj")?;
    object(&mut out)?;
    write!(out, "<< /Type /Pages /Count {} /Kids [", doc.page_count)?;
    for i in 0..doc.page_count {
        write!(out, "{} 0 R ", 3 + i * 4)?;
    }
    writeln!(out, "] >>\nendobj")?;
    for i in 0..doc.page_count {
        if cancel.load(Ordering::Relaxed) {
            return Err(io::Error::other("已取消打印"));
        }
        let (w, h) = doc.page_size_pt(i);
        if ![w, h].iter().all(|v| v.is_finite() && *v > 0.) {
            return Err(io::Error::other(format!("第 {} 页尺寸无效", i + 1)));
        }
        let scale = clamp_render_scale(w, h, PRINT_SCALE, MAX_PRINT_SIDE, MAX_PRINT_PIXELS);
        let RenderedPage {
            width,
            height,
            rgba,
        } = doc.render_page(i, scale).map_err(io::Error::other)?;
        if width == 0
            || height == 0
            || width
                .checked_mul(height)
                .is_none_or(|n| n as u64 > MAX_PRINT_PIXELS || n * 4 != rgba.len())
        {
            return Err(io::Error::other("打印位图尺寸无效"));
        }
        let id = 3 + i * 4;
        object(&mut out)?;
        writeln!(
            out,
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 {w} {h}] /Resources << /XObject << /Im {} 0 R >> >> /Contents {} 0 R >>\nendobj",
            id + 2,
            id + 1
        )?;
        let ops = format!("q {w} 0 0 {h} 0 0 cm /Im Do Q\n");
        object(&mut out)?;
        writeln!(
            out,
            "<< /Length {} >>\nstream\n{ops}endstream\nendobj",
            ops.len()
        )?;
        object(&mut out)?;
        writeln!(
            out,
            "<< /Type /XObject /Subtype /Image /Width {width} /Height {height} /ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /FlateDecode /Length {} 0 R >>\nstream",
            id + 3
        )?;
        let start = out.stream_position()?;
        let mut encoder = ZlibEncoder::new(&mut out, Compression::fast());
        let mut rgb = Vec::with_capacity(width * 3);
        for row in rgba.chunks_exact(width * 4) {
            rgb.clear();
            for pixel in row.as_chunks::<4>().0 {
                rgb.extend_from_slice(&pixel[..3]);
            }
            encoder.write_all(&rgb)?;
        }
        encoder.finish()?;
        let length = out.stream_position()? - start;
        writeln!(out, "\nendstream\nendobj")?;
        object(&mut out)?;
        writeln!(out, "{length}\nendobj")?;
    }
    let xref = out.stream_position()?;
    let size = offsets.len() + 1;
    writeln!(out, "xref\n0 {size}\n0000000000 65535 f ")?;
    for offset in offsets {
        writeln!(out, "{offset:010} 00000 n ")?;
    }
    writeln!(
        out,
        "trailer\n<< /Size {size} /Root 1 0 R >>\nstartxref\n{xref}\n%%EOF"
    )?;
    out.flush()
}

trait Output: Write + Seek {}
impl<T: Write + Seek> Output for T {}
