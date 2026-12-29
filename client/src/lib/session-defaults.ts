// 新会话的默认值，以及每台设备对它们的覆盖。只在打开会话时读一次：
// 会话里临时改的（工具栏）不写回来，重连也不重新套用。
import { SHORTCUT_MODES, type ShortcutMode } from "./keyboard-lock.ts";

export interface SessionDefaults {
  clipboard: boolean;
  /** 第一帧到达且窗口在前台时进入全屏，只有这一次机会 */
  autoFullscreen: boolean;
  shortcuts: ShortcutMode;
}

/** 没有写的项跟随全局。 */
export type SessionOverrides = { [K in keyof SessionDefaults]?: SessionDefaults[K] | null };

export const SESSION_DEFAULTS: SessionDefaults = { clipboard: true, autoFullscreen: false, shortcuts: "fullscreen" };

/** 只留下认识的值。不是对象时返回 undefined（没有这组设置），空对象表示全部跟随全局。 */
export function parseSessionOverrides(raw: unknown): SessionOverrides | undefined {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return undefined;
  const o = raw as Record<string, unknown>;
  const out: SessionOverrides = {};
  if (typeof o.clipboard === "boolean") out.clipboard = o.clipboard;
  if (typeof o.autoFullscreen === "boolean") out.autoFullscreen = o.autoFullscreen;
  const shortcuts = SHORTCUT_MODES.find((m) => m === o.shortcuts);
  if (shortcuts) out.shortcuts = shortcuts;
  return out;
}

export function resolveSession(defaults: SessionDefaults, raw: unknown): SessionDefaults {
  const o = parseSessionOverrides(raw);
  return {
    clipboard: o?.clipboard ?? defaults.clipboard,
    autoFullscreen: o?.autoFullscreen ?? defaults.autoFullscreen,
    shortcuts: o?.shortcuts ?? defaults.shortcuts,
  };
}

/** 云端按字段合并，跟随全局的项要明确写成 null 才会删掉。 */
export function overridesForCloud(o: SessionOverrides): SessionOverrides {
  return { clipboard: o.clipboard ?? null, autoFullscreen: o.autoFullscreen ?? null, shortcuts: o.shortcuts ?? null };
}
