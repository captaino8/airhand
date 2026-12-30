import { useLayoutEffect, useState } from "react";
import { bindMacShortcuts } from "../custom/mac-shortcuts";
import { api } from "../lib/api";
import { useT } from "../lib/i18n";
import { pageFullscreen, SHORTCUT_MODES, type ShortcutStatus } from "../lib/keyboard-lock";
import { bindLinuxShortcuts } from "../lib/linux-shortcuts";
import { OS } from "../lib/platform";
import type { RemoteSession } from "../lib/session";
import { IconKeyboard, IconWarn } from "./Icons";

// Windows 通过 WebView2 网页全屏 + Keyboard Lock；macOS 通过原生 CGEventTap 捕获系统快捷键；
// Linux 由 GTK 抓键盘（X11）或向桌面请求（Wayland）。
const NATIVE_MAC = api.kind === "desktop" && OS === "mac";
const NATIVE_LINUX = api.kind === "desktop" && OS === "linux";
const WINDOWED = api.kind === "desktop";
const HINT = NATIVE_MAC ? "shortcuts.hintMac" : NATIVE_LINUX ? "shortcuts.hintLinux" : "shortcuts.hint";

export function ShortcutPicker({ s }: { s: RemoteSession }) {
  const t = useT();
  if (!WINDOWED || s.hostPlatform === "ios") return null;
  return (
    <>
      <div className="dd-sep" />
      <fieldset className="shortcut-modes" aria-describedby="shortcut-hint">
        <legend className="pop-title">{t("shortcuts.title")}</legend>
        {SHORTCUT_MODES.map((mode) => (
          <label key={mode} className="dd-item toggle">
            {t(`shortcuts.${mode}`)}
            <input type="radio" name="shortcuts" value={mode} checked={s.shortcutMode === mode}
              onChange={() => s.setShortcutMode(mode)} />
          </label>
        ))}
        <div id="shortcut-hint" className="dd-foot muted small">{t(HINT)}</div>
      </fieldset>
    </>
  );
}

/** 主窗口和每个独立窗口只管自己的画面。仅观看、等首帧、重连时不占用快捷键。 */
export function SystemShortcuts({ s, screen, fullscreen, label = "main" }: {
  s: RemoteSession; screen: HTMLElement; fullscreen: boolean;
  /** 画面所在的 Tauri 窗口（桌面版） */
  label?: string;
}) {
  const t = useT();
  const [status, setStatus] = useState<ShortcutStatus>("off");
  const mode = !s.canCaptureKeyboard ? "local" : WINDOWED ? s.shortcutMode : "fullscreen";
  useLayoutEffect(() => {
    setStatus("off");
    if (NATIVE_MAC) {
      return bindMacShortcuts(screen, mode, fullscreen, (ev) => s.injectNativeKey(ev, screen), setStatus);
    }
    if (NATIVE_LINUX) return bindLinuxShortcuts(api, label, screen, mode, fullscreen, setStatus);
    return pageFullscreen(screen.ownerDocument).bind(screen, mode, setStatus);
  }, [s, screen, mode, fullscreen, label]);

  // 接管失败在全屏时也要说；窗口模式暂停后，说清楚怎么恢复。
  if (mode === "local" || (status !== "failed" && (fullscreen || mode !== "focus"))) return null;
  const lockedKey = NATIVE_MAC ? "shortcuts.lockedMac" : "shortcuts.locked";
  if (status === "off") return <span className="badge muted" role="status" title={t(HINT)}><IconKeyboard size={15} />{t("shortcuts.paused")}</span>;
  return status === "locked" || status === "requested" ? (
    <span className="badge" role="status" title={t(HINT)}><IconKeyboard size={15} />{t(status === "requested" ? "shortcuts.requested" : lockedKey)}</span>
  ) : (
    <span className="badge warn" role="status"><IconWarn size={15} />{t("shortcuts.failed")}</span>
  );
}
