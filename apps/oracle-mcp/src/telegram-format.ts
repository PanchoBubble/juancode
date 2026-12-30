// Pure parsing/formatting helpers for the Telegram session control surface
// (juancode-2l4). No I/O here — everything is unit-testable data-in/data-out:
// parse the native /api/sessions payload, order + render session lists, classify
// activity events into notification-worthy kinds, and resolve the user's
// "/observe 2"-style selectors.

import type { DispatchResultRecord } from "./dispatch-results.ts";
import type { SessionChanges } from "./native-events.ts";

/** The slice of the native server's SessionMeta the Telegram surface needs. */
export interface SessionSummary {
  id: string;
  provider: string;
  cwd: string;
  pinnedModel?: string;
  dispatchId?: string;
  parentSessionId?: string;
  /** The session this one replaced in a context handoff. */
  successorOf?: string;
  originalProject?: string;
  title: string;
  status: string; // "running" | "exited"
  archived: boolean;
  updatedAt: number;
  createdAt?: number;
  /** The CLI's own session id (Claude Code's `CLAUDE_CODE_SESSION_ID`), when known. */
  cliSessionId?: string;
  /** Put to sleep (resumable); present only when true. */
  dormant?: boolean;
  /** Tokens the session has spent so far, when its transcript reported usage. */
  totalTokens?: number;
}

/** Live activity as broadcast on the native WS (`activity` messages). */
export type LiveActivity = "busy" | "idle" | "waiting_input";

/** A state transition worth telling an observer about. `needs_input` and
 *  `finished` come from the server's de-spammed `notify` flag on activity
 *  transitions; process exit isn't passively observable from the native WS. */
export type NotifyKind = "needs_input" | "finished";

/** Parse the untyped /api/sessions payload into summaries, dropping malformed rows. */
export function parseSessionList(raw: unknown): SessionSummary[] {
  const list = Array.isArray(raw) ? raw : ((raw as { sessions?: unknown[] })?.sessions ?? []);
  if (!Array.isArray(list)) return [];
  const out: SessionSummary[] = [];
  for (const item of list) {
    if (!item || typeof item !== "object") continue;
    const r = item as Record<string, unknown>;
    if (typeof r.id !== "string" || !r.id) continue;
    out.push({
      id: r.id,
      provider: typeof r.provider === "string" ? r.provider : "?",
      cwd: typeof r.cwd === "string" ? r.cwd : "",
      ...(typeof r.dispatchId === "string" ? { dispatchId: r.dispatchId } : {}),
      ...(typeof r.parentSessionId === "string" && r.parentSessionId
        ? { parentSessionId: r.parentSessionId }
        : {}),
      ...(typeof r.pinnedModel === "string" ? { pinnedModel: r.pinnedModel } : {}),
      ...(typeof r.successorOf === "string" && r.successorOf
        ? { successorOf: r.successorOf }
        : {}),
      title: typeof r.title === "string" && r.title.trim() ? r.title.trim() : r.id.slice(0, 8),
      status: typeof r.status === "string" ? r.status : "unknown",
      archived: r.archived === true,
      updatedAt: typeof r.updatedAt === "number" ? r.updatedAt : 0,
      ...(typeof r.createdAt === "number" ? { createdAt: r.createdAt } : {}),
      ...(typeof r.cliSessionId === "string" && r.cliSessionId
        ? { cliSessionId: r.cliSessionId }
        : {}),
      ...(r.dormant === true ? { dormant: true } : {}),
      ...(typeof (r.usage as { totalTokens?: unknown } | null)?.totalTokens === "number"
        ? { totalTokens: (r.usage as { totalTokens: number }).totalTokens }
        : {}),
    });
  }
  return out;
}

/** The session `raw` names: an exact id, else a unique id prefix. A prefix that
 *  matches several is an error; one that matches none is returned as written, so the
 *  core gives its own answer for an id this list does not have. */
export function resolveSessionRef(sessions: SessionSummary[], raw: string): string {
  if (sessions.some((s) => s.id === raw)) return raw;
  const prefixed = sessions.filter((s) => s.id.startsWith(raw));
  if (prefixed.length === 1) return prefixed[0]!.id;
  if (prefixed.length > 1) {
    throw new Error(`"${raw}" matches ${prefixed.length} sessions; give more of the id.`);
  }
  return raw;
}

/** Display order: non-archived only, running before exited, most recent first. */
export function orderSessions(list: SessionSummary[]): SessionSummary[] {
  return list
    .filter((s) => !s.archived)
    .sort((a, b) => {
      const aRun = a.status === "running" ? 0 : 1;
      const bRun = b.status === "running" ? 0 : 1;
      return aRun !== bRun ? aRun - bRun : b.updatedAt - a.updatedAt;
    });
}

