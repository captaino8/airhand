import assert from "node:assert/strict";
import test from "node:test";
import { localScreenScale } from "../src/lib/connection-form.ts";
import { effectiveScale } from "../src/lib/host-resolution.ts";

const status = (requested: number, actual: number) => ({
  settings: { width: 0, height: 0, scale: requested, follow: false }, scale: actual,
});

test("the Retina switch follows the scale in effect when none was requested", () => {
  assert.equal(effectiveScale(status(0, 200)), 200);
  assert.equal(effectiveScale(status(1, 200)), 200);
  assert.equal(effectiveScale(status(0, 100)), 100);
  assert.equal(effectiveScale(status(100, 200)), 100);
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
