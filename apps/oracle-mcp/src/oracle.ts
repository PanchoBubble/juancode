// Oracle control-surface operations, shared by the MCP tools. Everything the
// Oracle exposes is local to the Mac: its `bd` tracker, the append-only ask
// mailbox, and the live session list (served by the native app's embedded HTTP
// API). This module wraps those surfaces; `index.ts` maps them to MCP tools.
// Dispatch lives in dispatch.ts (WS-first with the mailbox as offline fallback).
// Keep the ask JSON line shape in lockstep with the Swift `OracleAsk` struct in
// apps/native — the native app tails the file and decodes it.

import { captureProcess, killTurn, TURN_STOPPED, TURN_TIMEOUT_MS } from "./chat-fallback.ts";
import { looksLikeStaleSession } from "./telegram-chat.ts";
import { parseBdJson, toIssues, type OracleIssue } from "./beads-read.ts";
export { toIssues, type OracleIssue } from "./beads-read.ts";

import { spawn } from "node:child_process";
import { appendFile, readFile, rm, stat } from "node:fs/promises";
import { homedir, tmpdir } from "node:os";
import { basename, join } from "node:path";
import { randomUUID } from "node:crypto";
import { WebSocket } from "ws";
import { touchChatSession, upsertChatSession } from "./chat-store.ts";
import { keyBytesFor, unknownKey, unknownKeyMessage } from "./keys.ts";
import { TASK_TYPES } from "./dispatch-model.ts";
import { assessResume } from "./oracle-rotation.ts";

/** `~/.juancode/oracle` (the Oracle control dir), overridable to match the Swift
 *  `JUANCODE_ORACLE_DIR` so both sides point at the same tree in tests. */
export function oracleDir(): string {
  const o = process.env.JUANCODE_ORACLE_DIR;
  return o && o.length > 0 ? o : join(homedir(), ".juancode", "oracle");
}

const askFile = () => join(oracleDir(), "ask.jsonl");
/** Persists the headless chat's claude session id so the phone conversation keeps
 *  context across requests (and sidecar restarts). */
const chatSessionFile = () => join(oracleDir(), "phone-chat-session.txt");

/** Base URL of the native app's embedded HTTP server (the live session source of
 *  truth). Mirrors the Swift `JUANCODE_HOST`/`JUANCODE_PORT` defaults. */
export function nativeApiBase(): string {
  if (process.env.JUANCODE_API) return process.env.JUANCODE_API.replace(/\/$/, "");
  const port = process.env.JUANCODE_PORT || "4280";
  return `http://127.0.0.1:${port}`;
}

/** Single-quote a string for safe embedding in an `sh -c` command. */
function shellQuote(s: string): string {
  return "'" + s.replaceAll("'", "'\\''") + "'";
}

export interface BdResult {
  code: number;
  stdout: string;
  stderr: string;
}

/**
 * Run `bd` in the Oracle control dir, capturing stdout/stderr via temp files.
 *
 * `bd init`/writes cold-start a persistent `dolt sql-server` daemon that inherits
 * the child's stdout/stderr fds; if those were our pipes the daemon would hold
 * them open and our read would never see EOF (it would hang until timeout). So we
 * redirect to temp files — the daemon inherits harmless file fds — and read the
 * files once `bd` exits. This mirrors the `sh -c '… >/dev/null </dev/null'` guard
 * the Swift side uses for `bd init`.
 */
function runBdRaw(args: string[], cwd: string = oracleDir()): Promise<BdResult> {
  const bd = process.env.JUANCODE_BD_BIN || "bd";
  const out = join(tmpdir(), `oracle-bd-${randomUUID()}.out`);
  const err = join(tmpdir(), `oracle-bd-${randomUUID()}.err`);
  const cmd =
    [bd, ...args].map(shellQuote).join(" ") +
    ` >${shellQuote(out)} 2>${shellQuote(err)} </dev/null`;

  return new Promise<BdResult>((resolve) => {
    const child = spawn("sh", ["-c", cmd], { cwd });
    child.on("error", () => resolve({ code: -1, stdout: "", stderr: "failed to launch bd" }));
    child.on("close", async (code) => {
      const [stdout, stderr] = await Promise.all([
        readFile(out, "utf8").catch(() => ""),
        readFile(err, "utf8").catch(() => ""),
      ]);
      await Promise.all([rm(out, { force: true }), rm(err, { force: true })]);
      resolve({ code: code ?? -1, stdout, stderr });
    });
  });
}

function asRecord(v: unknown): Record<string, unknown> {
  return v && typeof v === "object" ? (v as Record<string, unknown>) : {};
}
const str = (v: unknown): string | null => (typeof v === "string" && v ? v : null);

/** List the Oracle's global tracker items, flagging which are ready (unblocked).
 *  Read-only (`--sandbox`), so it never cold-starts the dolt daemon. */
export function listIssues(): Promise<OracleIssue[]> {
  return listIssuesIn(oracleDir());
}

async function bdJson(args: string[], cwd: string): Promise<unknown> {
  const res = await runBdRaw(["--sandbox", ...args, "--json"], cwd);
  if (res.code !== 0) throw new Error(res.stderr.trim() || `bd ${args[0]} exited ${res.code}`);
  return parseBdJson(res.stdout);
}

/** An issue's type (`epic`, `task`, ...) in the project at `cwd`; null when bd does
 *  not know the id there. */
export async function issueTypeIn(cwd: string, id: string): Promise<string | null> {
  const raw = await bdJson(["show", id], cwd).catch(() => null);
  const row = asRecord(Array.isArray(raw) ? raw[0] : raw);
  return typeof row.id === "string" && row.id === id ? String(row.issue_type ?? "task") : null;
}

