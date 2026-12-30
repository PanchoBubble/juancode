import type { WorkspaceCheckout } from "./workspace-checkout.ts";
// Saved result association snapshot: ticket, epic, chainParent, chainMembers (optional on older records).
// Native-backend session-event listener for the Oracle sidecar. Owns the single
// long-lived WebSocket client to the native app's embedded server and re-emits
// every `activity` broadcast to in-process subscribers (the Telegram bridge),
// plus opt-in rendered-`screen` frames to per-session viewers (juancode-a2h.3).
//
// The native Hummingbird server (127.0.0.1:4280, ws path /ws) broadcasts
// `activity` for every session automatically on connect (no subscribe needed —
// see WebSocketConnection.start()), so we just connect and fan those out.

import { WebSocket } from "ws";
import { AttentionMirror } from "./attention.ts";
// Additive attention.items[].result snapshots mirror SavedSessionResult in Swift.
export type { SavedSessionResult } from "./attention.ts";

/** Shared daemon inbox for Oracle/Telegram consumers; null while unavailable. */
export const attention = new AttentionMirror((frame) => sendToNative(frame));

/** Resolve the native backend's WS URL from the same base oracle.ts uses for its
 *  HTTP calls. Kept local (oracle.ts doesn't export nativeApiBase). */
function nativeHttpBase(): string {
  return process.env.JUANCODE_API
    ? process.env.JUANCODE_API.replace(/\/$/, "")
    : `http://127.0.0.1:${process.env.JUANCODE_PORT || "4280"}`;
}

function nativeWsUrl(): string {
  return nativeHttpBase().replace(/^http/, "ws") + "/ws";
}

// ── Session-event fan-out (juancode-2l4) ─────────────────────────────────────
// This module owns the one long-lived WS to the native backend; consumers (the
// Telegram bridge) subscribe here instead of opening their own socket. Every
// `activity` broadcast is re-emitted — including notify:false ones, so subscribers
// can keep a warm per-session state cache — and the `notify` flag carries the
// server's de-spam gate through unchanged.

/** Whole-tree change rollup a settled turn left behind (files changed, line
 *  additions/deletions vs HEAD). Mirrors the native `ChangeStat`, minus its
 *  desktop-local debounce signature. */
export interface SessionChanges {
  files: number;
  additions: number;
  deletions: number;
}

export interface SessionActivityEvent {
  sessionId: string;
  state: "busy" | "idle" | "waiting_input";
  notify: boolean;
  /** Attached by the native server only on the settle edge (a turn finishing
   *  over a dirty tree — when the desktop change badge appears); absent otherwise. */
  changes?: SessionChanges;
  /** The Oracle dispatch this session was spawned from (persisted on its
   *  SessionMeta), so lifecycle events route back to the dispatching chat;
   *  absent for interactive sessions. */
  dispatchId?: string;
}

/** A stuck-session advisory (juancode-1vo0): the daemon noticed a session going
 *  nowhere — the same tool call repeated with identical canonicalised arguments, or a
 *  claim to be working with no transcript record and no output behind it.
 *
 *  Advisory only. The daemon has already decided to do nothing about it: nothing is
 *  killed, nothing is typed into the pty, and `advice` is a sentence for a human. It
 *  is broadcast unsolicited, like `activity`, so there is nothing to subscribe to.
 *
 *  Only the rust core sends it (wire capability `stuck`); the Swift core has no
 *  transcript seam, so under that backend this never arrives and nothing breaks. */
export interface SessionStuckEvent {
  sessionId: string;
  /** `undelivered`: a queued message (often a session notification) was typed and
   *  never submitted, and the daemon retired it unsent rather than paste it again. */
  kind: "repeat" | "stall" | "undelivered";
  /** The tool a repeat run is on; absent for a stall. */
  tool?: string;
  /** Consecutive identical calls; 0 for a stall. */
  run: number;
  /** How long the session has been dormant while claiming to work; 0 for a repeat. */
  quietMs: number;
  /** The whole message. Arguments in it are already head-truncated server-side. */
  advice: string;
  dispatchId?: string;
}

/** Parse a raw WS message object into a SessionStuckEvent, or null if it isn't one.
 *  Lenient like the rest of this module: a malformed frame is dropped, not thrown. */
export function parseStuckEvent(msg: Record<string, unknown>): SessionStuckEvent | null {
  if (msg.type !== "stuck") return null;
  if (typeof msg.sessionId !== "string" || !msg.sessionId) return null;
  if (msg.kind !== "repeat" && msg.kind !== "stall" && msg.kind !== "undelivered") return null;
  if (typeof msg.advice !== "string" || !msg.advice) return null;
  const ev: SessionStuckEvent = {
    sessionId: msg.sessionId,
    kind: msg.kind,
    run: typeof msg.run === "number" ? msg.run : 0,
    quietMs: typeof msg.quietMs === "number" ? msg.quietMs : 0,
    advice: msg.advice,
  };
  if (typeof msg.tool === "string" && msg.tool) ev.tool = msg.tool;
  if (typeof msg.dispatchId === "string" && msg.dispatchId) ev.dispatchId = msg.dispatchId;
  return ev;
}

/** A per-session usage reading (juancode-lncw), lifted off the `sessionMeta`
 *  frames the endpoint already broadcasts on every usage poll — so this costs no
 *  new wire message and nothing in any request path.
 *
 *  `contextTokens` is what the live conversation currently occupies of the model's
 *  window (the newest turn's input + cache tokens), NOT the cumulative
 *  `totalTokens`, which only grows. `contextWindow` comes from the price/window
 *  table in the Swift core — the sidecar never sees a model id, so it never has to
 *  keep a copy of that table. Either half can be absent (an unknown model, a core
 *  with no usage seam), and then `contextFraction` is absent too rather than 0. */
export interface SessionUsageSample {
  sessionId: string;
  totalTokens: number;
  /** Estimated spend to date, absent when the model was unpriced. */
  costUsd?: number;
  contextTokens?: number;
  contextWindow?: number;
  /** contextTokens / contextWindow; absent when either half is. */
  contextFraction?: number;
  dispatchId?: string;
}

/** Pull the usage block off a `sessionMeta` frame, or null when the frame isn't one
 *  / carries no usage yet. Lenient like the rest of this module: a malformed frame
 *  is dropped, not thrown. */
export function parseUsageSample(msg: Record<string, unknown>): SessionUsageSample | null {
  if (msg.type !== "sessionMeta") return null;
  const session = msg.session;
  if (typeof session !== "object" || session === null) return null;
  const meta = session as Record<string, unknown>;
  const sessionId = typeof meta.id === "string" ? meta.id : "";
  if (!sessionId) return null;
  const usage = meta.usage;
  if (typeof usage !== "object" || usage === null) return null;
  const u = usage as Record<string, unknown>;
  if (typeof u.totalTokens !== "number") return null;
  const sample: SessionUsageSample = { sessionId, totalTokens: u.totalTokens };
  if (typeof u.costUsd === "number") sample.costUsd = u.costUsd;
  if (typeof u.contextTokens === "number") sample.contextTokens = u.contextTokens;
  if (typeof u.contextWindow === "number" && u.contextWindow > 0) {
    sample.contextWindow = u.contextWindow;
  }
  if (sample.contextTokens !== undefined && sample.contextWindow !== undefined) {
    sample.contextFraction = sample.contextTokens / sample.contextWindow;
  }
  if (typeof meta.dispatchId === "string" && meta.dispatchId) sample.dispatchId = meta.dispatchId;
  return sample;
}

type UsageListener = (sample: SessionUsageSample) => void;
const usageListeners: UsageListener[] = [];

/** Subscribe to per-session usage readings. Fires on every meta update that carries
 *  usage — deciding which of those is worth a ping is the consumer's job
 *  (`usage-alerts.ts` latches one alert per crossing). Listener errors are isolated. */
export function onSessionUsage(listener: UsageListener): void {
  usageListeners.push(listener);
}

function emitUsageSample(sample: SessionUsageSample): void {
  for (const listener of usageListeners) {
    try {
      listener(sample);
    } catch (e) {
      console.warn("oracle-mcp usage listener failed:", e instanceof Error ? e.message : e);
    }
  }
}

