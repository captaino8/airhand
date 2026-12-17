//! macOS native Metal / `AVSampleBufferDisplayLayer` hardware video renderer (120Hz + 10-bit EDR/HDR10).
//!
//! Bypasses WKWebView WebCodecs & 2D Canvas compositing entirely:
//! * Parses Annex-B H.264/HEVC (including HEVC Main10) into `CMVideoFormatDescription` + `CMSampleBuffer`.
//! * Marks every sample buffer with `kCMSampleAttachmentKey_DisplayImmediately = true` for 0-frame queue delay.
//! * Enqueues directly onto a Metal-backed `AVSampleBufferDisplayLayer` inside a native `NSWindow`
//!   with `wantsExtendedDynamicRangeContent = YES` so Apple XDR displays present true 10-bit HDR10.

use std::ffi::c_void;
use std::ptr::{self, NonNull};
use std::sync::{LazyLock, Mutex};

use airhand_proto::media::{ColorMeta, VideoHeader};
use airhand_proto::session::Codec;
use dispatch2::DispatchQueue;
use objc2::msg_send;
use objc2::runtime::{AnyClass, AnyObject, Bool};
use objc2_core_foundation::{CFBoolean, CFDictionary, CFRetained, CFString, CFType};
use objc2_core_media::{
    CMBlockBuffer, CMFormatDescription, CMSampleBuffer, CMSampleTimingInfo, CMTime,
    kCMTimeInvalid,
};
use objc2_foundation::{NSPoint, NSRect, NSSize, NSString};
use tracing::{info, warn};

use super::native_renderer::parse_access_unit;

#[link(name = "CoreMedia", kind = "framework")]
unsafe extern "C" {
    fn CMVideoFormatDescriptionCreateFromH264ParameterSets(
        allocator: *const c_void,
        parameter_set_count: usize,
        parameter_set_pointers: *const *const u8,
        parameter_set_sizes: *const usize,
        nal_unit_header_length: i32,
        format_description_out: *mut *mut CMFormatDescription,
    ) -> i32;

    fn CMVideoFormatDescriptionCreateFromHEVCParameterSets(
        allocator: *const c_void,
        parameter_set_count: usize,
        parameter_set_pointers: *const *const u8,
        parameter_set_sizes: *const usize,
        nal_unit_header_length: i32,
        extensions: *const c_void,
        format_description_out: *mut *mut CMFormatDescription,
    ) -> i32;

    fn CMBlockBufferCreateWithMemoryBlock(
        structure_allocator: *const c_void,
        memory_block: *mut c_void,
        block_length: usize,
        block_allocator: *const c_void,
        custom_block_source: *const c_void,
        offset_to_data: usize,
        data_length: usize,
        flags: u32,
        block_buffer_out: *mut *mut CMBlockBuffer,
    ) -> i32;

    fn CMBlockBufferReplaceDataBytes(
        source_bytes: *const c_void,
        destination_buffer: *mut CMBlockBuffer,
        offset_into_destination: usize,
        data_length: usize,
    ) -> i32;

    fn CMSampleBufferCreateReady(
        allocator: *const c_void,
        data_buffer: *mut CMBlockBuffer,
        format_description: *const CMFormatDescription,
        num_samples: isize,
        num_sample_timing_entries: isize,
        sample_timing_array: *const CMSampleTimingInfo,
        num_sample_size_entries: isize,
        sample_size_array: *const usize,
        sample_buffer_out: *mut *mut CMSampleBuffer,
    ) -> i32;

    fn CMSampleBufferGetSampleAttachmentsArray(
        sbuf: *const CMSampleBuffer,
        create_if_necessary: u8,
    ) -> *mut c_void;

    static kCMSampleAttachmentKey_DisplayImmediately: *const CFString;
    fn CFArrayGetValueAtIndex(array: *const c_void, idx: isize) -> *mut c_void;
    fn CFDictionarySetValue(dict: *mut c_void, key: *const c_void, value: *const c_void);
}

struct NativeSurface {
    window: usize, // *mut AnyObject (retained NSWindow)
    layer: usize,  // *mut AnyObject (retained AVSampleBufferDisplayLayer)
    format: Option<CFRetained<CMFormatDescription>>,
    codec: Codec,
    param_hash: u64,
}

