// Isolated Phase 3 session overlay tools:
// * Dual-pane file manager drawer (+ auto-open for headless Files-Only sessions)
// * Drag-and-drop file upload to probed remote target folder (`DropTargetProbe`)
// * macOS quick-receive pasteboard pill (`⌘+V` ready / stage / save-to-folder)
// * One-click clipboard pause toggle + error toast
// * Client-side 1-click screenshot (PNG) & screen recording (WebM)
// * Remote laptop low-battery (<15%) warning banner
import { useEffect, useRef, useState } from "react";
import type { RemoteSession } from "../lib/session";
import { CODEC_LABEL } from "../lib/presets";
import { fmtKbps } from "../components/QualityPanel";
import { isDesktopCustomAvailable } from "./phase2-api";
import { FileManagerDrawer } from "./FileManagerDrawer";
import { UNLOCK_MANAGE_EVENT } from "./SessionUnlockBar";
import {
  LocalCanvasRecorder,
  bytesToBase64,
  consumeFilesOnlyLaunch,
  fmtBytes,
  joinPath,
  phase3Api,
  saveCanvasScreenshot,
  type MacClipFilesStatus,
} from "./phase3-api";

const DROP_CHUNK = 192 * 1024;
const HUD_STORAGE_KEY = "airhand.custom.telemetryHud";

function loadHudPref(): boolean {
  try {
    return window.localStorage.getItem(HUD_STORAGE_KEY) === "1";
  } catch {
    return false;
  }
}

export const SESSION_TOOLS_EVENT = "airhand:session-tools-action";
export const SESSION_TOOLS_STATE_EVENT = "airhand:session-tools-state";
export type SessionToolsAction =
  | "toggleFiles"
  | "toggleHud"
  | "screenshot"
  | "toggleRecord"
  | "toggleClipboardPause"
  | "refreshFrame"
  | "lockRemote"
  | "openUnlock";

export function dispatchSessionToolsAction(sessionId: string, action: SessionToolsAction) {
  window.dispatchEvent(new CustomEvent(SESSION_TOOLS_EVENT, { detail: { sessionId, action } }));
}

