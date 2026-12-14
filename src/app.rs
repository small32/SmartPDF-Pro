//! 主界面（egui 纯 Rust 方案）。
//!
//! 布局（对齐 SumatraPDF 经典布局）：
//! - 顶部：菜单栏（文件/视图/前往/缩放，中文）
//! - 左侧：页面缩略图导航（点击跳页）
//! - 中央：整篇文档纵向连续滚动（滚动条拖动浏览全部页面）
//! - 底部：状态栏（页码 / 缩放比例）

use std::path::{Path, PathBuf};
use std::rc::Rc;
use std::sync::Arc;

use eframe::egui::containers::scroll_area::ScrollSource;
use eframe::egui::load::SizedTexture;
use eframe::egui::{
    self, Align2, Color32, FontData, FontDefinitions, FontId, Key, Layout, Modifiers, ScrollArea,
    Vec2,
};
// CoreText：枚举系统字体供「设置」选择；ab_glyph 校验所选字体可渲染
use objc2_core_foundation::{CFRetained, CFString, CFURL, CFURLPathStyle};
use objc2_core_text::{
    CTFont, CTFontManagerCopyAvailableFontFamilyNames, CTFontManagerCopyAvailableFontURLs,
    kCTFontURLAttribute,
};
use std::ptr::NonNull;

use crate::annotations::AnnotationCommand;
use crate::document::scale_px_per_pt;
use crate::tab::{DocTab, RenderLayer};

mod annotation_ui;
mod page_ui;
use self::annotation_ui::{AnnotationTool, AnnotationUi, CloseTarget};
use self::page_ui::PageEditor;

/// 页面浏览模式。
#[derive(Clone, Copy, PartialEq, Eq)]
pub enum ViewMode {
    Single,
    Continuous,
}

const PAGE_GAP: f32 = 18.0;
const STATUS_DURATION: std::time::Duration = std::time::Duration::from_secs(5);
/// 中央文档页面的默认最大显示宽度，与 160px 缩略图保持 5 倍比例。
const PAGE_MAX_WIDTH: f32 = 800.0;

/// 缩放上下限：所有缩放入口共用，避免魔数散落。
fn clamp_zoom(zoom: f32) -> f32 {
    zoom.clamp(0.05, 8.0)
}

/// 模态窗口（设置／批注对话框）或演示模式下，原生菜单命令是否应被忽略。
///
/// - 模态窗口：忽略除 Settings／Quit／OpenFiles 外的全部命令，避免操作后台文档。
/// - 演示模式：忽略会改动后台文档状态的命令（关闭/打开、批注编辑、视图与缩放、
///   重复放映）；保留 Quit／Settings／OpenFiles（Finder 交付非菜单动作）、
///   打印，以及 Prev／Next／First／Last 翻页——演示中翻页与打印是合理操作。
fn defer_sys_command(cmd: &crate::sysmenu::SysCmd, modal: bool, presenting: bool) -> bool {
    use crate::sysmenu::SysCmd::*;
    // 两类状态都必须放行：设置窗口可再次唤出、退出不被卡死、Finder 交付不能丢。
    if matches!(cmd, Settings | Quit | OpenFiles(_)) {
        return false;
    }
    if modal {
        return true;
    }
    if presenting {
        return !matches!(cmd, Print | PrintPreview | Prev | Next | First | Last);
    }
    false
}

fn cumulative_page_offsets(heights: impl IntoIterator<Item = f32>) -> Vec<f32> {
    let mut offsets = vec![0.0];
    for height in heights {
        offsets.push(offsets.last().copied().unwrap_or_default() + height.max(0.0));
    }
    offsets
}

fn page_at_offset(offsets: &[f32], y: f32) -> Option<usize> {
    let page_count = offsets.len().checked_sub(1)?;
    if page_count == 0 {
        return None;
    }
    Some(
        offsets
            .partition_point(|offset| *offset <= y.max(0.0))
            .saturating_sub(1)
            .min(page_count - 1),
    )
}

/// 计算需要布置和渲染的页面范围，并在视口上下各预取一页。
fn visible_page_range(offsets: &[f32], viewport: egui::Rect) -> std::ops::Range<usize> {
    let page_count = offsets.len().saturating_sub(1);
    let Some(first_visible) = page_at_offset(offsets, viewport.top()) else {
        return 0..0;
    };
    let last_visible = page_at_offset(offsets, viewport.bottom()).unwrap_or(first_visible);
    first_visible.saturating_sub(1)..(last_visible + 2).min(page_count)
}

fn page_placeholder(ui: &mut egui::Ui, size: Vec2, failed: bool) {
    let (_, rect) = ui.allocate_space(size);
    let visible = rect.intersect(ui.clip_rect());
    if failed && visible.is_positive() {
        ui.painter().text(
            visible.center(),
            Align2::CENTER_CENTER,
            "页面渲染失败",
            FontId::proportional(16.0),
            ui.visuals().error_fg_color,
        );
    }
}

// ---- 标签条尺寸 ----
/// 与 macOS 标题栏等高，标签才能与左上的红黄绿三色按钮齐平。
const TAB_H: f32 = 28.0;
/// 标题栏三色按钮占据的宽度，标签栏需从此处之后开始。
const TITLEBAR_BUTTONS_W: f32 = 72.0;
/// 标签内文字左右内边距。
const TAB_PAD_X: f32 = 10.0;
/// 标题与 × 之间的间距。
const TAB_TEXT_GAP: f32 = 6.0;
/// 标签内关闭按钮的边长。
const TAB_CLOSE_W: f32 = 15.0;
const TAB_ROUNDING: u8 = 10;
/// 标签之间的水平间距。
const TAB_SPACING: f32 = 4.0;
/// 空间不足时标题可被压缩到的最小宽度。
const TAB_TEXT_MIN_W: f32 = 40.0;
/// 单个标签除标题外的固定宽度（左右内边距 + 标题与 × 的间距 + × 按钮）。
const TAB_FIXED_W: f32 = TAB_PAD_X * 2.0 + TAB_TEXT_GAP + TAB_CLOSE_W;

/// 去掉标题末尾的扩展名（如 "demo.pdf" → "demo"；"v1.2 报告" 保留）。
/// 只在最后一段像扩展名（长度 ≤ 5 且前段非空）时去除，避免误伤文件名中的点。
fn strip_extension(title: &str) -> String {
    match title.rsplit_once('.') {
        Some((stem, ext)) if !stem.is_empty() && !ext.is_empty() && ext.len() <= 5 => {
            stem.to_string()
        }
        _ => title.to_string(),
    }
}

/// 标签上发生的动作。
enum TabAction {
    None,
    Activate,
    Close,
}

/// 标题的排版任务：`max_width` 为 `f32::INFINITY` 时完整显示不截断。
fn title_job(
    font_id: &egui::FontId,
    color: egui::Color32,
    title: &str,
    max_width: f32,
) -> egui::text::LayoutJob {
    let mut job = egui::text::LayoutJob::single_section(
        title.to_owned(),
        egui::TextFormat {
            font_id: font_id.clone(),
            color,
            // 同一行内中英文混排时，不同字体的字形默认按上/下边界对齐，
            // 会出现扩展名".pdf"比中文文件名高一截/低一截；按中线对齐可解决。
            valign: egui::Align::Center,
            ..Default::default()
        },
    );
    // 强制单行：若允许换行，文件名与扩展名会被折成上下两行（一高一低）
    job.wrap.max_width = max_width;
    job.wrap.max_rows = 1;
    job.wrap.break_anywhere = true;
    if max_width.is_finite() {
        job.wrap.overflow_character = Some('…');
    }
    job
}

/// 为各标签分配标题宽度：放得下就完整显示；放不下只压缩真正超宽的标签。
///
/// 做法是反复把剩余预算平分给尚未定下的标签，宽度够用的先按完整宽度固定
/// 并从预算中扣除，剩下的继续平分，直到全部定下（water-filling）。
fn fit_title_widths(ui: &egui::Ui, titles: &[String], avail: f32) -> Vec<f32> {
    let font_id = egui::TextStyle::Button.resolve(ui.style());
    let mut widths: Vec<f32> = titles
        .iter()
        .map(|t| {
            ui.painter()
                .layout_job(title_job(
                    &font_id,
                    egui::Color32::PLACEHOLDER,
                    t,
                    f32::INFINITY,
                ))
                .size()
                .x
        })
        .collect();

    let budget = avail
        - widths.len() as f32 * TAB_FIXED_W
        - widths.len().saturating_sub(1) as f32 * TAB_SPACING;
    if widths.iter().sum::<f32>() <= budget {
        return widths; // 横向放得下：完整文件名
    }

    let mut budget = budget;
    let mut pending: Vec<usize> = (0..widths.len()).collect();
    while !pending.is_empty() {
        let share = budget / pending.len() as f32;
        let fits: Vec<usize> = pending
            .iter()
            .copied()
            .filter(|&i| widths[i] <= share)
            .collect();
        if fits.is_empty() {
            // 剩下的都放不下：统一压到当前份额（不低于下限）
            for i in &pending {
                widths[*i] = share.max(TAB_TEXT_MIN_W);
            }
            break;
        }
        for i in &fits {
            budget -= widths[*i];
        }
        pending.retain(|i| !fits.contains(i));
    }
    widths
}

/// 一体化标签：标题与 × 关闭按钮画在同一个控件里，共用底色与中心线。
/// `max_text_w` 是该标题可用的最大宽度（由 [`fit_title_widths`] 分配）。
fn tab_item(ui: &mut egui::Ui, title: &str, is_active: bool, max_text_w: f32) -> TabAction {
    // 先把需要的颜色拷出来（Color32 是 Copy），避免后续 &mut ui 时借用冲突
    let (text_color, strong_color) = {
        let v = ui.visuals();
        (v.text_color(), v.strong_text_color())
    };
    let font_id = egui::TextStyle::Button.resolve(ui.style());
    let text_color = if is_active { strong_color } else { text_color };

    let galley = ui
        .painter()
        .layout_job(title_job(&font_id, text_color, title, max_text_w));

    let size = egui::vec2(TAB_FIXED_W + galley.size().x, TAB_H);
    let (rect, resp) = ui.allocate_exact_size(size, egui::Sense::click());

    // 仿 Chrome 标签：柔和半透明底色（仅在 hover/激活时浮现），圆角更柔，线条更轻
    let dark = ui.visuals().dark_mode;
    let hover_fill = if dark {
        Color32::from_rgba_unmultiplied(255, 255, 255, 22)
    } else {
        Color32::from_rgba_unmultiplied(0, 0, 0, 12)
    };
    let active_fill = if dark {
        Color32::from_rgba_unmultiplied(255, 255, 255, 40)
    } else {
        Color32::from_rgba_unmultiplied(0, 0, 0, 24)
    };
    let fill = if is_active {
        Some(active_fill)
    } else if resp.hovered() {
        Some(hover_fill)
    } else {
        None
    };
    if let Some(fill) = fill {
        ui.painter()
            .rect_filled(rect, egui::CornerRadius::same(TAB_ROUNDING), fill);
    }

    // 标题与 × 共用同一条垂直中心线（按字形包围盒居中，避开行距造成的偏移）
    let center_y = rect.center().y;
    ui.painter().galley(
        egui::pos2(
            rect.left() + TAB_PAD_X,
            center_y - galley.mesh_bounds.center().y,
        ),
        galley,
        text_color,
    );

    // 关闭按钮：仿 Chrome 的小圆点，hover 时显示淡灰圆底，平时只显示一个低调的 ×
    let close_rect = egui::Rect::from_center_size(
        egui::pos2(rect.right() - TAB_PAD_X - TAB_CLOSE_W / 2.0, center_y),
        egui::vec2(TAB_CLOSE_W, TAB_CLOSE_W),
    );
    let close_resp = ui.allocate_rect(close_rect, egui::Sense::click());
    if close_resp.hovered() {
        let close_hover = if dark {
            Color32::from_rgba_unmultiplied(255, 255, 255, 46)
        } else {
            Color32::from_rgba_unmultiplied(0, 0, 0, 28)
        };
        ui.painter()
            .circle_filled(close_rect.center(), TAB_CLOSE_W / 2.0, close_hover);
    }
    let x_color = if close_resp.hovered() {
        strong_color
    } else {
        text_color.gamma_multiply(0.7)
    };
    ui.painter().text(
        close_rect.center(),
        Align2::CENTER_CENTER,
        "×",
        font_id,
        x_color,
    );

    if close_resp.clicked() || resp.double_clicked() {
        TabAction::Close
    } else if resp.clicked() {
        TabAction::Activate
    } else {
        TabAction::None
    }
}

// 后台错误优先，同类消息按到达顺序显示。
fn enqueue_notice(queue: &mut std::collections::VecDeque<(bool, String)>, message: (bool, String)) {
    if message.0
        && let Some(pos) = queue.iter().position(|m| !m.0)
    {
        queue.insert(pos, message);
    } else {
        queue.push_back(message);
    }
}

