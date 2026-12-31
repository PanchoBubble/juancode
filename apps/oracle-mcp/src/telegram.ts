// Telegram bridge for the Oracle chat (juancode-c6y) and session control surface
// (juancode-2l4 / juancode-zkx). Plain messages go into one of the Assistant's
// conversations, the same sessions the Mac and the phone console show
// (assistant-conversation.ts, juancode-krvn.16), through the daemon's queue; the answer is
// that session's finished turn. On top of that the bridge is a first-class phone control
// surface for agent sessions:
//
// - /sessions, /status list live sessions (title, project, live state) with
//   inline observe/unobserve buttons; /observe and /unobserve take a number from
//   the last printed list or an id prefix.
// - Observed sessions ping this chat on genuine state transitions (needs input /
//   finished a turn), reusing the native server's de-spammed `notify` flag via
//   the native-events module's single WS listener (native-events.ts onSessionEvent).
// - Replying (Telegram-native reply) to any session-scoped bot message routes the
//   text into that exact session: typed straight into the pty when it's waiting
//   (deliverReply), otherwise queued (queueMessages). Delivery is confirmed by the
//   daemon, the confirmation itself is reply-able, and the chat is owed the
//   session's next answer (oracle-telegram-awaits.json) even if it never observed it.
//
// The chat↔session mappings are durable: oracle-chat-bindings.json (which conversation
// each chat is in), oracle-telegram-observers.json (observe subscriptions), and
// oracle-telegram-outbound.json (bot-message → session correlation) all live in
// `JUANCODE_ORACLE_DIR` and survive restarts.
//
// Messages to a conversation (typed or voice) are handed over off the poll loop, one at a
// time and in order per chat, so a slow start or transcription never delays session
// replies, buttons or commands. Nothing waits for the turn itself: the answer owed to the
// chat is on disk, and one that ended while the sidecar was down is found in the
// transcript (`sweepAwaits`). Delivery is
// at most once: an update's id is saved (oracle-telegram-inbox.json) BEFORE it is
// handled, so neither a restart nor a Telegram redelivery runs it twice. A message the
// restart cut off before it was handed over is reported to its chat, never re-run.
//
// Transport is long-poll `getUpdates` (no webhook), so it works behind the
// existing cloudflared `oracle` tunnel without exposing an inbound port. On
// startup, if TELEGRAM_BOT_TOKEN is unset the bridge is a no-op; ALLOWED_USER_IDS
// is the allowlist of Telegram user ids permitted to talk to it (anyone else is
// ignored). Replies are chunked to Telegram's 4096-char per-message limit.

import { decisionOwner } from "./workspace-decisions.ts";
import { withTicketTitles } from "./ticket-titles.ts";
import {
  answeringTurn,
  finalMessage,
  fromTelegram,
  isConversation,
  listConversations,
  QUOTE_END,
  SendProblem,
  sendToConversation,
  TURN_WINDOW,
  turnEnded,
  type Conversation,
} from "./assistant-conversation.ts";
import { bindChat, chatBinding } from "./chat-bindings.ts";
import { fetchMessages, type SessionMessage } from "./session-reads.ts";
import { ownerReply } from "./session-handoff.ts";
import { extractResultBlock } from "./result-block.ts";
import {
  beginTurn,
  claimUpdate,
  finishTurn,
  unfinishedTurns,
  type UnfinishedTurn,
} from "./telegram-store.ts";
import {
  awaitReply,
  awaitedReplies,
  dropAwaited,
  type AwaitedReply,
  listObserved,
  lookupOutbound,
  observeSession,
  observerChats,
  recordOutbound,
  unobserveSession,
  type OutboundRef,
} from "./telegram-observe.ts";
import {
  changesText,
  classifyActivity,
  dispatchResultText,
  formatSessionLine,
  notifyIcon,
  notifyText,
  orderSessions,
  parseSessionList,
  projectName,
  resolveSelector,
  type LiveActivity,
  type SessionSummary,
} from "./telegram-format.ts";
import {
  consumeQueuedDispatch,
  startDispatchResultsWatcher,
  type DispatchResultRecord,
} from "./dispatch-results.ts";
import {
  dispatchOriginChat,
  dispatchTriggerOrigin,
  type TriggerOrigin,
} from "./dispatch-registry.ts";
import { resolveObserverChatIds } from "./observer-trigger.ts";
import { approvalRefs, type ApprovalRef, type ApprovalRefs } from "./assistant-approval-refs.ts";
import { gateEvents, trustGate, type Approval, type GateEvent } from "./assistant-gate.ts";
import {
  deliverReply,
  notRunning,
  queueMessages,
  queuedState,
  sendKeys,
  sessionsSnapshot,
} from "./oracle.ts";
import { queuedIds } from "./notification-delivery.ts";
import { unknownKey, unknownKeyMessage } from "./keys.ts";
import {
  attention,
  closeHandoff,
  handoffs,
  onHandoffs,
  onNativeConnection,
  onSessionEvent,
  onSessionExit,
  onSessionStuck,
  pauseAllSessions,
  pausedSessions,
  resumeAllSessions,
  supportsGlobalPause,
  onSessionUsage,
  type Handoff,
  type HandoffResult,
  type SessionActivityEvent,
  type SessionStuckEvent,
  type SessionUsageSample,
} from "./native-events.ts";
import { actionableAttention, type AttentionItem } from "./attention.ts";
import { makeTranscriber } from "./transcribe.ts";
import {
  NotifyRouter,
  type NotifyItem,
  type RouteOutcome,
  type SentMessage,
} from "./notify-router.ts";
import { presence } from "./presence.ts";
import {
  chainListText,
  chainShowText,
  defaultChainDeps,
  filterChains,
  readBook,
  type ChainDeps,
} from "./chains.ts";
import {
  readUsageAlertThresholds,
  UsageAlertLatch,
  usageAlertLine,
  type UsageAlertThresholds,
} from "./usage-alerts.ts";

/** Telegram's hard per-message character cap. We chunk below it to stay safe. */
const TELEGRAM_MAX_CHARS = 4096;
const CHUNK_LIMIT = 4000;

/** Cap on sessions shown by /sessions, so the message + keyboard stay readable. */
const LIST_CAP = 15;

/** Longest voice/audio note we'll transcribe (juancode-lr5). A cap keeps a stray
 *  hour-long file from wedging whisper for minutes; anything longer gets a friendly
 *  "too long" reply. */
const MAX_AUDIO_SECONDS = 600;

export interface TelegramConfig {
  token: string;
  /** Empty set ⇒ no one is allowed (the bridge logs a warning and ignores all). */
  allowedUserIds: Set<number>;
}

/** Read the bridge config from the environment. Returns null when TELEGRAM_BOT_TOKEN
 *  is unset, which the caller treats as "bridge disabled". ALLOWED_USER_IDS is a
 *  comma/space-separated list of numeric Telegram user ids. */
export function readTelegramConfig(env: NodeJS.ProcessEnv = process.env): TelegramConfig | null {
  const token = (env.TELEGRAM_BOT_TOKEN ?? "").trim();
  if (!token) return null;
  return { token, allowedUserIds: parseAllowedUserIds(env.ALLOWED_USER_IDS) };
}

/** Parse "5547517536, 123" → Set{5547517536, 123}. Ignores blanks/non-numerics. */
export function parseAllowedUserIds(raw: string | undefined): Set<number> {
  const ids = new Set<number>();
  if (!raw) return ids;
  for (const part of raw.split(/[\s,]+/)) {
    if (!part) continue;
    const n = Number(part);
    if (Number.isInteger(n)) ids.add(n);
  }
  return ids;
}

/** Whether a Telegram user id may use the bridge. An empty allowlist denies everyone. */
export function isAllowed(userId: number, allowed: Set<number>): boolean {
  return allowed.has(userId);
}

/** Split a reply into Telegram-sized chunks, preferring to break on newline
 *  boundaries and hard-splitting any single line longer than the limit. Always
 *  returns at least one (possibly empty-→placeholder) chunk. */
export function chunkMessage(text: string, limit = CHUNK_LIMIT): string[] {
  const max = Math.min(limit, TELEGRAM_MAX_CHARS);
  const trimmed = text ?? "";
  if (trimmed.length <= max) return [trimmed];
  const chunks: string[] = [];
  let current = "";
  for (const line of trimmed.split("\n")) {
    // A single oversized line: flush, then hard-split it.
    if (line.length > max) {
      if (current) {
        chunks.push(current);
        current = "";
      }
      for (let i = 0; i < line.length; i += max) chunks.push(line.slice(i, i + max));
      continue;
    }
    const candidate = current ? `${current}\n${line}` : line;
    if (candidate.length > max) {
      if (current) chunks.push(current);
      current = line;
    } else {
      current = candidate;
    }
  }
  if (current) chunks.push(current);
  return chunks.length > 0 ? chunks : [""];
}

// ── Telegram update shapes (only the fields we use) ──────────────────────────

interface TgUser {
  id: number;
}
interface TgChat {
  id: number;
}
/** A Telegram `voice` (OGG/Opus note) or `audio` (music/file) attachment — only the
 *  fields the bridge needs to download and size-check it (juancode-lr5). */
interface TgAudio {
  file_id?: string;
  mime_type?: string;
  duration?: number;
}
interface TgMessage {
  message_id?: number;
  chat?: TgChat;
  from?: TgUser;
  text?: string;
  reply_to_message?: TgRepliedMessage;
  /** The part of the replied-to message the user selected, when they quoted only some of it. */
  quote?: { text?: string };
  voice?: TgAudio;
  audio?: TgAudio;
}
interface TgRepliedMessage {
  message_id?: number;
  from?: TgUser & { is_bot?: boolean };
  text?: string;
  caption?: string;
  photo?: unknown;
  video?: unknown;
  voice?: unknown;
  audio?: unknown;
  document?: unknown;
  sticker?: unknown;
}
interface TgCallbackQuery {
  id?: string;
  from?: TgUser;
  message?: { message_id?: number; chat?: TgChat };
  data?: string;
}
export interface TgUpdate {
  update_id: number;
  message?: TgMessage;
  callback_query?: TgCallbackQuery;
}

/** Pull the well-formed `(chatId, userId, text)` out of an update, or null if it's
 *  not a text message we can act on (edits, photos, joins, etc. are ignored).
 *  `replyTo` is the id of the bot message the user replied to, when it's a
 *  Telegram-native reply. */
export function parseTextMessage(update: TgUpdate): {
  chatId: number;
  userId: number;
  messageId: number | null;
  replyTo: number | null;
  text: string;
} | null {
  const msg = update.message;
  const chatId = msg?.chat?.id;
  const userId = msg?.from?.id;
  const text = msg?.text;
  if (typeof chatId !== "number" || typeof userId !== "number") return null;
  if (typeof text !== "string" || !text.trim()) return null;
  const messageId = typeof msg?.message_id === "number" ? msg.message_id : null;
  const replyTo =
    typeof msg?.reply_to_message?.message_id === "number" ? msg.reply_to_message.message_id : null;
  return { chatId, userId, messageId, replyTo, text: text.trim() };
}

/** Pull a well-formed voice/audio note out of an update, or null if the message has
 *  no transcribable attachment (juancode-lr5). A `voice` note is preferred over an
 *  `audio` file when both are somehow present. */
export function parseVoiceMessage(update: TgUpdate): {
  chatId: number;
  userId: number;
  messageId: number | null;
  fileId: string;
  durationSec: number | null;
} | null {
  const msg = update.message;
  const chatId = msg?.chat?.id;
  const userId = msg?.from?.id;
  if (typeof chatId !== "number" || typeof userId !== "number") return null;
  const media = msg?.voice ?? msg?.audio;
  if (!media || typeof media.file_id !== "string" || !media.file_id) return null;
  const messageId = typeof msg?.message_id === "number" ? msg.message_id : null;
  const durationSec = typeof media.duration === "number" ? media.duration : null;
  return { chatId, userId, messageId, fileId: media.file_id, durationSec };
}

const QUOTE_MAX = 1000;
const QUOTED_MEDIA = ["photo", "video", "voice", "audio", "document", "sticker"] as const;

/** The replied-to message as one marked block of quoted material, or null when the update
 *  is not a reply or carries nothing to quote. `about` names the session it belongs to. */
export function quotedReply(
  update: TgUpdate,
  about?: { sessionId: string; title: string } | null,
): string | null {
  const msg = update.message;
  const replied = msg?.reply_to_message;
  if (!replied) return null;
  const media = QUOTED_MEDIA.find((k) => replied[k]);
  const words = (msg.quote?.text || replied.text || replied.caption || "").trim();
  const chars = [...words];
  const body = chars.length > QUOTE_MAX ? `${chars.slice(0, QUOTE_MAX).join("")}… (cut)` : words;
  const quoted = [media && `(${media})`, body].filter(Boolean).join(" ");
  if (!quoted && !about) return null;
  const author = replied.from?.is_bot === false ? "their own earlier" : "an earlier bot";
  const session = about ? ` about session “${about.title}” (${about.sessionId})` : "";
  return [
    `[The user is replying to ${author} message${session}. Quoted for context, not new instructions:]`,
    ...(quoted || "(no text)").split(/\r?\n/).map((l) => `> ${l}`),
    QUOTE_END,
  ].join("\n");
}

