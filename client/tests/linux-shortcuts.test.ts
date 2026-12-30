import assert from "node:assert/strict";
import { test } from "node:test";
import { pageFullscreen, type ShortcutMode, type ShortcutStatus } from "../src/lib/keyboard-lock.ts";
import { bindLinuxShortcuts } from "../src/lib/linux-shortcuts.ts";

const settle = () => new Promise<void>((resolve) => setImmediate(resolve));
type Result = "captured" | "requested" | "busy" | "unavailable";

function fixture(answer: () => Result | Promise<Result>) {
  const calls: string[] = [];
  const status: ShortcutStatus[] = [];
  const win = Object.assign(new EventTarget(), { navigator: {}, focused: true });
  const doc: any = Object.assign(new EventTarget(), {
    defaultView: win, hasFocus: () => win.focused, hidden: false, fullscreenElement: null, activeElement: null,
    documentElement: {},
  });
  const screen: any = Object.assign(new EventTarget(), {
    ownerDocument: doc, contains: (el: unknown) => el === screen,
  });
  const focus = (on: boolean) => {
    doc.activeElement = on ? screen : null;
    screen.dispatchEvent(new Event(on ? "focusin" : "focusout"));
  };
  const windowFocus = (on: boolean) => {
    win.focused = on;
    win.dispatchEvent(new Event(on ? "focus" : "blur"));
  };
  let first = 0;
  const id = (token: number) => token - (first ||= token) + 1;
  const api = {
    captureShortcuts: async (label: string, token: number) => { calls.push(`capture ${label} ${id(token)}`); return answer(); },
    releaseShortcuts: async (token: number) => { calls.push(`release ${id(token)}`); },
  };
  const bind = (mode: ShortcutMode, fullscreen = false) =>
    bindLinuxShortcuts(api, "main", screen, mode, fullscreen, (s) => status.push(s));
  return { calls, status, doc, screen, focus, windowFocus, bind, page: pageFullscreen(doc) };
}

test("X11：画面有焦点时接管，失焦、解绑时放开；不接管和没全屏时不碰", async () => {
  const f = fixture(() => "captured");
  f.focus(true);
  f.bind("local")();
  f.bind("fullscreen")();
  await settle();
  assert.deepEqual(f.calls, []);
  f.status.length = 0;
  const unbind = f.bind("focus");
  await settle();
  assert.deepEqual(f.calls, ["capture main 1"]);
  f.windowFocus(false);
  await settle();
  f.windowFocus(true);
  await settle();
  unbind();
  await settle();
  assert.deepEqual(f.calls, ["capture main 1", "release 1", "capture main 1", "release 1"]);
  assert.deepEqual(f.status, ["locked", "off", "locked", "off"]);
});

test("长按 Esc 放开，点画面之前不再接管；终端解绑不影响画面", async () => {
  const f = fixture(() => "captured");
  f.focus(true);
  const unbind = f.bind("fullscreen", true);
  await settle();
  assert.equal(f.page.windowedLocked, true);
  f.page.bind(f.screen, "fullscreen")();
  await settle();
  assert.equal(f.page.windowedLocked, true);
  f.page.releaseWindowed();
  await settle();
  assert.equal(f.page.windowedLocked, false);
  f.focus(true);
  await settle();
  assert.deepEqual(f.calls, ["capture main 1", "release 1"]);
  f.screen.dispatchEvent(new Event("pointerdown"));
  await settle();
  assert.equal(f.calls.length, 3);
  unbind();
});

test("Wayland：只说已请求；桌面的询问拿走窗口焦点时不撤回，焦点离开画面才撤回", async () => {
  const f = fixture(() => "requested");
  f.focus(true);
  const unbind = f.bind("focus");
  await settle();
  f.windowFocus(false);
  await settle();
  assert.deepEqual(f.calls, ["capture main 1"]);
  assert.deepEqual(f.status, ["requested"]);
  f.focus(false);
  await settle();
  assert.deepEqual(f.calls, ["capture main 1", "release 1"]);
  unbind();
});

test("等结果时解绑，抓到了也马上放开", async () => {
  let done!: (r: Result) => void;
  const f = fixture(() => new Promise<Result>((resolve) => { done = resolve; }));
  f.focus(true);
  const unbind = f.bind("focus");
  await settle();
  unbind();
  await settle();
  assert.deepEqual(f.calls, ["capture main 1"]);
  done("captured");
  await settle();
  assert.deepEqual(f.calls, ["capture main 1", "release 1"]);
  assert.deepEqual(f.status, ["off"]);
});

test("窗口管理器占着键盘时过一会儿再试，一直不行才报失败；不支持时直接报", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  let result: Result = "busy";
  const f = fixture(() => result);
  f.focus(true);
  const unbind = f.bind("focus");
  await settle();
  assert.deepEqual(f.status, []);
  for (let i = 0; i < 20; i++) {
    t.mock.timers.tick(200);
    await settle();
  }
  assert.equal(f.calls.length, 11);
  assert.deepEqual(f.status, ["failed"]);
  result = "captured";
  f.focus(true);
  await settle();
  assert.equal(f.status.at(-1), "locked");
  unbind();
  await settle();
  result = "unavailable";
  f.bind("focus")();
  f.bind("focus");
  await settle();
  assert.equal(f.status.at(-1), "failed");
});