type LifecycleListener = (event: {
  sessionId: string;
  dispatchId?: string;
  state: "exited";
  notify: boolean;
}) => void;
const lifecycleListeners = new Set<LifecycleListener>();
export function onSessionExit(listener: LifecycleListener): () => void {
  lifecycleListeners.add(listener);
  return () => {
    lifecycleListeners.delete(listener);
  };
}
const deletedListeners = new Set<(sessionId: string) => void>();
/** Fires when the core forgets a session (`sessionDeleted`), not when it merely exits. */
export function onSessionDeleted(listener: (sessionId: string) => void): () => void {
  deletedListeners.add(listener);
  return () => {
    deletedListeners.delete(listener);
  };
}
const connectionListeners = new Set<() => void>();
export function onNativeConnection(listener: () => void): () => void {
  connectionListeners.add(listener);
  return () => {
    connectionListeners.delete(listener);
  };
}
function emitExit(sessionId: string, dispatchId?: string): void {
  for (const listener of lifecycleListeners) {
    try {
      listener({ sessionId, ...(dispatchId ? { dispatchId } : {}), state: "exited", notify: true });
    } catch (e) {
      console.warn("session exit listener failed:", e);
    }
  }
}

type SessionEventListener = (ev: SessionActivityEvent) => void;
const sessionEventListeners: SessionEventListener[] = [];

type StuckListener = (ev: SessionStuckEvent) => void;
const stuckListeners: StuckListener[] = [];

/** Subscribe to stuck-session advisories. Listener errors are isolated. */
export function onSessionStuck(listener: StuckListener): void {
  stuckListeners.push(listener);
}

function emitStuckEvent(ev: SessionStuckEvent): void {
  for (const listener of stuckListeners) {
    try {
      listener(ev);
    } catch (e) {
      console.warn("oracle-mcp stuck listener failed:", e instanceof Error ? e.message : e);
    }
  }
}

/** Subscribe to native session activity events. Listener errors are isolated.
 *  Returns the unsubscribe. */
export function onSessionEvent(listener: SessionEventListener): () => void {
  sessionEventListeners.push(listener);
  return () => {
    const i = sessionEventListeners.indexOf(listener);
    if (i >= 0) sessionEventListeners.splice(i, 1);
  };
}

/** The last live state each session reported, warmed by the connect-time snapshot. */
const lastActivity = new Map<string, SessionActivityEvent["state"]>();

/** A session's last reported live state, or undefined before it has reported one. */
export function sessionActivity(sessionId: string): SessionActivityEvent["state"] | undefined {
  return lastActivity.get(sessionId);
}

function emitSessionEvent(ev: SessionActivityEvent): void {
  lastActivity.set(ev.sessionId, ev.state);
  for (const listener of sessionEventListeners) {
    try {
      listener(ev);
    } catch (e) {
      console.warn("oracle-mcp session event listener failed:", e instanceof Error ? e.message : e);
    }
  }
}

// ── Rendered-screen stream (juancode-a2h.3) ──────────────────────────────────
// TS mirror of the native server's `screen` wire frames (see ScreenWire.swift /
// WireProtocol.swift — keep both sides in sync). A screen viewer renders these
// rows directly: no client-side terminal emulator, and — because subscribing is
// read-only server-side — no participation in the desktop's grid ownership.

/** One styled run of a row. `fg`/`bg`: an ANSI-256 index as a number, truecolor
 *  as "#rrggbb", "inv" for default-inverted; absent = the default color. `st` is
 *  a style bitmask (1 bold, 2 underline, 4 blink, 8 inverse, 16 invisible,
 *  32 dim, 64 italic, 128 strikethrough); absent = plain. */
export interface ScreenSegment {
  text: string;
  fg?: number | string;
  bg?: number | string;
  st?: number;
}

/** One row of a `screen` frame: its index in the visible grid (0 = top) and its
 *  segments. Empty `segs` = a blank row. */
export interface ScreenRowUpdate {
  row: number;
  segs: ScreenSegment[];
}

/** A frame of the rendered-screen stream. `reset: true` carries the full grid
 *  (sent first after `subscribeScreen` and again on a geometry / alt-screen
 *  flip); `reset: false` carries only the rows that changed since the last
 *  frame, coalesced server-side on an ~80ms tick. */
export interface ScreenFrame {
  sessionId: string;
  reset: boolean;
  cols: number;
  rows: number;
  cursorX: number;
  cursorY: number;
  cursorVisible: boolean;
  alt: boolean;
  lines: ScreenRowUpdate[];
}

/** Parse a raw WS message object into a ScreenFrame, or null if it isn't one.
 *  Lenient like the rest of this module: malformed frames are dropped, not thrown. */
export function parseScreenFrame(msg: Record<string, unknown>): ScreenFrame | null {
  if (msg.type !== "screen") return null;
  if (typeof msg.sessionId !== "string" || !msg.sessionId) return null;
  if (typeof msg.cols !== "number" || typeof msg.rows !== "number") return null;
  if (!Array.isArray(msg.lines)) return null;
  const lines: ScreenRowUpdate[] = [];
  for (const l of msg.lines as unknown[]) {
    if (typeof l !== "object" || l === null) return null;
    const row = (l as Record<string, unknown>).row;
    const segs = (l as Record<string, unknown>).segs;
    if (typeof row !== "number" || !Array.isArray(segs)) return null;
    lines.push({ row, segs: segs as ScreenSegment[] });
  }
  return {
    sessionId: msg.sessionId,
    reset: msg.reset === true,
    cols: msg.cols,
    rows: msg.rows,
    cursorX: typeof msg.cursorX === "number" ? msg.cursorX : 0,
    cursorY: typeof msg.cursorY === "number" ? msg.cursorY : 0,
    cursorVisible: msg.cursorVisible !== false,
    alt: msg.alt === true,
    lines,
  };
}

/** Client-side reconstruction of a session's screen from `screen` frames: apply a
 *  full snapshot on `reset`, patch listed rows otherwise. Rendering (2kz.3) reads
 *  `line()`/`lineText()`; `text()` gives the whole screen as plain text. */
export class ScreenMirror {
  cols = 0;
  rows = 0;
  cursorX = 0;
  cursorY = 0;
  cursorVisible = true;
  alt = false;
  private grid: ScreenSegment[][] = [];

  apply(frame: ScreenFrame): void {
    if (frame.reset || frame.rows !== this.rows || frame.cols !== this.cols) {
      this.grid = Array.from({ length: frame.rows }, () => []);
    }
    this.cols = frame.cols;
    this.rows = frame.rows;
    this.cursorX = frame.cursorX;
    this.cursorY = frame.cursorY;
    this.cursorVisible = frame.cursorVisible;
    this.alt = frame.alt;
    for (const line of frame.lines) {
      if (line.row >= 0 && line.row < this.grid.length) this.grid[line.row] = line.segs;
    }
  }

  line(row: number): ScreenSegment[] {
    return this.grid[row] ?? [];
  }

  lineText(row: number): string {
    return this.line(row)
      .map((s) => s.text)
      .join("");
  }

  /** The visible screen as text, trailing blank rows dropped. */
  text(): string {
    const rows: string[] = [];
    for (let r = 0; r < this.grid.length; r++) rows.push(this.lineText(r));
    let end = rows.length;
    while (end > 0 && rows[end - 1] === "") end -= 1;
    return rows.slice(0, end).join("\n");
  }
}

type ScreenListener = (frame: ScreenFrame) => void;
const screenListeners = new Map<string, ScreenListener[]>();

/** Subscribe to a session's rendered-screen stream over the shared native WS.
 *  Sends `subscribeScreen` on first listener (and again on every reconnect, so a
 *  fresh snapshot arrives), `unsubscribeScreen` when the last listener leaves.
 *  Returns an unsubscribe function. Listener errors are isolated. */
export function onSessionScreen(sessionId: string, listener: ScreenListener): () => void {
  const list = screenListeners.get(sessionId) ?? [];
  list.push(listener);
  screenListeners.set(sessionId, list);
  if (list.length === 1) sendToNative({ type: "subscribeScreen", sessionId });
  return () => {
    const cur = screenListeners.get(sessionId);
    if (!cur) return;
    const idx = cur.indexOf(listener);
    if (idx >= 0) cur.splice(idx, 1);
    if (cur.length === 0) {
      screenListeners.delete(sessionId);
      sendToNative({ type: "unsubscribeScreen", sessionId });
    }
  };
}

