// The Assistant's conversations as Telegram and the phone console use them: the same real CLI
// sessions in the Assistant folder that the Mac shows (juancode-krvn.16). A message goes into
// the session through the daemon's queue; its answer is that session's next finished turn.

import { access, realpath } from "node:fs/promises";
import { join } from "node:path";
import { trustGate } from "./assistant-gate.ts";
import { gateStatus, type GateProvider } from "./assistant-gate-status.ts";
import { adoptedAs, recordAdoption, savedChats } from "./chat-bindings.ts";
import { listChatSessions } from "./chat-store.ts";
import { wsCreate } from "./dispatch.ts";
import { onSessionEvent, onSessionExit, sessionActivity } from "./native-events.ts";
import { queuedIds, queueForSession } from "./notification-delivery.ts";
import {
  deriveTitle,
  invalidateSessionsSnapshot,
  listSessions,
  nativeWsUrl,
  notRunning,
  oracleDir,
  sessionsSnapshot,
} from "./oracle.ts";
import { fetchMessages, fetchTranscript, type SessionMessage } from "./session-reads.ts";
import { parseSessionList, type SessionSummary } from "./telegram-format.ts";
import { listTelegramSessionIds } from "./telegram-store.ts";
import { transcriptsDir } from "./transcript-index.ts";
import { WebSocket } from "ws";

/** Waits, in ms. Tests shorten them. */
export const waits = { ask: 20_000, start: 2_500, poll: 1_000 };

/** The CLIs a conversation can run on, in the order they are tried. The daemon refuses the
 *  others in the Assistant folder. */
const PROVIDERS = ["claude", "codex", "opencode"] as const;
export type ChatProvider = (typeof PROVIDERS)[number];
const LABEL: Record<ChatProvider, string> = {
  claude: "Claude",
  codex: "Codex",
  opencode: "OpenCode",
};

/** No conversation has this id, and none is saved under it. */
export class NoConversation extends Error {}

/** The message was not (or not certainly) taken. `sessionId`: the conversation it was for,
 *  which may have just been started. */
export class SendProblem extends Error {
  sessionId: string | null;
  constructor(message: string, sessionId: string | null) {
    super(message);
    this.sessionId = sessionId;
  }
}

const reason = (e: unknown) => (e instanceof Error ? e.message : String(e));

/** One frame to the daemon and its answer; null when it stays silent. Throws its refusal. */
function ask<T>(
  frame: Record<string, unknown>,
  answer: (msg: Record<string, unknown>) => T | undefined,
): Promise<T | null> {
  return new Promise((resolve, reject) => {
    const sock = new WebSocket(nativeWsUrl());
    let sent = false;
    const finish = (settle: () => void) => {
      clearTimeout(timer);
      sock.removeAllListeners();
      sock.on("error", () => {});
      sock.close();
      settle();
    };
    const lost = () =>
      finish(() => reject(new Error("Couldn't reach the juancode app on the Mac")));
    const timer = setTimeout(() => (sent ? finish(() => resolve(null)) : lost()), waits.ask);
    sock.on("error", lost);
    sock.on("close", lost);
    sock.on("message", (data) => {
      let msg: Record<string, unknown>;
      try {
        msg = JSON.parse(data.toString()) as Record<string, unknown>;
      } catch {
        return;
      }
      if (msg.type === "serverInfo" && !sent) {
        sent = true;
        sock.send(JSON.stringify(frame));
      } else if (msg.type === "error" && (msg.sessionId ?? frame.sessionId) === frame.sessionId) {
        finish(() => reject(new Error(String(msg.message))));
      } else {
        const found = answer(msg);
        if (found !== undefined) finish(() => resolve(found));
      }
    });
  });
}

const inFolder = (rows: unknown) => parseSessionList(rows).filter((s) => s.cwd === oracleDir());
const sessions = async () => inFolder(await listSessions());

/** Whether a session is one of the Assistant's conversations. */
export const isConversation = async (sessionId: string): Promise<boolean> =>
  inFolder(await sessionsSnapshot()).some((s) => s.id === sessionId);

export interface Conversation {
  id: string;
  title: string;
  createdAt: number;
  updatedAt: number;
}

/** The open conversations, plus the saved ones not opened since the change, newest first. */
export async function listConversations(): Promise<Conversation[]> {
  const all = await sessions();
  const saved = (await savedChats()).filter((c) => !all.some((s) => s.cliSessionId === c.id));
  const open = all
    .filter((s) => !s.archived)
    .map(({ id, title, createdAt = 0, updatedAt }) => ({ id, title, createdAt, updatedAt }));
  return [...open, ...saved].sort((a, b) => b.updatedAt - a.updatedAt);
}