pub struct SmartPdfApp {
    tabs: Vec<DocTab>,
    active: Option<usize>,
    view_mode: ViewMode,
    status: String,
    status_is_print_error: bool,
    pdf_messages: std::collections::VecDeque<(bool, String)>,
    /// 状态栏消息的设置时刻（5 秒后自动清除，避免旧消息常驻）。
    status_at: std::time::Instant,
    annotations: AnnotationUi,
    page_editor: PageEditor,
    /// 连续模式下需要滚动到的页（翻页/缩略图跳页后置位，下一帧应用）。
    scroll_target: Option<usize>,
    /// 是否处于演示模式（类 PPT 全屏单页）。
    presenting: bool,
    /// 演示模式是否已确认进入过全屏：避免 ViewportCommand 尚未生效时
    /// 把 fullscreen=false 误判为用户原生退出，导致刚放映就退出。
    presentation_went_fullscreen: bool,
    /// Dock 图标是否已在首帧设置（窗口创建后才能覆盖 winit 写入的默认图标）。
    dock_icon_done: bool,
    /// 统一标题栏是否已在首帧设置（内容延伸到标题栏，标签栏与三色按钮同行）。
    titlebar_done: bool,
    /// 标签栏相对窗口顶部的上边距：使标签垂直中心对齐三色按钮中心（运行时测得）。
    titlebar_tab_top: f32,
    /// 本帧双击是否落在标签/按钮上（用于抑制"双击标题栏放大"，避免误关标签）。
    titlebar_double_consumed: bool,
    /// 手动检测标题栏双击：上次单击的时间与位置。
    titlebar_dbl_time: f64,
    titlebar_dbl_pos: egui::Pos2,
    /// 上一帧视口尺寸：用于检测窗口缩放/拖拽，主动触发重绘避免标签栏滞后。
    last_viewport: egui::Vec2,
    /// 缩略图栏上次计算适应宽度时的面板宽度（用于避免每帧振荡重算）。
    thumb_fit_width: f32,
    /// 上次已施加到缩略图 ScrollArea 的滚动偏移；仅当镜像目标变化时才强制，
    /// 否则用户拖动缩略图栏滚动条会被每帧强制 offset 弹回。
    thumb_scroll_applied: f32,
    /// 连续模式主文档区的实时滚动偏移（文档内容坐标系，像素），用于与缩略图栏双向同步。
    doc_scroll_y: f32,
    /// 连续模式主文档内容总高度（逻辑像素），用于计算可滚动范围。
    doc_total_height: f32,
    /// 主文档滚动视口高度，计算两栏实际可滚动范围。
    doc_viewport_height: f32,
    /// 上次连续布局的显示比例和页内位置，用于缩放时保留阅读位置。
    doc_layout_scale: Option<f32>,
    doc_page_progress: f32,
    /// 一次性强制主文档区滚动到指定偏移（由悬停缩略图栏滚轮触发）；下一帧由 doc_panel
    /// 消费并清空。与 scroll_target 跳页同通道，避免每帧覆盖用户在主区的自由滚动。
    doc_scroll_force: Option<f32>,
    /// 「设置」窗口是否打开。
    show_settings: bool,
    settings_error: Option<String>,
    /// 用户选择的界面字体文件路径（None = 系统默认）。
    ui_font: Option<String>,
    /// 字体设置窗口中「待确认」的选择（跨帧保留）：
    /// Some(Some(path)) = 选了某字体；Some(None) = 选了系统默认；None = 尚未点选。
    settings_pending: Option<Option<String>>,
    /// 系统字体枚举缓存（首次打开「字体设置」时惰性填充）：
    /// CoreText 全量枚举开销大，不能在窗口打开期间每帧重算。
    font_list: Option<Rc<Vec<(String, String)>>>,
    /// 最近打开列表变更后需要重建原生菜单（在 ui() 帧循环中处理）。
    recent_menu_dirty: bool,
    updates: crate::update::Updates,
}

impl SmartPdfApp {
    pub fn new(cc: &eframe::CreationContext<'_>, files: Vec<PathBuf>) -> Self {
        // 命令通道与 Finder openURLs handler 已在 main() 中、进入 AppKit
        // 事件循环前初始化，避免冷启动的打开文档事件先到而被丢弃。
        let saved_font = load_font_config();
        setup_cjk_fonts(&cc.egui_ctx, saved_font.as_deref());
        // 注册 egui 上下文，供原生 resize 回调在实时缩放时强制重绘
        crate::sysmenu::set_context(cc.egui_ctx.clone());
        crate::sysmenu::install();
        let mut app = Self::empty(saved_font);
        app.updates.startup(&cc.egui_ctx);
        for f in files {
            app.open_path(&f);
        }
        app
    }

    /// 纯应用状态初始化；原生菜单与字体仍由 new() 设置。
    fn empty(ui_font: Option<String>) -> Self {
        Self {
            tabs: Vec::new(),
            active: None,
            view_mode: ViewMode::Continuous,
            status: String::new(),
            status_is_print_error: false,
            pdf_messages: Default::default(),
            status_at: std::time::Instant::now(),
            annotations: AnnotationUi::default(),
            page_editor: PageEditor::default(),
            scroll_target: None,
            presenting: false,
            presentation_went_fullscreen: false,
            dock_icon_done: false,
            titlebar_done: false,
            titlebar_tab_top: 0.0,
            titlebar_double_consumed: false,
            titlebar_dbl_time: -1.0,
            titlebar_dbl_pos: egui::Pos2::ZERO,
            last_viewport: egui::Vec2::ZERO,
            thumb_fit_width: 0.0,
            thumb_scroll_applied: f32::NAN,
            doc_scroll_y: 0.0,
            doc_total_height: 0.0,
            doc_viewport_height: 0.0,
            doc_layout_scale: None,
            doc_page_progress: 0.0,
            doc_scroll_force: None,
            show_settings: false,
            settings_error: None,
            ui_font,
            settings_pending: None,
            font_list: None,
            recent_menu_dirty: false,
            updates: Default::default(),
        }
    }

    fn active_idx(&self) -> Option<usize> {
        self.active.filter(|i| *i < self.tabs.len())
    }

    fn activate_tab(&mut self, idx: usize) {
        if idx >= self.tabs.len() {
            return;
        }
        self.active = Some(idx);
        self.page_editor.activate_tab(self.tabs[idx].page);
        self.reset_page_view(self.tabs[idx].page);
    }

    fn reset_page_view(&mut self, page: usize) {
        self.annotations.reset_selection();
        self.scroll_target = Some(page);
        self.doc_scroll_force = None;
        self.doc_scroll_y = 0.0;
        self.doc_total_height = 0.0;
        self.doc_viewport_height = 0.0;
        self.doc_layout_scale = None;
        self.doc_page_progress = 0.0;
        self.thumb_scroll_applied = f32::NAN;
    }

    fn set_view_mode(&mut self, mode: ViewMode) {
        if self.view_mode != mode {
            self.view_mode = mode;
            // activate_tab 会重置页面视图；文字选区按页面坐标存储，与布局无关，应恢复。
            let text_state = self.annotations.take_pdf_text_state();
            if let Some(i) = self.active_idx() {
                self.tabs[i].fit_width_viewport = f32::INFINITY;
                self.activate_tab(i);
            }
            self.annotations
                .restore_pdf_text_state(text_state.0, text_state.1);
        }
    }

    // ---- 打开 / 关闭 ----

    /// 设置状态栏消息并记录时间（到时自动清除）。
    fn set_status(&mut self, msg: String) {
        self.status = msg;
        self.status_is_print_error = false;
        self.status_at = std::time::Instant::now();
    }

    fn open_path(&mut self, path: &Path) {
        // 规范化路径：符号链接/相对路径指向同一文件时不重复开标签
        let canonical = path.canonicalize().unwrap_or_else(|_| path.to_path_buf());
        let path = canonical.as_path();
        if let Some(i) = self.tabs.iter().position(|t| t.path == path) {
            self.activate_tab(i);
            self.set_status(format!("已在标签页中打开：{}", path.display()));
            return;
        }
        match DocTab::open(path) {
            Ok(tab) => {
                let title = tab.title.clone();
                self.tabs.push(tab);
                self.activate_tab(self.tabs.len() - 1);
                crate::recent::record(path);
                // 菜单重建需要真正的 AppKit 事件循环；延迟到下一帧的 ui() 中
                // 执行，避免单元测试等非 GUI 环境触发 ObjC 异常。
                self.recent_menu_dirty = true;
                self.set_status(format!("已打开「{}」", title));
            }
            Err(e) => self.set_status(format!("无法打开 {}：{}", path.display(), e)),
        }
    }

    fn pick_and_open(&mut self) {
        let file = rfd::FileDialog::new()
            .set_title("打开文档")
            .add_filter("支持文档", crate::document::SUPPORTED_EXTENSIONS)
            .add_filter("PDF", &["pdf"])
            .add_filter("所有文件", &["*"])
            .pick_file();
        if let Some(path) = file {
            self.open_path(&path);
        }
    }

    fn close_active(&mut self) {
        let Some(i) = self.active_idx() else {
            return;
        };
        self.close_tab(i);
    }

    /// 关闭指定索引的标签页（参照 SumatraPDF 的 WindowTab）。
    fn close_tab(&mut self, idx: usize) {
        let Some(tab) = self.tabs.get(idx) else {
            return;
        };
        if self.annotations.close_target.is_some() {
            return;
        }
        if tab.annotation_busy() {
            self.set_status("请等待当前 PDF 操作完成后再关闭".to_owned());
        } else if tab.annotation_state().is_some_and(|state| state.dirty)
            || self.annotations.has_draft_for(&tab.path)
        {
            self.annotations.close_target = Some(CloseTarget::Tab(tab.path.clone()));
        } else {
            self.close_tab_now(idx);
        }
    }

    fn close_tab_now(&mut self, idx: usize) {
        let active = self.active_idx();
        let removed = self.tabs.remove(idx);
        self.set_status(format!("已关闭「{}」", removed.title));
        match active {
            Some(active) if active < idx => {}
            Some(active) if active > idx => self.active = Some(active - 1),
            _ if self.tabs.is_empty() => {
                self.active = None;
                self.annotations.close_panel();
                self.page_editor.close();
            }
            _ => self.activate_tab(idx.min(self.tabs.len() - 1)),
        }
    }

    // ---- 顶部标签栏 ----

