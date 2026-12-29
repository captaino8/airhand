import type { VirtualDisplayStatus } from "./api";

/** 被控端桌面的缩放百分比：明确请求过的照请求，跟随主机（0）或自动（1）时照读回的实际值，还不知道时为 0 */
export function effectiveScale(status: Pick<VirtualDisplayStatus, "settings" | "scale"> | null | undefined): number {
  if (!status) return 0;
  return status.settings.scale >= 100 ? status.settings.scale : status.scale;
}