const opening = new Map<string, Promise<SessionSummary>>();

/** The session behind `id`: a juancode session id, or a Claude id from the old files, which
 *  becomes a juancode session now. Throws why it can't be opened, changing nothing. */
export function openConversation(id: string): Promise<SessionSummary> {
  let run = opening.get(id);
  if (!run) {
    run = open(id).finally(() => opening.delete(id));
    opening.set(id, run);
  }
  return run;
}

async function open(id: string): Promise<SessionSummary> {
  const all = await sessions();
  const became = await adoptedAs(id);
  const known =
    all.find((s) => s.id === id || s.id === became) ?? all.find((s) => s.cliSessionId === id);
  if (known) return known;
  if (became) throw new NoConversation("That conversation was deleted in juancode.");

  const saved = (await listChatSessions()).find((c) => c.id === id);
  if (!saved && !(await listTelegramSessionIds()).includes(id))
    throw new NoConversation("That conversation no longer exists.");
  const name = saved ? `“${saved.title}”` : "your earlier conversation";
  const folder = (await realpath(oracleDir())).replace(/[^a-zA-Z0-9]/g, "-");
  await access(join(transcriptsDir(), folder, `${id}.jsonl`)).catch(() => {
    throw new Error(`Couldn't open ${name}: Claude no longer has its history on this Mac.`);
  });

  const cwd = oracleDir();
  const startMs = saved?.createdAt ?? Date.now();
  const adopt = { type: "adoptExternal", provider: "claude", cliSessionId: id, cwd, startMs };
  const adopted = await ask({ ...adopt, cols: 0, rows: 0 }, (m) =>
    m.type === "created" ? parseSessionList([m.session])[0] : undefined,
  ).catch((e) => {
    throw new Error(`Couldn't open ${name}: ${reason(e)}. It is still saved.`);
  });
  // Silence: already a session (one that appeared meanwhile), or deleted there before.
  const session = adopted ?? (await sessions()).find((s) => s.cliSessionId === id);
  if (!session)
    throw new Error(
      `Couldn't open ${name}: juancode did not take it, most likely because it was deleted there. It is still saved.`,
    );
  await recordAdoption(id, session.id);
  // As the Mac starts its own; neither is worth failing an open conversation for.
  const sessionId = session.id;
  const title = saved?.title ?? "Telegram chat";
  await ask({ type: "setMeta", sessionId, title }, (m) => titled(m, sessionId)).catch(
    warn("title"),
  );
  await ask(
    { type: "setSkipPermissions", sessionId, skipPermissions: true, cols: 0, rows: 0 },
    (m) => attached(m, sessionId),
  ).catch(warn("permission mode"));
  invalidateSessionsSnapshot();
  return { ...session, title };
}

const warn = (what: string) => (e: unknown) =>
  console.warn(`assistant conversation ${what} failed:`, reason(e));
const attached = (m: Record<string, unknown>, id: string) =>
  m.type === "attached" && m.sessionId === id ? true : undefined;
const titled = (m: Record<string, unknown>, id: string) =>
  m.type === "sessionMeta" && m.sessionId === id ? true : undefined;

/** Throws when the CLI exits at once instead of coming up. One that starts well says nothing,
 *  so that is `waits.start` without an exit. */
function started(id: string): Promise<void> {
  return new Promise((resolve, reject) => {
    const finish = (settle: () => void) => {
      clearTimeout(timer);
      offEvent();
      offExit();
      settle();
    };
    const died = () => finish(() => reject(new Error("it stopped right after starting")));
    const offEvent = onSessionEvent((ev) => {
      if (ev.sessionId === id) finish(resolve);
    });
    const offExit = onSessionExit((ev) => {
      if (ev.sessionId === id) died();
    });
    const timer = setTimeout(() => {
      sessions().then(
        (all) => (notRunning(all.find((s) => s.id === id) ?? null) ? died() : finish(resolve)),
        () => finish(resolve),
      );
    }, waits.start);
  });
}

async function wake(session: SessionSummary): Promise<void> {
  const sessionId = session.id;
  // The Mac lists only conversations that are not closed.
  if (session.archived)
    await ask({ type: "setMeta", sessionId, archived: false }, (m) => titled(m, sessionId));
  if (!notRunning(session)) return;
  const life = started(sessionId);
  life.catch(() => {}); // awaited below
  const refused = await ask({ type: "reactivate", sessionId, cols: 0, rows: 0 }, (m) =>
    m.type === "unresumable" && m.sessionId === sessionId
      ? String(m.reason)
      : attached(m, sessionId) && "",
  );
  if (refused) throw new Error(refused);
  await life;
}

