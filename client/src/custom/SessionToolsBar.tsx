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

export function SessionToolsBar({ s }: { s: RemoteSession }) {
  const [fmOpen, setFmOpen] = useState(false);
  const [dockOpen, setDockOpen] = useState(false);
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
    if (!isDesktopCustomAvailable() || s.viewOnly) return;
    const onDrop = (ev: DragEvent) => {
      const files = ev.dataTransfer?.files;
      if (!files || files.length === 0) return;
      ev.preventDefault();
      void uploadDroppedFiles(Array.from(files));
    };
    window.addEventListener("drop", onDrop);
    return () => window.removeEventListener("drop", onDrop);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [s]);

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
    document.querySelector<HTMLCanvasElement>(".session-stage canvas, canvas.screen, canvas");

  const handleScreenshot = () => {
    const canvas = findCanvas();
    if (!canvas) {
      setClipToast("当前没有可截取的画面");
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
          style={{ position: "absolute", right: 16, bottom: 58, zIndex: 26, cursor: "pointer" }}
          onClick={() => setClipToast(null)}
        >
          {clipToast}
        </div>
      )}

      <div className="custom-tools-anchor">
        {dockOpen && (
          <div className="custom-tools-popover" role="menu" aria-label="扩展工具">
            {isDesktopCustomAvailable() && !s.viewOnly && (
              <button
                type="button"
                className="custom-tools-row"
                onClick={() => {
                  window.dispatchEvent(new CustomEvent(UNLOCK_MANAGE_EVENT, { detail: { sid: s.id } }));
                  setDockOpen(false);
                }}
              >
                <span>锁屏解锁与密码</span>
                <span className="custom-tools-meta">{s.lockState?.locked ? "已锁屏" : "管理"}</span>
              </button>
            )}
            {isDesktopCustomAvailable() && !s.viewOnly && (
              <button
                type="button"
                className={`custom-tools-row ${fmOpen ? "active" : ""}`}
                onClick={() => {
                  setFmOpen((v) => !v);
                  setDockOpen(false);
                }}
              >
                <span>文件管理</span>
                <span className="custom-tools-meta">双栏续传</span>
              </button>
            )}
            <button
              type="button"
              className={`custom-tools-row ${hudOpen ? "active" : ""}`}
              onClick={() => {
                toggleHud();
                setDockOpen(false);
              }}
            >
              <span>实时性能 HUD</span>
              <span className="custom-tools-meta">{hudOpen ? "开启" : "关闭"}</span>
            </button>
            <button
              type="button"
              className="custom-tools-row"
              onClick={() => {
                handleScreenshot();
                setDockOpen(false);
              }}
            >
              <span>高清截屏</span>
              <span className="custom-tools-meta">PNG</span>
            </button>
            <button
              type="button"
              className={`custom-tools-row ${recording ? "active" : ""}`}
              onClick={() => {
                handleToggleRecord();
                setDockOpen(false);
              }}
            >
              <span>{recording ? "● 停止录屏" : "开始录屏"}</span>
              <span className="custom-tools-meta">本地保存</span>
            </button>
            {isDesktopCustomAvailable() && (
              <>
                <div className="custom-tools-divider" />
                <button
                  type="button"
                  className={`custom-tools-row ${clipPaused ? "active" : ""}`}
                  onClick={() => void toggleClipboardPause()}
                >
                  <span>剪贴板同步</span>
                  <span className="custom-tools-meta">{clipPaused ? "已暂停" : "开启"}</span>
                </button>
              </>
            )}
          </div>
        )}
        <button
          type="button"
          className={`custom-tools-trigger ${dockOpen ? "open" : ""} ${recording ? "recording" : ""}`}
          onClick={() => setDockOpen((v) => !v)}
          title="锁屏解锁、文件管理、截屏、录屏与剪贴板工具"
        >
          <span>{recording ? "● 录屏中" : dockOpen ? "收起" : "工具"}</span>
        </button>
      </div>

      {fmOpen && isDesktopCustomAvailable() && (
        <FileManagerDrawer s={s} onClose={() => setFmOpen(false)} />
      )}
    </>
  );
}
