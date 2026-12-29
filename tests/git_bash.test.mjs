import assert from "node:assert/strict";
import test from "node:test";
import { resolveBash } from "../scripts/internal/git-bash.mjs";

test("Windows uses the absolute Git Bash path even when System32 comes first", () => {
  const git = "C:\\Program Files\\Git";
  const files = new Set([
    "C:\\Windows\\System32\\bash.exe",
    git + "\\bin\\bash.exe", git + "\\cmd\\git.exe",
  ]);
  assert.equal(resolveBash({
    platform: "win32", env: { Path: "C:\\Windows\\System32;" + git + "\\cmd" },
    exists: name => files.has(name),
  }), git + "\\bin\\bash.exe");
});

test("Windows does not fall back to WSL or a relative PATH entry", () => {
  assert.throws(() => resolveBash({
    platform: "win32", env: { PATH: ".;C:\\Windows\\System32" },
    exists: () => true,
  }), /Git Bash was not found/);
});

test("Unix keeps the existing command lookup", () => {
  for (const platform of ["linux", "darwin"]) {
    assert.equal(resolveBash({ platform, exists: () => { throw new Error("unexpected probe"); } }), "bash");
  }
});
