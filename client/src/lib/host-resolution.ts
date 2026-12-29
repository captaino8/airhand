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