static SURFACE: LazyLock<Mutex<Option<NativeSurface>>> = LazyLock::new(|| Mutex::new(None));

/// Query the main macOS display's Extended Dynamic Range headroom (`> 1.0` on XDR / HDR monitors).
pub fn edr_headroom() -> f32 {
    unsafe {
        let Some(cls) = AnyClass::get(c"NSScreen") else {
            return 1.0;
        };
        let screen: *mut AnyObject = msg_send![cls, mainScreen];
        if screen.is_null() {
            return 1.0;
        }
        let val: f64 = msg_send![screen, maximumPotentialExtendedDynamicRangeColorComponentValue];
        if val.is_finite() && val >= 1.0 {
            val as f32
        } else {
            1.0
        }
    }
}

/// Open (or focus) the native Metal-backed `AVSampleBufferDisplayLayer` window on the main thread.
pub fn open(title: &str) -> Result<(), String> {
    let title = title.to_owned();
    let (tx, rx) = std::sync::mpsc::channel::<Result<(), String>>();
    DispatchQueue::main().exec_async(move || {
        let res = open_on_main(&title);
        let _ = tx.send(res);
    });
    rx.recv_timeout(std::time::Duration::from_secs(3))
        .map_err(|_| "timed out opening macOS Metal renderer window".to_owned())?
}

fn open_on_main(title: &str) -> Result<(), String> {
    let mut guard = SURFACE.lock().unwrap();
    if let Some(existing) = guard.as_ref() {
        unsafe {
            let win = existing.window as *mut AnyObject;
            let _: () = msg_send![win, makeKeyAndOrderFront: ptr::null_mut::<AnyObject>()];
        }
        return Ok(());
    }

    unsafe {
        // Dynamically load AVFoundation & QuartzCore so Cargo.toml requires zero new crates.
        libc::dlopen(
            c"/System/Library/Frameworks/AVFoundation.framework/AVFoundation".as_ptr(),
            libc::RTLD_LAZY,
        );
        libc::dlopen(
            c"/System/Library/Frameworks/QuartzCore.framework/QuartzCore".as_ptr(),
            libc::RTLD_LAZY,
        );

        let Some(win_cls) = AnyClass::get(c"NSWindow") else {
            return Err("NSWindow class unavailable".into());
        };
        let Some(layer_cls) = AnyClass::get(c"AVSampleBufferDisplayLayer") else {
            return Err("AVSampleBufferDisplayLayer class unavailable".into());
        };

        let rect = NSRect::new(NSPoint::new(120.0, 120.0), NSSize::new(1280.0, 720.0));
        // Titled | Closable | Miniaturizable | Resizable = 1 | 2 | 4 | 8 = 15; BackingStoreBuffered = 2
        let alloc: *mut AnyObject = msg_send![win_cls, alloc];
        let win: *mut AnyObject = msg_send![
            alloc,
            initWithContentRect: rect,
            styleMask: 15usize,
            backing: 2usize,
            defer: Bool::NO
        ];
        if win.is_null() {
            return Err("NSWindow init failed".into());
        }
        let ns_title = NSString::from_str(title);
        let _: () = msg_send![win, setTitle: &*ns_title];
        let _: () = msg_send![win, setReleasedWhenClosed: Bool::NO];

        let content_view: *mut AnyObject = msg_send![win, contentView];
        let layer: *mut AnyObject = msg_send![layer_cls, new];
        if layer.is_null() {
            let _: () = msg_send![win, release];
            return Err("AVSampleBufferDisplayLayer alloc failed".into());
        }
        // Enable 10-bit Extended Dynamic Range (EDR / HDR10) on Apple XDR displays when supported.
        let responds_edr: Bool =
            msg_send![layer, respondsToSelector: objc2::sel!(setWantsExtendedDynamicRangeContent:)];
        if responds_edr.as_bool() {
            let _: () = msg_send![layer, setWantsExtendedDynamicRangeContent: Bool::YES];
        }
        let gravity = NSString::from_str("AVLayerVideoGravityResizeAspect");
        let _: () = msg_send![layer, setVideoGravity: &*gravity];
        let bounds: NSRect = msg_send![content_view, bounds];
        let _: () = msg_send![layer, setFrame: bounds];
        // kCALayerWidthSizable (2) | kCALayerHeightSizable (16) = 18
        let _: () = msg_send![layer, setAutoresizingMask: 18u32];

        // Set dark window background so it never flashes solid white before first keyframe arrives.
        if let Some(color_cls) = AnyClass::get(c"NSColor") {
            let black: *mut AnyObject = msg_send![color_cls, blackColor];
            if !black.is_null() {
                let _: () = msg_send![win, setBackgroundColor: black];
            }
        }

        // Apple AppKit layer-hosting contract: MUST call setLayer: BEFORE setWantsLayer:YES!
        let _: () = msg_send![content_view, setLayer: layer];
        let _: () = msg_send![content_view, setWantsLayer: Bool::YES];
        let _: () = msg_send![win, makeKeyAndOrderFront: ptr::null_mut::<AnyObject>()];

        info!(
            edr = edr_headroom(),
            "macOS native Metal / AVSampleBufferDisplayLayer renderer opened"
        );
        *guard = Some(NativeSurface {
            window: win as usize,
            layer: layer as usize,
            format: None,
            codec: Codec::H264,
            param_hash: 0,
        });
    }
    Ok(())
}