    fn tabs_panel(&mut self, ui: &mut egui::Ui) {
        // 标题栏区域（整条标签栏）支持拖动窗口：空白处按住拖动 → 触发原生窗口拖动。
        // 由于子组件（标签/＋按钮）绘制在交互层之上会优先响应，因此只有空白区域
        // 的拖动才会落到这里，设置窗口、滚动条、标签、按钮的拖动互不干扰。
        // 原实现用 NSWindow.setMovableByWindowBackground(true) 让整窗可拖动，
        // 导致拖动设置窗口/滚动条时整个窗体跟着移动，已移除（见 sysmenu.rs）。
        let drag_resp = ui.interact(
            ui.max_rect(),
            ui.id().with("titlebar_drag"),
            egui::Sense::drag(),
        );
        if drag_resp.drag_started() {
            ui.ctx().send_viewport_cmd(egui::ViewportCommand::StartDrag);
        }

        // 强制标签栏行高恒定为 TAB_H：有文档时行高由 tab_item 撑满为 28，
        // 但无文档时面板里仅剩「＋」按钮，行高会退化为按钮自然高度（更矮），
        // 导致整条栏相对三色按钮中心上偏错位。统一行高可让两者始终垂直对齐。
        ui.style_mut().spacing.interact_size.y = TAB_H;
        // 先快照标签信息，避免闭包内对 self 的借用冲突；标签只显示文件名不显示扩展名
        let items: Vec<(usize, String, bool)> = self
            .tabs
            .iter()
            .enumerate()
            .map(|(i, t)| {
                let mut title = strip_extension(&t.title);
                if t.annotation_state().is_some_and(|state| state.dirty) {
                    title.push_str(" •");
                }
                (i, title, self.active == Some(i))
            })
            .collect();
        let titles: Vec<String> = items.iter().map(|(_, t, _)| t.clone()).collect();

        let mut activate: Option<usize> = None;
        let mut close: Option<usize> = None;

        // 垂直居中的横排标签栏：每个标签自带关闭按钮
        ui.with_layout(egui::Layout::left_to_right(egui::Align::Center), |ui| {
            // 空出左上角红黄绿三色按钮的位置（标签栏延伸到标题栏后需避开）
            ui.add_space(TITLEBAR_BUTTONS_W);
            ui.spacing_mut().item_spacing.x = TAB_SPACING;
            // 仿 Chrome 的新标签圆形按钮：固定正方形画成圆形，平时透明、hover 浮现淡灰圆底
            let plus_font = egui::TextStyle::Button.resolve(ui.style());
            let plus_text = ui.painter().layout_job(title_job(
                &plus_font,
                ui.visuals().text_color(),
                "＋",
                f32::INFINITY,
            ));
            let (plus_rect, plus_resp) =
                ui.allocate_exact_size(egui::vec2(TAB_H, TAB_H), egui::Sense::click());
            if plus_resp.hovered() {
                let dark = ui.visuals().dark_mode;
                let plus_hover = if dark {
                    Color32::from_rgba_unmultiplied(255, 255, 255, 46)
                } else {
                    Color32::from_rgba_unmultiplied(0, 0, 0, 28)
                };
                ui.painter()
                    .circle_filled(plus_rect.center(), TAB_H / 2.0, plus_hover);
            }
            // 用字形包围盒居中（与标签页同法），避免全角「＋」度量偏高导致上偏
            ui.painter().galley(
                egui::pos2(
                    plus_rect.center().x - plus_text.mesh_bounds.center().x,
                    plus_rect.center().y - plus_text.mesh_bounds.center().y,
                ),
                plus_text,
                ui.visuals().text_color(),
            );
            if plus_resp.on_hover_text("打开文档（⌘O）").clicked() {
                self.titlebar_double_consumed = true;
                self.pick_and_open();
            }
            // 有文档才显示分隔符与标签
            if items.is_empty() {
                return;
            }
            ui.separator();
            // ＋ 与分隔符之后剩下的宽度才是标签可用宽度
            // 为溢出菜单保留空间，隐藏的标签始终可从菜单访问。
            let tabs_width = (ui.available_width() - 64.0).max(0.0);
            let widths = fit_title_widths(ui, &titles, tabs_width);
            // 标签过多放不下时：优先保证活动标签可见，从它向两侧按宽度交替扩展，
            // 放不下的标签隐藏（不渲染），避免压缩后总宽仍超出窗口被裁掉。
            let n = items.len();
            let active_pos = items
                .iter()
                .position(|(idx, _, _)| Some(*idx) == self.active)
                .unwrap_or(n.saturating_sub(1));
            let mut visible = vec![false; n];
            visible[active_pos] = true;
            let mut used = TAB_FIXED_W + widths[active_pos];
            let mut lo = active_pos;
            let mut hi = active_pos + 1;
            while lo > 0 || hi < n {
                let next_left = if lo > 0 { lo - 1 } else { usize::MAX };
                let next_right = if hi < n { hi } else { usize::MAX };
                // 两侧候选中先放较宽的一个（更可能放不下，尽早决策）
                let take = if next_left != usize::MAX
                    && (next_right == usize::MAX || widths[next_left] >= widths[next_right])
                {
                    next_left
                } else {
                    next_right
                };
                if take == usize::MAX {
                    break;
                }
                let w = TAB_FIXED_W + widths[take];
                if used + w + TAB_SPACING > tabs_width {
                    break;
                }
                used += w + TAB_SPACING;
                visible[take] = true;
                if take < active_pos {
                    lo = take;
                } else {
                    hi = take + 1;
                }
            }
            let hidden = n - visible.iter().filter(|v| **v).count();
            for (((idx, title, is_active), max_text_w), show) in
                items.iter().zip(widths).zip(visible)
            {
                if !show {
                    continue;
                }
                match tab_item(ui, title, *is_active, max_text_w) {
                    TabAction::Close => {
                        // 双击标签关闭：标记 consumed 以免触发"双击标题栏放大"
                        self.titlebar_double_consumed = true;
                        close = Some(*idx);
                    }
                    TabAction::Activate => activate = Some(*idx),
                    TabAction::None => {}
                }
            }
            if hidden > 0 {
                let height = (ui.ctx().content_rect().bottom() - ui.min_rect().bottom() - 12.0)
                    .clamp(TAB_H, 320.0);
                let menu = ui.menu_button(format!("+{hidden} ▾"), |ui| {
                    ScrollArea::vertical().max_height(height).show(ui, |ui| {
                        for (idx, title, active) in &items {
                            if ui.selectable_label(*active, title).clicked() {
                                activate = Some(*idx);
                                ui.close();
                            }
                        }
                    });
                });
                self.titlebar_double_consumed |= menu.response.clicked();
            }
        });

        if let Some(idx) = activate
            && self.active != Some(idx)
        {
            self.activate_tab(idx);
        }
        if let Some(idx) = close {
            self.close_tab(idx);
        }
    }

    // ---- 页面导航 / 缩放 ----

    fn goto(&mut self, page: usize) {
        let Some(i) = self.active_idx() else {
            return;
        };
        let clamped = page.min(self.tabs[i].doc.page_count.saturating_sub(1));
        self.tabs[i].goto(clamped);
        // 无条件置位：连续模式下 tab.page 每帧由视口回灌，可能与真实滚动位置
        // 不一致；若仅在 page 变化时置位，重复跳到同一页会失效。
        self.scroll_target = Some(clamped);
        self.doc_scroll_force = None;
    }

    fn navigate(&mut self, delta: isize) {
        let Some(i) = self.active_idx() else {
            return;
        };
        let target = (self.tabs[i].page as isize + delta).max(0) as usize;
        self.goto(target);
    }

    fn zoom(&mut self, factor: f32) {
        let Some(i) = self.active_idx() else {
            return;
        };
        self.tabs[i].zoom = clamp_zoom(self.tabs[i].zoom * factor);
        self.tabs[i].fit_width = false;
    }

    fn zoom_percent(&mut self, pct: f32) {
        let Some(i) = self.active_idx() else {
            return;
        };
        self.tabs[i].zoom = clamp_zoom(pct / 100.0);
        self.tabs[i].fit_width = false;
    }

    fn toggle_fit_width(&mut self) {
        let Some(i) = self.active_idx() else {
            return;
        };
        let tab = &mut self.tabs[i];
        tab.fit_width = !tab.fit_width;
        if tab.fit_width {
            // 手动缩放切回适应宽度时，宽度并未变化；必须强制下一帧重算 zoom，
            // 否则会一直沿用手动缩放值。
            tab.fit_width_viewport = f32::INFINITY;
        }
    }

    // ---- 渲染收集 ----

    fn poll(&mut self, ctx: &egui::Context) {
        let mut any = false;
        let mut received = false;
        let active = self.active_idx();
        let mut active_layout_change = None;
        for (index, tab) in self.tabs.iter_mut().enumerate() {
            any |= tab.poll_render(ctx);
            let layout_change = tab.take_page_layout_change();
            if Some(index) == active {
                active_layout_change = layout_change;
            }
            let mut failure = None;
            while let Some(result) = tab.take_annotation_message() {
                let name = tab.path.file_name().unwrap_or_default().to_string_lossy();
                let message = match result {
                    Ok(text) => (false, format!("「{name}」{text}")),
                    Err(error) => {
                        let message = format!("「{name}」PDF 操作失败：{error}");
                        failure = Some(error);
                        (true, message)
                    }
                };
                enqueue_notice(&mut self.pdf_messages, message);
                received = true;
            }
            if !tab.annotation_busy() {
                self.annotations
                    .finish_draft_submission(&tab.path, failure.as_deref());
            }
        }
        if let Some((mapping, index)) = active_layout_change.zip(active) {
            let page = self.tabs[index].page;
            self.page_editor.remap_selection(&mapping, page);
            self.reset_page_view(page);
            if !received {
                self.pdf_messages
                    .push_back((false, "已更新页面".to_owned()));
            }
            any = true;
        }
        if received || any {
            ctx.request_repaint();
        }
    }

    // ---- 左侧缩略图面板 ----

    fn thumb_panel(&mut self, ui: &mut egui::Ui) {
        let Some(i) = self.active_idx() else {
            // 未打开文档时保持左侧面板为空
            return;
        };
        let page_count = self.tabs[i].doc.page_count;
        let ppp = ui.ctx().pixels_per_point();

        // 缩略图宽度封顶：最大 160px（即使栏再宽也不继续放大，居中显示）。
        let cap = |w: f32| w.clamp(20.0, 160.0);

        let live_w = cap(ui.available_width());
        if (live_w - self.thumb_fit_width).abs() > 4.0 {
            self.thumb_fit_width = live_w;
        }
        let zoom_base = self.thumb_fit_width.max(20.0);
        let offsets = cumulative_page_offsets((0..page_count).map(|p| {
            let (w_pt, h_pt) = self.tabs[i].doc.page_size_pt(p);
            live_w * h_pt / w_pt.max(0.01) + 6.0
        }));
        let total_height = offsets.last().copied().unwrap_or_default();
        // 按可滚动范围映射：内容总高比例会让缩略图在正文之前到达末尾。
        let doc_range = (self.doc_total_height - self.doc_viewport_height).max(0.0);
        let thumb_range = (total_height - ui.available_height()).max(0.0);
        let k = if doc_range > 0.0 {
            thumb_range / doc_range
        } else {
            0.0
        };
        let want = (self.doc_scroll_y * k).clamp(0.0, thumb_range);
        let syncing = self.view_mode == ViewMode::Continuous;

        // 侧栏滚轮驱动正文。缩略图不足一屏时，直接使用正文滚动速度。
        let wheel_y = ui.ctx().input(|i| i.smooth_scroll_delta().y);
        if syncing && doc_range > 0.0 && wheel_y != 0.0 && ui.rect_contains_pointer(ui.max_rect()) {
            let wheel_scale = if k > 0.0 { k } else { 1.0 };
            let new_doc = (self.doc_scroll_y - wheel_y / wheel_scale).clamp(0.0, doc_range);
            if new_doc != self.doc_scroll_y {
                self.doc_scroll_force = Some(new_doc);
            }
            ui.ctx().input_mut(|i| i.smooth_scroll_delta.y = 0.0);
        }

        // 仅在镜像目标变化时强制缩略图栏 offset。每帧无条件强制会让
        // 用户拖动滚动条的结果立刻被覆盖（滑块弹回）。
        let force_thumb = syncing
            && (!self.thumb_scroll_applied.is_finite()
                || (want - self.thumb_scroll_applied).abs() > 0.5);
        let mut scroll = ScrollArea::vertical()
            .id_salt(("thumbs", self.tabs[i].path.clone()))
            .auto_shrink([false, false])
            .scroll_source(if syncing {
                ScrollSource::SCROLL_BAR
            } else {
                ScrollSource::ALL
            });
        if force_thumb {
            scroll = scroll.vertical_scroll_offset(want);
            self.thumb_scroll_applied = want;
        }
        let output = scroll.show_viewport(ui, |ui, viewport| {
            ui.set_height(total_height);
            let content_top = ui.max_rect().top();
            for p in visible_page_range(&offsets, viewport) {
                let (w_pt, h_pt) = self.tabs[i].doc.page_size_pt(p);
                let h = live_w * h_pt / w_pt.max(0.01);
                // 自适应缩放：渲染缩放使页面宽度铺满 zoom_base（egui 点），含 ppp 修正
                let zoom = clamp_zoom(zoom_base * ppp / (w_pt * scale_px_per_pt(1.0)));
                // 只对可见缩略图发起渲染请求（低优先级：缩略图不与正文抢渲染队列）
                self.tabs[i].request_render(p, zoom, false, RenderLayer::Thumbnail, ui.ctx());
                // 按真实累计高度布置，避免不同尺寸页面导致虚拟滚动偏移。
                let row_w = ui.available_width().max(20.0);
                let row_rect = egui::Rect::from_min_size(
                    egui::pos2(ui.max_rect().left(), content_top + offsets[p]),
                    Vec2::new(row_w, h),
                );
                let resp = ui
                    .scope_builder(
                        egui::UiBuilder::new()
                            .id_salt(("thumb", p))
                            .max_rect(row_rect)
                            // 必须显式声明 click 感知：`UiBuilder` 默认 sense 是
                            // `Sense::hover()`（即空感知），此时 scope_builder 返回的
                            // `.response.clicked()` 恒为 false——点击永远不会被注册。
                            .sense(egui::Sense::click())
                            .layout(Layout::centered_and_justified(egui::Direction::LeftToRight)),
                        |ui| {
                            if let Some(tid) = self.tabs[i].display_texture_at(p, zoom) {
                                ui.image(SizedTexture::new(tid, Vec2::new(live_w, h)));
                            } else {
                                ui.allocate_space(Vec2::new(live_w, h));
                            }
                        },
                    )
                    .response;
                if resp.hovered() {
                    ui.ctx().set_cursor_icon(egui::CursorIcon::PointingHand);
                }
                if resp.clicked() {
                    // 点选缩略图：goto 直接改写当前页，scroll_target 让 doc_panel 在本帧
                    // 一次性把主区强制到该页偏移（不等任何动画/惯性），再补一次重绘，
                    // 保证跳转与目标页出图都不必等下一次输入事件。
                    if !self.tabs[i].annotation_busy() {
                        self.page_editor
                            .select_from_preview(p, ui.input(|input| input.modifiers));
                    }
                    self.goto(p);
                    ui.ctx().request_repaint();
                }
                if self.page_editor_visible() && self.page_editor.is_selected(p) {
                    ui.painter().rect_stroke(
                        resp.rect,
                        0.0,
                        egui::Stroke::new(2.0, ui.visuals().selection.stroke.color),
                        egui::StrokeKind::Inside,
                    );
                }
            }
        });
        // 使用 ScrollArea 限制后的偏移；正常到达边界不等同于用户拖动。
        let actual_range = (output.content_size.y - output.inner_rect.height()).max(0.0);
        let expected = want.min(actual_range);
        if syncing
            && !force_thumb
            && k > 0.0
            && (output.state.offset.y - expected).abs() > 0.5
            && self.scroll_target.is_none()
            && self.doc_scroll_force.is_none()
        {
            self.doc_scroll_force = Some((output.state.offset.y / k).clamp(0.0, doc_range));
        }
        self.thumb_scroll_applied = if syncing { expected } else { f32::NAN };
    }

