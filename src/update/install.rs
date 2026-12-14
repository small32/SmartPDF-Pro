use super::release::Release;
use std::{
    fs::{self, File},
    io::{self, Read},
    path::{Path, PathBuf},
};

const APP: &str = "SmartPDF Pro.app";
const EXE: &str = "Contents/MacOS/SmartPDF Pro";
const FILES: [&str; 4] = [
    EXE,
    "Contents/Info.plist",
    "Contents/Resources/AppIcon.icns",
    "Contents/_CodeSignature/CodeResources",
];

fn identity(app: &Path, version: &str) -> Result<(), String> {
    let plist =
        plist::Value::from_file(app.join("Contents/Info.plist")).map_err(|_| "无法读取应用信息")?;
    for (key, value) in [
        ("CFBundleIdentifier", "local.smartpdf.pro.reader"),
        ("CFBundleExecutable", "SmartPDF Pro"),
        ("CFBundleShortVersionString", version),
    ] {
        if plist
            .as_dictionary()
            .and_then(|d| d.get(key))
            .and_then(plist::Value::as_string)
            != Some(value)
        {
            return Err(format!("应用信息不匹配：{key}"));
        }
    }
    Ok(())
}

pub(super) fn target() -> Result<PathBuf, String> {
    let exe = std::env::current_exe().map_err(|e| e.to_string())?;
    let app = exe.ancestors().nth(3).ok_or("无法定位应用包")?;
    if !app.ends_with(APP)
        || app.join(EXE) != exe
        || app
            .components()
            .any(|c| c.as_os_str() == "AppTranslocation")
    {
        return Err("请将 SmartPDF Pro.app 移到可写的应用程序目录，或从发布页手动更新。".into());
    }
    identity(app, env!("CARGO_PKG_VERSION"))?;
    Ok(app.to_owned())
}

// 仅解压目标应用树。所有常规文件完成后才创建包内相对符号链接。
fn extract(file: File, root: &Path, version: &str) -> Result<(), String> {
    let mut archive = zip::ZipArchive::new(file).map_err(|_| "安装包格式无效")?;
    if archive.len() > 20000 {
        return Err("安装包文件过多".into());
    }
    let mut remaining = 512 * 1024 * 1024u64;
    let mut links = Vec::new();
    for index in 0..archive.len() {
        let mut entry = archive.by_index(index).map_err(|e| e.to_string())?;
        if entry.name().starts_with("__MACOSX/") {
            continue;
        }
        let name = entry.name().trim_end_matches('/').to_owned();
        if name == APP && entry.is_dir() {
            continue;
        }
        if name.contains(['\\', '\0', ':']) || name.split('/').any(|p| matches!(p, "" | "." | ".."))
        {
            return Err("安装包路径无效".into());
        }
        let relative = Path::new(&name)
            .strip_prefix(APP)
            .map_err(|_| "安装包包含应用目录外的文件")?;
        if !relative.starts_with("Contents") {
            return Err("应用目录结构无效".into());
        }
        let path = root.join(relative);
        if entry.is_dir() {
            fs::create_dir_all(path).map_err(|e| e.to_string())?;
            continue;
        }
        let size = entry.size();
        if size > remaining {
            return Err("安装包过大".into());
        }
        remaining -= size;
        fs::create_dir_all(path.parent().unwrap()).map_err(|e| e.to_string())?;
        if entry.is_symlink() {
            let mut dest = String::new();
            entry
                .take(4097)
                .read_to_string(&mut dest)
                .map_err(|e| e.to_string())?;
            if dest.len() > 4096
                || dest.len() as u64 != size
                || !valid_link(relative, Path::new(&dest))
            {
                return Err("安装包包含无效链接".into());
            }
            links.push((path, dest));
            continue;
        }
        if !entry.is_file() {
            return Err("安装包包含特殊文件".into());
        }
        let mut out = File::create_new(&path).map_err(|e| e.to_string())?;
        let written =
            io::copy(&mut entry.by_ref().take(size + 1), &mut out).map_err(|e| e.to_string())?;
        if written != size {
            return Err("安装包内容不完整".into());
        }
        #[cfg(unix)]
        if relative == Path::new(EXE) || entry.unix_mode().unwrap_or_default() & 0o111 != 0 {
            use std::os::unix::fs::PermissionsExt;
            out.set_permissions(fs::Permissions::from_mode(0o755))
                .map_err(|e| e.to_string())?;
        }
        out.sync_all().map_err(|e| e.to_string())?;
    }
    #[cfg(unix)]
    for (path, dest) in &links {
        std::os::unix::fs::symlink(dest, path).map_err(|e| e.to_string())?;
    }
    #[cfg(not(unix))]
    if !links.is_empty() {
        return Err("当前系统不支持应用包链接".into());
    }
    let canonical = root.canonicalize().map_err(|e| e.to_string())?;
    for (path, _) in links {
        if !path.canonicalize().is_ok_and(|p| p.starts_with(&canonical)) {
            return Err("应用链接目标无效".into());
        }
    }
    if FILES.iter().any(|name| !root.join(name).is_file()) {
        return Err("缺少应用必需文件".into());
    }
    identity(root, version)
}

