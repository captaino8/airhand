//! End-to-end 10-bit HDR10 (HEVC Main10 + BT.2020 + PQ ST.2084) and HEVC 4:4:4 chroma coordinator.

use std::collections::HashMap;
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
pub struct SavedVirtualDisplayPref {
    pub width: u32,
    pub height: u32,
    pub scale: u32,
    pub follow: bool,
}

/// 会话默认值，或者一台设备对它们的覆盖（没有写的项跟随全局）。总是整组替换。
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SavedSessionPref {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub clipboard: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub auto_fullscreen: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub shortcuts: Option<String>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SavedDeviceSessionPref {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session: Option<SavedSessionPref>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub quality: Option<SavedQualityPref>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub virtual_display: Option<SavedVirtualDisplayPref>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub audio: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub host_mute: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub privacy: Option<bool>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct QualityPrefs {
    #[serde(default)]
    pub session_defaults: Option<SavedSessionPref>,
    #[serde(default)]
    pub enhance: Option<String>,
    #[serde(default)]
    pub default_quality: Option<SavedQualityPref>,
    #[serde(default)]
    pub local_cursor: Option<bool>,
    #[serde(default)]
    pub scroll_style: Option<String>,
    #[serde(default)]
    pub toolbar_edge: Option<String>,
    #[serde(default)]
    pub route: Option<String>,
    #[serde(default)]
    pub audio_default: Option<bool>,
    #[serde(default)]
    pub device_prefs: HashMap<String, SavedDeviceSessionPref>,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct QualityPrefsPatch {
    #[serde(default)]
    pub session_defaults: Option<SavedSessionPref>,
    #[serde(default)]
    pub enhance: Option<String>,
    #[serde(default)]
    pub default_quality: Option<SavedQualityPref>,
    #[serde(default)]
    pub local_cursor: Option<bool>,
    #[serde(default)]
    pub scroll_style: Option<String>,
    #[serde(default)]
    pub toolbar_edge: Option<String>,
    #[serde(default)]
    pub route: Option<String>,
    #[serde(default)]
    pub audio_default: Option<bool>,
    #[serde(default)]
    pub device_key: Option<String>,
    #[serde(default)]
    pub device_pref: Option<SavedDeviceSessionPref>,
    #[serde(default)]
    pub device_prefs: Option<HashMap<String, SavedDeviceSessionPref>>,
}

fn quality_prefs_path() -> PathBuf {
    super::account::user_custom_dir().join("custom-quality-prefs.json")
}

pub fn load_quality_prefs() -> QualityPrefs {
    let primary = quality_prefs_path();
    std::fs::read_to_string(&primary)
        .ok()
        .or_else(|| {
            super::account::legacy_config_dir()
                .filter(|d| Some(d.as_path()) != primary.parent())
                .and_then(|d| std::fs::read_to_string(d.join("custom-quality-prefs.json")).ok())
        })
        .and_then(|s| serde_json::from_str::<QualityPrefs>(&s).ok())
        .unwrap_or_default()
}

fn merge_device_pref(dst: &mut SavedDeviceSessionPref, src: SavedDeviceSessionPref) {
    if src.session.is_some() {
        dst.session = src.session;
    }
    if src.quality.is_some() {
        dst.quality = src.quality;
    }
    if src.virtual_display.is_some() {
        dst.virtual_display = src.virtual_display;
    }
    if src.audio.is_some() {
        dst.audio = src.audio;
    }
    if src.host_mute.is_some() {
        dst.host_mute = src.host_mute;
    }
    if src.privacy.is_some() {
        dst.privacy = src.privacy;
    }
}

pub fn save_quality_prefs_patch(patch: QualityPrefsPatch) -> QualityPrefs {
    let mut prefs = load_quality_prefs();
    if let Some(e) = patch.enhance {
        if matches!(e.as_str(), "off" | "low" | "medium" | "high") {
            prefs.enhance = Some(e);
        }
    }
    if let Some(q) = patch.default_quality {
        prefs.default_quality = Some(q);
    }
    if let Some(lc) = patch.local_cursor {
        prefs.local_cursor = Some(lc);
    }
    if let Some(ss) = patch.scroll_style {
        if matches!(ss.as_str(), "auto" | "edge" | "proportional" | "drag") {
            prefs.scroll_style = Some(ss);
        }
    }
    if let Some(te) = patch.toolbar_edge {
        if matches!(te.as_str(), "top" | "bottom" | "left" | "right") {
            prefs.toolbar_edge = Some(te);
        }
    }
    if let Some(rt) = patch.route {
        if matches!(rt.as_str(), "auto" | "preferDirect" | "relayOnly") {
            prefs.route = Some(rt);
        }
    }
    if let Some(s) = patch.session_defaults {
        prefs.session_defaults = Some(s);
    }
    if let Some(ad) = patch.audio_default {
        prefs.audio_default = Some(ad);
    }
    if let (Some(key), Some(dp)) = (patch.device_key, patch.device_pref) {
        let k = key.trim().to_ascii_lowercase();
        if !k.is_empty() {
            let entry = prefs.device_prefs.entry(k).or_default();
            merge_device_pref(entry, dp);
        }
    }
    if let Some(map) = patch.device_prefs {
        for (raw_k, dp) in map {
            let k = raw_k.trim().to_ascii_lowercase();
            if !k.is_empty() {
                let entry = prefs.device_prefs.entry(k).or_default();
                merge_device_pref(entry, dp);
            }
        }
    }
    // Cap stored per-device entries to keep file compact.
    if prefs.device_prefs.len() > 128 {
        let overflow = prefs.device_prefs.len() - 128;
        let drop_keys: Vec<String> = prefs.device_prefs.keys().take(overflow).cloned().collect();
        for k in drop_keys {
            prefs.device_prefs.remove(&k);
        }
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
    super::account::user_custom_dir().join("custom-chroma444.json")
}

fn load_chroma444_pref() -> bool {
    let primary = chroma444_pref_path();
    std::fs::read_to_string(&primary)
        .ok()
        .or_else(|| {
            super::account::legacy_config_dir()
                .filter(|d| Some(d.as_path()) != primary.parent())
                .and_then(|d| std::fs::read_to_string(d.join("custom-chroma444.json")).ok())
        })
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

    #[test]
    fn session_overrides_replace_the_group_and_leave_the_rest() {
        let parse = |s: &str| serde_json::from_str::<SavedDeviceSessionPref>(s).unwrap();
        let mut saved = parse(r#"{"audio":false,"session":{"clipboard":false,"autoFullscreen":true}}"#);
        merge_device_pref(&mut saved, parse(r#"{"privacy":true}"#));
        assert_eq!(saved.session.as_ref().unwrap().clipboard, Some(false));
        merge_device_pref(
            &mut saved,
            parse(r#"{"session":{"clipboard":null,"shortcuts":"focus"}}"#),
        );
        assert_eq!(
            serde_json::to_string(&saved).unwrap(),
            r#"{"session":{"shortcuts":"focus"},"audio":false,"privacy":true}"#
        );
    }
}