async function readyIn(cwd: string): Promise<Set<string>> {
  // best-effort; a failure just leaves every flag false.
  const raw = await bdJson(["ready", "--limit", "1000"], cwd).catch(() => null);
  return new Set(Array.isArray(raw) ? raw.map((r) => String(asRecord(r).id ?? "")) : []);
}

export async function listIssuesIn(cwd: string): Promise<OracleIssue[]> {
  const [rows, ready] = await Promise.all([bdJson(["list", "--limit", "0"], cwd), readyIn(cwd)]);
  return toIssues(rows, ready);
}

/** Ticket id → title over the global board and every project board, closed ones included. */
export async function allTicketTitles(): Promise<Map<string, string>> {
  const dirs = [oracleDir(), ...(await listProjects().catch(() => [])).map((p) => p.path)];
  const titles = new Map<string, string>();
  await Promise.all(
    dirs.map(async (dir) => {
      const rows = await bdJson(["list", "--all", "--limit", "0"], dir).catch(() => null);
      for (const r of Array.isArray(rows) ? rows.map(asRecord) : [])
        if (str(r.id) && str(r.title)) titles.set(str(r.id)!, str(r.title)!);
    }),
  );
  return titles;
}

export interface OracleProject {
  name: string;
  path: string;
  sessions: number;
}

/** A worktree's `.git` is a file pointing into the main checkout's `.git/worktrees/`;
 *  folding worktrees onto their main repo keeps one row per project, and reading the
 *  file avoids a git spawn per cwd. */
async function repoRoot(cwd: string): Promise<string> {
  const pointer = await readFile(join(cwd, ".git"), "utf8").catch(() => "");
  const m = /^gitdir:\s*(.+?)\/\.git\/worktrees\//m.exec(pointer);
  return m ? m[1]! : cwd;
}

async function hasBeads(dir: string): Promise<boolean> {
  return stat(join(dir, ".beads")).then(
    (st) => st.isDirectory(),
    () => false,
  );
}

interface SessionRow {
  row: Record<string, unknown>;
  root: string;
}

async function sessionsByRoot(): Promise<SessionRow[]> {
  const rows = await sessionsSnapshot();
  const list = (Array.isArray(rows) ? rows : []).map(asRecord);
  const roots = new Map<string, Promise<string>>();
  return Promise.all(
    list
      .filter((r) => str(r.cwd))
      .map(async (row) => {
        const cwd = row.cwd as string;
        if (!roots.has(cwd)) roots.set(cwd, repoRoot(cwd));
        return { row, root: await roots.get(cwd)! };
      }),
  );
}

/** Every project a session has run in that keeps a bd tracker, busiest first. The
 *  Oracle's own dir is left out: its board is the global one. */
export async function listProjects(): Promise<OracleProject[]> {
  const byRoot = new Map<string, number>();
  for (const { root } of await sessionsByRoot()) byRoot.set(root, (byRoot.get(root) ?? 0) + 1);
  const own = oracleDir();
  const kept = await Promise.all(
    [...byRoot].map(async ([path, sessions]) =>
      path !== own && (await hasBeads(path)) ? { name: basename(path), path, sessions } : null,
    ),
  );
  return kept
    .filter((p): p is OracleProject => p !== null)
    .sort((a, b) => b.sessions - a.sessions || a.name.localeCompare(b.name));
}

/** Only paths `listProjects` returns are accepted, so no project endpoint can be
 *  pointed at an arbitrary directory. */
async function knownProject(path: string): Promise<OracleProject> {
  const found = (await listProjects()).find((p) => p.path === path);
  if (!found) throw new Error(`not a known project: ${path}`);
  return found;
}

export interface ProjectSession {
  id: string;
  title: string;
  provider: string;
  status: string;
  cwd: string;
  updatedAt: string | null;
}

/** A session is live while its pty is: anything the core has not marked exited. */
export function isLiveSession(r: Record<string, unknown>): boolean {
  const st = (str(r.status) ?? "").toLowerCase();
  return r.archived !== true && st !== "" && st !== "exited" && st !== "closed" && st !== "done";
}

export interface ProjectOverview {
  project: OracleProject;
  issues: OracleIssue[];
  /** The most recently closed tickets, newest first: the board's Done column. */
  closed: OracleIssue[];
  sessions: ProjectSession[];
}

export async function projectOverview(path: string): Promise<ProjectOverview> {
  const project = await knownProject(path);
  const [issues, closedRows, rows] = await Promise.all([
    listIssuesIn(path),
    bdJson(["list", "--status", "closed", "--sort", "closed", "--limit", "20"], path).catch(
      () => [],
    ),
    sessionsByRoot(),
  ]);
  const sessions = rows
    .filter(({ root, row }) => root === path && isLiveSession(row))
    .map(({ row }) => ({
      id: str(row.id) ?? str(row.cliSessionId) ?? "",
      title: str(row.title) ?? "untitled",
      provider: str(row.provider) ?? "agent",
      status: str(row.status) ?? "",
      cwd: str(row.cwd) ?? "",
      updatedAt:
        typeof row.updatedAt === "number"
          ? new Date(row.updatedAt).toISOString()
          : str(row.updatedAt),
    }));
  return { project, issues, closed: toIssues(closedRows, new Set()), sessions };
}

export interface IssueDetail {
  id: string;
  title: string;
  description: string;
  status: string;
  priority: number;
  issueType: string;
  owner: string | null;
  createdAt: string | null;
  updatedAt: string | null;
  closeReason: string | null;
  deps: { id: string; title: string; status: string; type: string }[];
  comments: { author: string; text: string; createdAt: string | null }[];
}

const ISSUE_ID = /^[A-Za-z0-9][A-Za-z0-9._-]{0,80}$/;

/** One ticket in full, via `bd show`. */
export async function projectIssue(path: string, id: string): Promise<IssueDetail> {
  if (!ISSUE_ID.test(id)) throw new Error(`not an issue id: ${id}`);
  await knownProject(path);
  const raw = await bdJson(["show", id], path);
  return toIssueDetail(Array.isArray(raw) ? raw[0] : raw);
}