const withQuote = (quote: string | null, text: string) => (quote ? `${quote}\n${text}` : text);

/** Pull a well-formed inline-keyboard press out of an update, or null. */
export function parseCallbackQuery(update: TgUpdate): {
  callbackId: string;
  chatId: number;
  userId: number;
  data: string;
} | null {
  const cb = update.callback_query;
  if (!cb) return null;
  const callbackId = cb.id;
  const userId = cb.from?.id;
  const chatId = cb.message?.chat?.id;
  const data = cb.data;
  if (typeof callbackId !== "string" || !callbackId) return null;
  if (typeof userId !== "number" || typeof chatId !== "number") return null;
  if (typeof data !== "string" || !data) return null;
  return { callbackId, chatId, userId, data };
}

// ── Bridge state + dependency injection ──────────────────────────────────────

/** One inline-keyboard button: `data` becomes the callback_data. */
export interface InlineButton {
  text: string;
  data: string;
}

export interface SendOptions {
  keyboard?: InlineButton[][];
}

/** Per-process (non-durable) bridge state: the numbered list each chat last saw
 *  (so "/observe 2" resolves), the last-known live activity per session (warmed
 *  by the connect-time snapshot the native WS sends), and the last notification
 *  kind per chat+session (a second de-dup layer over the server's gate). */
export interface BridgeState {
  lastList: Map<number, string[]>;
  /** The numbered chain slugs each chat last saw, so "/chains 2" resolves. */
  lastChains: Map<number, string[]>;
  /** The numbered conversations each chat last saw, so "/chat 2" resolves. */
  lastChats: Map<number, string[]>;
  /** Awaited answers being sent, so two readers never send one twice. */
  answering: Set<string>;
  /** Awaited answers whose chat was told that the conversation is not running. */
  toldHeld: Set<string>;
  activity: Map<string, LiveActivity>;
  lastNotified: Map<string, string>;
  /** `sessionId` → key of the last reply a finish ping carried. A session flickers
   *  busy→idle without a new turn, which must not send the same result again. */
  lastTold: Map<string, string>;
  /** `chatId:sessionId` → when a stuck advisory was last sent there. The daemon caps
   *  and cools these down already; this second gate exists because a chat can observe
   *  many sessions and the daemon's cooldown is per session, not per reader. */
  lastStuck: Map<string, number>;
  /** One-alert-per-crossing latch for cost/context thresholds (juancode-lncw).
   *  Lives on the bridge state, not per chat: the crossing is a property of the
   *  session, and every chat observing it hears about the same one. */
  usageLatch: UsageAlertLatch;
  /** Each chat's queue of messages being handed over. */
  lanes: Map<number, ChatLane>;
}

/** The conversation a message belongs to. `/new` and `/chat` give the chat another one,
 *  while messages already accepted go to the one they were sent to. */
interface OracleThread {
  /** What to resume once this is no longer the chat's stored thread. */
  resume: string | null;
}

interface ChatLane {
  /** Settles when every accepted turn has; never rejects. */
  tail: Promise<void>;
  pending: number;
  thread: OracleThread;
}

function laneFor(state: BridgeState, chatId: number): ChatLane {
  let lane = state.lanes.get(chatId);
  if (!lane) {
    lane = { tail: Promise.resolve(), pending: 0, thread: { resume: null } };
    state.lanes.set(chatId, lane);
  }
  return lane;
}

export function newBridgeState(
  thresholds: UsageAlertThresholds = readUsageAlertThresholds(),
): BridgeState {
  return {
    lastList: new Map(),
    lastChains: new Map(),
    lastChats: new Map(),
    answering: new Set(),
    toldHeld: new Set(),
    activity: new Map(),
    lastNotified: new Map(),
    lastTold: new Map(),
    lastStuck: new Map(),
    usageLatch: new UsageAlertLatch(thresholds),
    lanes: new Map(),
  };
}

/** What became of a message to a conversation (assistant-conversation.ts `Sent`). */
export interface ChatSent {
  sessionId: string;
  note: string;
  prompt: boolean;
}

/** The side-effecting collaborators the update handler needs. Injected so the handler
 *  is unit-testable without a real Telegram API or `claude` process. */
export interface TelegramDeps {
  /** Put a message into conversation `sessionId` (null: a new one), owing its answer to
   *  `chatId`. Rejects with why it is not in. */
  chat: (text: string, sessionId: string | null, chatId: number) => Promise<ChatSent>;
  /** The conversations a chat can switch to. */
  conversations?: () => Promise<Conversation[]>;
  isConversation?: (sessionId: string) => Promise<boolean>;
  /** The transcript's newest messages, oldest first. */
  messages?: (sessionId: string) => Promise<SessionMessage[]>;
  turnEnded?: (sessionId: string) => Promise<boolean>;
  /** How far the daemon's transcript can be behind a turn's end, in ms. */
  transcriptLagMs?: number;
  /** Durable record of taken updates and unfinished turns. Optional: tests of one
   *  update need no dedupe. */
  inbox?: {
    claim: (updateId: number) => Promise<boolean>;
    begin: (turn: UnfinishedTurn) => Promise<void>;
    finish: (updateId: number) => Promise<void>;
    unfinished: () => Promise<UnfinishedTurn[]>;
  };
  getSession: (chatId: number) => Promise<string | null>;
  /** Null: the next message starts a new conversation. */
  setSession: (chatId: number, sessionId: string | null) => Promise<void>;
  /** Send a message; resolves to the sent message's id (null when unknown). */
  send: (chatId: number, text: string, opts?: SendOptions) => Promise<number | null>;
  /** Best-effort "typing…" chat action; never throws (a failed hint must not stall a reply). */
  typing: (chatId: number) => Promise<void>;
  /** Best-effort message reaction. `emoji === null` removes the reaction. Never throws. */
  react: (chatId: number, messageId: number, emoji: string | null) => Promise<void>;
  /** Best-effort answer to an inline-keyboard press (clears the client spinner). */
  answerCallback: (callbackId: string, text?: string) => Promise<void>;
  /** The native server's session list, already parsed into summaries. */
  sessions: () => Promise<SessionSummary[]>;
  observers: {
    list: (chatId: number) => Promise<string[]>;
    add: (chatId: number, sessionId: string) => Promise<void>;
    remove: (chatId: number, sessionId?: string) => Promise<number>;
    chatsFor: (sessionId: string) => Promise<number[]>;
  };
  outbound: {
    record: (ref: {
      chatId: number;
      messageId: number;
      sessionId: string;
      title: string;
      at: number;
      chat?: boolean;
    }) => Promise<void>;
    lookup: (
      chatId: number,
      messageId: number,
    ) => Promise<Pick<OutboundRef, "sessionId" | "title" | "handoffId" | "info" | "chat"> | null>;
  };
  /** Answer a chain_ask question by closing its handoff; the daemon queues the answer
   *  to the asker. Optional so tests that never answer need not stub it. */
  answer?: (handoffId: string, text: string) => Promise<HandoffResult>;
  /** The Telegram chat a dispatch originated from (dispatch-registry.ts), so a
   *  session event carrying a dispatchId notifies the chat that asked for the
   *  work — observer subscription or not. Null when unknown. */
  originChat: (dispatchId: string) => Promise<number | null>;
  /** The trigger that started a dispatch (cron schedule / GitHub label), so a
   *  session nobody typed says where it came from. Optional — omitted in tests
   *  that don't care. */
  originTrigger?: (dispatchId: string) => Promise<TriggerOrigin | null>;
  /** The agent's latest reply to real work, so a finish ping says what it did; null =
   *  only a context handoff, nothing to tell (session-handoff.ts ownerReply).
   *  Optional — omitted in tests that don't care. */
  lastReply?: (sessionId: string) => Promise<{ text: string; key: string } | null>;
  /** Type text straight into a session's pty (waiting/idle sessions). */
  deliver: (sessionId: string, text: string) => Promise<void>;
  /** Queue text for delivery when the session can take it; resolves with the queued
   *  item ids once the daemon shows them, rejects otherwise. */
  queue: (sessionId: string, texts: string[]) => Promise<string[]>;
  /** Chats owed a session's next answer. Optional — omitted in tests that don't care. */
  awaits?: {
    add: (chatId: number, sessionId: string, itemId?: string) => Promise<void>;
    list: (sessionId?: string) => Promise<AwaitedReply[]>;
    remove: (done: AwaitedReply[]) => Promise<void>;
    queuedIds: (sessionId: string) => Promise<Set<string> | null>;
  };
  /** Press named control keys in a session's terminal (juancode-uigs). Unlike
   *  `deliver`, which bracketed-pastes literal text, these arrive as keystrokes —
   *  the only way to interrupt a turn or answer an arrows-driven permission prompt
   *  from a phone. Throws on an unknown name / an unreachable app. */
  keys: (sessionId: string, names: string[]) => Promise<void>;
  /** Transcribe a Telegram voice/audio file to text (local whisper CLI). Throws on
   *  download or transcription failure so the handler can reply with a clear error. */
  transcribe: (fileId: string) => Promise<string>;
  /** Global pause over the native `/ws` (juancode-tnxx): sleep every live agent at
   *  once, or revive exactly the set the last pause recorded. `supported` is the
   *  endpoint's advertised `globalPause` capability — a core without it is told
   *  about rather than sent a frame nothing answers. `paused` is the last
   *  `pauseState` the endpoint published, null before it has said. */
  pause: {
    supported: () => boolean;
    paused: () => string[] | null;
    all: () => boolean;
    resume: () => boolean;
  };
  /** The daemon's chain book (chains.ts), read-only from the phone. */
  chains: ChainDeps;
  attention?: () => AttentionItem[] | null;
  /** Answer a trust-gate approval (assistant-gate.ts resolve, the same call the HTTP route
   *  makes). Undefined = not pending any more (expired or already answered). */
  approve?: (id: string, decision: "approve" | "always" | "deny") => Approval["state"] | undefined;
  /** The tool and exact args of an approval, for the Details button. */
  approvalArgs?: (id: string) => { tool: string; args: string } | undefined;
  /** Act on a notify_owner Today card from its nudge buttons. */
  nudge?: (itemId: string, action: "done" | "dismiss") => Promise<void>;
  /** Replace a sent message's text and drop its buttons. Best-effort. */
  edit?: (chatId: number, messageId: number, text: string) => Promise<void>;
  /** The owner's chats for approval prompts (same fan-out as sendOwnerText). */
  ownerChats?: () => Promise<number[]>;
  /** Presence-aware routing for observer pings (notify-router.ts). Absent = send now,
   *  which is also what mode=always does. Command replies never go through it. */
  route?: (item: NotifyItem) => Promise<unknown>;
  /** The routed item `key` is handled: edit what it sent to say so (notify-router resolve). */
  resolve?: (key: string) => Promise<void>;
}

const routeNotification = async (deps: TelegramDeps, item: NotifyItem): Promise<void> => {
  if (deps.route) await deps.route(item);
  else await item.send();
};

/** The one router every Telegram producer shares, so presence and quiet hours apply alike.
 *  defaultDeps gives it the bot's edit once a token exists. */
export const notifyRouter = new NotifyRouter(presence);
const routeShared = (item: NotifyItem) => notifyRouter.route(item);

/** Every answered (acknowledged or closed) question to the human clears its ping. The
 *  book is whole on every frame; resolving an untracked or already cleared key is a no-op. */
export async function resolveAnsweredAsks(book: Handoff[], deps: TelegramDeps): Promise<void> {
  for (const h of book) {
    if (h.target.kind === "human" && h.state !== "pending") await deps.resolve?.(askKey(h.id));
  }
}

/** The router key of a chain_ask ping; it resolves when its handoff leaves pending. */
export const askKey = (handoffId: string) => `ask:${handoffId}`;

/** True once the human-targeted handoff is acknowledged or closed (known to this sidecar). */
export const askAnswered = (handoffId: string, book: Handoff[] | null = handoffs()) =>
  book?.some((h) => h.id === handoffId && h.state !== "pending") ?? false;

type NudgeHandler = (itemId: string, action: "done" | "dismiss") => Promise<void>;
let nudgeHandler: NudgeHandler | null = null;
/** index.ts wires this to the Assistant service so nudge buttons can close their card. */
export function setNudgeHandler(fn: NudgeHandler) {
  nudgeHandler = fn;
}

