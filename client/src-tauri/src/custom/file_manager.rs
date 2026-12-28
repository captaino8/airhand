//! Dual-pane file manager backend, TailRemote-style `DropTargetProbe`, and `.airhand.part`
//! byte-offset breakpoint resume (shared by both host remote requests and controller local pane).

use std::fs::{self, OpenOptions};
use std::io::{Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};
use std::time::UNIX_EPOCH;

use airhand_proto::session::{FsEntry, FsRequest, FsResponse};
use base64::Engine;
use base64::engine::general_purpose::STANDARD;

/// Maximum raw bytes per chunk (192 KiB -> ~256 KiB base64, well below bulk frame limits).
pub const MAX_CHUNK_BYTES: usize = 192 * 1024;

/// Execute a remote [`FsRequest`] on the host (or locally for the controller's left pane).
pub fn handle_request(req: FsRequest) -> FsResponse {
    match req {
        FsRequest::Roots { req_id } => {
            let home = home_dir();
            let drop_target = probe_drop_target(&home);
            let roots = collect_roots(&home);
            FsResponse::Roots {
                req_id,
                home: path_str(&home),
                drop_target: path_str(&drop_target),
                roots,
            }
        }
        FsRequest::List { req_id, path } => match list_dir(Path::new(&path)) {
            Ok(entries) => FsResponse::List {
                req_id,
                path,
                entries,
            },
            Err(message) => FsResponse::Error { req_id, message },
        },
        FsRequest::Stat { req_id, path } => {
            let p = Path::new(&path);
            let (exists, size) = fs::metadata(p)
                .map(|m| (true, m.len()))
                .unwrap_or((false, 0));
            let part = part_path(p);
            let partial_size = fs::metadata(&part).map(|m| m.len()).unwrap_or(0);
            FsResponse::Stat {
                req_id,
                path,
                exists,
                size,
                partial_size,
            }
        }
        FsRequest::Mkdir { req_id, path } => match fs::create_dir_all(&path) {
            Ok(()) => FsResponse::Ok { req_id },
            Err(e) => FsResponse::Error {
                req_id,
                message: e.to_string(),
            },
        },
        FsRequest::Remove { req_id, path } => {
            let p = Path::new(&path);
            if p.parent().is_none() || path.trim() == "/" || path.trim().len() <= 3 && path.contains(':') {
                return FsResponse::Error {
                    req_id,
                    message: "refusing to delete filesystem root".into(),
                };
            }
            let res = if p.is_dir() {
                fs::remove_dir_all(p)
            } else {
                fs::remove_file(p)
            };
            match res {
                Ok(()) => FsResponse::Ok { req_id },
                Err(e) => FsResponse::Error {
                    req_id,
                    message: e.to_string(),
                },
            }
        }
        FsRequest::ReadChunk {
            req_id,
            path,
            offset,
            len,
        } => match read_chunk(Path::new(&path), offset, len as usize) {
            Ok((total_size, eof, bytes)) => FsResponse::ReadChunk {
                req_id,
                offset,
                total_size,
                eof,
                data_b64: STANDARD.encode(bytes),
            },
            Err(message) => FsResponse::Error { req_id, message },
        },
        FsRequest::WriteChunk {
            req_id,
            path,
            offset,
            data_b64,
            finish,
        } => match STANDARD.decode(data_b64.as_bytes()) {
            Ok(bytes) => match write_chunk(Path::new(&path), offset, &bytes, finish) {
                Ok(written_offset) => FsResponse::WriteAck {
                    req_id,
                    written_offset,
                    finished: finish,
                },
                Err(message) => FsResponse::Error { req_id, message },
            },
            Err(e) => FsResponse::Error {
                req_id,
                message: format!("invalid base64 chunk: {e}"),
            },
        },
        FsRequest::Rename { req_id, from, to } => {
            let src = Path::new(&from);
            let dst = Path::new(&to);
            if src.parent().is_none() || dst.parent().is_none() {
                return FsResponse::Error {
                    req_id,
                    message: "refusing to rename filesystem root".into(),
                };
            }
            if dst.exists() {
                return FsResponse::Error {
                    req_id,
                    message: "目标名称已存在".into(),
                };
            }
            match fs::rename(src, dst) {
                Ok(()) => FsResponse::Ok { req_id },
                Err(e) => FsResponse::Error {
                    req_id,
                    message: format!("重命名失败: {e}"),
                },
            }
        }
    }
}

fn part_path(target: &Path) -> PathBuf {
    let mut os = target.as_os_str().to_os_string();
    os.push(".airhand.part");
    PathBuf::from(os)
}

