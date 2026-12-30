// 私有隔离模块：macOS 原生 CGEventTap 系统快捷键捕获桥接（配合 src-tauri/src/custom/mac_shortcuts.rs）。
import { api, type MacForwardedKey } from "../lib/api";
import type { ShortcutMode, ShortcutStatus } from "../lib/keyboard-lock";

/**
 * 在 macOS 桌面版上把系统快捷键捕获绑定到远程画面元素：
 * - mode === "local"：不捕获
 * - mode === "fullscreen"：仅在窗口全屏且画面有焦点时捕获
 * - mode === "focus"：画面有焦点即捕获（点击画面后激活，支持窗口模式）
 * 窗口失焦、隐藏或按逃生热键 Ctrl+Option+Esc 时立即释放，防止锁死本机。
 */
export function bindMacShortcuts(
  screen: HTMLElement,
  mode: ShortcutMode,
  fullscreen: boolean,
  onKey: (ev: MacForwardedKey) => void,
  notify?: (status: ShortcutStatus) => void,
): () => void {
  if (mode === "local" || !api.setMacShortcutCapture || !api.onMacShortcutKey) {
    notify?.("off");
    return () => {};
  }

  const doc = screen.ownerDocument;
  const win = doc.defaultView;
  if (!win) return () => {};

  const abort = new AbortController();
  const { signal } = abort;

  let active = false;
  let desired = false;
  let escaped = false;
  let seq = 0;

  const setStatus = (st: ShortcutStatus) => {
    notify?.(st);
  };

  const apply = (want: boolean) => {
    desired = want;
    if (want === active) return;
    const token = ++seq;
    void api.setMacShortcutCapture!(want).then(
      (ok) => {
        if (signal.aborted || token !== seq) {
          if (ok && want && (!desired || signal.aborted)) {
            void api.setMacShortcutCapture!(false).catch(() => {});
          }
          return;
        }
        active = want && ok;
        if (want) setStatus(ok ? "locked" : "failed");
        else setStatus("off");
      },
      () => {
        if (signal.aborted || token !== seq) return;
        active = false;
        setStatus(want ? "failed" : "off");
      },
    );
  };

  const shouldCapture = () => {
    if (escaped) return false;
    const focused = !doc.hidden && doc.hasFocus() && screen.contains(doc.activeElement);
    if (!focused) return false;
    return mode === "focus" || (mode === "fullscreen" && fullscreen);
  };

  const sync = () => apply(shouldCapture());
  const refocus = () => {
    // 重新聚焦时稍等一帧让 document.activeElement / hasFocus 稳定，避免失焦瞬态失败后不再恢复。
    sync();
    queueMicrotask(() => {
      if (!signal.aborted && !active && shouldCapture()) sync();
    });
  };
  const blur = () => apply(false);
  const onPointerDown = () => {
    escaped = false;
    // 等 RemoteInput.focus() 把焦点放到画面后再同步
    queueMicrotask(() => {
      if (!signal.aborted) sync();
    });
  };

  const unlistenKey = api.onMacShortcutKey((ev) => {
    if (signal.aborted || !active) return;
    if (!doc.hidden && doc.hasFocus() && screen.contains(doc.activeElement)) {
      onKey(ev);
    }
  });
  const unlistenReleased = api.onMacShortcutReleased?.(() => {
    if (signal.aborted) return;
    escaped = true;
    active = false;
    desired = false;
    setStatus("off");
  });
  const unlistenPaused = api.onMacShortcutPaused?.(() => {
    if (signal.aborted) return;
    active = false;
    desired = false;
    setStatus("off");
  });

  screen.addEventListener("pointerdown", onPointerDown, { signal });
  screen.addEventListener("focusin", refocus, { signal });
  screen.addEventListener("focusout", blur, { signal });
  win.addEventListener("focus", refocus, { signal });
  win.addEventListener("blur", blur, { signal });
  win.addEventListener("pagehide", blur, { signal });
  doc.addEventListener("visibilitychange", refocus, { signal });

  sync();

  return () => {
    if (signal.aborted) return;
    abort.abort();
    unlistenKey();
    unlistenReleased?.();
    unlistenPaused?.();
    desired = false;
    if (active) {
      active = false;
      void api.setMacShortcutCapture?.(false).catch(() => {});
    }
    setStatus("off");
  };
}
