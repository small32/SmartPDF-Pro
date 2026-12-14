//! macOS 系统菜单栏（屏幕顶部）。
//!
//! egui 只能画窗口内菜单；系统菜单栏需要原生 NSMenu。这里用 objc2 构建
//! 原生菜单栏，菜单动作通过全局 channel 转发给 egui App（见 [`crate::app`]）。

use std::cell::RefCell;
use std::ffi::CString;
use std::ptr::NonNull;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{Receiver, Sender, channel};
use std::sync::{Mutex, OnceLock};

use objc2::define_class;
use objc2::extern_conformance;
use objc2::msg_send;
use objc2::rc::Retained;
use objc2::runtime::{AnyClass, AnyObject, Bool, Imp, NSObject, NSObjectProtocol, Sel};
use objc2::{MainThreadMarker, MainThreadOnly};
use objc2_app_kit::{
    NSAnimationContext, NSApplication, NSEventModifierFlags, NSImage, NSMenu, NSMenuItem, NSScreen,
    NSWindowButton, NSWindowDidEndLiveResizeNotification, NSWindowDidResizeNotification,
    NSWindowStyleMask, NSWindowTitleVisibility, NSWindowWillStartLiveResizeNotification,
};
use objc2_foundation::{NSData, NSNotificationCenter, NSPoint, NSRect, NSSize, NSString};

use eframe::egui::Context;

/// 系统菜单动作（经 channel 转给 egui App 处理）。
#[derive(Debug, Clone)]
pub enum SysCmd {
    Open,
    /// 由 Finder「打开方式」/双击经 application:openFiles: 转来的文件路径。
    OpenFiles(Vec<String>),
    /// 从「文件 → 最近打开」菜单选择的历史项（菜单生成时的路径）。
    OpenRecent(std::path::PathBuf),
    /// 打印当前文档（⌘P，走 macOS 系统打印面板）。
    Print,
    /// 打开打印预览窗口（⌥⌘P），显示与打印输出完全一致的 PDF。
    PrintPreview,
    Close,
    Quit,
    ToggleAnnotations,
    AddAnnotationNote,
    AddAnnotationRectangle,
    SelectPdfText,
    AddAnnotationHighlight,
    AddAnnotationUnderline,
    AddAnnotationStrikeOut,
    AddAnnotationInk,
    AddAnnotationFreeText,
    UndoAnnotation,
    RedoAnnotation,
    SaveAnnotatedPdf,
    ImportSkimNotes,
    TogglePageEditor,
    Prev,
    Next,
    First,
    Last,
    ZoomIn,
    ZoomOut,
    ZoomReset,
    ZoomPercent(isize),
    FitWidth,
    Single,
    Continuous,
    /// 从当前页开始放映（⌘Return）。
    Presentation,
    /// 从头开始放映（⇧⌘Return）。
    PresentationFromBeginning,
    /// 打开「设置」窗口（字体选择等）。
    Settings,
    CheckUpdates,
}

static TX: OnceLock<Mutex<Sender<SysCmd>>> = OnceLock::new();
static RX: OnceLock<Mutex<Receiver<SysCmd>>> = OnceLock::new();

/// 最近一次文件交付的路径与时间窗，用于抑制同一打开请求经多个 selector 重复投递。
static LAST_DELIVERY: Mutex<(Option<std::time::Instant>, Vec<std::path::PathBuf>)> =
    Mutex::new((None, Vec::new()));

/// egui 上下文：供原生 resize 回调在「实时缩放」期间直接请求重绘（见 [`register_resize_watcher`]）。
static CTX: OnceLock<Context> = OnceLock::new();

/// 是否处于实时缩放中（由开始/结束实时缩放通知维护）。
static LIVE_RESIZE: AtomicBool = AtomicBool::new(false);

/// 保存 egui 上下文，使 `NSWindowDidResizeNotification` 回调能强制重绘。
pub fn set_context(ctx: Context) {
    let _ = CTX.set(ctx);
}

/// 窗口是否正在实时缩放（供 `ui()` 在缩放期间强制连续重绘）。
pub fn live_resizing() -> bool {
    LIVE_RESIZE.load(Ordering::Relaxed)
}

/// 初始化命令通道（须在注册文件打开 handler、进入 AppKit 事件循环前调用一次）。
pub fn init_channel() {
    let (tx, rx) = channel();
    let _ = TX.set(Mutex::new(tx));
    let _ = RX.set(Mutex::new(rx));
}

/// 从 Mutex 中恢复锁：即使之前持锁期间发生过 panic 也不让后续每次菜单点击/每帧取命令连锁崩溃。
fn recover_lock<'a, T>(
    guard: std::sync::LockResult<std::sync::MutexGuard<'a, T>>,
) -> std::sync::MutexGuard<'a, T> {
    match guard {
        Ok(guard) => guard,
        Err(poisoned) => poisoned.into_inner(),
    }
}

/// 系统菜单触发后发送命令。
fn send(cmd: SysCmd) {
    if let Some(tx) = TX.get() {
        let _ = recover_lock(tx.lock()).send(cmd);
    }
    wake_ui();
}

pub(crate) fn wake_ui() {
    if let Some(ctx) = CTX.get() {
        ctx.request_repaint();
    }
}

/// egui 每帧取走待处理的系统命令。
pub fn take() -> Vec<SysCmd> {
    let mut out = Vec::new();
    if let Some(rx) = RX.get() {
        let rx = recover_lock(rx.lock());
        while let Ok(c) = rx.try_recv() {
            out.push(c);
        }
    }
    out
}