function emitScreenFrame(frame: ScreenFrame): void {
  for (const listener of screenListeners.get(frame.sessionId) ?? []) {
    try {
      listener(frame);
    } catch (e) {
      console.warn("oracle-mcp screen listener failed:", e instanceof Error ? e.message : e);
    }
  }
}

// ── Global pause (juancode-tnxx) ─────────────────────────────────────────────
// The phone's half of the desktop's pause button. The native endpoint owns the
// paused set and publishes it as `pauseState` — once right after `serverInfo`, and
// again on every change whichever surface made it — so this module never keeps a
// tally of its own, it just mirrors the last frame it was sent.

/** Capabilities the connected endpoint advertised, from its `serverInfo`. Empty
 *  until the handshake lands (and again after a disconnect), so a caller that
 *  feature-detects on it fails closed. */
let nativeCapabilities: string[] = [];

/** The set the endpoint says a play would revive right now. Null means we have not
 *  been told yet — distinct from an empty set, which means "no pause is in effect". */
let pausedSessionIds: string[] | null = null;

type PauseListener = (paused: string[]) => void;
const pauseListeners: PauseListener[] = [];

/** Whether this endpoint can pause and play everything at once. False on a core
 *  with no such frame, and false before the handshake — the caller should say so
 *  rather than send a frame into the dark. */
export function supportsGlobalPause(): boolean {
  return nativeCapabilities.includes("globalPause");
}

/** The sessions a play would revive, or null before the endpoint has said. */
export function pausedSessions(): string[] | null {
  return pausedSessionIds;
}

/** Watch the paused set. Fires on every `pauseState`, including the snapshot that
 *  lands on connect. Listener errors are isolated. */
export function onPauseState(listener: PauseListener): void {
  pauseListeners.push(listener);
}

/** Sleep every live agent session on the endpoint. Fire-and-forget: the answer is
 *  the `pauseState` frame that follows, not a reply to this. Returns false when the
 *  endpoint cannot serve it, so a caller can say why nothing happened. */
export function pauseAllSessions(): boolean {
  if (!supportsGlobalPause()) return false;
  sendToNative({ type: "pauseAll" });
  return true;
}

/** Revive exactly the set the last pause recorded. Same fire-and-forget shape. */
export function resumeAllSessions(): boolean {
  if (!supportsGlobalPause()) return false;
  sendToNative({ type: "resumeAll" });
  return true;
}

/** Parse a `pauseState` frame into its id list, or null if it is not one. Lenient
 *  like the rest of this module: a malformed frame is dropped, not thrown. */
export function parsePauseState(msg: Record<string, unknown>): string[] | null {
  if (msg.type !== "pauseState") return null;
  if (!Array.isArray(msg.paused)) return null;
  return msg.paused.filter((id): id is string => typeof id === "string");
}

function emitPauseState(paused: string[]): void {
  pausedSessionIds = paused;
  for (const listener of pauseListeners) {
    try {
      listener(paused);
    } catch (e) {
      console.warn("oracle-mcp pause listener failed:", e instanceof Error ? e.message : e);
    }
  }
}

// ── Named control keys (juancode-uigs) ───────────────────────────────────────
// The client→server mirror of `ClientMessage.key` in WireProtocol.swift:
//
//   { type: "key", sessionId: string, keys: string[], seq?: number }
//
// `keys` are NAMES ("Escape", "C-c", "Up"), never bytes: the vocabulary and its
// resolution belong to the core, so a client cannot invent an escape sequence and the
// two cores cannot disagree about one. The resolved bytes reach the pty raw — a `key`
// is never bracketed-pasted, which is what `input` does and what made every remote
// keystroke arrive as literal text. An unknown name is answered with `error` and
// writes nothing. Gated by the `namedKeys` capability.
//
// The sending itself lives in oracle.ts (`sendKeys`), on a short-lived socket like the
// other one-shot writes — so it feature-detects on that socket's own handshake rather
// than on this module's cached capability list, and works while this one is between
// reconnects. The table of names is keys.ts.
//
// ── Working-tree changes, capability `changes` (juancode-52e8.14.5) ──────────
//
// Deliberately NOT mirrored in this module, and the reason is worth writing down so
// the next person does not "fix" it. The `changes` surface is split by transport:
//
//   * The READS are HTTP — `GET /api/sessions/:id/{diff,git,worktrees,file}` — and
//     their client is session-reads.ts, beside the transcript and screen reads it
//     already owns. Nothing about them belongs on this socket.
//   * The WRITES are frames — `sessionCommit`, `sessionPush`, `sessionRevert`,
//     `sessionCommitMessage`, each answered by one `changesResult` correlated on
//     `requestId`. The sidecar does not send them: the phone console has no Commit,
//     Push or Discard, and mirroring frames nothing sends would be a second copy of
//     the protocol to keep in step for no caller. The desktop relay translates the
//     phone's POSTs into them (`CoreProxyServer.gitWrite`), so the HTTP shape the
//     Swift core served is still what a remote client sees.
//
// If a Changes view is ever built on the phone, its writes go through the relay's
// POSTs, not through here.
//
// ── The GitHub surface (juancode-52e8.14.6) ──────────────────────────────────
// The GitHub data layer lives in the core, so the phone reads a PR list, a
// conversation, a merged timeline and a parsed failing-CI log the same way the desktop
// does: over the core's own HTTP routes, through the relay on :4280. Those are plain
// requests and are made where they are needed (oracle.ts, the phone console) rather
// than mirrored here — nothing about them is a stream.
//
// What DOES belong on the socket is the review surface, because a refresh is a whole
// model turn: held open as a request it would block for minutes. Two client frames
// stage and unstage an inline comment, one asks for the review, and the core answers
// with `review` and `diffComments`. Both answers are ALWAYS complete — a whole comment
// list, never a delta, because two surfaces stage against one session — so a listener
// replaces what it holds rather than patching it.
//
// Gated by the `github` capability: the Swift core advertises none of this and the
// frames would be `error` there.

/** One review finding, anchored to the file and line it concerns. */
export interface ReviewFinding {
  file: string;
  /** `old` or `new` — which side of the hunk the line is on. */
  side: string;
  /** Absent for a file-level finding with no single line. */
  line?: number;
  severity: "critical" | "high" | "medium" | "low" | "info";
  title: string;
  note: string;
}

/** One cached review pass. `error` is present when the pass could not run or its
 *  output could not be read — cached like any other result, because "the last pass
 *  failed, and this is why" is an answer and losing it looks like no review at all. */
export interface ReviewPass {
  status: "ok" | "empty" | "error";
  findings: ReviewFinding[];
  summary?: string;
  createdAt: number;
  error?: string;
}

/** One inline comment staged against a session's diff. */
export interface DiffComment {
  id: string;
  sessionId: string;
  file: string;
  side: string;
  line: number;
  endLine: number;
  body: string;
  createdAt: number;
  quote?: string;
  commitSha?: string;
  commitSubject?: string;
}

/** Whether the connected core has the GitHub data layer at all. */
export function supportsGithub(): boolean {
  return nativeCapabilities.includes("github");
}

type ReviewListener = (sessionId: string, pass: ReviewPass | null) => void;
type CommentsListener = (sessionId: string, comments: DiffComment[]) => void;
const reviewListeners = new Set<ReviewListener>();
const commentListeners = new Set<CommentsListener>();

/** Watch review passes. Fires on every `review` frame; `null` is a session nothing has
 *  reviewed, which is not the same as a pass that found nothing. */
export function onReview(listener: ReviewListener): () => void {
  reviewListeners.add(listener);
  return () => reviewListeners.delete(listener);
}

/** Watch staged diff comments. Always the whole list; replace wholesale. */
export function onDiffComments(listener: CommentsListener): () => void {
  commentListeners.add(listener);
  return () => commentListeners.delete(listener);
}

/** Ask for a session's review — the cached one, or a fresh pass with `refresh`. */
export function requestReview(sessionId: string, refresh = false): void {
  sendToNative({ type: "sessionReview", sessionId, refresh });
}