fn valid_link(relative: &Path, dest: &Path) -> bool {
    use std::path::Component;
    let mut depth = relative.components().count().saturating_sub(1);
    if dest.as_os_str().is_empty() {
        return false;
    }
    for component in dest.components() {
        match component {
            Component::Normal(_) => depth += 1,
            Component::CurDir => {}
            Component::ParentDir if depth > 1 => depth -= 1,
            _ => return false,
        }
    }
    true
}

#[cfg(target_os = "macos")]
fn validate(app: &Path) -> Result<(), String> {
    use std::process::Command;
    let arch = if cfg!(target_arch = "aarch64") {
        "arm64"
    } else {
        "x86_64"
    };
    let mut command = Command::new("/usr/bin/codesign");
    command.args(["--verify", "--strict", "--deep"]).arg(app);
    super::run_checked(command, "应用签名校验失败，未替换原应用")?;
    let mut header = [0; 8];
    File::open(app.join(EXE))
        .and_then(|mut f| f.read_exact(&mut header))
        .map_err(|e| e.to_string())?;
    let cpu = if arch == "arm64" {
        0x0100000cu32
    } else {
        0x01000007
    };
    if header[..4] != 0xfeedfacfu32.to_le_bytes() || header[4..] != cpu.to_le_bytes() {
        return Err("更新包的处理器架构不匹配".into());
    }
    Ok(())
}

#[cfg(target_os = "macos")]
fn swap(a: &Path, b: &Path) -> io::Result<()> {
    use std::{ffi::CString, os::unix::ffi::OsStrExt};
    let a = CString::new(a.as_os_str().as_bytes())?;
    let b = CString::new(b.as_os_str().as_bytes())?;
    // 两个路径指向同一卷上的完整应用，交换失败时两个应用均保持原位。
    if unsafe { libc::renamex_np(a.as_ptr(), b.as_ptr(), libc::RENAME_SWAP) } == 0 {
        Ok(())
    } else {
        Err(io::Error::last_os_error())
    }
}

// 旧实例保持运行并负责监督，新实例在完成首帧后通过专用管道确认版本。
#[cfg(target_os = "macos")]
fn launch(app: &Path, version: &str) -> Result<(), String> {
    use std::{
        os::{fd::OwnedFd, unix::net::UnixStream},
        process::{Command, Stdio},
        time::Duration,
    };
    let (mut reader, writer) = UnixStream::pair().map_err(|e| e.to_string())?;
    reader
        .set_read_timeout(Some(Duration::from_secs(45)))
        .map_err(|e| e.to_string())?;
    let mut child = Command::new(app.join(EXE))
        .env("SMARTPDF_UPDATE_CONFIRM", version)
        .stdout(Stdio::from(OwnedFd::from(writer)))
        .spawn()
        .map_err(|e| e.to_string())?;
    let expected = format!("SmartPDF-ready-{version}\n");
    let mut bytes = vec![0; expected.len()];
    let ready = reader.read_exact(&mut bytes).is_ok() && bytes == expected.as_bytes();
    if ready && matches!(child.try_wait(), Ok(None)) {
        return Ok(());
    }
    let _ = child.kill();
    let _ = child.wait();
    Err("新版未能在 45 秒内完成启动".into())
}

fn transaction(
    app: &Path,
    target: &Path,
    exchange: impl Fn(&Path, &Path) -> io::Result<()>,
    launch: impl FnOnce() -> Result<(), String>,
) -> Result<(), (String, bool)> {
    exchange(app, target).map_err(|e| (format!("安装失败，原应用保持不变：{e}"), false))?;
    if let Err(reason) = launch() {
        return match exchange(app, target) {
            Ok(()) => Err((format!("{reason}，已恢复原应用"), false)),
            Err(e) => Err((
                format!("{reason}，回滚失败：{e}。原应用保存在 {}", app.display()),
                true,
            )),
        };
    }
    Ok(())
}

// 只清理本用户创建且中断在解压阶段的目录。交换前移除标记，永不清理待恢复备份。
#[cfg(target_os = "macos")]
pub(super) fn clean_interrupted() {
    use std::os::unix::fs::MetadataExt;
    let Ok(app) = target() else { return };
    let Some(parent) = app.parent() else { return };
    let Ok(entries) = fs::read_dir(parent) else {
        return;
    };
    for entry in entries.flatten() {
        if !entry
            .file_name()
            .to_string_lossy()
            .starts_with(".smartpdf-update-")
        {
            continue;
        }
        let path = entry.path();
        let Ok(meta) = fs::symlink_metadata(&path) else {
            continue;
        };
        if !meta.is_dir() || meta.uid() != unsafe { libc::geteuid() } || meta.mode() & 0o077 != 0 {
            continue;
        }
        let marker = path.join(".smartpdf-extracting");
        if !fs::symlink_metadata(&marker).is_ok_and(|m| m.is_file()) {
            continue;
        }
        let Ok(lock) = fs::OpenOptions::new().read(true).write(true).open(&marker) else {
            continue;
        };
        if lock.try_lock().is_ok()
            && fs::read(&marker)
                .as_deref()
                .is_ok_and(|b| b == b"smartpdf-stage-v1")
        {
            let _ = fs::remove_dir_all(path);
        }
    }
}