/** Last path segment of the session's cwd — the human "project" name. */
export function projectName(cwd: string): string {
  const seg = cwd.replace(/\/+$/, "").split("/").pop();
  return seg || cwd || "?";
}

/** One-glyph state indicator: live activity wins over the persisted status. */
export function stateIcon(status: string, activity: LiveActivity | undefined): string {
  if (status === "exited") return "⚫";
  switch (activity) {
    case "busy":
      return "🔵";
    case "waiting_input":
      return "🟡";
    case "idle":
      return "🟢";
    default:
      return status === "running" ? "⚪" : "⚫";
  }
}

/** Human state label matching {@link stateIcon}. */
export function stateLabel(status: string, activity: LiveActivity | undefined): string {
  if (status === "exited") return "exited";
  switch (activity) {
    case "busy":
      return "working";
    case "waiting_input":
      return "waiting for input";
    case "idle":
      return "idle";
    default:
      return status === "running" ? "running" : status;
  }
}

/** One numbered session line for /sessions and /status. */
export function formatSessionLine(
  index: number,
  s: SessionSummary,
  activity: LiveActivity | undefined,
  observed: boolean,
): string {
  const eye = observed ? " 👁" : "";
  return (
    `${index}. ${stateIcon(s.status, activity)} ${s.title}${eye}\n` +
    `    ${projectName(s.cwd)} · ${s.provider} · ${stateLabel(s.status, activity)}`
  );
}

/** Classify an activity broadcast into a notification kind, or null when it isn't
 *  alert-worthy. Leans entirely on the server's notificationGate: only transitions
 *  it flagged `notify` can alert, so Telegram inherits the existing de-spam. */
export function classifyActivity(state: LiveActivity, notify: boolean): NotifyKind | null {
  if (!notify) return null;
  if (state === "waiting_input") return "needs_input";
  if (state === "idle") return "finished";
  return null;
}

export function notifyIcon(kind: NotifyKind): string {
  return kind === "needs_input" ? "🟡" : "✅";
}

export function notifyText(kind: NotifyKind): string {
  return kind === "needs_input" ? "needs your input" : "finished its turn";
}

/** The finish ping's change badge: "3 files changed (+120/−44)", real minus sign
 *  like the desktop badge. Null when there's no rollup or nothing changed. */
export function changesText(changes: SessionChanges | undefined): string | null {
  if (!changes || changes.files <= 0) return null;
  const files = `${changes.files} file${changes.files === 1 ? "" : "s"} changed`;
  return `${files} (+${changes.additions}/−${changes.deletions})`;
}

/**
 * Resolve a user-typed session selector: a 1-based index into the last list the
 * bot printed for this chat (falling back to the freshly ordered list), or an id /
 * unique id-prefix. Returns the session id, or null when nothing (or more than
 * one thing) matches.
 */
export function resolveSelector(
  selector: string,
  ordered: SessionSummary[],
  lastList: string[] | undefined,
): string | null {
  const sel = selector.trim();
  if (!sel) return null;
  if (/^\d+$/.test(sel)) {
    const n = Number(sel);
    const ids = lastList && lastList.length > 0 ? lastList : ordered.map((s) => s.id);
    return n >= 1 && n <= ids.length ? ids[n - 1]! : null;
  }
  const exact = ordered.find((s) => s.id === sel);
  if (exact) return exact.id;
  const prefixed = ordered.filter((s) => s.id.startsWith(sel));
  return prefixed.length === 1 ? prefixed[0]!.id : null;
}

/**
 * Telegram copy for a durable dispatch outcome (juancode-2kz.1). Failures are
 * always relayed — a dispatch rejected on the Mac (bad project path, spawn
 * failure) must reach the remote caller, not just the live Oracle pty. Successes
 * ping only when this sidecar queued the dispatch offline (`wasQueuedHere`), as
 * confirmation that the queued work really started; ordinary WS-acked dispatches
 * already reported synchronously. Returns null when nothing should be sent.
 */
export function dispatchResultText(r: DispatchResultRecord, wasQueuedHere: boolean): string | null {
  const proj = projectName(r.project);
  if (!r.ok) return `⚠️ Dispatch into ${proj} failed: ${r.error ?? "unknown error"}`;
  if (!wasQueuedHere) return null;
  const sess = r.sessionId ? ` (session ${r.sessionId})` : "";
  return `▶️ Queued dispatch into ${proj} started${sess}.`;
}
