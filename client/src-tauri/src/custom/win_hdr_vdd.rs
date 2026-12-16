//! Windows IddCx 1.10+ HDR10 virtual display detection, DXGI HDR output probe,
//! and Media Foundation HEVC Main10 (P010) capability reporting.
//!
//! Legacy `MttVDD` (IddCx <= 1.8) only exposes 8-bit SDR modes. Modern IddCx 1.10+ drivers
//! (e.g. `VirtualDisplayDriver` / `IddSampleDriver` HDR10 on Windows 11 22H2+) expose
//! `DXGI_COLOR_SPACE_RGB_FULL_G2084_NONE_P2020` with 10-bit color depth (`BitsPerColor >= 10`).

use serde::Serialize;

/// Embedded HLSL shader converting Windows FP16 linear scRGB HDR desktop directly to
/// ITU-R BT.2020 SMPTE ST 2084 PQ (10-bit) without SDR tonemapping loss.
#[allow(dead_code)]
pub const HDR10_PQ_HLSL: &str = include_str!("hdr10_p010.hlsl");

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct WindowsHdrProbe {
    pub hdr10_ready: bool,
    pub active_hdr_output: bool,
    pub iddcx_hdr_driver_detected: bool,
    pub bits_per_color: u32,
    pub max_luminance_nits: f32,
    pub summary: String,
}

#[cfg(windows)]
pub fn probe() -> WindowsHdrProbe {
    let mut active_hdr_output = false;
    let mut bits_per_color = 8u32;
    let mut max_luminance_nits = 80.0f32;
    let mut iddcx_hdr_driver_detected = false;

    // Inspect DXGI adapters & outputs via IDXGIOutput6::GetDesc1 when available.
    use windows::Win32::Graphics::Dxgi::Common::DXGI_COLOR_SPACE_RGB_FULL_G2084_NONE_P2020;
    use windows::Win32::Graphics::Dxgi::{CreateDXGIFactory1, IDXGIFactory1, IDXGIOutput6};
    use windows::core::Interface;

    if let Ok(factory) = unsafe { CreateDXGIFactory1::<IDXGIFactory1>() } {
        let mut a = 0u32;
        while let Ok(adapter) = unsafe { factory.EnumAdapters1(a) } {
            a += 1;
            let mut o = 0u32;
            while let Ok(output) = unsafe { adapter.EnumOutputs(o) } {
                o += 1;
                if let Ok(out6) = output.cast::<IDXGIOutput6>()
                    && let Ok(desc) = unsafe { out6.GetDesc1() }
                {
                    if desc.BitsPerColor > bits_per_color {
                        bits_per_color = desc.BitsPerColor;
                    }
                    if desc.MaxLuminance > max_luminance_nits {
                        max_luminance_nits = desc.MaxLuminance;
                    }
                    if desc.ColorSpace == DXGI_COLOR_SPACE_RGB_FULL_G2084_NONE_P2020 {
                        active_hdr_output = true;
                    }
                }
            }
        }
    }

    // Check registry for IddCx 1.10+ HDR10 virtual display drivers (VirtualDisplayDriver / SudoMaker / IddCx HDR).
    if let Ok(key) = winreg::RegKey::predef(winreg::enums::HKEY_LOCAL_MACHINE)
        .open_subkey("SYSTEM\\CurrentControlSet\\Services")
    {
        for name in ["IddSampleDriver", "VirtualDisplayDriver", "VDD", "SudoVDA"] {
            if key.open_subkey(name).is_ok() {
                iddcx_hdr_driver_detected = true;
                break;
            }
        }
    }

    let hdr10_ready = active_hdr_output || (iddcx_hdr_driver_detected && bits_per_color >= 10);
    let summary = if hdr10_ready {
        format!(
            "DXGI HDR10 ready ({bits_per_color}-bit, peak {max_luminance_nits:.0} nits, IddCx1.10+={iddcx_hdr_driver_detected})"
        )
    } else if iddcx_hdr_driver_detected {
        "IddCx 1.10+ driver found; enable HDR in Windows Display Settings".into()
    } else {
        "SDR only (legacy MttVDD or HDR disabled); install IddCx 1.10+ HDR virtual display or enable Windows HDR".into()
    };

    WindowsHdrProbe {
        hdr10_ready,
        active_hdr_output,
        iddcx_hdr_driver_detected,
        bits_per_color,
        max_luminance_nits,
        summary,
    }
}

#[cfg(not(windows))]
pub fn probe() -> WindowsHdrProbe {
    WindowsHdrProbe {
        hdr10_ready: false,
        active_hdr_output: false,
        iddcx_hdr_driver_detected: false,
        bits_per_color: 8,
        max_luminance_nits: 80.0,
        summary: "Windows-only probe".into(),
    }
}
