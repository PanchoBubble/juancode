// Since juancode-krvn.16 a chat's conversation is in chat-bindings.ts, and
// oracle-telegram-sessions.json is only read, as the backup it is migrated from; what
// writes it here serves the headless chat code that juancode-krvn.18 removes.
//
// Per-Telegram-chat session mapping for the Oracle Telegram bridge (juancode-c6y).
// The bridge routes every Telegram message through the SAME headless Oracle backend
// the browser console uses (`oracleChat` in oracle.ts → `claude -p` + `--resume`).
// Continuity is per Telegram chat: each chat keeps its OWN `claude` session id, kept
// deliberately SEPARATE from the browser thread's id so the two don't cross-talk. We
// persist only the lightweight mapping (telegram chatId → claude sessionId), never the
// transcript — the real conversation context lives in `claude --resume`. Stored as a
// flat JSON array under `JUANCODE_ORACLE_DIR` (same control dir as the chat/push
// stores), tolerant of a missing/corrupt file, and unit-tested in telegram-store.test.ts.

import { mkdir, readFile, rename, writeFile } from "node:fs/promises";
import { join } from "node:path";
import type { FallbackProvider } from "./chat-fallback.ts";
import { oracleDir } from "./oracle.ts";

/** One Telegram chat's binding to a headless Oracle conversation. `chatId` is the
 *  Telegram chat id; `sessionId` is the `claude` session id used with `--resume`. */
export interface TelegramSession {
  chatId: number;
  /** The Claude id; "" until Claude has answered once (a chat can start on a fallback). */
  sessionId: string;
  /** The fallback providers' own conversation ids (juancode-c8m). Ids are not portable
   *  between CLIs, so each provider resumes its own thread. */
  fallbackSessions?: Partial<Record<FallbackProvider, string>>;
  updatedAt: number;
}

const sessionsFile = () => join(oracleDir(), "oracle-telegram-sessions.json");

async function ensureDir(): Promise<void> {
  await mkdir(oracleDir(), { recursive: true });
}

function isTelegramSession(v: unknown): v is TelegramSession {
  if (!v || typeof v !== "object") return false;
  const r = v as Record<string, unknown>;
  return (
    typeof r.chatId === "number" &&
    typeof r.sessionId === "string" &&
    typeof r.updatedAt === "number"
  );
}

/** Read the raw store, tolerating a missing/corrupt file (→ []). */
async function readStore(): Promise<TelegramSession[]> {
  const raw = await readFile(sessionsFile(), "utf8").catch(() => "");
  if (!raw.trim()) return [];
  try {
    const parsed = JSON.parse(raw);
    if (!Array.isArray(parsed)) return [];
    return parsed.filter(isTelegramSession);
  } catch {
    return [];
  }
}

/** Write through a rename, so a concurrent reader (or a crash) never sees half a file. */
export async function writeAtomic(file: string, value: unknown): Promise<void> {
  await ensureDir();
  await writeFile(`${file}.tmp`, JSON.stringify(value, null, 2), "utf8");
  await rename(`${file}.tmp`, file);
}

const writeStore = (sessions: TelegramSession[]) => writeAtomic(sessionsFile(), sessions);

let lock: Promise<unknown> = Promise.resolve();
/** One read-modify-write at a time: turns in different chats finish concurrently. */
export function locked<T>(fn: () => Promise<T>): Promise<T> {
  const run = lock.then(fn);
  lock = run.catch(() => {});
  return run;
}

/** Every Telegram chat id in this file (chat-bindings.ts has the newer ones). */
export async function listTelegramChatIds(): Promise<number[]> {
  return (await readStore()).map((s) => s.chatId);
}

/** Every Claude conversation id in this file. */
export async function listTelegramSessionIds(): Promise<string[]> {
  return (await readStore()).map((s) => s.sessionId).filter(Boolean);
}

/** The `claude` session id bound to a Telegram chat, or null if none yet (a fresh
 *  conversation — the bridge then starts one and records the id it gets back). */
export async function getTelegramSession(chatId: number): Promise<string | null> {
  const found = (await readStore()).find((s) => s.chatId === chatId);
  return found?.sessionId || null;
}

