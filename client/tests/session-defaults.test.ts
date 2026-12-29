import assert from "node:assert/strict";
import { test } from "node:test";
import { SESSION_DEFAULTS, overridesForCloud, parseSessionOverrides, resolveSession } from "../src/lib/session-defaults.ts";

test("设备只覆盖写明的项，其余跟随全局", () => {
  const global = { clipboard: false, autoFullscreen: true, shortcuts: "focus" } as const;
  assert.deepEqual(resolveSession(global, undefined), global);
  assert.deepEqual(resolveSession(global, { clipboard: true, autoFullscreen: null }), { ...global, clipboard: true });
  assert.deepEqual(resolveSession(global, { autoFullscreen: false }), { ...global, autoFullscreen: false });
});

test("不认识的值忽略，空的一组和没有这组不同", () => {
  assert.deepEqual(resolveSession(SESSION_DEFAULTS, { clipboard: "no", shortcuts: "all" }), SESSION_DEFAULTS);
  assert.equal(parseSessionOverrides(null), undefined);
  assert.equal(parseSessionOverrides([]), undefined);
  assert.deepEqual(parseSessionOverrides({}), {});
});

test("恢复跟随全局时，云端收到明确的 null", () => {
  assert.deepEqual(overridesForCloud({ shortcuts: "local" }), { clipboard: null, autoFullscreen: null, shortcuts: "local" });
});