#[cfg(target_os = "macos")]
pub(super) fn install(
    mut archive: super::release::SignedArchive,
    release: &Release,
) -> Result<(), String> {
    let target = target()?;
    let directory = tempfile::Builder::new()
        .prefix(".smartpdf-update-")
        .tempdir_in(target.parent().ok_or("无法定位安装目录")?)
        .map_err(|e| format!("无法写入安装目录，请从发布页手动更新：{e}"))?;
    use std::os::unix::fs::PermissionsExt;
    fs::set_permissions(directory.path(), fs::Permissions::from_mode(0o700))
        .map_err(|e| e.to_string())?;
    let marker = directory.path().join(".smartpdf-extracting");
    let mut lock = File::create_new(&marker).map_err(|e| e.to_string())?;
    lock.try_lock().map_err(|e| e.to_string())?;
    std::io::Write::write_all(&mut lock, b"smartpdf-stage-v1").map_err(|e| e.to_string())?;
    let app = directory.path().join(APP);
    let version = release.version.to_string();
    archive.verify(release.package.as_ref().ok_or("缺少发布信息")?)?;
    extract(archive.file, &app, &version)?;
    validate(&app)?;
    if self::target()? != target || target.is_symlink() || app.is_symlink() {
        return Err("安装位置已改变".into());
    }
    fs::remove_file(marker).map_err(|e| e.to_string())?;
    drop(lock);
    let dir = directory.keep();
    let result = transaction(&app, &target, swap, || launch(&target, &version));
    if !matches!(result, Err((_, true)))
        && let Err(e) = fs::remove_dir_all(&dir)
    {
        super::record(&format!("无法清理安装目录 {}：{e}", dir.display()));
    }
    result.map_err(|(e, _)| e)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;
    #[test]
    fn archive_cannot_choose_paths_or_change_app_identity() {
        let mut zip = zip::ZipWriter::new(tempfile::tempfile().unwrap());
        for path in FILES
            .into_iter()
            .chain(["Contents/Resources/zh.lproj/Extra.strings"])
        {
            zip.start_file(
                format!("{APP}/{path}"),
                zip::write::SimpleFileOptions::default(),
            )
            .unwrap();
            if path.ends_with(".plist") {
                zip.write_all(include_bytes!("../../packaging/Info.plist"))
                    .unwrap();
            } else {
                zip.write_all(b"test").unwrap();
            }
        }
        let file = zip.finish().unwrap();
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join(APP);
        extract(file, &root, env!("CARGO_PKG_VERSION")).unwrap();
        assert!(
            root.join("Contents/Resources/zh.lproj/Extra.strings")
                .is_file()
        );
        assert!(identity(&root, "999.0.0").is_err());
        assert!(extract(tempfile::tempfile().unwrap(), &root, "0.0.1").is_err());
    }

    #[test]
    fn traversal_and_invalid_links_are_rejected() {
        let mut zip = zip::ZipWriter::new(tempfile::tempfile().unwrap());
        zip.start_file(
            format!("{APP}/Contents/../../escape"),
            zip::write::SimpleFileOptions::default(),
        )
        .unwrap();
        zip.write_all(b"test").unwrap();
        let dir = tempfile::tempdir().unwrap();
        assert!(
            extract(
                zip.finish().unwrap(),
                &dir.path().join(APP),
                env!("CARGO_PKG_VERSION")
            )
            .is_err()
        );
        assert!(!dir.path().join("escape").exists());
        assert!(!valid_link(
            Path::new("Contents/Resources/name"),
            Path::new("../../outside")
        ));
        assert!(valid_link(
            Path::new("Contents/Frameworks/X"),
            Path::new("Versions/Current/X")
        ));
    }

    #[test]
    fn readiness_controls_rollback_and_backup_retention() {
        use std::cell::Cell;
        for (ready, fail_restore, expected) in
            [(true, false, 1), (false, false, 2), (false, true, 2)]
        {
            let calls = Cell::new(0);
            let result = transaction(
                Path::new("stage"),
                Path::new("target"),
                |_, _| {
                    calls.set(calls.get() + 1);
                    if fail_restore && calls.get() == 2 {
                        Err(io::Error::other("busy"))
                    } else {
                        Ok(())
                    }
                },
                || if ready { Ok(()) } else { Err("timeout".into()) },
            );
            assert_eq!(calls.get(), expected);
            assert_eq!(result.is_ok(), ready);
            assert_eq!(matches!(result, Err((_, true))), fail_restore);
        }
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn swap_is_reversible() {
        let dir = tempfile::tempdir().unwrap();
        let a = dir.path().join("a");
        let b = dir.path().join("b");
        fs::create_dir(&a).unwrap();
        fs::create_dir(&b).unwrap();
        fs::write(a.join("old"), b"original").unwrap();
        swap(&a, &b).unwrap();
        assert!(b.join("old").is_file());
        swap(&a, &b).unwrap();
        assert!(a.join("old").is_file());
    }
}
