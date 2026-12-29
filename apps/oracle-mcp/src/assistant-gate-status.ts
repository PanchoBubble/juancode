// Whether an Assistant chat on each CLI really goes through the trust gate (assistant-gate.ts),
// asked of the CLI itself. Anything we can't confirm is "not gated", with the reason.
import { execFile, spawn } from "node:child_process";
import { readFileSync, statSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import { createInterface } from "node:readline";
import { promisify } from "node:util";
import { resolveProviderBin } from "./chat-fallback.ts";
import { oracleDir } from "./oracle.ts";

const exec = promisify(execFile);
const HOOK_PATH = "/api/assistant/hook/PreToolUse";
export const OPENCODE_PLUGIN = "juancode-send-gate";
/** Blocking by throwing from `execute.before` is not in OpenCode's docs: a version joins this
 *  list once a real run against a stub MCP server showed the call never reaches the server. */
const OPENCODE_CHECKED = new Set(["2.2.1"]);

export interface GateStatus {
  gated: boolean;
  reason: string;
}
export type GateProvider = "claude" | "codex" | "opencode" | "kimi";

/** A chat already open: a Codex process keeps the hooks it started with. */
export interface OpenChat {
  launchedAt: number;
  /** When the gate last checked a call of this chat. */
  lastChecked?: number;
}

const not = (reason: string): GateStatus => ({ gated: false, reason });
const message = (e: unknown) => (e instanceof Error ? e.message : String(e)).split("\n")[0]!;
const record = (v: unknown) => (v && typeof v === "object" ? v : {}) as Record<string, unknown>;

/** Judges Codex's own `hooks/list` answer for the control dir. */
export function codexHookStatus(result: unknown): GateStatus {
  const entries = record(result).data;
  const hooks = (Array.isArray(entries) ? entries : []).flatMap((e) => {
    const list = record(e).hooks;
    return Array.isArray(list) ? list.map(record) : [];
  });
  const ours = hooks.filter(
    (h) => h.eventName === "preToolUse" && String(h.command).includes(HOOK_PATH),
  );
  if (!ours.length)
    return not("Codex does not load the send check. Relaunch juancode, then trust it in /hooks.");
  const works = ours.some(
    (h) =>
      h.trustStatus === "trusted" && h.enabled === true && h.async !== true && h.matcher === ".*",
  );
  if (works) return { gated: true, reason: "The owner trusted the send check in Codex." };
  return ours.some((h) => h.trustStatus === "trusted")
    ? not("The send check is turned off or changed in Codex. Check it in /hooks.")
    : not("Codex skips the send check until you trust it: open /hooks in a Codex chat here.");
}

/** Judges what the running OpenCode server says about itself and its plugins. */
export function opencodePluginStatus(info: unknown, plugins: unknown): GateStatus {
  const version = String(record(info).version ?? "unknown");
  const list = record(plugins).data;
  const ours = (Array.isArray(list) ? list : []).map(record).find((p) => p.id === OPENCODE_PLUGIN);
  if (!ours) return not("OpenCode has not loaded the send check. Relaunch juancode.");
  if (record(ours.state).status !== "active")
    return not(`The send check failed to load in OpenCode ${version}.`);
  if (!OPENCODE_CHECKED.has(version))
    return not(`The send check has not been tried with OpenCode ${version} yet.`);
  return { gated: true, reason: `The send check is active in OpenCode ${version}.` };
}

function codexHooks(cwd: string): Promise<unknown> {
  return new Promise((resolve, reject) => {
    const child = spawn(resolveProviderBin("codex"), ["app-server"], {
      cwd,
      stdio: ["pipe", "pipe", "ignore"],
    });
    const finish = (settle: () => void) => {
      clearTimeout(timer);
      child.kill("SIGKILL");
      settle();
    };
    const timer = setTimeout(
      () => finish(() => reject(new Error("Codex did not answer in 10 s"))),
      10_000,
    );
    const send = (m: object) => child.stdin.write(`${JSON.stringify(m)}\n`);
    child.stdin.on("error", () => {}); // the exit below reports it
    child.on("error", (e) => finish(() => reject(e)));
    child.on("exit", () => finish(() => reject(new Error("Codex exited without answering"))));
    createInterface({ input: child.stdout }).on("line", (line) => {
      let m: Record<string, unknown>;
      try {
        m = record(JSON.parse(line));
      } catch {
        return;
      }
      if (m.id === 1) {
        send({ method: "initialized" });
        send({ id: 2, method: "hooks/list", params: { cwds: [cwd] } });
      } else if (m.id === 2)
        finish(() =>
          m.result ? resolve(m.result) : reject(new Error("Codex refused hooks/list")),
        );
    });
    send({
      id: 1,
      method: "initialize",
      params: { clientInfo: { name: "juancode", version: "0" } },
    });
  });
}

async function codexStatus(cwd: string, chat?: OpenChat): Promise<GateStatus> {
  const status = codexHookStatus(await codexHooks(cwd));
  if (!status.gated || !chat) return status;
  if ((chat.lastChecked ?? 0) >= chat.launchedAt) return status;
  // Neither file changed since launch, so what is trusted now was trusted when it started.
  const home = process.env.CODEX_HOME || join(homedir(), ".codex");
  const changed = Math.max(
    ...[join(home, "config.toml"), join(cwd, ".codex", "hooks.json")].map(
      (f) => statSync(f).mtimeMs,
    ),
  );
  return chat.launchedAt > changed
    ? status
    : not("This Codex chat may have started before the send check was trusted. Reopen it.");
}

async function opencodeStatus(cwd: string): Promise<GateStatus> {
  const run = async (...args: string[]) => {
    const call = exec(resolveProviderBin("opencode"), args, { cwd, timeout: 10_000 });
    call.child.stdin?.end();
    return (await call).stdout;
  };
  // `api` would start the server; `service status` only looks.
  if (!/^https?:/.test((await run("service", "status")).trim()))
    return not("OpenCode is not running, so the send check can't be confirmed yet.");
  // In the path: `opencode api --param` drops the location and answers for the server's home.
  const path = `/api/plugin?location%5Bdirectory%5D=${encodeURIComponent(cwd)}`;
  const plugins = async () => JSON.parse(await run("api", "GET", path));
  const info = JSON.parse(await run("api", "GET", "/api/info"));
  const status = opencodePluginStatus(info, await plugins());
  if (status.gated) return status;
  // A directory's first request can answer before its plugins have loaded.
  await new Promise((r) => setTimeout(r, 1_500));
  return opencodePluginStatus(info, await plugins());
}

function claudeStatus(cwd: string): GateStatus {
  const settings = readFileSync(join(cwd, ".claude", "settings.json"), "utf8");
  return settings.includes(HOOK_PATH)
    ? { gated: true, reason: "The send check is a Claude Code hook." }
    : not("The send check is missing from Claude Code's settings. Relaunch juancode.");
}

/** Never throws. Without `chat`, answers for a chat started now. */
export async function gateStatus(
  provider: GateProvider,
  chat?: OpenChat,
  cwd = oracleDir(),
): Promise<GateStatus> {
  try {
    if (provider === "claude") return claudeStatus(cwd);
    if (provider === "codex") return await codexStatus(cwd, chat);
    if (provider === "opencode") return await opencodeStatus(cwd);
    return not("Kimi has no send check.");
  } catch (e) {
    return not(`Could not confirm the send check: ${message(e)}`);
  }
}

/** The line put above a headless reply that ran without the gate; "" when it was gated. */
export async function notGatedNote(provider: GateProvider): Promise<string> {
  const status = await gateStatus(provider);
  return status.gated ? "" : `⚠️ Not gated: sends are not asked first. ${status.reason}\n\n`;
}