// 菜单动作的目标对象：每个方法把对应命令发往 channel。
define_class!(
    #[unsafe(super(NSObject))]
    #[thread_kind = MainThreadOnly]
    #[name = "SmartPDFProMenuTarget"]
    pub struct MenuTarget;

    impl MenuTarget {
        #[unsafe(method(openDocument:))]
        fn open_document(&self, _sender: &AnyObject) {
            send(SysCmd::Open);
        }

        #[unsafe(method(openRecent:))]
        fn open_recent(&self, sender: &AnyObject) {
            let item: &NSMenuItem =
                unsafe { &*(sender as *const AnyObject as *const NSMenuItem) };
            let index = item.tag();
            if let Some(path) = RECENT_PATHS.with(|paths| paths.borrow().get(index as usize).cloned()) {
                send(SysCmd::OpenRecent(path));
            }
        }

        #[unsafe(method(printDocument:))]
        fn print_document(&self, _sender: &AnyObject) {
            if crate::printing::print_key_preview() {
                if let Some(ctx) = CTX.get() { ctx.request_repaint(); }
            } else {
                send(SysCmd::Print);
            }
        }

        #[unsafe(method(printPreviewDocument:))]
        fn print_preview_document(&self, _sender: &AnyObject) {
            send(SysCmd::PrintPreview);
        }

        #[unsafe(method(closeDocument:))]
        fn close_document(&self, _sender: &AnyObject) {
            if !crate::printing::close_key_preview() {
                send(SysCmd::Close);
            }
        }

        #[unsafe(method(quitApplication:))]
        fn quit_application(&self, _sender: &AnyObject) {
            send(SysCmd::Quit);
        }

        #[unsafe(method(toggleAnnotations:))]
        fn toggle_annotations(&self, _sender: &AnyObject) {
            send(SysCmd::ToggleAnnotations);
        }

        #[unsafe(method(addAnnotationNote:))]
        fn add_annotation_note(&self, _sender: &AnyObject) {
            send(SysCmd::AddAnnotationNote);
        }

        #[unsafe(method(addAnnotationRectangle:))]
        fn add_annotation_rectangle(&self, _sender: &AnyObject) {
            send(SysCmd::AddAnnotationRectangle);
        }

        #[unsafe(method(selectPdfText:))]
        fn select_pdf_text(&self, _sender: &AnyObject) {
            send(SysCmd::SelectPdfText);
        }

        #[unsafe(method(addAnnotationHighlight:))]
        fn add_annotation_highlight(&self, _sender: &AnyObject) {
            send(SysCmd::AddAnnotationHighlight);
        }

        #[unsafe(method(addAnnotationUnderline:))]
        fn add_annotation_underline(&self, _sender: &AnyObject) {
            send(SysCmd::AddAnnotationUnderline);
        }

        #[unsafe(method(addAnnotationStrikeOut:))]
        fn add_annotation_strike_out(&self, _sender: &AnyObject) {
            send(SysCmd::AddAnnotationStrikeOut);
        }

        #[unsafe(method(addAnnotationInk:))]
        fn add_annotation_ink(&self, _sender: &AnyObject) {
            send(SysCmd::AddAnnotationInk);
        }

        #[unsafe(method(addAnnotationFreeText:))]
        fn add_annotation_free_text(&self, _sender: &AnyObject) {
            send(SysCmd::AddAnnotationFreeText);
        }

        #[unsafe(method(undoAnnotation:))]
        fn undo_annotation(&self, _sender: &AnyObject) {
            send(SysCmd::UndoAnnotation);
        }

        #[unsafe(method(redoAnnotation:))]
        fn redo_annotation(&self, _sender: &AnyObject) {
            send(SysCmd::RedoAnnotation);
        }

        #[unsafe(method(saveAnnotatedPdf:))]
        fn save_annotated_pdf(&self, _sender: &AnyObject) {
            send(SysCmd::SaveAnnotatedPdf);
        }

        #[unsafe(method(importSkimNotes:))]
        fn import_skim_notes(&self, _sender: &AnyObject) {
            send(SysCmd::ImportSkimNotes);
        }

        #[unsafe(method(togglePageEditor:))]
        fn toggle_page_editor(&self, _sender: &AnyObject) {
            send(SysCmd::TogglePageEditor);
        }

        #[unsafe(method(prevPage:))]
        fn prev_page(&self, _sender: &AnyObject) {
            send(SysCmd::Prev);
        }

        #[unsafe(method(nextPage:))]
        fn next_page(&self, _sender: &AnyObject) {
            send(SysCmd::Next);
        }

        #[unsafe(method(firstPage:))]
        fn first_page(&self, _sender: &AnyObject) {
            send(SysCmd::First);
        }

        #[unsafe(method(lastPage:))]
        fn last_page(&self, _sender: &AnyObject) {
            send(SysCmd::Last);
        }

        #[unsafe(method(zoomIn:))]
        fn zoom_in(&self, _sender: &AnyObject) {
            send(SysCmd::ZoomIn);
        }

        #[unsafe(method(zoomOut:))]
        fn zoom_out(&self, _sender: &AnyObject) {
            send(SysCmd::ZoomOut);
        }

        #[unsafe(method(zoomReset:))]
        fn zoom_reset(&self, _sender: &AnyObject) {
            send(SysCmd::ZoomReset);
        }

        #[unsafe(method(zoomToPercent:))]
        fn zoom_to_percent(&self, sender: &AnyObject) {
            let item: &NSMenuItem =
                unsafe { &*(sender as *const AnyObject as *const NSMenuItem) };
            send(SysCmd::ZoomPercent(item.tag()));
        }

        #[unsafe(method(toggleFitWidth:))]
        fn toggle_fit_width(&self, _sender: &AnyObject) {
            send(SysCmd::FitWidth);
        }

        #[unsafe(method(singlePageView:))]
        fn single_page_view(&self, _sender: &AnyObject) {
            send(SysCmd::Single);
        }

        #[unsafe(method(continuousView:))]
        fn continuous_view(&self, _sender: &AnyObject) {
            send(SysCmd::Continuous);
        }

        #[unsafe(method(startPresentation:))]
        fn start_presentation(&self, _sender: &AnyObject) {
            send(SysCmd::Presentation);
        }

        #[unsafe(method(startPresentationFromBeginning:))]
        fn start_presentation_from_beginning(&self, _sender: &AnyObject) {
            send(SysCmd::PresentationFromBeginning);
        }

        #[unsafe(method(checkUpdates:))]
        fn check_updates(&self, _sender: &AnyObject) {
            send(SysCmd::CheckUpdates);
        }

        #[unsafe(method(openSettings:))]
        fn open_settings(&self, _sender: &AnyObject) {
            send(SysCmd::Settings);
        }
    }
);