/** A `review` frame, or null if it is not one. `result` absent and `result: null` say
 *  the same thing, and both spellings reach here. */
function parseReview(
  msg: Record<string, unknown>,
): { sessionId: string; pass: ReviewPass | null } | null {
  if (msg.type !== "review" || typeof msg.sessionId !== "string") return null;
  const raw = msg.result;
  if (raw === undefined || raw === null) return { sessionId: msg.sessionId, pass: null };
  if (typeof raw !== "object") return null;
  const r = raw as Record<string, unknown>;
  const status = r.status;
  if (status !== "ok" && status !== "empty" && status !== "error") return null;
  return {
    sessionId: msg.sessionId,
    pass: {
      status,
      findings: Array.isArray(r.findings) ? (r.findings as ReviewFinding[]) : [],
      summary: typeof r.summary === "string" ? r.summary : undefined,
      createdAt: typeof r.createdAt === "number" ? r.createdAt : 0,
      error: typeof r.error === "string" ? r.error : undefined,
    },
  };
}

/** A `diffComments` frame, or null if it is not one. */
function parseDiffComments(
  msg: Record<string, unknown>,
): { sessionId: string; comments: DiffComment[] } | null {
  if (msg.type !== "diffComments" || typeof msg.sessionId !== "string") return null;
  if (!Array.isArray(msg.comments)) return null;
  return { sessionId: msg.sessionId, comments: msg.comments as DiffComment[] };
}

// ── Heavy command queue (juancode-52e8.14.3) ─────────────────────────────────
// The phone's view of the global `heavy` slot queue: memory-heavy commands (CI,
// integration tests) serialized across every agent session on the Mac. The CORE
// owns the shared registry and pushes the whole queue on every change, so this
// module never reads a directory — it mirrors the last `heavyQueue` frame, and the
// subscription is what tells the core somebody is looking.

/** One job in the queue. `child` and `started` are absent while a job waits. */
export interface HeavyJob {
  /** The wrapper's pid: the registry filename, and the id a cancel names. */
  pid: number;
  child?: number;
  /** Higher runs sooner; ties break on how long the job has been queued. */
  prio: number;
  /** Epoch seconds when it joined the queue. */
  since: number;
  started?: number;
  /** Slot index it holds, or 0 while waiting. */
  slot: number;
  cmd: string;
  cwd: string;
}

/** The whole queue: capacity, and the two lists already ordered by the core. */
export interface HeavyQueue {
  slots: number;
  workerCap: number;
  running: HeavyJob[];
  waiting: HeavyJob[];
}

/** The queue as the endpoint last sent it, or null before it has said. Distinct
 *  from an empty queue, which means nothing is running and nothing is waiting. */
let heavyQueueState: HeavyQueue | null = null;
/** Whether `heavyQueueSubscribe` has gone out on THIS socket. Per connection on the
 *  core's side, so a reconnect has to send it again. */
let heavySubscribed = false;

type HeavyListener = (queue: HeavyQueue) => void;
const heavyListeners: HeavyListener[] = [];

/** Whether the connected endpoint reads the slot registry. False before the
 *  handshake, so a caller fails closed rather than sending into the dark. */
export function supportsHeavyQueue(): boolean {
  return nativeCapabilities.includes("heavyQueue");
}

/** Ask the core to start pushing the queue. Idempotent per connection, and a no-op
 *  on an endpoint with no such frame. */
export function subscribeHeavyQueue(): boolean {
  if (!supportsHeavyQueue()) return false;
  if (heavySubscribed) return true;
  heavySubscribed = true;
  sendToNative({ type: "heavyQueueSubscribe" });
  return true;
}

/** The queue the endpoint last sent, or null before it has sent one. */
export function heavyQueue(): HeavyQueue | null {
  return heavyQueueState;
}

/** Watch the queue. Fires on every `heavyQueue` frame, which is always the complete
 *  queue — replace wholesale. Listener errors are isolated. */
export function onHeavyQueue(listener: HeavyListener): void {
  heavyListeners.push(listener);
}

/** Move a job in line. Fire-and-forget: the answer is the queue frame that follows.
 *  Higher priority runs sooner. */
export function heavySetPriority(pid: number, prio: number): boolean {
  if (!supportsHeavyQueue()) return false;
  sendToNative({ type: "heavySetPriority", pid, prio });
  return true;
}

/** How many heavy jobs may run at once. Raising it lets jobs already in line
 *  through, because the waiting wrappers re-read the capacity every poll. */
export function heavySetSlots(slots: number): boolean {
  if (!supportsHeavyQueue()) return false;
  sendToNative({ type: "heavySetSlots", slots });
  return true;
}

/** Stop a queued or running job. The core refuses a pid its own queue does not
 *  hold, so this can only reach a job in the list above. */
export function heavyCancel(pid: number): boolean {
  if (!supportsHeavyQueue()) return false;
  sendToNative({ type: "heavyCancel", pid });
  return true;
}

/** The priority that puts a job at the head of the line: one better than the best
 *  currently queued. The core's only mutation is a priority write, so this is what
 *  turns "run this next" into a number. */
export function heavyMoveToFrontPriority(queue: HeavyQueue): number {
  return Math.max(...queue.waiting.map((j) => j.prio), 0) + 1;
}

/** Parse a `heavyQueue` frame, or null if it is not one. Lenient like the rest of
 *  this module: a malformed frame is dropped, never thrown. */
export function parseHeavyQueue(msg: Record<string, unknown>): HeavyQueue | null {
  if (msg.type !== "heavyQueue") return null;
  if (typeof msg.slots !== "number") return null;
  return {
    slots: msg.slots,
    workerCap: typeof msg.workerCap === "number" ? msg.workerCap : 4,
    running: parseHeavyJobs(msg.running),
    waiting: parseHeavyJobs(msg.waiting),
  };
}

function parseHeavyJobs(raw: unknown): HeavyJob[] {
  if (!Array.isArray(raw)) return [];
  const jobs: HeavyJob[] = [];
  for (const entry of raw) {
    if (!entry || typeof entry !== "object") continue;
    const row = entry as Record<string, unknown>;
    if (typeof row.pid !== "number") continue;
    const job: HeavyJob = {
      pid: row.pid,
      prio: typeof row.prio === "number" ? row.prio : 0,
      since: typeof row.since === "number" ? row.since : 0,
      slot: typeof row.slot === "number" ? row.slot : 0,
      cmd: typeof row.cmd === "string" ? row.cmd : "",
      cwd: typeof row.cwd === "string" ? row.cwd : "",
    };
    if (typeof row.child === "number") job.child = row.child;
    if (typeof row.started === "number") job.started = row.started;
    jobs.push(job);
  }
  return jobs;
}

function emitHeavyQueue(queue: HeavyQueue): void {
  heavyQueueState = queue;
  for (const listener of heavyListeners) {
    try {
      listener(queue);
    } catch (e) {
      console.warn("oracle-mcp heavy listener failed:", e instanceof Error ? e.message : e);
    }
  }
}

// ── Chains (juancode-dbo.1) ───────────────────────────────────────────────────
// Named, cross-project groups of sessions (Oracles included), tracked PRs, beads
// issues and Linear tickets. The book is the CORE's: this mirrors it from the
// `chains` / `chain` / `chainRemoved` frames, and every write goes to the core and is
// answered by a `chainResult` correlated on its requestId. Every frame is whole — the
// book, one chain, or one removal — so applying them in arrival order converges on
// the core's book. Membership is read off the book, never off `SessionMeta`.

export type ChainState = "active" | "inactive";
/** `ref` is the id the kind already has: a session id, a tracked PR's key
 *  (`<cwd>#<number>`), a beads issue id, a Linear identifier, or a note id. */
export type ChainMemberKind = "session" | "tracked_pr" | "beads" | "linear" | "note";

const CHAIN_MEMBER_KINDS: readonly ChainMemberKind[] = [
  "session",
  "tracked_pr",
  "beads",
  "linear",
  "note",
];

export interface ChainMember {
  kind: ChainMemberKind;
  ref: string;
  /** The caller's snapshot, for kinds the core cannot look up (beads, Linear). */
  title?: string;
  url?: string;
  /** Epoch ms the item joined this chain. */
  addedAt: number;
  /** The loop role a dispatch gave it (orchestrator, planner, implementer, tester). */
  role?: string;
  /** The ticket id this session member works (e.g. p-1.2). */
  ticket?: string;
}