export function toIssueDetail(v: unknown): IssueDetail {
  const r = asRecord(v);
  if (!str(r.id)) throw new Error("issue not found");
  return {
    id: String(r.id),
    title: str(r.title) ?? "",
    description: str(r.description) ?? "",
    status: str(r.status) ?? "open",
    priority: typeof r.priority === "number" ? r.priority : 2,
    issueType: str(r.issue_type) ?? "task",
    owner: str(r.owner),
    createdAt: str(r.created_at),
    updatedAt: str(r.updated_at),
    closeReason: str(r.close_reason),
    deps: (Array.isArray(r.dependencies) ? r.dependencies : []).map(asRecord).map((d) => ({
      id: str(d.id) ?? str(d.depends_on_id) ?? "",
      title: str(d.title) ?? "",
      status: str(d.status) ?? "",
      type: str(d.dependency_type) ?? str(d.type) ?? "blocks",
    })),
    comments: (Array.isArray(r.comments) ? r.comments : []).map(asRecord).map((c) => ({
      author: str(c.author) ?? "",
      text: str(c.text) ?? "",
      createdAt: str(c.created_at),
    })),
  };
}

/** Create a global tracker item. A write, so no `--sandbox` (it would block the
 *  write/sync); the temp-file capture in `runBdRaw` keeps the dolt daemon from
 *  stalling us. Returns the new issue id when bd reports one. */
export async function createIssue(opts: {
  title: string;
  description?: string;
  type?: string;
  priority?: number;
  cwd?: string;
  parent?: string;
}): Promise<{ id: string | null; raw: unknown }> {
  const args = ["create", `--title=${opts.title}`];
  if (opts.description) args.push(`--description=${opts.description}`);
  args.push("-t", opts.type ?? "task");
  args.push("-p", String(opts.priority ?? 2));
  args.push("--json");
  if (opts.parent) args.push(`--parent=${opts.parent}`);

  const res = await runBdRaw(args, opts.cwd);
  if (res.code !== 0) {
    throw new Error(res.stderr.trim() || `bd create exited ${res.code}`);
  }
  const raw = parseBdJson(res.stdout);
  const rec = asRecord(Array.isArray(raw) ? raw[0] : raw);
  const id = typeof rec.id === "string" ? rec.id : null;
  return { id, raw };
}

/** Append one ask line for the native app to tail and deliver to the live Oracle
 *  session. Shape MUST match Swift `OracleAsk`. */
export async function appendAsk(text: string): Promise<void> {
  await appendFile(askFile(), JSON.stringify({ text }) + "\n", "utf8");
}

/** Which rows `GET /api/sessions` serves (juancode-bknf): `all` every persisted row;
 *  `recent` the app's default load (newest 100 per project plus every live one);
 *  `live` only sessions with a live pty, for pollers that act on running ones. */
export type SessionScope = "all" | "recent" | "live";

/** Fetch the session list from the native app's embedded server. `all` by default:
 *  callers that resolve an id or ref, or treat a missing row as deleted, need every
 *  row. Throws a clear error when the app isn't running (the pty host must be up). */
export async function listSessions(scope: SessionScope = "all"): Promise<unknown> {
  const query = scope === "recent" ? "" : `?${scope}=1`;
  const url = `${nativeApiBase()}/api/sessions${query}`;
  let res: Response;
  try {
    res = await fetch(url);
  } catch {
    throw new Error(
      `Couldn't reach the juancode app at ${nativeApiBase()} — is the native app running on the Mac?`,
    );
  }
  if (!res.ok) throw new Error(`GET /api/sessions returned ${res.status}`);
  const rows: unknown = await res.json();
  snapshots.set(scope, { at: Date.now(), rows: Promise.resolve(rows) });
  return rows;
}

/** How long a `sessionsSnapshot` read is reused. */
export const SESSIONS_SNAPSHOT_TTL_MS = 1500;
const snapshots = new Map<SessionScope, { at: number; rows: Promise<unknown> }>();

/** `listSessions` shared by every reader: concurrent callers join one in-flight
 *  request, and a result is reused for `SESSIONS_SNAPSHOT_TTL_MS`. For pollers and
 *  lookups that tolerate a row ~1.5 s stale; a caller that must see a session it just
 *  created uses `listSessions`. A failed fetch is not kept, so unreachable stays an
 *  error rather than an empty list. */
export function sessionsSnapshot(scope: SessionScope = "all"): Promise<unknown> {
  const hit = snapshots.get(scope);
  if (hit && Date.now() - hit.at < SESSIONS_SNAPSHOT_TTL_MS) return hit.rows;
  const entry = { at: Date.now(), rows: listSessions(scope) };
  snapshots.set(scope, entry);
  entry.rows.catch(() => {
    if (snapshots.get(scope) === entry) snapshots.delete(scope);
  });
  return entry.rows;
}

/** Drop every cached session list, after a change made through this sidecar. */
export function invalidateSessionsSnapshot(): void {
  snapshots.clear();
}

/** Permanently delete a session via the native app's embedded server: it kills the
 *  pty, drops the row from sqlite, and removes any auto-created worktree (best-effort).
 *  Throws a clear error when the app isn't running. */
export async function deleteSession(id: string): Promise<void> {
  const url = `${nativeApiBase()}/api/sessions/${encodeURIComponent(id)}`;
  let res: Response;
  try {
    res = await fetch(url, { method: "DELETE" });
  } catch {
    throw new Error(
      `Couldn't reach the juancode app at ${nativeApiBase()} — is the native app running on the Mac?`,
    );
  }
  if (res.status === 404) throw new Error(`Session ${id} not found`);
  if (!res.ok) throw new Error(`DELETE /api/sessions/${id} returned ${res.status}`);
  invalidateSessionsSnapshot();
}

