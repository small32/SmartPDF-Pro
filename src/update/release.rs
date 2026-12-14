use semver::Version;
use serde::Deserialize;
use sha2::{Digest, Sha256};
use std::{
    fs::File,
    io::{Read, Seek},
    process::{Command, Stdio},
    sync::atomic::{AtomicBool, AtomicU64, Ordering},
    time::Duration,
};
use tempfile::NamedTempFile;

pub(super) const RELEASES: &str = "https://github.com/small32/SmartPDF-Pro/releases/latest";
const API: &str = "https://api.github.com/repos/small32/SmartPDF-Pro/releases/latest";
const LIMIT: u64 = 256 * 1024 * 1024;

#[derive(Deserialize)]
struct Metadata {
    tag_name: String,
    draft: bool,
    prerelease: bool,
    body: Option<String>,
    assets: Vec<Asset>,
}
#[derive(Deserialize)]
struct Asset {
    name: String,
    size: u64,
    digest: Option<String>,
    browser_download_url: String,
}

#[derive(Clone, Debug, PartialEq)]
pub(super) struct Release {
    pub version: Version,
    pub notes: String,
    pub package: Option<Package>,
}

#[derive(Clone, Debug, PartialEq)]
pub(super) struct Package {
    url: String,
    digest: String,
    signature_url: String,
    pub size: u64,
}

fn parse(bytes: &[u8], current: &str, arch: &str) -> Result<Option<Release>, String> {
    let data: Metadata = serde_json::from_slice(bytes).map_err(|_| "GitHub 返回的版本信息无效")?;
    let tag = &data.tag_name;
    let version = Version::parse(tag.strip_prefix('v').unwrap_or(tag))
        .map_err(|_| "发布标签不是有效版本号")?;
    if data.draft
        || data.prerelease
        || !version.pre.is_empty()
        || !version
            .cmp_precedence(&Version::parse(current).map_err(|_| "当前版本号无效")?)
            .is_gt()
    {
        return Ok(None);
    }
    let filename = format!("SmartPDF-Pro-macOS-{arch}.zip");
    let url = format!("https://github.com/small32/SmartPDF-Pro/releases/download/{tag}/{filename}");
    let signature_url = format!("{url}.sig");
    let signed = data.assets.iter().any(|a| {
        a.name == format!("{filename}.sig")
            && a.browser_download_url == signature_url
            && (1..=16384).contains(&a.size)
    });
    let package = data
        .assets
        .into_iter()
        .find(|a| {
            signed
                && a.name == filename
                && a.browser_download_url == url
                && (1..=LIMIT).contains(&a.size)
        })
        .and_then(|a| {
            let digest = a.digest?.strip_prefix("sha256:")?.to_ascii_lowercase();
            (digest.len() == 64 && digest.bytes().all(|b| b.is_ascii_hexdigit())).then_some(
                Package {
                    url,
                    digest,
                    signature_url,
                    size: a.size,
                },
            )
        });
    Ok(Some(Release {
        version,
        notes: data.body.unwrap_or_default().chars().take(12000).collect(),
        package,
    }))
}

#[derive(Default)]
pub(super) struct Transfer {
    pub cancel: AtomicBool,
    pub received: AtomicU64,
}