export interface Chain {
  /** UUID and display name; optional for older daemons. */
  id?: string;
  name?: string;
  /** Compatibility routing key. New named chains use their UUID. */
  slug: string;
  state: ChainState;
  createdAt: number;
  /** When it was last closed; null while active. */
  closedAt: number | null;
  /** In the order they joined. */
  members: ChainMember[];
  /** The slug of the chain this one nests under (a sub-orchestrator's chain). */
  parent?: string;
  /** The beads epic this chain drives, set by a Start-loop orchestrator dispatch. */
  epic?: string;
  /** The chain's brief and pin time (capability chainWorkspace); absent on old daemons. */
  brief?: string;
  pinnedAt?: number;
}

/** The answer to one chain write. `error` is a code (`chain-exists`,
 *  `chain-not-found`, `chain-member-not-found`, `chain-slug-invalid`, ...) present
 *  exactly when the write did not happen; this module adds `chain-unavailable`,
 *  `chain-timeout` and `chain-connection-lost` for writes the core never answered. */
export interface ChainResult {
  ok: boolean;
  op: string;
  slug?: string;
  error?: string;
}

/** The book as the endpoint last sent it, oldest first, or null before it has said. */
// ── Tracked PRs (read-only mirror for the assistant brief) ──────────────────
/** The fields of the core's `trackedPrs` entries the brief needs. */
export interface TrackedPrInfo {
  number: number;
  title: string;
  url: string;
  cwd: string;
  /** "watching" | "fixing" | "needs_decision" */
  state: string;
  /** "passing" | "failing" | "pending" | "none" */
  checks: string;
}
let trackedPrList: TrackedPrInfo[] | null = null;
let trackedPrsSubscribed = false;

/** The daemon's tracked-PR watch list, subscribing once per socket (on the handshake, or here if first); null until it has sent one. */
export function trackedPrs(): TrackedPrInfo[] | null {
  if (!trackedPrsSubscribed && nativeCapabilities.includes("trackedPrs")) {
    trackedPrsSubscribed = true;
    sendToNative({ type: "subscribeTrackedPrs" });
  }
  return trackedPrList;
}

export function parseTrackedPrs(msg: Record<string, unknown>): TrackedPrInfo[] | null {
  if (msg.type !== "trackedPrs" || !Array.isArray(msg.tracked)) return null;
  return msg.tracked.flatMap((t: Record<string, unknown>) =>
    typeof t?.number === "number" && typeof t.url === "string" && typeof t.title === "string"
      ? [
          {
            number: t.number,
            title: t.title,
            url: t.url,
            cwd: typeof t.cwd === "string" ? t.cwd : "",
            state: typeof t.state === "string" ? t.state : "watching",
            checks: typeof t.checks === "string" ? t.checks : "none",
          },
        ]
      : [],
  );
}

let chainBook: Chain[] | null = null;
/** Whether `subscribeChains` has gone out on THIS socket. */
let chainsSubscribed = false;

type ChainsListener = (chains: Chain[]) => void;
const chainsListeners: ChainsListener[] = [];

/** Writes waiting on their `chainResult`, keyed by requestId. */
const chainWrites = new Map<string, (result: ChainResult) => void>();
let nextChainRequest = 1;
const CHAIN_WRITE_TIMEOUT_MS = 10_000;
/** The `op` a `chainResult` names for each write, so a refusal this module makes
 *  itself reads like one the core made. */
const CHAIN_OPS: Record<string, string> = {
  createChain: "create",
  closeChain: "close",
  reopenChain: "reopen",
  deleteChain: "delete",
  setChainMember: "setMember",
  setChainEpic: "setEpic",
};

/** Whether the connected endpoint keeps chains. False before the handshake. */
export function supportsChains(): boolean {
  return nativeCapabilities.includes("chains");
}

/** Ask the core for the book and its changes. Idempotent per connection. */
export function subscribeChains(): boolean {
  if (!supportsChains()) return false;
  if (chainsSubscribed) return true;
  chainsSubscribed = true;
  sendToNative({ type: "subscribeChains", noteMembers: true });
  // The handoffs ride along: whoever reads a chain reads its handoffs (juancode-043.3).
  if (supportsHandoffs()) sendToNative({ type: "subscribeHandoffs" });
  return true;
}

/** The book the endpoint last sent, or null before it has sent one. */
export function chains(): Chain[] | null {
  return chainBook;
}

/** The chain an item is in, if any. */
export function chainOf(kind: ChainMemberKind, ref: string): Chain | null {
  return chainBook?.find((c) => c.members.some((m) => m.kind === kind && m.ref === ref)) ?? null;
}

/** The chain a session (agent or Oracle) is in, if any. */
export function chainForSession(sessionId: string): Chain | null {
  return chainOf("session", sessionId);
}

/** Watch the book. Fires with the whole book after every chain frame. */
export function onChains(listener: ChainsListener): void {
  chainsListeners.push(listener);
}

export function createChain(slug: string, name?: string): Promise<ChainResult> {
  return chainWrite({ type: "createChain", slug, ...(name === undefined ? {} : { name }) });
}

export function closeChain(slug: string): Promise<ChainResult> {
  return chainWrite({ type: "closeChain", slug });
}

export function reopenChain(slug: string): Promise<ChainResult> {
  return chainWrite({ type: "reopenChain", slug });
}

export function deleteChain(slug: string): Promise<ChainResult> {
  return chainWrite({ type: "deleteChain", slug });
}

/** Put an item in chain `slug` (moving it out of any other), or untag it when
 *  `slug` is omitted. */
export function setChainMember(member: {
  kind: ChainMemberKind;
  ref: string;
  slug?: string;
  title?: string;
  url?: string;
  ticket?: string;
}): Promise<ChainResult> {
  return chainWrite({ type: "setChainMember", ...member });
}

/** Link the epic orchestrator `sessionId` created to its own chain (juancode-hd99.8). */
export function setChainEpic(sessionId: string, epic: string): Promise<ChainResult> {
  if (!nativeCapabilities.includes("chainEpicSet")) {
    return Promise.resolve({ ok: false, op: "setEpic", error: "chain-unavailable" });
  }
  return chainWrite({ type: "setChainEpic", sessionId, epic });
}

/** One write, correlated. Silence is a failure, never a success. */
function chainWrite(frame: Record<string, unknown>): Promise<ChainResult> {
  const op = CHAIN_OPS[String(frame.type)] ?? String(frame.type);
  if (!supportsChains() || ws?.readyState !== WebSocket.OPEN) {
    return Promise.resolve({ ok: false, op, error: "chain-unavailable" });
  }
  const requestId = `chain-${nextChainRequest++}`;
  return new Promise((resolve) => {
    const timer = setTimeout(() => {
      chainWrites.delete(requestId);
      resolve({ ok: false, op, error: "chain-timeout" });
    }, CHAIN_WRITE_TIMEOUT_MS);
    chainWrites.set(requestId, (result) => {
      clearTimeout(timer);
      resolve(result);
    });
    sendToNative({ ...frame, requestId });
  });
}

// ── Notes (capability `notes`, juancode-29s.2) ───────────────────────────────────
// The daemon's standalone note store: global records with a revision. NOT a chain's
// notes log (chain-notes.ts), which is a file this sidecar keeps. Mirrors the note
// frames in JuancodeWire/WireProtocol.swift. Requests only: nothing here watches the
// `notes` / `note` stream, so it is not subscribed to.

export type NoteState = "active" | "archived" | "trashed";

/** The mutable fields, all of them: an update replaces every one, null clearing it. */
export interface NoteFields {
  title: string;
  body: string;
  /** YYYY-MM-DD. */
  targetDate: string | null;
  projectCwd: string | null;
  beadsIssueId: string | null;
  chainId: string | null;
  state: NoteState;
}

export interface Note extends NoteFields {
  id: string;
  createdAt: number;
  updatedAt: number;
  revision: number;
}

export interface NoteSearch {
  query?: string;
  state?: NoteState | "all";
  chainId?: string;
  targetDateFrom?: string;
  targetDateTo?: string;
  limit?: number;
  offset?: number;
}