extern_conformance!(
    unsafe impl NSObjectProtocol for MenuTarget {}
);

/// AppKit 调用 `application:openURLs:` 时的实现。
///
/// winit 的 delegate 类是依赖内部类型，无法在源码中实现其协议；这里在 event loop
/// 创建后给该类补一个 Objective-C 方法。只扩展类、不替换 delegate，因此 winit 的
/// applicationDidFinishLaunching 等生命周期回调保持不变。
unsafe extern "C-unwind" fn application_open_urls(
    _delegate: &AnyObject,
    _sel: Sel,
    _application: &AnyObject,
    urls: &AnyObject,
) {
    let count: usize = unsafe { msg_send![urls, count] };
    let mut paths = Vec::with_capacity(count);
    for i in 0..count {
        let url: *mut AnyObject = unsafe { msg_send![urls, objectAtIndex: i] };
        if url.is_null() {
            continue;
        }
        let path: *mut AnyObject = unsafe { msg_send![url, path] };
        if path.is_null() {
            continue;
        }
        let text = unsafe { (&*(path as *const NSString)).to_string() };
        if !text.is_empty() {
            paths.push(text);
        }
    }
    enqueue_open_paths(paths);
}

/// 兼容 AppKit 在应用已运行时使用的旧式批量文件入口。
unsafe extern "C-unwind" fn application_open_files(
    _delegate: &AnyObject,
    _sel: Sel,
    application: &AnyObject,
    filenames: &AnyObject,
) {
    let count: usize = unsafe { msg_send![filenames, count] };
    let mut paths = Vec::with_capacity(count);
    for i in 0..count {
        let path: *mut AnyObject = unsafe { msg_send![filenames, objectAtIndex: i] };
        if !path.is_null() {
            let text = unsafe { (&*(path as *const NSString)).to_string() };
            if !text.is_empty() {
                paths.push(text);
            }
        }
    }
    enqueue_open_paths(paths);
    // NSApplicationDelegateReplySuccess = 0。openFiles: 要求 delegate 显式回复。
    unsafe {
        let _: () = msg_send![application, replyToOpenOrPrint: 0isize];
    }
}

/// 路径是否可交付给应用：非空、存在、扩展名受支持。
/// `application:openFile:` 的返回值须如实反映是否接受，否则 LaunchServices
/// 会认为交付成功而不再尝试其它处理器或回退路径。
fn deliverable_path(text: &str) -> bool {
    !text.is_empty() && crate::document::is_supported_file(std::path::Path::new(text))
}

/// 兼容系统回退到单文件 selector 的情况；返回 YES 表示已接受。
unsafe extern "C-unwind" fn application_open_file(
    _delegate: &AnyObject,
    _sel: Sel,
    _application: &AnyObject,
    filename: &AnyObject,
) -> Bool {
    let text = unsafe { (&*(filename as *const AnyObject as *const NSString)).to_string() };
    if !deliverable_path(&text) {
        return Bool::NO;
    }
    enqueue_open_paths(vec![text]);
    Bool::YES
}

fn enqueue_open_paths(paths: Vec<String>) {
    if paths.is_empty() {
        return;
    }
    // 三个文件打开 selector 可能被系统依次调用；同一批路径在短时间窗内只投递一次。
    let canonical: Vec<std::path::PathBuf> = paths
        .iter()
        .map(|p| std::fs::canonicalize(p).unwrap_or_else(|_| std::path::PathBuf::from(p)))
        .collect();
    let now = std::time::Instant::now();
    let mut last = recover_lock(LAST_DELIVERY.lock());
    let is_duplicate = last
        .0
        .is_some_and(|at| now.duration_since(at) < std::time::Duration::from_secs(1))
        && last.1 == canonical;
    if is_duplicate {
        log::debug!("忽略重复的文件打开投递（{} 个文件）", paths.len());
        return;
    }
    last.0 = Some(now);
    last.1 = canonical;
    drop(last);

    log::info!("收到 Finder 打开请求：{} 个文件", paths.len());
    send(SysCmd::OpenFiles(paths));
}