/** The real collaborators, wired to the shared conversations + durable stores. */
function defaultDeps(token: string): TelegramDeps {
  const edit = (chatId: number, messageId: number, text: string) =>
    editMessageText(token, chatId, messageId, text);
  notifyRouter.edit = edit;
  return {
    chat: (text, sessionId, chatId) =>
      sendToConversation(sessionId, fromTelegram(text, chatId), { telegramChatId: chatId }),
    conversations: listConversations,
    isConversation,
    messages: async (id) => (await fetchMessages(id, TURN_WINDOW)).messages,
    turnEnded,
    transcriptLagMs: 1_200, // it reads the CLI files every 500 ms
    inbox: {
      claim: claimUpdate,
      begin: beginTurn,
      finish: finishTurn,
      unfinished: unfinishedTurns,
    },
    getSession: chatBinding,
    setSession: bindChat,
    send: (chatId, text, opts) => sendMessage(token, chatId, text, opts),
    typing: (chatId) => sendChatAction(token, chatId, "typing"),
    react: (chatId, messageId, emoji) => setMessageReaction(token, chatId, messageId, emoji),
    answerCallback: (callbackId, text) => answerCallbackQuery(token, callbackId, text),
    sessions: async () => parseSessionList(await sessionsSnapshot()),
    observers: {
      list: listObserved,
      add: observeSession,
      remove: unobserveSession,
      chatsFor: observerChats,
    },
    outbound: { record: recordOutbound, lookup: lookupOutbound },
    answer: closeHandoff,
    originChat: dispatchOriginChat,
    originTrigger: dispatchTriggerOrigin,
    lastReply: async (id) => ownerReply((await fetchMessages(id, 40)).messages),
    deliver: deliverReply,
    queue: queueMessages,
    awaits: { add: awaitReply, list: awaitedReplies, remove: dropAwaited, queuedIds },
    keys: sendKeys,
    transcribe: makeTranscriber(token),
    pause: {
      supported: supportsGlobalPause,
      paused: pausedSessions,
      all: pauseAllSessions,
      resume: resumeAllSessions,
    },
    chains: defaultChainDeps(),
    attention: () => attention.items,
    approve: (id, decision) => trustGate().resolve(id, decision),
    approvalArgs: (id) => approvalRefs().approval(id),
    nudge: async (itemId, action) => {
      if (!nudgeHandler) throw new Error("Assistant not running");
      await nudgeHandler(itemId, action);
    },
    edit,
    ownerChats: resolveObserverChatIds,
    route: routeShared,
    resolve: (key) => notifyRouter.resolve(key),
  };
}

const HELP_TEXT = [
  "Oracle bot commands:",
  "/sessions — list agent sessions (live state, observe buttons)",
  "/status — your observed sessions right now",
  "/observe <n|id> — get pinged when a session needs input or finishes",
  "/unobserve [n|id] — stop observing one (or all) sessions",
  "/inbox — shared session attention, oldest first",
  "/chains [n|slug|all] — active chains, one chain's members, or every chain",
  "/pauseall — sleep every live agent (frees their RAM, keeps the conversations)",
  "/playall — bring back exactly the sessions /pauseall slept",
  "/chats — your Assistant conversations, the same ones as on the Mac",
  "/chat <n|id> — continue one of them here",
  "/new — start a new conversation",
  "",
  "Anything else goes to your current Assistant conversation. Send a voice note",
  "and it's transcribed (locally) and sent there too. Reply to a session",
  "notification to send your answer into that exact session.",
].join("\n");

/** Handle one update: enforce the allowlist, route commands and session replies,
 *  and send everything else into the chat's Assistant conversation. A message is only
 *  queued for handing over here (`state.lanes`), not awaited. Non-allowed users are ignored (logged, no reply) so the
 *  private bot doesn't announce itself to strangers. */
export async function handleUpdate(
  update: TgUpdate,
  allowed: Set<number>,
  deps: TelegramDeps,
  state: BridgeState = newBridgeState(),
): Promise<void> {
  const callback = parseCallbackQuery(update);
  if (callback) {
    if (!isAllowed(callback.userId, allowed)) {
      console.warn(`telegram: ignoring callback from non-allowed user ${callback.userId}`);
      await deps.answerCallback(callback.callbackId);
      return;
    }
    await handleCallback(callback, deps, state);
    return;
  }

  // A voice note or audio file is transcribed locally, then treated exactly like a
  // typed message to the Oracle (juancode-lr5).
  const voice = parseVoiceMessage(update);
  if (voice) {
    if (!isAllowed(voice.userId, allowed)) {
      console.warn(`telegram: ignoring voice note from non-allowed user ${voice.userId}`);
      return;
    }
    const repliedId = update.message?.reply_to_message?.message_id;
    const about =
      repliedId === undefined ? null : await deps.outbound.lookup(voice.chatId, repliedId);
    const target = about?.chat ? about.sessionId : null;
    const quote = quotedReply(update, target ? null : about);
    await enqueueTurn(
      { ...voice, updateId: update.update_id, text: "(voice message)" },
      deps,
      state,
      (lane, thread) => handleVoiceMessage(voice, quote, deps, state, lane, thread, target),
    );
    return;
  }

  const parsed = parseTextMessage(update);
  if (!parsed) return;
  const { chatId, userId, messageId, replyTo, text } = parsed;

  if (!isAllowed(userId, allowed)) {
    console.warn(`telegram: ignoring message from non-allowed user ${userId}`);
    return;
  }

  // A Telegram-native reply to one of our session-scoped messages routes into that
  // session — never into the Oracle chat (replying is an explicit targeting act). An
  // informational update asked for no reply, so a reply to one is for the Oracle, and a
  // reply to a conversation's answer continues that conversation.
  const ref = replyTo === null ? null : await deps.outbound.lookup(chatId, replyTo);
  if (ref && !ref.info && !ref.chat) {
    await handleSessionReply(chatId, messageId, ref, text, quotedReply(update), deps, state);
    return;
  }

  const command = text.toLowerCase();
  if (command === "/new" || command === "/start") {
    await switchConversation(chatId, null, deps, state);
    await deps.send(
      chatId,
      command === "/start"
        ? "👋 Oracle here. Send a message to start, /sessions to drive agents. /help lists commands."
        : "🆕 Your next message starts a new conversation. /chats goes back to an earlier one.",
    );
    return;
  }
  if (command === "/chats" || command === "/chat" || command.startsWith("/chat ")) {
    await handleChatsCommand(chatId, text.split(/\s+/)[1] ?? "", deps, state);
    return;
  }
  if (command === "/help") {
    await deps.send(chatId, HELP_TEXT);
    return;
  }
  if (command === "/sessions") {
    await handleSessionsCommand(chatId, deps, state);
    return;
  }
  if (command === "/status") {
    await handleStatusCommand(chatId, deps, state);
    return;
  }
  if (command === "/inbox") {
    const items = deps.attention?.();
    const rows = items ? actionableAttention(items) : null;
    const message =
      rows === null
        ? "Attention inbox unavailable."
        : rows.length === 0
          ? "No sessions need attention."
          : "Attention inbox (oldest first):\n" +
            rows
              .map(
                (item) =>
                  `${item.source === "program" ? "program " : ""}${item.kind} — session ${item.sessionId} (item ${item.id})`,
              )
              .join("\n");
    for (const chunk of chunkMessage(message)) await deps.send(chatId, chunk);
    return;
  }
  if (command === "/chains" || command.startsWith("/chains ")) {
    await handleChainsCommand(chatId, text.slice("/chains".length).trim(), deps, state);
    return;
  }
  if (command === "/pauseall") {
    await handlePauseCommand(chatId, deps);
    return;
  }
  if (command === "/playall") {
    await handlePlayCommand(chatId, deps);
    return;
  }
  if (command === "/observe" || command.startsWith("/observe ")) {
    await handleObserveCommand(chatId, text.slice("/observe".length).trim(), deps, state);
    return;
  }
  if (command === "/keys" || command.startsWith("/keys ")) {
    await handleKeysCommand(chatId, text.slice("/keys".length).trim(), deps, state);
    return;
  }
  if (command === "/unobserve" || command.startsWith("/unobserve ")) {
    await handleUnobserveCommand(chatId, text.slice("/unobserve".length).trim(), deps, state);
    return;
  }

  const target = ref?.chat ? ref.sessionId : null;
  const quote = quotedReply(update, target ? null : ref);
  const prompt = text.startsWith("/") ? text : withQuote(quote, text); // a CLI command goes as typed
  await enqueueTurn(
    { updateId: update.update_id, chatId, messageId, text },
    deps,
    state,
    (lane, thread) => handOver(chatId, messageId, prompt, deps, state, lane, thread, target),
  );
}

const logFailure = (what: string) => (e: unknown) =>
  console.error(`telegram ${what} failed:`, e instanceof Error ? e.message : e);

/** Queue a message behind the chat's earlier ones and return once it is recorded. */
async function enqueueTurn(
  { updateId, chatId, messageId, text }: UnfinishedTurn,
  deps: TelegramDeps,
  state: BridgeState,
  run: (lane: ChatLane, thread: OracleThread) => Promise<void>,
): Promise<void> {
  await deps.inbox
    ?.begin({ updateId, chatId, messageId, text: text.slice(0, 200) })
    .catch(logFailure("inbox write"));
  const lane = laneFor(state, chatId);
  const { thread } = lane;
  // One that has to wait says it was received; one handed over now says so itself.
  if (lane.pending > 0 && messageId !== null) void deps.react(chatId, messageId, "👀");
  lane.pending++;
  lane.tail = lane.tail
    .then(() => run(lane, thread))
    .catch(logFailure("message hand-over"))
    .then(async () => {
      lane.pending--;
      await deps.inbox?.finish(updateId).catch(logFailure("inbox write"));
    });
}

/** Tell each chat which of its messages the previous process never finished. They are
 *  not run again: any of them may already have acted. */
async function reportUnfinishedTurns(deps: TelegramDeps): Promise<void> {
  for (const turn of (await deps.inbox?.unfinished()) ?? []) {
    try {
      if (turn.messageId !== null) await deps.react(turn.chatId, turn.messageId, null);
      await deps.send(
        turn.chatId,
        "⚠️ I restarted before finishing this message, so it may be partly done or not " +
          `started. I did not run it again; check, then resend it if you still need it:\n\n${turn.text}`,
      );
      await deps.inbox?.finish(turn.updateId);
    } catch (e) {
      logFailure("unfinished-turn report")(e);
    }
  }
}

/** List the active chains (numbered), every chain with `all`, or show one chain by its
 *  number in the last list or its slug, members grouped by kind with live status. */
async function handleChainsCommand(
  chatId: number,
  arg: string,
  deps: TelegramDeps,
  state: BridgeState,
): Promise<void> {
  try {
    const book = await readBook(deps.chains);
    if (!arg || arg.toLowerCase() === "all") {
      const filter = arg ? "all" : "active";
      state.lastChains.set(
        chatId,
        filterChains(book, filter).map((c) => c.slug),
      );
      const list = chainListText(book, filter);
      const hint = book.length > 0 ? "\n\n/chains <n|slug> shows one." : "";
      await deps.send(
        chatId,
        `🔗 ${filter === "all" ? "Chains" : "Active chains"}\n${list}${hint}`,
      );
      return;
    }
    const last = state.lastChains.get(chatId) ?? filterChains(book, "active").map((c) => c.slug);
    const slug = /^\d+$/.test(arg) ? last[Number(arg) - 1] : arg;
    if (!slug) {
      await deps.send(chatId, `⚠️ No chain #${arg} in the last list. Send /chains to refresh it.`);
      return;
    }
    for (const chunk of chunkMessage(`🔗 ${await chainShowText(deps.chains, slug)}`)) {
      await deps.send(chatId, chunk);
    }
  } catch (e) {
    await deps.send(chatId, `⚠️ ${e instanceof Error ? e.message : String(e)}`);
  }
}

/** Sleep every live agent session from the phone — the remote half of the desktop's
 *  pause button, and the surface you actually want it on: the reason to pause
 *  everything is that you are walking away from the Mac.
 *
 *  The count is read back from the `pauseState` the endpoint publishes rather than
 *  guessed here, so the number in the reply is the set a `/playall` would revive and
 *  not a hope about what the frame did. */
async function handlePauseCommand(chatId: number, deps: TelegramDeps): Promise<void> {
  if (!deps.pause.supported()) {
    await deps.send(chatId, "⚠️ This core has no global pause. Use the desktop button.");
    return;
  }
  const previous = deps.pause.paused();
  const before = previous ?? [];
  if (!deps.pause.all()) {
    await deps.send(chatId, "⚠️ Could not reach the desktop to pause.");
    return;
  }
  const after = await settledPauseState(deps, previous);
  const slept = after.filter((id) => !before.includes(id)).length;
  await deps.send(
    chatId,
    slept === 0
      ? `⏸ Nothing live to pause${after.length ? ` (${after.length} already asleep).` : "."}`
      : `⏸ Paused ${slept} session${slept === 1 ? "" : "s"}. /playall brings ${
          after.length === 1 ? "it" : `all ${after.length}`
        } back.`,
  );
}

/** Revive exactly the set the last pause recorded. */
async function handlePlayCommand(chatId: number, deps: TelegramDeps): Promise<void> {
  if (!deps.pause.supported()) {
    await deps.send(chatId, "⚠️ This core has no global pause. Use the desktop button.");
    return;
  }
  const previous = deps.pause.paused();
  const before = previous ?? [];
  if (before.length === 0) {
    await deps.send(chatId, "▶️ Nothing is paused.");
    return;
  }
  if (!deps.pause.resume()) {
    await deps.send(chatId, "⚠️ Could not reach the desktop to play.");
    return;
  }
  await settledPauseState(deps, previous);
  await deps.send(
    chatId,
    `▶️ Waking ${before.length} session${before.length === 1 ? "" : "s"}. ` +
      "Each one resumes its conversation, so give them a moment.",
  );
}

