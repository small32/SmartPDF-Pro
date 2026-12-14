//! GitHub 正式版更新。启动时仅检查，下载和安装分别由用户触发。
mod install;
mod release;

use egui::{Color32, Context};
use release::{Release, Transfer};
use serde::{Deserialize, Serialize};
use std::{
    path::PathBuf,
    sync::{
        Arc,
        atomic::Ordering,
        mpsc::{self, Receiver},
    },
    time::Duration,
};

fn record(message: &str) {
    use std::io::Write;
    let Some(home) = std::env::var_os("HOME") else {
        return;
    };
    let dir = PathBuf::from(home).join("Library/Logs/SmartPDF Pro");
    if std::fs::create_dir_all(&dir).is_ok()
        && let Ok(mut file) = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(dir.join("update.log"))
    {
        let stamp = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap_or_default()
            .as_secs();
        let _ = writeln!(file, "{stamp} {message}");
    }
}

fn run_checked(mut command: std::process::Command, failure: &str) -> Result<(), String> {
    let mut child = command.spawn().map_err(|e| format!("{failure}：{e}"))?;
    let start = std::time::Instant::now();
    loop {
        match child.try_wait() {
            Ok(Some(status)) => {
                return if status.success() {
                    Ok(())
                } else {
                    Err(failure.into())
                };
            }
            Ok(None) if start.elapsed() < Duration::from_secs(30) => {
                std::thread::sleep(Duration::from_millis(50))
            }
            _ => {
                let _ = child.kill();
                let _ = child.wait();
                return Err(format!("{failure}（超时或进程异常）"));
            }
        }
    }
}

#[derive(Serialize, Deserialize)]
#[serde(default)]
struct Preferences {
    startup: bool,
    online: bool,
    ignored: Option<String>,
}
impl Default for Preferences {
    fn default() -> Self {
        Self {
            startup: true,
            online: true,
            ignored: None,
        }
    }
}
fn config() -> Option<PathBuf> {
    Some(
        PathBuf::from(std::env::var_os("HOME")?)
            .join("Library/Application Support/SmartPDF Pro/updates.json"),
    )
}
impl Preferences {
    fn save(&self) -> Result<(), String> {
        let path = config().ok_or("找不到配置目录")?;
        let parent = path.parent().unwrap();
        std::fs::create_dir_all(parent).map_err(|e| e.to_string())?;
        let mut file = tempfile::NamedTempFile::new_in(parent).map_err(|e| e.to_string())?;
        serde_json::to_writer(&mut file, self).map_err(|e| e.to_string())?;
        file.persist(path).map_err(|e| e.to_string())?;
        Ok(())
    }
}

enum ResultData {
    Checked(Option<Release>),
    Prepared(release::SignedArchive),
}
struct Job {
    thread: Option<std::thread::JoinHandle<()>>,
    automatic: bool,
    download: bool,
    transfer: Arc<Transfer>,
    rx: Receiver<Result<ResultData, String>>,
}
impl Drop for Job {
    fn drop(&mut self) {
        self.transfer.cancel.store(true, Ordering::Relaxed);
        if let Some(handle) = self.thread.take() {
            let _ = handle.join();
        }
    }
}

#[derive(Default)]
pub struct Updates {
    pub visible: bool,
    installer: Option<std::thread::JoinHandle<Result<(), String>>>,
    location: std::sync::OnceLock<Result<PathBuf, String>>,
    confirmation: bool,
    first_frame: Option<u64>,
    notice: Option<(bool, String)>,
    prefs: Preferences,
    job: Option<Job>,
    release: Option<Release>,
    staged: Option<release::SignedArchive>,
    error: Option<String>,
    current: bool,
}

impl Drop for Updates {
    fn drop(&mut self) {
        self.shutdown();
    }
}

impl Updates {
    pub fn startup(&mut self, ctx: &Context) {
        #[cfg(target_os = "macos")]
        let _ = std::thread::Builder::new()
            .name("update-cleanup".into())
            .spawn(install::clean_interrupted);
        self.confirmation =
            std::env::var("SMARTPDF_UPDATE_CONFIRM").as_deref() == Ok(env!("CARGO_PKG_VERSION"));
        self.prefs = config()
            .and_then(|p| std::fs::read(p).ok())
            .and_then(|b| serde_json::from_slice(&b).ok())
            .unwrap_or_default();
        if self.prefs.startup {
            self.start(ctx, true, None);
        }
    }