/** Start a conversation on the first CLI that can run one with the send check on. */
async function start(
  providers: readonly ChatProvider[],
  title: string,
): Promise<{ sessionId: string; note: string }> {
  const failed: string[] = [];
  for (const provider of providers) {
    const gate = await gateStatus(provider);
    if (!gate.gated) {
      failed.push(`${LABEL[provider]}: ${gate.reason}`);
      continue;
    }
    const frame = { type: "create", provider, cwd: oracleDir() };
    const made = await wsCreate(
      () => ({ ...frame, skipPermissions: true, isolateWorktree: false }),
      true,
      waits.ask,
    );
    if (made.kind === "unreachable")
      throw new Error(
        made.connected
          ? "The juancode app did not confirm a new conversation. Check the Mac before sending again."
          : "Couldn't reach the juancode app on the Mac.",
      );
    if (made.kind === "rejected") {
      failed.push(`${LABEL[provider]}: ${made.message}`);
      continue;
    }
    invalidateSessionsSnapshot();
    try {
      await started(made.sessionId);
    } catch (e) {
      failed.push(`${LABEL[provider]}: ${reason(e)}`);
      await closeConversation(made.sessionId).catch(warn("cleanup"));
      continue;
    }
    const { sessionId } = made;
    await ask({ type: "setMeta", sessionId, title }, (m) => titled(m, sessionId)).catch(
      warn("title"),
    );
    const note = failed.length
      ? `↪ This conversation is on ${LABEL[provider]}. ${failed.join("; ")}`
      : "";
    return { sessionId, note };
  }
  throw new Error(`No conversation could be started. ${failed.join("; ")}`);
}

/** Every send from the conversation must still be asked first, or the message stays out. */
async function requireGate(session: SessionSummary): Promise<void> {
  const chat =
    notRunning(session) || !session.createdAt
      ? undefined
      : {
          launchedAt: session.createdAt,
          lastChecked: session.cliSessionId
            ? trustGate().lastChecked(session.cliSessionId)
            : undefined,
        };
  const gate = await gateStatus(session.provider as GateProvider, chat);
  if (!gate.gated)
    throw new Error(`Not sent: this conversation would not ask before sending. ${gate.reason}`);
}

/** Ends the quoted message a reply opens with. */
export const QUOTE_END = "[End of quote. The user's new message:]";

/** A message as the conversation gets it from Telegram. The chat id is what brings the
 *  answers of agents it dispatches back to the chat; a CLI command goes in as typed. */
export const fromTelegram = (text: string, chatId: number): string =>
  text.startsWith("/")
    ? text
    : `${text}\n\n[From Telegram: keep the answer short, plain text. When you dispatch or queue, pass telegramChatId ${chatId}.]`;

export interface Sent {
  sessionId: string;
  /** What the sender should know: which CLI answers, or why the message is held. */
  note: string;
  /** A terminal prompt is open, so the message waits behind it. */
  prompt: boolean;
  itemId: string | undefined;
  text: string;
  at: number;
}

/** Put a message into conversation `id`, or a new one. With a Telegram chat id, that chat is
 *  owed the answer. Throws SendProblem saying why it is not in. Never sends twice. */
export async function sendToConversation(
  id: string | null,
  text: string,
  opts: { telegramChatId?: number; provider?: ChatProvider } = {},
): Promise<Sent> {
  let sessionId: string | null = null;
  try {
    let note = "";
    if (id) {
      const session = await openConversation(id);
      sessionId = session.id;
      await requireGate(session);
      await wake(session);
    } else {
      const words = text.split(QUOTE_END).at(-1)!;
      const providers = opts.provider ? [opts.provider] : PROVIDERS;
      ({ sessionId, note } = await start(providers, deriveTitle(words)));
    }
    invalidateSessionsSnapshot();
    const at = Date.now();
    const queued = await queueForSession(sessionId, [text], opts.telegramChatId);
    const held = queued.state.startsWith("held") ? `⏸ Your message is ${queued.state}.` : "";
    return {
      sessionId,
      note: [note, held, queued.warning].filter(Boolean).join("\n"),
      prompt: !!held && sessionActivity(sessionId) === "waiting_input",
      itemId: queued.ids[0],
      text,
      at,
    };
  } catch (e) {
    throw new SendProblem(reason(e), sessionId);
  }
}