    // ---- 中央文档面板 ----

    fn doc_panel(&mut self, ui: &mut egui::Ui) {
        let Some(i) = self.active_idx() else {
            // 未打开文档时保持中央区域为空
            return;
        };
        let ctx = ui.ctx().clone();
        let ppp = ctx.pixels_per_point();
        let avail_w = ui.available_width();

        // 连续模式按最宽页计算，避免滚动到不同页时反复改变整本文档布局。
        {
            let tab = &mut self.tabs[i];
            let pw = if self.view_mode == ViewMode::Continuous {
                // 经 page_size_pt 出口兜底，避免畸形/OFD 页尺寸污染布局（D-5）。
                (0..tab.doc.page_count)
                    .map(|p| tab.doc.page_size_pt(p).0)
                    .fold(1.0_f32, f32::max)
            } else {
                tab.page_size_pt().0.max(0.01)
            };
            if tab.fit_width
                && ((avail_w - tab.fit_width_viewport).abs() > 4.0
                    || pw != tab.fit_width_page_width
                    || ppp != tab.fit_width_ppp)
            {
                tab.zoom =
                    clamp_zoom(avail_w.min(PAGE_MAX_WIDTH) * ppp / (pw * scale_px_per_pt(1.0)));
                tab.fit_width_viewport = avail_w;
                tab.fit_width_page_width = pw;
                tab.fit_width_ppp = ppp;
            }
        }

        let zoom = self.tabs[i].zoom;
        let page_count = self.tabs[i].doc.page_count;
        let px_per_pt = scale_px_per_pt(zoom);
        let gap = PAGE_GAP;
        let scroll_source = if self.page_editor.crop_active() {
            ScrollSource {
                mouse_wheel: true,
                ..ScrollSource::SCROLL_BAR
            }
        } else {
            ScrollSource::default()
        };

        match self.view_mode {
            ViewMode::Single => {
                let page = self.tabs[i].page;
                // 单页模式使用独立的双向滚动容器，跳页由 goto() 直接生效。
                self.scroll_target = None;
                // 单页模式当前页即视线中心，优先渲染。
                self.tabs[i].request_render(page, zoom, true, RenderLayer::Document, &ctx);
                let (w_pt, h_pt) = self.tabs[i].doc.page_size_pt(page);
                let size = Vec2::new(w_pt * px_per_pt / ppp, h_pt * px_per_pt / ppp);
                ScrollArea::both()
                    .id_salt(("single", self.tabs[i].path.clone(), page))
                    .auto_shrink([false, false])
                    .scroll_source(scroll_source)
                    .show(ui, |ui| {
                        ui.set_min_width(size.x.max(avail_w));
                        ui.vertical_centered(|ui| {
                            self.annotated_page(ui, i, page, zoom, size);
                        });
                    });
            }
            ViewMode::Continuous => {
                let scale = px_per_pt / ppp;
                let offsets = cumulative_page_offsets(
                    (0..page_count).map(|p| self.tabs[i].doc.page_size_pt(p).1 * scale + gap),
                );
                let total_height = offsets.last().copied().unwrap_or_default();
                self.doc_total_height = total_height;

                let content_width = (0..page_count)
                    .map(|p| self.tabs[i].doc.page_size_pt(p).0 * scale)
                    .fold(avail_w, f32::max);
                let mut scroll = ScrollArea::both()
                    .id_salt(("doc", self.tabs[i].path.clone()))
                    .auto_shrink([false, false])
                    .scroll_source(scroll_source);
                let previous_y = self.doc_scroll_y;
                let previous_page = self.tabs[i].page;
                let scale_changed = self
                    .doc_layout_scale
                    .replace(scale)
                    .is_some_and(|old| old != scale);
                let target = self.scroll_target.take();
                let forced_offset = self.doc_scroll_force.take();
                let anchor = target.or(scale_changed.then_some(previous_page));
                if let Some(page) = anchor.filter(|&page| page < page_count) {
                    let progress = if target.is_some() {
                        0.0
                    } else {
                        self.doc_page_progress
                    };
                    let page_height = (offsets[page + 1] - offsets[page] - gap).max(0.0);
                    scroll = scroll.vertical_scroll_offset(offsets[page] + progress * page_height);
                } else if let Some(offset) = forced_offset {
                    scroll = scroll.vertical_scroll_offset(offset);
                }

                let output = scroll.show_viewport(ui, |ui, viewport| {
                    ui.set_width(content_width);
                    ui.set_height(total_height);
                    let content_top = ui.max_rect().top();
                    let center_page = page_at_offset(&offsets, viewport.center().y);

                    for p in visible_page_range(&offsets, viewport) {
                        let (w_pt, h_pt) = self.tabs[i].doc.page_size_pt(p);
                        let w = w_pt * px_per_pt / ppp;
                        let h = h_pt * px_per_pt / ppp;
                        // 跳转目标优先；平常滚动时优先渲染视线中心页。
                        let priority = anchor.or(center_page) == Some(p);
                        self.tabs[i].request_render(p, zoom, priority, RenderLayer::Document, &ctx);
                        let row_rect = egui::Rect::from_min_size(
                            egui::pos2(ui.max_rect().left(), content_top + offsets[p]),
                            Vec2::new(content_width, h),
                        );
                        ui.scope_builder(
                            egui::UiBuilder::new()
                                .id_salt(("page", p))
                                .max_rect(row_rect)
                                .layout(Layout::centered_and_justified(
                                    egui::Direction::LeftToRight,
                                )),
                            |ui| {
                                self.annotated_page(ui, i, p, zoom, Vec2::new(w, h));
                            },
                        );
                    }
                });
                self.doc_scroll_y = output.state.offset.y;
                self.doc_viewport_height = output.inner_rect.height();
                // 页顶可能因为视口到达底部而无法对齐。保留明确选择的页，
                // 等用户继续滚动时再按实际视口更新页码。
                if let Some(page) = anchor.filter(|&page| page < page_count) {
                    self.tabs[i].goto(page);
                } else if self.doc_scroll_y != previous_y {
                    let max_offset = (output.content_size.y - self.doc_viewport_height).max(0.0);
                    let at_bottom =
                        self.doc_scroll_y > 0.0 && self.doc_scroll_y >= max_offset - 0.5;
                    let page = if at_bottom {
                        page_count.checked_sub(1)
                    } else {
                        page_at_offset(&offsets, self.doc_scroll_y)
                    };
                    if let Some(page) = page {
                        self.tabs[i].goto(page);
                    }
                }
                let page = self.tabs[i].page;
                if page < page_count {
                    let height = (offsets[page + 1] - offsets[page] - gap).max(1.0);
                    self.doc_page_progress =
                        ((self.doc_scroll_y - offsets[page]) / height).clamp(0.0, 1.0);
                }
                if self.doc_scroll_y != previous_y || page != previous_page {
                    ctx.request_repaint();
                }
            }
        }
    }

    // ---- 底部状态栏 ----

    fn status_bar(&mut self, ui: &mut egui::Ui) {
        // 独立展示后台消息，避免被打印或菜单的状态文字覆盖。
        if let Some((failed, message)) = self.pdf_messages.front() {
            let mut close = false;
            ui.horizontal_wrapped(|ui| {
                if *failed {
                    ui.colored_label(ui.visuals().error_fg_color, message);
                } else {
                    ui.label(message);
                }
                let name = if self.pdf_messages.len() > 1 {
                    format!("下一条（{}）", self.pdf_messages.len() - 1)
                } else {
                    "关闭".into()
                };
                close = ui.small_button(name).clicked();
            });
            if close {
                self.pdf_messages.pop_front();
            }
        }
        // 状态消息 5 秒后自动清除，避免旧消息常驻状态栏
        if !self.status.is_empty() {
            if let Some(remaining) = STATUS_DURATION.checked_sub(self.status_at.elapsed()) {
                ui.ctx().request_repaint_after(remaining);
            } else {
                self.status.clear();
            }
        }
        ui.horizontal(|ui| {
            if let Some(i) = self.active_idx() {
                let tab = &self.tabs[i];
                ui.label(format!("页 {}/{}", tab.page + 1, tab.doc.page_count));
                ui.separator();
                ui.label(format!("缩放 {}%", (tab.zoom * 100.) as i32));
            }
            let count = crate::printing::pending_count();
            if count > 0
                && ui
                    .small_button(format!("取消等待中的打印和预览（{count}）"))
                    .clicked()
            {
                crate::printing::cancel_pending();
                self.set_status(String::new());
            }
            if crate::printing::cancelling() {
                ui.spinner();
                ui.label("正在取消打印任务，请稍候…");
            }
            if !self.status.is_empty() {
                ui.separator();
                ui.label(&self.status);
            }
        });
    }

    // ---- 快捷键 ----

    fn handle_shortcuts(&mut self, ctx: &egui::Context) {
        if self.show_settings || self.annotations.dialog_open() {
            return;
        }
        // ---- 演示模式快捷键 ----
        if self.presenting {
            // 退出：Esc 或 ⌘句点 (.)
            if ctx.input_mut(|i| i.consume_key(Modifiers::NONE, Key::Escape))
                || ctx.input_mut(|i| i.consume_key(Modifiers::COMMAND, Key::Period))
            {
                self.exit_presentation(ctx);
            }
            // 下一页/下一个动画：N / PageDown / 向右 / 向下 / 空格
            if ctx.input_mut(|i| i.consume_key(Modifiers::NONE, Key::N))
                || ctx.input_mut(|i| i.consume_key(Modifiers::NONE, Key::PageDown))
                || ctx.input_mut(|i| i.consume_key(Modifiers::NONE, Key::ArrowRight))
                || ctx.input_mut(|i| i.consume_key(Modifiers::NONE, Key::ArrowDown))
                || ctx.input_mut(|i| i.consume_key(Modifiers::NONE, Key::Space))
            {
                self.navigate(1);
            }
            // 上一页/返回上一个动画：P / PageUp / 向左 / 向上
            if ctx.input_mut(|i| i.consume_key(Modifiers::NONE, Key::P))
                || ctx.input_mut(|i| i.consume_key(Modifiers::NONE, Key::PageUp))
                || ctx.input_mut(|i| i.consume_key(Modifiers::NONE, Key::ArrowLeft))
                || ctx.input_mut(|i| i.consume_key(Modifiers::NONE, Key::ArrowUp))
            {
                self.navigate(-1);
            }
            return;
        }

        let cmd = Modifiers::COMMAND;
        if !ctx.text_edit_focused() {
            if self.page_editor.crop_active()
                && ctx.input_mut(|input| input.consume_key(Modifiers::NONE, Key::Escape))
            {
                self.page_editor.cancel_crop();
            }
            if self.has_pdf_text_selection() {
                let copy = ctx.input_mut(|input| {
                    let key = input.consume_key(cmd, Key::C);
                    let event = input
                        .events
                        .iter()
                        .any(|event| matches!(event, egui::Event::Copy));
                    if event {
                        input
                            .events
                            .retain(|event| !matches!(event, egui::Event::Copy));
                    }
                    key || event
                });
                if copy {
                    self.copy_pdf_text(ctx);
                }
            }
            if self.can_cancel_pdf_gesture()
                && ctx.input_mut(|i| i.consume_key(Modifiers::NONE, Key::Escape))
            {
                self.clear_pdf_text_selection();
            }
            if ctx.input_mut(|i| i.consume_key(cmd | Modifiers::SHIFT, Key::Z)) {
                self.send_annotation_command(AnnotationCommand::Redo, ctx);
            } else if ctx.input_mut(|i| i.consume_key(cmd, Key::Z)) {
                self.send_annotation_command(AnnotationCommand::Undo, ctx);
            }
        }
        // 进入演示：⇧⌘Return 从头开始；⌘Return 从当前页。
        // 必须先判带 SHIFT 的：consume_key 的修饰键匹配会忽略多余的 Shift，
        // 若先判 ⌘Return，⇧⌘Return 会被它抢先消费。
        if ctx.input_mut(|i| i.consume_key(Modifiers::COMMAND | Modifiers::SHIFT, Key::Enter)) {
            self.start_presentation_from_beginning(ctx);
        } else if ctx.input_mut(|i| i.consume_key(cmd, Key::Enter)) {
            self.start_presentation(ctx);
        }
        if ctx.input_mut(|i| i.consume_key(cmd, Key::O)) {
            self.pick_and_open();
        }
        if ctx.input_mut(|i| i.consume_key(cmd, Key::W)) {
            self.close_active();
        }
        if ctx.input_mut(|i| i.consume_key(cmd, Key::Equals))
            || ctx.input_mut(|i| i.consume_key(cmd, Key::Plus))
        {
            self.zoom(1.25);
        }
        if ctx.input_mut(|i| i.consume_key(cmd, Key::Minus)) {
            self.zoom(1.0 / 1.25);
        }
        if ctx.input_mut(|i| i.consume_key(cmd, Key::Num0)) {
            self.zoom_percent(100.0);
        }
        // 字体设置窗口打开时把方向键/翻页键留给窗口内的列表，
        // 否则全局导航会抢走焦点输入。
        if !self.show_settings && !ctx.text_edit_focused() {
            if ctx.input_mut(|i| i.consume_key(Modifiers::NONE, Key::PageDown)) {
                self.navigate(1);
            }
            if ctx.input_mut(|i| i.consume_key(Modifiers::NONE, Key::PageUp)) {
                self.navigate(-1);
            }
            if ctx.input_mut(|i| i.consume_key(Modifiers::NONE, Key::ArrowDown)) {
                self.navigate(1);
            }
            if ctx.input_mut(|i| i.consume_key(Modifiers::NONE, Key::ArrowUp)) {
                self.navigate(-1);
            }
            if ctx.input_mut(|i| i.consume_key(Modifiers::NONE, Key::Home)) {
                self.goto(0);
            }
            if ctx.input_mut(|i| i.consume_key(Modifiers::NONE, Key::End)) {
                self.goto(usize::MAX);
            }
            // README 承诺的 F5 放映快捷键（此前未实现）
            if ctx.input_mut(|i| i.consume_key(Modifiers::NONE, Key::F5)) {
                self.start_presentation(ctx);
            }
        }
    }