    pub fn take_notice(&mut self) -> Option<(bool, String)> {
        self.notice.take()
    }

    pub fn shutdown(&mut self) {
        self.job.take();
        self.staged.take();
        if let Some(thread) = self.installer.take() {
            let _ = thread.join();
        }
    }

    pub fn installation_frame(&mut self, ctx: &Context) -> bool {
        if self.confirmation {
            let first = *self.first_frame.get_or_insert(ctx.cumulative_frame_nr());
            if ctx.cumulative_frame_nr() > first {
                use std::io::Write;
                let _ = writeln!(
                    std::io::stdout(),
                    "SmartPDF-ready-{}",
                    env!("CARGO_PKG_VERSION")
                );
                self.confirmation = false;
            } else {
                ctx.request_repaint();
            }
        }
        let Some(thread) = &self.installer else {
            return false;
        };
        if thread.is_finished() {
            match self
                .installer
                .take()
                .unwrap()
                .join()
                .unwrap_or_else(|_| Err("更新安装线程异常退出".into()))
            {
                Ok(()) => {
                    ctx.send_viewport_cmd(egui::ViewportCommand::Close);
                    return true;
                }
                Err(error) => {
                    self.visible = true;
                    self.error = Some(error);
                    return false;
                }
            }
        }
        if ctx.input(|i| i.viewport().close_requested()) {
            ctx.send_viewport_cmd(egui::ViewportCommand::CancelClose);
        }
        egui::Modal::new(egui::Id::new("update-installing")).show(ctx, |ui| {
            ui.spinner();
            ui.label("正在校验、安装并等待新版启动，请稍候…");
        });
        ctx.request_repaint_after(Duration::from_millis(100));
        true
    }

    fn install(&mut self, ctx: &Context, release: Release) {
        let Some(archive) = self.staged.take() else {
            return;
        };
        self.error = None;
        match std::thread::Builder::new()
            .name("update-install".into())
            .spawn(move || {
                record(&format!("开始安装 {}", release.version));
                let result = install::install(archive, &release);
                record(
                    result
                        .as_ref()
                        .err()
                        .map_or("新版启动已确认", String::as_str),
                );
                result
            }) {
            Ok(thread) => {
                self.installer = Some(thread);
                ctx.request_repaint();
            }
            Err(e) => self.error = Some(e.to_string()),
        }
    }

    pub fn manual(&mut self, ctx: &Context) {
        self.visible = true;
        if let Some(job) = &mut self.job {
            job.automatic = false;
        } else {
            self.start(ctx, false, None);
        }
    }

    fn start(&mut self, ctx: &Context, automatic: bool, release: Option<Release>) {
        if self.job.is_some() {
            return;
        }
        self.error = None;
        self.current = false;
        let download = release.is_some();
        let transfer = Arc::new(Transfer::default());
        let worker = transfer.clone();
        let (tx, rx) = mpsc::channel();
        ctx.request_repaint_after(Duration::from_millis(100));
        let spawn = std::thread::Builder::new()
            .name("software-update".into())
            .spawn(move || {
                let result = match release {
                    None => release::check(&worker).map(ResultData::Checked),
                    Some(release) => (|| {
                        let package = release.package.as_ref().ok_or("没有可校验的安装包")?;
                        let archive = release::download(package, &worker)?;
                        if worker.cancel.load(Ordering::Relaxed) {
                            return Err("已取消".into());
                        }
                        Ok(ResultData::Prepared(archive))
                    })(),
                };
                if let Err(e) = &result {
                    record(e);
                }
                let _ = tx.send(result);
            });
        match spawn {
            Ok(thread) => {
                self.job = Some(Job {
                    thread: Some(thread),
                    automatic,
                    download,
                    rx,
                    transfer,
                })
            }
            Err(e) => self.error = Some(e.to_string()),
        }
    }