/// 为 winit 的 `NSApplicationDelegate` 安装 Finder/LaunchServices 文件打开入口。
/// 必须在 winit event loop 创建后、`run_app` 之前调用。
pub fn install_file_open_handlers() {
    let class_name = CString::new("WinitApplicationDelegate").unwrap();
    let cls = AnyClass::get(&class_name).expect("winit delegate 类尚未注册");
    unsafe fn add(cls: &AnyClass, selector: Sel, implementation: *const (), types: &str) {
        let types = CString::new(types).unwrap();
        let imp: Imp = unsafe { std::mem::transmute(implementation) };
        let added = unsafe {
            objc2::ffi::class_addMethod(
                cls as *const AnyClass as *mut AnyClass,
                selector,
                imp,
                types.as_ptr(),
            )
        };
        if !bool::from(added) {
            // 宿主框架可能已提供该方法；降级为日志，避免启动即 panic
            log::error!("无法为 winit delegate 安装 {selector:?}，文件打开事件可能无法接收");
        }
    }
    // objc2 的 Bool 在 aarch64-apple 上是 C99 _Bool（编码 B），
    // 在 x86_64-apple 上是 signed char（编码 c），不能一律硬编码 "c"。
    #[cfg(target_arch = "aarch64")]
    const OPEN_FILE_TYPES: &str = "B@:@@";
    #[cfg(not(target_arch = "aarch64"))]
    const OPEN_FILE_TYPES: &str = "c@:@@";

    unsafe {
        add(
            cls,
            objc2::sel!(application:openURLs:),
            application_open_urls as *const (),
            "v@:@@",
        );
        add(
            cls,
            objc2::sel!(application:openFiles:),
            application_open_files as *const (),
            "v@:@@",
        );
        add(
            cls,
            objc2::sel!(application:openFile:),
            application_open_file as *const (),
            OPEN_FILE_TYPES,
        );
    }
}

// 实时缩放监听：macOS 拖拽缩放时窗口运行在 modal tracking run loop，自定义
// NSWindow 样式（FullSizeContentView + MovableByWindowBackground）会干扰 winit 的
// resize→repaint 链路，导致缩放期间不重绘、内容被 Core Animation 拉伸，松手才跳变。
// 这里用 Cocoa 的 NSWindowDidResizeNotification 在每一步缩放时直接 request_repaint，
// 该通知在 tracking 模式下也会持续派发，从而强制 egui 同步重绘、不再拉伸。
define_class!(
    #[unsafe(super(NSObject))]
    #[thread_kind = MainThreadOnly]
    #[name = "SmartPDFResizeWatcher"]
    pub struct ResizeWatcher;

    impl ResizeWatcher {
        #[unsafe(method(windowDidResize:))]
        fn window_did_resize(&self, _note: &AnyObject) {
            if let Some(ctx) = CTX.get() {
                ctx.request_repaint();
            }
        }

        #[unsafe(method(windowWillStartLiveResize:))]
        fn window_will_start_live_resize(&self, _note: &AnyObject) {
            LIVE_RESIZE.store(true, Ordering::Relaxed);
            if let Some(ctx) = CTX.get() {
                ctx.request_repaint();
            }
        }

        #[unsafe(method(windowDidEndLiveResize:))]
        fn window_did_end_live_resize(&self, _note: &AnyObject) {
            LIVE_RESIZE.store(false, Ordering::Relaxed);
            if let Some(ctx) = CTX.get() {
                ctx.request_repaint();
            }
        }
    }
);

extern_conformance!(
    unsafe impl NSObjectProtocol for ResizeWatcher {}
);

thread_local! {
    /// 菜单项下标仅对应本次构建时的路径，点击后不再重新加载历史记录。
    static RECENT_PATHS: RefCell<Vec<std::path::PathBuf>> = const { RefCell::new(Vec::new()) };
    /// 保持菜单目标对象存活（菜单 item 对 target 是弱引用）。
    static TARGET: RefCell<Option<Retained<MenuTarget>>> = const { RefCell::new(None) };
    /// 保持 Dock 图标存活（AppKit 对 applicationIconImage 是弱引用，不保活会回退黑白）。
    static DOCK_ICON: RefCell<Option<Retained<NSImage>>> = const { RefCell::new(None) };
    /// 保持 resize 监听对象存活（NSNotificationCenter 不持有 observer）。
    static WATCHER: RefCell<Option<Retained<ResizeWatcher>>> = const { RefCell::new(None) };
    /// 双击缩放前的窗口 frame：再次双击还原（等价原生 zoom 的记忆行为）。
    static ZOOM_RESTORE: RefCell<Option<(f64, f64, f64, f64)>> = const { RefCell::new(None) };
}

impl MenuTarget {
    fn new() -> Retained<Self> {
        unsafe {
            let mtm = MainThreadMarker::new_unchecked();
            let this = mtm.alloc::<Self>().set_ivars(());
            msg_send![super(this), init]
        }
    }
}

