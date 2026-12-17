//! End-to-end 10-bit HDR10 (HEVC Main10 + BT.2020 + PQ ST.2084) and HEVC 4:4:4 chroma coordinator.

use std::path::PathBuf;
use std::sync::LazyLock;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};

use serde::{Deserialize, Serialize};

/// Persistent controller-side display & quality preferences (stored on disk alongside `config.toml`,
/// because the desktop Tauri WebView runs in ephemeral/incognito mode where `localStorage` is wiped on restart).
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SavedQualityPref {
    pub fps: u8,
    pub bitrate_kbps: u32,
    pub max_short: u32,
    pub adaptive: bool,
    pub codec: String,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct QualityPrefs {
    #[serde(default)]
    pub enhance: Option<String>,
    #[serde(default)]
    pub default_quality: Option<SavedQualityPref>,
}

fn quality_prefs_path() -> PathBuf {
    let base = crate::config::path()
        .and_then(|p| p.parent().map(PathBuf::from))
        .unwrap_or_else(|| PathBuf::from("."));
    base.join("custom-quality-prefs.json")
}

pub fn load_quality_prefs() -> QualityPrefs {
    std::fs::read_to_string(quality_prefs_path())
        .ok()
        .and_then(|s| serde_json::from_str::<QualityPrefs>(&s).ok())
        .unwrap_or_default()
}

pub fn save_quality_prefs(
    enhance: Option<String>,
    default_quality: Option<SavedQualityPref>,
) -> QualityPrefs {
    let mut prefs = load_quality_prefs();
    if let Some(e) = enhance {
        if matches!(e.as_str(), "off" | "low" | "medium" | "high") {
            prefs.enhance = Some(e);
        }
    }
    if let Some(q) = default_quality {
        prefs.default_quality = Some(q);
    }
    let path = quality_prefs_path();
    if let Some(parent) = path.parent() {
        let _ = std::fs::create_dir_all(parent);
    }
    if let Ok(json) = serde_json::to_string_pretty(&prefs) {
        let _ = std::fs::write(&path, json);
    }
    prefs
}

/// `kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange` (`'x420'`, 10-bit P010 video range).
pub const PIXEL_FORMAT_P010_VIDEO_RANGE: u32 = 0x7834_3230;
/// `kCVPixelFormatType_32BGRA` (`'BGRA'`, full-chroma 4:4:4 RGB zero-copy IOSurface).
pub const PIXEL_FORMAT_32BGRA: u32 = 0x4247_5241;

static REQUESTED: AtomicBool = AtomicBool::new(false);
static CHROMA444: LazyLock<AtomicBool> = LazyLock::new(|| AtomicBool::new(load_chroma444_pref()));
static GENERATION: AtomicU64 = AtomicU64::new(0);

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Chroma444Status {
    pub supported: bool,
    pub enabled: bool,
    pub active: bool,
    pub detail: Option<String>,
}

fn chroma444_pref_path() -> PathBuf {
    let base = crate::config::path()
        .and_then(|p| p.parent().map(PathBuf::from))
        .unwrap_or_else(|| PathBuf::from("."));
    base.join("custom-chroma444.json")
}

fn load_chroma444_pref() -> bool {
    std::fs::read_to_string(chroma444_pref_path())
        .ok()
        .and_then(|s| serde_json::from_str::<serde_json::Value>(&s).ok())
        .and_then(|v| v.get("enabled").and_then(|b| b.as_bool()))
        // Default ON on Apple Silicon macOS so text & small UI elements are crisp out of the box.
        .unwrap_or(cfg!(all(target_os = "macos", target_arch = "aarch64")))
}

fn save_chroma444_pref(enabled: bool) {
    let path = chroma444_pref_path();
    if let Some(parent) = path.parent() {
        let _ = std::fs::create_dir_all(parent);
    }
    let _ = std::fs::write(&path, format!("{{\"enabled\":{enabled}}}\n"));
}

/// Whether this host supports hardware HEVC 4:4:4 (no chroma subsampling) capture & encoding.
pub fn chroma444_capability() -> (bool, Option<String>) {
    #[cfg(all(target_os = "macos", target_arch = "aarch64"))]
    {
        let hevc = crate::host::encoder::available_codecs()
            .contains(&airhand_proto::session::Codec::H265);
        if hevc {
            (
                true,
                Some("Apple Silicon VideoToolbox HEVC 4:4:4（BGRA 零拷贝无色度抽样）".into()),
            )
        } else {
            (false, Some("当前未检测到硬件 HEVC 编码器".into()))
        }
    }
    #[cfg(not(all(target_os = "macos", target_arch = "aarch64")))]
    {
        (
            false,
            Some("HEVC 4:4:4 无色度抽样当前仅在 Apple Silicon macOS 被控端启用".into()),
        )
    }
}

pub fn chroma444_is_active() -> bool {
    CHROMA444.load(Ordering::Acquire) && !is_active() && chroma444_capability().0
}

pub fn chroma444_status() -> Chroma444Status {
    let (supported, detail) = chroma444_capability();
    let enabled = CHROMA444.load(Ordering::Acquire);
    let active = enabled && supported && !is_active();
    Chroma444Status {
        supported,
        enabled,
        active,
        detail,
    }
}

pub fn set_chroma444(enabled: bool) -> Chroma444Status {
    let (supported, detail) = chroma444_capability();
    let effective = enabled && supported;
    let prev = CHROMA444.swap(effective, Ordering::AcqRel);
    save_chroma444_pref(effective);
    if prev != effective {
        GENERATION.fetch_add(1, Ordering::AcqRel);
    }
    Chroma444Status {
        supported,
        enabled: effective,
        active: effective && !is_active(),
        detail,
    }
}

/// Whether this host supports end-to-end 10-bit HDR10 capture & HEVC Main10 hardware encoding.
pub fn capability() -> (bool, Option<String>) {
    #[cfg(target_os = "macos")]
    {
        let hevc = crate::host::encoder::available_codecs()
            .contains(&airhand_proto::session::Codec::H265);
        if hevc {
            (true, Some("VideoToolbox HEVC Main10 + SCK P010 (BT.2020 PQ)".into()))
        } else {
            (false, Some("Hardware HEVC encoder unavailable".into()))
        }
    }
    #[cfg(windows)]
    {
        let probe = super::win_hdr_vdd::probe();
        (probe.hdr10_ready, Some(probe.summary))
    }
    #[cfg(not(any(target_os = "macos", windows)))]
    {
        (false, Some("10-bit HDR10 host pipeline requires macOS or Windows".into()))
    }
}

/// Enable or disable 10-bit HDR10 capture/encoding on this host.
/// Returns `(supported, active, detail)`.
pub fn set_requested(enabled: bool) -> (bool, bool, Option<String>) {
    let (supported, detail) = capability();
    let effective = enabled && supported;
    let prev = REQUESTED.swap(effective, Ordering::AcqRel);
    if prev != effective {
        GENERATION.fetch_add(1, Ordering::AcqRel);
    }
    (supported, effective, detail)
}

pub fn is_active() -> bool {
    REQUESTED.load(Ordering::Acquire) && capability().0
}

pub fn generation() -> u64 {
    GENERATION.load(Ordering::Acquire)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fourcc_matches_x420() {
        assert_eq!(&PIXEL_FORMAT_P010_VIDEO_RANGE.to_be_bytes(), b"x420");
        assert_eq!(&PIXEL_FORMAT_32BGRA.to_be_bytes(), b"BGRA");
    }
}