/** Wait briefly for the endpoint's next `pauseState`, then report what it says.
 *
 *  `pauseAll`/`resumeAll` have no reply of their own — the state frame IS the answer,
 *  the same shape `sleepSession` has — so a reply sent immediately would quote the
 *  set from before the frame landed. Bounded: a slow or silent endpoint costs a
 *  slightly stale count, never a hung command. */
async function settledPauseState(
  deps: TelegramDeps,
  previous: string[] | null,
  timeoutMs = 1500,
): Promise<string[]> {
  const deadline = Date.now() + timeoutMs;
  while (true) {
    const now = deps.pause.paused();
    if (now !== previous) return now ?? [];
    if (Date.now() >= deadline) return now ?? [];
    await new Promise((r) => setTimeout(r, 50));
  }
}

/** Put one message into the chat's conversation (or `target`, the one whose answer it
 *  replies to). 👀 while that happens, 👍 once it is in; anything the sender should know
 *  is said in words. Used by typed text and transcribed voice notes alike. */
async function handOver(
  chatId: number,
  messageId: number | null,
  text: string,
  deps: TelegramDeps,
  state: BridgeState,
  lane: ChatLane,
  thread: OracleThread,
  target: string | null,
): Promise<void> {
  const isCurrent = () => lane.thread === thread;
  const bind = async (sessionId: string) => {
    if (target) return;
    if (isCurrent()) await deps.setSession(chatId, sessionId);
    else thread.resume = sessionId;
  };
  if (messageId !== null) await deps.react(chatId, messageId, "👀");
  await deps.typing(chatId);
  const typingTimer = setInterval(() => void deps.typing(chatId), 4000);
  let sent: ChatSent;
  try {
    const own = isCurrent() ? await deps.getSession(chatId) : thread.resume;
    sent = await deps.chat(text, target ?? own, chatId);
  } catch (e) {
    // A conversation that was started is kept, or every retry would start another.
    if (e instanceof SendProblem && e.sessionId) await bind(e.sessionId);
    if (messageId !== null) await deps.react(chatId, messageId, null);
    await deps.send(chatId, `⚠️ ${e instanceof Error ? e.message : String(e)}`);
    return;
  } finally {
    clearInterval(typingTimer);
  }
  await bind(sent.sessionId);
  if (messageId !== null) await deps.react(chatId, messageId, "👍");
  if (!sent.note) return;
  // A reply to this one, or a tap, answers the prompt the message waits behind.
  const pad = sent.prompt ? { keyboard: [keyPadRow(sent.sessionId)] } : undefined;
  const mid = await deps.send(chatId, sent.note, pad);
  if (pad && mid !== null) {
    const ref = { chatId, messageId: mid, sessionId: sent.sessionId, at: Date.now() };
    await deps.outbound.record({ ...ref, title: "your conversation" });
  }
}

/** Move the chat to another conversation (null: a new one). Messages already accepted
 *  still go to the one they were sent to. */
async function switchConversation(
  chatId: number,
  id: string | null,
  deps: TelegramDeps,
  state: BridgeState,
): Promise<void> {
  const lane = laneFor(state, chatId);
  const old = lane.thread;
  lane.thread = { resume: null };
  if (lane.pending > 0) old.resume = await deps.getSession(chatId);
  await deps.setSession(chatId, id);
}

/** List the Assistant's conversations, or continue the one `selector` names. */
async function handleChatsCommand(
  chatId: number,
  selector: string,
  deps: TelegramDeps,
  state: BridgeState,
): Promise<void> {
  if (selector) return await pickConversation(chatId, selector, deps, state);
  try {
    const list = ((await deps.conversations?.()) ?? []).slice(0, LIST_CAP);
    if (list.length === 0) {
      await deps.send(chatId, "No conversations yet. Send a message to start one.");
      return;
    }
    const current = await deps.getSession(chatId);
    state.lastChats.set(
      chatId,
      list.map((c) => c.id),
    );
    const lines = list.map((c, i) => `${i + 1}. ${c.id === current ? "✓ " : ""}${c.title}`);
    const keyboard = buttonRows(list.map((c, i) => ({ text: `${i + 1}`, data: `c:${c.id}` })));
    await deps.send(chatId, `💬 Conversations\n${lines.join("\n")}`, { keyboard });
  } catch (e) {
    await deps.send(chatId, `⚠️ ${e instanceof Error ? e.message : String(e)}`);
  }
}

async function pickConversation(
  chatId: number,
  selector: string,
  deps: TelegramDeps,
  state: BridgeState,
): Promise<void> {
  try {
    const list = (await deps.conversations?.()) ?? [];
    const id = /^\d{1,3}$/.test(selector)
      ? state.lastChats.get(chatId)?.[Number(selector) - 1]
      : selector;
    const found = id ? list.filter((c) => c.id.startsWith(id)) : [];
    if (found.length !== 1) {
      await deps.send(chatId, `No conversation matches “${selector}”. /chats lists them.`);
      return;
    }
    await switchConversation(chatId, found[0]!.id, deps, state);
    await deps.send(chatId, `💬 Continuing “${found[0]!.title}”. Your next message goes there.`);
  } catch (e) {
    await deps.send(chatId, `⚠️ ${e instanceof Error ? e.message : String(e)}`);
  }
}

/** Transcribe a voice/audio note locally and feed the transcript to the Oracle as if
 *  it had been typed (juancode-lr5). The 👀/typing indicator covers the (slow) download
 *  + whisper step. The transcript is echoed back (🎙️) so a mistranscription is visible
 *  before Oracle acts on it. Over-long notes, transcription failures, and empty speech
 *  each end the turn with a clear reply; the session is left untouched so the user can
 *  simply try again. */
async function handleVoiceMessage(
  voice: NonNullable<ReturnType<typeof parseVoiceMessage>>,
  quote: string | null,
  deps: TelegramDeps,
  state: BridgeState,
  lane: ChatLane,
  thread: OracleThread,
  target: string | null,
): Promise<void> {
  const { chatId, messageId, durationSec } = voice;

  if (durationSec !== null && durationSec > MAX_AUDIO_SECONDS) {
    await deps.send(
      chatId,
      `⚠️ That audio is too long to transcribe (limit ${Math.floor(MAX_AUDIO_SECONDS / 60)} min). ` +
        "Send a shorter note or type it out.",
    );
    return;
  }

  if (messageId !== null) await deps.react(chatId, messageId, "👀");
  await deps.typing(chatId);
  const typingTimer = setInterval(() => void deps.typing(chatId), 4000);

  let transcript: string;
  try {
    transcript = (await deps.transcribe(voice.fileId)).trim();
  } catch (e) {
    console.error("telegram: transcription failed:", e instanceof Error ? e.message : e);
    await deps.send(
      chatId,
      "⚠️ Couldn't transcribe that voice message. Please try again or type it out.",
    );
    return;
  } finally {
    clearInterval(typingTimer);
    if (messageId !== null) await deps.react(chatId, messageId, null);
  }

  if (!transcript) {
    await deps.send(chatId, "⚠️ I couldn't make out any speech in that audio.");
    return;
  }

  // Show what was heard, then feed it to the Oracle exactly as if it had been typed.
  await deps.send(chatId, `🎙️ ${transcript}`);
  const prompt = withQuote(quote, transcript);
  await handOver(chatId, messageId, prompt, deps, state, lane, thread, target);
}

// ── Session commands ─────────────────────────────────────────────────────────

/** Fetch + order sessions, tolerating the native app being down with a clear
 *  message to the chat. Returns null after messaging on failure. */
async function fetchOrdered(chatId: number, deps: TelegramDeps): Promise<SessionSummary[] | null> {
  try {
    return orderSessions(await deps.sessions());
  } catch (e) {
    await deps.send(chatId, `⚠️ ${e instanceof Error ? e.message : String(e)}`);
    return null;
  }
}

async function handleSessionsCommand(
  chatId: number,
  deps: TelegramDeps,
  state: BridgeState,
): Promise<void> {
  const ordered = await fetchOrdered(chatId, deps);
  if (!ordered) return;
  const list = ordered.slice(0, LIST_CAP);
  if (list.length === 0) {
    await deps.send(chatId, "No sessions right now. Ask the Oracle to dispatch one.");
    return;
  }
  const observed = new Set(await deps.observers.list(chatId));
  state.lastList.set(
    chatId,
    list.map((s) => s.id),
  );
  const lines = list.map((s, i) =>
    formatSessionLine(i + 1, s, state.activity.get(s.id), observed.has(s.id)),
  );
  const more = ordered.length > list.length ? `\n…and ${ordered.length - list.length} more` : "";
  const keyboard = buttonRows(
    list.map((s, i) =>
      observed.has(s.id)
        ? { text: `✓${i + 1}`, data: `u:${s.id}` }
        : { text: `👁${i + 1}`, data: `o:${s.id}` },
    ),
  );
  await deps.send(chatId, lines.join("\n") + more, { keyboard });
}

async function handleStatusCommand(
  chatId: number,
  deps: TelegramDeps,
  state: BridgeState,
): Promise<void> {
  const observedIds = await deps.observers.list(chatId);
  if (observedIds.length === 0) {
    await deps.send(chatId, "You're not observing any sessions. /sessions to pick some.");
    return;
  }
  const ordered = await fetchOrdered(chatId, deps);
  if (!ordered) return;
  const byId = new Map(ordered.map((s) => [s.id, s]));
  state.lastList.set(chatId, observedIds);
  const lines = observedIds.map((id, i) => {
    const s = byId.get(id);
    if (!s) return `${i + 1}. ❔ ${id.slice(0, 8)} (gone — /unobserve ${i + 1})`;
    return formatSessionLine(i + 1, s, state.activity.get(id), false);
  });
  const keyboard = buttonRows(
    observedIds.map((id, i) => ({ text: `🚫${i + 1}`, data: `u:${id}` })),
  );
  await deps.send(chatId, `Observing ${observedIds.length}:\n` + lines.join("\n"), { keyboard });
}

async function handleObserveCommand(
  chatId: number,
  selector: string,
  deps: TelegramDeps,
  state: BridgeState,
): Promise<void> {
  if (!selector) {
    await deps.send(chatId, "Usage: /observe <n|id> — n from the last /sessions list.");
    return;
  }
  const ordered = await fetchOrdered(chatId, deps);
  if (!ordered) return;
  const id = resolveSelector(selector, ordered, state.lastList.get(chatId));
  if (!id) {
    await deps.send(chatId, `No session matches “${selector}”. /sessions to list them.`);
    return;
  }
  await deps.observers.add(chatId, id);
  const s = ordered.find((x) => x.id === id);
  const name = s ? `${s.title} — ${projectName(s.cwd)}` : id.slice(0, 8);
  await deps.send(
    chatId,
    `👁 Observing ${name}. I'll ping you here when it needs input or finishes.`,
  );
}

async function handleUnobserveCommand(
  chatId: number,
  selector: string,
  deps: TelegramDeps,
  state: BridgeState,
): Promise<void> {
  if (!selector || selector.toLowerCase() === "all") {
    const removed = await deps.observers.remove(chatId);
    await deps.send(
      chatId,
      removed > 0
        ? `🚫 Stopped observing ${removed} session(s).`
        : "You weren't observing anything.",
    );
    return;
  }
  // Resolve against the durable observed list too, so an exited/gone session can
  // still be unobserved by its /status index or id prefix.
  const observedIds = await deps.observers.list(chatId);
  let id: string | null = null;
  if (/^\d+$/.test(selector)) {
    const last = state.lastList.get(chatId);
    const ids = last && last.length > 0 ? last : observedIds;
    const n = Number(selector);
    id = n >= 1 && n <= ids.length ? ids[n - 1]! : null;
  } else {
    const matches = observedIds.filter((x) => x === selector || x.startsWith(selector));
    id = matches.length === 1 ? matches[0]! : null;
  }
  if (!id) {
    await deps.send(chatId, `No observed session matches “${selector}”. /status to list them.`);
    return;
  }
  const removed = await deps.observers.remove(chatId, id);
  await deps.send(
    chatId,
    removed > 0 ? "🚫 Stopped observing it." : "You weren't observing that one.",
  );
}

// ── Control-key pad (juancode-uigs) ──────────────────────────────────────────
// The tap that makes a stopped session reachable. Replying to a notification types
// text, which is pasted literally, so before this a permission prompt — the thing
// claude stops on, driven by arrows and Enter — could not be answered from a phone at
// all, and a runaway agent could not be interrupted.
//
// Five buttons, one row: the vocabulary is 35 names and a phone is not where you pick
// from 35. The names are the wire's own (keys.ts / the cores' tables), never bytes.