/// 设置 Dock 栏图标：使用与窗口图标、`.app` 图标同源的内嵌 PNG。
///
/// 须在窗口创建后调用（见 `app.rs` 的首帧调用）：eframe/winit 建窗时会写入
/// 自己的图标，早于建窗设置会被覆盖。
pub fn set_dock_icon() {
    let mtm = unsafe { MainThreadMarker::new_unchecked() };
    let data = NSData::with_bytes(crate::icon::ICON_PNG);
    let Some(img) = NSImage::initWithData(mtm.alloc::<NSImage>(), &data) else {
        log::warn!("Dock 图标解码失败");
        return;
    };
    // 保活强引用，防止 AppKit 弱引用导致图标失效回退为黑白
    let _ = DOCK_ICON.with(|d| d.borrow_mut().replace(img.clone()));
    let app = NSApplication::sharedApplication(mtm);
    unsafe {
        app.setApplicationIconImage(Some(&img));
    }
    log::info!("已设置 Dock 图标");
}

/// 把内容视图延伸到标题栏区域，让 egui 顶部面板（标签栏）能与左上的红黄绿
/// 三色按钮同处一行（macOS "unified titlebar" 效果，类似 Safari 标签栏）。
///
/// 注意：eframe 0.36 的 winit 集成**不会**把 `ViewportBuilder::with_fullsize_content_view`
/// 转发给原生窗口，直接设 `with_fullsize_content_view(true)` 无效（且会让标签栏被遮挡）。
/// 因此这里用 objc2 直接设置 NSWindow 样式。
///
/// 须在窗口创建后调用（见 `app.rs` 的首帧调用）。
pub fn setup_unified_titlebar() {
    let mtm = unsafe { MainThreadMarker::new_unchecked() };
    let app = NSApplication::sharedApplication(mtm);
    let windows = app.windows();
    // resize 监听对象：整个生命周期保活（NSNotificationCenter 不持有 observer）
    let watcher = WATCHER.with(|w| {
        let mut g = w.borrow_mut();
        if g.is_none() {
            let obj = unsafe {
                let m = mtm.alloc::<ResizeWatcher>().set_ivars(());
                msg_send![super(m), init]
            };
            *g = Some(obj);
        }
        g.as_ref().unwrap().clone()
    });
    let center = NSNotificationCenter::defaultCenter();
    for window in windows.iter() {
        // 标题栏透明：egui 内容能透到标题栏之下
        window.setTitlebarAppearsTransparent(true);
        // 隐藏原生标题文字（标签栏承担标题角色）
        window.setTitleVisibility(NSWindowTitleVisibility::Hidden);
        // 内容延伸到整窗（含标题栏区域）
        let mask = window.styleMask();
        window.setStyleMask(mask | NSWindowStyleMask::FullSizeContentView);
        // 注意：不再用 setMovableByWindowBackground(true) —— 那会让整个窗口背景都能拖动，
        // 导致拖动「设置」窗口、滚动条时整个窗体跟着移动。窗口拖动改由 egui 在标签栏
        // 区域检测后发 ViewportCommand::StartDrag（见 app.rs::tabs_panel）。
        // 实时缩放：开始/结束维护 LIVE_RESIZE 标志（ui() 据此连续重绘），
        // 每一步缩放也都请求一次重绘，避免内容被 Core Animation 拉伸后跳变
        unsafe {
            center.addObserver_selector_name_object(
                watcher.as_ref(),
                objc2::sel!(windowDidResize:),
                Some(NSWindowDidResizeNotification),
                Some(window.as_ref()),
            );
            center.addObserver_selector_name_object(
                watcher.as_ref(),
                objc2::sel!(windowWillStartLiveResize:),
                Some(NSWindowWillStartLiveResizeNotification),
                Some(window.as_ref()),
            );
            center.addObserver_selector_name_object(
                watcher.as_ref(),
                objc2::sel!(windowDidEndLiveResize:),
                Some(NSWindowDidEndLiveResizeNotification),
                Some(window.as_ref()),
            );
        }
    }
    log::info!("已启用统一标题栏");
}

/// 红绿黄三色按钮（红圆）中心相对窗口顶部的 y 坐标（点）。
///
/// 不同窗口样式下标题栏高度不同，硬编码会把 tab 栏与按钮错开；这里运行时
/// 直接读取原生 close 按钮的 frame，让 egui 标签栏据此垂直对齐。
pub fn titlebar_button_center_y() -> f32 {
    let mtm = unsafe { MainThreadMarker::new_unchecked() };
    let Some(win) = NSApplication::sharedApplication(mtm).keyWindow() else {
        return 14.0;
    };
    let Some(btn) = win.standardWindowButton(NSWindowButton::CloseButton) else {
        return 14.0;
    };
    let f = btn.frame();
    let cy = (f.origin.y + f.size.height / 2.0) as f32;
    log::info!(
        "标题栏按钮中心 y = {cy:.1}（标签栏上边距将设为 {:.1}）",
        cy - 14.0
    );
    cy
}