/** The native server's WebSocket URL, derived from the same base as the HTTP API. */
export function nativeWsUrl(): string {
  return nativeApiBase().replace(/^http/, "ws") + "/ws";
}

/**
 * Deliver a typed reply into a live session's pty from the phone. The native
 * server's `input` message writes straight to the pty by sessionId (no attach
 * needed), so we open a short-lived WS, bracketed-paste the text so the CLI's TUI
 * treats it as one paste, pause, then send CR to submit — mirroring apps/server's
 * `Session.respond`. Resolves only on the daemon's `inputAck` for the CR. The ack
 * says the frame was processed, not that a pty took it: callers check the session
 * is running first.
 */
export async function deliverReply(
  sessionId: string,
  text: string,
  timeoutMs = 5000,
): Promise<void> {
  const url = nativeWsUrl();
  await new Promise<void>((resolve, reject) => {
    const sock = new WebSocket(url);
    let typed = false;
    const finish = (reason?: string) => {
      clearTimeout(timer);
      sock.removeAllListeners();
      sock.on("error", () => {});
      sock.close();
      if (!reason) resolve();
      else
        reject(
          new Error(
            typed
              ? `${reason}: the text may or may not have been typed. Check the session before sending again.`
              : `${reason}. Is the juancode app at ${nativeApiBase()} running?`,
          ),
        );
    };
    const timer = setTimeout(() => finish("No confirmation from the daemon"), timeoutMs);
    sock.on("error", () => finish("Couldn't reach the daemon"));
    sock.on("close", () => finish("The daemon connection closed"));
    sock.on("message", (data) => {
      const frame = parseFrame(data.toString());
      if (frame?.type === "inputAck" && frame.sessionId === sessionId && frame.seq === 2) finish();
    });
    sock.on("open", () => {
      typed = true;
      sock.send(
        JSON.stringify({ type: "input", sessionId, data: `\x1b[200~${text}\x1b[201~`, seq: 1 }),
      );
      // Give the TUI a beat to ingest the paste before the submitting CR.
      setTimeout(() => {
        if (sock.readyState === sock.OPEN)
          sock.send(JSON.stringify({ type: "input", sessionId, data: "\r", seq: 2 }));
      }, 80);
    });
  });
}

function parseFrame(raw: string): Record<string, unknown> | null {
  try {
    return JSON.parse(raw) as Record<string, unknown>;
  } catch {
    return null;
  }
}

/**
 * Send named control keys — Esc, Ctrl-C, an arrow — into a live session's pty
 * (juancode-uigs). The half of remote steering {@link deliverReply} cannot do: it
 * bracketed-pastes its text, and a paste is LITERAL by definition, so an Escape sent
 * that way arrives as the word. Two things were unreachable from the phone because of
 * it — interrupting a runaway agent, and answering a permission prompt, which claude
 * drives with arrows + Enter.
 *
 * Names go on the wire, never bytes: the vocabulary belongs to the core, which
 * resolves it (`key` frame, gated by the `namedKeys` capability). A core too old to
 * know the frame gets the resolved bytes as a plain `input` instead — still raw, still
 * never bracketed-pasted — so the phone's Esc button works whichever core is serving
 * 4280 today. An unknown name is refused here, before the socket, because a name
 * typed into an agent's prompt box as text is the failure this exists to end.
 */
export async function sendKeys(sessionId: string, keys: string[]): Promise<void> {
  const names = keys.map((k) => k.trim()).filter((k) => k.length > 0);
  if (names.length === 0) return;
  const bad = unknownKey(names);
  if (bad !== null) throw new Error(unknownKeyMessage(bad));
  const url = nativeWsUrl();
  await new Promise<void>((resolve, reject) => {
    const sock = new WebSocket(url);
    const fail = (e: unknown) => {
      try {
        sock.close();
      } catch {
        /* already closing */
      }
      reject(
        e instanceof Error
          ? e
          : new Error(`Couldn't reach the juancode app at ${nativeApiBase()} — is it running?`),
      );
    };
    const timer = setTimeout(() => fail(new Error("timed out reaching the native app")), 5000);
    sock.on("error", (e) => {
      clearTimeout(timer);
      fail(e);
    });
    sock.on("message", (data) => {
      const capabilities = serverInfoCapabilities(data.toString());
      if (capabilities === null) return; // not the handshake; ignore the rest
      try {
        sock.send(
          capabilities.includes("namedKeys")
            ? JSON.stringify({ type: "key", sessionId, keys: names })
            : JSON.stringify({ type: "input", sessionId, data: keyBytesFor(names) }),
        );
        // A tick to flush the write before the socket closes, as the other senders do.
        setTimeout(() => {
          clearTimeout(timer);
          try {
            sock.close();
          } catch {
            /* already closing */
          }
          resolve();
        }, 80);
      } catch (e) {
        clearTimeout(timer);
        fail(e);
      }
    });
  });
}

/** The capability list off a `serverInfo` frame, or null when this isn't one.
 *  Every connection is handed one as frame 0 (the server queues it before any
 *  activity fan-out), so a short-lived socket can feature-detect before it sends
 *  anything. Which core is on the other end of 4280 is a launch-time choice —
 *  swift in-process, or the rust daemon behind the app's relay — and the two do
 *  not implement the same set. */
export function serverInfoCapabilities(raw: string): string[] | null {
  let msg: Record<string, unknown>;
  try {
    msg = JSON.parse(raw) as Record<string, unknown>;
  } catch {
    return null;
  }
  if (msg.type !== "serverInfo") return null;
  if (!Array.isArray(msg.capabilities)) return [];
  return msg.capabilities.filter((c): c is string => typeof c === "string");
}