fn path_str(p: &Path) -> String {
    p.to_string_lossy().into_owned()
}

fn home_dir() -> PathBuf {
    #[cfg(not(windows))]
    if let Some(h) = dirs::home_dir() {
        return h;
    }
    #[cfg(windows)]
    if let Some(h) = std::env::var_os("USERPROFILE") {
        return PathBuf::from(h);
    }
    std::env::var_os("HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("/"))
}

fn collect_roots(home: &Path) -> Vec<FsEntry> {
    let mut out = Vec::new();
    let mut push_if_dir = |label: &str, p: PathBuf| {
        if p.is_dir() && !out.iter().any(|e: &FsEntry| e.path == path_str(&p)) {
            out.push(FsEntry {
                name: label.to_owned(),
                path: path_str(&p),
                is_dir: true,
                size: 0,
                mtime: None,
            });
        }
    };
    push_if_dir("主目录", home.to_path_buf());
    push_if_dir("桌面", home.join("Desktop"));
    push_if_dir("下载", home.join("Downloads"));
    push_if_dir("文稿", home.join("Documents"));

    #[cfg(target_os = "macos")]
    {
        push_if_dir("Macintosh HD", PathBuf::from("/"));
        if let Ok(vols) = fs::read_dir("/Volumes") {
            for entry in vols.flatten() {
                let p = entry.path();
                if p.is_dir() {
                    let name = entry.file_name().to_string_lossy().into_owned();
                    push_if_dir(&name, p);
                }
            }
        }
    }
    #[cfg(target_os = "linux")]
    {
        push_if_dir("根目录 /", PathBuf::from("/"));
    }
    #[cfg(windows)]
    {
        for letter in b'A'..=b'Z' {
            let root = format!("{}:\\", letter as char);
            let p = PathBuf::from(&root);
            if p.is_dir() {
                push_if_dir(&root, p);
            }
        }
    }
    out
}

/// TailRemote-style `DropTargetProbe`: resolves the frontmost Finder / Explorer folder if open,
/// otherwise falls back to the user's Desktop (or Home) directory.
pub fn probe_drop_target(home: &Path) -> PathBuf {
    #[cfg(target_os = "macos")]
    if let Some(finder_dir) = probe_macos_finder_dir()
        && finder_dir.is_dir()
    {
        return finder_dir;
    }

    let desktop = home.join("Desktop");
    if desktop.is_dir() {
        desktop
    } else {
        home.to_path_buf()
    }
}

#[cfg(target_os = "macos")]
fn probe_macos_finder_dir() -> Option<PathBuf> {
    // Only query Finder if Finder is currently the frontmost application (fast, non-intrusive).
    let output = std::process::Command::new("/usr/bin/osascript")
        .args([
            "-e",
            r#"tell application "System Events" to set frontApp to name of first application process whose frontmost is true"#,
            "-e",
            r#"if frontApp is "Finder" then tell application "Finder" to if (count of windows) > 0 then POSIX path of (target of front window as alias)"#,
        ])
        .output()
        .ok()?;
    if !output.status.success() {
        return None;
    }
    let s = String::from_utf8_lossy(&output.stdout).trim().to_owned();
    if s.is_empty() {
        None
    } else {
        Some(PathBuf::from(s))
    }
}

fn list_dir(path: &Path) -> Result<Vec<FsEntry>, String> {
    let rd = fs::read_dir(path).map_err(|e| format!("无法打开目录 {}: {e}", path.display()))?;
    let mut entries = Vec::new();
    for item in rd.flatten() {
        let p = item.path();
        let name = item.file_name().to_string_lossy().into_owned();
        // Hide internal resumable `.airhand.part` temporary files from normal directory listing.
        if name.ends_with(".airhand.part") {
            continue;
        }
        let Ok(meta) = item.metadata() else {
            continue;
        };
        let mtime = meta
            .modified()
            .ok()
            .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
            .map(|d| d.as_millis() as u64);
        entries.push(FsEntry {
            name,
            path: path_str(&p),
            is_dir: meta.is_dir(),
            size: if meta.is_dir() { 0 } else { meta.len() },
            mtime,
        });
    }
    entries.sort_by(|a, b| {
        b.is_dir
            .cmp(&a.is_dir)
            .then_with(|| a.name.to_lowercase().cmp(&b.name.to_lowercase()))
    });
    Ok(entries)
}

fn read_chunk(path: &Path, offset: u64, len: usize) -> Result<(u64, bool, Vec<u8>), String> {
    let mut f = fs::File::open(path).map_err(|e| format!("打开文件失败: {e}"))?;
    let total_size = f.metadata().map(|m| m.len()).unwrap_or(0);
    if offset >= total_size {
        return Ok((total_size, true, Vec::new()));
    }
    f.seek(SeekFrom::Start(offset))
        .map_err(|e| format!("定位失败: {e}"))?;
    let want = len.clamp(1, MAX_CHUNK_BYTES);
    let mut buf = vec![0u8; want];
    let n = f.read(&mut buf).map_err(|e| format!("读取失败: {e}"))?;
    buf.truncate(n);
    let eof = offset + n as u64 >= total_size || n == 0;
    Ok((total_size, eof, buf))
}

fn write_chunk(target: &Path, offset: u64, data: &[u8], finish: bool) -> Result<u64, String> {
    if data.len() > MAX_CHUNK_BYTES {
        return Err("chunk exceeds maximum allowed size".into());
    }
    if let Some(parent) = target.parent()
        && !parent.as_os_str().is_empty()
    {
        fs::create_dir_all(parent).map_err(|e| format!("创建目标目录失败: {e}"))?;
    }
    let part = part_path(target);
    let mut f = OpenOptions::new()
        .create(true)
        .write(true)
        .truncate(offset == 0)
        .open(&part)
        .map_err(|e| format!("写入临时文件失败: {e}"))?;
    f.seek(SeekFrom::Start(offset))
        .map_err(|e| format!("写入定位失败: {e}"))?;
    if !data.is_empty() {
        f.write_all(data).map_err(|e| format!("写入数据失败: {e}"))?;
    }
    let written_offset = offset + data.len() as u64;
    if finish {
        f.flush().map_err(|e| format!("刷盘失败: {e}"))?;
        drop(f);
        // Windows 的 std::fs::rename 在目标文件已存在时会直接失败，先清理旧文件以支持安全覆写。
        #[cfg(windows)]
        if target.is_file() {
            let _ = fs::remove_file(target);
        }
        fs::rename(&part, target).map_err(|e| format!("完成文件重命名失败: {e}"))?;
    }
    Ok(written_offset)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn resumable_write_stat_and_read_roundtrip() {
        let dir = std::env::temp_dir().join(format!("airhand-fm-test-{}", rand::random::<u32>()));
        fs::create_dir_all(&dir).unwrap();
        let file = dir.join("sample.bin");
        let file_s = path_str(&file);

        // First chunk (simulates interrupted transfer before finish).
        let r1 = handle_request(FsRequest::WriteChunk {
            req_id: 1,
            path: file_s.clone(),
            offset: 0,
            data_b64: STANDARD.encode(b"hello "),
            finish: false,
        });
        assert!(matches!(
            r1,
            FsResponse::WriteAck {
                written_offset: 6,
                finished: false,
                ..
            }
        ));

        // Stat reports exact `.airhand.part` resume offset = 6.
        let st = handle_request(FsRequest::Stat {
            req_id: 2,
            path: file_s.clone(),
        });
        assert!(matches!(
            st,
            FsResponse::Stat {
                exists: false,
                partial_size: 6,
                ..
            }
        ));

        // Resume from offset 6 and finish -> atomically moves to final path.
        let r2 = handle_request(FsRequest::WriteChunk {
            req_id: 3,
            path: file_s.clone(),
            offset: 6,
            data_b64: STANDARD.encode(b"world!"),
            finish: true,
        });
        assert!(matches!(
            r2,
            FsResponse::WriteAck {
                written_offset: 12,
                finished: true,
                ..
            }
        ));

        // Read back in two chunks.
        let rd = handle_request(FsRequest::ReadChunk {
            req_id: 4,
            path: file_s.clone(),
            offset: 6,
            len: 100,
        });
        match rd {
            FsResponse::ReadChunk {
                total_size,
                eof,
                data_b64,
                ..
            } => {
                assert_eq!(total_size, 12);
                assert!(eof);
                assert_eq!(STANDARD.decode(data_b64).unwrap(), b"world!");
            }
            other => panic!("unexpected response: {other:?}"),
        }

        // List hides `.airhand.part` and lists `sample.bin`.
        let list = handle_request(FsRequest::List {
            req_id: 5,
            path: path_str(&dir),
        });
        match list {
            FsResponse::List { entries, .. } => {
                assert_eq!(entries.len(), 1);
                assert_eq!(entries[0].name, "sample.bin");
                assert_eq!(entries[0].size, 12);
            }
            other => panic!("unexpected list: {other:?}"),
        }

        let _ = fs::remove_dir_all(&dir);
    }
}