/// 双击标题栏缩放（zoom）：等价 macOS 原生双击缩放，但用 **Core Animation 异步驱动**
/// 而非阻塞式 `zoom:` 动画。
///
/// 原生 `zoom:` 的动画在主线程以阻塞 modal 循环逐帧 setFrame，卡住 eframe 事件循环，
/// 动画期间 egui 不重绘，旧内容被 Core Animation 整体拉伸（文字、标签高度都变形）。
/// 这里改用 `NSAnimationContext` + `animator`：异步动画逐帧改变窗口尺寸，每步派发
/// `windowDidResize`（已注册的 ResizeWatcher 会 request_repaint），egui 在动画每一步
/// 都按新尺寸重排——文字字号、标签高度恒定，仅标签宽度逐帧自适应，平滑无拉伸。
pub fn zoom_key_window() {
    let mtm = unsafe { MainThreadMarker::new_unchecked() };
    let Some(win) = NSApplication::sharedApplication(mtm).keyWindow() else {
        return;
    };
    // 目标 frame：已放大→还原保存值；否则→屏幕可见区（并记录当前 frame 供还原）
    let cur = win.frame();
    let cur_tuple = (cur.origin.x, cur.origin.y, cur.size.width, cur.size.height);
    // 先只读判断是否有可还原值；确认需要屏幕时才取用，避免提前 return 丢失还原 frame。
    let has_saved = ZOOM_RESTORE.with(|z| z.borrow().is_some());
    let (tx, ty, tw, th) = if has_saved {
        ZOOM_RESTORE.with(|z| z.borrow_mut().take()).unwrap()
    } else {
        let Some(screen) = win.screen().or_else(|| NSScreen::mainScreen(mtm)) else {
            return;
        };
        let f = screen.visibleFrame();
        ZOOM_RESTORE.with(|z| *z.borrow_mut() = Some(cur_tuple));
        (f.origin.x, f.origin.y, f.size.width, f.size.height)
    };

    // 异步动画：animator 代理让 setFrame 走 Core Animation（不阻塞事件循环）
    let block = block2::RcBlock::new(move |ctx: NonNull<NSAnimationContext>| {
        let ctx = unsafe { ctx.as_ref() };
        ctx.setDuration(0.25);
        let animator: *mut AnyObject = unsafe { msg_send![&win, animator] };
        let frame = NSRect::new(NSPoint::new(tx, ty), NSSize::new(tw, th));
        let _: () = unsafe { msg_send![animator, setFrame: frame, display: true] };
    });
    NSAnimationContext::runAnimationGroup(&block);
    log::info!(
        "zoom 动画：({:.0},{:.0} {:.0}x{:.0}) → ({tx:.0},{ty:.0} {tw:.0}x{th:.0})",
        cur.origin.x,
        cur.origin.y,
        cur.size.width,
        cur.size.height
    );
}

/// 安装系统菜单栏（在 egui 应用启动后调用一次，主线程）。
/// 菜单项定义。用数据表描述整个菜单栏，避免逐条 addItem 样板。
enum MenuEntry {
    /// 普通动作项：`Some(target)` 表示由本应用处理，`None` 走 AppKit 响应链。
    Action {
        title: &'static str,
        selector: &'static str,
        key: &'static str,
        app_action: bool,
    },
    /// 带修饰键的动作项。
    Mods {
        title: &'static str,
        selector: &'static str,
        key: &'static str,
        app_action: bool,
        mods: NSEventModifierFlags,
    },
    /// 带 tag 的动作项（缩放百分比）。
    Tagged {
        title: String,
        selector: &'static str,
        key: &'static str,
        tag: isize,
    },
    /// 「最近打开」子菜单，内容在 install() 时从磁盘读取。
    RecentSubmenu,
    Separator,
}

const COMMAND: NSEventModifierFlags = NSEventModifierFlags::Command;
const COMMAND_SHIFT: NSEventModifierFlags =
    NSEventModifierFlags::Command.union(NSEventModifierFlags::Shift);
const COMMAND_OPTION: NSEventModifierFlags =
    NSEventModifierFlags::Command.union(NSEventModifierFlags::Option);