    // ---- 系统菜单命令处理 ----

    /// 打印与打印预览共用的准备流程：取活动标签、调用对应入口、统一记录状态。
    fn prepare_print(&mut self, ctx: &egui::Context, preview: bool) {
        let (none_msg, busy_msg, fail_msg) = if preview {
            ("没有可预览的文档", "正在准备打印预览…", "打印预览失败")
        } else {
            ("没有可打印的文档", "正在准备打印…", "打印失败")
        };
        let Some(i) = self.active_idx() else {
            self.set_status(none_msg.to_owned());
            return;
        };
        let result = if preview {
            crate::printing::print_preview(&self.tabs[i], ctx)
        } else {
            crate::printing::print_tab(&self.tabs[i], ctx)
        };
        match result {
            Ok(()) => self.set_status(busy_msg.to_owned()),
            Err(e) => {
                log::error!("{fail_msg}：{e}");
                self.set_status(format!("{fail_msg}：{e}"));
            }
        }
    }

    /// 模态窗口拦下保存/撤销类命令时给出的提示；其余命令无需提示。
    fn deferred_command_hint(cmd: &crate::sysmenu::SysCmd, modal: bool) -> Option<&'static str> {
        use crate::sysmenu::SysCmd::*;
        if !modal {
            return None;
        }
        match cmd {
            SaveAnnotatedPdf | UndoAnnotation | RedoAnnotation => {
                Some("请先关闭对话框，再保存或撤销批注")
            }
            _ => None,
        }
    }

    fn poll_sys_commands(&mut self, ctx: &egui::Context) {
        let modal = self.show_settings || self.annotations.dialog_open();
        for cmd in crate::sysmenu::take() {
            if matches!(cmd, crate::sysmenu::SysCmd::CheckUpdates) && (modal || self.presenting) {
                self.updates.manual(ctx);
                self.set_status("正在检查更新，关闭对话框或结束演示后显示结果".into());
                continue;
            }
            if defer_sys_command(&cmd, modal, self.presenting) {
                if let Some(hint) = Self::deferred_command_hint(&cmd, modal) {
                    self.set_status(hint.to_owned());
                }
                continue;
            }
            match cmd {
                crate::sysmenu::SysCmd::Open => self.pick_and_open(),
                crate::sysmenu::SysCmd::OpenFiles(paths) => {
                    for p in paths {
                        self.open_path(std::path::Path::new(&p));
                    }
                }
                crate::sysmenu::SysCmd::OpenRecent(path) => {
                    if crate::document::is_supported_file(&path) {
                        self.open_path(&path);
                    } else {
                        self.set_status("该历史记录已失效，请重新打开文件".to_owned());
                        self.recent_menu_dirty = true;
                    }
                }
                crate::sysmenu::SysCmd::Print => self.prepare_print(ctx, false),
                crate::sysmenu::SysCmd::PrintPreview => self.prepare_print(ctx, true),
                crate::sysmenu::SysCmd::Close => self.close_active(),
                crate::sysmenu::SysCmd::Quit => self.request_quit(ctx),
                crate::sysmenu::SysCmd::ToggleAnnotations => self.toggle_annotations(ctx),
                crate::sysmenu::SysCmd::AddAnnotationNote => {
                    self.set_annotation_tool(AnnotationTool::Note, ctx)
                }
                crate::sysmenu::SysCmd::AddAnnotationRectangle => {
                    self.set_annotation_tool(AnnotationTool::Rectangle, ctx)
                }
                crate::sysmenu::SysCmd::SelectPdfText => {
                    self.set_annotation_tool(AnnotationTool::TextSelect, ctx)
                }
                crate::sysmenu::SysCmd::AddAnnotationHighlight => {
                    self.set_annotation_tool(AnnotationTool::Highlight, ctx)
                }
                crate::sysmenu::SysCmd::AddAnnotationUnderline => {
                    self.set_annotation_tool(AnnotationTool::Underline, ctx)
                }
                crate::sysmenu::SysCmd::AddAnnotationStrikeOut => {
                    self.set_annotation_tool(AnnotationTool::StrikeOut, ctx)
                }
                crate::sysmenu::SysCmd::AddAnnotationInk => {
                    self.set_annotation_tool(AnnotationTool::Ink, ctx)
                }
                crate::sysmenu::SysCmd::AddAnnotationFreeText => {
                    self.set_annotation_tool(AnnotationTool::FreeText, ctx)
                }
                crate::sysmenu::SysCmd::UndoAnnotation => {
                    self.send_annotation_command(AnnotationCommand::Undo, ctx)
                }
                crate::sysmenu::SysCmd::RedoAnnotation => {
                    self.send_annotation_command(AnnotationCommand::Redo, ctx)
                }
                crate::sysmenu::SysCmd::SaveAnnotatedPdf => self.save_annotations(ctx),
                crate::sysmenu::SysCmd::ImportSkimNotes => self.import_skim_notes(ctx),
                crate::sysmenu::SysCmd::TogglePageEditor => self.toggle_page_editor(ctx),
                crate::sysmenu::SysCmd::Prev => self.navigate(-1),
                crate::sysmenu::SysCmd::Next => self.navigate(1),
                crate::sysmenu::SysCmd::First => self.goto(0),
                crate::sysmenu::SysCmd::Last => self.goto(usize::MAX),
                crate::sysmenu::SysCmd::ZoomIn => self.zoom(1.25),
                crate::sysmenu::SysCmd::ZoomOut => self.zoom(1.0 / 1.25),
                crate::sysmenu::SysCmd::ZoomReset => self.zoom_percent(100.0),
                crate::sysmenu::SysCmd::ZoomPercent(p) => self.zoom_percent(p as f32),
                crate::sysmenu::SysCmd::FitWidth => self.toggle_fit_width(),
                crate::sysmenu::SysCmd::Single => self.set_view_mode(ViewMode::Single),
                crate::sysmenu::SysCmd::Continuous => self.set_view_mode(ViewMode::Continuous),
                crate::sysmenu::SysCmd::Presentation => self.start_presentation(ctx),
                crate::sysmenu::SysCmd::PresentationFromBeginning => {
                    self.start_presentation_from_beginning(ctx)
                }
                crate::sysmenu::SysCmd::Settings => self.show_settings = true,
                crate::sysmenu::SysCmd::CheckUpdates => self.updates.manual(ctx),
            }
        }
    }

    // ---- 演示模式（类 PPT） ----

    fn start_presentation(&mut self, ctx: &egui::Context) {
        if self.active_idx().is_none() {
            return;
        }
        self.page_editor.cancel_crop();
        self.presenting = true;
        self.presentation_went_fullscreen = false;
        ctx.send_viewport_cmd(egui::ViewportCommand::Fullscreen(true));
    }

    /// 从头开始放映：跳转到首页再进入演示模式。
    fn start_presentation_from_beginning(&mut self, ctx: &egui::Context) {
        if self.active_idx().is_none() {
            return;
        }
        self.goto(0);
        self.start_presentation(ctx);
    }

    fn exit_presentation(&mut self, ctx: &egui::Context) {
        self.presenting = false;
        ctx.send_viewport_cmd(egui::ViewportCommand::Fullscreen(false));
    }

    /// 演示面板：黑底 + 当前页等比适配全屏 + 页码指示。
    fn presentation_panel(&mut self, ui: &mut egui::Ui) {
        let Some(i) = self.active_idx() else {
            // 无文档时退出演示
            self.exit_presentation(ui.ctx());
            return;
        };
        let page = self.tabs[i].page;
        let page_count = self.tabs[i].doc.page_count;
        // 空文档或当前页码越界时退出演示，避免对不存在的页发起渲染并显示"渲染失败"。
        if page_count == 0 || page >= page_count {
            self.exit_presentation(ui.ctx());
            return;
        }
        let (pw, ph) = self.tabs[i].doc.page_size_pt(page);
        // page_size_pt 出口已保证有限且为正；保留有限性判断防御未来绕过兜底的新路径。
        if !pw.is_finite() || !ph.is_finite() || pw <= 0.0 || ph <= 0.0 {
            // 页尺寸畸形（损坏的 PDF）：无法渲染，给出说明与退出按钮，避免永久黑屏。
            let rect = ui.max_rect();
            ui.painter().rect_filled(rect, 0.0, Color32::BLACK);
            ui.vertical_centered(|ui| {
                ui.colored_label(Color32::LIGHT_GRAY, "此文档页尺寸异常，无法进入演示模式。");
                ui.add_space(12.0);
                if ui.button("退出演示").clicked() {
                    self.exit_presentation(ui.ctx());
                }
            });
            return;
        }

        // 适配屏幕（保持宽高比）
        let avail = ui.available_size();
        let scale = (avail.x / pw).min(avail.y / ph);
        let disp_w = pw * scale;
        let disp_h = ph * scale;

        // 高清渲染缩放：渲染像素 ≈ 显示像素
        let ppp = ui.ctx().pixels_per_point();
        let pres_zoom = ((disp_w * ppp) / pw / scale_px_per_pt(1.0)).clamp(0.1, 4.0);
        // 预渲染当前页与相邻页（翻页时高清图已就绪，避免先模糊）
        let lo = page.saturating_sub(1);
        let hi = (page + 1).min(page_count.saturating_sub(1));
        for np in lo..=hi {
            // 演示模式当前页优先，相邻页普通优先级。
            let is_current = np == page;
            self.tabs[i].request_render(np, pres_zoom, is_current, RenderLayer::Document, ui.ctx());
        }

        // 黑底
        let rect = ui.max_rect();
        ui.painter().rect_filled(rect, 0.0, Color32::BLACK);

        // 页面居中绘制：仅显示高清精确命中，不用低清缩略图拉伸（否则会模糊）
        if let Some(tid) = self.tabs[i].texture_exact(page, pres_zoom) {
            let top_left = egui::pos2(
                rect.center().x - disp_w / 2.0,
                rect.center().y - disp_h / 2.0,
            );
            ui.painter().image(
                tid,
                egui::Rect::from_min_size(top_left, egui::vec2(disp_w, disp_h)),
                egui::Rect::from_min_max(egui::pos2(0.0, 0.0), egui::pos2(1.0, 1.0)),
                Color32::WHITE,
            );
        } else {
            let failed = self.tabs[i].page_render_failed(page, pres_zoom);
            ui.painter().text(
                rect.center(),
                Align2::CENTER_CENTER,
                if failed { "页面渲染失败" } else { "…" },
                FontId::proportional(28.0),
                if failed {
                    Color32::WHITE
                } else {
                    Color32::from_gray(90)
                },
            );
        }

        // 页码指示（右下角）：page 为 0 基，显示需 +1
        let text = format!("{} / {page_count}", page + 1);
        ui.painter().text(
            egui::pos2(rect.right() - 20.0, rect.bottom() - 20.0),
            Align2::RIGHT_BOTTOM,
            text,
            FontId::proportional(16.0),
            Color32::from_gray(160),
        );
    }
}

impl eframe::App for SmartPdfApp {
    fn on_exit(&mut self) {
        self.updates.shutdown();
    }