/** Message for a capability the core on the other end doesn't have. Names what
 *  was asked for and what the core actually advertises, so the answer isn't
 *  "it didn't work". */
export function missingCapabilityMessage(capability: string, advertised: string[]): string {
  const list = advertised.length > 0 ? advertised.join(", ") : "none";
  return (
    `The core serving ${nativeApiBase()} doesn't implement "${capability}" ` +
    `(its handshake advertises: ${list}). Reply to the session instead.`
  );
}

/**
 * Queue one or more messages to a session for in-order delivery (juancode-r82), and
 * confirm the daemon took them: each must show up as a new item in the session's queue
 * snapshot. Ids already in the first snapshot don't count, so the same text twice is two
 * messages. Resolves with the new item ids, in order.
 *
 * The daemon holds the queue in memory and types one message at a time once the session
 * can take it: never while a turn runs, a terminal prompt is open, a person is typing
 * or the session is not running.
 *
 * Rejects when nothing was confirmed, saying whether the outcome is known. Never
 * resends: once the frames are out, a lost answer may mean the message is queued.
 */
export async function queueMessages(
  sessionId: string,
  texts: string[],
  timeoutMs = 5000,
): Promise<string[]> {
  const items = texts.map((t) => t.trim()).filter((t) => t.length > 0);
  if (items.length === 0) return [];
  const url = nativeWsUrl();
  return new Promise<string[]>((resolve, reject) => {
    const sock = new WebSocket(url);
    const ids: (string | undefined)[] = items.map(() => undefined);
    let before: Set<unknown> | null = null;
    const finish = (error?: Error) => {
      clearTimeout(timer);
      sock.removeAllListeners();
      sock.on("error", () => {});
      sock.close();
      if (error) reject(error);
      else resolve(ids as string[]);
    };
    const count = () => ids.filter(Boolean).length;
    const lost = (reason: string) => {
      const some = items.length > 1 ? ` ${count()} of ${items.length} were confirmed.` : "";
      finish(
        new Error(
          before
            ? `${reason}: the message may or may not be queued.${some} Check the session before sending again.`
            : `${reason}: nothing was sent. Is the juancode app at ${nativeApiBase()} running?`,
        ),
      );
    };
    const timer = setTimeout(() => lost("No confirmation from the daemon"), timeoutMs);
    sock.on("error", () => lost("Couldn't reach the daemon"));
    sock.on("close", () => lost("The daemon connection closed"));
    sock.on("message", (data) => {
      const capabilities = serverInfoCapabilities(data.toString());
      if (capabilities !== null) {
        if (!capabilities.includes("queue"))
          return finish(new Error(missingCapabilityMessage("queue", capabilities)));
        sock.send(JSON.stringify({ type: "subscribeQueue", sessionId }));
        return;
      }
      const frame = parseFrame(data.toString());
      if (frame?.sessionId !== sessionId) return;
      if (frame.type === "error") {
        const why =
          frame.message === "queue-item-not-found" ? "it has no such session" : frame.message;
        const some = count() ? ` (${count()} of ${items.length} were queued)` : "";
        return finish(new Error(`The daemon refused the message: ${String(why)}${some}.`));
      }
      if (frame.type !== "queue" || !Array.isArray(frame.items)) return;
      const queued = frame.items as { id?: string; text?: string }[];
      if (!before) {
        before = new Set(queued.map((i) => i.id));
        for (const text of items)
          sock.send(JSON.stringify({ type: "queueMessage", sessionId, text }));
        return;
      }
      for (const item of queued) {
        if (!item.id || before.has(item.id) || ids.includes(item.id)) continue;
        const at = items.findIndex((text, i) => !ids[i] && text === item.text);
        if (at >= 0) ids[at] = item.id;
      }
      if (count() === items.length) finish();
    });
  });
}

/** What happens next to a message the daemon has queued for a session. `session` is
 *  null when the list no longer has it, undefined when the list could not be read. */
export function queuedState(
  session: { status: string; dormant?: boolean } | null | undefined,
  activity: "busy" | "idle" | "waiting_input" | undefined,
): string {
  if (notRunning(session))
    return "held: the session is not running, so it goes in only if the session is resumed before the daemon restarts";
  if (activity === "waiting_input")
    return "held: a terminal prompt is open in the session; it goes in once that is answered";
  if (activity === "busy") return "waits for the current turn to finish";
  if (activity === "idle") return "delivering now";
  return "the session's current state is unknown";
}

/** A session known not to have a live pty. False when the list could not be read. */
export function notRunning(
  session: { status: string; dormant?: boolean } | null | undefined,
): boolean {
  return session === null || (!!session && (session.status !== "running" || !!session.dormant));
}

export interface ChatReply {
  reply: string;
  isError: boolean;
  sessionId: string | null;
  /** The turn may already have acted: never run this message again. */
  noRerun?: boolean;
}

/** Where a chat turn came from, when the caller knows. A Telegram origin is
 *  threaded into the Oracle's system prompt so dispatches it makes during the
 *  turn carry the chat id — the lifecycle back-channel's correlation. */
export interface ChatOrigin {
  telegramChatId?: number;
}

/** Run one headless Oracle turn: `claude -p` in the control dir, returning clean
 *  text (no TUI) suitable for the phone console. We strip `ANTHROPIC_API_KEY` from
 *  the subprocess env so claude uses the user's claude.ai subscription + connectors
 *  — matching the GUI Oracle (the key is only present in interactive shells via
 *  ~/.zshrc, never in the GUI app's login env). Continuity comes from `--resume`
 *  with `sessionId`; if that id is stale we retry once fresh. The resulting session is
 *  recorded in the chat-session store so the console can list + continue it later. */