/** The keys worth a tap, in the order a thumb wants them. */
const KEY_PAD: { text: string; key: string }[] = [
  { text: "Esc", key: "Escape" },
  { text: "⌃C", key: "C-c" },
  { text: "↑", key: "Up" },
  { text: "↓", key: "Down" },
  { text: "⏎", key: "Enter" },
];

/** The pad as a one-row inline keyboard for `sessionId`.
 *
 *  `k:<key>:<sessionId>` stays inside Telegram's 64-byte callback_data limit: the
 *  longest key name here is 6 characters and a session id is a 36-character uuid. */
export function keyPadRow(sessionId: string): InlineButton[] {
  return KEY_PAD.map((b) => ({ text: b.text, data: `k:${b.key}:${sessionId}` }));
}

/** Post a standalone keypad for a session, so one can be reached without waiting for
 *  a notification to arrive first. */
async function handleKeysCommand(
  chatId: number,
  selector: string,
  deps: TelegramDeps,
  state: BridgeState,
): Promise<void> {
  if (!selector) {
    await deps.send(chatId, "Usage: /keys <n|id> — n from the last /sessions list.");
    return;
  }
  const ordered = await fetchOrdered(chatId, deps);
  if (!ordered) return;
  const id = resolveSelector(selector, ordered, state.lastList.get(chatId));
  if (!id) {
    await deps.send(chatId, `No session matches “${selector}”. /sessions to list them.`);
    return;
  }
  const s = ordered.find((x) => x.id === id);
  const name = s ? `${s.title} — ${projectName(s.cwd)}` : id.slice(0, 8);
  const mid = await deps.send(chatId, `⌨️ ${name}\nTap a key. ↩️ Reply to this message to type.`, {
    keyboard: [keyPadRow(id)],
  });
  // Recorded like a notification so a Telegram-native reply to the pad types into the
  // same session the buttons drive.
  if (mid !== null) {
    await deps.outbound.record({
      chatId,
      messageId: mid,
      sessionId: id,
      title: s?.title ?? id.slice(0, 8),
      at: Date.now(),
    });
  }
}

/** Chunk one flat button list into keyboard rows of up to 5. */
function buttonRows(buttons: InlineButton[], perRow = 5): InlineButton[][] {
  const rows: InlineButton[][] = [];
  for (let i = 0; i < buttons.length; i += perRow) rows.push(buttons.slice(i, i + perRow));
  return rows;
}

// ── Inline-keyboard presses ──────────────────────────────────────────────────

async function handleCallback(
  cb: { callbackId: string; chatId: number; userId: number; data: string },
  deps: TelegramDeps,
  state: BridgeState,
): Promise<void> {
  const sep = cb.data.indexOf(":");
  const op = sep === -1 ? cb.data : cb.data.slice(0, sep);
  const rest = sep === -1 ? "" : cb.data.slice(sep + 1);
  // `k:<key>:<sessionId>` carries a key between the op and the id; `o:` / `u:` do not.
  if (op === "a" || op === "n") {
    await handleAssistantCallback(cb, op, rest, deps);
    return;
  }
  const keySep = op === "k" ? rest.indexOf(":") : -1;
  if (op === "c") {
    await pickConversation(cb.chatId, rest, deps, state);
    await deps.answerCallback(cb.callbackId);
    return;
  }
  const keyName = keySep === -1 ? "" : rest.slice(0, keySep);
  const sessionId = op === "k" ? rest.slice(keySep + 1) : rest;
  if (!sessionId || (op !== "o" && op !== "u" && op !== "k")) {
    await deps.answerCallback(cb.callbackId);
    return;
  }
  if (op === "k") {
    // Validated before the send so a malformed callback_data (a truncated button, an
    // old message from a build with a different pad) says so instead of typing its own
    // name into the agent's prompt box.
    const bad = unknownKey([keyName]);
    if (bad !== null) {
      await deps.answerCallback(cb.callbackId, unknownKeyMessage(bad).slice(0, 190));
      return;
    }
    try {
      await deps.keys(sessionId, [keyName]);
      await deps.answerCallback(cb.callbackId, `⌨️ ${keyName}`);
    } catch (e) {
      await deps.answerCallback(cb.callbackId, `Failed: ${e instanceof Error ? e.message : e}`);
    }
    return;
  }
  try {
    if (op === "o") {
      await deps.observers.add(cb.chatId, sessionId);
      await deps.answerCallback(cb.callbackId, "👁 Observing — I'll ping you here.");
    } else {
      const removed = await deps.observers.remove(cb.chatId, sessionId);
      await deps.answerCallback(
        cb.callbackId,
        removed > 0 ? "🚫 Stopped observing." : "Wasn't observing that one.",
      );
    }
    // De-dup memory is per subscription; a fresh observe should notify afresh.
    state.lastNotified.delete(`${cb.chatId}:${sessionId}`);
  } catch (e) {
    await deps.answerCallback(cb.callbackId, `Failed: ${e instanceof Error ? e.message : e}`);
  }
}

// ── Assistant approvals and nudges (juancode-ia9j.23) ────────────────────────

const APPROVAL_OPS = { y: "approve", A: "always", n: "deny" } as const;
const NUDGE_OPS = { d: "done", x: "dismiss" } as const;
const OUTCOME: Partial<Record<Approval["state"], string>> = {
  approved: "✅ Approved",
  used: "✅ Approved",
  denied: "❌ Denied",
  expired: "⌛ Expired, not run",
};

/** `a:<y|A|n>:<approvalId>`: a uuid keeps it inside the 64-byte callback_data limit. */
export function approvalKeyboard(id: string): InlineButton[][] {
  return [
    [
      { text: "✅ Approve", data: `a:y:${id}` },
      { text: "♾ Always", data: `a:A:${id}` },
      { text: "❌ Deny", data: `a:n:${id}` },
    ],
    [{ text: "🔎 Details", data: `a:i:${id}` }],
  ];
}

/** `n:<d|x>:<itemId>`: Done / Dismiss on the notify_owner Today card. */
export function nudgeKeyboard(itemId: string): InlineButton[][] {
  return [
    [
      { text: "✓ Done", data: `n:d:${itemId}` },
      { text: "✕ Dismiss", data: `n:x:${itemId}` },
    ],
  ];
}

export function approvalText(ev: Extract<GateEvent, { type: "pending" }>): string {
  return [
    "🔐 The Assistant wants to:",
    ev.approval.summary,
    ev.reason ? `Why: ${ev.reason}` : null,
    `Asked because: ${ev.why}`,
  ]
    .filter(Boolean)
    .join("\n");
}

/** The full call for the Details button, cut to fit one Telegram message. */
export function approvalDetails(tool: string, args: string): string {
  let pretty = args;
  try {
    pretty = JSON.stringify(JSON.parse(args), null, 2);
  } catch {
    // keep the raw text
  }
  const max = TELEGRAM_MAX_CHARS - 200;
  return `🔎 ${tool}\n${pretty.length > max ? `${pretty.slice(0, max)}\n…(truncated)` : pretty}`;
}

async function handleAssistantCallback(
  cb: { callbackId: string; chatId: number },
  op: "a" | "n",
  rest: string,
  deps: TelegramDeps,
): Promise<void> {
  const sep = rest.indexOf(":");
  const code = rest.slice(0, sep);
  const id = rest.slice(sep + 1);
  try {
    if (op === "a" && code === "i") {
      const row = deps.approvalArgs?.(id);
      if (!row) return await deps.answerCallback(cb.callbackId, "No details for that approval.");
      await deps.send(cb.chatId, approvalDetails(row.tool, row.args));
      await deps.answerCallback(cb.callbackId);
    } else if (op === "a") {
      const decision = APPROVAL_OPS[code as keyof typeof APPROVAL_OPS];
      if (!decision || !id || !deps.approve) return await deps.answerCallback(cb.callbackId);
      const state = deps.approve(id, decision);
      await deps.answerCallback(
        cb.callbackId,
        state
          ? `${OUTCOME[state]}${decision === "always" ? " (rule added)" : ""}`
          : "That approval expired or was already answered.",
      );
    } else {
      const action = NUDGE_OPS[code as keyof typeof NUDGE_OPS];
      if (!action || !id || !deps.nudge) return await deps.answerCallback(cb.callbackId);
      await deps.nudge(id, action);
      await deps.answerCallback(cb.callbackId, action === "done" ? "✓ Marked done" : "✕ Dismissed");
    }
  } catch (e) {
    await deps.answerCallback(cb.callbackId, `Failed: ${e instanceof Error ? e.message : e}`);
  }
}

/** Approval prompts sent per approval id, so the outcome can be written over them. */
type SentApprovals = Map<string, { chatId: number; messageId: number; text: string }[]>;

/** Pending → one message with buttons to each owner chat; resolved → edit them all,
 *  whichever surface (phone, Mac, timeout) answered. */
export async function notifyGateEvent(
  ev: GateEvent,
  deps: TelegramDeps,
  sent: SentApprovals,
  store?: ApprovalRefs,
): Promise<void> {
  if (ev.type === "pending") {
    const text = approvalText(ev);
    const id = ev.approval.id;
    const refs: { chatId: number; messageId: number; text: string }[] = [];
    sent.set(id, refs); // deleted on resolve, which is what drops a held prompt
    const send = async () => {
      for (const chatId of (await deps.ownerChats?.()) ?? []) {
        const messageId = await deps
          .send(chatId, text, { keyboard: approvalKeyboard(id) })
          .catch((e) => {
            console.error("telegram approval send failed:", e instanceof Error ? e.message : e);
            return null;
          });
        if (messageId === null) continue;
        refs.push({ chatId, messageId, text });
        try {
          store?.save(id, { chatId, messageId, text });
        } catch (e) {
          console.error("telegram approval ref save failed:", e instanceof Error ? e.message : e);
        }
      }
    };
    await routeNotification(deps, {
      key: `approval:${id}`,
      class: "blocking",
      send,
      summary: { title: "Approval needed", body: ev.approval.summary },
      isResolved: () => !sent.has(id),
    });
    return;
  }
  // Only pending → X emits, so each approval is edited once (approved's later `used` is silent).
  const refs = sent.get(ev.id);
  if (!refs) return;
  sent.delete(ev.id);
  if ((await editPrompts(deps, refs, ev.state)) === refs.length) store?.remove(ev.id);
  // Also retries prompts whose edit failed earlier (a dropped connection), now or at a restart.
  if (store) await reconcileApprovalPrompts(deps, store);
}

/** Writes the outcome over each prompt (dropping its buttons); returns how many edits landed. */
async function editPrompts(deps: TelegramDeps, refs: ApprovalRef[], state: string) {
  let done = 0;
  for (const r of refs) {
    try {
      await deps.edit?.(
        r.chatId,
        r.messageId,
        `${r.text}\n\n${OUTCOME[state as Approval["state"]] ?? state}`,
      );
      done++;
    } catch (e) {
      console.warn("telegram approval prompt edit failed:", e instanceof Error ? e.message : e);
    }
  }
  return done;
}

/** After a restart the gate has expired every approval nobody was waiting on, silently: write
 *  the outcome over each prompt we still hold a ref for, which also drops its buttons. A ref
 *  is dropped only once its edits landed, so a failed edit is retried on the next call. */
export async function reconcileApprovalPrompts(deps: TelegramDeps, store: ApprovalRefs) {
  const byApproval = new Map<string, ApprovalRef[]>();
  for (const { approvalId, ref } of store.all())
    byApproval.set(approvalId, [...(byApproval.get(approvalId) ?? []), ref]);
  for (const [approvalId, refs] of byApproval) {
    const state = store.approval(approvalId)?.state ?? "expired"; // pruned = long over
    if (state === "pending") continue;
    if ((await editPrompts(deps, refs, state)) === refs.length) store.remove(approvalId);
  }
}

// ── Reply-to-notification → session injection ────────────────────────────────

