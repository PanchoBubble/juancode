import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { chmodSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { TURN_STOPPED } from "./chat-fallback.ts";
import { oracleChat, oracleChatStream } from "./oracle.ts";
import { telegramChat } from "./telegram-chat.ts";

// Real turns against stub CLIs: one message must never be acted on twice. The time limits
// run on a fake clock; the 30 s is for starting up to four real processes on a loaded machine.
describe("headless turns", { timeout: 30_000 }, () => {
  let dir: string;

  // `codex app-server` only asks whether sends are gated: answered at once, not logged as a turn.
  const stub = (name: "claude" | "codex" | "kimi", body: string) => {
    const path = join(dir, name);
    writeFileSync(
      path,
      `#!/bin/sh\n[ "$1" = app-server ] && exit 1\necho ${name} >> "${dir}/spawns"\n${body}\n`,
    );
    chmodSync(path, 0o755);
    vi.stubEnv(`JUANCODE_${name.toUpperCase()}_BIN`, path);
  };
  const spawns = () => {
    try {
      return readFileSync(join(dir, "spawns"), "utf8").split("\n").filter(Boolean);
    } catch {
      return [];
    }
  };
  const hang = "exec sleep 60";

  /** Runs `turn` up to the time limit, checking it survives the old 180 s cutoff. */
  async function timeOut<T>(turn: () => Promise<T>): Promise<T> {
    vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
    let settled = false;
    const running = turn().finally(() => (settled = true));
    await vi.waitFor(() => expect(spawns().length).toBeGreaterThan(0), { timeout: 10_000 });
    await vi.advanceTimersByTimeAsync(10 * 60_000);
    expect(settled).toBe(false);
    await vi.advanceTimersByTimeAsync(6 * 60_000);
    return running;
  }

  beforeEach(() => {
    dir = mkdtempSync(join(tmpdir(), "oracle-turn-"));
    vi.stubEnv("JUANCODE_ORACLE_DIR", dir);
    stub("codex", "exit 1");
    stub("kimi", "exit 1");
  });
  afterEach(() => {
    vi.useRealTimers();
    vi.unstubAllEnvs();
    rmSync(dir, { recursive: true, force: true });
  });

  it("stops a hung Claude turn without running it again anywhere", async () => {
    stub("claude", hang);
    const r = await timeOut(() => telegramChat("send it", "old-id", 7));
    expect(r).toMatchObject({ reply: TURN_STOPPED, isError: true });
    expect(spawns()).toEqual(["claude"]);
  });

  it("stops a hung streaming turn the same way", async () => {
    stub("claude", hang);
    const deltas: string[] = [];
    const r = await timeOut(() => oracleChatStream("send it", "old-id", (t) => deltas.push(t)));
    expect(r.isError).toBe(true);
    expect(deltas).toEqual([TURN_STOPPED]);
    expect(spawns()).toEqual(["claude"]);
  });

  it("does not hand a hung Codex fallback on to Kimi", async () => {
    stub("claude", "exit 1");
    stub("codex", hang);
    vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
    const running = telegramChat("send it", null, 7);
    await vi.waitFor(() => expect(spawns()).toContain("codex"), { timeout: 10_000 });
    await vi.advanceTimersByTimeAsync(16 * 60_000);
    expect((await running).reply).toContain(TURN_STOPPED);
    expect(spawns()).toEqual(["claude", "codex"]);
  });

  it("retries fresh only when the CLI says the conversation does not exist", async () => {
    stub(
      "claude",
      `case "$*" in
  *"--resume gone"*) echo "No conversation found with session ID: gone" >&2; exit 1 ;;
  *"--resume"*) echo "boom" >&2; exit 1 ;;
esac
echo '{"result":"ok","session_id":"new","num_turns":1}'`,
    );
    expect((await oracleChat("q", "gone")).reply).toBe("ok");
    expect(spawns()).toEqual(["claude", "claude"]);
    expect((await oracleChat("q", "alive")).reply).toBe("boom");
    expect(spawns()).toHaveLength(3);
    const deltas: string[] = [];
    await oracleChatStream("q", "alive", (t) => deltas.push(t));
    expect(deltas).toEqual(["boom"]);
    expect(spawns()).toHaveLength(4);
  });

  it.each([
    ["before doing anything", 1, ["claude", "codex", "kimi"]],
    ["after using tools", 4, ["claude"]],
  ])("routes a usage limit hit %s", async (_n, turns, expected) => {
    stub(
      "claude",
      `echo '{"is_error":true,"result":"usage limit reached","session_id":"s","num_turns":${turns}}'; exit 1`,
    );
    const r = await telegramChat("q", null, 7);
    expect(r.reply).toContain("usage limit reached");
    expect(spawns()).toEqual(expected);
  });
});
