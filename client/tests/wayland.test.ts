// 设置页的 Wayland 授权状态
import assert from "node:assert/strict";
import { test } from "node:test";
import type { WaylandDiagnostic } from "../src/lib/api.ts";
import { getLang, setLang, t } from "../src/lib/i18n.ts";
import { waylandStatus } from "../src/lib/wayland.ts";

const base: WaylandDiagnostic = { mode: "virtualremember", version: 0, desktop: false, restoring: false, phase: "requesting" };

test("每个阶段都有各自的说明，恢复授权时另有说法", () => {
  const phases = ["requesting", "wlrFallback", "virtualUnavailable", "unsupported", "unsaved", "saved", "noToken", "cancelled", "revoked", "failed"] as const;
  const before = getLang();
  try {
    for (const lang of ["zh", "en"] as const) {
      setLang(lang);
      const texts = phases.map((phase) => waylandStatus({ ...base, phase }));
      texts.push(waylandStatus({ ...base, restoring: true }), waylandStatus({ ...base, restoring: true, phase: "saved" }));
      assert.equal(new Set(texts).size, phases.length + 2);
      assert.ok(texts.every((s) => s && !s.includes("wayland.state")));
    }
  } finally {
    setLang(before);
  }
});

test("查到了门户版本时标明接口", () => {
  const failed = t("wayland.state.failed");
  assert.equal(waylandStatus({ ...base, phase: "failed" }), failed);
  assert.equal(waylandStatus({ ...base, phase: "failed", version: 5 }), `ScreenCast v5 · ${failed}`);
  assert.equal(waylandStatus({ ...base, phase: "failed", version: 2, desktop: true, restoring: true }), `RemoteDesktop v2 · ${failed}`);
});
