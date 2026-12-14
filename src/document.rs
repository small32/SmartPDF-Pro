//! 文档层。
//! - 对 MuPDF 的封装：PDF/EPUB/MOBI/CBZ/FB2/XPS/SVG 等格式；
//! - 对 ofd-core 的封装：OFD（GB/T 33190—2016）格式。
//!
//! 统一对外暴露页数、页尺寸（pt）与按缩放渲染页面像素的接口。

use std::io::Cursor;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use mupdf::pdf::PdfDocument;
use mupdf::{Colorspace, Document as MuDocument, Matrix};
use ofd_core::render::RenderOptions;
use ofd_core::{LoadedDocument, OfdPackage, OfdReader, StBox};

/// 屏幕逻辑 DPI（egui 以逻辑像素为单位）。
pub const SCREEN_DPI: f32 = 96.0;
/// PDF 等文档使用的点（pt）与英寸换算：1in = 72pt。
pub const PDF_PT_PER_INCH: f32 = 72.0;
/// 页尺寸无效时使用的 A4 兜底尺寸（pt）。
const FALLBACK_PAGE_WIDTH_PT: f32 = 612.0;
const FALLBACK_PAGE_HEIGHT_PT: f32 = 792.0;

/// 缩放换算：逻辑缩放 1.0 => 屏幕上 1.333 px/pt。
pub fn scale_px_per_pt(zoom: f32) -> f32 {
    zoom * SCREEN_DPI / PDF_PT_PER_INCH
}

/// 只接受有限且为正的页尺寸，防止畸形 MediaBox 污染布局与渲染预算。
pub(crate) fn finite_page_size(width: f32, height: f32) -> (f32, f32) {
    if width.is_finite() && height.is_finite() && width > 0.0 && height > 0.0 {
        (width, height)
    } else {
        (FALLBACK_PAGE_WIDTH_PT, FALLBACK_PAGE_HEIGHT_PT)
    }
}

pub(crate) fn clamp_render_scale(
    width_pt: f32,
    height_pt: f32,
    requested: f32,
    max_side: usize,
    max_pixels: u64,
) -> f32 {
    let (width_pt, height_pt) = finite_page_size(width_pt, height_pt);
    let width = f64::from(width_pt.abs());
    let height = f64::from(height_pt.abs());
    let longest = width.max(height);
    // 兜底尺寸已保证有限且为正；这里的防御分支在正常流程不会走到。
    if longest <= 0.0 || !longest.is_finite() {
        return if requested.is_finite() {
            requested
        } else {
            1.0
        };
    }

    // MuPDF rounds the page's pixel bounds. Leave a pixel at either edge.
    let safe_side = max_side.saturating_sub(2).max(1) as f64;
    let scale = f64::from(requested).min(safe_side / longest);
    let fits = |scale: f64| {
        ((width * scale).ceil() + 2.0) * ((height * scale).ceil() + 2.0) <= max_pixels as f64
    };
    if fits(scale) {
        return scale as f32;
    }
    let (mut low, mut high) = (0.0, scale);
    for _ in 0..24 {
        let guess = (low + high) * 0.5;
        if fits(guess) {
            low = guess;
        } else {
            high = guess;
        }
    }
    low as f32
}

/// 渲染输出：RGBA 非预乘像素 + 宽高。
pub struct RenderedPage {
    pub rgba: Vec<u8>,
    pub width: usize,
    pub height: usize,
}

/// 将 MuPDF 的预乘 Alpha 颜色通道合成到白色背景。
fn premultiplied_channel_on_white(channel: u8, alpha: u8) -> u8 {
    (channel as u16 + (255 - alpha) as u16).min(255) as u8
}

/// OFD 页面尺寸以毫米计，这里换算成 pt 以便复用统一的「像素/点」渲染缩放。
const PT_PER_MM: f32 = 72.0 / 25.4;

/// OFD 用毫米表示页面尺寸，SmartPDF 对外统一用 pt（1/72 英寸）。
fn mm_to_pt(mm: f64) -> f32 {
    (mm * PT_PER_MM as f64) as f32
}