/// Close and release the native Metal renderer window cleanly on the main thread.
pub fn close() {
    let taken = SURFACE.lock().unwrap().take();
    if let Some(surf) = taken {
        DispatchQueue::main().exec_async(move || unsafe {
            let layer = surf.layer as *mut AnyObject;
            let win = surf.window as *mut AnyObject;
            let _: () = msg_send![layer, flushAndRemoveImage];
            let _: () = msg_send![win, orderOut: ptr::null_mut::<AnyObject>()];
            let _: () = msg_send![layer, release];
            let _: () = msg_send![win, release];
        });
    }
}

/// Hardware-decode & present one video frame directly on the Metal `AVSampleBufferDisplayLayer`.
pub fn submit(header: VideoHeader, color: Option<ColorMeta>, annexb: &[u8]) -> bool {
    if !matches!(header.codec, Codec::H264 | Codec::H265) {
        return false;
    }
    let au = parse_access_unit(header.codec, annexb);
    let mut guard = SURFACE.lock().unwrap();
    let Some(surf) = guard.as_mut() else {
        return false;
    };

    // Update CMVideoFormatDescription whenever parameter sets arrive (keyframe / resolution / HDR change).
    if !au.param_sets.is_empty() {
        let mut h = 0xcbf2_9ce4_8422_2325u64;
        for ps in &au.param_sets {
            for &b in *ps {
                h ^= u64::from(b);
                h = h.wrapping_mul(0x1000_0000_01b3);
            }
        }
        if surf.format.is_none() || surf.codec != header.codec || surf.param_hash != h {
            match build_format_desc(header.codec, &au.param_sets, color) {
                Ok(desc) => {
                    surf.format = Some(desc);
                    surf.codec = header.codec;
                    surf.param_hash = h;
                }
                Err(e) => {
                    warn!("native macOS format description creation failed: {e}");
                    return false;
                }
            }
        }
    }

    if au.length_prefixed.is_empty() {
        return false;
    }
    let Some(fmt) = surf.format.as_ref() else {
        return false;
    };

    let sample = match build_sample_buffer(fmt, &au.length_prefixed) {
        Ok(sb) => sb,
        Err(e) => {
            warn!("native macOS CMSampleBuffer build failed: {e}");
            return false;
        }
    };

    unsafe {
        let layer = surf.layer as *mut AnyObject;
        // Recover cleanly if AVSampleBufferDisplayLayer entered Failed state (status == 2).
        let status: isize = msg_send![layer, status];
        if status == 2 {
            let _: () = msg_send![layer, flush];
        }
        let sb_ptr = CFRetained::as_ptr(&sample).as_ptr();
        let _: () = msg_send![layer, enqueueSampleBuffer: sb_ptr];
    }
    true
}