export function SessionToolsBar({ s }: { s: RemoteSession }) {
  const [fmOpen, setFmOpen] = useState(false);
  const [hudOpen, setHudOpen] = useState<boolean>(loadHudPref);
  const [clipPaused, setClipPaused] = useState(false);
  const [clipToast, setClipToast] = useState<string | null>(null);
  const [macOffer, setMacOffer] = useState<MacClipFilesStatus | null>(null);
  const [recording, setRecording] = useState(false);
  const [dropProgress, setDropProgress] = useState<{
    name: string;
    targetDir: string;
    done: number;
    total: number;
  } | null>(null);
  const [draggingFiles, setDraggingFiles] = useState(false);
  const recorderRef = useRef(new LocalCanvasRecorder());

  // Auto-open dual-pane file manager when launched in headless "Files-Only" mode.
  useEffect(() => {
    if (s.state === "live" && consumeFilesOnlyLaunch(s.code)) {
      setFmOpen(true);
    }
  }, [s.state, s.code]);

  // Poll desktop clipboard pause/error status and macOS quick-receive offer status.
  useEffect(() => {
    if (!isDesktopCustomAvailable()) return;
    let alive = true;
    const poll = async () => {
      try {
        const [cs, ms] = await Promise.all([
          phase3Api.clipboardStatus(),
          phase3Api.macClipfilesStatus(),
        ]);
        if (!alive) return;
        setClipPaused(cs.paused);
        if (cs.lastError) setClipToast(cs.lastError);
        setMacOffer(ms.active ? ms : null);
      } catch {
        // ignore non-desktop
      }
    };
    void poll();
    const id = window.setInterval(() => void poll(), 1500);
    return () => {
      alive = false;
      window.clearInterval(id);
    };
  }, []);

  // Stop local recording cleanly on unmount.
  useEffect(() => {
    const rec = recorderRef.current;
    return () => {
      if (rec.recording) rec.stop();
    };
  }, []);

  // Intercept file drops onto the remote session container to upload straight to `DropTargetProbe` dir.
  useEffect(() => {
    if (!isDesktopCustomAvailable() || s.viewOnly || fmOpen) {
      setDraggingFiles(false);
      return;
    }
    let depth = 0;
    const hasFiles = (ev: DragEvent) =>
      Array.from(ev.dataTransfer?.types ?? []).includes("Files");
    const onDragEnter = (ev: DragEvent) => {
      if (!hasFiles(ev)) return;
      ev.preventDefault();
      depth += 1;
      setDraggingFiles(true);
    };
    const onDragOver = (ev: DragEvent) => {
      if (!hasFiles(ev)) return;
      ev.preventDefault();
      if (ev.dataTransfer) ev.dataTransfer.dropEffect = "copy";
      setDraggingFiles(true);
    };
    const onDragLeave = (ev: DragEvent) => {
      if (!hasFiles(ev)) return;
      depth = Math.max(0, depth - 1);
      if (depth === 0) setDraggingFiles(false);
    };
    const onDrop = (ev: DragEvent) => {
      depth = 0;
      setDraggingFiles(false);
      const items = ev.dataTransfer?.items;
      const files = ev.dataTransfer?.files;
      if (!files || files.length === 0) return;
      ev.preventDefault();
      if (items) {
        const hasDir = Array.from(items).some(
          (it) => (it as DataTransferItem & { webkitGetAsEntry?: () => { isDirectory?: boolean } | null }).webkitGetAsEntry?.()?.isDirectory,
        );
        if (hasDir) {
          setClipToast("暂不支持直接拖拽文件夹，请打开顶部「文件」管理传输或拖入单个/多个文件");
          return;
        }
      }
      void uploadDroppedFiles(Array.from(files));
    };
    window.addEventListener("dragenter", onDragEnter);
    window.addEventListener("dragover", onDragOver);
    window.addEventListener("dragleave", onDragLeave);
    window.addEventListener("drop", onDrop);
    return () => {
      window.removeEventListener("dragenter", onDragEnter);
      window.removeEventListener("dragover", onDragOver);
      window.removeEventListener("dragleave", onDragLeave);
      window.removeEventListener("drop", onDrop);
    };
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [s, fmOpen]);

  const uploadDroppedFiles = async (files: File[]) => {
    try {
      const roots = await s.fsRequest({ op: "roots" });
      if (roots.op !== "roots") return;
      const targetDir = roots.dropTarget || roots.home;
      for (const file of files) {
        const dstPath = joinPath(targetDir, file.name);
        setDropProgress({ name: file.name, targetDir, done: 0, total: file.size });
        if (file.size === 0) {
          await s.fsRequest({
            op: "writeChunk",
            path: dstPath,
            offset: 0,
            dataB64: "",
            finish: true,
          });
        } else {
          let offset = 0;
          while (offset < file.size) {
            const slice = file.slice(offset, offset + DROP_CHUNK);
            const buf = new Uint8Array(await slice.arrayBuffer());
            const finish = offset + buf.length >= file.size;
            const ack = await s.fsRequest({
              op: "writeChunk",
              path: dstPath,
              offset,
              dataB64: bytesToBase64(buf),
              finish,
            });
            if (ack.op !== "writeAck") {
              throw new Error(ack.op === "error" ? ack.message : "上传失败");
            }
            offset = ack.writtenOffset;
            setDropProgress({ name: file.name, targetDir, done: offset, total: file.size });
          }
        }
      }
      setClipToast(`已传送 ${files.length} 个文件到远端 ${targetDir}`);
    } catch (e) {
      setClipToast(`拖拽传送失败：${String(e)}`);
    } finally {
      window.setTimeout(() => setDropProgress(null), 1500);
    }
  };

  const toggleClipboardPause = async () => {
    try {
      const next = await phase3Api.clipboardSetPaused(!clipPaused);
      setClipPaused(next);
      setClipToast(next ? "已暂停剪贴板同步" : "已恢复剪贴板同步");
    } catch (e) {
      setClipToast(String(e));
    }
  };

  const findCanvas = (): HTMLCanvasElement | null =>
    document.querySelector<HTMLCanvasElement>(".stage .remote-canvas, canvas.remote-canvas, canvas");

  const isMetalLayerActive = (canvas: HTMLCanvasElement): boolean =>
    canvas.classList.contains("metal-ready");

  const handleScreenshot = () => {
    const canvas = findCanvas();
    if (!canvas) {
      setClipToast("当前没有可截取的画面");
      return;
    }
    if (isMetalLayerActive(canvas)) {
      setClipToast("macOS 原生 Metal 硬解直出层不支持网页 Canvas 抓帧，请直接使用系统截屏（⌘⇧4）");
      return;
    }
    const ok = saveCanvasScreenshot(canvas, s.hostName || s.code);
    setClipToast(ok ? "已保存远端高清截屏到本地" : "截屏失败");
  };

  const handleToggleRecord = () => {
    const rec = recorderRef.current;
    if (rec.recording) {
      rec.stop();
      setRecording(false);
      setClipToast("录屏已停止并保存到本地下载");
      return;
    }
    const canvas = findCanvas();
    if (!canvas) {
      setClipToast("当前没有可录制的画面");
      return;
    }
    if (isMetalLayerActive(canvas)) {
      setClipToast("macOS 原生 Metal 硬解直出层不支持网页 Canvas 录屏，请使用系统录屏（⌘⇧5）");
      return;
    }
    const started = rec.start(canvas, s.hostName || s.code);
    setRecording(started);
    if (!started) setClipToast("当前 WebView 不支持本地 Canvas 录屏");
  };

  const battery = s.hostBattery;
  const lowBattery = !!battery && !battery.charging && battery.percent < 15;
  const st = s.stats;
  const rttMs = st.rttMs != null ? Math.round(st.rttMs) : null;
  const toggleHud = () => {
    setHudOpen((prev) => {
      const next = !prev;
      try {
        window.localStorage.setItem(HUD_STORAGE_KEY, next ? "1" : "0");
      } catch {
        // ignore storage errors
      }
      return next;
    });
  };

  // Broadcast live tool states (files/hud/recording/clipPaused) to the top pinnable session toolbar.
  useEffect(() => {
    window.dispatchEvent(
      new CustomEvent(SESSION_TOOLS_STATE_EVENT, {
        detail: { sessionId: s.id, fmOpen, hudOpen, recording, clipPaused },
      }),
    );
  }, [s.id, fmOpen, hudOpen, recording, clipPaused]);

  // Listen for toolbar-triggered actions (replaces the old bottom-right floating button).
  useEffect(() => {
    const onAction = (ev: Event) => {
      const detail = (ev as CustomEvent<{ sessionId?: string; action?: SessionToolsAction }>).detail;
      if (!detail || detail.sessionId !== s.id || !detail.action) return;
      switch (detail.action) {
        case "toggleFiles":
          setFmOpen((v) => !v);
          break;
        case "toggleHud":
          toggleHud();
          break;
        case "screenshot":
          handleScreenshot();
          break;
        case "toggleRecord":
          handleToggleRecord();
          break;
        case "toggleClipboardPause":
          void toggleClipboardPause();
          break;
        case "refreshFrame":
          s.requestKeyframeNow();
          setClipToast("已请求刷新远端关键帧");
          break;
        case "lockRemote": {
          const isMac = `${s.hostPlatform ?? ""} ${s.hostOs ?? ""}`.toLowerCase().includes("mac");
          s.sendCombo(isMac ? ["ControlLeft", "MetaLeft", "KeyQ"] : ["MetaLeft", "KeyL"]);
          setClipToast("已向远端发送锁屏指令");
          break;
        }
        case "openUnlock":
          window.dispatchEvent(new CustomEvent(UNLOCK_MANAGE_EVENT, { detail: { sid: s.id } }));
          break;
      }
    };
    window.addEventListener(SESSION_TOOLS_EVENT, onAction);
    return () => window.removeEventListener(SESSION_TOOLS_EVENT, onAction);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [s, clipPaused, recording]);

  useEffect(() => {
    if (!clipToast) return;
    const id = window.setTimeout(() => setClipToast(null), 2800);
    return () => window.clearTimeout(id);
  }, [clipToast]);

  return (
    <>
      {hudOpen && s.state === "live" && (
        <div className="custom-hud-card" role="status" aria-label="实时性能监控">
          <div className="custom-hud-row">
            <span className={`custom-hud-dot ${st.direct ? "direct" : "relay"}`} />
            <span className="custom-hud-mode">{st.direct ? "P2P 直连" : "中继 Relay"}</span>
            {rttMs != null && (
              <span className={`custom-hud-rtt ${rttMs < 45 ? "good" : rttMs < 110 ? "ok" : "bad"}`}>
                {rttMs} ms
              </span>
            )}
            <button
              type="button"
              className="custom-hud-close"
              title="关闭性能监控"
              aria-label="关闭性能监控"
              onClick={toggleHud}
            >
              ×
            </button>
          </div>
          <div className="custom-hud-metrics">
            <span>{Math.round(st.fps)} FPS</span>
            <span>{fmtKbps(st.kbps)}</span>
            {st.width > 0 && <span>{st.width}×{st.height}</span>}
            {s.encoder && <span>{CODEC_LABEL[s.encoder.codec]}{s.encoder.hardware ? " 硬编" : " 软编"}</span>}
          </div>
        </div>
      )}

      {lowBattery && (
        <div role="alert" className="custom-stage-pill custom-stage-warn">
          被控笔记本电量低（{battery.percent}% · 未充电），请及时插电避免意外休眠
        </div>
      )}

      {dropProgress && (
        <div
          role="status"
          className="custom-stage-pill"
          style={{ bottom: 56, right: 14, padding: "8px 12px", fontSize: "0.82rem" }}
        >
          <div>正在传送到 {dropProgress.targetDir}</div>
          <div style={{ opacity: 0.8 }}>
            {dropProgress.name} · {fmtBytes(dropProgress.done)} / {fmtBytes(dropProgress.total)}
          </div>
        </div>
      )}

      {macOffer && (
        <div
          role="status"
          className="custom-stage-pill"
          style={{
            bottom: 56,
            left: 14,
            padding: "8px 12px",
            fontSize: "0.82rem",
            display: "flex",
            alignItems: "center",
            gap: 8,
          }}
        >
          <span>
            远端复制了 {macOffer.items.length} 项（{fmtBytes(macOffer.totalBytes)}）
            {macOffer.state === "ready"
              ? " · 可直接 ⌘+V 粘贴"
              : macOffer.state === "staging"
                ? ` · 准备中 ${fmtBytes(macOffer.transferredBytes)}`
                : ""}
          </span>
          {macOffer.state === "pending" && (
            <button className="primary-btn small" onClick={() => void phase3Api.macClipfilesStage()}>
              准备 ⌘+V
            </button>
          )}
          <button className="ghost-btn small" onClick={() => void phase3Api.macClipfilesChoose()}>
            另存到…
          </button>
        </div>
      )}

      {clipToast && (
        <div
          role="status"
          className="custom-tools-toast"
          style={{ position: "absolute", right: 16, bottom: 20, zIndex: 26, cursor: "pointer" }}
          onClick={() => setClipToast(null)}
        >
          {clipToast}
        </div>
      )}

      {draggingFiles && (
        <div className="custom-drop-overlay" role="status">
          <div className="custom-drop-card">
            <strong>松开鼠标即可上传文件到远端电脑</strong>
            <span>将自动保存至远端当前目录或桌面</span>
          </div>
        </div>
      )}

      {s.state === "live" && s.settings.videoPaused && !fmOpen && (
        <div className="custom-files-only-backdrop">
          <div className="custom-files-only-card">
            <strong>纯文件传输模式</strong>
            <p>当前未拉取远程视频流以节省带宽，可随时继续传文件或恢复桌面画面。</p>
            <div className="custom-files-only-actions">
              <button type="button" className="primary-btn" onClick={() => setFmOpen(true)}>
                打开文件管理
              </button>
              <button
                type="button"
                className="ghost-btn"
                onClick={() => s.updateSettings({ ...s.settings, videoPaused: false })}
              >
                恢复桌面画面
              </button>
            </div>
          </div>
        </div>
      )}

      {fmOpen && isDesktopCustomAvailable() && (
        <FileManagerDrawer s={s} onClose={() => setFmOpen(false)} />
      )}
    </>
  );
}
