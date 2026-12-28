// Phase 3 isolated Tauri IPC wrappers, files-only intent registry, and client-side
// screenshot & screen recording helpers.
import { invoke } from "@tauri-apps/api/core";
import { isDesktopCustomAvailable } from "./phase2-api";
export {
  bytesToBase64,
  consumeFilesOnlyLaunch,
  fmtBytes,
  joinPath,
  markFilesOnlyLaunch,
  parentPath,
} from "./phase3-helpers";

export interface FsEntry {
  name: string;
  path: string;
  isDir: boolean;
  size: number;
  mtime: number | null;
}

export type FsRequest =
  | { op: "roots"; reqId: number }
  | { op: "list"; reqId: number; path: string }
  | { op: "stat"; reqId: number; path: string }
  | { op: "mkdir"; reqId: number; path: string }
  | { op: "remove"; reqId: number; path: string }
  | { op: "rename"; reqId: number; from: string; to: string }
  | { op: "readChunk"; reqId: number; path: string; offset: number; len: number }
  | { op: "writeChunk"; reqId: number; path: string; offset: number; dataB64: string; finish: boolean };

export type FsResponse =
  | { op: "roots"; reqId: number; home: string; dropTarget: string; roots: FsEntry[] }
  | { op: "list"; reqId: number; path: string; entries: FsEntry[] }
  | { op: "stat"; reqId: number; path: string; exists: boolean; size: number; partialSize: number }
  | { op: "readChunk"; reqId: number; offset: number; totalSize: number; eof: boolean; dataB64: string }
  | { op: "writeAck"; reqId: number; writtenOffset: number; finished: boolean }
  | { op: "ok"; reqId: number }
  | { op: "error"; reqId: number; message: string };

export interface ClipboardControlStatus {
  paused: boolean;
  lastError: string | null;
}

export interface MacClipItem {
  name: string;
  kind: string;
  size: number;
}

export interface MacClipFilesStatus {
  active: boolean;
  key: number;
  state: "idle" | "pending" | "staging" | "ready" | "error";
  items: MacClipItem[];
  totalBytes: number;
  transferredBytes: number;
  stagedPaths: string[];
  error: string | null;
}

export interface HostBattery {
  percent: number;
  charging: boolean;
}

function call<T>(cmd: string, args?: Record<string, unknown>): Promise<T> {
  if (!isDesktopCustomAvailable()) {
    return Promise.reject(new Error("Desktop-only feature"));
  }
  return invoke<T>(cmd, args);
}

export const phase3Api = {
  clipboardStatus: () => call<ClipboardControlStatus>("custom_clipboard_status"),
  clipboardSetPaused: (paused: boolean) => call<boolean>("custom_clipboard_set_paused", { paused }),
  macClipfilesStatus: () => call<MacClipFilesStatus>("custom_mac_clipfiles_status"),
  macClipfilesStage: () => call<void>("custom_mac_clipfiles_stage"),
  macClipfilesChoose: () => call<void>("custom_mac_clipfiles_choose"),
  localFs: (request: FsRequest) => call<FsResponse>("custom_local_fs", { request }),
};

/** One-click lossless PNG screenshot from the remote session `<canvas>`. */
export function saveCanvasScreenshot(canvas: HTMLCanvasElement, hostLabel: string): boolean {
  try {
    const url = canvas.toDataURL("image/png");
    const a = document.createElement("a");
    const stamp = new Date().toISOString().replace(/[:.]/g, "-").slice(0, 19);
    a.href = url;
    a.download = `airhand-${hostLabel || "screen"}-${stamp}.png`;
    document.body.appendChild(a);
    a.click();
    a.remove();
    return true;
  } catch {
    return false;
  }
}

/** Client-side WebM/MP4 recorder using `<canvas>.captureStream()`. Zero CPU impact on host. */
export class LocalCanvasRecorder {
  private recorder: MediaRecorder | null = null;
  private stream: MediaStream | null = null;
  private chunks: Blob[] = [];
  private label = "recording";

  start(canvas: HTMLCanvasElement, hostLabel: string): boolean {
    if (this.recorder || typeof MediaRecorder === "undefined" || !canvas.captureStream) {
      return false;
    }
    try {
      const stream = canvas.captureStream(60);
      this.stream = stream;
      const mime = [
        "video/webm;codecs=vp9",
        "video/webm;codecs=vp8",
        "video/webm",
        "video/mp4",
      ].find((m) => MediaRecorder.isTypeSupported(m));
      this.chunks = [];
      this.label = hostLabel || "session";
      const rec = mime ? new MediaRecorder(stream, { mimeType: mime }) : new MediaRecorder(stream);
      rec.ondataavailable = (ev) => {
        if (ev.data.size > 0) this.chunks.push(ev.data);
      };
      rec.onstop = () => {
        const ext = (rec.mimeType || "").includes("mp4") ? "mp4" : "webm";
        const blob = new Blob(this.chunks, { type: rec.mimeType || "video/webm" });
        const url = URL.createObjectURL(blob);
        const a = document.createElement("a");
        const stamp = new Date().toISOString().replace(/[:.]/g, "-").slice(0, 19);
        a.href = url;
        a.download = `airhand-${this.label}-${stamp}.${ext}`;
        document.body.appendChild(a);
        a.click();
        a.remove();
        window.setTimeout(() => URL.revokeObjectURL(url), 10_000);
        this.chunks = [];
      };
      rec.start(500);
      this.recorder = rec;
      return true;
    } catch {
      return false;
    }
  }

  stop() {
    if (!this.recorder) return;
    try {
      this.recorder.stop();
    } finally {
      this.recorder = null;
      this.stream?.getTracks().forEach((t) => t.stop());
      this.stream = null;
    }
  }

  get recording(): boolean {
    return this.recorder !== null;
  }
}
