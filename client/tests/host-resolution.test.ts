import assert from "node:assert/strict";
import test from "node:test";
import { localScreenScale } from "../src/lib/connection-form.ts";
import { effectiveScale, followScale, hasDrifted, isReduced } from "../src/lib/host-resolution.ts";

const status = (requested: number, actual: number) => ({
  settings: { width: 0, height: 0, scale: requested, follow: false }, scale: actual,
});

test("the Retina switch follows the scale in effect", () => {
  assert.equal(effectiveScale(status(0, 200)), 200);
  assert.equal(effectiveScale(status(1, 200)), 200);
  assert.equal(effectiveScale(status(0, 100)), 100);
  assert.equal(effectiveScale(status(100, 200)), 200);
  assert.equal(effectiveScale(status(100, 0)), 100);
  assert.equal(effectiveScale(status(1, 0)), 0);
  assert.equal(effectiveScale(status(0, 0)), 0);
  assert.equal(effectiveScale(null), 0);
});

test("the local screen scale maps to the two scales a Mac host supports", () => {
  const old = Object.getOwnPropertyDescriptor(globalThis, "devicePixelRatio");
  try {
    for (const [dpr, want] of [[1, 100], [1.25, 100], [1.5, 200], [2, 200]]) {
      Object.defineProperty(globalThis, "devicePixelRatio", { value: dpr, configurable: true });
      assert.equal(localScreenScale(), want);
    }
  } finally {
    if (old) Object.defineProperty(globalThis, "devicePixelRatio", old);
    else delete (globalThis as { devicePixelRatio?: number }).devicePixelRatio;
  }
});

test("following another local screen updates only a scale that matched the old one", () => {
  assert.equal(followScale(100, 100, 200), 200);
  assert.equal(followScale(200, 200, 100), 100);
  assert.equal(followScale(200, 100, 100), 200);
  assert.equal(followScale(1, 100, 200), 1);
});

test("a smaller desktop than requested is reported once the switch is done", () => {
  const settings = { width: 5120, height: 2880, scale: 100, follow: false };
  assert.equal(isReduced({ settings, state: "ready", width: 3840, height: 2160 }), true);
  assert.equal(isReduced({ settings, state: "applying", width: 3840, height: 2160 }), false);
  assert.equal(isReduced({ settings, state: "ready", width: 5120, height: 2880 }), false);
  assert.equal(isReduced({ settings: { ...settings, width: 0, height: 0 }, state: "ready", width: 3840, height: 2160 }), false);
});

test("a desktop that no longer matches the remembered request has drifted", () => {
  const settings = { width: 3840, height: 2160, scale: 100, follow: false };
  const ready = { settings, state: "ready" as const, width: 3840, height: 2160, scale: 100 };
  assert.equal(hasDrifted(ready), false);
  assert.equal(hasDrifted({ ...ready, width: 5120, height: 2880, scale: 200 }), true);
  assert.equal(hasDrifted({ ...ready, scale: 200 }), true);
  assert.equal(hasDrifted({ ...ready, height: 2100 }), false);
  assert.equal(hasDrifted({ ...ready, state: "applying", width: 5120, height: 2880 }), false);
  assert.equal(hasDrifted({ ...ready, width: 0, height: 0, scale: 0 }), false);
  assert.equal(hasDrifted({ ...ready, settings: { ...settings, width: 0, height: 0, scale: 0 } }), false);
  assert.equal(hasDrifted({ ...ready, settings: { ...settings, scale: 1 }, scale: 200 }), false);
});