    pub fn poll(&mut self, ctx: &Context) {
        let Some(job) = self.job.as_ref() else {
            return;
        };
        let result = match job.rx.try_recv() {
            Ok(r) => r,
            Err(mpsc::TryRecvError::Empty) => {
                ctx.request_repaint_after(Duration::from_millis(250));
                return;
            }
            Err(_) => Err("更新线程意外退出".into()),
        };
        let job = self.job.take().unwrap();
        if job.transfer.cancel.load(Ordering::Relaxed) {
            return;
        }
        match result {
            Ok(ResultData::Checked(Some(next))) => {
                if job.automatic
                    && self.prefs.startup
                    && self.prefs.ignored.as_deref() != Some(next.version.to_string().as_str())
                {
                    self.visible = true;
                }
                // 同一版本重新上传过安装包时，旧缓存不能沿用新的发布信息。
                if !self
                    .release
                    .as_ref()
                    .is_some_and(|old| old.version == next.version && old.package == next.package)
                {
                    self.staged = None;
                }
                self.release = Some(next);
            }
            Ok(ResultData::Checked(None)) => {
                self.staged = None;
                self.release = None;
                self.current = true;
            }
            Ok(ResultData::Prepared(app)) => {
                self.staged = Some(app);
                if !self.visible {
                    self.notice = Some((false, "更新已下载，可从“检查更新”安装".into()));
                }
            }
            Err(e) => {
                if job.download && !self.visible {
                    self.notice = Some((true, format!("更新下载失败：{e}")));
                    self.visible = true;
                }
                self.error = Some(e);
            }
        }
    }

    fn save(&mut self) {
        if let Err(e) = self.prefs.save() {
            self.error = Some(format!("更新设置保存失败：{e}"));
        }
    }

