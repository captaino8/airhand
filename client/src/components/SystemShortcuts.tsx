import { useLayoutEffect, useState } from "react";
import { bindMacShortcuts } from "../custom/mac-shortcuts";
import { api } from "../lib/api";
import { useT } from "../lib/i18n";
import { pageFullscreen, SHORTCUT_MODES, type ShortcutStatus } from "../lib/keyboard-lock";
import { OS } from "../lib/platform";
import type { RemoteSession } from "../lib/session";
import { IconKeyboard, IconWarn } from "./Icons";

// Windows 通过 WebView2 网页全屏 + Keyboard Lock；macOS 通过原生 CGEventTap 捕获系统快捷键。
const NATIVE_MAC = api.kind === "desktop" && OS === "mac";
const WINDOWED = api.kind === "desktop" && (OS === "win" || OS === "mac");

export function ShortcutPicker({ s }: { s: RemoteSession }) {
  const t = useT();
  if (!WINDOWED || s.hostPlatform === "ios") return null;
  const hintKey = NATIVE_MAC ? "shortcuts.hintMac" : "shortcuts.hint";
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
        <div id="shortcut-hint" className="dd-foot muted small">{t(hintKey)}</div>
      </fieldset>
    </>
  );
}

/** 主窗口和每个独立窗口只管自己的画面。仅观看、等首帧、重连时不占用快捷键。 */
export function SystemShortcuts({ s, screen, fullscreen }: {
  s: RemoteSession; screen: HTMLElement; fullscreen: boolean;
}) {
  const t = useT();
  const [status, setStatus] = useState<ShortcutStatus>("off");
  const mode = !s.canCaptureKeyboard ? "local" : WINDOWED ? s.shortcutMode : "fullscreen";
  useLayoutEffect(() => {
    setStatus("off");
    if (NATIVE_MAC) {
      return bindMacShortcuts(screen, mode, fullscreen, (ev) => s.injectNativeKey(ev, screen), setStatus);
    }
    return pageFullscreen(screen.ownerDocument).bind(screen, mode, setStatus);
  }, [s, screen, mode, fullscreen]);

  // 接管失败在全屏时也要说；窗口模式暂停后，说清楚怎么恢复。
  if (mode === "local" || (status !== "failed" && (fullscreen || mode !== "focus"))) return null;
  const lockedKey = NATIVE_MAC ? "shortcuts.lockedMac" : "shortcuts.locked";
  const hintKey = NATIVE_MAC ? "shortcuts.hintMac" : "shortcuts.hint";
  if (status === "off") return <span className="badge muted" role="status" title={t(hintKey)}><IconKeyboard size={15} />{t("shortcuts.paused")}</span>;
  return status === "locked" ? (
    <span className="badge" role="status" title={t(hintKey)}><IconKeyboard size={15} />{t(lockedKey)}</span>
  ) : (
    <span className="badge warn" role="status"><IconWarn size={15} />{t("shortcuts.failed")}</span>
  );
}