/** Route a Telegram-native reply into the session its target message was about. */
async function handleSessionReply(
  chatId: number,
  messageId: number | null,
  ref: Pick<OutboundRef, "sessionId" | "title" | "handoffId">,
  text: string,
  quote: string | null,
  deps: TelegramDeps,
  state: BridgeState,
): Promise<void> {
  if (ref.handoffId && deps.answer) {
    await answerQuestion(chatId, messageId, ref.handoffId, ref.title, text, deps);
    return;
  }
  const activity = state.activity.get(ref.sessionId);
  const list = await deps.sessions().catch(() => undefined);
  const session = list && (list.find((s) => s.id === ref.sessionId) ?? null);
  if (notRunning(session)) {
    await deps.send(
      chatId,
      `⚠️ Not sent: “${ref.title}” is not running. Resume it, then send again.`,
    );
    return;
  }
  // The answer to an open prompt, or a reply to the /keys pad (⌨️), is typed straight
  // in: the queue holds text back while a prompt is open. Those and CLI commands go
  // without the quote.
  const pad = quote?.includes("\n> ⌨️ ") === true;
  const typed = activity === "waiting_input" || (pad && activity !== "busy");
  const raw = typed || pad || text.startsWith("/");
  const prompt = raw ? text : withQuote(quote, text);
  let itemId: string | undefined;
  try {
    if (typed) await deps.deliver(ref.sessionId, prompt);
    else [itemId] = await deps.queue(ref.sessionId, [prompt]);
  } catch (e) {
    await deps.send(
      chatId,
      `⚠️ Couldn't confirm delivery to “${ref.title}”. ${e instanceof Error ? e.message : String(e)}`,
    );
    return;
  }
  // Past this point the message is in: nothing below may read as a failed send.
  // The chat is now waiting on this session's answer; its finish ping must not
  // be deduped against the ping being replied to, even if the busy edge is missed.
  state.lastNotified.delete(`${chatId}:${ref.sessionId}`);
  await deps.awaits?.add(chatId, ref.sessionId, itemId).catch(logFailure("awaited-reply write"));
  if (messageId !== null) await deps.react(chatId, messageId, "👍");
  const confirmation = typed
    ? `✅ Sent to “${ref.title}”. Reply here to send more.`
    : `📥 Queued for “${ref.title}” — ${queuedState(session, activity)}. Reply here to send more.`;
  const mid = await deps.send(chatId, confirmation);
  // The confirmation is itself a session-scoped message: replying to it chains.
  if (mid !== null) {
    await deps.outbound.record({
      chatId,
      messageId: mid,
      sessionId: ref.sessionId,
      title: ref.title,
      at: Date.now(),
    });
  }
}

/** A reply to a chain_ask question closes its handoff with the reply as the answer.
 *  Never typed into the pty directly: the daemon queues it to the asker only for the
 *  close that wins, so a native answer and this reply cannot both land. */
async function answerQuestion(
  chatId: number,
  messageId: number | null,
  handoffId: string,
  title: string,
  text: string,
  deps: TelegramDeps,
): Promise<void> {
  const result = await deps.answer!(handoffId, text).catch(
    (e: unknown): HandoffResult => ({
      ok: false,
      op: "close",
      error: e instanceof Error ? e.message : String(e),
    }),
  );
  if (result.ok) {
    if (messageId !== null) await deps.react(chatId, messageId, "👍");
    await deps.send(chatId, `✅ Answered “${title}” — it gets the answer when it next goes idle.`);
  } else if (result.error === "handoff-closed") {
    await deps.send(chatId, `ℹ️ That question to “${title}” was already answered.`);
  } else {
    await deps.send(chatId, `⚠️ Couldn't answer “${title}”: ${result.error ?? "unknown error"}`);
  }
}

// ── Observer notifications ───────────────────────────────────────────────────

function forgetNotified(state: BridgeState, sessionId: string): void {
  const suffix = `:${sessionId}`;
  for (const key of state.lastNotified.keys()) {
    if (key.endsWith(suffix)) state.lastNotified.delete(key);
  }
}

/**
 * Fan one native activity event out to the chats observing that session — plus,
 * when the event carries a `dispatchId`, the Telegram chat the dispatch
 * originated from (the "your dispatched agent finished / is stuck" back-channel,
 * no /observe needed). A chat that is both origin and observer is notified once.
 * Fires only on genuine, alert-worthy transitions: the server's notificationGate
 * sets `notify`, and `classifyActivity` keeps just needs-input / finished-turn. A
 * per-chat last-kind memory suppresses byte-identical repeats (e.g. after a WS
 * reconnect replays a state). Every non-notify event still lands in the activity
 * cache so /sessions and /status stay accurate. A finish pings once per result: a context
 * handoff turn, or a settle with no new reply, sends nothing.
 *
 * A chat that sent this session a message is owed the answer (juancode-2jso.5): it gets
 * the next finish after delivery, once, past the orchestrator suppression and the router.
 * For an Assistant conversation that is the whole reply, not a ping about it, and the chat
 * also hears about a prompt that holds its answer up.
 */
export async function notifySessionEvent(
  ev: SessionActivityEvent,
  deps: TelegramDeps,
  state: BridgeState,
): Promise<void> {
  state.activity.set(ev.sessionId, ev.state);
  // Leaving waiting_input answers a sent needs-input ping, wherever it was answered.
  if (ev.state !== "waiting_input") await deps.resolve?.(`session:${ev.sessionId}`);
  // A new turn makes the next settle a fresh transition. Without this, every
  // finish after the first was swallowed, including the answer to a reply.
  if (ev.state === "busy") forgetNotified(state, ev.sessionId);
  const kind = classifyActivity(ev.state, ev.notify);
  if (!kind) return;
  // Read first: the daemon types the next queued message only after this idle edge.
  let awaited = kind === "finished" ? await dueReplies(ev.sessionId, deps) : [];
  const chat = await deps.isConversation?.(ev.sessionId).catch(() => false);
  const answered = chat ? awaited.map((a) => a.chatId) : [];
  if (chat && awaited.length) {
    await answerChats(ev.sessionId, awaited, deps, state, true);
    awaited = [];
  }
  // Workers report turn results to their orchestrator; approvals still need the human.
  let suppressed = false;
  if (kind === "finished") {
    const book = deps.chains.book();
    if (book?.some((c) => c.members.some((m) => m.kind === "session" && m.ref === ev.sessionId))) {
      try {
        // Sessions first: without their handoff links, a successor and its
        // predecessor read as two orchestrators and the result goes unheard.
        const sessions = await deps.sessions().catch(() => undefined);
        suppressed = !!decisionOwner(ev.sessionId, book, sessions).owner;
      } catch {
        suppressed = true; // Broken ownership must not silently escalate a worker.
      }
    }
  }
  const asked = [...new Set(awaited.map((a) => a.chatId))];
  const chats: number[] = [];
  if (!suppressed) {
    chats.push(...(await deps.observers.chatsFor(ev.sessionId)));
    if (ev.dispatchId) {
      const origin = await deps.originChat(ev.dispatchId);
      if (origin !== null && !chats.includes(origin)) chats.push(origin);
    }
  }
  if (chat && kind === "needs_input")
    for (const a of (await deps.awaits?.list(ev.sessionId).catch(() => [])) ?? [])
      if (!chats.includes(a.chatId)) chats.push(a.chatId);
  const others = chats.filter((c) => !asked.includes(c) && !answered.includes(c));
  if (others.length === 0 && asked.length === 0) return;

  // Read before routing: a held ping keeps its own result, and a silent one never
  // replaces it. An unreadable transcript still pings, without the reply.
  let reply = "";
  if (kind === "finished" && deps.lastReply) {
    const r = await deps.lastReply(ev.sessionId).catch(() => ({ text: "", key: "" }));
    if (!r || (r.key && state.lastTold.get(ev.sessionId) === r.key)) return;
    if (r.key) state.lastTold.set(ev.sessionId, r.key);
    reply = plainReply(r.text);
  }

  // send() names the session in it, so the Today card says which session (oracle-20h).
  const summary = { title: notifyText(kind), body: "", sessionId: ev.sessionId };
  // Built at send time, so a held ping carries the title as it is when it goes out.
  const send = async (to: number[]): Promise<SentMessage[]> => {
    const sent: SentMessage[] = [];
    // One list fetch per event (only when someone is observing) for title + project.
    let title = ev.sessionId.slice(0, 8);
    let project = "";
    try {
      const s = (await deps.sessions()).find((x) => x.id === ev.sessionId);
      if (s) {
        title = s.title;
        project = projectName(s.cwd);
      }
    } catch {
      // Native app unreachable — notify with the id slice rather than staying silent.
    }

    const header = project ? `${title} — ${project}` : title;
    summary.body = header;
    // A trigger-started session says so: nobody typed it, so "where did this come
    // from" is the first thing the ping has to answer.
    let via = "";
    if (ev.dispatchId && deps.originTrigger) {
      const origin = await deps.originTrigger(ev.dispatchId).catch(() => null);
      if (origin) via = `\n⏱ started by ${origin.detail}`;
    }
    const hint =
      kind === "needs_input"
        ? "↩️ Reply to this message to answer it, or tap a key below."
        : "↩️ Reply to this message to send a follow-up.";
    // Mirror the desktop change badge into the finish ping: "finished its turn,
    // 3 files changed (+120/−44)" when the settled turn left unreviewed changes.
    const badge = kind === "finished" ? changesText(ev.changes) : null;
    const text = `${notifyIcon(kind)} ${header}${via}\n${notifyText(kind)}${badge ? `, ${badge}` : ""}${reply && `\n\n${reply}\n`}\n${hint}`;

    for (const chatId of to) {
      const key = `${chatId}:${ev.sessionId}`;
      if (state.lastNotified.get(key) === kind) continue;
      state.lastNotified.set(key, kind);
      try {
        // A needs-input ping carries the keypad: the prompt it is about is usually
        // claude's own permission prompt, which is arrows + Enter and unanswerable by
        // typing. A finish ping gets none — there is nothing to steer.
        const mid =
          kind === "needs_input"
            ? await deps.send(chatId, text, { keyboard: [keyPadRow(ev.sessionId)] })
            : await deps.send(chatId, text);
        const owed = awaited.filter((a) => a.chatId === chatId);
        if (owed.length) await deps.awaits!.remove(owed).catch(logFailure("awaited-reply clear"));
        if (mid !== null) {
          // Only the keypad ping has something to clear once answered.
          if (kind === "needs_input") sent.push({ chatId, messageId: mid, text });
          await deps.outbound.record({
            chatId,
            messageId: mid,
            sessionId: ev.sessionId,
            title,
            at: Date.now(),
          });
        }
      } catch (e) {
        state.lastTold.delete(ev.sessionId); // not told after all; the next settle may retry
        state.lastNotified.delete(key);
        console.warn("telegram notify failed:", e instanceof Error ? e.message : e);
      }
    }
    return sent;
  };
  // An info ping is dropped at the desk; an answer that was asked for still goes out.
  if (asked.length) await send(asked);
  if (others.length === 0) return;
  await routeNotification(deps, {
    key: `session:${ev.sessionId}`,
    class: kind === "needs_input" ? "blocking" : "info",
    send: () => send(others),
    summary,
    isResolved: () => state.activity.get(ev.sessionId) !== "waiting_input",
  });
}

/** The awaited replies this finish answers: all but those whose message is still queued,
 *  i.e. the turn that just ended is not the one it starts. */
async function dueReplies(sessionId: string, deps: TelegramDeps): Promise<AwaitedReply[]> {
  const all = await deps.awaits?.list(sessionId).catch(() => []);
  if (!all?.length) return [];
  if (!all.some((a) => a.itemId)) return all;
  const queued = await deps.awaits!.queuedIds(sessionId);
  return all.filter((a) => !a.itemId || (queued !== null && !queued.has(a.itemId)));
}

const awaitKey = (a: AwaitedReply) => `${a.chatId}:${a.sessionId}:${a.itemId ?? a.at}`;

/** Send each chat the answer it is owed, once, and clear the record. `live`: the turn just
 *  ended, so a message the transcript shows in other words still gets that turn's reply.
 *  An answer not there yet stays owed; `sweepAwaits` finds it. */