export async function oracleChat(
  text: string,
  sessionId?: string | null,
  origin?: ChatOrigin,
): Promise<ChatReply> {
  const turn = await planTurn(text, sessionId);
  const resume = turn.resume;
  const extraSystem = originSystemPrompt(origin);
  let result = await runClaude(turn.text, resume, extraSystem);
  // A stale/unknown resume id makes claude exit with "No conversation found" — start
  // a fresh conversation rather than surfacing that as the Oracle's answer. Any other
  // failure may have acted, so it is not repeated.
  if (result.processError && resume && looksLikeStaleSession(result.reply.reply)) {
    result = await runClaude(turn.text, null, extraSystem);
  }
  const reply = result.reply;
  await persistChatSession(resume, text, reply.sessionId);
  return reply;
}

/** The per-turn system-prompt addendum for a known origin; "" when there is none.
 *  Exported for unit testing — this is the contract that makes Telegram-originated
 *  dispatches carry their chat id. */
export function originSystemPrompt(origin?: ChatOrigin): string {
  if (origin?.telegramChatId == null) return "";
  return (
    `This request came from Telegram chat ${origin.telegramChatId}. ` +
    `When you dispatch via POST /api/dispatch during this turn, include ` +
    `"telegramChatId": ${origin.telegramChatId} in the JSON body so the dispatched ` +
    `agent's lifecycle pings (needs input / finished) route back to this chat. ` +
    `When you queue a message to a session (oracle_queue_messages or POST /api/queue), ` +
    `pass "telegramChatId": ${origin.telegramChatId} too, so its answer comes back here.`
  );
}

/** The prompt and resume id a turn actually runs with: a resume that would rebuild a
 *  large expired cache becomes a fresh session opening with a short carry-over. */
async function planTurn(
  text: string,
  sessionId: string | null | undefined,
): Promise<{ text: string; resume: string | null }> {
  const resume = sessionId && sessionId.length > 0 ? sessionId : null;
  if (!resume) return { text, resume };
  const decision = await assessResume(oracleDir(), resume);
  if (decision.action === "resume") return { text, resume };
  console.error(`oracle: starting fresh instead of resuming ${resume} (${decision.reason})`);
  return { text: decision.carry + text, resume: null };
}

/** The headless Oracle orchestrates rather than codes, so it runs Sonnet at high
 *  effort. JUANCODE_ORACLE_MODEL / JUANCODE_ORACLE_EFFORT override either half;
 *  "default" leaves that one to the CLI. */
export function oracleModelArgs(env: NodeJS.ProcessEnv = process.env): string[] {
  const model = env.JUANCODE_ORACLE_MODEL?.trim() || "sonnet";
  const effort = env.JUANCODE_ORACLE_EFFORT?.trim() || "high";
  return [
    ...(model === "default" ? [] : ["--model", model]),
    ...(effort === "default" ? [] : ["--effort", effort]),
  ];
}

/** Record a finished turn's session so the console can list + continue it. Continuing
 *  the same id just bumps its timestamp; anything else (a new chat, or a fresh id after
 *  a stale resume) is recorded with a title derived from the prompt. Shared by the
 *  blocking (`oracleChat`) and streaming (`oracleChatStream`) paths. */
async function persistChatSession(
  resume: string | null,
  text: string,
  sessionId: string | null,
): Promise<void> {
  if (!sessionId) return;
  if (resume && sessionId === resume) await touchChatSession(sessionId);
  else await upsertChatSession(sessionId, deriveTitle(text));
}

/** A short, single-line label for a chat session, from its opening prompt. */
export function deriveTitle(text: string): string {
  const firstLine = text.trim().split(/\r?\n/, 1)[0]?.trim() ?? "";
  if (!firstLine) return "New chat";
  return firstLine.length > 50 ? firstLine.slice(0, 49).trimEnd() + "…" : firstLine;
}

/** Injected so the headless turn embodies Oracle (claude's default system prompt
 *  otherwise dominates and it answers as generic Claude Code). Mirrors the role the
 *  GUI Oracle gets from its seed prompt + AGENTS.md, plus phone-screen brevity. */
export const ORACLE_SYSTEM =
  "You are Oracle, the global orchestrator for this machine (see ./AGENTS.md). " +
  "Operate at the GLOBAL level across every project: manage the global bd tracker " +
  "(prefix oracle-), read ./state.json to see running sessions, and dispatch agents " +
  "into projects through the sidecar: " +
  "`curl -sS -X POST http://127.0.0.1:4281/api/dispatch -H 'content-type: application/json' " +
  '-d \'{"project":"<abs path>","prompt":"<instruction>"}\'` (optional fields: ' +
  '"provider":"codex"|"opencode"|"kimi"|"antigravity"|"cursor", "worktree":true, and "telegramChatId":<id> when told ' +
  "the request came from a Telegram chat). Omit provider/model unless the user chose one: the sidecar picks the model from " +
  `"taskType", which you always pass: ${TASK_TYPES.join("|")}. ` +
  'An explicit model (pass its provider too) pins it; "model":"default" keeps the CLI default. ' +
  "The reply carries the real outcome — dispatchId " +
  "plus sessionId, queued, or the actual error — so report it instead of assuming success. " +
  'NEVER RE-POST A DISPATCH: `"queued":true` (or `"willStart":true`) means ACCEPTED and ' +
  "starting by itself, not failed. Posting the same work twice is how two agents ended up " +
  "on one destructive ticket. Read the reply's `advice` field and follow it; if you really " +
  'must dispatch the same work again, say so and pass "force":true. ' +
  "DISPATCH BY DEFAULT: you are an orchestrator, not a worker. Any task that touches " +
  "a project's code, files, tests, or git you dispatch to an agent in that project — " +
  "never read, edit, or run a project's contents yourself, even if it seems quick. " +
  "Only act inline when the request is purely global, or no project in state.json " +
  "matches (then say so and ask for the path). When unsure, assume it's project work " +
  "and dispatch. " +
  "DISPATCH STATUS: to answer 'what happened to my dispatch / that agent', check " +
  "`curl -sS http://127.0.0.1:4281/api/dispatches` — recent dispatches with their " +
  "durable outcomes and current session state (remote MCP clients have the same data " +
  "as the oracle_dispatch_status tool). Summarize conversationally: started/queued/" +
  "failed, and whether the session is still running. " +
  "OBSERVE: when the user asks you to 'observe', 'watch', or 'keep me posted on' a " +
  "session, subscribe them to its Telegram alerts by POSTing its id to the sidecar: " +
  "`curl -sS -X POST http://127.0.0.1:4281/api/observe -H 'content-type: application/json' " +
  '-d \'{"sessionId":"<id>"}\'` (and /api/unobserve to stop). They\'ll then be pinged on ' +
  "Telegram only when that session needs input or finishes. Dispatches that carried a " +
  "telegramChatId notify their originating chat automatically — no observe needed. " +
  "You are talking to the user on a phone — keep replies short and skimmable.";