fn build_format_desc(
    codec: Codec,
    param_sets: &[&[u8]],
    color: Option<ColorMeta>,
) -> Result<CFRetained<CMFormatDescription>, String> {
    let ptrs: Vec<*const u8> = param_sets.iter().map(|s| s.as_ptr()).collect();
    let sizes: Vec<usize> = param_sets.iter().map(|s| s.len()).collect();
    let mut out: *mut CMFormatDescription = ptr::null_mut();

    let status = match codec {
        Codec::H264 => unsafe {
            CMVideoFormatDescriptionCreateFromH264ParameterSets(
                ptr::null(),
                ptrs.len(),
                ptrs.as_ptr(),
                sizes.as_ptr(),
                4,
                &mut out,
            )
        },
        Codec::H265 => {
            // Attach explicit BT.2020 + PQ extensions when receiving 10-bit HDR10 stream.
            let ext_dict = color.filter(|c| c.is_hdr()).map(|_| {
                let k_prim = CFString::from_static_str("CVImageBufferColorPrimaries");
                let k_xfer = CFString::from_static_str("CVImageBufferTransferFunction");
                let k_mat = CFString::from_static_str("CVImageBufferYCbCrMatrix");
                let v_bt2020 = CFString::from_static_str("ITU_R_2020");
                let v_pq = CFString::from_static_str("SMPTE_ST_2084_PQ");
                CFDictionary::<CFString, CFType>::from_slices(
                    &[&*k_prim, &*k_xfer, &*k_mat],
                    &[&*v_bt2020, &*v_pq, &*v_bt2020],
                )
            });
            let ext_ptr: *const c_void = ext_dict
                .as_ref()
                .map(|d| CFRetained::as_ptr(d).as_ptr().cast_const().cast())
                .unwrap_or(ptr::null());
            unsafe {
                CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                    ptr::null(),
                    ptrs.len(),
                    ptrs.as_ptr(),
                    sizes.as_ptr(),
                    4,
                    ext_ptr,
                    &mut out,
                )
            }
        }
        _ => return Err("unsupported codec".into()),
    };
    if status != 0 || out.is_null() {
        return Err(format!("CMVideoFormatDescriptionCreate failed (OSStatus {status})"));
    }
    Ok(unsafe { CFRetained::from_raw(NonNull::new_unchecked(out)) })
}

fn build_sample_buffer(
    format: &CMFormatDescription,
    avcc_bytes: &[u8],
) -> Result<CFRetained<CMSampleBuffer>, String> {
    let mut block: *mut CMBlockBuffer = ptr::null_mut();
    let status = unsafe {
        CMBlockBufferCreateWithMemoryBlock(
            ptr::null(),
            ptr::null_mut(),
            avcc_bytes.len(),
            ptr::null(),
            ptr::null(),
            0,
            avcc_bytes.len(),
            0,
            &mut block,
        )
    };
    if status != 0 || block.is_null() {
        return Err(format!("CMBlockBufferCreate failed ({status})"));
    }
    let block_ret = unsafe { CFRetained::from_raw(NonNull::new_unchecked(block)) };
    let copy_st = unsafe {
        CMBlockBufferReplaceDataBytes(
            avcc_bytes.as_ptr().cast(),
            block,
            0,
            avcc_bytes.len(),
        )
    };
    if copy_st != 0 {
        return Err(format!("CMBlockBufferReplaceDataBytes failed ({copy_st})"));
    }

    let timing = CMSampleTimingInfo {
        duration: unsafe { kCMTimeInvalid },
        presentationTimeStamp: unsafe { CMTime::new(0, 1_000_000) },
        decodeTimeStamp: unsafe { kCMTimeInvalid },
    };
    let sample_size = avcc_bytes.len();
    let mut sb: *mut CMSampleBuffer = ptr::null_mut();
    let sb_st = unsafe {
        CMSampleBufferCreateReady(
            ptr::null(),
            block,
            format,
            1,
            1,
            &timing,
            1,
            &sample_size,
            &mut sb,
        )
    };
    drop(block_ret);
    if sb_st != 0 || sb.is_null() {
        return Err(format!("CMSampleBufferCreateReady failed ({sb_st})"));
    }
    // Tag `DisplayImmediately = true` so macOS presents with 0-frame queue delay.
    unsafe {
        let arr = CMSampleBufferGetSampleAttachmentsArray(sb, 1);
        if !arr.is_null() {
            let dict = CFArrayGetValueAtIndex(arr, 0);
            if !dict.is_null() {
                CFDictionarySetValue(
                    dict,
                    kCMSampleAttachmentKey_DisplayImmediately.cast(),
                    (CFBoolean::new(true) as *const CFBoolean).cast(),
                );
            }
        }
    }
    Ok(unsafe { CFRetained::from_raw(NonNull::new_unchecked(sb)) })
}
