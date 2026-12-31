import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { describe, test } from "node:test";

const SCRIPT = resolve("scripts/build-canvas.sh");

/** A throwaway root for the script, with `pnpm build` stubbed. */
function canvasRoot() {
  const root = mkdtempSync(join(tmpdir(), "juancode-canvas-test-"));
  const put = (path, body) => {
    mkdirSync(dirname(join(root, path)), { recursive: true });
    writeFileSync(join(root, path), body);
  };
  put("apps/design-canvas/package.json", "{}");
  put("apps/design-canvas/src/app.ts", "one");
  put("apps/architecture-canvas/package.json", "{}");
  put("apps/oracle-mcp/src/design-room-frame.ts", "frame");
  put("tsconfig.base.json", "{}");
  put("pnpm-lock.yaml", "lock");
  mkdirSync(join(root, "bin"));
  const build = (ok = true) => {
    writeFileSync(
      join(root, "bin/pnpm"),
      `#!/bin/sh\necho x >>"${root}/builds-$(basename "$PWD")"\nmkdir -p dist-new\n${ok ? "touch dist-new/index.html" : "echo broken; exit 1"}\n`,
      { mode: 0o755 },
    );
    // Throws when the script fails, which would be a launch that did not happen.
    execFileSync("bash", [SCRIPT], {
      env: { ...process.env, JUANCODE_ROOT: root, PATH: `${root}/bin:${process.env.PATH}` },
      stdio: "ignore",
    });
  };
  const has = (path) => existsSync(join(root, "apps/design-canvas", path));
  const builds = (page = "design-canvas") =>
    readFileSync(join(root, `builds-${page}`), "utf8").length / 2;
  return { root, put, build, has, builds };
}

describe("scripts/build-canvas.sh", () => {
  test("builds once, and again only when a source or the packages changed", () => {
    const c = canvasRoot();
    try {
      c.build();
      c.build();
      assert.equal(c.builds(), 1);
      assert.equal(c.builds("architecture-canvas"), 1);
      for (const path of [
        "apps/design-canvas/src/app.ts",
        "apps/oracle-mcp/src/design-room-frame.ts",
        "pnpm-lock.yaml",
      ]) {
        const before = c.builds();
        c.put(path, "changed");
        c.build();
        assert.equal(c.builds(), before + 1, path);
      }
      assert.ok(c.has("dist/index.html") && !c.has("dist-error.log") && !c.has("dist-new"));
      // The other page was rebuilt for the lockfile only.
      assert.equal(c.builds("architecture-canvas"), 2);
    } finally {
      rmSync(c.root, { recursive: true, force: true });
    }
  });

  test("a failed build does not stop the start, drops the old page and keeps the reason", () => {
    const c = canvasRoot();
    try {
      c.build();
      c.put("apps/design-canvas/src/app.ts", "broken");
      c.build(false);
      assert.ok(!c.has("dist") && !c.has("dist-new") && c.has("dist-error.log"));
      c.build();
      assert.ok(c.has("dist/index.html") && !c.has("dist-error.log"));
    } finally {
      rmSync(c.root, { recursive: true, force: true });
    }
  });
});