/// 底层引擎差异：内存/指针模型不同，互不通用。
enum DocumentInner {
    Pdf(PdfDocument),
    /// MuPDF 负责的多格式文档。
    Mu(MuDocument),
    /// ofd-core 负责的 OFD 文档。渲染需 `&mut self`，用互斥锁做内部可变。
    Ofd(OfdDoc),
}

/// OFD 中的各个文档单元按包内顺序组成一个全局页序列。
type OfdArchive = OfdReader<Cursor<Arc<[u8]>>>;

struct OfdDoc {
    reader: Mutex<OfdArchive>,
    bodies: Vec<LoadedDocument>,
}

/// 标签页所打开的源文件快照。渲染线程和打印任务共用同一份字节。
#[derive(Clone)]
pub struct DocumentSource {
    path: PathBuf,
    bytes: Arc<[u8]>,
}

impl DocumentSource {
    pub fn read(path: &Path) -> Result<Self, String> {
        let bytes = std::fs::read(path).map_err(|e| e.to_string())?;
        Ok(Self {
            path: path.to_path_buf(),
            bytes: bytes.into(),
        })
    }

    pub fn open(&self) -> Result<Document, String> {
        if is_ofd(&self.path) {
            Document::open_ofd(self.clone())
        } else {
            Document::open_mu(self.clone())
        }
    }
}

/// 一个已打开的文档。
pub struct Document {
    inner: DocumentInner,
    source: DocumentSource,
    pub title: String,
    pub page_count: usize,
    /// 每页尺寸（单位：pt，即 1/72 英寸）。
    pub page_sizes: Vec<(f32, f32)>,
}

fn default_title(path: &Path) -> String {
    path.file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .unwrap_or_else(|| "未命名".into())
}

impl Document {
    pub fn open(path: &Path) -> Result<Self, String> {
        DocumentSource::read(path)?.open()
    }

    pub fn source(&self) -> DocumentSource {
        self.source.clone()
    }

    pub(crate) fn mupdf_pdf(&self) -> Option<&PdfDocument> {
        match &self.inner {
            DocumentInner::Pdf(doc) => Some(doc),
            _ => None,
        }
    }

    pub fn original_pdf(&self) -> Option<Arc<[u8]>> {
        self.mupdf_pdf().map(|_| Arc::clone(&self.source.bytes))
    }

    fn open_mu(source: DocumentSource) -> Result<Self, String> {
        let magic = source.path.to_string_lossy();
        let inner = MuDocument::from_bytes(&source.bytes, &magic).map_err(|e| e.to_string())?;
        // page_count 是 i32：负页数转 usize 会变成天文数字并触发巨量分配。
        let page_count = usize::try_from(inner.page_count().map_err(|e| e.to_string())?)
            .map_err(|_| "文档页数无效".to_string())?;

        let title = inner
            .metadata(mupdf::document::MetadataName::Title)
            .ok()
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| default_title(&source.path));

        // 预读所有页尺寸（供"适应宽度"计算用）；体积很小，一次读完。
        let mut page_sizes = Vec::with_capacity(page_count);
        for i in 0..page_count {
            let page = inner.load_page(i as i32).map_err(|e| e.to_string())?;
            let bounds = page.bounds().map_err(|e| e.to_string())?;
            page_sizes.push(finite_page_size(bounds.width(), bounds.height()));
        }