/** The answer to one note request. `error` is the core's code (`note-not-found`,
 *  `note-conflict` with `currentNote`, `note-invalid` with `field`,
 *  `note-chain-not-found`, `note-store-failed`, `notes-unavailable`), or this module's
 *  `note-timeout` / `note-connection-lost` for a request the core never answered. */
export interface NoteResult {
  ok: boolean;
  note?: Note;
  notes?: Note[];
  total?: number;
  error?: string;
  field?: string;
  currentNote?: Note;
}

const noteRequests = new Map<string, (result: NoteResult) => void>();
let nextNoteRequest = 1;
const NOTE_REQUEST_TIMEOUT_MS = 10_000;

export function getNote(id: string): Promise<NoteResult> {
  return noteRequest({ type: "getNote", id });
}

export function searchNotes(search: NoteSearch): Promise<NoteResult> {
  return noteRequest({ type: "searchNotes", ...search });
}

export function createNote(fields: Omit<NoteFields, "state">): Promise<NoteResult> {
  return noteRequest({ type: "createNote", ...fields });
}

/** Replace every mutable field of note `id`, if `revision` is still its current one. */
export function updateNote(id: string, revision: number, fields: NoteFields): Promise<NoteResult> {
  return noteRequest({ type: "updateNote", id, revision, ...fields });
}

/** One request, correlated. Silence is a failure, never a success. */
function noteRequest(frame: Record<string, unknown>): Promise<NoteResult> {
  if (!nativeCapabilities.includes("notes") || ws?.readyState !== WebSocket.OPEN) {
    return Promise.resolve({ ok: false, error: "notes-unavailable" });
  }
  const requestId = `note-${nextNoteRequest++}`;
  return new Promise((resolve) => {
    const timer = setTimeout(() => {
      noteRequests.delete(requestId);
      resolve({ ok: false, error: "note-timeout" });
    }, NOTE_REQUEST_TIMEOUT_MS);
    noteRequests.set(requestId, (result) => {
      clearTimeout(timer);
      resolve(result);
    });
    sendToNative({ ...frame, requestId });
  });
}

/** One note off the wire, or null when it lacks what an update must send back. */
export function parseNote(raw: unknown): Note | null {
  if (!raw || typeof raw !== "object") return null;
  const row = raw as Record<string, unknown>;
  const { id, title, body, state, revision } = row;
  if (typeof id !== "string" || typeof title !== "string" || typeof body !== "string") return null;
  if (typeof revision !== "number") return null;
  if (state !== "active" && state !== "archived" && state !== "trashed") return null;
  const text = (value: unknown) => (typeof value === "string" ? value : null);
  return {
    id,
    title,
    body,
    targetDate: text(row.targetDate),
    projectCwd: text(row.projectCwd),
    beadsIssueId: text(row.beadsIssueId),
    chainId: text(row.chainId),
    state,
    createdAt: typeof row.createdAt === "number" ? row.createdAt : 0,
    updatedAt: typeof row.updatedAt === "number" ? row.updatedAt : 0,
    revision,
  };
}

function settleNoteRequest(msg: Record<string, unknown>): void {
  if (typeof msg.requestId !== "string") return;
  const settle = noteRequests.get(msg.requestId);
  if (!settle) return;
  noteRequests.delete(msg.requestId);
  const result: NoteResult = { ok: msg.ok === true };
  const note = parseNote(msg.note);
  const currentNote = parseNote(msg.currentNote);
  if (note) result.note = note;
  if (currentNote) result.currentNote = currentNote;
  if (Array.isArray(msg.notes)) {
    result.notes = msg.notes.map(parseNote).filter((n): n is Note => n !== null);
  }
  if (typeof msg.total === "number") result.total = msg.total;
  if (typeof msg.error === "string") result.error = msg.error;
  if (typeof msg.field === "string") result.field = msg.field;
  settle(result);
}

// ── Chain handoffs + sleeping one session (juancode-u5q) ─────────────────────────
// A handoff is the daemon's record of responsibility passing from one owner to another
// inside a chain (`createHandoff`, capability `chainHandoffs`), answered by a
// `handoffResult` correlated on its requestId. `sleepSession` (capability
// `sessionSleep`) has no reply: its effect is the `sessionMeta` with `dormant: true`.

export type HandoffOwner = { kind: "human" } | { kind: "session"; sessionId: string };

/** A handoff as the session handoff writes it; the daemon stamps the rest. */
export interface HandoffInput {
  id: string;
  chainSlug: string;
  source: HandoffOwner;
  target: HandoffOwner;
  beadsIssue?: string;
  summary: string;
}

/** The answer to one handoff write. `error` is the daemon's code
 *  (`handoff-invalid`, `chain-not-found`, `handoff-session-not-found`, ...), or this
 *  module's `handoff-unavailable` / `handoff-timeout` / `handoff-connection-lost`. */
export interface HandoffResult {
  ok: boolean;
  op: string;
  id?: string;
  error?: string;
}

const handoffWrites = new Map<string, (result: HandoffResult) => void>();
let nextHandoffRequest = 1;

export function supportsHandoffs(): boolean {
  return nativeCapabilities.includes("chainHandoffs");
}

export function supportsSessionSleep(): boolean {
  return nativeCapabilities.includes("sessionSleep");
}

/** Record a handoff. Silence is a failure, never a success. */
export function createHandoff(handoff: HandoffInput): Promise<HandoffResult> {
  return writeHandoff("create", { type: "createHandoff", handoff });
}

/** Acknowledge a handoff: its target says it took responsibility. Idempotent in the
 *  daemon; refused (`handoff-closed`) once closed. */
export function acknowledgeHandoff(handoffId: string): Promise<HandoffResult> {
  return writeHandoff("acknowledge", { type: "acknowledgeHandoff", handoffId });
}

/** Close a handoff with `reason`. Closing a question to the human (chain_ask) with the
 *  answer as reason is answering it: the daemon queues the answer to the asker, once. */
export function closeHandoff(handoffId: string, reason: string): Promise<HandoffResult> {
  return writeHandoff("close", { type: "closeHandoff", handoffId, closureReason: reason });
}

/** Record transport delivery for a handoff (`delivery = "sent"`). Idempotent in the daemon. */
export function markHandoffDelivered(handoffId: string): Promise<HandoffResult> {
  return writeHandoff("markDelivered", { type: "markHandoffDelivered", handoffId });
}

function writeHandoff(op: string, frame: Record<string, unknown>): Promise<HandoffResult> {
  if (!supportsHandoffs() || ws?.readyState !== WebSocket.OPEN) {
    return Promise.resolve({ ok: false, op, error: "handoff-unavailable" });
  }
  const requestId = `handoff-${nextHandoffRequest++}`;
  return new Promise((resolve) => {
    const timer = setTimeout(() => {
      handoffWrites.delete(requestId);
      resolve({ ok: false, op, error: "handoff-timeout" });
    }, CHAIN_WRITE_TIMEOUT_MS);
    handoffWrites.set(requestId, (result) => {
      clearTimeout(timer);
      resolve(result);
    });
    sendToNative({ ...frame, requestId });
  });
}

/** Put one session to sleep: its pty ends, its row stays, dormant and resumable.
 *  False when the endpoint cannot, so the caller can say so instead of claiming it. */
export function sleepSession(sessionId: string): boolean {
  if (!supportsSessionSleep() || ws?.readyState !== WebSocket.OPEN) return false;
  sendToNative({ type: "sleepSession", sessionId });
  return true;
}

/** Make `parentSessionId` the session waiting on `sessionId`, so the sidebar nests
 *  it there (juancode-1fgy). The daemon refuses an unknown parent or a loop; an
 *  older one ignores the field. */
export function setSessionParent(sessionId: string, parentSessionId: string): void {
  if (sessionId !== parentSessionId) sendToNative({ type: "setMeta", sessionId, parentSessionId });
}

function settleHandoffWrite(msg: Record<string, unknown>): void {
  if (typeof msg.requestId !== "string") return;
  const settle = handoffWrites.get(msg.requestId);
  if (!settle) return;
  handoffWrites.delete(msg.requestId);
  const result: HandoffResult = {
    ok: msg.ok === true,
    op: typeof msg.op === "string" ? msg.op : "",
  };
  if (typeof msg.id === "string") result.id = msg.id;
  if (typeof msg.error === "string") result.error = msg.error;
  settle(result);
}

