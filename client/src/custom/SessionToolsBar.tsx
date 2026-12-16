// Isolated Phase 3 session overlay tools:
// * Dual-pane file manager drawer (+ auto-open for headless Files-Only sessions)
// * Drag-and-drop file upload to probed remote target folder (`DropTargetProbe`)
// * macOS quick-receive pasteboard pill (`⌘+V` ready / stage / save-to-folder)
// * One-click clipboard pause toggle + error toast
// * Client-side 1-click screenshot (PNG) & screen recording (WebM)
// * Remote laptop low-battery (<15%) warning banner
import { useEffect, useRef, useState } from "react";
import type { RemoteSession } from "../lib/session";
import { isDesktopCustomAvailable } from "./phase2-api";
import { FileManagerDrawer } from "./FileManagerDrawer";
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
import { phase4Api, type NativeRendererStatus } from "./phase4-api";

const DROP_CHUNK = 192 * 1024;

export function SessionToolsBar({ s }: { s: RemoteSession }) {
  const [fmOpen, setFmOpen] = useState(false);
  const [clipPaused, setClipPaused] = useState(false);
  const [clipToast, setClipToast] = useState<string | null>(null);
  const [macOffer, setMacOffer] = useState<MacClipFilesStatus | null>(null);
  const [nativeStatus, setNativeStatus] = useState<NativeRendererStatus | null>(null);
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
        const [cs, ms, ns] = await Promise.all([
          phase3Api.clipboardStatus(),
          phase3Api.macClipfilesStatus(),
          phase4Api.nativeStatus(),
        ]);
        if (!alive) return;
        setClipPaused(cs.paused);
        if (cs.lastError) setClipToast(cs.lastError);
        setMacOffer(ms.active ? ms : null);
        setNativeStatus(ns);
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

  const handleToggleNativeRenderer = async () => {
    try {
      const attachedHere = nativeStatus?.active && nativeStatus.channel === s.mediaChannel;
      if (attachedHere) {
        const next = await phase4Api.nativeDetach();
        setNativeStatus(next);
        setClipToast("已关闭原生 GPU 渲染窗口");
      } else {
        const title = `Airhand Native · ${s.hostName || s.code}`;
        const next = await phase4Api.nativeAttach(s.mediaChannel, title);
        setNativeStatus(next);
        s.requestKeyframeNow();
        setClipToast(`已开启原生渲染（${next.backend}，EDR ${next.edrHeadroom.toFixed(1)}×）`);
      }
    } catch (e) {
      setClipToast(`原生渲染开启失败：${String(e)}`);
    }
  };

  const handleToggleHdr = () => {
    const next = !(s.hdrState?.active ?? false);
    s.setHdr(next);
    setClipToast(next ? "已请求切换 10-bit HDR10 (HEVC Main10 PQ)" : "已切回 8-bit SDR");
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

  return (
    <>
      {/* Low-battery warning banner (<15% and discharging) */}
      {lowBattery && (
        <div
          role="alert"
          style={{
            position: "absolute",
            top: 54,
            left: "50%",
            transform: "translateX(-50%)",
            zIndex: 24,
            background: "rgba(180, 83, 9, 0.94)",
            color: "#fffbeb",
            padding: "6px 14px",
            borderRadius: 999,
            fontSize: 12,
            boxShadow: "0 4px 18px rgba(0,0,0,0.3)",
          }}
        >
          被控笔记本电量低（{battery.percent}% · 未充电），请及时插电避免意外休眠断连
        </div>
      )}

      {/* Floating drag-and-drop transfer progress pill */}
      {dropProgress && (
        <div
          role="status"
          style={{
            position: "absolute",
            bottom: 58,
            right: 14,
            zIndex: 28,
            background: "rgba(15, 23, 42, 0.94)",
            color: "#f8fafc",
            padding: "8px 12px",
            borderRadius: 10,
            fontSize: 12,
            boxShadow: "0 6px 20px rgba(0,0,0,0.35)",
          }}
        >
          <div>正在传送到 {dropProgress.targetDir}</div>
          <div>
            {dropProgress.name} · {fmtBytes(dropProgress.done)} / {fmtBytes(dropProgress.total)}
          </div>
        </div>
      )}

      {/* macOS Quick-Receive File Pill */}
      {macOffer && (
        <div
          role="status"
          style={{
            position: "absolute",
            bottom: 58,
            left: 14,
            zIndex: 28,
            background: "rgba(15, 23, 42, 0.94)",
            color: "#f8fafc",
            padding: "8px 12px",
            borderRadius: 10,
            fontSize: 12,
            display: "flex",
            alignItems: "center",
            gap: 8,
            boxShadow: "0 6px 20px rgba(0,0,0,0.35)",
          }}
        >
          <span>
            远端复制了 {macOffer.items.length} 项（{fmtBytes(macOffer.totalBytes)}）
            {macOffer.state === "ready"
              ? " · 已就绪，可直接 ⌘+V 粘贴"
              : macOffer.state === "staging"
                ? ` · 准备中 ${fmtBytes(macOffer.transferredBytes)}`
                : ""}
          </span>
          {macOffer.state === "pending" && (
            <button
              className="primary-btn small"
              onClick={() => void phase3Api.macClipfilesStage()}
            >
              准备 ⌘+V
            </button>
          )}
          <button
            className="ghost-btn small"
            onClick={() => void phase3Api.macClipfilesChoose()}
          >
            另存到…
          </button>
        </div>
      )}

      {/* Toast message */}
      {clipToast && (
        <div
          role="status"
          onClick={() => setClipToast(null)}
          style={{
            position: "absolute",
            bottom: 58,
            left: "50%",
            transform: "translateX(-50%)",
            zIndex: 29,
            background: "rgba(17, 24, 39, 0.92)",
            color: "#f8fafc",
            padding: "6px 14px",
            borderRadius: 999,
            fontSize: 12,
            cursor: "pointer",
          }}
        >
          {clipToast}
        </div>
      )}

      {/* Compact bottom-right Phase 3 utility dock */}
      <div
        style={{
          position: "absolute",
          bottom: 14,
          right: 14,
          zIndex: 24,
          display: "flex",
          gap: 6,
          padding: "5px 8px",
          borderRadius: 10,
          background: "rgba(15, 23, 42, 0.78)",
          backdropFilter: "blur(8px)",
          boxShadow: "0 4px 16px rgba(0,0,0,0.28)",
        }}
      >
        {isDesktopCustomAvailable() && !s.viewOnly && (
          <button className="ghost-btn small" onClick={() => setFmOpen((v) => !v)}>
            {fmOpen ? "收起文件" : "文件管理"}
          </button>
        )}
        {isDesktopCustomAvailable() && (
          <button
            className={clipPaused ? "primary-btn small" : "ghost-btn small"}
            onClick={() => void toggleClipboardPause()}
            title="一键暂停或恢复剪贴板双向同步"
          >
            {clipPaused ? "剪贴板已暂停" : "暂停剪贴板"}
          </button>
        )}
        {isDesktopCustomAvailable() && nativeStatus?.supported && (
          <button
            className={nativeStatus.active && nativeStatus.channel === s.mediaChannel ? "primary-btn small" : "ghost-btn small"}
            onClick={() => void handleToggleNativeRenderer()}
            title={`绕开 WebView 2D Canvas，使用 ${nativeStatus.backend} 直出`}
          >
            {nativeStatus.active && nativeStatus.channel === s.mediaChannel
              ? `原生渲染 (${nativeStatus.framesPresented}f)`
              : "原生渲染"}
          </button>
        )}
        {s.hdrState?.supported && (
          <button
            className={s.hdrState.active ? "primary-btn small" : "ghost-btn small"}
            onClick={handleToggleHdr}
            title={s.hdrState.detail || "端到端 10-bit HDR10 (HEVC Main10 BT.2020 PQ)"}
          >
            {s.hdrState.active ? "HDR10 开" : "10-bit HDR"}
          </button>
        )}
        <button className="ghost-btn small" onClick={handleScreenshot} title="截取当前远端画面保存为 PNG">
          截屏
        </button>
        <button
          className={recording ? "danger-ghost small" : "ghost-btn small"}
          onClick={handleToggleRecord}
          title="录制当前远端画面保存到本地"
        >
          {recording ? "● 停止录屏" : "录屏"}
        </button>
      </div>

      {fmOpen && isDesktopCustomAvailable() && (
        <FileManagerDrawer s={s} onClose={() => setFmOpen(false)} />
      )}
    </>
  );
}