async function runClaude(
  text: string,
  resume: string | null,
  extraSystem = "",
): Promise<{ reply: ChatReply; processError: boolean }> {
  const claude = process.env.JUANCODE_CLAUDE_BIN || "claude";
  const args = [
    "-p",
    text,
    "--output-format",
    "json",
    "--dangerously-skip-permissions",
    "--append-system-prompt",
    extraSystem ? `${ORACLE_SYSTEM}\n${extraSystem}` : ORACLE_SYSTEM,
  ];
  if (resume) args.push("--resume", resume);
  args.push(...oracleModelArgs());

  const env = { ...process.env };
  delete env.ANTHROPIC_API_KEY;

  const { code, stdout, stderr, timedOut } = await captureProcess(claude, args, {
    cwd: oracleDir(),
    env,
    timeoutMs: TURN_TIMEOUT_MS,
  });

  if (timedOut) {
    return {
      reply: { reply: TURN_STOPPED, isError: true, sessionId: null, noRerun: true },
      processError: false,
    };
  }

  let parsed: Record<string, unknown> | null = null;
  try {
    parsed = asRecord(JSON.parse(stdout.trim()));
  } catch {
    /* handled below */
  }
  if (!parsed) {
    const processError = code !== 0 || !stdout.trim();
    const reply = processError ? stderr.trim() || `claude exited ${code}` : stdout.trim();
    return { reply: { reply, isError: true, sessionId: null }, processError };
  }

  const isError = parsed.is_error === true || code !== 0;
  const result = typeof parsed.result === "string" ? parsed.result : "";
  const reply = result || (isError ? stderr.trim() || `claude exited ${code}` : "");
  // More than one turn means tools ran before the failure (or before saying nothing).
  const actedThenFailed = Number(parsed.num_turns) > 1 && (isError || !result.trim());
  const sessionId =
    (code === 0 || actedThenFailed) && typeof parsed.session_id === "string"
      ? parsed.session_id
      : null;
  return {
    reply: actedThenFailed
      ? {
          reply: `${reply || "Claude gave no reply."}\n\nIt may have done part of the work, so check before asking again.`,
          isError: true,
          sessionId,
          noRerun: true,
        }
      : { reply, isError, sessionId },
    processError: code !== 0,
  };
}

// ── Streaming chat (live SSE) ────────────────────────────────────────────────
// The phone console upgrades the chat into a live stream: instead of blocking on a
// single `claude -p --output-format json` call (minutes, with only a typing dot),
// it consumes `--output-format stream-json` and renders the Oracle's reply as it is
// produced. `oracleChatStream` runs the turn and invokes `onDelta` for each chunk of
// assistant text; the HTTP layer (index.ts) relays those over Server-Sent Events.

/** Pull the text out of a `content_block_delta` partial event (token-level streaming
 *  from `--include-partial-messages`); "" for any other event. */
function partialDeltaText(event: unknown): string {
  const e = asRecord(event);
  if (e.type !== "content_block_delta") return "";
  const delta = asRecord(e.delta);
  return delta.type === "text_delta" && typeof delta.text === "string" ? delta.text : "";
}

/** Concatenate the text blocks of a whole `assistant` message (used when a run emits
 *  no token-level partials), ignoring tool-use / thinking blocks. */
function assistantMessageText(message: unknown): string {
  const content = asRecord(message).content;
  if (!Array.isArray(content)) return "";
  return content
    .map(asRecord)
    .filter((b) => b.type === "text" && typeof b.text === "string")
    .map((b) => b.text as string)
    .join("");
}

/**
 * Stateful reducer over claude's `--output-format stream-json` NDJSON. Each line is
 * one of:
 *   - {type:"system",subtype:"init",session_id}                     → carries the id
 *   - {type:"stream_event",event:{type:"content_block_delta",delta:{type:"text_delta",text}}}
 *                                                                    → token partials
 *   - {type:"assistant",message:{content:[{type:"text",text}]},session_id}
 *                                                                    → a whole message
 *   - {type:"result",subtype,result,is_error,session_id}            → final summary
 * We prefer token partials; if a run produces none we fall back to whole assistant
 * messages; if neither yields text the final `result` is surfaced via `fallbackText`.
 * Exported for unit testing — the parsing contract is the fragile part.
 */
export class ChatStreamReducer {
  sessionId: string | null = null;
  isError = false;
  done = false;
  /** The final `result` text — only emitted when nothing streamed (see fallbackText). */
  private finalText = "";
  private sawPartial = false;
  private emittedText = false;

