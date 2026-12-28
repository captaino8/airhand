/** 桌面、终端和独立显示器窗口共用一份偏好，各自按所在窗口的指针位置展开。 */
export const TOOLBAR_EDGES = ["top", "bottom", "left", "right"] as const;
export type ToolbarEdge = (typeof TOOLBAR_EDGES)[number];
export interface ToolbarPreferences {
  edge: ToolbarEdge;
  pinned: boolean;
}

/** 顶端可能还有常驻菜单栏或刘海，鼠标移出网页时留出这部分高度。 */
const LEAVE_TOP = 48;
/** 覆盖短线和工具栏之间的间隙，防止轻微抖动误收起。 */
const KEEP_NEAR = 12;

export function watchToolbarEdge(bar: HTMLElement, handle: HTMLElement, fullscreen: boolean, show: (visible: boolean) => void) {
  const doc = bar.ownerDocument;
  const win = doc.defaultView!;
  let revealed = false;
  const hasPopover = () => typeof bar.querySelector === "function" && !!bar.querySelector(".popover");
  const reveal = (next: boolean) => {
    if (revealed === next) return;
    revealed = next;
    show(next);
  };
  const onPointer = (e: PointerEvent) => {
    if (e.target === handle) {
      if (!e.buttons || e.type === "pointerdown") reveal(true);
      return;
    }
    if (e.target !== win && bar.contains(e.target as Node)) return reveal(true);
    if (!revealed) return;
    // 按住滑块拖动或下拉菜单打开期间不自动收起。
    if (e.type !== "pointerdown" && (e.buttons !== 0 || hasPopover())) return;
    if (e.type !== "pointerdown") {
      const r = bar.getBoundingClientRect();
      if (e.clientX >= r.left - KEEP_NEAR && e.clientX <= r.right + KEEP_NEAR &&
          e.clientY >= r.top - KEEP_NEAR && e.clientY <= r.bottom + KEEP_NEAR) return;
    }
    reveal(false);
  };
  const onLeave = (e: MouseEvent) => {
    if (e.relatedTarget) return;
    if (hasPopover()) return;
    if (fullscreen && handle.dataset.edge === "top" && !e.buttons && e.clientY <= LEAVE_TOP) {
      const r = (revealed ? bar : handle).getBoundingClientRect();
      return reveal(e.clientX >= r.left && e.clientX <= r.right);
    }
    reveal(false);
  };
  // 标签关闭按钮等控件会停止冒泡；仍要看到移出工具栏的操作。
  const events = new AbortController();
  const options = { capture: true, passive: true, signal: events.signal };
  win.addEventListener("pointermove", onPointer, options);
  win.addEventListener("pointerdown", onPointer, options);
  doc.addEventListener("mouseout", onLeave, options);
  return () => events.abort();
}