/** A handoff record as the daemon sends it in its `handoffs` / `handoff` frames. */
export interface Handoff {
  id: string;
  chainSlug: string;
  source: HandoffOwner;
  target: HandoffOwner;
  beadsIssue?: string;
  summary: string;
  createdAt: number;
  updatedAt: number;
  /** Newest transcript record, ms since epoch; absent from an older daemon. */
  lastActivityAt?: number;
  state: "pending" | "acknowledged" | "closed";
  closureReason?: string;
  evidenceRef?: string;
  delivery?: "not_sent" | "submitting" | "sent";
}

/** The handoff history as the endpoint last sent it, or null before it has (or on a
 *  daemon without `chainHandoffs`). Subscribed together with the chains. */
let handoffBook: Handoff[] | null = null;

/** The handoff history the endpoint last sent, or null before it has sent one. */
export function handoffs(): Handoff[] | null {
  return handoffBook;
}

type HandoffsListener = (book: Handoff[]) => void;
const handoffsListeners: HandoffsListener[] = [];

/** Called with the whole book after every handoff frame. Handoffs only arrive while
 *  something watches the chains (chains.ts watchChains). */
export function onHandoffs(listener: HandoffsListener): () => void {
  handoffsListeners.push(listener);
  return () => {
    const at = handoffsListeners.indexOf(listener);
    if (at >= 0) handoffsListeners.splice(at, 1);
  };
}

function parseOwner(raw: unknown): HandoffOwner | null {
  if (!raw || typeof raw !== "object") return null;
  const o = raw as Record<string, unknown>;
  if (o.kind === "human") return { kind: "human" };
  if (o.kind === "session" && typeof o.sessionId === "string") {
    return { kind: "session", sessionId: o.sessionId };
  }
  return null;
}

function parseHandoff(raw: unknown): Handoff | null {
  if (!raw || typeof raw !== "object") return null;
  const r = raw as Record<string, unknown>;
  const source = parseOwner(r.source);
  const target = parseOwner(r.target);
  if (typeof r.id !== "string" || typeof r.chainSlug !== "string" || !source || !target) {
    return null;
  }
  const state = r.state === "acknowledged" || r.state === "closed" ? r.state : "pending";
  return {
    id: r.id,
    chainSlug: r.chainSlug,
    source,
    target,
    summary: typeof r.summary === "string" ? r.summary : "",
    createdAt: typeof r.createdAt === "number" ? r.createdAt : 0,
    updatedAt: typeof r.updatedAt === "number" ? r.updatedAt : 0,
    lastActivityAt: typeof r.lastActivityAt === "number" ? r.lastActivityAt : undefined,
    state,
    ...(typeof r.beadsIssue === "string" ? { beadsIssue: r.beadsIssue } : {}),
    ...(typeof r.closureReason === "string" ? { closureReason: r.closureReason } : {}),
    ...(typeof r.evidenceRef === "string" ? { evidenceRef: r.evidenceRef } : {}),
    delivery:
      r.delivery === "sent" ? "sent" : r.delivery === "submitting" ? "submitting" : "not_sent",
  };
}

/** Apply one `handoffs` (whole history) or `handoff` (one record) frame. Pure; null
 *  when the frame is neither. Every frame is whole, so re-applying one is a no-op. */
export function applyHandoffFrame(
  book: Handoff[] | null,
  msg: Record<string, unknown>,
): Handoff[] | null {
  if (msg.type === "handoffs") {
    if (!Array.isArray(msg.handoffs)) return null;
    return msg.handoffs.map(parseHandoff).filter((h): h is Handoff => h !== null);
  }
  if (msg.type === "handoff") {
    const h = parseHandoff(msg.handoff);
    if (!h) return null;
    const next = [...(book ?? [])];
    const at = next.findIndex((x) => x.id === h.id);
    if (at >= 0) next[at] = h;
    else next.push(h);
    return next;
  }
  return null;
}

function parseChainMember(raw: unknown): ChainMember | null {
  if (!raw || typeof raw !== "object") return null;
  const row = raw as Record<string, unknown>;
  const kind = CHAIN_MEMBER_KINDS.find((k) => k === row.kind);
  if (!kind || typeof row.ref !== "string") return null;
  const member: ChainMember = {
    kind,
    ref: row.ref,
    addedAt: typeof row.addedAt === "number" ? row.addedAt : 0,
  };
  if (typeof row.title === "string") member.title = row.title;
  if (typeof row.url === "string") member.url = row.url;
  if (typeof row.role === "string") member.role = row.role;
  if (typeof row.ticket === "string") member.ticket = row.ticket;
  return member;
}

/** One chain off the wire, or null when it has no slug. Lenient: a member of a kind
 *  this build does not know is dropped rather than failing the chain. */
export function parseChain(raw: unknown): Chain | null {
  if (!raw || typeof raw !== "object") return null;
  const row = raw as Record<string, unknown>;
  if (typeof row.slug !== "string") return null;
  const chain: Chain = {
    slug: row.slug,
    state: row.state === "inactive" ? "inactive" : "active",
    createdAt: typeof row.createdAt === "number" ? row.createdAt : 0,
    closedAt: typeof row.closedAt === "number" ? row.closedAt : null,
    members: Array.isArray(row.members)
      ? row.members.map(parseChainMember).filter((m): m is ChainMember => m !== null)
      : [],
  };
  if (typeof row.parent === "string") chain.parent = row.parent;
  if (typeof row.epic === "string") chain.epic = row.epic;
  if (typeof row.name === "string") chain.name = row.name;
  if (typeof row.brief === "string") chain.brief = row.brief;
  if (typeof row.pinnedAt === "number") chain.pinnedAt = row.pinnedAt;
  return chain;
}

/** Apply one `chains` / `chain` / `chainRemoved` frame to a book, returning the new
 *  book, or null when the frame is not one of those. Pure, so the convergence rule
 *  can be tested without a socket. */
export function applyChainFrame(
  book: Chain[] | null,
  msg: Record<string, unknown>,
): Chain[] | null {
  if (msg.type === "chains") {
    if (!Array.isArray(msg.chains)) return null;
    return msg.chains.map(parseChain).filter((c): c is Chain => c !== null);
  }
  if (msg.type === "chain") {
    const chain = parseChain(msg.chain);
    if (!chain) return null;
    const next = [...(book ?? [])];
    const at = next.findIndex((c) => c.slug === chain.slug);
    if (at >= 0) next[at] = chain;
    else next.push(chain);
    return next;
  }
  if (msg.type === "chainRemoved") {
    if (typeof msg.slug !== "string") return null;
    return (book ?? []).filter((c) => c.slug !== msg.slug);
  }
  return null;
}

function emitChains(book: Chain[]): void {
  chainBook = book;
  for (const listener of chainsListeners) {
    try {
      listener(book);
    } catch (e) {
      console.warn("oracle-mcp chains listener failed:", e instanceof Error ? e.message : e);
    }
  }
}

function settleChainWrite(msg: Record<string, unknown>): void {
  if (typeof msg.requestId !== "string") return;
  const settle = chainWrites.get(msg.requestId);
  if (!settle) return;
  chainWrites.delete(msg.requestId);
  const result: ChainResult = { ok: msg.ok === true, op: typeof msg.op === "string" ? msg.op : "" };
  if (typeof msg.slug === "string") result.slug = msg.slug;
  if (typeof msg.error === "string") result.error = msg.error;
  settle(result);
}

let reaperProtected: string[] = [];
/** Replace this client's set of sessions the core's idle reaper must not sleep. The
 *  core drops it with the connection, so a reconnect sends it again. */
export function protectFromReaper(ids: string[]): void {
  reaperProtected = ids;
  sendToNative({ type: "setReaperProtectedIds", sessionIds: ids });
}

/** Whether the socket to the app's relay is open, i.e. the app is running and connected. */
export function nativeConnected(): boolean {
  return ws?.readyState === WebSocket.OPEN;
}

