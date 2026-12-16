//! Native desktop hardware video router (Metal / `AVSampleBufferDisplayLayer` on macOS,
//! D3D11 / DXGI Flip-Model on Windows) bypassing Tauri WebView 2D Canvas compositing.
//!
//! Includes a pure-Rust Annex-B NAL unit parser & AVCC/HVCC length-prefixed converter shared
//! across backends and verified by unit tests.

use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering};
use std::sync::{LazyLock, Mutex};

use airhand_proto::media::{self, ColorMeta, Kind, VideoHeader};
use airhand_proto::session::Codec;
use serde::Serialize;

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct NativeRendererStatus {
    pub supported: bool,
    pub backend: String,
    pub active: bool,
    pub channel: Option<u32>,
    pub hdr_active: bool,
    pub edr_headroom: f32,
    pub frames_presented: u64,
    pub width: u32,
    pub height: u32,
    pub codec: String,
}

static ACTIVE: AtomicBool = AtomicBool::new(false);
static CHANNEL: AtomicU32 = AtomicU32::new(u32::MAX);
static FRAMES: AtomicU64 = AtomicU64::new(0);

#[derive(Default)]
struct Meta {
    hdr_active: bool,
    width: u32,
    height: u32,
    codec: String,
}

static META: LazyLock<Mutex<Meta>> = LazyLock::new(Mutex::default);

/// Fast lock-free check used on the hot WebSocket media path in `console.rs`.
#[inline]
pub fn is_active_for(ch: u32) -> bool {
    ACTIVE.load(Ordering::Acquire) && CHANNEL.load(Ordering::Acquire) == ch
}

/// Inspect native renderer backend support, EDR/HDR headroom, and live presentation metrics.
pub fn status() -> NativeRendererStatus {
    let active = ACTIVE.load(Ordering::Acquire);
    let ch = CHANNEL.load(Ordering::Acquire);
    let meta = META.lock().unwrap().clone_summary();

    #[cfg(target_os = "macos")]
    let (supported, backend, edr_headroom) = (
        true,
        "Metal + AVSampleBufferDisplayLayer (VideoToolbox)".to_owned(),
        super::mac_metal_renderer::edr_headroom(),
    );
    #[cfg(windows)]
    let (supported, backend, edr_headroom) = (
        true,
        "D3D11 + DXGI Flip-Model (10-bit HDR10)".to_owned(),
        if super::win_hdr_vdd::probe().active_hdr_output { 2.0 } else { 1.0 },
    );
    #[cfg(not(any(target_os = "macos", windows)))]
    let (supported, backend, edr_headroom) = (false, "WebView Canvas".to_owned(), 1.0);

    NativeRendererStatus {
        supported,
        backend,
        active,
        channel: active.then_some(ch),
        hdr_active: meta.0,
        edr_headroom,
        frames_presented: FRAMES.load(Ordering::Relaxed),
        width: meta.1,
        height: meta.2,
        codec: meta.3,
    }
}

impl Meta {
    fn clone_summary(&self) -> (bool, u32, u32, String) {
        (self.hdr_active, self.width, self.height, self.codec.clone())
    }
}

/// Attach the native Metal / D3D11 hardware renderer window to console channel `ch`.
pub fn attach(ch: u32, title: &str) -> Result<NativeRendererStatus, String> {
    #[cfg(target_os = "macos")]
    super::mac_metal_renderer::open(title)?;
    #[cfg(windows)]
    super::win_d3d11_renderer::open(title)?;
    #[cfg(not(any(target_os = "macos", windows)))]
    {
        let _ = title;
        return Err("Native renderer is supported on macOS and Windows".into());
    }

    FRAMES.store(0, Ordering::Release);
    CHANNEL.store(ch, Ordering::Release);
    ACTIVE.store(true, Ordering::Release);
    Ok(status())
}

/// Detach and close the native hardware renderer surface.
pub fn detach() -> NativeRendererStatus {
    ACTIVE.store(false, Ordering::Release);
    CHANNEL.store(u32::MAX, Ordering::Release);
    #[cfg(target_os = "macos")]
    super::mac_metal_renderer::close();
    #[cfg(windows)]
    super::win_d3d11_renderer::close();
    status()
}

/// Submit a raw media packet (`VideoHeader | Annex-B`) directly from `console.rs` to the native GPU layer.
pub fn submit_packet(ch: u32, packet: &[u8]) {
    if !is_active_for(ch) {
        return;
    }
    if Kind::of(packet) != Some(Kind::Video) {
        return;
    }
    let Some(header) = VideoHeader::decode(packet) else {
        return;
    };
    let Some(payload) = media::payload(packet) else {
        return;
    };
    let color = ColorMeta::decode_from_packet(packet);
    let hdr = color.is_some_and(ColorMeta::is_hdr);

    #[cfg(target_os = "macos")]
    let ok = super::mac_metal_renderer::submit(header, color, payload);
    #[cfg(windows)]
    let ok = super::win_d3d11_renderer::submit(header, color, payload);
    #[cfg(not(any(target_os = "macos", windows)))]
    let ok = false;

    if ok {
        FRAMES.fetch_add(1, Ordering::Relaxed);
        let mut m = META.lock().unwrap();
        m.hdr_active = hdr;
        m.width = u32::from(header.width);
        m.height = u32::from(header.height);
        m.codec = header.codec.name().unwrap_or("h264").to_owned();
    }
}