    pub fn show(&mut self, ctx: &Context, blocked: Option<&str>) {
        if !self.visible {
            return;
        }
        let mut open = true;

        egui::Window::new("软件更新")
            .open(&mut open)
            .collapsible(false)
            .resizable(false)
            .anchor(egui::Align2::CENTER_CENTER, egui::Vec2::ZERO)
            .default_width(440.)
            .show(ctx, |ui| {
                ui.set_width(440.);
                ui.heading("SmartPDF Pro");
                ui.label(format!("当前版本  v{}", env!("CARGO_PKG_VERSION")));
                ui.add_space(6.);
                if ui
                    .checkbox(&mut self.prefs.startup, "启动时自动检查更新")
                    .changed()
                {
                    self.save();
                }
                if ui
                    .checkbox(&mut self.prefs.online, "允许在应用内下载和安装更新")
                    .changed()
                {
                    if !self.prefs.online {
                        self.staged = None;
                        if let Some(job) = &self.job
                            && job.download
                        {
                            job.transfer.cancel.store(true, Ordering::Relaxed);
                        }
                    }
                    self.save();
                }
                ui.separator();
                if let Some(next) = self.release.clone() {
                    let version = next.version.to_string();
                    ui.strong(format!("发现新版本  v{version}"));
                    if !next.notes.trim().is_empty() {
                        egui::ScrollArea::vertical()
                            .max_height(180.)
                            .show(ui, |ui| {
                                ui.label(&next.notes);
                            });
                    }
                    if self.job.is_none() && self.prefs.online {
                        if let Some(package) = &next.package {
                            if self.staged.is_some() {
                                ui.label("更新已就绪。安装后将关闭当前窗口并重新启动。");
                                if let Some(reason) = blocked {
                                    ui.label(reason);
                                }
                                if ui
                                    .add_enabled(
                                        blocked.is_none(),
                                        egui::Button::new("安装并重新启动"),
                                    )
                                    .clicked()
                                {
                                    self.install(ctx, next.clone());
                                }
                            } else if let Err(reason) = self.location.get_or_init(install::target) {
                                ui.label(reason);
                            } else if ui
                                .button(format!("下载更新（{:.1} MB）", package.size as f64 / 1e6))
                                .clicked()
                            {
                                self.start(ctx, false, Some(next.clone()));
                            }
                        } else {
                            ui.label("此版本缺少匹配的安装包、摘要或发布者签名，无法在线安装。");
                        }
                    }
                    if self.job.is_none() {
                        let ignored = self.prefs.ignored.as_deref() == Some(&version);
                        if ui
                            .button(if ignored {
                                "恢复此版本提醒"
                            } else {
                                "忽略此版本"
                            })
                            .clicked()
                        {
                            self.prefs.ignored = if ignored { None } else { Some(version) };
                            self.save();
                            if !ignored && self.error.is_none() {
                                self.visible = false;
                            }
                        }
                    }
                } else if self.current {
                    ui.label("当前已是最新正式版本。");
                }
                if let Some(job) = &self.job {
                    if job.download {
                        let received = job.transfer.received.load(Ordering::Relaxed);
                        let total = self
                            .release
                            .as_ref()
                            .and_then(|r| r.package.as_ref())
                            .map_or(1, |a| a.size);
                        ui.add(
                            egui::ProgressBar::new(received as f32 / total as f32)
                                .show_percentage(),
                        );
                        ui.label(if received >= total {
                            "正在校验并准备安装包…"
                        } else {
                            "正在下载更新…"
                        });
                    } else {
                        ui.horizontal(|ui| {
                            ui.spinner();
                            ui.label("正在检查 GitHub 正式版…");
                        });
                    }
                    if ui.button("取消").clicked() {
                        job.transfer.cancel.store(true, Ordering::Relaxed);
                    }
                }
                if let Some(e) = &self.error {
                    ui.colored_label(Color32::from_rgb(220, 94, 65), e);
                }
                ui.separator();
                ui.horizontal(|ui| {
                    if ui
                        .add_enabled(self.job.is_none(), egui::Button::new("重新检查"))
                        .clicked()
                    {
                        self.manual(ctx);
                    }
                    if ui.button("查看发布页").clicked() {
                        ctx.open_url(egui::OpenUrl::new_tab(release::RELEASES));
                    }
                    if ui.button("稍后").clicked() {
                        self.visible = false;
                    }
                });
            });
        self.visible &= open;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn complete(updates: &mut Updates, automatic: bool, cancelled: bool) {
        let (tx, rx) = mpsc::channel();
        let release = Release {
            version: semver::Version::new(1, 2, 3),
            notes: "notes".into(),
            package: None,
        };
        tx.send(Ok(ResultData::Checked(Some(release)))).unwrap();
        let transfer = Arc::new(Transfer::default());
        transfer.cancel.store(cancelled, Ordering::Relaxed);
        updates.job = Some(Job {
            thread: None,
            automatic,
            download: false,
            transfer,
            rx,
        });
        updates.poll(&Context::default());
    }
    #[test]
    fn hidden_download_failure_reopens_and_notifies() {
        let mut updates = Updates::default();
        let (tx, rx) = mpsc::channel();
        tx.send(Err("offline".into())).unwrap();
        updates.job = Some(Job {
            thread: None,
            automatic: false,
            download: true,
            rx,
            transfer: Arc::default(),
        });
        updates.poll(&Context::default());
        assert!(updates.visible);
        assert!(updates.take_notice().unwrap().1.contains("offline"));
        assert!(updates.take_notice().is_none());
    }

    #[test]
    fn shutdown_cancels_and_joins_worker() {
        let mut updates = Updates::default();
        let (tx, rx) = mpsc::channel();
        let transfer = Arc::new(Transfer::default());
        let worker = transfer.clone();
        let thread = std::thread::spawn(move || {
            while !worker.cancel.load(Ordering::Relaxed) {
                std::thread::yield_now();
            }
            worker.received.store(1, Ordering::Relaxed);
            drop(tx);
        });
        updates.job = Some(Job {
            thread: Some(thread),
            automatic: false,
            download: true,
            rx,
            transfer: transfer.clone(),
        });
        updates.shutdown();
        assert_eq!(transfer.received.load(Ordering::Relaxed), 1);
    }

    #[test]
    fn startup_respects_preferences_and_cancelled_checks() {
        let mut updates = Updates::default();
        complete(&mut updates, true, true);
        assert!(!updates.visible && updates.release.is_none());
        updates.prefs.ignored = Some("1.2.3".into());
        complete(&mut updates, true, false);
        assert!(!updates.visible);
        updates.prefs.ignored = Some("1.2.2".into());
        updates.prefs.startup = false;
        complete(&mut updates, true, false);
        assert!(!updates.visible);
        updates.prefs.startup = true;
        complete(&mut updates, true, false);
        assert!(updates.visible);
    }
}