/// 整个菜单栏的静态定义。顺序即显示顺序。
fn menu_definitions() -> Vec<(&'static str, Vec<MenuEntry>)> {
    use MenuEntry::*;
    // 批注撤销/重做的键盘事件由 egui 处理，使文本框保留自身的编辑历史。
    // 演示：⌘↩ 从当前页；⇧⌘↩ 从头开始（Return 键的 keyEquivalent 是 "\r"）。
    vec![
        (
            "SmartPDF Pro",
            vec![
                Action {
                    title: "关于 SmartPDF Pro",
                    selector: "orderFrontStandardAboutPanel:",
                    key: "",
                    app_action: false,
                },
                Action {
                    title: "检查更新…",
                    selector: "checkUpdates:",
                    key: "",
                    app_action: true,
                },
                Action {
                    title: "字体设置…",
                    selector: "openSettings:",
                    key: ",",
                    app_action: true,
                },
                Separator,
                // 系统隐藏动作走 AppKit 响应链；退出先交给阅读器检查未保存的批注。
                Action {
                    title: "隐藏 SmartPDF Pro",
                    selector: "hide:",
                    key: "h",
                    app_action: false,
                },
                Mods {
                    title: "隐藏其他",
                    selector: "hideOtherApplications:",
                    key: "h",
                    app_action: false,
                    mods: COMMAND_OPTION,
                },
                Action {
                    title: "全部显示",
                    selector: "unhideAllApplications:",
                    key: "",
                    app_action: false,
                },
                Separator,
                Action {
                    title: "退出 SmartPDF Pro",
                    selector: "quitApplication:",
                    key: "q",
                    app_action: true,
                },
            ],
        ),
        (
            "文件",
            vec![
                Action {
                    title: "打开…",
                    selector: "openDocument:",
                    key: "o",
                    app_action: true,
                },
                RecentSubmenu,
                Mods {
                    title: "另存为 PDF 副本…",
                    selector: "saveAnnotatedPdf:",
                    key: "s",
                    app_action: true,
                    mods: COMMAND_SHIFT,
                },
                Action {
                    title: "打印…",
                    selector: "printDocument:",
                    key: "p",
                    app_action: true,
                },
                Mods {
                    title: "打印预览…",
                    selector: "printPreviewDocument:",
                    key: "p",
                    app_action: true,
                    mods: COMMAND_OPTION,
                },
                Action {
                    title: "关闭",
                    selector: "closeDocument:",
                    key: "w",
                    app_action: true,
                },
                Separator,
                Action {
                    title: "退出",
                    selector: "quitApplication:",
                    key: "",
                    app_action: true,
                },
            ],
        ),
        (
            "批注",
            vec![
                Action {
                    title: "批注列表",
                    selector: "toggleAnnotations:",
                    key: "",
                    app_action: true,
                },
                Action {
                    title: "添加便笺",
                    selector: "addAnnotationNote:",
                    key: "",
                    app_action: true,
                },
                Action {
                    title: "绘制矩形框",
                    selector: "addAnnotationRectangle:",
                    key: "",
                    app_action: true,
                },
                Action {
                    title: "选择文字",
                    selector: "selectPdfText:",
                    key: "",
                    app_action: true,
                },
                Action {
                    title: "高亮文字",
                    selector: "addAnnotationHighlight:",
                    key: "",
                    app_action: true,
                },
                Action {
                    title: "添加下划线",
                    selector: "addAnnotationUnderline:",
                    key: "",
                    app_action: true,
                },
                Action {
                    title: "添加删除线",
                    selector: "addAnnotationStrikeOut:",
                    key: "",
                    app_action: true,
                },
                Action {
                    title: "自由画笔",
                    selector: "addAnnotationInk:",
                    key: "",
                    app_action: true,
                },
                Action {
                    title: "添加文本框",
                    selector: "addAnnotationFreeText:",
                    key: "",
                    app_action: true,
                },
                Separator,
                Action {
                    title: "导入 Skim 批注…",
                    selector: "importSkimNotes:",
                    key: "",
                    app_action: true,
                },
                Action {
                    title: "撤销批注操作",
                    selector: "undoAnnotation:",
                    key: "",
                    app_action: true,
                },
                Action {
                    title: "重做批注操作",
                    selector: "redoAnnotation:",
                    key: "",
                    app_action: true,
                },
            ],
        ),
        (
            "页面",
            vec![Action {
                title: "管理页面…",
                selector: "togglePageEditor:",
                key: "",
                app_action: true,
            }],
        ),
        (
            "视图",
            vec![
                Action {
                    title: "单页",
                    selector: "singlePageView:",
                    key: "",
                    app_action: true,
                },
                Action {
                    title: "连续显示页面",
                    selector: "continuousView:",
                    key: "",
                    app_action: true,
                },
                Separator,
                Action {
                    title: "统一页宽",
                    selector: "toggleFitWidth:",
                    key: "",
                    app_action: true,
                },
                Separator,
                Mods {
                    title: "从当前页开始放映  ⌘↩",
                    selector: "startPresentation:",
                    key: "\r",
                    app_action: true,
                    mods: COMMAND,
                },
                Mods {
                    title: "从头开始放映  ⇧⌘↩",
                    selector: "startPresentationFromBeginning:",
                    key: "\r",
                    app_action: true,
                    mods: COMMAND_SHIFT,
                },
            ],
        ),
        (
            "前往",
            vec![
                Action {
                    title: "下一页",
                    selector: "nextPage:",
                    key: "",
                    app_action: true,
                },
                Action {
                    title: "上一页",
                    selector: "prevPage:",
                    key: "",
                    app_action: true,
                },
                Separator,
                Action {
                    title: "首页",
                    selector: "firstPage:",
                    key: "",
                    app_action: true,
                },
                Action {
                    title: "末页",
                    selector: "lastPage:",
                    key: "",
                    app_action: true,
                },
            ],
        ),
        (
            "缩放",
            vec![
                Action {
                    title: "适应宽度",
                    selector: "toggleFitWidth:",
                    key: "",
                    app_action: true,
                },
                Action {
                    title: "实际大小",
                    selector: "zoomReset:",
                    key: "0",
                    app_action: true,
                },
                Separator,
                Action {
                    title: "放大",
                    selector: "zoomIn:",
                    key: "+",
                    app_action: true,
                },
                Action {
                    title: "缩小",
                    selector: "zoomOut:",
                    key: "-",
                    app_action: true,
                },
                Separator,
            ]
            .into_iter()
            .chain([200isize, 150, 125, 100, 75, 50].map(|pct| Tagged {
                title: format!("{pct}%"),
                selector: "zoomToPercent:",
                key: "",
                tag: pct,
            }))
            .collect(),
        ),
        (
            // 标准 macOS 窗口管理动作走响应链落到 key window，由 AppKit 处理。
            "窗口",
            vec![
                Action {
                    title: "最小化",
                    selector: "performMiniaturize:",
                    key: "m",
                    app_action: false,
                },
                Mods {
                    title: "最小化并缩放",
                    selector: "performMiniaturize:",
                    key: "m",
                    app_action: false,
                    mods: COMMAND_OPTION,
                },
                Action {
                    title: "缩放",
                    selector: "performZoom:",
                    key: "",
                    app_action: false,
                },
                Action {
                    title: "全部置于前层",
                    selector: "arrangeInFront:",
                    key: "",
                    app_action: false,
                },
            ],
        ),
    ]
}