    fn ui(&mut self, ui: &mut egui::Ui, _frame: &mut eframe::Frame) {
        let ctx = ui.ctx().clone();
        if self.updates.installation_frame(&ctx) {
            return;
        }
        if self.recent_menu_dirty {
            self.recent_menu_dirty = false;
            crate::sysmenu::refresh();
        }
        // 实时缩放期间强制连续重绘：拖动缩放时窗口处于 modal tracking run loop，
        // eframe 的按需重绘会被推迟，ui() 不持续运行就无法按新尺寸渲染，
        // 内容被 Core Animation 拉伸、松手才跳回。LIVE_RESIZE 置位期间每帧重绘，
        // 让 ui() 持续运行并读取最新视口尺寸、按新尺寸渲染，从而平滑跟随。
        if crate::sysmenu::live_resizing() {
            ctx.request_repaint();
        }
        // 视口尺寸变化时也主动重绘一次（兜底）
        if let Some(sz) = ctx.input(|i| i.viewport().inner_rect.map(|r| r.size()))
            && (self.last_viewport - sz).length() > 0.5
        {
            self.last_viewport = sz;
            ctx.request_repaint();
        }
        // 窗口此时已创建，覆盖 winit 建窗时写入的图标
        if !self.dock_icon_done {
            crate::sysmenu::set_dock_icon();
            self.dock_icon_done = true;
        }
        // 窗口已创建：把内容视图延伸到标题栏，标签栏与三色按钮同处一行
        if !self.titlebar_done {
            crate::sysmenu::setup_unified_titlebar();
            // 读取红按钮中心，使标签栏垂直对齐三色按钮（不同窗口样式高度不同）
            let cy = crate::sysmenu::titlebar_button_center_y();
            self.titlebar_tab_top = (cy - TAB_H / 2.0).max(0.0);
            self.titlebar_done = true;
        }
        self.titlebar_double_consumed = false;
        self.poll(&ctx);
        if let Some(error) = crate::printing::poll(&ctx) {
            self.set_status(error);
            self.status_is_print_error = true;
        } else if let Some(message) = crate::printing::take_result_message() {
            // 打印面板结束（完成/失败/取消）后的结果反馈（D-4）。
            self.set_status(message);
        }
        // 系统原生方式退出全屏（绿灯 / ⌃⌘F）时同步演示状态，
        // 否则会以窗口尺寸继续画黑底幻灯片，常规界面不可见。
        if self.presenting {
            match ctx.input(|i| i.viewport().fullscreen) {
                Some(true) => self.presentation_went_fullscreen = true,
                Some(false) if self.presentation_went_fullscreen => self.exit_presentation(&ctx),
                _ => {}
            }
        }
        self.updates.poll(&ctx);
        if let Some(notice) = self.updates.take_notice() {
            enqueue_notice(&mut self.pdf_messages, notice);
        }
        self.check_viewport_close(&ctx);
        self.poll_sys_commands(&ctx);
        self.poll_pdf_text_selection(&ctx);
        self.handle_shortcuts(&ctx);

        if self.presenting {
            // 打印错误也能在演示中读到，并在超时后恢复全屏画面。
            if self.status_is_print_error
                && let Some(remaining) = STATUS_DURATION.checked_sub(self.status_at.elapsed())
            {
                egui::Panel::bottom("presentation-status").show(ui, |ui| ui.label(&self.status));
                ctx.request_repaint_after(remaining);
            }
            // 演示模式：全屏单页（类 PPT）
            egui::CentralPanel::default().show(ui, |ui| self.presentation_panel(ui));
            // 演示中菜单打开「字体设置」时仍要绘制窗口，否则命令看似无响应。
            if self.show_settings {
                self.settings_window(&ctx);
            }
            self.annotation_dialogs(&ctx);
            return;
        }

        // 窗口内不再放菜单栏：菜单在 macOS 系统菜单栏（见 sysmenu.rs）
        // 标签栏充当标题栏：左/右留 8px，顶部留白使标签垂直对齐三色按钮中心
        let titlebar_tab_top = self.titlebar_tab_top;
        let panel_resp = egui::Panel::top("tabs")
            .frame(egui::Frame::NONE.inner_margin(egui::Margin {
                left: 8,
                right: 8,
                top: titlebar_tab_top as i8,
                bottom: 0,
            }))
            .show(ui, |ui| self.tabs_panel(ui));
        // 双击标题栏空白处放大（egui 无左键双击 API，这里手动检测 500ms 内两次左键点击）。
        // 只认左键：右键用于上下文菜单，避免右键双击误触发缩放。必须用 release 帧的
        // primary_clicked：标签栏/＋/× 的 click 回调同在 release 帧置 consumed，press 帧
        // 检测会先缩放窗口再执行标签动作（P1-2）。
        let now = ctx.input(|i| i.time);
        let clicked = ctx.input(|i| i.pointer.primary_clicked());
        let click_pos = ctx.input(|i| i.pointer.interact_pos());
        if clicked && let Some(p) = click_pos {
            if panel_resp.response.rect.contains(p) && !self.titlebar_double_consumed {
                if now - self.titlebar_dbl_time < 0.5 && self.titlebar_dbl_pos.distance(p) < 6.0 {
                    crate::sysmenu::zoom_key_window();
                    self.titlebar_dbl_time = -1.0;
                } else {
                    self.titlebar_dbl_time = now;
                    self.titlebar_dbl_pos = p;
                }
            } else {
                // 点在标签/按钮上：重置计时，避免与标题栏双击串扰
                self.titlebar_dbl_time = -1.0;
            }
        }
        egui::Panel::bottom("status").show(ui, |ui| self.status_bar(ui));
        egui::Panel::left("thumbnails")
            .resizable(true)
            .default_size(170.0)
            .min_size(110.0)
            .max_size(200.0)
            .show(ui, |ui| self.thumb_panel(ui));
        self.load_active_annotations(&ctx);
        self.load_active_page_editor(&ctx);
        if self.annotation_panel_visible() {
            egui::Panel::right("annotations")
                .resizable(true)
                .default_size(230.0)
                .min_size(175.0)
                .max_size(360.0)
                .show(ui, |ui| self.annotation_panel(ui));
        } else if self.page_editor_visible() {
            egui::Panel::right("page-editor")
                .resizable(true)
                .default_size(275.0)
                .min_size(220.0)
                .max_size(360.0)
                .show(ui, |ui| self.page_editor_panel(ui));
        }
        egui::CentralPanel::default().show(ui, |ui| self.doc_panel(ui));

        // 设置窗口（菜单栏「设置… ⌘,」打开）
        if self.show_settings {
            self.settings_window(&ctx);
        }
        if self.updates.visible && !self.show_settings && !self.annotations.dialog_open() {
            let blocked = if self.tabs.iter().any(|t| t.annotation_busy()) {
                Some("请等待 PDF 操作完成后再安装。")
            } else if self
                .tabs
                .iter()
                .any(|t| t.annotation_state().is_some_and(|s| s.dirty))
            {
                Some("有未保存的 PDF 修改，请先另存副本或关闭相应标签。")
            } else if crate::printing::cancelling() {
                Some("正在取消打印任务，完成后即可安装。")
            } else if crate::printing::busy() {
                Some("请先完成或取消打印任务。")
            } else {
                None
            };
            self.updates.show(&ctx, blocked);
        }
        self.annotation_dialogs(&ctx);
    }
}

/// 读取并校验字体，可渲染则装为界面字体并置于 Proportional 首位。
/// `success_log` 为成功时打印的日志前缀；失败时统一告警。
fn try_install_ui_font(fonts: &mut FontDefinitions, path: &str, success_log: &str) -> bool {
    match std::fs::read(path) {
        Ok(bytes) if font_is_renderable(&bytes) => {
            fonts
                .font_data
                .insert("ui".into(), Arc::new(FontData::from_owned(bytes)));
            fonts
                .families
                .entry(egui::FontFamily::Proportional)
                .or_default()
                .insert(0, "ui".into());
            log::info!("{success_log}：{path}");
            true
        }
        Ok(_) => {
            log::warn!("字体无法渲染，忽略：{path}");
            false
        }
        Err(e) => {
            log::warn!("无法读取字体 {path}：{e}");
            false
        }
    }
}

/// 加载界面字体：优先使用用户选择的字体（`font_path`），否则用系统 CJK 字体兜底。
///
/// 选择的字体经 [`font_is_renderable`] 校验可渲染后才会应用，避免所选字体（如系统保留
/// 字体）无法渲染导致整个界面文字消失。始终保留默认 CJK 字体作为 fallback。
fn setup_cjk_fonts(ctx: &egui::Context, font_path: Option<&str>) {
    let mut fonts = FontDefinitions::default();

    // 首选界面字体：用户自选字体优先；否则用系统自带的苹方作为默认。
    // 均经 font_is_renderable 校验，避免所选字体无法渲染导致整个界面文字消失。
    let mut applied = false;
    if let Some(path) = font_path {
        applied = try_install_ui_font(&mut fonts, path, "已应用界面字体");
    }
    if !applied {
        // 默认：macOS 自带的苹方（PingFang.ttc），运行时从系统读取，不内嵌
        if let Some(path) = find_system_pingfang() {
            try_install_ui_font(&mut fonts, &path, "已应用系统苹方字体");
        } else {
            log::warn!("未找到系统苹方字体，使用系统 CJK 兜底");
        }
    }

    // 系统 CJK 字体兜底
    let candidates = [
        "/System/Library/Fonts/Hiragino Sans GB.ttc",
        "/System/Library/Fonts/STHeiti Medium.ttc",
        "/System/Library/Fonts/STHeiti Light.ttc",
        "/System/Library/Fonts/Supplemental/Arial Unicode.ttf",
    ];
    for path in candidates {
        let Ok(bytes) = std::fs::read(path) else {
            continue;
        };
        // 与 try_install_ui_font 同口径：0 字节占位文件（如某些系统上的
        // Arial Unicode.ttf）虽能读出但无法渲染，不能装入 fallback 链。
        if !font_is_renderable(&bytes) {
            log::warn!("系统 CJK 字体不可渲染，跳过：{path}");
            continue;
        }
        fonts
            .font_data
            .insert("cjk".into(), Arc::new(FontData::from_owned(bytes)));
        for family in [egui::FontFamily::Proportional, egui::FontFamily::Monospace] {
            fonts.families.entry(family).or_default().push("cjk".into());
        }
        log::info!("已加载系统 CJK 字体：{path}");
        break;
    }
    ctx.set_fonts(fonts);
}

/// 校验字体数据确实可渲染（ab_glyph 能解析出至少一个常用字符的字形）。
///
/// egui 底层用 ab_glyph 解析字体；系统「保留字体」（如 PingFangUI 等以 `.` 开头的
/// 字体）能被解析但无实际字形，会让界面文字全部消失。这里用 ab_glyph 预检，
/// 确保所选字体至少能渲染出字母与汉字。
fn font_is_renderable(bytes: &[u8]) -> bool {
    use ab_glyph::{Font, FontArc};
    let Ok(font) = FontArc::try_from_vec(bytes.to_vec()) else {
        return false;
    };
    // 检查常见字符是否都有字形：拉丁字母、数字、中文。
    // 用 all 而非 any：缺中文字形的纯拉丁字体不应通过界面字体校验。
    let probes = ['A', '1', '中'];
    probes.iter().all(|c| font.glyph_id(*c).0 != 0)
}

/// 枚举系统字体：返回 (家族名, 文件路径) 列表。
///
/// 直接用 `CTFontManagerCopyAvailableFontFamilyNames` 拿干净的家族名，再用
/// `CTFont` 的 URL 属性定位字体文件。过滤掉：
/// - 系统保留字体（家族名以 `.` 开头，如 `.PingFang UI SC`，无实际字形不可渲染）
/// - name 表异常的乱码家族名（含 NUL / 替换字符）
fn list_system_fonts() -> Vec<(String, String)> {
    let mut out = Vec::new();
    unsafe {
        let families = CTFontManagerCopyAvailableFontFamilyNames();
        let count = families.count();
        for i in 0..count {
            let ptr = families.value_at_index(i);
            if ptr.is_null() {
                continue;
            }
            let cf = &*(ptr as *const CFString);
            let name = cf.to_string();
            // 跳过保留字体与乱码
            if name.is_empty()
                || name.starts_with('.')
                || name.contains('\0')
                || name.contains('\u{FFFD}')
            {
                continue;
            }
            // 家族名 → 字体文件路径
            if let Some(path) = family_path(&name) {
                out.push((name, path));
            }
        }
    }
    out.sort_by_key(|a| a.0.to_lowercase());
    out.dedup_by(|a, b| a.1 == b.1);
    out
}

/// 家族名 → 字体文件路径（经 `CTFont` 的 URL 属性）。
fn family_path(family: &str) -> Option<String> {
    unsafe {
        // 不用 `CTFont::with_name`：该便捷包装内部对 C 返回值直接 expect，
        // 某个家族名无法解析时会 panic，导致整个字体设置窗口崩溃。
        // 这里直接调用底层 C 函数并判空。
        unsafe extern "C-unwind" {
            fn CTFontCreateWithName(
                name: &CFString,
                size: f64,
                matrix: *const std::ffi::c_void,
            ) -> Option<NonNull<CTFont>>;
        }
        let cf_name = CFString::from_str(family);
        let font = CTFontCreateWithName(&cf_name, 12.0, std::ptr::null())?;
        let font: CFRetained<CTFont> = CFRetained::from_raw(font);
        let attr = font.attribute(kCTFontURLAttribute)?;
        let url = attr.downcast_ref::<CFURL>()?;
        let cf_path = url.file_system_path(CFURLPathStyle::CFURLPOSIXPathStyle)?;
        let path = cf_path.to_string();
        if path.is_empty() {
            return None;
        }
        Some(path)
    }
}

