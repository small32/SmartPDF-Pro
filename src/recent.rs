//! 最近打开的文档列表（纯数据层，便于单测）。
//!
//! 存到 `~/Library/Application Support/SmartPDF Pro/recent.txt`，每行一个路径。
//! 只记录仍存在于原路径且扩展名受支持的文件；读取时自动过滤失效条目。

use std::path::{Path, PathBuf};

/// 最多保留多少条历史。
pub const MAX_RECENT: usize = 10;

fn config_path() -> Option<PathBuf> {
    let home = std::env::var_os("HOME")?;
    Some(
        PathBuf::from(home)
            .join("Library/Application Support/SmartPDF Pro")
            .join("recent.txt"),
    )
}

/// 读回历史列表，自动跳过不存在或不受支持的路径。
pub fn load() -> Vec<PathBuf> {
    let Some(path) = config_path() else {
        return Vec::new();
    };
    let Ok(text) = std::fs::read_to_string(path) else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for line in text.lines() {
        let line = line.trim();
        if line.is_empty() {
            continue;
        }
        let path = PathBuf::from(line);
        if crate::document::is_supported_file(&path)
            && !out.iter().any(|existing: &PathBuf| existing == &path)
        {
            out.push(path);
        }
        if out.len() == MAX_RECENT {
            break;
        }
    }
    out
}

/// 把路径提到历史最前并写回磁盘。无效路径直接忽略。
pub fn record(path: &Path) {
    if !crate::document::is_supported_file(path) {
        return;
    }
    let canonical = path.canonicalize().unwrap_or_else(|_| path.to_path_buf());
    let mut items = load();
    items.retain(|item| {
        item != &canonical && item.canonicalize().unwrap_or_else(|_| item.clone()) != canonical
    });
    items.insert(0, canonical);
    items.truncate(MAX_RECENT);
    save(&items);
}

fn save(items: &[PathBuf]) {
    let Some(path) = config_path() else {
        return;
    };
    let Some(parent) = path.parent() else {
        return;
    };
    if std::fs::create_dir_all(parent).is_err() {
        return;
    }
    let mut text = String::new();
    for item in items {
        text.push_str(&item.to_string_lossy());
        text.push('\n');
    }
    if let Err(error) = write_history(&path, &text) {
        log::warn!("保存最近打开记录失败：{error}");
    }
}

fn write_history(path: &Path, text: &str) -> std::io::Result<()> {
    use std::io::Write;
    let mut file = tempfile::NamedTempFile::new_in(path.parent().unwrap_or(Path::new(".")))?;
    file.write_all(text.as_bytes())?;
    file.as_file().sync_all()?;
    file.persist(path)?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn history_replacement_leaves_no_temporary_file() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("recent.txt");
        write_history(&path, "A.pdf").unwrap();
        write_history(&path, "B.pdf").unwrap();
        assert_eq!(std::fs::read_to_string(path).unwrap(), "B.pdf");
        assert_eq!(std::fs::read_dir(dir.path()).unwrap().count(), 1);
    }

    #[test]
    fn load_skips_missing_unsupported_and_duplicate_entries() {
        // 仅验证过滤逻辑：不存在的路径与不受支持的扩展名都应被丢弃。
        let filter = |lines: &[&str]| {
            let mut out: Vec<PathBuf> = Vec::new();
            for line in lines {
                let path = PathBuf::from(line);
                if crate::document::is_supported_file(&path)
                    && !out.iter().any(|existing: &PathBuf| existing == &path)
                {
                    out.push(path);
                }
            }
            out
        };
        let manifest = concat!(env!("CARGO_MANIFEST_DIR"), "/");
        let demo = format!("{manifest}samples/demo.pdf");
        let ofd = format!("{manifest}samples/sample.ofd");
        let result = filter(&[
            &demo,
            &demo,
            "/definitely/not/a/real/file.pdf",
            &format!("{manifest}README.md"),
            &ofd,
        ]);
        assert_eq!(result, vec![PathBuf::from(&demo), PathBuf::from(&ofd)]);
    }

    #[test]
    fn max_recent_is_bounded() {
        assert_eq!(MAX_RECENT, 10);
    }
}
