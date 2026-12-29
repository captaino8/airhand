import type { VirtualDisplayStatus } from "./api";

/** 被控端桌面的缩放百分比：照读回的实际值，还没读到时照明确请求过的，都没有时为 0（请求里的 0、1 是跟随主机、自动） */
export function effectiveScale(status: Pick<VirtualDisplayStatus, "settings" | "scale"> | null | undefined): number {
  if (!status) return 0;
  if (status.scale > 0) return status.scale;
  return status.settings.scale >= 100 ? status.settings.scale : 0;
}

/** 跟随本机时换到了另一块屏幕：原来的缩放和旧屏幕一致就换成新屏幕的，用户另外选的（或自动）不动 */
export function followScale(requested: number, before: number, now: number): number {
  return requested === before ? now : requested;
}

/** 被控端给不了请求的大小，换成了更小的（例如 1x 的 5K 虚拟屏最宽 3840） */
export function isReduced(status: Pick<VirtualDisplayStatus, "settings" | "state" | "width" | "height">): boolean {
  const { settings, state, width, height } = status;
  return state === "ready" && width > 0 && settings.width > 0 && (width < settings.width || height < settings.height);
}

/**
 * 被控端记着的请求和实际的桌面对不上（例如请求还是 4K 100%，物理屏却被换回了 5K 200%）。
 * 允许的误差和 Mac 被控端挑模式时一样；跟随主机、还没读到实际值、正在切换时都不算
 */
export function hasDrifted(status: Pick<VirtualDisplayStatus, "settings" | "state" | "width" | "height" | "scale">): boolean {
  const { settings, state, width, height, scale } = status;
  if (state !== "ready" || settings.width === 0 || width === 0) return false;
  const off = (want: number, got: number) => Math.abs(want - got) > Math.floor(want / 20) + 8;
  if (off(settings.width, width) || off(settings.height, height)) return true;
  return scale > 0 && settings.scale >= 100 && (settings.scale >= 150) !== (scale >= 150);
}