function sendToNative(msg: Record<string, unknown>): void {
  if (ws?.readyState === WebSocket.OPEN) {
    try {
      ws.send(JSON.stringify(msg));
    } catch {
      // Reconnect re-subscribes; a failed send is recovered there.
    }
  }
}

// ── WS client: native backend → subscribers ──────────────────────────────────

let ws: WebSocket | null = null;
let reconnectMs = 1000;
const MAX_RECONNECT_MS = 30_000;
let stopped = false;

/** Open (and keep open, with backoff) a client WS to the native server and fan
 *  out session activity to subscribers. Safe to call once at startup. */
export function startActivityListener(): void {
  stopped = false;
  connect();
}

export function stopActivityListener(): void {
  stopped = true;
  attention.reset();
  ws?.close();
  ws = null;
}

function connect(): void {
  if (stopped) return;
  const sock = new WebSocket(nativeWsUrl());
  ws = sock;

  sock.on("open", () => {
    for (const listener of connectionListeners) {
      try {
        listener();
      } catch (e) {
        console.warn("connection listener failed:", e);
      }
    }
    // Re-assert screen subscriptions: the server replies to each with a fresh
    // full snapshot, so viewers render the correct screen after a reconnect.
    for (const sessionId of screenListeners.keys()) {
      sendToNative({ type: "subscribeScreen", sessionId });
    }
    // And the heavy queue, for the same reason: the watch is per connection on the
    // core's side, so a reconnect has to ask again or the queue silently stops
    // updating. Only when something is actually watching.
    if (heavyListeners.length > 0) subscribeHeavyQueue();
    // The chain subscription is NOT re-sent here: the handshake that says whether
    // this endpoint keeps chains has not arrived yet. `serverInfo` re-sends it.
  });

  sock.on("message", (data) => {
    handleMessage(data.toString());
  });

  sock.on("close", () => {
    if (ws === sock) ws = null;
    // Fail closed until the next handshake: an endpoint that went away is not one
    // whose capabilities or paused set we still know.
    attention.reset();
    nativeCapabilities = [];
    pausedSessionIds = null;
    // Dropped rather than kept: jobs have started and finished while this socket was
    // down, and a stale queue is worse than none — it is what a reorder would be
    // computed against.
    heavyQueueState = null;
    heavySubscribed = false;
    // Same for the chains: another surface may have tagged, moved or deleted while
    // this socket was down. And a write whose answer was riding this socket is not
    // coming — unconfirmed is not done.
    chainBook = null;
    chainsSubscribed = false;
    trackedPrList = null;
    trackedPrsSubscribed = false;
    handoffBook = null;
    for (const settle of chainWrites.values()) {
      settle({ ok: false, op: "", error: "chain-connection-lost" });
    }
    for (const settle of handoffWrites.values()) {
      settle({ ok: false, op: "create", error: "handoff-connection-lost" });
    }
    for (const settle of noteRequests.values()) {
      settle({ ok: false, error: "note-connection-lost" });
    }
    noteRequests.clear();
    handoffWrites.clear();
    chainWrites.clear();
    scheduleReconnect();
  });

  sock.on("error", () => {
    // 'close' fires after 'error'; let scheduleReconnect run there.
    sock.close();
  });
}

function scheduleReconnect(): void {
  if (stopped) return;
  const delay = reconnectMs;
  reconnectMs = Math.min(reconnectMs * 2, MAX_RECONNECT_MS);
  setTimeout(connect, delay);
}

function handleMessage(raw: string): void {
  let msg: Record<string, unknown>;
  try {
    msg = JSON.parse(raw);
  } catch {
    return;
  }
  attention.handle(msg);
  if (msg.type === "serverInfo") {
    // Reset backoff on the handshake, not on "open": the relay accepts the socket
    // before it reaches the daemon, so a dead daemon still "opens" every attempt.
    reconnectMs = 1000;
    nativeCapabilities = Array.isArray(msg.capabilities)
      ? msg.capabilities.filter((c): c is string => typeof c === "string")
      : [];
    // Re-subscribe to the chains after a reconnect, once the handshake says the
    // endpoint has them, and only when something is watching.
    if (chainsListeners.length > 0) subscribeChains();
    if (reaperProtected.length > 0)
      sendToNative({ type: "setReaperProtectedIds", sessionIds: reaperProtected });
    // Subscribe now, not on the first GitHub poll, so that poll already has the list.
    trackedPrs();
    return;
  }
  if (msg.type === "chainResult") {
    settleChainWrite(msg);
    return;
  }
  if (msg.type === "noteResult") {
    settleNoteRequest(msg);
    return;
  }
  if (msg.type === "handoffResult") {
    settleHandoffWrite(msg);
    return;
  }
  if (msg.type === "handoffs" || msg.type === "handoff") {
    const book = applyHandoffFrame(handoffBook, msg);
    if (!book) return;
    handoffBook = book;
    for (const listener of handoffsListeners) {
      try {
        listener(book);
      } catch (e) {
        console.warn("oracle-mcp handoffs listener failed:", e instanceof Error ? e.message : e);
      }
    }
    return;
  }
  if (msg.type === "trackedPrs") {
    trackedPrList = parseTrackedPrs(msg);
    return;
  }
  if (msg.type === "chains" || msg.type === "chain" || msg.type === "chainRemoved") {
    const book = applyChainFrame(chainBook, msg);
    if (book) emitChains(book);
    return;
  }
  if (msg.type === "pauseState") {
    const paused = parsePauseState(msg);
    if (paused) emitPauseState(paused);
    return;
  }
  if (msg.type === "heavyQueue") {
    const queue = parseHeavyQueue(msg);
    if (queue) emitHeavyQueue(queue);
    return;
  }
  if (msg.type === "review") {
    const ev = parseReview(msg);
    if (ev) for (const l of reviewListeners) l(ev.sessionId, ev.pass);
    return;
  }
  if (msg.type === "diffComments") {
    const ev = parseDiffComments(msg);
    if (ev) for (const l of commentListeners) l(ev.sessionId, ev.comments);
    return;
  }
  if (msg.type === "screen") {
    const frame = parseScreenFrame(msg);
    if (frame) emitScreenFrame(frame);
    return;
  }
  if (msg.type === "stuck") {
    const ev = parseStuckEvent(msg);
    if (ev) emitStuckEvent(ev);
    return;
  }
  if (msg.type === "exit" && typeof msg.sessionId === "string") {
    emitExit(msg.sessionId);
    return;
  }
  if (msg.type === "sessionDeleted" && typeof msg.sessionId === "string") {
    for (const l of deletedListeners) l(msg.sessionId);
    return;
  }
  if (msg.type === "sessionMeta") {
    const meta = msg.session as Record<string, unknown> | undefined;
    if (meta && typeof meta.id === "string" && meta.status === "exited") {
      emitExit(meta.id, typeof meta.dispatchId === "string" ? meta.dispatchId : undefined);
    }
    const sample = parseUsageSample(msg);
    if (sample) emitUsageSample(sample);
    return;
  }
  if (msg.type !== "activity") return;
  const state = typeof msg.state === "string" ? msg.state : "";
  const sessionId = typeof msg.sessionId === "string" ? msg.sessionId : "";
  if (sessionId && (state === "busy" || state === "idle" || state === "waiting_input")) {
    const ev: SessionActivityEvent = { sessionId, state, notify: msg.notify === true };
    const changes = parseChanges(msg.changes);
    if (changes) ev.changes = changes;
    if (typeof msg.dispatchId === "string" && msg.dispatchId) ev.dispatchId = msg.dispatchId;
    emitSessionEvent(ev);
  }
}

/** Parse the optional `changes` rollup off an activity broadcast; lenient like
 *  the rest of this module — a malformed rollup is dropped, never thrown. */
function parseChanges(raw: unknown): SessionChanges | null {
  if (!raw || typeof raw !== "object") return null;
  const { files, additions, deletions } = raw as Record<string, unknown>;
  if (typeof files !== "number" || typeof additions !== "number" || typeof deletions !== "number") {
    return null;
  }
  return { files, additions, deletions };
}

// Additive create contract in WireProtocol.swift. Older daemons must be rejected
// before sending an explicit choice; they would otherwise ignore it.
export interface WorkspaceCheckoutCreate {
  type: "create";
  cwd: string;
  workspaceCheckout?: WorkspaceCheckout;
}
