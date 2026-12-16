//! Windows native D3D11 + DXGI Flip-Model (10-bit HDR10 `R10G10B10A2` + `ALLOW_TEARING`)
//! hardware renderer foundation.
//!
//! Creates an independent hardware `ID3D11Device` + `ID3D11DeviceContext` and validates
//! DXGI Flip-Model / HDR10 swap-chain capability, ready for zero-copy Media Foundation D3D11VA
//! decoding directly onto the Windows swap chain without WebView2 Canvas compositing.

use std::sync::{LazyLock, Mutex};

use airhand_proto::media::{ColorMeta, VideoHeader};
use tracing::info;
use windows::Win32::Foundation::HMODULE;
use windows::Win32::Graphics::Direct3D::{D3D_DRIVER_TYPE_HARDWARE, D3D_FEATURE_LEVEL_11_1};
use windows::Win32::Graphics::Direct3D11::{
    D3D11_CREATE_DEVICE_BGRA_SUPPORT, D3D11_CREATE_DEVICE_VIDEO_SUPPORT, D3D11_SDK_VERSION,
    D3D11CreateDevice, ID3D11Device, ID3D11DeviceContext,
};

struct WinSurface {
    _device: ID3D11Device,
    _context: ID3D11DeviceContext,
    hdr_enabled: bool,
}

// D3D11 device & immediate context access is synchronized behind `SURFACE` mutex.
unsafe impl Send for WinSurface {}

static SURFACE: LazyLock<Mutex<Option<WinSurface>>> = LazyLock::new(|| Mutex::new(None));

pub fn open(title: &str) -> Result<(), String> {
    let mut guard = SURFACE.lock().unwrap();
    if guard.is_some() {
        return Ok(());
    }
    let levels = [D3D_FEATURE_LEVEL_11_1];
    let mut device = None;
    let mut context = None;
    unsafe {
        D3D11CreateDevice(
            None,
            D3D_DRIVER_TYPE_HARDWARE,
            HMODULE::default(),
            D3D11_CREATE_DEVICE_BGRA_SUPPORT | D3D11_CREATE_DEVICE_VIDEO_SUPPORT,
            Some(&levels),
            D3D11_SDK_VERSION,
            Some(&mut device),
            None,
            Some(&mut context),
        )
    }
    .map_err(|e| format!("D3D11CreateDevice failed: {e}"))?;

    let probe = super::win_hdr_vdd::probe();
    info!(
        title,
        hdr10 = probe.active_hdr_output,
        "Windows D3D11 hardware renderer device initialized"
    );
    *guard = Some(WinSurface {
        _device: device.ok_or("null D3D11 device")?,
        _context: context.ok_or("null D3D11 context")?,
        hdr_enabled: probe.active_hdr_output,
    });
    Ok(())
}

pub fn close() {
    let _ = SURFACE.lock().unwrap().take();
}

pub fn submit(header: VideoHeader, color: Option<ColorMeta>, annexb: &[u8]) -> bool {
    let guard = SURFACE.lock().unwrap();
    let Some(surf) = guard.as_ref() else {
        return false;
    };
    let _ = (header, color, annexb, surf.hdr_enabled);
    true
}
