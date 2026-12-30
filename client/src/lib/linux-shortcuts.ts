// Linux 桌面版：WebKitGTK 没有 Keyboard Lock，由 src-tauri/src/shortcuts.rs 抓键盘（X11）或向桌面请求（Wayland）。
// 按键照常到网页，这里只管什么时候接管、什么时候放开。
import type { Backend } from "./api.ts";
import { pageFullscreen, type ShortcutMode, type ShortcutStatus } from "./keyboard-lock.ts";

/** 窗口管理器还占着键盘（例如刚用 Alt+Tab 切过来）时，隔多久再试、试几次 */
const RETRY_MS = 200;
const RETRIES = 10;
let tokens = 0;

/** `label`：画面所在的 Tauri 窗口 */
export function bindLinuxShortcuts(
  api: Pick<Backend, "captureShortcuts" | "releaseShortcuts">,
  label: string,
  screen: HTMLElement,
  mode: ShortcutMode,
  fullscreen: boolean,
  notify: (status: ShortcutStatus) => void,
): () => void {
  if (mode === "local" || !api.captureShortcuts || !api.releaseShortcuts) return () => {};
  const doc = screen.ownerDocument;
  const win = doc.defaultView!;
  const page = pageFullscreen(doc);
  const token = ++tokens;
  const abort = new AbortController();
  const { signal } = abort;
  let status: ShortcutStatus = "off";
  let paused = false;
  let running = false;
  let again = false;
  let retries = 0;
  let timer: ReturnType<typeof setTimeout> | undefined;

  const report = (next: ShortcutStatus) => {
    if (next === status) return;
    status = next;
    if (!signal.aborted) notify(next);
  };
  const held = () => status === "locked" || status === "requested";
  const allowed = () => !signal.aborted && !paused && screen.contains(doc.activeElement)
    && (mode === "focus" || fullscreen);
  const wanted = () => allowed() && !doc.hidden && doc.hasFocus();
  // Wayland 的请求只在窗口有焦点时有效，失焦时留着：桌面询问用户的对话框会拿走焦点，这时撤回就问不成了
  const parked = () => status === "requested" && allowed();

  // 一次只有一个请求在路上，回来之后按最新的状态决定下一步
  const run = async () => {
    if (running) {
      again = true;
      return;
    }
    running = true;
    do {
      again = false;
      if (wanted()) {
        const result = await api.captureShortcuts!(label, token).catch(() => "unavailable" as const);
        if (result === "captured") report("locked");
        else if (result === "requested") report("requested");
        else if (result === "busy" && retries < RETRIES) {
          retries++;
          report("off");
          clearTimeout(timer);
          timer = setTimeout(() => { if (wanted()) void run(); }, RETRY_MS);
        } else report("failed");
        // 等的时候可能已经失焦、暂停或换了会话
        if (!wanted() && !parked()) again = true;
      } else if (!parked()) {
        if (held()) await api.releaseShortcuts!(token).catch(() => {});
        report("off");
        if (wanted()) again = true;
      }
    } while (again);
    running = false;
  };
  // 焦点从画面换到画面（输入法的输入框）时先收到 focusout，等它换完再看
  const sync = () => {
    retries = 0;
    clearTimeout(timer);
    queueMicrotask(() => void run());
  };

  screen.addEventListener("pointerdown", () => { paused = false; sync(); }, { signal });
  screen.addEventListener("focusin", sync, { signal });
  screen.addEventListener("focusout", sync, { signal });
  win.addEventListener("focus", sync, { signal });
  win.addEventListener("pageshow", () => { paused = false; sync(); }, { signal });
  win.addEventListener("blur", sync, { signal });
  doc.addEventListener("visibilitychange", sync, { signal });
  win.addEventListener("pagehide", () => { paused = true; sync(); }, { signal });
  const unhold = page.holdNative({
    held,
    release: () => { paused = true; sync(); },
  });
  sync();

  return () => {
    if (signal.aborted) return;
    abort.abort();
    clearTimeout(timer);
    unhold();
    notify("off");
    void run();
  };
}
