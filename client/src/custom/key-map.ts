// 私有隔离模块：跨操作系统修饰键映射（支持 Mac ↔ Windows/Linux 双向互换）。
import type { Platform } from "../lib/api";
import type { Os } from "../lib/platform";

/**
 * 哪些组合支持互换 Ctrl 与 ⌘ Command：
 * - 远端是 macOS（保留原版行为）
 * - 本机是 macOS 且远端是 Windows / Linux（新增：解决 Mac 控 Win/Linux 快捷键别扭）
 */
export function canSwapCtrlCommand(localOs: Os, hostPlatform: Platform | null): boolean {
  if (hostPlatform === "mac") return true;
  if (localOs === "mac" && (hostPlatform === "windows" || hostPlatform === "linux")) return true;
  return false;
}