/// 定位系统自带的苹方字体文件（PingFang.ttc）。
///
/// 注意：不能用 `family_path("PingFang SC")`——它解析到的是 `PingFangUI.ttc`，
/// 其首个字体是系统保留字体 `.PingFangUITextSC-Regular`，ab_glyph 无法渲染，
/// 会导致整个界面文字消失。因此这里直接枚举系统字体文件，找文件名恰为
/// `PingFang.ttc` 的（位于 AssetsV2 缓存），其首个字体 PingFangHK-Regular 可渲染。
fn find_system_pingfang() -> Option<String> {
    unsafe {
        let urls = CTFontManagerCopyAvailableFontURLs();
        let count = urls.count();
        for i in 0..count {
            let ptr = urls.value_at_index(i);
            if ptr.is_null() {
                continue;
            }
            let url = &*(ptr as *const CFURL);
            let Some(cf_path) = url.file_system_path(CFURLPathStyle::CFURLPOSIXPathStyle) else {
                continue;
            };
            let path = cf_path.to_string();
            if path.ends_with("PingFang.ttc") {
                return Some(path);
            }
        }
        None
    }
}

// ---- 设置窗口 ----

impl SmartPdfApp {
    /// 渲染「字体设置」窗口：界面字体选择（点选暂存到 self.settings_pending，点「确认」才应用）。
    fn settings_window(&mut self, ctx: &egui::Context) {
        let mut open = self.show_settings;
        // 底部按钮动作
        let mut confirmed = false;
        let mut cancelled = false;
        let current = self.ui_font.clone();
        // 显示用：待确认的选择优先（若尚未点选则显示当前生效字体）
        let display: Option<String> = self
            .settings_pending
            .clone()
            .unwrap_or_else(|| current.clone());

        egui::Window::new("字体设置")
            .open(&mut open)
            .anchor(Align2::CENTER_CENTER, Vec2::ZERO)
            .default_width(380.0)
            .resizable(false)
            .show(ctx, |ui| {
                ui.vertical(|ui| {
                    ui.heading("字体设置");
                    if let Some(error) = &self.settings_error {
                        ui.colored_label(Color32::RED, error);
                    }
                    ui.label("默认使用 macOS 自带苹方（PingFang）；也可选择其他系统字体：");
                    ui.add_space(6.0);

                    // CoreText 枚举只跑一次，之后复用缓存；克隆 Rc 只是指针拷贝
                    //（原实现每帧克隆整个字体表）。克隆仍是为了避免与闭包内
                    // 对 self 的可变借用冲突。
                    let fonts = self
                        .font_list
                        .get_or_insert_with(|| Rc::new(list_system_fonts()))
                        .clone();

                    egui::ScrollArea::vertical()
                        .max_height(280.0)
                        .show(ui, |ui| {
                            // 「默认」选项：使用系统苹方
                            let is_default = display.is_none();
                            if ui
                                .selectable_label(is_default, "默认（系统苹方 PingFang）")
                                .clicked()
                            {
                                self.settings_pending = Some(None);
                            }
                            // 各系统字体
                            for (name, path) in fonts.iter() {
                                let selected = display.as_deref() == Some(path.as_str());
                                if ui.selectable_label(selected, name).clicked() {
                                    self.settings_pending = Some(Some(path.clone()));
                                }
                            }
                        });

                    ui.add_space(8.0);
                    ui.separator();
                    ui.horizontal(|ui| {
                        ui.label("当前：");
                        ui.label(display.as_deref().unwrap_or("默认（系统苹方 PingFang）"));
                    });
                    ui.add_space(6.0);
                    // 确认/取消：点选已存到 self.settings_pending，这里记录按钮动作
                    ui.horizontal(|ui| {
                        ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                            if ui.button("确认").clicked() {
                                confirmed = true;
                            }
                            if ui.button("取消").clicked() {
                                cancelled = true;
                            }
                        });
                    });
                });
            });

        // 点「确认」才应用并持久化；点「取消」或直接关闭则放弃（不改当前字体）
        if confirmed {
            if let Some(new_font) = self.settings_pending.take() {
                if let Err(error) = self.apply_ui_font(ctx, new_font.as_deref()) {
                    self.settings_error = Some(error);
                    self.settings_pending = Some(new_font);
                    return;
                }
                if let Err(error) = save_font_config(new_font.as_deref()) {
                    // 字体已应用但持久化失败：提示用户并保留窗口以便重试。
                    self.settings_error = Some(format!("字体已应用，但保存设置失败：{error}"));
                    self.settings_pending = Some(new_font);
                    return;
                }
            }
            self.settings_pending = None;
            self.settings_error = None;
            self.show_settings = false;
        } else if cancelled {
            // 放弃待确认选择，保持当前字体；关闭窗口
            self.settings_pending = None;
            self.settings_error = None;
            self.show_settings = false;
        } else {
            // 用户还没点确认/取消：保持窗口打开（除非用户点了 × 关闭，此时 open 已被置 false）
            if !open {
                self.settings_pending = None;
                self.settings_error = None;
            }
            self.show_settings = open;
        }
    }

    /// 应用界面字体并持久化。
    fn apply_ui_font(&mut self, ctx: &egui::Context, path: Option<&str>) -> Result<(), String> {
        if let Some(path) = path {
            let bytes = std::fs::read(path).map_err(|e| format!("无法读取字体：{e}"))?;
            if !font_is_renderable(&bytes) {
                return Err("该字体无法显示所需的中英文字符，请选择其他字体。".into());
            }
        }
        setup_cjk_fonts(ctx, path);
        self.ui_font = path.map(|p| p.to_string());
        Ok(())
    }
}

/// 字体偏好配置文件路径。HOME 未设置时返回 None，
/// 不再回退到当前工作目录（配置会随 cwd 漂移且对用户不可见）。
fn font_config_path() -> Option<PathBuf> {
    let dir = std::env::var("HOME").ok()?;
    Some(
        PathBuf::from(dir)
            .join("Library/Application Support/SmartPDF Pro")
            .join("font.conf"),
    )
}

/// 读取保存的字体偏好。
fn load_font_config() -> Option<String> {
    let path = font_config_path()?;
    let s = std::fs::read_to_string(&path).ok()?;
    let s = s.trim().to_string();
    if s.is_empty() {
        return None;
    }
    let bytes = std::fs::read(&s).ok()?;
    font_is_renderable(&bytes).then_some(s)
}

