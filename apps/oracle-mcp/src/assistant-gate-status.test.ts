import { chmodSync, mkdirSync, mkdtempSync, utimesSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it, vi } from "vitest";
import { codexHookStatus, gateStatus, opencodePluginStatus } from "./assistant-gate-status.ts";

const hook = (over: object = {}) => ({
  eventName: "preToolUse",
  command: "curl http://127.0.0.1:4281/api/assistant/hook/PreToolUse",
  matcher: ".*",
  enabled: true,
  async: false,
  trustStatus: "trusted",
  ...over,
});
const listed = (...hooks: object[]) => ({ data: [{ cwd: "/c", hooks, warnings: [], errors: [] }] });

describe("codex send check", () => {
  it("is gated only while our hook is trusted, on and able to block", () => {
    expect(codexHookStatus(listed(hook())).gated).toBe(true);
    for (const over of [
      { trustStatus: "untrusted" },
      { trustStatus: "modified" },
      { trustStatus: undefined },
      { enabled: false },
      { async: true },
      { matcher: "Bash" },
      { command: "something else" },
      { eventName: "postToolUse" },
    ])
      expect(codexHookStatus(listed(hook(over))).gated, JSON.stringify(over)).toBe(false);
    for (const answer of [undefined, {}, { data: [{}] }, listed()])
      expect(codexHookStatus(answer).gated).toBe(false);
  });

  // Starts six real processes.
  describe("asked of the CLI", { timeout: 30_000 }, () => {
    afterEach(() => vi.unstubAllEnvs());

    it("does not vouch for a chat opened before the last trust change, unless it was checked", async () => {
      const dir = mkdtempSync(join(tmpdir(), "gate-status-"));
      mkdirSync(join(dir, ".codex"));
      for (const f of ["config.toml", ".codex/hooks.json"]) {
        writeFileSync(join(dir, f), "");
        utimesSync(join(dir, f), 1_000, 1_000);
      }
      const bin = join(dir, "codex");
      writeFileSync(
        bin,
        `#!/bin/sh\nread a; echo '{"id":1,"result":{}}'; read b; read c; echo '${JSON.stringify({ id: 2, result: listed(hook()) })}'; read d\n`,
      );
      chmodSync(bin, 0o755);
      vi.stubEnv("JUANCODE_CODEX_BIN", bin);
      vi.stubEnv("CODEX_HOME", dir);
      const gated = async (chat?: { launchedAt: number; lastChecked?: number }) =>
        (await gateStatus("codex", chat, dir)).gated;

      expect(
        await Promise.all([
          gated(),
          gated({ launchedAt: 2_000_000 }),
          gated({ launchedAt: 500_000 }),
          gated({ launchedAt: 500_000, lastChecked: 600_000 }),
          gated({ launchedAt: 500_000, lastChecked: 400_000 }),
        ]),
      ).toEqual([true, true, false, true, false]);

      vi.stubEnv("JUANCODE_CODEX_BIN", "/nonexistent/codex");
      expect(await gated()).toBe(false);
      writeFileSync(bin, "#!/bin/sh\nexit 1\n");
      vi.stubEnv("JUANCODE_CODEX_BIN", bin);
      expect(await gated()).toBe(false);
    });
  });
});

describe("opencode send check", () => {
  const plugins = (status: string) => ({ data: [{ id: "juancode-send-gate", state: { status } }] });

  it("is gated only with the plugin active in a version it was tried with", () => {
    expect(opencodePluginStatus({ version: "2.2.1" }, plugins("active")).gated).toBe(true);
    expect(opencodePluginStatus({ version: "2.3.0" }, plugins("active")).gated).toBe(false);
    expect(opencodePluginStatus({}, plugins("active")).gated).toBe(false);
    expect(opencodePluginStatus({ version: "2.2.1" }, plugins("failed")).gated).toBe(false);
    expect(opencodePluginStatus({ version: "2.2.1" }, { data: [] }).gated).toBe(false);
  });
});