        Ok(Self {
            inner: if inner.is_pdf() {
                DocumentInner::Pdf(PdfDocument::try_from(inner).map_err(|e| e.to_string())?)
            } else {
                DocumentInner::Mu(inner)
            },
            source,
            title,
            page_count,
            page_sizes,
        })
    }

    fn open_ofd(source: DocumentSource) -> Result<Self, String> {
        let package =
            OfdPackage::new(Cursor::new(Arc::clone(&source.bytes))).map_err(|e| e.to_string())?;
        let mut reader = OfdReader::new(package).map_err(|e| e.to_string())?;
        let body_refs = reader.ofd().doc_bodies.clone();
        let first = body_refs
            .first()
            .ok_or_else(|| "OFD 文档不包含任何版式文档".to_string())?;
        let title = first
            .doc_info
            .title
            .as_ref()
            .map(|title| title.trim().to_string())
            .filter(|title| !title.is_empty())
            .unwrap_or_else(|| default_title(&source.path));

        let mut bodies = Vec::with_capacity(body_refs.len());
        let mut page_sizes = Vec::new();
        for body in &body_refs {
            let loaded = reader.load_document(body).map_err(|e| e.to_string())?;
            for page in 0..loaded.pages().len() {
                let area = ofd_page_area(&mut reader, &loaded, page)?;
                // 与 MuPDF 路径一致兜底：OFD PhysicalBox 可能携带 NaN/Inf
                // 或经 mm_to_pt 下溢为 0（D-5）。
                page_sizes.push(finite_page_size(
                    mm_to_pt(area.width),
                    mm_to_pt(area.height),
                ));
            }
            bodies.push(loaded);
        }

        Ok(Self {
            inner: DocumentInner::Ofd(OfdDoc {
                reader: Mutex::new(reader),
                bodies,
            }),
            source,
            title,
            page_count: page_sizes.len(),
            page_sizes,
        })
    }

    /// 渲染第 `page_idx` 页（0 基），`scale` 单位是像素/点。
    ///
    /// 输出**始终是预合成白底的 RGBA**：透明的页面背景会被填成白色，
    /// 避免在 app 里（特别是深色主题下）背景透出深色面板导致文字看不清。
    pub fn render_page(&self, page_idx: usize, scale: f32) -> Result<RenderedPage, String> {
        // 越界页码直接拒绝，避免 `page_idx as i32` 回绕成负数传给 MuPDF。
        if page_idx >= self.page_count {
            return Err(format!("页码 {page_idx} 越界"));
        }
        match &self.inner {
            DocumentInner::Pdf(pdf) => render_mu_page(pdf, page_idx, scale),
            DocumentInner::Mu(inner) => render_mu_page(inner, page_idx, scale),
            DocumentInner::Ofd(ofd) => render_ofd_page(ofd, page_idx, scale),
        }
    }

    pub fn page_size_pt(&self, page_idx: usize) -> (f32, f32) {
        // 唯一出口兜底：页编辑/撤销等路径会写回 raw bounds，这里统一保证
        // 有限且为正，使「永不返回 ≤0/NaN」的契约对所有格式成立（D-5）。
        let (width, height) = self
            .page_sizes
            .get(page_idx)
            .copied()
            .unwrap_or((FALLBACK_PAGE_WIDTH_PT, FALLBACK_PAGE_HEIGHT_PT));
        finite_page_size(width, height)
    }
}

/// OFD 页面物理区域（毫米）。优先本页 Area，其次文档默认 PageArea，否则 A4。
/// 与 ofd-core 渲染时的选择保持一致，保证页尺寸与渲染结果吻合。
fn ofd_page_area(
    reader: &mut OfdArchive,
    loaded: &LoadedDocument,
    page_idx: usize,
) -> Result<StBox, String> {
    let page_ref = loaded
        .pages()
        .get(page_idx)
        .ok_or_else(|| format!("页码 {page_idx} 越界"))?
        .clone();
    let page = reader
        .load_page(loaded, &page_ref)
        .map_err(|e| e.to_string())?;
    Ok(page
        .area
        .as_ref()
        .or(loaded.document.common_data.page_area.as_ref())
        .map(|a| a.physical_box)
        .unwrap_or(StBox::A4_MM))
}