/// 保存字体偏好（None 表示系统默认，删除配置）。
/// 失败时返回 Err（HOME 缺失、目录/文件操作失败等），由调用方提示用户——
/// 否则设置会静默不持久化，重启后回退默认。
fn save_font_config(path: Option<&str>) -> Result<(), String> {
    let Some(file) = font_config_path() else {
        return Err("无法确定配置目录（HOME 环境变量缺失）".into());
    };
    if let Some(parent) = file.parent() {
        std::fs::create_dir_all(parent).map_err(|e| format!("无法创建配置目录：{e}"))?;
    }
    match path {
        Some(p) => std::fs::write(&file, p).map_err(|e| format!("无法写入字体配置：{e}"))?,
        None => {
            // 配置本就不存在时视为已处于默认状态，不算错误。
            if let Err(e) = std::fs::remove_file(&file)
                && e.kind() != std::io::ErrorKind::NotFound
            {
                return Err(format!("无法删除字体配置：{e}"));
            }
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::{
        SmartPdfApp, cumulative_page_offsets, defer_sys_command, family_path, find_system_pingfang,
        font_is_renderable, list_system_fonts, page_at_offset, visible_page_range,
    };

    fn reader_frame(app: &mut super::SmartPdfApp, ctx: &egui::Context, time: f64) {
        reader_frame_with_events(app, ctx, time, vec![]);
    }

    fn reader_frame_with_events(
        app: &mut super::SmartPdfApp,
        ctx: &egui::Context,
        time: f64,
        events: Vec<egui::Event>,
    ) {
        let input = egui::RawInput {
            screen_rect: Some(egui::Rect::from_min_size(
                egui::Pos2::ZERO,
                egui::vec2(1100.0, 800.0),
            )),
            time: Some(time),
            events,
            ..Default::default()
        };
        let mut output = ctx.run_ui(input, |ui| {
            egui::Panel::left("thumbnails")
                .default_size(170.0)
                .show(ui, |ui| app.thumb_panel(ui));
            egui::CentralPanel::default().show(ui, |ui| app.doc_panel(ui));
        });
        output.textures_delta.clear();
    }

    fn reader_with_pdf() -> (super::SmartPdfApp, egui::Context) {
        let mut app = super::SmartPdfApp::empty(None);
        app.open_path(std::path::Path::new("samples/demo.pdf"));
        assert_eq!(app.tabs.len(), 1);
        // 确保页面大于视口，末页页顶可滚动到达。
        app.zoom_percent(200.0);
        (app, egui::Context::default())
    }

    #[test]
    fn continuous_navigation_selects_pages_that_cannot_align_with_the_top() {
        let (mut app, ctx) = reader_with_pdf();
        app.zoom_percent(25.0);
        reader_frame(&mut app, &ctx, 0.0);
        let last = app.tabs[0].doc.page_count - 1;
        app.goto(last);
        reader_frame(&mut app, &ctx, 1.0);
        reader_frame(&mut app, &ctx, 2.0);
        assert_eq!(app.tabs[0].page, last);

        app.navigate(-1);
        reader_frame(&mut app, &ctx, 3.0);
        reader_frame(&mut app, &ctx, 4.0);
        assert_eq!(app.tabs[0].page, last - 1);
        app.navigate(1);
        reader_frame(&mut app, &ctx, 5.0);
        assert_eq!(app.tabs[0].page, last);
    }

    #[test]
    fn continuous_zoom_keeps_the_page_and_reading_position() {
        let (mut app, ctx) = reader_with_pdf();
        app.zoom_percent(100.0);
        reader_frame(&mut app, &ctx, 0.0);
        app.goto(3);
        reader_frame(&mut app, &ctx, 1.0);
        app.doc_scroll_force = Some(app.doc_scroll_y + 100.0);
        reader_frame(&mut app, &ctx, 2.0);
        let progress = app.doc_page_progress;
        assert!(progress > 0.0);

        app.zoom_percent(200.0);
        reader_frame(&mut app, &ctx, 3.0);
        assert_eq!(app.tabs[0].page, 3);
        assert!((app.doc_page_progress - progress).abs() < 0.001);
    }

    #[test]
    fn closing_an_inactive_tab_leaves_the_current_document_and_scroll_position() {
        let (mut app, ctx) = reader_with_pdf();
        app.open_path(std::path::Path::new("samples/demo.cbz"));
        app.open_path(std::path::Path::new("samples/sample.ofd"));
        assert_eq!(app.tabs.len(), 3);
        app.zoom_percent(200.0);
        app.goto(1);
        reader_frame(&mut app, &ctx, 0.0);
        let y = app.doc_scroll_y;
        assert!(y > 0.0);
        let path = app.tabs[2].path.clone();

        app.close_tab(0);
        reader_frame(&mut app, &ctx, 1.0);
        let tab = &app.tabs[app.active_idx().unwrap()];
        assert_eq!(tab.path, path);
        assert_eq!(tab.page, 1);
        assert_eq!(app.doc_scroll_y, y);
    }

    #[test]
    fn wheel_over_thumbnails_scrolls_the_document_even_when_thumbnails_fit() {
        let (mut app, ctx) = reader_with_pdf();
        app.tabs[0].doc.page_count = 2;
        app.tabs[0].doc.page_sizes.truncate(2);
        reader_frame(&mut app, &ctx, 0.0);
        reader_frame_with_events(
            &mut app,
            &ctx,
            1.0,
            vec![
                egui::Event::PointerMoved(egui::pos2(50.0, 300.0)),
                egui::Event::MouseWheel {
                    unit: egui::MouseWheelUnit::Point,
                    phase: egui::TouchPhase::Move,
                    delta: egui::vec2(0.0, -100.0),
                    modifiers: egui::Modifiers::NONE,
                },
            ],
        );
        assert!(app.doc_scroll_y > 0.0);
    }

    #[test]
    fn thumbnail_boundary_does_not_pull_document_back() {
        let (mut app, ctx) = reader_with_pdf();
        for n in 0..3 {
            reader_frame(&mut app, &ctx, n as f64);
        }
        let last = app.tabs[0].doc.page_count - 1;
        app.goto(last);
        for n in 3..10 {
            reader_frame(&mut app, &ctx, n as f64);
            assert_eq!(app.tabs[0].page, last);
        }
    }

    #[test]
    fn new_document_and_reopened_document_start_at_top() {
        let (mut app, ctx) = reader_with_pdf();
        for n in 0..3 {
            reader_frame(&mut app, &ctx, n as f64);
        }
        app.goto(app.tabs[0].doc.page_count - 1);
        reader_frame(&mut app, &ctx, 3.0);
        app.open_path(std::path::Path::new("samples/demo.cbz"));
        assert_eq!(app.tabs.len(), 2);
        for n in 4..7 {
            reader_frame(&mut app, &ctx, n as f64);
            assert_eq!(app.tabs[1].page, 0);
        }
        app.close_active();
        app.close_active();
        app.open_path(std::path::Path::new("samples/demo.pdf"));
        for n in 7..10 {
            reader_frame(&mut app, &ctx, n as f64);
            assert_eq!(app.tabs[0].page, 0);
        }
    }

    #[test]
    fn modal_state_defers_background_system_commands() {
        use crate::sysmenu::SysCmd;
        for cmd in [
            SysCmd::Open,
            SysCmd::Close,
            SysCmd::Print,
            SysCmd::Presentation,
            SysCmd::Next,
            SysCmd::ToggleAnnotations,
        ] {
            assert!(
                defer_sys_command(&cmd, true, false),
                "{cmd:?} 应在模态窗口下忽略"
            );
            assert!(
                !defer_sys_command(&cmd, false, false),
                "{cmd:?} 正常状态应生效"
            );
        }
        // 设置窗口仍可通过菜单再次打开；退出也不应被模态窗口卡死。
        assert!(!defer_sys_command(&SysCmd::Settings, true, false));
        assert!(!defer_sys_command(&SysCmd::Quit, true, false));
        // Finder 文件交付不是菜单命令，模态期间也不应被丢弃（P1-3）。
        assert!(!defer_sys_command(
            &SysCmd::OpenFiles(vec!["a.pdf".to_owned()]),
            true,
            false
        ));
    }

    #[test]
    fn deferred_save_commands_explain_why_they_were_ignored() {
        use crate::sysmenu::SysCmd;
        for cmd in [
            SysCmd::SaveAnnotatedPdf,
            SysCmd::UndoAnnotation,
            SysCmd::RedoAnnotation,
        ] {
            assert!(
                SmartPdfApp::deferred_command_hint(&cmd, true).is_some(),
                "{cmd:?} 被模态窗口拦下时应给出提示"
            );
            assert!(
                SmartPdfApp::deferred_command_hint(&cmd, false).is_none(),
                "{cmd:?} 正常状态无需提示"
            );
        }
        assert!(SmartPdfApp::deferred_command_hint(&SysCmd::Close, true).is_none());
    }

    #[test]
    fn presentation_defers_background_system_commands() {
        use crate::sysmenu::SysCmd;
        // 演示中这些命令会关闭/切换后台文档或改动编辑状态，必须忽略。
        for cmd in [
            SysCmd::Open,
            SysCmd::Close,
            SysCmd::Presentation,
            SysCmd::PresentationFromBeginning,
            SysCmd::ToggleAnnotations,
            SysCmd::AddAnnotationNote,
            SysCmd::UndoAnnotation,
            SysCmd::SaveAnnotatedPdf,
            SysCmd::ImportSkimNotes,
            SysCmd::TogglePageEditor,
            SysCmd::ZoomIn,
            SysCmd::FitWidth,
            SysCmd::Single,
            SysCmd::Continuous,
        ] {
            assert!(
                defer_sys_command(&cmd, false, true),
                "{cmd:?} 应在演示模式下忽略"
            );
            assert!(
                !defer_sys_command(&cmd, false, false),
                "{cmd:?} 正常状态应生效"
            );
        }
        // 演示中翻页、打印、退出与 Finder 交付都应生效。
        for cmd in [
            SysCmd::Print,
            SysCmd::PrintPreview,
            SysCmd::Prev,
            SysCmd::Next,
            SysCmd::First,
            SysCmd::Last,
            SysCmd::Settings,
            SysCmd::Quit,
        ] {
            assert!(
                !defer_sys_command(&cmd, false, true),
                "{cmd:?} 应在演示模式下生效"
            );
        }
        assert!(!defer_sys_command(
            &SysCmd::OpenFiles(vec!["a.pdf".to_owned()]),
            false,
            true
        ));
        // 模态优先于演示：演示中若设置窗口也开着，仍要拦下 Close。
        assert!(defer_sys_command(&SysCmd::Close, true, true));
    }

    #[test]
    fn notices_keep_all_failures_ahead_of_success() {
        let mut queue = std::collections::VecDeque::new();
        for (failed, name) in [
            (false, "saved"),
            (true, "A"),
            (true, "B"),
            (false, "imported"),
        ] {
            super::enqueue_notice(&mut queue, (failed, name.into()));
        }
        assert_eq!(
            queue.into_iter().map(|m| m.1).collect::<Vec<_>>(),
            ["A", "B", "saved", "imported"]
        );
    }

    #[test]
    fn closing_last_tab_clears_clipboard_selection() {
        let (mut app, _) = reader_with_pdf();
        app.annotations
            .restore_pdf_text_state(Some(crate::text_selection::TextSelection::default()), None);
        app.close_tab_now(0);
        assert!(!app.has_pdf_text_selection());
    }

    #[test]
    fn changing_view_mode_preserves_pdf_text_selection() {
        use crate::text_selection::TextSelection;

        let (mut app, ctx) = reader_with_pdf();
        reader_frame(&mut app, &ctx, 0.0);
        let selection = TextSelection {
            page: 0,
            text: "留存选区".into(),
            quads: vec![[1.0, 2.0, 3.0, 4.0, 5.0, 6.0, 7.0, 8.0]],
        };
        app.annotations
            .restore_pdf_text_state(Some(selection.clone()), None);
        app.set_view_mode(super::ViewMode::Single);
        let (restored, pending) = app.annotations.take_pdf_text_state();
        assert_eq!(restored, Some(selection));
        assert!(pending.is_none());
    }

    #[test]
    fn changing_view_mode_preserves_current_page() {
        let (mut app, ctx) = reader_with_pdf();
        reader_frame(&mut app, &ctx, 0.0);
        app.set_view_mode(super::ViewMode::Single);
        let last = app.tabs[0].doc.page_count - 1;
        app.goto(last);
        reader_frame(&mut app, &ctx, 1.0);
        app.set_view_mode(super::ViewMode::Continuous);
        for n in 2..6 {
            reader_frame(&mut app, &ctx, n as f64);
            assert_eq!(app.tabs[0].page, last);
        }
    }

    #[test]
    fn fit_width_tracks_single_page_width_and_stays_stable_in_continuous_mode() {
        let mut app = super::SmartPdfApp::empty(None);
        app.open_path(std::path::Path::new("samples/sample.ofd"));
        assert_eq!(app.tabs.len(), 1);
        let ctx = egui::Context::default();
        app.set_view_mode(super::ViewMode::Single);
        reader_frame(&mut app, &ctx, 0.0);
        let zoom = app.tabs[0].zoom;
        let first_width = app.tabs[0].doc.page_size_pt(0).0;
        let next_width = app.tabs[0].doc.page_size_pt(1).0;
        app.goto(1);
        reader_frame(&mut app, &ctx, 1.0);
        assert!((app.tabs[0].zoom - zoom * first_width / next_width).abs() < 0.001);
        app.set_view_mode(super::ViewMode::Continuous);
        reader_frame(&mut app, &ctx, 2.0);
        let zoom = app.tabs[0].zoom;
        app.goto(0);
        reader_frame(&mut app, &ctx, 3.0);
        assert_eq!(app.tabs[0].zoom, zoom);
    }

    #[test]
    fn enlarged_pages_can_pan_in_both_directions() {
        let (mut app, ctx) = reader_with_pdf();
        for mode in [super::ViewMode::Single, super::ViewMode::Continuous] {
            app.set_view_mode(mode);
            app.scroll_target = None;
            let mut offset = egui::Vec2::ZERO;
            for frame in 0..2 {
                let input = egui::RawInput {
                    screen_rect: Some(egui::Rect::from_min_size(
                        egui::Pos2::ZERO,
                        egui::vec2(800.0, 600.0),
                    )),
                    ..Default::default()
                };
                let mut output = ctx.run_ui(input, |ui| {
                    egui::CentralPanel::default().show(ui, |ui| {
                        let path = app.tabs[0].path.clone();
                        let id = match mode {
                            super::ViewMode::Single => {
                                ui.make_persistent_id(egui::IdSalt::new(("single", path, 0usize)))
                            }
                            super::ViewMode::Continuous => {
                                ui.make_persistent_id(egui::IdSalt::new(("doc", path)))
                            }
                        };
                        if frame == 1 {
                            let mut state = egui::scroll_area::State::load(&ctx, id).unwrap();
                            state.offset = egui::vec2(100.0, 200.0);
                            state.store(&ctx, id);
                        }
                        app.doc_panel(ui);
                        offset = egui::scroll_area::State::load(&ctx, id).unwrap().offset;
                    });
                });
                output.textures_delta.clear();
            }
            assert_eq!(offset, egui::vec2(100.0, 200.0));
        }
    }

    #[test]
    fn open_error_is_visible_without_an_active_tab() {
        let mut app = super::SmartPdfApp::empty(None);
        app.set_status("无法打开 TEST".into());
        let ctx = egui::Context::default();
        let mut output = ctx.run_ui(Default::default(), |ui| app.status_bar(ui));
        assert!(output.shapes.iter().any(|shape| matches!(
            &shape.shape, egui::epaint::Shape::Text(text)
            if text.galley.text().contains("无法打开 TEST")
        )));
        output.textures_delta.clear();
    }

    #[test]
    fn invalid_font_does_not_replace_current_selection() {
        let mut app = super::SmartPdfApp::empty(None);
        let ctx = egui::Context::default();
        assert!(app.apply_ui_font(&ctx, Some("samples/demo.pdf")).is_err());
        assert_eq!(app.ui_font, None);
    }

    #[test]
    fn variable_page_offsets_preserve_real_heights() {
        let offsets = cumulative_page_offsets([100.0, 250.0, 50.0]);
        assert_eq!(offsets, [0.0, 100.0, 350.0, 400.0]);
        assert_eq!(page_at_offset(&offsets, 0.0), Some(0));
        assert_eq!(page_at_offset(&offsets, 99.0), Some(0));
        assert_eq!(page_at_offset(&offsets, 100.0), Some(1));
        assert_eq!(page_at_offset(&offsets, 399.0), Some(2));
        assert_eq!(page_at_offset(&offsets, 999.0), Some(2));
    }

    #[test]
    fn visible_range_uses_real_offsets_and_prefetches_neighbors() {
        let offsets = cumulative_page_offsets([100.0, 250.0, 50.0, 400.0]);
        let viewport = egui::Rect::from_min_max(egui::pos2(0.0, 120.0), egui::pos2(10.0, 360.0));
        assert_eq!(visible_page_range(&offsets, viewport), 0..4);

        let empty = cumulative_page_offsets([]);
        assert_eq!(visible_page_range(&empty, viewport), 0..0);
    }

    /// CoreText 的字体枚举在多线程并发调用时会抛 ObjC 异常（Rust 无法捕获，
    /// 直接 abort 整个测试进程）；字体相关测试必须串行。
    static CORETEXT_LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());

    #[test]
    fn enumerates_system_fonts() {
        let _guard = CORETEXT_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let fonts = list_system_fonts();
        assert!(!fonts.is_empty(), "应能枚举出系统字体");
        // 至少应包含苹方/冬青等中文字体家族
        let has_cjk = fonts.iter().any(|(name, _)| {
            name.contains("PingFang")
                || name.contains("苹方")
                || name.contains("Hiragino")
                || name.contains("Heiti")
        });
        assert!(has_cjk, "应能找到中文字体家族");
        println!(
            "枚举到 {} 个字体，示例：{:?}",
            fonts.len(),
            &fonts[..3.min(fonts.len())]
        );
    }

    #[test]
    fn font_family_lookup_works() {
        let _guard = CORETEXT_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        // Hiragino 家族名应能定位到其字体文件
        let path = family_path("Hiragino Sans GB");
        assert!(path.is_some(), "应能定位 Hiragino Sans GB 的字体文件");
        println!("Hiragino 字体文件: {path:?}");
    }

    #[test]
    fn renderable_check_rejects_garbage() {
        // 垃圾字节不应被认为可渲染
        assert!(!font_is_renderable(b"not a font at all"));
        // 真实字体应可渲染
        let bytes = std::fs::read("/System/Library/Fonts/Hiragino Sans GB.ttc").unwrap();
        assert!(font_is_renderable(&bytes), "Hiragino 应可渲染");
    }

    #[test]
    fn system_cjk_font_is_renderable() {
        let _guard = CORETEXT_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        // 界面必须有可渲染的 CJK 字体，否则中文会消失。
        // 优先校验苹方；但 GitHub Actions 的全新 macOS runner 上 CoreText 枚举到的
        // 字体文件名与本机（AssetsV2 缓存）不同，找不到苹方时改用 setup_cjk_fonts
        // 同一套 fallback 链校验，避免测试因平台字体差异误报失败。
        if let Some(path) = find_system_pingfang() {
            let bytes = std::fs::read(&path).expect("应能读取苹方字体文件");
            assert!(font_is_renderable(&bytes), "系统苹方应可渲染：{path}");
            println!("系统苹方: {path}");
            return;
        }
        let fallbacks = [
            "/System/Library/Fonts/Hiragino Sans GB.ttc",
            "/System/Library/Fonts/STHeiti Medium.ttc",
            "/System/Library/Fonts/STHeiti Light.ttc",
            "/System/Library/Fonts/Supplemental/Arial Unicode.ttf",
        ];
        let usable = fallbacks
            .iter()
            .filter_map(|path| std::fs::read(path).ok())
            .find(|bytes| font_is_renderable(bytes));
        assert!(usable.is_some(), "系统应有可渲染的 CJK 兜底字体");
    }

    #[test]
    fn diag_kingsoft_family() {
        let _guard = CORETEXT_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let name = family_path("Kingsoft UE");
        println!("Kingsoft UE 诊断: {name:?}");
    }
}
