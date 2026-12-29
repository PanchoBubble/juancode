import assert from "node:assert/strict";
import { execFile, execFileSync, spawn } from "node:child_process";
import {
  chmodSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { describe, test } from "node:test";
import { promisify } from "node:util";

const SCRIPT = resolve("scripts/juancode.sh");

// Runs `juancode.sh start` against a throwaway root. pgrep and lsof are stubbed so the
// script can only ever see (and kill) the fake sidecar, never the real one.
async function start({ installed = "new", installFails = false, running = true, linked = false }) {
  const dir = mkdtempSync(join(tmpdir(), "juancode-deps-test-"));
  const root = join(dir, "root");
  const put = (path, body) => {
    mkdirSync(dirname(path), { recursive: true });
    writeFileSync(path, body);
    chmodSync(path, 0o755);
  };
  const sidecar = running ? spawn("sleep", ["60"], { stdio: "ignore" }) : null;
  const exited = sidecar && new Promise((done) => sidecar.on("exit", done));
  try {
    mkdirSync(join(root, "apps/oracle-mcp"), { recursive: true });
    put(join(root, "pnpm-lock.yaml"), "new\n");
    const modules = linked ? join(dir, "shared") : join(root, "node_modules");
    put(join(modules, ".pnpm/lock.yaml"), `${installed}\n`);
    if (linked) symlinkSync(modules, join(root, "node_modules"));
    put(join(root, "apps/native/scripts/dev-app.sh"), "#!/bin/sh\n");
    const calls = join(dir, "calls");
    put(
      join(dir, "bin/pnpm"),
      `#!/bin/sh\necho "$1 $2" >>"${calls}"\n[ "$1" = install ] && exit ${installFails ? 1 : 0}\nexit 0\n`,
    );
    put(join(dir, "bin/pgrep"), sidecar ? `#!/bin/sh\necho ${sidecar.pid}\n` : "#!/bin/sh\n");
    put(join(dir, "bin/lsof"), "#!/bin/sh\n");

    // Async so node can reap the sidecar the script kills; a failed run rejects.
    const run = await promisify(execFile)("bash", [SCRIPT, "start"], {
      env: {
        ...process.env,
        PATH: `${join(dir, "bin")}:${process.env.PATH}`,
        TMPDIR: dir,
        JUANCODE_ROOT: root,
        JUANCODE_NO_PULL: "1",
      },
    });

    // `pnpm start` is backgrounded, so give it a moment to record itself.
    const read = () => (existsSync(calls) ? readFileSync(calls, "utf8") : "");
    const restarted = !run.stderr.includes("NOT restarted");
    for (let i = 0; restarted && i < 100 && !read().includes("start"); i++)
      execFileSync("sleep", ["0.05"]);
    const alive = sidecar ? sidecar.exitCode === null && sidecar.signalCode === null : false;
    return { calls: read(), alive, stderr: run.stderr };
  } finally {
    sidecar?.kill("SIGKILL");
    await exited;
    rmSync(dir, { recursive: true, force: true });
  }
}

describe("scripts/juancode.sh dependency install", () => {
  test("installs before restarting the sidecar when node_modules is behind the lockfile", async () => {
    const r = await start({ installed: "old" });
    assert.equal(r.calls, "install --frozen-lockfile\nstart \n");
    assert.equal(r.alive, false);
  });

  test("does not install when what is installed matches", async () => {
    const r = await start({});
    assert.equal(r.calls, "start \n");
  });

  test("a failed install keeps the running sidecar and says why", async () => {
    const r = await start({ installed: "old", installFails: true });
    assert.equal(r.calls, "install --frozen-lockfile\n");
    assert.equal(r.alive, true);
    assert.match(r.stderr, /install --frozen-lockfile` failed/);
  });

  test("a failed install with no sidecar running still tries to start one", async () => {
    const r = await start({ installed: "old", installFails: true, running: false });
    assert.equal(r.calls, "install --frozen-lockfile\nstart \n");
  });

  test("never installs through a symlinked node_modules", async () => {
    const r = await start({ installed: "old", linked: true });
    assert.equal(r.calls, "");
    assert.equal(r.alive, true);
    assert.match(r.stderr, /is a symlink/);
  });
});