pub(crate) fn render_mu_page(
    inner: &MuDocument,
    page_idx: usize,
    scale: f32,
) -> Result<RenderedPage, String> {
    let page = inner
        .load_page(page_idx as i32)
        .map_err(|e| e.to_string())?;
    let matrix = Matrix::new_scale(scale, scale);
    let pixmap = page
        .to_pixmap(&matrix, &Colorspace::device_rgb(), true, true)
        .map_err(|e| e.to_string())?;

    let width = pixmap.width() as usize;
    let height = pixmap.height() as usize;
    let stride = pixmap.stride() as usize;
    let samples: &[u8] = pixmap.samples();

    // 逐像素处理：白底合成 + 输出 RGBA(opaque)
    let mut rgba = Vec::with_capacity(height * width * 4);
    for y in 0..height {
        let row = &samples[y * stride..];
        for x in 0..width {
            let p = x * 4;
            let r = row[p];
            let g = row[p + 1];
            let b = row[p + 2];
            let a = row[p + 3] as u32;
            // MuPDF 输出预乘 Alpha：白底合成时不能再次乘 alpha。
            rgba.push(premultiplied_channel_on_white(r, a as u8));
            rgba.push(premultiplied_channel_on_white(g, a as u8));
            rgba.push(premultiplied_channel_on_white(b, a as u8));
            rgba.push(255);
        }
    }

    Ok(RenderedPage {
        rgba,
        width,
        height,
    })
}

fn render_ofd_page(ofd: &OfdDoc, page_idx: usize, scale: f32) -> Result<RenderedPage, String> {
    let mut reader = ofd
        .reader
        .lock()
        .map_err(|_| "OFD 渲染锁获取失败".to_string())?;
    // SmartPDF 的 scale 是像素/点；ofd-core 按 DPI（像素/英寸）渲染，
    // 而 1 英寸 = 72 点，故 dpi = scale × 72。白底保证透明处不透底色。
    let dpi = scale * PDF_PT_PER_INCH;
    let opts = RenderOptions::with_dpi(dpi as f64).background(Some([255, 255, 255, 255]));
    let mut local_page = page_idx;
    let body = ofd
        .bodies
        .iter()
        .find(|body| {
            let count = body.pages().len();
            if local_page < count {
                true
            } else {
                local_page -= count;
                false
            }
        })
        .ok_or_else(|| format!("页码 {page_idx} 越界"))?;
    let img = reader
        .render_page_to_image(body, local_page, &opts)
        .map_err(|e| e.to_string())?;
    let (width, height) = (img.width() as usize, img.height() as usize);
    Ok(RenderedPage {
        rgba: img.into_raw(),
        width,
        height,
    })
}

/// 路径是否是可打开的文档：存在且扩展名受支持。
/// 供 argv 过滤（main.rs）与 Apple Event 交付判断（sysmenu.rs）共用。
pub fn is_supported_file(path: &Path) -> bool {
    path.is_file()
        && path
            .extension()
            .and_then(|ext| ext.to_str())
            .is_some_and(|ext| {
                SUPPORTED_EXTENSIONS
                    .iter()
                    .any(|supported| ext.eq_ignore_ascii_case(supported))
            })
}

/// 判断路径是否为 OFD 文档（按扩展名路由到 ofd-core，其余交给 MuPDF）。
fn is_ofd(path: &Path) -> bool {
    path.extension()
        .and_then(|e| e.to_str())
        .is_some_and(|e| e.eq_ignore_ascii_case("ofd"))
}

