import assert from "node:assert/strict";
import { test } from "node:test";
import { canSwapCtrlCommand } from "../src/custom/key-map.ts";
import { RemoteInput } from "../src/lib/input.ts";
import type { InputEvent } from "../src/lib/api.ts";

function fakeCanvas() {
  const listeners = new Map<string, Set<EventListener>>();
  const el = {
    style: {},
    ownerDocument: null,
    addEventListener(name: string, fn: EventListener) {
      let s = listeners.get(name);
      if (!s) listeners.set(name, (s = new Set()));
      s.add(fn);
    },
    removeEventListener(name: string, fn: EventListener) {
      listeners.get(name)?.delete(fn);
    },
    focus() {},
    getBoundingClientRect: () => ({ left: 0, top: 0, width: 100, height: 100 }),
  };
  return el as unknown as HTMLElement;
}

test("canSwapCtrlCommand 支持 Mac ↔ Windows/Linux 双向互换", () => {
  assert.equal(canSwapCtrlCommand("win", "mac"), true);
  assert.equal(canSwapCtrlCommand("linux", "mac"), true);
  assert.equal(canSwapCtrlCommand("mac", "mac"), true);
  assert.equal(canSwapCtrlCommand("mac", "windows"), true);
  assert.equal(canSwapCtrlCommand("mac", "linux"), true);

  assert.equal(canSwapCtrlCommand("win", "windows"), false);
  assert.equal(canSwapCtrlCommand("linux", "linux"), false);
  assert.equal(canSwapCtrlCommand("mac", "ios"), false);
  assert.equal(canSwapCtrlCommand("mac", "android"), false);
  assert.equal(canSwapCtrlCommand("mac", null), false);
});

test("RemoteInput.injectNativeKey 自动补齐修饰键并遵守跨 OS 映射", async () => {
  const sent: InputEvent[] = [];
  const input = new RemoteInput(
    fakeCanvas(),
    () => true,
    (batch) => sent.push(...batch),
  );
  input.interactive = true;
  input.shouldSwapCtrlCommand = () => false;

  // 模拟 macOS CGEventTap 转发的 ⌘+Tab 按下与松开
  input.injectNativeKey("Tab", true, { meta: true });
  input.injectNativeKey("Tab", false, { meta: true });
  await new Promise((r) => setTimeout(r, 20));
  assert.deepEqual(sent, [
    { type: "key", code: "MetaLeft", down: true },
    { type: "key", code: "Tab", down: true },
    { type: "key", code: "Tab", down: false },
  ]);

  // 切换到跨 OS 互换模式（Mac 控 Win）：MetaLeft → ControlLeft
  sent.length = 0;
  input.releaseAll();
  await new Promise((r) => setTimeout(r, 20));
  sent.length = 0;
  input.shouldSwapCtrlCommand = () => true;
  input.injectNativeKey("KeyW", true, { meta: true });
  input.injectNativeKey("KeyW", false, { meta: true });
  await new Promise((r) => setTimeout(r, 20));
  assert.deepEqual(sent, [
    { type: "key", code: "ControlLeft", down: true },
    { type: "key", code: "KeyW", down: true },
    { type: "key", code: "KeyW", down: false },
  ]);

  input.dispose();
});
