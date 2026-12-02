//! 标签页层：一个文档一个标签，维护当前页、缩放与多页渲染缓存。
//!
//! 页面在后台线程渲染。结果到达后唤醒 UI 线程，由 UI 上传 GPU 纹理。

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::mpsc::{Receiver, Sender, TryRecvError, channel};
use std::thread;
use std::time::{Duration, Instant};

use egui::{ColorImage, Context, TextureHandle, TextureId, TextureOptions};

use crate::document::{Document, DocumentSource, RenderedPage, scale_px_per_pt};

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

fn clamp_render_scale(
    width_pt: f32,
    height_pt: f32,
    requested: f32,
    max_texture_side: usize,
    max_pixels: u64,
) -> f32 {
    let width = f64::from(width_pt.abs());
    let height = f64::from(height_pt.abs());
    let longest = width.max(height);
    if longest <= 0.0 || !longest.is_finite() {
        return requested;
    }

    // MuPDF 按页面像素边界取整，为每条边留两个像素。
    let safe_side = max_texture_side.saturating_sub(2).max(1) as f64;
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

struct CachedPage {
    handle: TextureHandle,
    pixels: u64,
}

struct FailedRender {
    attempts: u8,
    retry_at: Instant,
}

/// 每个 worker 从打开标签时的文档快照创建自己的文档实例。
fn render_worker(source: DocumentSource, rx: Receiver<RenderRequest>, tx: Sender<RenderResult>) {
    let mut doc: Option<Document> = None;
    while let Ok(first) = rx.recv() {
        let mut batch = vec![first];
        batch.extend(rx.try_iter());
        batch.sort_by_key(|req| !req.priority);

        for RenderRequest {
            id,
            key,
            scale,
            ctx,
            ..
        } in batch
        {
            let rendered = match doc.as_ref() {
                Some(doc) => doc.render_page(key.page, scale),
                None => source
                    .open()
                    .and_then(|opened| doc.insert(opened).render_page(key.page, scale)),
            };
            if tx.send(RenderResult { id, key, rendered }).is_err() {
                // 标签已关闭，余下的预取已无用。
                return;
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
    req_tx: Sender<RenderRequest>,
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
        let source = doc.source();
        thread::Builder::new()
            .name("render-worker".into())
            .spawn(move || render_worker(source, req_rx, res_tx))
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
            scale,
            priority,
            ctx: ctx.clone(),
        };
        if self.req_tx.send(request).is_ok() {
            self.pending.insert(key, id);
        } else {
            self.disconnect_worker();
        }
    }

    fn disconnect_worker(&mut self) {
        if !self.worker_disconnected {
            log::warn!("页面渲染线程已退出");
            self.pending.clear();
            self.worker_disconnected = true;
        }
    }

    /// 收集当前请求的结果。正常渲染可能很慢，应一直等到完成或线程断开；
    /// 把慢请求超时重发只会堆积工作，而且会丢掉最终成功的结果。
    pub fn poll_render(&mut self, ctx: &Context) -> bool {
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
        thread::spawn(move || render_worker(source, req_rx, res_tx));
        req_tx
            .send(RenderRequest {
                id: 0,
                key: RenderKey::new(page, 1.0, RenderLayer::Document),
                scale: 1.5,
                priority: false,
                ctx: Context::default(),
            })
            .unwrap();
        drop(req_tx);
        res_rx
            .recv_timeout(Duration::from_secs(30))
            .unwrap()
            .rendered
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
}