/// 支持打开的文件扩展名（对应 SumatraPDF 支持的多格式 + OFD）。
// 注意：不含 djvu（捆绑的 MuPDF 1.27.2 无 DjVu 解码器）；
// 不含 cbr/cb7（RAR/7z 需 mupdf-sys 的 libarchive 特性，未启用），仅 zip 系 cbz 可开。
pub const SUPPORTED_EXTENSIONS: &[&str] = &[
    "pdf", "epub", "mobi", "azw", "azw3", "fb2", "cbz", "xps", "oxps", "svg", "ofd",
];

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn finite_page_size_rejects_non_finite_and_non_positive_dimensions() {
        assert_eq!(finite_page_size(612.0, 792.0), (612.0, 792.0));
        for (width, height) in [
            (f32::NAN, 792.0),
            (612.0, f32::INFINITY),
            (f32::NEG_INFINITY, 792.0),
            (0.0, 792.0),
            (612.0, -1.0),
        ] {
            assert_eq!(
                finite_page_size(width, height),
                (FALLBACK_PAGE_WIDTH_PT, FALLBACK_PAGE_HEIGHT_PT)
            );
        }
    }

    #[test]
    fn non_finite_page_size_still_respects_render_budget() {
        // 与 tab::RenderLayer::Document::max_page_pixels() 一致。
        let max_pixels = 20_000_000 / 4;
        let scale = clamp_render_scale(f32::NAN, f32::INFINITY, 10.0, 8192, max_pixels);
        assert!(scale.is_finite() && scale > 0.0);
        assert!(scale <= 8190.0 / 792.0);
        assert!((612.0 * scale).ceil() as u64 * (792.0 * scale).ceil() as u64 <= max_pixels);
    }

    #[test]
    fn composites_premultiplied_channels_on_white_without_multiplying_twice() {
        assert_eq!(premultiplied_channel_on_white(0, 0), 255);
        assert_eq!(premultiplied_channel_on_white(64, 128), 191);
        assert_eq!(premultiplied_channel_on_white(128, 128), 255);
        assert_eq!(premultiplied_channel_on_white(200, 255), 200);
    }

    /// OFD 走 ofd-core 分支：页数、毫米→pt 页尺寸换算、按缩放渲染像素。
    #[test]
    fn opens_and_renders_ofd() {
        let doc = Document::open(Path::new("samples/sample.ofd")).expect("打开 OFD");
        assert_eq!(doc.page_count, 2);
        // 第 0 页用文档默认 PageArea（210×297 mm）；毫米换算 pt 需带 2px 容差。
        let (w0, h0) = doc.page_size_pt(0);
        assert!((w0 - 210_f32 * PT_PER_MM).abs() < 2.0);
        assert!((h0 - 297_f32 * PT_PER_MM).abs() < 2.0);
        // 第 1 页覆盖为逐页 Area（100×200 mm）。
        let (w1, h1) = doc.page_size_pt(1);
        assert!((w1 - 100_f32 * PT_PER_MM).abs() < 2.0);
        assert!((h1 - 200_f32 * PT_PER_MM).abs() < 2.0);

        let rendered = doc.render_page(0, 1.5).expect("渲染 OFD 第 0 页");
        assert!(rendered.width > 0 && rendered.height > 0);
        assert_eq!(rendered.rgba.len(), rendered.width * rendered.height * 4);
    }

    #[test]
    fn reads_and_renders_across_ofd_document_bodies() {
        let doc = Document::open(Path::new("samples/multi-document.ofd")).unwrap();
        assert_eq!(doc.page_count, 4);
        let (width, height) = doc.page_size_pt(2);
        assert!((width - mm_to_pt(148.0)).abs() < 0.1);
        assert!((height - mm_to_pt(210.0)).abs() < 0.1);
        let rendered = doc.render_page(2, 1.0).unwrap();
        assert_eq!(rendered.width, width.round() as usize);
        assert_eq!(rendered.height, height.round() as usize);
        assert!(doc.render_page(4, 1.0).is_err());
    }

    #[test]
    fn reopening_a_snapshot_ignores_replacement_at_the_original_path() {
        let path =
            std::env::temp_dir().join(format!("smartpdf-snapshot-{}.ofd", std::process::id()));
        let original = std::fs::read("samples/multi-document.ofd").unwrap();
        let replacement = std::fs::read("samples/sample.ofd").unwrap();
        std::fs::write(&path, original).unwrap();
        let result = (|| {
            let source = DocumentSource::read(&path)?;
            std::fs::write(&path, replacement).map_err(|e| e.to_string())?;
            Ok::<_, String>((source.open()?.page_count, Document::open(&path)?.page_count))
        })();
        std::fs::remove_file(&path).unwrap();
        assert_eq!(result.unwrap(), (4, 2));
    }
}