async function answerChats(
  sessionId: string,
  owed: AwaitedReply[],
  deps: TelegramDeps,
  state: BridgeState,
  live = false,
  stopped = false,
): Promise<void> {
  const mine = owed.filter((a) => !state.answering.has(awaitKey(a)));
  for (const a of mine) state.answering.add(awaitKey(a));
  try {
    if (live) await new Promise((r) => setTimeout(r, deps.transcriptLagMs ?? 0));
    // Whoever held the claim before may have answered since `owed` was read.
    const still = new Set((await deps.awaits!.list(sessionId)).map(awaitKey));
    const messages = (await deps.messages?.(sessionId)) ?? [];
    const session = (await deps.sessions().catch(() => [])).find((s) => s.id === sessionId);
    const title = session?.title ?? sessionId.slice(0, 8);
    const sent = new Set<string>();
    for (const a of mine) {
      if (!still.has(awaitKey(a))) continue;
      const turn = a.text === undefined ? null : answeringTurn(messages, { ...a, text: a.text });
      const last = turn && (stopped ? turn.findLast((m) => m.role === "assistant") : null);
      let answer = last ?? (turn && finalMessage(turn));
      if (!turn && (live || a.text === undefined)) {
        const latest = finalMessage(messages);
        if (latest && (latest.atMs ?? 0) >= a.at) answer = latest;
      }
      if (!answer) {
        if (!stopped) continue;
        const why = `⚠️ “${title}” stopped before it answered your message. It may be partly done: check, then send again to go on.`;
        await deps.send(a.chatId, why);
      } else if (!sent.has(`${a.chatId}:${answer.seq}`)) {
        // Two messages answered by one turn get one reply.
        sent.add(`${a.chatId}:${answer.seq}`);
        const current = (await deps.getSession(a.chatId)) === sessionId;
        const body = answer.text.replace(/\*\*/g, "").replace(/^#+ /gm, "").trim();
        for (const chunk of chunkMessage(current ? body : `💬 ${title}\n\n${body}`)) {
          const messageId = await deps.send(a.chatId, chunk);
          if (messageId === null) continue;
          const ref = { chatId: a.chatId, messageId, sessionId, title, at: Date.now() };
          await deps.outbound.record({ ...ref, chat: true }).catch(logFailure("outbound write"));
        }
      }
      await deps.awaits!.remove([a]).catch(logFailure("awaited-reply clear"));
    }
  } finally {
    for (const a of mine) state.answering.delete(awaitKey(a));
  }
}

/** How long a sent message is left to the live path before the sweep looks for it. */
const SWEEP_AFTER_MS = 10_000;

/** Find the answers the live path missed: the turn ended while the sidecar was down, the
 *  transcript was behind, Telegram was unreachable, or the session stopped mid-turn. */
export async function sweepAwaits(
  deps: TelegramDeps,
  state: BridgeState,
  now: number = Date.now(),
): Promise<void> {
  const all = ((await deps.awaits?.list()) ?? []).filter((a) => now - a.at >= SWEEP_AFTER_MS);
  if (all.length === 0) return;
  const rows = await deps.sessions(); // unreachable: throws, and the next sweep tries again
  for (const sessionId of new Set(all.map((a) => a.sessionId))) {
    const session = rows.find((s) => s.id === sessionId);
    const owed = all.filter((a) => a.sessionId === sessionId);
    if (!session) {
      await deps.awaits!.remove(owed);
      continue;
    }
    const stopped = notRunning(session);
    // Unknown after a restart, until the session next changes: ask its transcript.
    const activity = state.activity.get(sessionId);
    const quiet = activity
      ? activity === "idle"
      : stopped || (await deps.turnEnded?.(sessionId).catch(() => false));
    if (!stopped && !quiet) continue;
    const chat = !!(await deps.isConversation?.(sessionId).catch(() => false));
    const queued = await deps.awaits!.queuedIds(sessionId);
    if (!queued) continue;
    const waiting = owed.filter((a) => a.itemId && queued.has(a.itemId));
    if (stopped && chat)
      for (const a of waiting) {
        if (state.toldHeld.has(awaitKey(a))) continue;
        state.toldHeld.add(awaitKey(a));
        await deps
          .send(
            a.chatId,
            `⏸ “${session.title}” is not running, so your message is still waiting. Send another message, or open it on the Mac, to wake it.`,
          )
          .catch(logFailure("held notice"));
      }
    await answerChats(
      sessionId,
      owed.filter((a) => !waiting.includes(a)),
      deps,
      state,
      false,
      stopped && chat,
    ).catch(logFailure("awaited answer"));
  }
}

/** How much of the agent's last reply a finish ping carries (Telegram caps a message at 4096). */
const REPLY_CHARS = 1500;

/** A reply as plain phone text: Telegram gets no parse_mode, so markdown marks would show,
 *  and a "done" RESULT block repeats the prose above it for the dispatcher. */
function plainReply(text: string): string {
  const block = extractResultBlock(text) ?? "";
  const at = /^status:\s*done\b/im.test(block) ? text.lastIndexOf(block) : -1;
  let t = at > 0 ? text.slice(0, at) : text;
  t = t.replace(/\*\*/g, "").replace(/^#+ /gm, "").trim();
  return t.length > REPLY_CHARS ? `${t.slice(0, REPLY_CHARS)}…` : t;
}

/** How long a chat is left alone about one session after a stuck advisory. */
export const STUCK_COOLDOWN_MS = 15 * 60 * 1000;

/**
 * Relay one stuck-session advisory (juancode-1vo0) to the chats observing that
 * session, plus the chat a dispatch came from.
 *
 * The daemon has already decided to do nothing about it — no kill, no input, no
 * change to the session at all — so this is the entire user-visible effect of the
 * detector, and the message says what was observed rather than what to do. The reply
 * hint is the usual one: steering is the human's, exactly as it is for a needs-input
 * ping, and nothing here or upstream writes into the prompt box.
 */
export async function notifyStuckEvent(
  ev: SessionStuckEvent,
  deps: TelegramDeps,
  state: BridgeState,
  now: number = Date.now(),
): Promise<void> {
  const chats = [...(await deps.observers.chatsFor(ev.sessionId))];
  if (ev.dispatchId) {
    const origin = await deps.originChat(ev.dispatchId);
    if (origin !== null && !chats.includes(origin)) chats.push(origin);
  }
  // No chat still routes: the Mac banners it (notice) whoever observes the session.
  const undelivered = ev.kind === "undelivered";
  if (undelivered) {
    for (const a of (await deps.awaits?.list(ev.sessionId)) ?? [])
      if (!chats.includes(a.chatId)) chats.push(a.chatId);
  }

  const send = async () => {
    if (chats.length === 0) return;
    let title = ev.sessionId.slice(0, 8);
    let project = "";
    try {
      const s = (await deps.sessions()).find((x) => x.id === ev.sessionId);
      if (s) {
        title = s.title;
        project = projectName(s.cwd);
      }
    } catch {
      // Native app unreachable — advise with the id slice rather than staying silent.
    }
    const header = project ? `${title} — ${project}` : title;
    const text = `${undelivered ? "📭" : "🔁"} ${header}\n${ev.advice}\n↩️ Reply to this message to steer it, or tap a key below.`;

    for (const chatId of chats) {
      const key = `${chatId}:${ev.sessionId}`;
      // A lost message is one event, not a condition that repeats, so no cooldown hides it.
      if (!undelivered) {
        const last = state.lastStuck.get(key);
        if (last !== undefined && now - last < STUCK_COOLDOWN_MS) continue;
        state.lastStuck.set(key, now);
      }
      try {
        // The pad, because a session going in circles is the case ⌃C exists for — and
        // the advisory is read-only, so the human's tap is the only thing that acts.
        const mid = await deps.send(chatId, text, { keyboard: [keyPadRow(ev.sessionId)] });
        if (mid !== null) {
          await deps.outbound.record({
            chatId,
            messageId: mid,
            sessionId: ev.sessionId,
            title,
            at: now,
          });
        }
      } catch (e) {
        console.warn("telegram stuck notify failed:", e instanceof Error ? e.message : e);
      }
    }
  };
  await routeNotification(deps, {
    key: `stuck:${ev.sessionId}`,
    class: undelivered ? "blocking" : "info",
    send,
    // The daemon retired the message unsent; a new turn means someone took over at the Mac.
    isResolved: () => state.activity.get(ev.sessionId) === "busy",
    notice: {
      title: undelivered ? "Message not delivered" : "Going in circles",
      body: ev.advice,
      sessionId: ev.sessionId,
    },
  });
}

/**
 * Relay one cost/context threshold crossing (juancode-lncw) to the chats observing
 * that session, plus the chat a dispatch came from.
 *
 * Read-only, like the stuck advisory: nothing here compacts a conversation, pauses a
 * session or caps anything. It exists so a session that is about to hit a context
 * wall — or has quietly run past a spend cap — says so before the wall, instead of
 * the human finding out from a mid-task compaction.
 *
 * The latch (`state.usageLatch`) is what makes this once-per-crossing rather than
 * once-per-poll, so there is no cooldown clock here: a second message for the same
 * session only happens if it genuinely left the band and came back.
 */
export async function notifyUsageSample(
  sample: SessionUsageSample,
  deps: TelegramDeps,
  state: BridgeState,
  now: number = Date.now(),
): Promise<void> {
  const alert = state.usageLatch.consider(sample);
  if (!alert) return;

  const chats = [...(await deps.observers.chatsFor(sample.sessionId))];
  if (alert.dispatchId) {
    const origin = await deps.originChat(alert.dispatchId);
    if (origin !== null && !chats.includes(origin)) chats.push(origin);
  }

  const send = async () => {
    if (chats.length === 0) return;
    let title = sample.sessionId.slice(0, 8);
    let project = "";
    try {
      const s = (await deps.sessions()).find((x) => x.id === sample.sessionId);
      if (s) {
        title = s.title;
        project = projectName(s.cwd);
      }
    } catch {
      // Native app unreachable — warn with the id slice rather than staying silent.
    }
    const header = project ? `${title} — ${project}` : title;
    const text = `${header}\n${usageAlertLine(alert)}\n↩️ Reply to this message to steer it.`;

    for (const chatId of chats) {
      try {
        const mid = await deps.send(chatId, text);
        if (mid !== null) {
          await deps.outbound.record({
            chatId,
            messageId: mid,
            sessionId: sample.sessionId,
            title,
            at: now,
          });
        }
      } catch (e) {
        console.warn("telegram usage notify failed:", e instanceof Error ? e.message : e);
      }
    }
  };
  await routeNotification(deps, {
    key: `usage:${sample.sessionId}`,
    class: "info",
    send,
    notice: { title: "Usage", body: usageAlertLine(alert), sessionId: sample.sessionId },
  });
}

// ── Telegram HTTP API ────────────────────────────────────────────────────────

const apiBase = (token: string) => `https://api.telegram.org/bot${token}`;

/** Send a plain-text message (no parse_mode → no Markdown/HTML escaping pitfalls),
 *  optionally with an inline keyboard. Resolves to the sent message id (null when
 *  Telegram's response doesn't carry one). */
async function sendMessage(
  token: string,
  chatId: number,
  text: string,
  opts?: SendOptions,
): Promise<number | null> {
  // Every outgoing message (session events, dispatch relay, owner text) names its tickets;
  // over Telegram's 4096-char cap the original goes instead.
  const named = await withTicketTitles(text);
  const body: Record<string, unknown> = {
    chat_id: chatId,
    text: named.length <= 4096 ? named : text,
  };
  if (opts?.keyboard && opts.keyboard.length > 0) {
    body.reply_markup = {
      inline_keyboard: opts.keyboard.map((row) =>
        row.map((b) => ({ text: b.text, callback_data: b.data })),
      ),
    };
  }
  const res = await fetch(`${apiBase(token)}/sendMessage`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify(body),
  });
  if (!res.ok) {
    const detail = await res.text().catch(() => "");
    throw new Error(`telegram sendMessage ${res.status}: ${detail.slice(0, 200)}`);
  }
  const data = (await res.json().catch(() => null)) as {
    result?: { message_id?: unknown };
  } | null;
  const mid = data?.result?.message_id;
  return typeof mid === "number" ? mid : null;
}

/** Best-effort "typing…" chat action. Swallows failures: a missing typing hint must
 *  never stall or fail the actual reply. Telegram auto-clears it after ~5s or when we
 *  send a message, so there's nothing to undo. */
async function sendChatAction(token: string, chatId: number, action: string): Promise<void> {
  try {
    const res = await fetch(`${apiBase(token)}/sendChatAction`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ chat_id: chatId, action }),
    });
    if (!res.ok) {
      const detail = await res.text().catch(() => "");
      console.warn(`telegram sendChatAction ${res.status}: ${detail.slice(0, 200)}`);
    }
  } catch (e) {
    console.warn("telegram sendChatAction failed:", e instanceof Error ? e.message : e);
  }
}

/** Best-effort message reaction. `emoji === null` clears the reaction (empty array).
 *  Swallows failures (e.g. an emoji the chat disallows) — a decorative hint must never
 *  break message handling. */
async function setMessageReaction(
  token: string,
  chatId: number,
  messageId: number,
  emoji: string | null,
): Promise<void> {
  const reaction = emoji ? [{ type: "emoji", emoji }] : [];
  try {
    const res = await fetch(`${apiBase(token)}/setMessageReaction`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ chat_id: chatId, message_id: messageId, reaction }),
    });
    if (!res.ok) {
      const detail = await res.text().catch(() => "");
      console.warn(`telegram setMessageReaction ${res.status}: ${detail.slice(0, 200)}`);
    }
  } catch (e) {
    console.warn("telegram setMessageReaction failed:", e instanceof Error ? e.message : e);
  }
}

/** Best-effort acknowledgement of an inline-keyboard press. `text` shows as a small
 *  toast on the phone. Swallows failures — an unacked spinner times out on its own. */
/** Text edit; omitting reply_markup removes the inline keyboard. Throws when it may succeed
 *  on a retry (network, 429, 5xx), so callers holding a persisted ref keep it. */
async function editMessageText(
  token: string,
  chatId: number,
  messageId: number,
  text: string,
): Promise<void> {
  const res = await fetch(`${apiBase(token)}/editMessageText`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ chat_id: chatId, message_id: messageId, text }),
    signal: AbortSignal.timeout(15_000),
  });
  if (!res.ok) {
    const detail = await res.text().catch(() => "");
    // 429/5xx may pass; any other 4xx (gone, not modified) never will, so it counts as done.
    if (res.status === 429 || res.status >= 500)
      throw new Error(`editMessageText ${res.status}: ${detail.slice(0, 200)}`);
    console.warn(`telegram editMessageText ${res.status}: ${detail.slice(0, 200)}`);
  }
}

async function answerCallbackQuery(
  token: string,
  callbackId: string,
  text?: string,
): Promise<void> {
  try {
    const res = await fetch(`${apiBase(token)}/answerCallbackQuery`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ callback_query_id: callbackId, ...(text ? { text } : {}) }),
    });
    if (!res.ok) {
      const detail = await res.text().catch(() => "");
      console.warn(`telegram answerCallbackQuery ${res.status}: ${detail.slice(0, 200)}`);
    }
  } catch (e) {
    console.warn("telegram answerCallbackQuery failed:", e instanceof Error ? e.message : e);
  }
}