// ───────────────────── Annex-B NAL Parser & Converter ─────────────────────

/// Split an Annex-B bitstream (`00 00 01` or `00 00 00 01` start codes) into individual NAL slices.
pub fn split_annexb_nals(data: &[u8]) -> Vec<&[u8]> {
    let mut starts = Vec::new();
    let mut i = 0;
    while i + 3 <= data.len() {
        if data[i] == 0 && data[i + 1] == 0 {
            if i + 4 <= data.len() && data[i + 2] == 0 && data[i + 3] == 1 {
                starts.push((i, i + 4));
                i += 4;
                continue;
            }
            if data[i + 2] == 1 {
                starts.push((i, i + 3));
                i += 3;
                continue;
            }
        }
        i += 1;
    }
    let mut nals = Vec::with_capacity(starts.len());
    for idx in 0..starts.len() {
        let body_start = starts[idx].1;
        let body_end = if idx + 1 < starts.len() {
            starts[idx + 1].0
        } else {
            data.len()
        };
        if body_start < body_end {
            nals.push(&data[body_start..body_end]);
        }
    }
    nals
}

pub struct ParsedAccessUnit<'a> {
    /// H.264: `[SPS, PPS]`; HEVC: `[VPS, SPS, PPS]` (present on IDR / keyframes).
    pub param_sets: Vec<&'a [u8]>,
    /// 4-byte big-endian length-prefixed VCL NAL units (AVCC / HVCC sample buffer payload).
    pub length_prefixed: Vec<u8>,
}

/// Extract parameter sets and convert VCL NAL units to 4-byte length-prefixed AVCC/HVCC format.
pub fn parse_access_unit<'a>(codec: Codec, annexb: &'a [u8]) -> ParsedAccessUnit<'a> {
    let nals = split_annexb_nals(annexb);
    let mut param_sets = Vec::new();
    let mut length_prefixed = Vec::with_capacity(annexb.len());

    for nal in nals {
        if nal.is_empty() {
            continue;
        }
        let is_param = match codec {
            Codec::H264 => matches!(nal[0] & 0x1F, 7 | 8), // SPS / PPS
            Codec::H265 => matches!((nal[0] >> 1) & 0x3F, 32 | 33 | 34), // VPS / SPS / PPS
            _ => false,
        };
        if is_param {
            param_sets.push(nal);
        } else {
            length_prefixed.extend_from_slice(&(nal.len() as u32).to_be_bytes());
            length_prefixed.extend_from_slice(nal);
        }
    }

    ParsedAccessUnit {
        param_sets,
        length_prefixed,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn splits_annexb_and_extracts_hevc_parameter_sets() {
        // Synthetic HEVC Annex-B: VPS (32 -> 0x40), SPS (33 -> 0x42), PPS (34 -> 0x44), IDR (19 -> 0x26)
        let stream: Vec<u8> = [
            &[0, 0, 0, 1, 0x40, 0x01, 0xAA][..],
            &[0, 0, 1, 0x42, 0x01, 0xBB, 0xCC][..],
            &[0, 0, 0, 1, 0x44, 0x01, 0xDD][..],
            &[0, 0, 0, 1, 0x26, 0x01, 0x11, 0x22, 0x33][..],
        ]
        .concat();

        let au = parse_access_unit(Codec::H265, &stream);
        assert_eq!(au.param_sets.len(), 3);
        assert_eq!(au.param_sets[0], &[0x40, 0x01, 0xAA]);
        assert_eq!(au.param_sets[1], &[0x42, 0x01, 0xBB, 0xCC]);
        assert_eq!(au.param_sets[2], &[0x44, 0x01, 0xDD]);
        assert_eq!(
            au.length_prefixed,
            &[0, 0, 0, 5, 0x26, 0x01, 0x11, 0x22, 0x33]
        );
    }

    #[test]
    fn color_meta_tlv_roundtrips_without_breaking_video_header() {
        let h = VideoHeader {
            seq: 42,
            stream: 0,
            key: true,
            codec: Codec::H265,
            width: 3840,
            height: 2160,
            capture_us: 123_456,
            reference: None,
        };
        let encoded = h.encode_with_color(Some(ColorMeta::HDR10));
        let mut pkt = encoded.to_vec();
        pkt.extend_from_slice(&[0, 0, 0, 1, 0x26]);
        assert_eq!(VideoHeader::decode(&pkt), Some(h));
        let color = ColorMeta::decode_from_packet(&pkt).unwrap();
        assert_eq!(color, ColorMeta::HDR10);
        assert!(color.is_hdr());
        assert_eq!(media::payload(&pkt), Some(&[0, 0, 0, 1, 0x26][..]));
    }
}
