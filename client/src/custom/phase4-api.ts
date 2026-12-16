// Phase 4 isolated Tauri IPC wrappers for Native Metal/D3D11 Renderer and 10-bit HDR10.
import { invoke } from "@tauri-apps/api/core";
import { isDesktopCustomAvailable } from "./phase2-api";

export interface NativeRendererStatus {
  supported: boolean;
  backend: string;
  active: boolean;
  channel: number | null;
  hdrActive: boolean;
  edrHeadroom: number;
  framesPresented: number;
  width: number;
  height: number;
  codec: string;
}

export interface HostHdrState {
  supported: boolean;
  active: boolean;
  detail?: string;
}

function call<T>(cmd: string, args?: Record<string, unknown>): Promise<T> {
  if (!isDesktopCustomAvailable()) {
    return Promise.reject(new Error("Desktop-only feature"));
  }
  return invoke<T>(cmd, args);
}

export const phase4Api = {
  nativeStatus: () => call<NativeRendererStatus>("custom_native_renderer_status"),
  nativeAttach: (channel: number, title: string) =>
    call<NativeRendererStatus>("custom_native_renderer_attach", { channel, title }),
  nativeDetach: () => call<NativeRendererStatus>("custom_native_renderer_detach"),
  hdrHostProbe: () =>
    call<{
      supported: boolean;
      active: boolean;
      detail: string | null;
    }>("custom_hdr_host_probe"),
};