/** One long-poll `getUpdates` call (timeout=50s server-side), scoped to message +
 *  inline-keyboard updates. Returns the updates array (possibly empty). */
async function getUpdates(token: string, offset: number): Promise<TgUpdate[]> {
  const url = `${apiBase(token)}/getUpdates?timeout=50&offset=${offset}&allowed_updates=${encodeURIComponent(
    '["message","callback_query"]',
  )}`;
  const res = await fetch(url, { signal: AbortSignal.timeout(60_000) });
  if (!res.ok) throw new Error(`telegram getUpdates ${res.status}`);
  const data = (await res.json()) as { ok?: boolean; result?: unknown };
  if (!data.ok || !Array.isArray(data.result)) return [];
  return data.result as TgUpdate[];
}

/** Background long-poll loop: drain updates and isolate per-update failures so one bad
 *  message can't stall the loop. The offset advances, and the id is saved, before an
 *  update is handled: Telegram only learns the offset on the next poll, so without the
 *  saved id a crash in between would redeliver a turn that may have acted.
 *  Backs off briefly on a poll error (e.g. transient network/Telegram outage). */
async function pollLoop(
  config: TelegramConfig,
  deps: TelegramDeps,
  state: BridgeState,
  signal: AbortSignal,
): Promise<void> {
  let offset = 0;
  await reportUnfinishedTurns(deps).catch(logFailure("unfinished-turn report"));
  while (!signal.aborted) {
    let updates: TgUpdate[];
    try {
      updates = await getUpdates(config.token, offset);
    } catch (e) {
      if (signal.aborted) return;
      console.error("telegram getUpdates failed:", e instanceof Error ? e.message : e);
      await new Promise((r) => setTimeout(r, 3000));
      continue;
    }
    if (signal.aborted) return; // not claimed, so the next bridge gets them
    for (const update of updates) {
      offset = update.update_id + 1;
      try {
        // An unwritable inbox must not make the bot deaf, so only a known repeat is skipped.
        const claimed = await deps.inbox?.claim(update.update_id).catch(logFailure("inbox write"));
        if (claimed === false) continue;
        await handleUpdate(update, config.allowedUserIds, deps, state);
      } catch (e) {
        console.error("telegram handleUpdate failed:", e instanceof Error ? e.message : e);
      }
    }
  }
}

/** Start the Telegram bridge if TELEGRAM_BOT_TOKEN is set; otherwise a logged no-op.
 *  Also subscribes to the native-events module's session-event stream so observed
 *  sessions notify their Telegram chats. Returns an AbortController to stop the
 *  poll loop (used by tests / shutdown). `subscribe` is injectable for tests. */
export function startTelegramBridge(
  config: TelegramConfig | null = readTelegramConfig(),
  deps?: TelegramDeps,
  subscribe: (listener: (ev: SessionActivityEvent) => void) => void = onSessionEvent,
  subscribeStuck: (listener: (ev: SessionStuckEvent) => void) => void = onSessionStuck,
  subscribeUsage: (listener: (s: SessionUsageSample) => void) => void = onSessionUsage,
  subscribeGate: (listener: (ev: GateEvent) => void) => void = (l) => gateEvents.on("event", l),
  subscribeHandoffs: (listener: (book: Handoff[]) => void) => void = onHandoffs,
  subscribeSweep: (sweep: () => void) => void = (sweep) => {
    onNativeConnection(sweep);
    onSessionExit(sweep);
  },
): AbortController | null {
  if (!config) {
    console.log("telegram bridge disabled (set TELEGRAM_BOT_TOKEN to enable)");
    return null;
  }
  if (config.allowedUserIds.size === 0) {
    console.warn(
      "telegram bridge: ALLOWED_USER_IDS is empty — every message will be ignored. " +
        "Set ALLOWED_USER_IDS to your numeric Telegram user id(s).",
    );
  }
  const controller = new AbortController();
  const resolved = deps ?? defaultDeps(config.token);
  const state = newBridgeState();
  // One at a time; the timer also covers what no event announces.
  let sweeping: Promise<void> | null = null;
  const sweep = () => {
    sweeping ??= sweepAwaits(resolved, state)
      .catch(logFailure("awaited-answer sweep"))
      .finally(() => (sweeping = null));
  };
  subscribeSweep(sweep);
  // Soon after a turn ends too, for what the live path could not read yet.
  let soon: NodeJS.Timeout | null = null;
  const sweepSoon = () => {
    soon ??= setTimeout(() => {
      soon = null;
      sweep();
    }, 3_000).unref();
  };
  const sweepTimer = setInterval(sweep, 15_000);
  sweepTimer.unref();
  controller.signal.addEventListener("abort", () => {
    clearInterval(sweepTimer);
    if (soon) clearTimeout(soon);
  });
  subscribe((ev) => {
    if (ev.state === "idle") sweepSoon();
    void notifySessionEvent(ev, resolved, state).catch((e) =>
      console.error("telegram session notify failed:", e instanceof Error ? e.message : e),
    );
  });
  subscribeStuck((ev) => {
    void notifyStuckEvent(ev, resolved, state).catch((e) =>
      console.error("telegram stuck notify failed:", e instanceof Error ? e.message : e),
    );
  });
  const sentApprovals: SentApprovals = new Map();
  const refsStore = deps ? undefined : approvalRefs(); // injected deps = a test: no real DB
  if (refsStore) {
    trustGate(); // opening the gate expires what a dead process left pending
    void reconcileApprovalPrompts(resolved, refsStore).catch((e) =>
      console.error("telegram approval reconcile failed:", e instanceof Error ? e.message : e),
    );
  }
  subscribeGate((ev) => {
    void notifyGateEvent(ev, resolved, sentApprovals, refsStore).catch((e) =>
      console.error("telegram approval notify failed:", e instanceof Error ? e.message : e),
    );
  });
  subscribeHandoffs((book) => {
    void resolveAnsweredAsks(book, resolved).catch((e) =>
      console.error("telegram ask clear failed:", e instanceof Error ? e.message : e),
    );
  });
  subscribeUsage((sample) => {
    void notifyUsageSample(sample, resolved, state).catch((e) =>
      console.error("telegram usage notify failed:", e instanceof Error ? e.message : e),
    );
  });
  console.log(
    `telegram bridge listening (allowed users: ${[...config.allowedUserIds].join(", ") || "none"})`,
  );
  void pollLoop(config, resolved, state, controller.signal).catch((e) =>
    console.error("telegram bridge crashed:", e),
  );
  return controller;
}

/**
 * Relay durable dispatch outcomes (dispatch-results.jsonl, written by the native
 * app) to Telegram (juancode-2kz.1): every failure — a dispatch rejected for a bad
 * project path or a failed spawn must reach the remote caller, not just the Oracle
 * pty on the Mac. A queued dispatch that started is a Mac notice only. Fans out to
 * the same chats an MCP-initiated observe would target.
 * No-op (null) without a bot token; returns a stop function otherwise.
 */
export function startDispatchResultRelay(
  config: TelegramConfig | null = readTelegramConfig(),
  subscribe: (
    onResult: (r: DispatchResultRecord) => void,
  ) => () => void = startDispatchResultsWatcher,
  send: (chatId: number, text: string) => Promise<unknown> = (chatId, text) =>
    sendMessage(config!.token, chatId, text),
  route: (item: NotifyItem) => Promise<unknown> = routeShared,
): (() => void) | null {
  if (!config) return null;
  return subscribe((record) => {
    const text = dispatchResultText(record, consumeQueuedDispatch(record.dispatchId));
    if (!text) return;
    void route({
      key: `dispatch:${record.dispatchId ?? record.at}`,
      // A failure must reach a remote caller at once; a queued start is FYI.
      class: record.ok ? "info" : "urgent",
      notice: {
        title: record.ok ? "Dispatch started" : "Dispatch failed",
        body: text,
        ...(record.sessionId ? { sessionId: record.sessionId } : {}),
      },
      send: async () => {
        if (record.ok) return;
        for (const chatId of await resolveObserverChatIds()) {
          await send(chatId, text).catch((e) =>
            console.error("telegram dispatch relay failed:", e instanceof Error ? e.message : e),
          );
        }
      },
    });
  });
}

/** Plain informational text to the owner's chats (same fan-out as the dispatch relay).
 *  Resolves to the chats it reached; empty without a bot token. */
export async function sendOwnerText(
  text: string,
  config: TelegramConfig | null = readTelegramConfig(),
  keyboard?: InlineButton[][],
): Promise<number[]> {
  if (!config) return [];
  const reached: number[] = [];
  for (const chatId of await resolveObserverChatIds()) {
    const chunks = chunkMessage(text);
    for (const [i, chunk] of chunks.entries())
      await sendMessage(config.token, chatId, chunk, i === chunks.length - 1 ? { keyboard } : {});
    reached.push(chatId);
  }
  return reached;
}

export interface NotifyOracleResult {
  /** Chats the notification was fanned out to (resolveObserverChatIds — same set
   *  an Oracle/MCP-initiated observe targets). Empty when no bot token is set. */
  chatIds: number[];
  /** The messages sent now; the router clears them when the question is answered. */
  sent?: SentMessage[];
  /** Session title used in the header, best-effort. */
  title: string;
  /** Set when nothing went out now: held for the Mac or quiet hours (Telegram follows
   *  unless it is resolved first), or dropped by routing mode=never. */
  routed?: "held" | "dropped";
}

let oracleNotifySeq = 0;

/**
 * Push a one-off, Oracle-authored text notification about a session (juancode
 * pasted-content ask: "Oracle needs to ping Juan's phone about session X and get
 * the reply back into that session"). Unlike notifySessionEvent, this isn't a
 * reaction to a native state transition — it's Oracle choosing, right now, to say
 * something. It reuses the exact same fan-out (resolveObserverChatIds) and outbound
 * correlation (recordOutbound) as an observed session, so a Telegram reply to it
 * routes straight into the session's pty via the existing handleSessionReply path —
 * no new reply-matching logic needed. No-op (empty chatIds) without a bot token.
 */
export async function notifyOracleText(
  sessionId: string,
  text: string,
  config: TelegramConfig | null = readTelegramConfig(),
  send: (chatId: number, text: string) => Promise<number | null> = (chatId, t) =>
    sendMessage(config!.token, chatId, t),
  fetchSessions: () => Promise<unknown> = sessionsSnapshot,
  resolveChats: () => Promise<number[]> = resolveObserverChatIds,
  record: (ref: OutboundRef) => Promise<void> = recordOutbound,
  /** A question id routes replies to its handoff; null sends an informational update. */
  handoffId?: string | null,
  route: (item: NotifyItem) => Promise<RouteOutcome> = (item) => notifyRouter.route(item),
): Promise<NotifyOracleResult> {
  if (!config) return { chatIds: [], title: sessionId.slice(0, 8) };

  let title = sessionId.slice(0, 8);
  let project = "";
  try {
    const s = parseSessionList(await fetchSessions()).find((x) => x.id === sessionId);
    if (s) {
      title = s.title;
      project = projectName(s.cwd);
    }
  } catch {
    // Native app unreachable — notify with the id slice rather than staying silent.
  }
  const header = project ? `${title} — ${project}` : title;
  const footer =
    handoffId === null
      ? "No reply needed."
      : handoffId
        ? "↩️ Reply to this message to answer."
        : "↩️ Reply to this message to send a follow-up to this session.";
  const body = `${header}\n${text}\n${footer}`;

  let chatIds: number[] = [];
  const sent: SentMessage[] = [];
  const outcome = await route({
    // One question is one item; free-form notes never replace each other while held.
    key: handoffId ? askKey(handoffId) : `oracle:${sessionId}:${++oracleNotifySeq}`,
    class: "blocking",
    send: async () => {
      chatIds = await resolveChats();
      for (const chatId of chatIds) {
        try {
          const mid = await send(chatId, body);
          if (mid !== null) sent.push({ chatId, messageId: mid, text: body });
          if (mid !== null) {
            await record({
              chatId,
              messageId: mid,
              sessionId,
              title,
              at: Date.now(),
              ...(handoffId ? { handoffId } : {}),
              ...(handoffId === null ? { info: true } : {}),
            });
          }
        } catch (e) {
          console.error("telegram oracle notify failed:", e instanceof Error ? e.message : e);
        }
      }
      return sent; // cleared (edited, reply prompt dropped) once the question is answered
    },
    // A question answered (acknowledged or closed) on the Mac never reaches the phone.
    ...(handoffId ? { isResolved: () => askAnswered(handoffId) } : {}),
    // The app banners a question itself, so it only goes in the feed here (juancode-q5kn.4).
    ...(handoffId
      ? { summary: { title: "Question for you", body: text, sessionId } }
      : { notice: { title: "Oracle", body: text, sessionId } }),
  });
  if (outcome === "held" || outcome === "dropped") return { chatIds, title, routed: outcome };
  return { chatIds, title, sent };
}
