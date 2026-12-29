// Durable stores for the Telegram session control surface (juancode-2l4 /
// juancode-zkx). Two small JSON files beside oracle-telegram-sessions.json in
// `JUANCODE_ORACLE_DIR`:
//
// - oracle-telegram-observers.json — which Telegram chats observe which agent
//   sessions (the chat gets pinged on that session's genuine state transitions).
// - oracle-telegram-awaits.json — which chats are owed a session's next answer
//   (juancode-2jso.5): one-shot, one per message sent, so it survives a restart.
// - oracle-telegram-outbound.json — outbound correlation: every session-scoped
//   message the bot sends (notification / confirmation) is recorded as
//   (chatId, messageId) → sessionId, so a native Telegram *reply* to that message
//   can be routed back into the exact session it came from. Capped so the file
//   can't grow without bound.
//
// Same conventions as telegram-store.ts: flat JSON arrays, tolerant of a
// missing/corrupt file, persist-then-return. Writes share its lock and atomic rename.

import { readFile } from "node:fs/promises";
import { join } from "node:path";
import { oracleDir } from "./oracle.ts";
import { locked, writeAtomic } from "./telegram-store.ts";

/** One chat's subscription to one session's state transitions. */
export interface ObservedSession {
  chatId: number;
  sessionId: string;
  addedAt: number;
}

/** One session-scoped message the bot sent, so a reply to it can find its session. */
export interface OutboundRef {
  chatId: number;
  messageId: number;
  sessionId: string;
  /** Session title at send time — used in confirmations without a re-fetch. */
  title: string;
  at: number;
  /** Set when the message is a chain_ask question: a reply answers that handoff. */
  handoffId?: string;
  /** Set on an update that asked for no reply: a reply goes to the Assistant, not the session. */
  info?: boolean;
  /** Set on an answer from an Assistant conversation: a reply continues that conversation. */
  chat?: boolean;
}

/** Newest-first cap on the outbound correlation log. */
export const OUTBOUND_CAP = 500;

const observersFile = () => join(oracleDir(), "oracle-telegram-observers.json");
const outboundFile = () => join(oracleDir(), "oracle-telegram-outbound.json");

async function readJsonArray<T>(file: string, isValid: (v: unknown) => v is T): Promise<T[]> {
  const raw = await readFile(file, "utf8").catch(() => "");
  if (!raw.trim()) return [];
  try {
    const parsed = JSON.parse(raw);
    return Array.isArray(parsed) ? parsed.filter(isValid) : [];
  } catch {
    return [];
  }
}

function isObserved(v: unknown): v is ObservedSession {
  if (!v || typeof v !== "object") return false;
  const r = v as Record<string, unknown>;
  return (
    typeof r.chatId === "number" &&
    typeof r.sessionId === "string" &&
    r.sessionId.length > 0 &&
    typeof r.addedAt === "number"
  );
}

function isOutbound(v: unknown): v is OutboundRef {
  if (!v || typeof v !== "object") return false;
  const r = v as Record<string, unknown>;
  return (
    typeof r.chatId === "number" &&
    typeof r.messageId === "number" &&
    typeof r.sessionId === "string" &&
    r.sessionId.length > 0 &&
    typeof r.title === "string" &&
    typeof r.at === "number"
  );
}

/** Session ids a chat observes, oldest subscription first. */
export async function listObserved(chatId: number): Promise<string[]> {
  const all = await readJsonArray(observersFile(), isObserved);
  return all.filter((o) => o.chatId === chatId).map((o) => o.sessionId);
}

/** Subscribe a chat to a session. Idempotent. */
export function observeSession(
  chatId: number,
  sessionId: string,
  now: number = Date.now(),
): Promise<void> {
  return locked(async () => {
    const all = await readJsonArray(observersFile(), isObserved);
    if (all.some((o) => o.chatId === chatId && o.sessionId === sessionId)) return;
    all.push({ chatId, sessionId, addedAt: now });
    await writeAtomic(observersFile(), all);
  });
}

/** Unsubscribe a chat from one session (or from ALL when sessionId is omitted).
 *  Returns how many subscriptions were removed. */
