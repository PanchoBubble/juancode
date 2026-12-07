import { expect, it } from "vitest";
import { spawn } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";

// The sidecar must die loudly when its port is taken, not log "listening" and idle.
it("exits non-zero without a 'listening' line when the port is taken", async () => {
  const blocker = createServer();
  await new Promise<void>((resolve) => blocker.listen(0, "127.0.0.1", resolve));
  const { port } = blocker.address() as { port: number };
  const home = mkdtempSync(join(tmpdir(), "oracle-listen-"));
  try {
    const child = spawn(join(import.meta.dirname, "../node_modules/.bin/tsx"), ["src/index.ts"], {
      cwd: join(import.meta.dirname, ".."),
      // Throwaway HOME so a failed fix cannot touch the real ~/.juancode state.
      env: {
        ...process.env,
        HOME: home,
        ORACLE_MCP_PORT: String(port),
        ORACLE_MCP_HOST: "127.0.0.1",
      },
    });
    let out = "";
    let err = "";
    child.stdout.on("data", (d) => (out += d));
    child.stderr.on("data", (d) => (err += d));
    const killer = setTimeout(() => child.kill("SIGKILL"), 40_000);
    const code = await new Promise<number | null>((resolve) => child.on("exit", resolve));
    clearTimeout(killer);
    expect(code).toBe(1);
    expect(err).toContain("EADDRINUSE");
    expect(out).not.toContain("listening");
  } finally {
    blocker.close();
    rmSync(home, { recursive: true, force: true });
  }
}, 60_000);
