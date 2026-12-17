import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { describe, test } from "node:test";

const SCRIPT = resolve("scripts/juancode.sh");

function git(cwd, args) {
  return execFileSync("git", args, {
    cwd,
    encoding: "utf8",
    env: {
      ...process.env,
      GIT_AUTHOR_NAME: "Test",
      GIT_AUTHOR_EMAIL: "test@example.com",
      GIT_COMMITTER_NAME: "Test",
      GIT_COMMITTER_EMAIL: "test@example.com",
    },
  }).trim();
}

function makeFixture() {
  const dir = mkdtempSync(join(tmpdir(), "juancode-sync-test-"));
  const remote = join(dir, "origin.git");
  const main = join(dir, "main");
  const wt = join(dir, "wt");
  git(dir, ["init", "--bare", "-b", "main", remote]);
  git(dir, ["clone", remote, main]);
  git(main, ["checkout", "-B", "main"]);
  writeFileSync(join(main, "a.txt"), "v1\n");
  git(main, ["add", "a.txt"]);
  git(main, ["commit", "-m", "init"]);
  git(main, ["push", "-u", "origin", "main"]);
  git(main, ["worktree", "add", "-b", "juancode/slot", wt, "origin/main"]);
  return { dir, remote, main, wt };
}

describe("scripts/juancode.sh sync", () => {
  test("fast-forwards main from origin/main after a worktree push, preserving unrelated dirty files", () => {
    const f = makeFixture();
    try {
      writeFileSync(join(f.wt, "from-wt.txt"), "landed\n");
      git(f.wt, ["add", "from-wt.txt"]);
      git(f.wt, ["commit", "-m", "worktree fix"]);
      git(f.wt, ["push", "origin", "HEAD:main"]);

      // Unrelated untracked file in main checkout must survive untouched.
      writeFileSync(join(f.main, "local-note.fig"), "draft\n");

      execFileSync("bash", [SCRIPT, "sync"], {
        env: { ...process.env, JUANCODE_ROOT: f.main },
        encoding: "utf8",
      });

      assert.equal(readFileSync(join(f.main, "from-wt.txt"), "utf8"), "landed\n");
      assert.equal(readFileSync(join(f.main, "local-note.fig"), "utf8"), "draft\n");
      assert.equal(git(f.main, ["rev-parse", "HEAD"]), git(f.main, ["rev-parse", "origin/main"]));
    } finally {
      rmSync(f.dir, { recursive: true, force: true });
    }
  });

  test("rebases diverged local main commits onto origin/main and pushes them", () => {
    const f = makeFixture();
    try {
      writeFileSync(join(f.wt, "wt.txt"), "from-wt\n");
      git(f.wt, ["add", "wt.txt"]);
      git(f.wt, ["commit", "-m", "wt commit"]);
      git(f.wt, ["push", "origin", "HEAD:main"]);

      writeFileSync(join(f.main, "local.txt"), "from-main\n");
      git(f.main, ["add", "local.txt"]);
      git(f.main, ["commit", "-m", "local main commit"]);

      execFileSync("bash", [SCRIPT, "sync"], {
        env: { ...process.env, JUANCODE_ROOT: f.main },
        encoding: "utf8",
      });

      assert.equal(readFileSync(join(f.main, "wt.txt"), "utf8"), "from-wt\n");
      assert.equal(readFileSync(join(f.main, "local.txt"), "utf8"), "from-main\n");
      assert.equal(git(f.main, ["rev-parse", "HEAD"]), git(f.main, ["rev-parse", "origin/main"]));
    } finally {
      rmSync(f.dir, { recursive: true, force: true });
    }
  });

  test("JUANCODE_NO_PULL=1 skips syncing", () => {
    const f = makeFixture();
    try {
      const before = git(f.main, ["rev-parse", "HEAD"]);
      writeFileSync(join(f.wt, "wt.txt"), "from-wt\n");
      git(f.wt, ["add", "wt.txt"]);
      git(f.wt, ["commit", "-m", "wt commit"]);
      git(f.wt, ["push", "origin", "HEAD:main"]);

      execFileSync("bash", [SCRIPT, "sync"], {
        env: { ...process.env, JUANCODE_ROOT: f.main, JUANCODE_NO_PULL: "1" },
        encoding: "utf8",
      });

      assert.equal(git(f.main, ["rev-parse", "HEAD"]), before);
    } finally {
      rmSync(f.dir, { recursive: true, force: true });
    }
  });
});