/** The id a fallback provider answered this chat with, or null (fresh thread there). */
export async function getFallbackSession(
  chatId: number,
  provider: FallbackProvider,
): Promise<string | null> {
  const found = (await readStore()).find((s) => s.chatId === chatId);
  const id = found?.fallbackSessions?.[provider];
  return typeof id === "string" && id ? id : null;
}

/** Bind a Telegram chat to a fallback provider's conversation id. Leaves the Claude id
 *  and the other providers' ids alone; a chat first answered by a fallback gets a record
 *  with an empty Claude id. */
export async function setFallbackSession(
  chatId: number,
  provider: FallbackProvider,
  sessionId: string,
  now = Date.now(),
): Promise<void> {
  if (!sessionId) throw new Error("sessionId is required");
  await locked(async () => {
    const sessions = await readStore();
    const existing = sessions.find((s) => s.chatId === chatId);
    if (existing) {
      existing.fallbackSessions = { ...existing.fallbackSessions, [provider]: sessionId };
      existing.updatedAt = now;
    } else {
      sessions.push({
        chatId,
        sessionId: "",
        fallbackSessions: { [provider]: sessionId },
        updatedAt: now,
      });
    }
    await writeStore(sessions);
  });
}

/** Bind (or rebind) a Telegram chat to a `claude` session id, bumping `updatedAt`. */
export async function setTelegramSession(
  chatId: number,
  sessionId: string,
  now = Date.now(),
): Promise<void> {
  if (!sessionId) throw new Error("sessionId is required");
  await locked(async () => {
    const sessions = await readStore();
    const existing = sessions.find((s) => s.chatId === chatId);
    if (existing) {
      existing.sessionId = sessionId;
      existing.updatedAt = now;
    } else {
      sessions.push({ chatId, sessionId, updatedAt: now });
    }
    await writeStore(sessions);
  });
}

/** Forget a Telegram chat's binding (the `/new` command), so the next message starts
 *  a fresh Oracle conversation on every provider. No-op if the chat had no binding. */
export async function clearTelegramSession(chatId: number): Promise<void> {
  await locked(async () => {
    const sessions = await readStore();
    const next = sessions.filter((s) => s.chatId !== chatId);
    if (next.length !== sessions.length) await writeStore(next);
  });
}

// ── Update inbox ─────────────────────────────────────────────────────────────

/** An Oracle turn that was accepted but has not finished. */
export interface UnfinishedTurn {
  updateId: number;
  chatId: number;
  messageId: number | null;
  text: string;
}

interface Inbox {
  /** Recent update ids, not a high-water mark: Telegram may restart its numbering lower. */
  seen: number[];
  unfinished: UnfinishedTurn[];
}

/** Telegram redelivers at most the last unconfirmed batch, which is 100 updates. */
const SEEN_CAP = 200;

const inboxFile = () => join(oracleDir(), "oracle-telegram-inbox.json");

async function readInbox(): Promise<Inbox> {
  try {
    const v = JSON.parse(await readFile(inboxFile(), "utf8")) as Partial<Inbox> | null;
    return {
      seen: Array.isArray(v?.seen) ? v.seen : [],
      unfinished: Array.isArray(v?.unfinished) ? v.unfinished : [],
    };
  } catch {
    return { seen: [], unfinished: [] };
  }
}

/** Record an update as taken, before anything acts on it. False = already taken. */
export function claimUpdate(updateId: number): Promise<boolean> {
  return locked(async () => {
    const inbox = await readInbox();
    if (inbox.seen.includes(updateId)) return false;
    inbox.seen = [...inbox.seen, updateId].slice(-SEEN_CAP);
    await writeAtomic(inboxFile(), inbox);
    return true;
  });
}

export function beginTurn(turn: UnfinishedTurn): Promise<void> {
  return locked(async () => {
    const inbox = await readInbox();
    inbox.unfinished.push(turn);
    await writeAtomic(inboxFile(), inbox);
  });
}

export function finishTurn(updateId: number): Promise<void> {
  return locked(async () => {
    const inbox = await readInbox();
    inbox.unfinished = inbox.unfinished.filter((t) => t.updateId !== updateId);
    await writeAtomic(inboxFile(), inbox);
  });
}

/** Turns a previous process accepted and never finished. */
export const unfinishedTurns = async (): Promise<UnfinishedTurn[]> =>
  (await readInbox()).unfinished;