  /** Feed one parsed NDJSON object; returns assistant text to append (already deduped). */
  push(obj: Record<string, unknown>): string[] {
    const sid = obj.session_id;
    if (typeof sid === "string" && sid) this.sessionId = sid;

    switch (obj.type) {
      case "stream_event": {
        const text = partialDeltaText(obj.event);
        if (!text) return [];
        this.sawPartial = true;
        this.emittedText = true;
        return [text];
      }
      case "assistant": {
        if (this.sawPartial) return []; // already streamed this turn token-by-token
        const text = assistantMessageText(obj.message);
        if (!text) return [];
        this.emittedText = true;
        return [text];
      }
      case "result": {
        this.done = true;
        if (obj.is_error === true) this.isError = true;
        if (typeof obj.result === "string") this.finalText = obj.result;
        return [];
      }
      default:
        return [];
    }
  }

  /** Text to emit after the stream ends if nothing streamed live; "" otherwise. */
  fallbackText(): string {
    return this.emittedText ? "" : this.finalText;
  }
}

interface StreamRunResult {
  sessionId: string | null;
  isError: boolean;
  emittedAny: boolean;
  /** The process failed to produce a usable turn (non-zero exit, nothing emitted). */
  processError: boolean;
  errorText: string;
  timedOut: boolean;
}

/** Spawn one `claude -p --output-format stream-json` turn, invoking `onDelta` for each
 *  chunk of assistant text as it arrives. Mirrors `runClaude`'s env handling (strips
 *  ANTHROPIC_API_KEY so claude uses the claude.ai subscription). `signal` aborts the
 *  child if the client disconnects. */
async function runClaudeStream(
  text: string,
  resume: string | null,
  onDelta: (text: string) => void,
  signal?: AbortSignal,
): Promise<StreamRunResult> {
  const claude = process.env.JUANCODE_CLAUDE_BIN || "claude";
  const args = [
    "-p",
    text,
    "--output-format",
    "stream-json",
    "--verbose", // required by claude for stream-json under -p
    "--include-partial-messages", // token-level deltas, not just whole messages
    "--dangerously-skip-permissions",
    "--append-system-prompt",
    ORACLE_SYSTEM,
  ];
  if (resume) args.push("--resume", resume);
  args.push(...oracleModelArgs());

  const env = { ...process.env };
  delete env.ANTHROPIC_API_KEY;

  const reducer = new ChatStreamReducer();
  let emittedAny = false;
  let stderr = "";
  let timedOut = false;

  const code = await new Promise<number>((resolve) => {
    const child = spawn(claude, args, { cwd: oracleDir(), env, stdio: ["ignore", "pipe", "pipe"] });
    const timer = setTimeout(() => {
      timedOut = true;
      killTurn(child);
    }, TURN_TIMEOUT_MS);
    const onAbort = () => child.kill("SIGKILL");
    if (signal) {
      if (signal.aborted) onAbort();
      else signal.addEventListener("abort", onAbort, { once: true });
    }
    let buf = "";
    child.stdout.on("data", (d: Buffer) => {
      buf += d.toString();
      let nl: number;
      // Line-buffer the NDJSON stream; a chunk can split mid-line.
      while ((nl = buf.indexOf("\n")) >= 0) {
        const line = buf.slice(0, nl).trim();
        buf = buf.slice(nl + 1);
        if (!line) continue;
        let obj: unknown;
        try {
          obj = JSON.parse(line);
        } catch {
          continue; // ignore any non-JSON noise on stdout
        }
        for (const piece of reducer.push(asRecord(obj))) {
          emittedAny = true;
          onDelta(piece);
        }
      }
    });
    child.stderr.on("data", (d) => (stderr += d));
    const finish = (c: number) => {
      clearTimeout(timer);
      if (signal) signal.removeEventListener("abort", onAbort);
      resolve(c);
    };
    child.on("error", () => finish(-1));
    child.on("close", (c) => finish(c ?? -1));
  });

  // If the turn produced no streamed text, fall back to the final `result` body.
  const fallback = reducer.fallbackText();
  if (fallback) {
    emittedAny = true;
    onDelta(fallback);
  }

  if (timedOut) {
    onDelta(emittedAny ? `\n\n${TURN_STOPPED}` : TURN_STOPPED);
    emittedAny = true;
  }

  return {
    timedOut,
    sessionId: reducer.sessionId,
    isError: timedOut || reducer.isError || code !== 0,
    emittedAny,
    processError: !timedOut && code !== 0 && !emittedAny,
    errorText: stderr.trim() || `claude exited ${code}`,
  };
}

export interface ChatStreamDone {
  sessionId: string | null;
  isError: boolean;
}

/** Run one streaming Oracle turn. Calls `onDelta` for each chunk of reply text, then
 *  resolves once the turn is done. A stale `--resume` id (nothing streamed, the CLI says
 *  there is no such conversation) is retried once as a fresh conversation, matching `oracleChat`. The finished
 *  session is persisted so the console can list + continue it. */
export async function oracleChatStream(
  text: string,
  sessionId: string | null | undefined,
  onDelta: (text: string) => void,
  signal?: AbortSignal,
): Promise<ChatStreamDone> {
  const turn = await planTurn(text, sessionId);
  const resume = turn.resume;
  let res = await runClaudeStream(turn.text, resume, onDelta, signal);
  // Stale/unknown resume id → claude exits non-zero with nothing streamed; retry fresh
  // (but only when nothing was shown, so we never double up a visible reply).
  if (res.processError && resume && looksLikeStaleSession(res.errorText) && !signal?.aborted) {
    res = await runClaudeStream(turn.text, null, onDelta, signal);
  }
  if (res.processError && !res.emittedAny) {
    // Nothing usable came back — surface the failure as the reply body.
    onDelta(res.errorText);
    return { sessionId: res.sessionId, isError: true };
  }
  await persistChatSession(resume, text, res.sessionId);
  return { sessionId: res.sessionId, isError: res.isError };
}

/** Reset the phone chat conversation (next `oracleChat` starts fresh). */
export async function resetChat(): Promise<void> {
  await rm(chatSessionFile(), { force: true });
}
