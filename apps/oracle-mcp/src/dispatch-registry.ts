import type { WorkspaceCheckout } from "./workspace-checkout.ts";
// Durable sidecar-side record of every dispatch this process created: the
// original args, the immediate outcome, and — when the dispatch originated from a
// Telegram chat — which chat asked for it. The native app owns the *result* truth
// (dispatch-results.jsonl); this registry owns the *request* side, which only the
// sidecar ever sees (prompt, provider, originating chat). Together they answer
// "what happened to my dispatch" (dispatch-status.ts) and let session lifecycle
// events route back to the chat that dispatched the work (telegram.ts).
//
// Same conventions as telegram-store.ts: a flat JSON array in
// `JUANCODE_ORACLE_DIR`, tolerant of a missing/corrupt file, capped so it can't
// grow without bound.

import type { ModelSelection } from "./dispatch-model.ts";
import { mkdir, readFile, writeFile, rename, rm } from "node:fs/promises";
import { randomUUID } from "node:crypto";
import { dirname, join } from "node:path";
import { oracleDir } from "./oracle.ts";

/** What started a dispatch nobody typed: a cron schedule or a GitHub label
 *  (juancode-chhr). Recorded here so Telegram can say where a session came from
 *  and `/api/dispatches` can be filtered down to machine-started work. Absent on
 *  a human dispatch (MCP tool, phone console, Telegram). */
export interface TriggerOrigin {
  kind: "schedule" | "label";
  /** The trigger's config id — a schedule id, or `owner/repo#label`. */
  id: string;
  /** One human-readable line: the cron expression, or the labelled issue/PR. */
  detail: string;
}

export function isTriggerOrigin(v: unknown): v is TriggerOrigin {
  if (!v || typeof v !== "object") return false;
  const r = v as Record<string, unknown>;
  return (
    (r.kind === "schedule" || r.kind === "label") &&
    typeof r.id === "string" &&
    r.id.length > 0 &&
    typeof r.detail === "string"
  );
}

/** One dispatch as this sidecar created it, plus its immediate outcome. */
export interface DispatchRecord {
  dispatchId: string;
  project: string;
  prompt: string;
  provider: string;
  model?: string | null;
  modelSelection?: ModelSelection;
  worktree: boolean;
  checkout?: WorkspaceCheckout;
  /** The Telegram chat the dispatch originated from, or null (MCP/console). */
  telegramChatId: number | null;
  /** Set when a trigger (cron schedule / GitHub label) started this dispatch
   *  rather than a human. Optional so records written before triggers existed
   *  still validate. */
  trigger?: TriggerOrigin | null;
  /** The bd ticket this dispatch is for, declared by the caller or read out of the
   *  prompt. The key the one-live-session-per-ticket guard works on. Optional so
   *  records written before the guard existed still validate. */
  ticket?: string | null;
  /** The request fingerprint a retry of this same dispatch would produce
   *  (dispatch-guard.ts). Optional for the same reason — it is recomputed from the
   *  record's own args when absent. */
  fingerprint?: string | null;
  /** The caller-supplied idempotency key the fingerprint was taken from, if any. */
  idempotencyKey?: string | null;
  /** The loop role and dispatching session, for the one-tester-per-chain guard. */
  role?: string | null;
  fromSessionId?: string | null;
  /** The create's immediate outcome: acked live, queued offline, or rejected. */
  outcome: "started" | "queued" | "rejected";
  sessionId: string | null;
  error: string | null;
  at: number;
}

/** Newest-first cap on the registry. */
export const DISPATCH_REGISTRY_CAP = 200;

const registryFile = () => join(oracleDir(), "oracle-dispatches.json");

function isDispatchRecord(v: unknown): v is DispatchRecord {
  if (!v || typeof v !== "object") return false;
  const r = v as Record<string, unknown>;
  return (
    typeof r.dispatchId === "string" &&
    r.dispatchId.length > 0 &&
    typeof r.project === "string" &&
    typeof r.prompt === "string" &&
    typeof r.provider === "string" &&
    typeof r.worktree === "boolean" &&
    (typeof r.telegramChatId === "number" || r.telegramChatId === null) &&
    (r.outcome === "started" || r.outcome === "queued" || r.outcome === "rejected") &&
    (typeof r.sessionId === "string" || r.sessionId === null) &&
    (typeof r.error === "string" || r.error === null) &&
    typeof r.at === "number" &&
    (r.ticket === undefined || r.ticket === null || typeof r.ticket === "string") &&
    (r.fingerprint === undefined || r.fingerprint === null || typeof r.fingerprint === "string") &&
    (r.idempotencyKey === undefined ||
      r.idempotencyKey === null ||
      typeof r.idempotencyKey === "string") &&
    (r.trigger === undefined || r.trigger === null || isTriggerOrigin(r.trigger))
  );
}

async function readRegistry(file = registryFile()): Promise<DispatchRecord[]> {
  const raw = await readFile(file, "utf8").catch(() => "");
  if (!raw.trim()) return [];
  try {
    const parsed = JSON.parse(raw);
    return Array.isArray(parsed) ? parsed.filter(isDispatchRecord) : [];
  } catch {
    return [];
  }
}

async function writeRegistry(file: string, records: DispatchRecord[]): Promise<void> {
  await mkdir(dirname(file), { recursive: true });
  const temp = `${file}.${randomUUID()}`;
  try {
    await writeFile(temp, JSON.stringify(records, null, 2), { encoding: "utf8", mode: 0o600 });
    await rename(temp, file);
  } finally {
    await rm(temp, { force: true });
  }
}

const writes = new Map<string, Promise<void>>();

/** Append one dispatch record, dropping the oldest past the cap. */
export async function recordDispatch(record: DispatchRecord): Promise<void> {
  const file = registryFile();
  const run = (writes.get(file) ?? Promise.resolve())
    .catch(() => {})
    .then(async () => {
      const all = await readRegistry(file);
      all.push(record);
      await writeRegistry(file, all.slice(-DISPATCH_REGISTRY_CAP));
    });
  writes.set(file, run);
  try {
    await run;
  } finally {
    if (writes.get(file) === run) writes.delete(file);
  }
}

/** The record for a dispatch id, or null when this sidecar never saw it. */
export async function getDispatch(dispatchId: string): Promise<DispatchRecord | null> {
  const all = await readRegistry();
  for (let i = all.length - 1; i >= 0; i--) {
    if (all[i]!.dispatchId === dispatchId) return all[i]!;
  }
  return null;
}

/** Recent dispatches, newest first. */
export async function listDispatches(limit = 50): Promise<DispatchRecord[]> {
  const all = await readRegistry();
  return all.slice(-Math.max(1, limit)).reverse();
}

/** The Telegram chat a dispatch originated from, or null. The lifecycle
 *  back-channel: a session event carrying this dispatchId notifies that chat. */
export async function dispatchOriginChat(dispatchId: string): Promise<number | null> {
  return (await getDispatch(dispatchId))?.telegramChatId ?? null;
}

/** The trigger that started a dispatch, or null when a human did (or when this
 *  sidecar never saw the dispatch). */
export async function dispatchTriggerOrigin(dispatchId: string): Promise<TriggerOrigin | null> {
  return (await getDispatch(dispatchId))?.trigger ?? null;
}
