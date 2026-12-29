// Which Assistant conversation each Telegram chat is in, by juancode session id
// (juancode-krvn.16). The two older files hold Claude conversation ids from the headless
// chat; they are only read, so they stay as a backup. Each of their conversations becomes a
// juancode session the first time it is used (assistant-conversation.ts).

import { readFile } from "node:fs/promises";
import { join } from "node:path";
import { listChatSessions, type ChatSession } from "./chat-store.ts";
import { oracleDir } from "./oracle.ts";
import { getTelegramSession, locked, writeAtomic } from "./telegram-store.ts";

interface Bindings {
  /** Telegram chat id → session id, or null after /new. No entry: still the old file's. */
  telegram: Record<string, string | null>;
  /** Claude conversation id from the old files → the juancode session it became. */
  adopted: Record<string, string>;
  /** Old phone chats deleted from the list. */
  hidden: string[];
}

const file = () => join(oracleDir(), "oracle-chat-bindings.json");
const record = <T>(v: unknown) => (v && typeof v === "object" ? v : {}) as Record<string, T>;

async function read(): Promise<Bindings> {
  let raw: Partial<Bindings> | null = null;
  try {
    raw = JSON.parse(await readFile(file(), "utf8")) as Partial<Bindings> | null;
  } catch {
    // Missing or corrupt: the old files and the sessions' own Claude ids still resolve.
  }
  return {
    telegram: record(raw?.telegram),
    adopted: record(raw?.adopted),
    hidden: Array.isArray(raw?.hidden) ? raw.hidden : [],
  };
}

const update = (change: (b: Bindings) => void): Promise<void> =>
  locked(async () => {
    const b = await read();
    change(b);
    await writeAtomic(file(), b);
  });

/** The chat's conversation: a juancode session id, or a Claude id not opened yet. */
export async function chatBinding(chatId: number): Promise<string | null> {
  const bound = (await read()).telegram[chatId];
  return bound !== undefined ? bound : await getTelegramSession(chatId);
}

export const bindChat = (chatId: number, id: string | null): Promise<void> =>
  update((b) => void (b.telegram[chatId] = id));

export const adoptedAs = async (claudeId: string): Promise<string | undefined> =>
  (await read()).adopted[claudeId];

export const recordAdoption = (claudeId: string, sessionId: string): Promise<void> =>
  update((b) => void (b.adopted[claudeId] = sessionId));

export const hideSavedChat = (id: string): Promise<void> =>
  update((b) => {
    if (!b.hidden.includes(id)) b.hidden.push(id);
  });

/** Old phone chats that are not juancode sessions yet. */
export async function savedChats(): Promise<ChatSession[]> {
  const { adopted, hidden } = await read();
  return (await listChatSessions()).filter((c) => !adopted[c.id] && !hidden.includes(c.id));
}

/** Every Telegram chat that has ever been in a conversation. */
export const boundChatIds = async (): Promise<number[]> =>
  Object.keys((await read()).telegram).map(Number);