/// 重新构建菜单栏（打开新文档后刷新「最近打开」子菜单）。
pub fn refresh() {
    install();
}

pub fn install() {
    let mtm = unsafe { MainThreadMarker::new_unchecked() };
    let target = MenuTarget::new();
    let _ = TARGET.with(|t| t.borrow_mut().replace(target.clone()));
    let app = NSApplication::sharedApplication(mtm);
    // Finder 文件打开入口已在 main() 中扩展到 winit 的 delegate 上。
    let menu_bar = NSMenu::new(mtm);

    for (title, entries) in menu_definitions() {
        let menu = NSMenu::new(mtm);
        for entry in entries {
            let item = match entry {
                MenuEntry::Action {
                    title,
                    selector,
                    key,
                    app_action,
                } => menu_item(mtm, app_action.then_some(&target), title, selector, key),
                MenuEntry::Mods {
                    title,
                    selector,
                    key,
                    app_action,
                    mods,
                } => menu_item_mods(
                    mtm,
                    app_action.then_some(&target),
                    title,
                    selector,
                    key,
                    mods,
                ),
                MenuEntry::Tagged {
                    title,
                    selector,
                    key,
                    tag,
                } => menu_item_tag(mtm, Some(&target), &title, selector, key, tag),
                MenuEntry::RecentSubmenu => {
                    let submenu = NSMenu::new(mtm);
                    let recent = crate::recent::load();
                    RECENT_PATHS.with(|paths| paths.replace(recent.clone()));
                    if recent.is_empty() {
                        let placeholder = NSMenuItem::new(mtm);
                        placeholder.setTitle(&NSString::from_str("（暂无记录）"));
                        placeholder.setEnabled(false);
                        submenu.addItem(&placeholder);
                    } else {
                        for (index, path) in recent.iter().enumerate() {
                            let title = path
                                .file_name()
                                .map(|name| name.to_string_lossy().into_owned())
                                .unwrap_or_else(|| path.to_string_lossy().into_owned());
                            let item = menu_item_tag(
                                mtm,
                                Some(&target),
                                &title,
                                "openRecent:",
                                "",
                                index as isize,
                            );
                            item.setToolTip(Some(&NSString::from_str(&path.to_string_lossy())));
                            submenu.addItem(&item);
                        }
                    }
                    let holder = NSMenuItem::new(mtm);
                    holder.setTitle(&NSString::from_str("最近打开"));
                    holder.setSubmenu(Some(&submenu));
                    holder
                }
                MenuEntry::Separator => NSMenuItem::separatorItem(mtm),
            };
            menu.addItem(&item);
        }
        menu_bar.addItem(&top_menu(mtm, title, &menu));
    }

    app.setMainMenu(Some(&menu_bar));
}

fn menu_item(
    mtm: MainThreadMarker,
    target: Option<&MenuTarget>,
    title: &str,
    selector: &str,
    key: &str,
) -> Retained<NSMenuItem> {
    menu_item_tag(mtm, target, title, selector, key, 0)
}

/// 创建带自定义修饰键的菜单项（如 ⇧⌘ 组合快捷键）。
fn menu_item_mods(
    mtm: MainThreadMarker,
    target: Option<&MenuTarget>,
    title: &str,
    selector: &str,
    key: &str,
    mods: NSEventModifierFlags,
) -> Retained<NSMenuItem> {
    let item = menu_item(mtm, target, title, selector, key);
    item.setKeyEquivalentModifierMask(mods);
    item
}

fn menu_item_tag(
    mtm: MainThreadMarker,
    target: Option<&MenuTarget>,
    title: &str,
    selector: &str,
    key: &str,
    tag: isize,
) -> Retained<NSMenuItem> {
    let sel = CString::new(selector).unwrap();
    unsafe {
        let item = NSMenuItem::initWithTitle_action_keyEquivalent(
            mtm.alloc::<NSMenuItem>(),
            &NSString::from_str(title),
            Some(Sel::register(&sel)),
            &NSString::from_str(key),
        );
        item.setTag(tag);
        if let Some(t) = target {
            let _: () = msg_send![&item, setTarget: t];
        }
        item
    }
}

fn top_menu(mtm: MainThreadMarker, title: &str, submenu: &NSMenu) -> Retained<NSMenuItem> {
    let item = NSMenuItem::new(mtm);
    item.setTitle(&NSString::from_str(title));
    item.setSubmenu(Some(submenu));
    item
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn deliverable_path_rejects_empty_missing_and_unsupported_files() {
        assert!(!deliverable_path(""));
        assert!(!deliverable_path("/definitely/not/a/real/file.pdf"));
        // 存在但扩展名不受支持
        assert!(!deliverable_path(concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/README.md"
        )));
    }

    #[test]
    fn deliverable_path_accepts_supported_files() {
        assert!(deliverable_path(concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/samples/demo.pdf"
        )));
        assert!(deliverable_path(concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/samples/sample.ofd"
        )));
    }

    #[test]
    fn supported_extension_check_is_case_insensitive() {
        // 扩展名匹配部分与文件系统无关，单独验证大小写不敏感。
        let ext_supported = |ext: &str| {
            crate::document::SUPPORTED_EXTENSIONS
                .iter()
                .any(|supported| ext.eq_ignore_ascii_case(supported))
        };
        assert!(ext_supported("PDF"));
        assert!(ext_supported("OfD"));
        assert!(!ext_supported("md"));
    }
}
