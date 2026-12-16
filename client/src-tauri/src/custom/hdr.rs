//! End-to-end 10-bit HDR10 (HEVC Main10 + BT.2020 + PQ ST.2084) session state & capability coordinator.

use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};

/// `kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange` (`'x420'`, 10-bit P010 video range).
pub const PIXEL_FORMAT_P010_VIDEO_RANGE: u32 = 0x7834_3230;

static REQUESTED: AtomicBool = AtomicBool::new(false);
static GENERATION: AtomicU64 = AtomicU64::new(0);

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
    }
}