/** Close a conversation as the Mac does: stopped and off the list, history kept. */
export async function closeConversation(sessionId: string): Promise<void> {
  const session = (await sessions()).find((s) => s.id === sessionId);
  if (!session) throw new NoConversation("That conversation no longer exists.");
  await ask({ type: "setMeta", sessionId, archived: true }, (m) => titled(m, sessionId));
  if (!notRunning(session))
    await ask({ type: "kill", sessionId }, (m) =>
      m.type === "exit" && m.sessionId === sessionId ? true : undefined,
    );
  invalidateSessionsSnapshot();
}

// ── Answers ──────────────────────────────────────────────────────────────────

const flat = (s: string) => s.replace(/\s+/g, " ").trim();
/** The part of a message kept to recognise it in the transcript. */
export const fingerprint = (text: string) => flat(text).slice(0, 300);

/** The part of the transcript that answers a sent message: everything after it, up to the
 *  next message from a person. Null while the transcript does not show the message.
 *  shortcut: two identical messages queued behind one running turn both match the first;
 *  match by queue id if the daemon ever records it. */
export function answeringTurn(
  messages: SessionMessage[],
  sent: { text: string; at: number },
): SessionMessage[] | null {
  const text = fingerprint(sent.text);
  const from = messages.findIndex(
    (m) => m.role === "user" && (m.atMs ?? sent.at) >= sent.at && flat(m.text).includes(text),
  );
  if (from < 0) return null;
  const rest = messages.slice(from + 1);
  const next = rest.findIndex((m) => m.role === "user");
  return next < 0 ? rest : rest.slice(0, next);
}

/** The final message of a turn; null while it is still working (it ends in a tool call). */
export function finalMessage(turn: SessionMessage[]): SessionMessage | null {
  const last = turn.findLast((m) => m.role !== "thinking");
  return last?.role === "assistant" ? last : null;
}

/** How much transcript is read to find a turn: a long one is mostly tool calls. */
export const TURN_WINDOW = 1000;

/** Whether the session's latest turn has ended, by its transcript. For a session whose
 *  activity is not known: the daemon reports changes, not the state at connect. */
export async function turnEnded(sessionId: string): Promise<boolean> {
  const { records } = await fetchTranscript(sessionId, TURN_WINDOW);
  return records.findLast((r) => /^turn(Start|End)$/.test(r.kind))?.kind === "turnEnd";
}

/** Follow a sent message until its turn ends, handing over each message as it is written.
 *  Aborting only stops the watching; the turn goes on. */
export async function followAnswer(
  sent: Pick<Sent, "sessionId" | "itemId" | "text" | "at">,
  on: { text: (text: string) => void; notice: (text: string) => void },
  signal?: AbortSignal,
): Promise<void> {
  const { sessionId } = sent;
  let seen = -1;
  let quiet = 0;
  let unread = 0;
  let asked = false;
  while (!signal?.aborted) {
    await new Promise((r) => setTimeout(r, waits.poll));
    // Read before the transcript, so an idle seen here is not newer than what is read.
    const activity = sessionActivity(sessionId);
    const rows = await sessionsSnapshot().then(parseSessionList, () => undefined);
    const stopped = !!rows && notRunning(rows.find((s) => s.id === sessionId) ?? null);
    let messages: SessionMessage[];
    try {
      ({ messages } = await fetchMessages(sessionId, TURN_WINDOW));
      unread = 0;
    } catch (e) {
      if (++unread >= 10) throw e;
      continue;
    }
    const turn = answeringTurn(messages, sent);
    for (const m of turn ?? []) {
      if (m.role !== "assistant" || m.seq <= seen) continue;
      seen = m.seq;
      on.text(m.text.trim());
    }
    if (activity === "waiting_input" && !asked)
      on.notice("A prompt is open in this conversation. Answer it on the Mac or in Sessions.");
    asked = activity === "waiting_input";
    if (stopped) {
      if (turn && finalMessage(turn)) return;
      throw new Error("The conversation stopped before it finished answering.");
    }
    if (activity !== "idle") {
      quiet = 0;
      continue;
    }
    quiet++;
    if (turn && finalMessage(turn) && quiet >= 2) return;
    // Idle this long with no answer: a command that has none, or text the CLI rewrote.
    if (quiet >= 15 && sent.itemId) {
      const waiting = await queuedIds(sessionId);
      if (waiting && !waiting.has(sent.itemId))
        throw new Error("The message went in, but no answer to it showed up. Check it on the Mac.");
      quiet = 0;
    }
  }
}
