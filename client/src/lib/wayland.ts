// Linux Wayland 桌面共享：最近一次请求的进展变成一句话（设置 → 本机）。
import type { WaylandDiagnostic } from "./api";
import { t } from "./i18n.ts";

export function waylandStatus(d: WaylandDiagnostic): string {
  // 提交过上次的授权时，“正在申请”和“已保存”要说明白：是否再问由桌面决定
  const phase = !d.restoring ? d.phase : d.phase === "requesting" ? "restoring" : d.phase === "saved" ? "restored" : d.phase;
  const text = t(`wayland.state.${phase}` as const);
  return d.version ? `${d.desktop ? "RemoteDesktop" : "ScreenCast"} v${d.version} · ${text}` : text;
}
