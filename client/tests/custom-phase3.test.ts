import assert from "node:assert/strict";
import test from "node:test";
import {
  bytesToBase64,
  consumeFilesOnlyLaunch,
  fmtBytes,
  joinPath,
  markFilesOnlyLaunch,
  parentPath,
} from "../src/custom/phase3-helpers.ts";

test("phase3 path and byte format helpers handle POSIX and Windows paths", () => {
  assert.equal(fmtBytes(512), "512 B");
  assert.equal(fmtBytes(2048), "2.0 KB");
  assert.equal(fmtBytes(5 * 1024 * 1024), "5.0 MB");

  assert.equal(joinPath("/Users/leo/Desktop", "demo.pdf"), "/Users/leo/Desktop/demo.pdf");
  assert.equal(joinPath("/Users/leo/Desktop/", "demo.pdf"), "/Users/leo/Desktop/demo.pdf");
  assert.equal(joinPath("C:\\Users\\leo\\Desktop", "demo.pdf"), "C:\\Users\\leo\\Desktop\\demo.pdf");

  assert.equal(parentPath("/Users/leo/Desktop"), "/Users/leo");
  assert.equal(parentPath("/"), "/");
  assert.equal(parentPath("C:\\Users\\leo"), "C:\\Users");

  assert.equal(bytesToBase64(new Uint8Array([72, 105, 33])), "SGkh");
});

test("files-only launch flag is single-use per device code", () => {
  markFilesOnlyLaunch("106925");
  assert.equal(consumeFilesOnlyLaunch("106925"), true);
  assert.equal(consumeFilesOnlyLaunch("106925"), false);
});