fn fetch(url: &str, limit: u64, timeout: &str, transfer: &Transfer) -> Result<File, String> {
    if transfer.cancel.load(Ordering::Relaxed) {
        return Err("已取消下载".into());
    }
    // 匿名文件随最后一个句柄关闭释放，包括异常退出。
    let mut file = tempfile::tempfile().map_err(|e| format!("无法创建下载文件：{e}"))?;
    let writer = file.try_clone().map_err(|e| e.to_string())?;
    let mut child = Command::new("/usr/bin/curl")
        .args([
            "-q",
            "--fail",
            "--silent",
            "--location",
            "--proto",
            "=https",
            "--proto-redir",
            "=https",
            "--connect-timeout",
            "10",
            "--max-time",
            timeout,
            "--retry",
            "1",
            "--max-filesize",
            &limit.to_string(),
            "--user-agent",
            concat!("SmartPDF-Pro/", env!("CARGO_PKG_VERSION")),
            url,
        ])
        .stdin(Stdio::null())
        .stdout(writer)
        .spawn()
        .map_err(|e| format!("无法启动下载：{e}"))?;
    loop {
        let n = file.metadata().map(|m| m.len()).unwrap_or_default();
        transfer.received.store(n, Ordering::Relaxed);
        if transfer.cancel.load(Ordering::Relaxed) || n > limit {
            let _ = child.kill();
            let _ = child.wait();
            return Err(if n > limit {
                "下载内容超过大小限制"
            } else {
                "已取消下载"
            }
            .into());
        }
        let status = child.try_wait().map_err(|e| {
            let _ = child.kill();
            let _ = child.wait();
            e.to_string()
        })?;
        if let Some(status) = status {
            if !status.success() {
                return Err(format!(
                    "无法从 GitHub 获取更新，请检查网络后重试（{status}）"
                ));
            }
            break;
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    if file.metadata().map_err(|e| e.to_string())?.len() > limit {
        return Err("下载内容超过大小限制".into());
    }
    file.rewind().map_err(|e| e.to_string())?;
    Ok(file)
}

pub(super) fn check(transfer: &Transfer) -> Result<Option<Release>, String> {
    let mut file = fetch(API, 2 * 1024 * 1024, "30", transfer)?;
    let mut bytes = Vec::new();
    file.read_to_end(&mut bytes).map_err(|e| e.to_string())?;
    let arch = if cfg!(target_arch = "aarch64") {
        "arm64"
    } else {
        "x86_64"
    };
    parse(&bytes, env!("CARGO_PKG_VERSION"), arch)
}

fn verify(file: &mut File, package: &Package) -> Result<(), String> {
    let mut hash = Sha256::new();
    file.rewind().map_err(|e| e.to_string())?;
    let n = std::io::copy(file, &mut hash).map_err(|e| e.to_string())?;
    if n != package.size || format!("{:x}", hash.finalize()) != package.digest {
        return Err("安装包大小或 SHA-256 校验失败，已停止更新".into());
    }
    file.rewind().map_err(|e| e.to_string())
}

pub(super) struct SignedArchive {
    pub file: File,
    signature: File,
}

impl SignedArchive {
    pub fn verify(&mut self, package: &Package) -> Result<(), String> {
        verify(&mut self.file, package)?;
        let mut signature = NamedTempFile::new().map_err(|e| e.to_string())?;
        self.signature.rewind().map_err(|e| e.to_string())?;
        std::io::copy(&mut self.signature, &mut signature).map_err(|e| e.to_string())?;
        let mut allowed = NamedTempFile::new().map_err(|e| e.to_string())?;
        std::io::Write::write_all(
            &mut allowed,
            include_bytes!("../../packaging/update-signers"),
        )
        .map_err(|e| e.to_string())?;
        let allowed = allowed.into_temp_path();
        let signature = signature.into_temp_path();
        let mut command = Command::new(if cfg!(windows) {
            "ssh-keygen.exe"
        } else {
            "/usr/bin/ssh-keygen"
        });
        command
            .args([
                "-Y",
                "verify",
                "-I",
                "smartpdf",
                "-n",
                "smartpdf-update",
                "-f",
            ])
            .arg(&allowed)
            .arg("-s")
            .arg(&signature)
            .stdin(self.file.try_clone().map_err(|e| e.to_string())?)
            .stdout(Stdio::null())
            .stderr(Stdio::null());
        super::run_checked(command, "发布者签名验证失败，已停止更新")
    }
}

pub(super) fn download(package: &Package, transfer: &Transfer) -> Result<SignedArchive, String> {
    let signature = fetch(&package.signature_url, 16384, "30", transfer)?;
    let file = fetch(&package.url, package.size, "300", transfer)?;
    let mut archive = SignedArchive { file, signature };
    archive.verify(package)?;
    Ok(archive)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    fn metadata(tag: &str) -> serde_json::Value {
        let name = "SmartPDF-Pro-macOS-arm64.zip";
        json!({"tag_name":tag,"draft":false,"prerelease":false,"body":"本次更新","assets":[{
            "name":name,"size":3,"digest":format!("sha256:{}","a".repeat(64)),
            "browser_download_url":format!("https://github.com/small32/SmartPDF-Pro/releases/download/{tag}/{name}")
        },{"name":format!("{name}.sig"),"size":300,
        "browser_download_url":format!("https://github.com/small32/SmartPDF-Pro/releases/download/{tag}/{name}.sig")}]})
    }
    fn read(data: &serde_json::Value, arch: &str) -> Option<Release> {
        parse(&serde_json::to_vec(data).unwrap(), "0.5.9", arch).unwrap()
    }
    #[test]
    fn only_newer_stable_versions_are_offered() {
        for tag in ["v0.4.0", "v0.5.9", "v0.6.0-beta.1"] {
            assert!(read(&metadata(tag), "arm64").is_none());
        }
        let mut data = metadata("v0.5.10");
        assert!(read(&data, "arm64").unwrap().package.is_some());
        assert!(read(&data, "x86_64").unwrap().package.is_none());
        data["prerelease"] = json!(true);
        assert!(read(&data, "arm64").is_none());
        data["prerelease"] = json!(false);
        data["draft"] = json!(true);
        assert!(read(&data, "arm64").is_none());
    }
    #[test]
    fn unverified_or_external_packages_are_notice_only() {
        for (field, value) in [
            ("digest", json!(null)),
            ("digest", json!("sha256:abcd")),
            ("size", json!(LIMIT + 1)),
            (
                "browser_download_url",
                json!("https://example.com/update.zip"),
            ),
        ] {
            let mut data = metadata("v1.0.0");
            data["assets"][0][field] = value;
            assert!(read(&data, "arm64").unwrap().package.is_none());
        }
        assert!(parse(b"{}", "0.5.1", "arm64").is_err());
    }
    #[test]
    fn metadata_does_not_change_precedence_and_unsigned_is_notice_only() {
        assert!(read(&metadata("v0.5.9+build.3"), "arm64").is_none());
        assert!(
            read(&metadata("v0.5.10+build.1"), "arm64")
                .unwrap()
                .package
                .is_some()
        );
        let mut data = metadata("v1.0.0");
        data["assets"].as_array_mut().unwrap().pop();
        assert!(read(&data, "arm64").unwrap().package.is_none());
    }

    #[test]
    fn published_key_rejects_modified_bytes_even_with_matching_hash() {
        use std::io::Write;
        let mut sample = *b"SmartPDF update regression test only";
        let mut archive = SignedArchive {
            file: tempfile::tempfile().unwrap(),
            signature: tempfile::tempfile().unwrap(),
        };
        archive.file.write_all(&sample).unwrap();
        archive
            .signature
            .write_all(include_bytes!("../../packaging/update-test.sig"))
            .unwrap();
        let mut package = read(&metadata("v1.0.0"), "arm64").unwrap().package.unwrap();
        package.size = sample.len() as u64;
        package.digest = format!("{:x}", Sha256::digest(sample));
        archive.verify(&package).unwrap();
        archive.file.rewind().unwrap();
        sample[0] = b'X';
        archive.file.write_all(&sample).unwrap();
        package.digest = format!("{:x}", Sha256::digest(sample));
        assert!(archive.verify(&package).unwrap_err().contains("签名"));
    }

    #[test]
    fn corruption_and_truncation_fail_verification() {
        use std::io::Write;
        let mut p = read(&metadata("v1.0.0"), "arm64").unwrap().package.unwrap();
        p.digest = format!("{:x}", Sha256::digest(b"abc"));
        let mut file = tempfile::tempfile().unwrap();
        file.write_all(b"abc").unwrap();
        verify(&mut file, &p).unwrap();
        file.write_all(b"xyz").unwrap();
        assert!(verify(&mut file, &p).is_err());
        file.set_len(1).unwrap();
        assert!(verify(&mut file, &p).is_err());
    }
}
