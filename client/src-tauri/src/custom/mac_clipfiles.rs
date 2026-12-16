//! macOS native `⌘+V` clipboard file support (auto/on-demand staging to `NSPasteboard` file URLs)
//! and floating toolbar quick-receive status.
//!
//! * Small/medium offers (`<= AUTO_STAGE_LIMIT_BYTES`) are staged asynchronously into an isolated
//!   ephemeral folder and placed onto `NSPasteboard.generalPasteboard` as file `NSURL`s so the user
//!   can immediately press `⌘+V` in Finder, Slack, Mail, VS Code, etc.
//! * Larger offers expose one-click "Prepare for ⌘+V" or "Save to Folder…" in the session toolbar.
//! * [`is_our_path`] marks staged paths as ours so `clipboard.rs` never echoes them back to the peer.

use std::path::{Path, PathBuf};
use std::sync::{LazyLock, Mutex};

use airhand_link::files::RemoteOffer;
use airhand_proto::files::FileKind;
use serde::Serialize;
use tracing::{info, warn};

/// Offers up to 64 MiB auto-stage into the macOS pasteboard so `⌘+V` works immediately.
const AUTO_STAGE_LIMIT_BYTES: u64 = 64 * 1024 * 1024;
const CHUNK: usize = 256 * 1024;

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct MacClipItem {
    pub name: String,
    pub kind: String,
    pub size: u64,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct MacClipFilesStatus {
    pub active: bool,
    pub key: u64,
    pub state: String, // "idle" | "pending" | "staging" | "ready" | "error"
    pub items: Vec<MacClipItem>,
    pub total_bytes: u64,
    pub transferred_bytes: u64,
    pub staged_paths: Vec<String>,
    pub error: Option<String>,
}

impl Default for MacClipFilesStatus {
    fn default() -> Self {
        Self {
            active: false,
            key: 0,
            state: "idle".into(),
            items: Vec::new(),
            total_bytes: 0,
            transferred_bytes: 0,
            staged_paths: Vec::new(),
            error: None,
        }
    }
}

struct State {
    offer: Option<RemoteOffer>,
    status: MacClipFilesStatus,
}

impl Default for State {
    fn default() -> Self {
        Self {
            offer: None,
            status: MacClipFilesStatus::default(),
        }
    }
}

static STATE: LazyLock<Mutex<State>> = LazyLock::new(Mutex::default);

fn stage_root() -> PathBuf {
    std::env::temp_dir().join(format!("airhand-mac-clipfiles-{}", std::process::id()))
}

/// Returns `true` if `path` belongs to our macOS pasteboard staging directory (prevents echo loop).
pub fn is_our_path(path: &Path) -> bool {
    let root = stage_root();
    if path.starts_with(&root) {
        return true;
    }
    if let (Ok(canon_p), Ok(canon_r)) = (path.canonicalize(), root.canonicalize()) {
        return canon_p.starts_with(&canon_r);
    }
    false
}

/// Snapshot current macOS received-files status for the session toolbar quick-receive pill.
pub fn status() -> MacClipFilesStatus {
    let mut g = STATE.lock().unwrap();
    if let Some(offer) = &g.offer
        && !offer.is_current()
    {
        g.offer = None;
        g.status = MacClipFilesStatus::default();
    }
    g.status.clone()
}

/// Called whenever macOS receives a new clipboard file offer from a remote peer.
pub fn on_offer(offer: RemoteOffer) {
    let items: Vec<MacClipItem> = offer
        .items()
        .iter()
        .map(|e| MacClipItem {
            name: e.name().to_owned(),
            kind: match e.kind {
                FileKind::Dir => "dir",
                FileKind::Link => "link",
                _ => "file",
            }
            .into(),
            size: e.size,
        })
        .collect();
    let has_dir = offer.items().iter().any(|e| e.kind == FileKind::Dir);
    let total_bytes: u64 = offer.items().iter().map(|e| e.size).sum();
    let key = offer.key();

    {
        let mut g = STATE.lock().unwrap();
        g.offer = Some(offer.clone());
        g.status = MacClipFilesStatus {
            active: !items.is_empty(),
            key,
            state: "pending".into(),
            items,
            total_bytes,
            transferred_bytes: 0,
            staged_paths: Vec::new(),
            error: None,
        };
    }

    // Auto-stage direct files within limit so `⌘+V` works right away with zero extra clicks.
    if !has_dir && total_bytes > 0 && total_bytes <= AUTO_STAGE_LIMIT_BYTES {
        let _ = stage_current_to_pasteboard();
    }
}

/// Called when the remote offer is withdrawn or superseded.
pub fn on_withdraw(key: u64) {
    let mut g = STATE.lock().unwrap();
    if g.status.key == key {
        g.offer = None;
        g.status = MacClipFilesStatus::default();
    }
    drop(g);
    let dir = stage_root().join(key.to_string());
    if dir.exists() {
        let _ = std::fs::remove_dir_all(&dir);
    }
}

/// Stage the active remote offer into local temp storage and place its file URLs on `NSPasteboard`.
pub fn stage_current_to_pasteboard() -> Result<(), String> {
    let (offer, key) = {
        let mut g = STATE.lock().unwrap();
        let Some(offer) = g.offer.clone().filter(|o| o.is_current()) else {
            return Err("no active remote file offer".into());
        };
        if g.status.state == "staging" {
            return Ok(());
        }
        let key = offer.key();
        g.status.state = "staging".into();
        g.status.transferred_bytes = 0;
        g.status.error = None;
        (offer, key)
    };

    std::thread::Builder::new()
        .name("airhand-mac-clip-stage".into())
        .spawn(move || {
            let res = stage_offer(&offer, key);
            match res {
                Ok(paths) => {
                    let paste_res = place_files_on_pasteboard(&paths);
                    let mut g = STATE.lock().unwrap();
                    if g.status.key == key {
                        match paste_res {
                            Ok(()) => {
                                info!(count = paths.len(), "staged remote files onto macOS NSPasteboard for Cmd+V");
                                g.status.state = "ready".into();
                                g.status.staged_paths = paths
                                    .iter()
                                    .map(|p| p.to_string_lossy().into_owned())
                                    .collect();
                            }
                            Err(e) => {
                                warn!("failed to place staged files on NSPasteboard: {e}");
                                g.status.state = "error".into();
                                g.status.error = Some(e);
                            }
                        }
                    }
                }
                Err(e) => {
                    warn!("macOS clipfile staging failed: {e}");
                    let mut g = STATE.lock().unwrap();
                    if g.status.key == key {
                        g.status.state = "error".into();
                        g.status.error = Some(e);
                    }
                }
            }
        })
        .map_err(|e| e.to_string())?;
    Ok(())
}

fn stage_offer(offer: &RemoteOffer, key: u64) -> Result<Vec<PathBuf>, String> {
    let dir = stage_root().join(key.to_string());
    if dir.exists() {
        let _ = std::fs::remove_dir_all(&dir);
    }
    std::fs::create_dir_all(&dir).map_err(|e| format!("create staging dir: {e}"))?;

    let mut staged_roots = Vec::new();
    offer.runtime().block_on(async {
        for item in offer.items() {
            if !offer.is_current() {
                return Err("offer superseded".to_owned());
            }
            let safe_name = sanitize_name(item.name());
            let dst = dir.join(&safe_name);
            match item.kind {
                FileKind::File => {
                    download_one(offer, item.path.clone(), item.size, item.mtime, &dst, key).await?;
                    staged_roots.push(dst);
                }
                FileKind::Dir => {
                    std::fs::create_dir_all(&dst).map_err(|e| e.to_string())?;
                    let entries = offer
                        .list(&item.path, true)
                        .await
                        .map_err(|e| format!("list dir failed: {e:?}"))?;
                    for entry in entries {
                        if !offer.is_current() {
                            return Err("offer superseded".to_owned());
                        }
                        let mut target = dst.clone();
                        for seg in &entry.path {
                            target.push(sanitize_name(seg));
                        }
                        match entry.kind {
                            FileKind::Dir => {
                                std::fs::create_dir_all(&target).map_err(|e| e.to_string())?;
                            }
                            FileKind::File => {
                                if let Some(parent) = target.parent() {
                                    std::fs::create_dir_all(parent).map_err(|e| e.to_string())?;
                                }
                                let mut full_path = item.path.clone();
                                full_path.extend(entry.path.iter().cloned());
                                download_one(offer, full_path, entry.size, entry.mtime, &target, key)
                                    .await?;
                            }
                            _ => {}
                        }
                    }
                    staged_roots.push(dst);
                }
                _ => {}
            }
        }
        Ok(())
    })?;
    Ok(staged_roots)
}

async fn download_one(
    offer: &RemoteOffer,
    path: Vec<String>,
    size: u64,
    mtime: Option<u64>,
    dst: &Path,
    key: u64,
) -> Result<(), String> {
    use std::io::Write;
    let mut remote = offer.open(path, size, mtime);
    let mut file = std::fs::File::create(dst).map_err(|e| format!("create {}: {e}", dst.display()))?;
    let mut buf = vec![0u8; CHUNK];
    loop {
        if !offer.is_current() {
            return Err("offer superseded".into());
        }
        let n = remote
            .read(&mut buf)
            .await
            .map_err(|e| format!("read remote file failed: {e:?}"))?;
        if n == 0 {
            break;
        }
        file.write_all(&buf[..n]).map_err(|e| e.to_string())?;
        let mut g = STATE.lock().unwrap();
        if g.status.key == key {
            g.status.transferred_bytes = g.status.transferred_bytes.saturating_add(n as u64);
        }
    }
    Ok(())
}

fn sanitize_name(raw: &str) -> String {
    let cleaned: String = raw
        .chars()
        .map(|c| if c == '/' || c == '\\' || c == '\0' { '_' } else { c })
        .collect();
    if cleaned.is_empty() || cleaned == "." || cleaned == ".." {
        "file".into()
    } else {
        cleaned
    }
}

/// Write local staged file URLs onto macOS `NSPasteboard.generalPasteboard` so `⌘+V` pastes them.
fn place_files_on_pasteboard(paths: &[PathBuf]) -> Result<(), String> {
    if paths.is_empty() {
        return Ok(());
    }
    objc2::rc::autoreleasepool(|_| {
        use objc2::runtime::ProtocolObject;
        use objc2_app_kit::{NSPasteboard, NSPasteboardWriting};
        use objc2_foundation::{NSArray, NSString, NSURL};

        let pb = NSPasteboard::generalPasteboard();
        pb.clearContents();

        let urls: Vec<_> = paths
            .iter()
            .map(|p| {
                let s = NSString::from_str(&p.to_string_lossy());
                NSURL::fileURLWithPath(&s)
            })
            .collect();
        let refs: Vec<&ProtocolObject<dyn NSPasteboardWriting>> = urls
            .iter()
            .map(|u| ProtocolObject::from_ref(&**u))
            .collect();
        let array = NSArray::from_slice(&refs);
        if !pb.writeObjects(&array) {
            return Err("NSPasteboard.writeObjects returned false".into());
        }
        Ok(())
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn recognizes_staged_paths_to_avoid_echo_loops() {
        let p = stage_root().join("42").join("report.pdf");
        assert!(is_our_path(&p));
        assert!(!is_our_path(Path::new("/Users/example/Desktop/report.pdf")));
    }

    #[test]
    fn sanitizes_unsafe_names() {
        assert_eq!(sanitize_name(".."), "file");
        assert_eq!(sanitize_name("a/b\\c"), "a_b_c");
        assert_eq!(sanitize_name("photo.png"), "photo.png");
    }
}