export function unobserveSession(chatId: number, sessionId?: string): Promise<number> {
  return locked(async () => {
    const all = await readJsonArray(observersFile(), isObserved);
    const keep = all.filter(
      (o) => o.chatId !== chatId || (sessionId !== undefined && o.sessionId !== sessionId),
    );
    const removed = all.length - keep.length;
    if (removed > 0) await writeAtomic(observersFile(), keep);
    return removed;
  });
}

/** All chats observing a session — the notification fan-out list. */
export async function observerChats(sessionId: string): Promise<number[]> {
  const all = await readJsonArray(observersFile(), isObserved);
  return all.filter((o) => o.sessionId === sessionId).map((o) => o.chatId);
}

/** Record one session-scoped outbound message, dropping the oldest entries past
 *  the cap so the correlation log stays bounded. */
export function recordOutbound(ref: OutboundRef): Promise<void> {
  return locked(async () => {
    const all = await readJsonArray(outboundFile(), isOutbound);
    all.push(ref);
    await writeAtomic(outboundFile(), all.slice(-OUTBOUND_CAP));
  });
}

/** Resolve a Telegram reply target back to the session the bot message was about. */
export async function lookupOutbound(
  chatId: number,
  messageId: number,
): Promise<OutboundRef | null> {
  const all = await readJsonArray(outboundFile(), isOutbound);
  // Newest wins if the same message id were ever reused (Telegram ids are
  // per-chat monotonic, so this is just belt-and-braces).
  for (let i = all.length - 1; i >= 0; i--) {
    const ref = all[i]!;
    if (ref.chatId === chatId && ref.messageId === messageId) return ref;
  }
  return null;
}

// ── Awaited answers (juancode-2jso.5) ────────────────────────────────────────

/** `chatId` is owed the answer of `sessionId`'s next finished turn. */
export interface AwaitedReply {
  chatId: number;
  sessionId: string;
  /** The queued message's id: while it is still queued, a finishing turn is not the
   *  answer. Absent for text typed straight into the session. */
  itemId?: string;
  at: number;
  /** How the message starts, to find its turn in the transcript after a restart. */
  text?: string;
}

const awaitsFile = () => join(oracleDir(), "oracle-telegram-awaits.json");

function isAwaited(v: unknown): v is AwaitedReply {
  if (!v || typeof v !== "object") return false;
  const r = v as Record<string, unknown>;
  return (
    typeof r.chatId === "number" &&
    typeof r.sessionId === "string" &&
    (r.itemId === undefined || typeof r.itemId === "string") &&
    typeof r.at === "number"
  );
}

const sameAwait = (a: AwaitedReply, b: AwaitedReply) =>
  a.chatId === b.chatId && a.sessionId === b.sessionId && a.itemId === b.itemId;

export function awaitReply(
  chatId: number,
  sessionId: string,
  itemId?: string,
  now: number = Date.now(),
  text?: string,
): Promise<void> {
  return locked(async () => {
    const next: AwaitedReply = {
      chatId,
      sessionId,
      ...(itemId ? { itemId } : {}),
      at: now,
      ...(text ? { text: text.replace(/\s+/g, " ").trim().slice(0, 300) } : {}),
    };
    const all = await readJsonArray(awaitsFile(), isAwaited);
    const rest = all.filter((a) => !sameAwait(a, next));
    // Capped: a session that is deleted or never finishes leaves its record behind.
    await writeAtomic(awaitsFile(), [...rest, next].slice(-OUTBOUND_CAP));
  });
}

/** The answers owed for one session, or all of them. */
export async function awaitedReplies(sessionId?: string): Promise<AwaitedReply[]> {
  const all = await readJsonArray(awaitsFile(), isAwaited);
  return sessionId === undefined ? all : all.filter((a) => a.sessionId === sessionId);
}

export function dropAwaited(done: AwaitedReply[]): Promise<void> {
  return locked(async () => {
    const all = await readJsonArray(awaitsFile(), isAwaited);
    await writeAtomic(
      awaitsFile(),
      all.filter((a) => !done.some((d) => sameAwait(a, d))),
    );
  });
}
