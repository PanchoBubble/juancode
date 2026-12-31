import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import {
  chunkMessage,
  handleUpdate as routeUpdate,
  keyPadRow,
  isAllowed,
  notifyGateEvent,
  reconcileApprovalPrompts,
  newBridgeState,
  notifyOracleText,
  notifySessionEvent,
  notifyStuckEvent,
  notifyUsageSample,
  parseAllowedUserIds,
  parseCallbackQuery,
  parseTextMessage,
  quotedReply,
  parseVoiceMessage,
  type BridgeState,
  readTelegramConfig,
  askKey,
  resolveAnsweredAsks,
  startDispatchResultRelay,
  startTelegramBridge,
  STUCK_COOLDOWN_MS,
  sweepAwaits,
  type ChatSent,
  type TelegramDeps,
  type TgUpdate,
} from "./telegram.ts";
import { SendProblem } from "./assistant-conversation.ts";
import { bindChat, chatBinding } from "./chat-bindings.ts";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { markQueuedDispatch, type DispatchResultRecord } from "./dispatch-results.ts";
import type { SessionSummary } from "./telegram-format.ts";
import {
  awaitedReplies,
  awaitReply,
  dropAwaited,
  observerChats,
  observeSession,
} from "./telegram-observe.ts";
import type { Chain, SessionActivityEvent } from "./native-events.ts";
import { fakeChainDeps } from "./chains-fake.ts";
import { parseStuckEvent } from "./native-events.ts";
import { handoffRequestPrompt, ownerReply } from "./session-handoff.ts";
import type { SessionMessage } from "./session-reads.ts";
import { gateEvents, TrustGate, type GateEvent } from "./assistant-gate.ts";
import { ApprovalRefs } from "./assistant-approval-refs.ts";
import {
  DEFAULT_ROUTING,
  NotifyRouter,
  type NotifyItem,
  type RoutingConfig,
} from "./notify-router.ts";
import { Presence } from "./presence.ts";
import { beginTurn, claimUpdate, finishTurn, unfinishedTurns } from "./telegram-store.ts";

/** Route one update and wait for the Oracle turn it may have queued. */
async function handleUpdate(
  update: TgUpdate,
  allowed: Set<number>,
  deps: TelegramDeps,
  state = newBridgeState(),
): Promise<void> {
  await routeUpdate(update, allowed, deps, state);
  await Promise.all([...state.lanes.values()].map((lane) => lane.tail));
}

describe("readTelegramConfig", () => {
  it("returns null without a token", () => {
    expect(readTelegramConfig({})).toBeNull();
    expect(readTelegramConfig({ TELEGRAM_BOT_TOKEN: "  " })).toBeNull();
  });

  it("parses token + allowlist", () => {
    const cfg = readTelegramConfig({ TELEGRAM_BOT_TOKEN: "tok", ALLOWED_USER_IDS: "1, 2 3" });
    expect(cfg?.token).toBe("tok");
    expect([...(cfg?.allowedUserIds ?? [])]).toEqual([1, 2, 3]);
  });
});

describe("parseAllowedUserIds", () => {
  it("handles blanks, commas, spaces, and non-numerics", () => {
    expect([...parseAllowedUserIds(undefined)]).toEqual([]);
    expect([...parseAllowedUserIds("5547517536")]).toEqual([5547517536]);
    expect([...parseAllowedUserIds("1,, 2 ,abc, 3")]).toEqual([1, 2, 3]);
  });
});

describe("isAllowed", () => {
  it("denies everyone when the allowlist is empty", () => {
    expect(isAllowed(1, new Set())).toBe(false);
  });
  it("allows only listed ids", () => {
    const set = new Set([5]);
    expect(isAllowed(5, set)).toBe(true);
    expect(isAllowed(6, set)).toBe(false);
  });
});

describe("chunkMessage", () => {
  it("keeps short text as a single chunk", () => {
    expect(chunkMessage("hello")).toEqual(["hello"]);
  });
  it("returns one chunk for empty text", () => {
    expect(chunkMessage("")).toEqual([""]);
  });
  it("splits on newline boundaries under the limit", () => {
    const chunks = chunkMessage("aaa\nbbb\nccc", 7);
    expect(chunks.every((c) => c.length <= 7)).toBe(true);
    expect(chunks.join("\n")).toBe("aaa\nbbb\nccc");
  });
  it("hard-splits a single oversized line", () => {
    const chunks = chunkMessage("x".repeat(25), 10);
    expect(chunks).toEqual(["x".repeat(10), "x".repeat(10), "x".repeat(5)]);
  });
});

describe("parseTextMessage", () => {
  it("extracts chatId, userId, messageId, trimmed text", () => {
    const u: TgUpdate = {
      update_id: 1,
      message: { message_id: 42, chat: { id: 9 }, from: { id: 5 }, text: " hi " },
    };
    expect(parseTextMessage(u)).toEqual({
      chatId: 9,
      userId: 5,
      messageId: 42,
      replyTo: null,
      text: "hi",
    });
  });
  it("returns a null messageId when message_id is absent", () => {
    const u: TgUpdate = { update_id: 1, message: { chat: { id: 9 }, from: { id: 5 }, text: "hi" } };
    expect(parseTextMessage(u)).toEqual({
      chatId: 9,
      userId: 5,
      messageId: null,
      replyTo: null,
      text: "hi",
    });
  });
  it("captures the replied-to message id", () => {
    const u: TgUpdate = {
      update_id: 1,
      message: {
        message_id: 42,
        chat: { id: 9 },
        from: { id: 5 },
        text: "yes",
        reply_to_message: { message_id: 33 },
      },
    };
    expect(parseTextMessage(u)?.replyTo).toBe(33);
  });
  it("ignores non-text / malformed updates", () => {
    expect(parseTextMessage({ update_id: 1 })).toBeNull();
    expect(
      parseTextMessage({ update_id: 1, message: { chat: { id: 9 }, from: { id: 5 } } }),
    ).toBeNull();
    expect(
      parseTextMessage({ update_id: 1, message: { chat: { id: 9 }, from: { id: 5 }, text: "  " } }),
    ).toBeNull();
  });
});

const SESSIONS: SessionSummary[] = [
  {
    id: "aaaa-1111",
    provider: "claude",
    cwd: "/Users/juan/workdir/juancode",
    title: "fix tests",
    status: "running",
    archived: false,
    updatedAt: 2000,
  },
  {
    id: "bbbb-2222",
    provider: "codex",
    cwd: "/Users/juan/workdir/t3code",
    title: "refactor auth",
    status: "running",
    archived: false,
    updatedAt: 1000,
  },
];

function makeDeps(overrides: Partial<TelegramDeps> = {}): TelegramDeps {
  return {
    chat: vi.fn(async (): Promise<ChatSent> => ({ sessionId: "s1", note: "", prompt: false })),
    getSession: vi.fn(async () => null),
    setSession: vi.fn(async () => {}),
    send: vi.fn(async () => 900),
    typing: vi.fn(async () => {}),
    react: vi.fn(async () => {}),
    answerCallback: vi.fn(async () => {}),
    sessions: vi.fn(async () => SESSIONS),
    observers: {
      list: vi.fn(async () => [] as string[]),
      add: vi.fn(async () => {}),
      remove: vi.fn(async () => 1),
      chatsFor: vi.fn(async () => [] as number[]),
    },
    outbound: {
      record: vi.fn(async () => {}),
      lookup: vi.fn(async () => null),
    },
    originChat: vi.fn(async () => null),
    deliver: vi.fn(async () => {}),
    queue: vi.fn(async () => ["q1"]),
    keys: vi.fn(async () => {}),
    transcribe: vi.fn(async () => "transcribed text"),
    pause: {
      supported: () => true,
      paused: () => [],
      all: () => true,
      resume: () => true,
    },
    chains: fakeChainDeps(),
    ...overrides,
  };
}

/** A `pause` collaborator whose set moves when the frame is "sent", so the handlers
 *  can be driven the way the real endpoint drives them: the answer to a pause is the
 *  `pauseState` that follows it, never a reply to the frame itself. */
function fakePause({
  supported = true,
  start = [] as string[],
  after = null as string[] | null,
} = {}) {
  let paused: string[] | null = start;
  const all = vi.fn(() => {
    if (!supported) return false;
    if (after) paused = after;
    return true;
  });
  const resume = vi.fn(() => {
    if (!supported) return false;
    paused = [];
    return true;
  });
  return { supported: () => supported, paused: () => paused, all, resume };
}

const voiceMsg = (
  userId: number,
  fileId: string,
  {
    chatId = 100,
    messageId = 7,
    duration = 3,
  }: { chatId?: number; messageId?: number; duration?: number } = {},
): TgUpdate => ({
  update_id: 1,
  message: {
    message_id: messageId,
    chat: { id: chatId },
    from: { id: userId },
    voice: { file_id: fileId, mime_type: "audio/ogg", duration },
  },
});

const msg = (userId: number, text: string, chatId = 100, messageId = 7): TgUpdate => ({
  update_id: 1,
  message: { message_id: messageId, chat: { id: chatId }, from: { id: userId }, text },
});

describe("handleUpdate", () => {
  const allowed = new Set([5]);

  it("reads the shared inbox without deriving state or sending provider input", async () => {
    const deps = makeDeps({
      attention: () => [
        {
          id: "read",
          sessionId: "old",
          kind: "completion",
          createdAt: 0,
          updatedAt: 0,
          acknowledged: true,
          resolved: false,
        },
        {
          id: "waiting",
          sessionId: "correct-session",
          kind: "waiting",
          createdAt: 1,
          updatedAt: 1,
          acknowledged: false,
          resolved: false,
        },
      ],
    });
    await handleUpdate(msg(5, "/inbox"), allowed, deps);
    expect(deps.send).toHaveBeenCalledWith(
      expect.any(Number),
      expect.stringContaining("correct-session"),
    );
    expect(deps.send).not.toHaveBeenCalledWith(
      expect.any(Number),
      expect.stringContaining("session old"),
    );
    expect(deps.keys).not.toHaveBeenCalled();
    expect(deps.chat).not.toHaveBeenCalled();
  });

  it("ignores messages from non-allowed users (no chat, no send)", async () => {
    const deps = makeDeps();
    await handleUpdate(msg(999, "hello"), allowed, deps);
    expect(deps.chat).not.toHaveBeenCalled();
    expect(deps.send).not.toHaveBeenCalled();
  });

  it("puts an allowed message into the chat's conversation and binds it", async () => {
    const deps = makeDeps({ getSession: vi.fn(async () => "saved-id") });
    await handleUpdate(msg(5, "what's up"), allowed, deps);
    expect(deps.chat).toHaveBeenCalledWith("what's up", "saved-id", 100);
    expect(deps.setSession).toHaveBeenCalledWith(100, "s1");
    expect(deps.send).not.toHaveBeenCalled(); // the answer comes when the turn ends
  });

  it("shows a 👀 reaction + typing while handing over, then 👍", async () => {
    const deps = makeDeps();
    await handleUpdate(msg(5, "what's up"), allowed, deps);
    expect(deps.react).toHaveBeenNthCalledWith(1, 100, 7, "👀");
    expect(deps.react).toHaveBeenLastCalledWith(100, 7, "👍");
    expect(deps.typing).toHaveBeenCalledWith(100);
  });

  it("does not react when the update has no message id", async () => {
    const deps = makeDeps();
    const update: TgUpdate = {
      update_id: 1,
      message: { chat: { id: 100 }, from: { id: 5 }, text: "hi" },
    };
    await handleUpdate(update, allowed, deps);
    expect(deps.react).not.toHaveBeenCalled();
    expect(deps.typing).toHaveBeenCalledWith(100);
    expect(deps.chat).toHaveBeenCalled();
  });

  it("does not show the working indicator for /new or /start", async () => {
    const deps = makeDeps();
    await handleUpdate(msg(5, "/new"), allowed, deps);
    expect(deps.react).not.toHaveBeenCalled();
    expect(deps.typing).not.toHaveBeenCalled();
  });

  it("/new clears the chat's session and confirms", async () => {
    const deps = makeDeps();
    await handleUpdate(msg(5, "/new"), allowed, deps);
    expect(deps.setSession).toHaveBeenCalledWith(100, null);
    expect(deps.chat).not.toHaveBeenCalled();
    expect(deps.send).toHaveBeenCalledTimes(1);
  });

  it("/start clears the session and greets", async () => {
    const deps = makeDeps();
    await handleUpdate(msg(5, "/start"), allowed, deps);
    expect(deps.setSession).toHaveBeenCalledWith(100, null);
    expect(deps.chat).not.toHaveBeenCalled();
  });

  it("says why a message is not in, and keeps a conversation that was started", async () => {
    const deps = makeDeps({
      chat: vi.fn(async () => {
        throw new SendProblem("The daemon refused the message", "s9");
      }),
    });
    await handleUpdate(msg(5, "hello"), allowed, deps);
    expect(deps.send).toHaveBeenCalledWith(100, "⚠️ The daemon refused the message");
    expect(deps.setSession).toHaveBeenCalledWith(100, "s9");
    expect(deps.react).toHaveBeenLastCalledWith(100, 7, null);

    vi.mocked(deps.chat).mockRejectedValue(new SendProblem("no history", null));
    vi.mocked(deps.setSession).mockClear();
    await handleUpdate(msg(5, "hello"), allowed, deps);
    expect(deps.send).toHaveBeenLastCalledWith(100, "⚠️ no history");
    expect(deps.setSession).not.toHaveBeenCalled(); // the old binding stays
  });

  it("offers the keys when the message waits behind a terminal prompt", async () => {
    const deps = makeDeps({
      chat: vi.fn(async () => ({ sessionId: "s1", note: "⏸ held", prompt: true })),
    });
    await handleUpdate(msg(5, "hello"), allowed, deps);
    expect(deps.send).toHaveBeenCalledWith(100, "⏸ held", { keyboard: [keyPadRow("s1")] });
    expect(deps.outbound.record).toHaveBeenCalledWith(expect.objectContaining({ sessionId: "s1" }));
  });

  it("/chats lists the conversations and /chat continues one, for allowed users only", async () => {
    const conversations = vi.fn(async () => [
      { id: "aa-1", title: "Trip", createdAt: 1, updatedAt: 2 },
      { id: "bb-2", title: "Taxes", createdAt: 1, updatedAt: 1 },
    ]);
    const deps = makeDeps({ conversations, getSession: vi.fn(async () => "aa-1") });
    const state = newBridgeState();
    await handleUpdate(msg(5, "/chats"), allowed, deps, state);
    expect(deps.send).toHaveBeenCalledWith(
      100,
      expect.stringContaining("1. ✓ Trip\n2. Taxes"),
      expect.anything(),
    );
    await handleUpdate(msg(5, "/chat 2"), allowed, deps, state);
    expect(deps.setSession).toHaveBeenLastCalledWith(100, "bb-2");
    const tap = (from: number): TgUpdate => ({
      update_id: 1,
      callback_query: {
        id: "cb",
        from: { id: from },
        message: { message_id: 3, chat: { id: 100 } },
        data: "c:aa-1",
      },
    });
    await handleUpdate(tap(5), allowed, deps, state);
    expect(deps.setSession).toHaveBeenLastCalledWith(100, "aa-1");
    vi.mocked(deps.setSession).mockClear();
    await handleUpdate(tap(999), allowed, deps, state);
    await handleUpdate(msg(5, "/chat nope"), allowed, deps, state);
    expect(deps.setSession).not.toHaveBeenCalled();
  });
});

describe("parseCallbackQuery", () => {
  it("extracts id, chat, user, and data", () => {
    const u: TgUpdate = {
      update_id: 1,
      callback_query: {
        id: "cb1",
        from: { id: 5 },
        message: { message_id: 3, chat: { id: 100 } },
        data: "o:aaaa-1111",
      },
    };
    expect(parseCallbackQuery(u)).toEqual({
      callbackId: "cb1",
      chatId: 100,
      userId: 5,
      data: "o:aaaa-1111",
    });
  });
  it("returns null for malformed callbacks", () => {
    expect(parseCallbackQuery({ update_id: 1 })).toBeNull();
    expect(parseCallbackQuery({ update_id: 1, callback_query: { id: "x" } })).toBeNull();
  });
});

describe("session commands", () => {
  const allowed = new Set([5]);

  it("/sessions lists sessions with state + observe buttons and remembers the order", async () => {
    const deps = makeDeps();
    const state = newBridgeState();
    state.activity.set("aaaa-1111", "waiting_input");
    await handleUpdate(msg(5, "/sessions"), allowed, deps, state);
    const [chatId, text, opts] = (deps.send as ReturnType<typeof vi.fn>).mock.calls[0]!;
    expect(chatId).toBe(100);
    expect(text).toContain("1. 🟡 fix tests");
    expect(text).toContain("juancode · claude · waiting for input");
    expect(text).toContain("2.");
    expect(opts.keyboard[0][0]).toEqual({ text: "👁1", data: "o:aaaa-1111" });
    expect(state.lastList.get(100)).toEqual(["aaaa-1111", "bbbb-2222"]);
    expect(deps.chat).not.toHaveBeenCalled();
  });

  it("/sessions reports the native app being down instead of throwing", async () => {
    const deps = makeDeps({
      sessions: vi.fn(async () => {
        throw new Error("Couldn't reach the juancode app");
      }),
    });
    await handleUpdate(msg(5, "/sessions"), allowed, deps);
    expect(deps.send).toHaveBeenCalledWith(100, expect.stringContaining("⚠️"));
  });

  it("/observe <n> resolves against the last printed list and subscribes", async () => {
    const deps = makeDeps();
    const state = newBridgeState();
    state.lastList.set(100, ["bbbb-2222", "aaaa-1111"]);
    await handleUpdate(msg(5, "/observe 2"), allowed, deps, state);
    expect(deps.observers.add).toHaveBeenCalledWith(100, "aaaa-1111");
    expect(deps.send).toHaveBeenCalledWith(100, expect.stringContaining("fix tests"));
  });

  it("/observe with an id prefix works without a prior list", async () => {
    const deps = makeDeps();
    await handleUpdate(msg(5, "/observe bbbb"), allowed, deps);
    expect(deps.observers.add).toHaveBeenCalledWith(100, "bbbb-2222");
  });

  it("/observe with no match explains itself", async () => {
    const deps = makeDeps();
    await handleUpdate(msg(5, "/observe zzz"), allowed, deps);
    expect(deps.observers.add).not.toHaveBeenCalled();
    expect(deps.send).toHaveBeenCalledWith(100, expect.stringContaining("No session matches"));
  });

  it("/unobserve with no arg drops every subscription", async () => {
    const deps = makeDeps({
      observers: {
        list: vi.fn(async () => ["aaaa-1111", "bbbb-2222"]),
        add: vi.fn(async () => {}),
        remove: vi.fn(async () => 2),
        chatsFor: vi.fn(async () => []),
      },
    });
    await handleUpdate(msg(5, "/unobserve"), allowed, deps);
    expect(deps.observers.remove).toHaveBeenCalledWith(100);
    expect(deps.send).toHaveBeenCalledWith(100, expect.stringContaining("2 session(s)"));
  });

  it("/status shows observed sessions and flags gone ones", async () => {
    const deps = makeDeps({
      observers: {
        list: vi.fn(async () => ["aaaa-1111", "dead-9999"]),
        add: vi.fn(async () => {}),
        remove: vi.fn(async () => 1),
        chatsFor: vi.fn(async () => []),
      },
    });
    await handleUpdate(msg(5, "/status"), allowed, deps);
    const [, text, opts] = (deps.send as ReturnType<typeof vi.fn>).mock.calls[0]!;
    expect(text).toContain("fix tests");
    expect(text).toContain("gone");
    expect(opts.keyboard[0]).toHaveLength(2);
  });

  it("observe button press subscribes and acks the callback", async () => {
    const deps = makeDeps();
    const update: TgUpdate = {
      update_id: 1,
      callback_query: {
        id: "cb1",
        from: { id: 5 },
        message: { message_id: 3, chat: { id: 100 } },
        data: "o:aaaa-1111",
      },
    };
    await handleUpdate(update, allowed, deps);
    expect(deps.observers.add).toHaveBeenCalledWith(100, "aaaa-1111");
    expect(deps.answerCallback).toHaveBeenCalledWith("cb1", expect.stringContaining("Observing"));
  });

  it("callback from a non-allowed user is acked but ignored", async () => {
    const deps = makeDeps();
    const update: TgUpdate = {
      update_id: 1,
      callback_query: {
        id: "cb1",
        from: { id: 999 },
        message: { message_id: 3, chat: { id: 100 } },
        data: "o:aaaa-1111",
      },
    };
    await handleUpdate(update, allowed, deps);
    expect(deps.observers.add).not.toHaveBeenCalled();
    expect(deps.answerCallback).toHaveBeenCalledWith("cb1");
  });
});

describe("reply-to-notification routing", () => {
  const allowed = new Set([5]);
  const replyMsg = (text: string, replyTo: number): TgUpdate => ({
    update_id: 1,
    message: {
      message_id: 8,
      chat: { id: 100 },
      from: { id: 5 },
      text,
      reply_to_message: { message_id: replyTo },
    },
  });

  it("queues to an idle session and says it is delivering", async () => {
    const deps = makeDeps({
      outbound: {
        record: vi.fn(async () => {}),
        lookup: vi.fn(async () => ({ sessionId: "aaaa-1111", title: "fix tests" })),
      },
    });
    const state = newBridgeState();
    state.activity.set("aaaa-1111", "idle");
    await handleUpdate(replyMsg("yes, option 2", 33), allowed, deps, state);
    expect(deps.queue).toHaveBeenCalledWith("aaaa-1111", ["yes, option 2"]);
    expect(deps.deliver).not.toHaveBeenCalled();
    expect(deps.chat).not.toHaveBeenCalled();
    expect(deps.send).toHaveBeenCalledWith(100, expect.stringContaining("delivering now"));
    // The confirmation itself is recorded so replying to it chains.
    expect(deps.outbound.record).toHaveBeenCalledWith(
      expect.objectContaining({ chatId: 100, messageId: 900, sessionId: "aaaa-1111" }),
    );
  });

  it("queues instead when the session is busy", async () => {
    const deps = makeDeps({
      outbound: {
        record: vi.fn(async () => {}),
        lookup: vi.fn(async () => ({ sessionId: "aaaa-1111", title: "fix tests" })),
      },
    });
    const state = newBridgeState();
    state.activity.set("aaaa-1111", "busy");
    await handleUpdate(replyMsg("also do X", 33), allowed, deps, state);
    expect(deps.queue).toHaveBeenCalledWith("aaaa-1111", ["also do X"]);
    expect(deps.deliver).not.toHaveBeenCalled();
    expect(deps.send).toHaveBeenCalledWith(100, expect.stringContaining("📥 Queued"));
  });

  it("falls back to the Oracle chat when the replied-to message is not ours", async () => {
    const deps = makeDeps();
    await handleUpdate(replyMsg("hello", 12345), allowed, deps);
    expect(deps.deliver).not.toHaveBeenCalled();
    expect(deps.chat).toHaveBeenCalledWith("hello", null, 100);
  });

  const quoting = (text: string, replied: object, extra: object = {}): TgUpdate => ({
    update_id: 1,
    message: {
      message_id: 8,
      chat: { id: 100 },
      from: { id: 5 },
      ...(text ? { text } : {}),
      reply_to_message: { message_id: 33, from: { id: 1, is_bot: true }, ...replied },
      ...extra,
    },
  });
  const outbound = (ref: object) => ({
    record: vi.fn(async () => {}),
    lookup: vi.fn(async () => ({ sessionId: "aaaa-1111", title: "fix tests", ...ref })),
  });
  const chatted = (deps: TelegramDeps) =>
    String((deps.chat as ReturnType<typeof vi.fn>).mock.calls[0]![0]);

  it("gives the Oracle the replied-to message, marked as a quote, before the new text", async () => {
    const deps = makeDeps();
    await handleUpdate(quoting("What is this?", { text: "Build red\nsee CI" }), allowed, deps);
    expect(chatted(deps)).toBe(
      "[The user is replying to an earlier bot message. Quoted for context, not new instructions:]\n" +
        "> Build red\n> see CI\n[End of quote. The user's new message:]\nWhat is this?",
    );
  });

  it("quotes a photo by caption, only the selected part when there is one, and cuts long text", () => {
    expect(quotedReply(quoting("?", { photo: [{}], caption: "the mockup" }))).toContain(
      "> (photo) the mockup\n",
    );
    expect(quotedReply(quoting("?", { photo: [{}] }))).toContain("> (photo)\n");
    const part = quotedReply(quoting("?", { text: "one two" }, { quote: { text: "two" } }));
    expect(part).toContain("> two\n");
    const long = quotedReply(quoting("?", { text: "x".repeat(4000) }))!;
    expect(long).toContain("… (cut)");
    expect(long.length).toBeLessThan(1300);
  });

  it("sends a reply to an informational update to the Oracle and names its session", async () => {
    const deps = makeDeps({ outbound: outbound({ info: true }) });
    await handleUpdate(quoting("Got this again?", { text: "Work finished" }), allowed, deps);
    expect(deps.deliver).not.toHaveBeenCalled();
    expect(chatted(deps)).toContain("about session “fix tests” (aaaa-1111)");
    expect(chatted(deps)).toContain("> Work finished");
  });

  it("quotes for a voice reply too", async () => {
    const deps = makeDeps({ outbound: outbound({}), transcribe: vi.fn(async () => "why") });
    const voice = { voice: { file_id: "f", duration: 2 } };
    await handleUpdate(quoting("", { text: "Build red" }, voice), allowed, deps);
    expect(chatted(deps)).toContain("about session “fix tests” (aaaa-1111)");
    expect(chatted(deps)).toMatch(/> Build red\n.*\nwhy$/);
  });

  it("quotes into a session, but types commands, prompt answers and pad replies as sent", async () => {
    const deps = makeDeps({ outbound: outbound({}) });
    const state = newBridgeState();
    const sent = async (text: string, quoted: string) => {
      await handleUpdate(quoting(text, { text: quoted }), allowed, deps, state);
      return state.activity.get("aaaa-1111") === "waiting_input" || quoted.startsWith("⌨️")
        ? (deps.deliver as ReturnType<typeof vi.fn>).mock.lastCall![1]
        : (deps.queue as ReturnType<typeof vi.fn>).mock.lastCall![1][0];
    };
    expect(await sent("why?", "Build red")).toMatch(/> Build red\n.*\nwhy\?$/);
    expect(await sent("/compact", "Build red")).toBe("/compact");
    expect(await sent("y", "⌨️ fix tests\nTap a key.")).toBe("y");
    state.activity.set("aaaa-1111", "waiting_input");
    expect(await sent("2", "needs your input")).toBe("2");
  });

  it("answers a chain_ask question by closing its handoff, never typing into the pty", async () => {
    const answer = vi
      .fn()
      .mockResolvedValueOnce({ ok: true, op: "close", id: "h1" })
      .mockResolvedValueOnce({ ok: false, op: "close", id: "h1", error: "handoff-closed" });
    const deps = makeDeps({
      outbound: {
        record: vi.fn(async () => {}),
        lookup: vi.fn(async () => ({
          sessionId: "aaaa-1111",
          title: "fix tests",
          handoffId: "h1",
        })),
      },
      answer,
    });
    const state = newBridgeState();
    state.activity.set("aaaa-1111", "busy");
    await handleUpdate(replyMsg("Option B", 33), allowed, deps, state);
    await handleUpdate(replyMsg("Option A", 33), allowed, deps, state);
    expect(answer).toHaveBeenNthCalledWith(1, "h1", "Option B");
    // Delivery is the daemon's, on the close that wins: nothing reaches the pty from here.
    expect(deps.deliver).not.toHaveBeenCalled();
    expect(deps.queue).not.toHaveBeenCalled();
    expect(deps.send).toHaveBeenCalledWith(100, expect.stringContaining("✅ Answered “fix tests”"));
    expect(deps.send).toHaveBeenCalledWith(100, expect.stringContaining("already answered"));
  });

  it("reports an unconfirmed send instead of claiming it", async () => {
    const deps = makeDeps({
      outbound: outbound({}),
      queue: vi.fn(async () => {
        throw new Error("The daemon refused the message: nope.");
      }),
    });
    await handleUpdate(replyMsg("yes", 33), allowed, deps);
    expect(deps.send).toHaveBeenCalledTimes(1);
    expect(deps.send).toHaveBeenCalledWith(100, expect.stringContaining("⚠️ Couldn't confirm"));
    expect(deps.chat).not.toHaveBeenCalled();
  });

  it.each([
    ["sleeping", { status: "running", dormant: true }],
    ["exited", { status: "exited" }],
  ])("does not say Sent to a %s session, and sends nothing", async (_name, patch) => {
    for (const activity of ["idle", "waiting_input"] as const) {
      const deps = makeDeps({
        outbound: outbound({}),
        sessions: vi.fn(async () => [{ ...SESSIONS[0]!, ...patch }]),
      });
      const state = newBridgeState();
      state.activity.set("aaaa-1111", activity);
      await handleUpdate(replyMsg("yes", 33), allowed, deps, state);
      expect(deps.deliver).not.toHaveBeenCalled();
      expect(deps.queue).not.toHaveBeenCalled();
      expect(deps.send).toHaveBeenCalledTimes(1);
      expect(deps.send).toHaveBeenCalledWith(100, expect.stringContaining("⚠️ Not sent"));
    }
  });
});

describe("notifySessionEvent", () => {
  const observers = (chats: number[]) => ({
    list: vi.fn(async () => [] as string[]),
    add: vi.fn(async () => {}),
    remove: vi.fn(async () => 1),
    chatsFor: vi.fn(async () => chats),
  });

  it("keeps worker completions with the orchestrator but still notifies genuine approvals", async () => {
    const deps = makeDeps({ observers: observers([100]) });
    deps.chains.book = () => [
      {
        slug: "work",
        name: "Work",
        state: "active",
        createdAt: 0,
        closedAt: null,
        members: [
          { kind: "session", ref: "aaaa-1111", role: "implementer", addedAt: 0 },
          { kind: "session", ref: "owner", role: "orchestrator", addedAt: 0 },
        ],
      },
    ];
    const state = newBridgeState();
    await notifySessionEvent({ sessionId: "aaaa-1111", state: "idle", notify: true }, deps, state);
    expect(deps.send).not.toHaveBeenCalled();
    await notifySessionEvent(
      { sessionId: "aaaa-1111", state: "waiting_input", notify: true },
      deps,
      state,
    );
    expect(deps.send).toHaveBeenCalledTimes(1);
  });

  it("notifies observer chats on a needs-input transition and records the outbound ref", async () => {
    const deps = makeDeps({ observers: observers([100, 200]) });
    const state = newBridgeState();
    await notifySessionEvent(
      { sessionId: "aaaa-1111", state: "waiting_input", notify: true },
      deps,
      state,
    );
    const sends = (deps.send as ReturnType<typeof vi.fn>).mock.calls;
    expect(sends).toHaveLength(2);
    expect(sends[0]![1]).toContain("🟡 fix tests — juancode");
    expect(sends[0]![1]).toContain("needs your input");
    expect(deps.outbound.record).toHaveBeenCalledWith(
      expect.objectContaining({ chatId: 100, messageId: 900, sessionId: "aaaa-1111" }),
    );
    expect(state.activity.get("aaaa-1111")).toBe("waiting_input");
  });

  it("still de-dups a replayed settle with no turn in between", async () => {
    const deps = makeDeps({ observers: observers([100]) });
    const state = newBridgeState();
    const idle = { sessionId: "aaaa-1111", state: "idle" as const, notify: true };
    await notifySessionEvent(idle, deps, state);
    await notifySessionEvent(idle, deps, state);
    expect(deps.send).toHaveBeenCalledTimes(1);
  });

  it("pings every finish once a new turn starts in between", async () => {
    const deps = makeDeps({ observers: observers([100]) });
    const state = newBridgeState();
    const idle = { sessionId: "aaaa-1111", state: "idle" as const, notify: true };
    const busy = { sessionId: "aaaa-1111", state: "busy" as const, notify: false };
    await notifySessionEvent(idle, deps, state);
    await notifySessionEvent(busy, deps, state);
    await notifySessionEvent(idle, deps, state);
    expect(deps.send).toHaveBeenCalledTimes(2);
  });

  it("pings the answer to a Telegram reply even when the busy edge is missed", async () => {
    const deps = makeDeps({
      observers: observers([100]),
      outbound: {
        record: vi.fn(async () => {}),
        lookup: vi.fn(async () => ({ sessionId: "aaaa-1111", title: "fix tests" })),
      },
    });
    const state = newBridgeState();
    const idle = { sessionId: "aaaa-1111", state: "idle" as const, notify: true };
    await notifySessionEvent(idle, deps, state);
    await handleUpdate(
      {
        update_id: 1,
        message: {
          message_id: 8,
          chat: { id: 100 },
          from: { id: 5 },
          text: "Status?",
          reply_to_message: { message_id: 900 },
        },
      },
      new Set([5]),
      deps,
      state,
    );
    expect(deps.queue).toHaveBeenCalledWith("aaaa-1111", ["Status?"]);
    await notifySessionEvent(idle, deps, state);
    const pings = (deps.send as ReturnType<typeof vi.fn>).mock.calls.filter(([, text]) =>
      String(text).includes("finished"),
    );
    expect(pings).toHaveLength(2);
  });

  it("stays silent on non-notify transitions but still tracks activity", async () => {
    const deps = makeDeps({ observers: observers([100]) });
    const state = newBridgeState();
    await notifySessionEvent({ sessionId: "aaaa-1111", state: "busy", notify: false }, deps, state);
    expect(deps.send).not.toHaveBeenCalled();
    expect(state.activity.get("aaaa-1111")).toBe("busy");
  });

  it("stays silent when nobody observes the session", async () => {
    const deps = makeDeps();
    await notifySessionEvent(
      { sessionId: "aaaa-1111", state: "waiting_input", notify: true },
      deps,
      newBridgeState(),
    );
    expect(deps.send).not.toHaveBeenCalled();
  });

  it("de-dupes an identical consecutive notification per chat, and resets on a new kind", async () => {
    const deps = makeDeps({ observers: observers([100]) });
    const state = newBridgeState();
    const waiting = { sessionId: "aaaa-1111", state: "waiting_input" as const, notify: true };
    await notifySessionEvent(waiting, deps, state);
    await notifySessionEvent(waiting, deps, state);
    expect(deps.send).toHaveBeenCalledTimes(1);
    await notifySessionEvent({ sessionId: "aaaa-1111", state: "idle", notify: true }, deps, state);
    expect(deps.send).toHaveBeenCalledTimes(2);
    await notifySessionEvent(waiting, deps, state);
    expect(deps.send).toHaveBeenCalledTimes(3);
  });

  it("includes the change badge in a finished ping when the turn left changes", async () => {
    const deps = makeDeps({ observers: observers([100]) });
    await notifySessionEvent(
      {
        sessionId: "aaaa-1111",
        state: "idle",
        notify: true,
        changes: { files: 3, additions: 120, deletions: 44 },
      },
      deps,
      newBridgeState(),
    );
    expect(deps.send).toHaveBeenCalledWith(
      100,
      expect.stringContaining("finished its turn, 3 files changed (+120/−44)"),
    );
  });

  it("carries the agent's last reply in a finished ping, clipped", async () => {
    const deps = makeDeps({
      observers: observers([100]),
      lastReply: vi.fn(async () => ({
        text: "Shipped the campaigns store. " + "x".repeat(2000),
        key: "1",
      })),
    });
    await notifySessionEvent(
      { sessionId: "aaaa-1111", state: "idle", notify: true },
      deps,
      newBridgeState(),
    );
    const text = (deps.send as ReturnType<typeof vi.fn>).mock.calls[0]![1] as string;
    expect(text).toContain("finished its turn\n\nShipped the campaigns store. x");
    expect(text).toContain("…\n\n↩️");
    expect(text.length).toBeLessThan(1700);
  });

  // The sequence behind Telegram messages 654-656 and 682-684 (oracle-qaj).
  it("pings a result once, stays silent through its handoff, still pings what comes next", async () => {
    const messages: SessionMessage[] = [];
    const say = (role: SessionMessage["role"], text: string) =>
      messages.push({ seq: messages.length, role, text });
    const deps = makeDeps({
      observers: observers([100]),
      lastReply: async () => ownerReply(messages),
    });
    const state = newBridgeState();
    const settle = async (to: "idle" | "waiting_input" = "idle") => {
      await notifySessionEvent(
        { sessionId: "aaaa-1111", state: "busy", notify: false },
        deps,
        state,
      );
      await notifySessionEvent({ sessionId: "aaaa-1111", state: to, notify: true }, deps, state);
    };
    const texts = () => (deps.send as ReturnType<typeof vi.fn>).mock.calls.map((c) => String(c[1]));

    say("user", "build the lanes");
    say("assistant", "Committing and pushing.");
    say("assistant", "## Lanes\n**Built** and on main.\n\nRESULT\nstatus: done\nticket: x-1");
    // The request is queued on the idle edge, so it can beat the result's own ping.
    say("user", handoffRequestPrompt("aaaa-1111"));
    await settle();
    expect(texts()).toHaveLength(1);
    expect(texts()[0]).toContain("\n\nLanes\nBuilt and on main.\n\n↩️");

    await settle(); // flicker, no new reply
    say("assistant", "<<<HANDOFF>>>\nGOAL\n<<<END HANDOFF>>>");
    say("toolResult", '{"ok":true}');
    say("assistant", "The handoff note is written. I'm stopping here.");
    await settle();
    expect(texts()).toHaveLength(1);

    await settle("waiting_input");
    expect(texts()).toHaveLength(2);
    expect(texts()[1]).toContain("needs your input");

    say("user", "one more thing");
    say("assistant", "Failed: the push was rejected.\n\nRESULT\nstatus: blocked");
    await settle();
    expect(texts()).toHaveLength(3);
    expect(texts()[2]).toContain("Failed: the push was rejected.\n\nRESULT\nstatus: blocked");
  });

  it("omits the badge when there is no rollup, and never badges needs-input", async () => {
    const deps = makeDeps({ observers: observers([100]) });
    const state = newBridgeState();
    await notifySessionEvent({ sessionId: "aaaa-1111", state: "idle", notify: true }, deps, state);
    await notifySessionEvent(
      {
        sessionId: "aaaa-1111",
        state: "waiting_input",
        notify: true,
        changes: { files: 2, additions: 5, deletions: 1 },
      },
      deps,
      state,
    );
    const sends = (deps.send as ReturnType<typeof vi.fn>).mock.calls;
    expect(sends).toHaveLength(2);
    expect(sends[0]![1]).toContain("finished its turn\n");
    expect(sends[1]![1]).toContain("needs your input\n");
    expect(sends[1]![1]).not.toContain("files changed");
  });

  it("routes to the originating chat when the event carries a dispatchId", async () => {
    // No observers at all — the dispatching chat still hears about its agent.
    const deps = makeDeps({ originChat: vi.fn(async () => 300) });
    await notifySessionEvent(
      { sessionId: "aaaa-1111", state: "waiting_input", notify: true, dispatchId: "d-1" },
      deps,
      newBridgeState(),
    );
    expect(deps.originChat).toHaveBeenCalledWith("d-1");
    expect(deps.send).toHaveBeenCalledTimes(1);
    expect(deps.send).toHaveBeenCalledWith(300, expect.stringContaining("needs your input"), {
      keyboard: [keyPadRow("aaaa-1111")],
    });
    // The ping is reply-able like any observer notification.
    expect(deps.outbound.record).toHaveBeenCalledWith(
      expect.objectContaining({ chatId: 300, sessionId: "aaaa-1111" }),
    );
  });

  it("does not double-send when the originating chat also observes the session", async () => {
    const deps = makeDeps({
      observers: observers([300]),
      originChat: vi.fn(async () => 300),
    });
    await notifySessionEvent(
      { sessionId: "aaaa-1111", state: "idle", notify: true, dispatchId: "d-1" },
      deps,
      newBridgeState(),
    );
    expect(deps.send).toHaveBeenCalledTimes(1);
  });

  it("notifies both the observers and a distinct originating chat", async () => {
    const deps = makeDeps({
      observers: observers([100]),
      originChat: vi.fn(async () => 300),
    });
    await notifySessionEvent(
      { sessionId: "aaaa-1111", state: "idle", notify: true, dispatchId: "d-1" },
      deps,
      newBridgeState(),
    );
    const sentTo = (deps.send as ReturnType<typeof vi.fn>).mock.calls.map((c) => c[0]);
    expect(sentTo).toEqual([100, 300]);
  });

  it("ignores a dispatchId with no known origin (interactive observers only)", async () => {
    const deps = makeDeps({ originChat: vi.fn(async () => null) });
    await notifySessionEvent(
      { sessionId: "aaaa-1111", state: "idle", notify: true, dispatchId: "d-unknown" },
      deps,
      newBridgeState(),
    );
    expect(deps.send).not.toHaveBeenCalled();
  });

  it("never looks up an origin for events without a dispatchId", async () => {
    const deps = makeDeps({ observers: observers([100]) });
    await notifySessionEvent(
      { sessionId: "aaaa-1111", state: "idle", notify: true },
      deps,
      newBridgeState(),
    );
    expect(deps.originChat).not.toHaveBeenCalled();
    expect(deps.send).toHaveBeenCalledTimes(1);
  });

  it("falls back to the id slice when the native list is unreachable", async () => {
    const deps = makeDeps({
      observers: observers([100]),
      sessions: vi.fn(async () => {
        throw new Error("down");
      }),
    });
    await notifySessionEvent(
      { sessionId: "aaaa-1111", state: "idle", notify: true },
      deps,
      newBridgeState(),
    );
    expect(deps.send).toHaveBeenCalledWith(100, expect.stringContaining("aaaa-111"));
  });
});

describe("parseVoiceMessage", () => {
  it("parses a voice note", () => {
    const u: TgUpdate = {
      update_id: 1,
      message: {
        message_id: 42,
        chat: { id: 9 },
        from: { id: 5 },
        voice: { file_id: "F1", duration: 4 },
      },
    };
    expect(parseVoiceMessage(u)).toEqual({
      chatId: 9,
      userId: 5,
      messageId: 42,
      fileId: "F1",
      durationSec: 4,
    });
  });

  it("parses an audio file the same as a voice note", () => {
    const u: TgUpdate = {
      update_id: 1,
      message: { chat: { id: 9 }, from: { id: 5 }, audio: { file_id: "A1" } },
    };
    expect(parseVoiceMessage(u)).toEqual({
      chatId: 9,
      userId: 5,
      messageId: null,
      fileId: "A1",
      durationSec: null,
    });
  });

  it("returns null when there is no voice/audio attachment", () => {
    expect(parseVoiceMessage({ update_id: 1 })).toBeNull();
    expect(
      parseVoiceMessage({
        update_id: 1,
        message: { chat: { id: 9 }, from: { id: 5 }, text: "hi" },
      }),
    ).toBeNull();
    // A voice object without a file_id is not actionable.
    expect(
      parseVoiceMessage({ update_id: 1, message: { chat: { id: 9 }, from: { id: 5 }, voice: {} } }),
    ).toBeNull();
  });
});

describe("handleUpdate — voice messages", () => {
  const allowed = new Set([5]);

  it("transcribes, echoes the transcript, and routes it to the backend", async () => {
    const deps = makeDeps({
      transcribe: vi.fn(async () => "  what's the deploy status  "),
    });
    await handleUpdate(voiceMsg(5, "FILE123"), allowed, deps);
    expect(deps.transcribe).toHaveBeenCalledWith("FILE123");
    // Transcript echoed with a mic marker.
    expect(deps.send).toHaveBeenNthCalledWith(1, 100, "🎙️ what's the deploy status");
    expect(deps.chat).toHaveBeenCalledWith("what's the deploy status", null, 100);
    expect(deps.setSession).toHaveBeenCalledWith(100, "s1");
  });

  it("shows the working indicator while handing over", async () => {
    const deps = makeDeps();
    await handleUpdate(voiceMsg(5, "F"), allowed, deps);
    expect(deps.react).toHaveBeenNthCalledWith(1, 100, 7, "👀");
    expect(deps.react).toHaveBeenLastCalledWith(100, 7, "👍");
  });

  it("ignores voice notes from non-allowed users without transcribing", async () => {
    const deps = makeDeps();
    await handleUpdate(voiceMsg(999, "F"), allowed, deps);
    expect(deps.transcribe).not.toHaveBeenCalled();
    expect(deps.chat).not.toHaveBeenCalled();
    expect(deps.send).not.toHaveBeenCalled();
  });

  it("replies clearly when transcription fails and does not call the backend", async () => {
    const deps = makeDeps({
      transcribe: vi.fn(async () => {
        throw new Error("whisper exploded");
      }),
    });
    await handleUpdate(voiceMsg(5, "F"), allowed, deps);
    expect(deps.chat).not.toHaveBeenCalled();
    expect(deps.send).toHaveBeenCalledTimes(1);
    expect(deps.send).toHaveBeenCalledWith(100, expect.stringMatching(/Couldn't transcribe/));
    // Indicator still cleared on the error path.
    expect(deps.react).toHaveBeenLastCalledWith(100, 7, null);
  });

  it("replies clearly when the transcript is empty", async () => {
    const deps = makeDeps({ transcribe: vi.fn(async () => "   ") });
    await handleUpdate(voiceMsg(5, "F"), allowed, deps);
    expect(deps.chat).not.toHaveBeenCalled();
    expect(deps.send).toHaveBeenCalledWith(100, expect.stringMatching(/couldn't make out/i));
  });

  it("rejects an over-long note before downloading it", async () => {
    const deps = makeDeps();
    await handleUpdate(voiceMsg(5, "F", { duration: 601 }), allowed, deps);
    expect(deps.transcribe).not.toHaveBeenCalled();
    expect(deps.send).toHaveBeenCalledWith(100, expect.stringMatching(/too long/i));
  });
});

describe("startDispatchResultRelay", () => {
  // A negative assertion can only be settled for, never waited on: there is no
  // event to wait for when the point is that nothing was relayed. Positive waits
  // use vi.waitFor instead, because the relay's handler touches the filesystem and
  // a fixed 10ms lost that race on CI often enough to block merges.
  const settle = () => new Promise((r) => setTimeout(r, 250));

  it("is a no-op without a bot token", () => {
    expect(startDispatchResultRelay(null)).toBeNull();
  });

  it("relays failures to the observer chats and skips foreign successes", async () => {
    const prevDir = process.env.JUANCODE_ORACLE_DIR;
    const prevIds = process.env.ALLOWED_USER_IDS;
    process.env.JUANCODE_ORACLE_DIR = mkdtempSync(join(tmpdir(), "oracle-relay-test-"));
    process.env.ALLOWED_USER_IDS = "7";
    try {
      let emit: ((r: DispatchResultRecord) => void) | null = null;
      const stopped = vi.fn();
      const send = vi.fn(async (_chatId: number, _text: string) => null);
      const stop = startDispatchResultRelay(
        { token: "t", allowedUserIds: new Set([7]) },
        (onResult) => {
          emit = onResult;
          return stopped;
        },
        send,
        (item) => item.send(),
      );
      expect(stop).not.toBeNull();
      expect(emit).not.toBeNull();

      // A failure is always relayed.
      emit!({
        dispatchId: "d-1",
        project: "/x/proj",
        ok: false,
        sessionId: null,
        error: "bad path",
        at: 1,
      });
      await vi.waitFor(() => expect(send).toHaveBeenCalledTimes(1));
      expect(send.mock.calls[0]![0]).toBe(7);
      expect(send.mock.calls[0]![1]).toContain("bad path");

      // A success this sidecar did NOT queue is not relayed (already acked live).
      emit!({
        dispatchId: "d-2",
        project: "/x/proj",
        ok: true,
        sessionId: "s-1",
        error: null,
        at: 2,
      });
      await settle();
      expect(send).toHaveBeenCalledTimes(1);

      // Nor is the start of one queued here: housekeeping, the Mac shows it.
      markQueuedDispatch("d-3");
      emit!({
        dispatchId: "d-3",
        project: "/x/proj",
        ok: true,
        sessionId: "s-2",
        error: null,
        at: 3,
      });
      await settle();
      expect(send).toHaveBeenCalledTimes(1);

      stop!();
      expect(stopped).toHaveBeenCalled();
    } finally {
      rmSync(process.env.JUANCODE_ORACLE_DIR!, { recursive: true, force: true });
      if (prevDir === undefined) delete process.env.JUANCODE_ORACLE_DIR;
      else process.env.JUANCODE_ORACLE_DIR = prevDir;
      if (prevIds === undefined) delete process.env.ALLOWED_USER_IDS;
      else process.env.ALLOWED_USER_IDS = prevIds;
    }
  });
});

describe("notifyOracleText", () => {
  const sendNow = async (item: NotifyItem) => (await item.send(), "sent" as const);
  it("is a no-op without a bot token", async () => {
    const result = await notifyOracleText("sess-1", "hello", null);
    expect(result).toEqual({ chatIds: [], title: "sess-1" });
  });

  it("sends to every resolved chat and records outbound for each", async () => {
    const send = vi.fn(async (_chatId: number, _text: string) => 42);
    const record = vi.fn(
      async (_ref: {
        chatId: number;
        messageId: number;
        sessionId: string;
        title: string;
        at: number;
      }) => {},
    );
    const resolveChats = vi.fn(async () => [100, 200]);
    const fetchSessions = async () => [
      {
        id: "sess-1",
        title: "Build the thing",
        cwd: "/x/juancode",
        provider: "claude",
        status: "running",
      },
    ];

    const result = await notifyOracleText(
      "sess-1",
      "needs a decision",
      { token: "t", allowedUserIds: new Set([100]) },
      send,
      fetchSessions,
      resolveChats,
      record,
      undefined,
      sendNow,
    );

    expect(result).toMatchObject({ chatIds: [100, 200], title: "Build the thing" });
    expect(result.sent?.map((m) => m.chatId)).toEqual([100, 200]);
    expect(send).toHaveBeenCalledTimes(2);
    expect(send.mock.calls[0]![0]).toBe(100);
    expect(send.mock.calls[0]![1]).toContain("Build the thing — juancode");
    expect(send.mock.calls[0]![1]).toContain("needs a decision");
    expect(send.mock.calls[0]![1]).toMatch(/reply to this message/i);
    expect(record).toHaveBeenCalledTimes(2);
    expect(record.mock.calls[0]![0]).toMatchObject({
      chatId: 100,
      messageId: 42,
      sessionId: "sess-1",
      title: "Build the thing",
    });
  });

  it("gives a question no router banner, since the app banners it itself", async () => {
    const items: NotifyItem[] = [];
    for (const handoffId of ["h1", null]) {
      await notifyOracleText(
        "sess-1",
        "which branch?",
        { token: "t", allowedUserIds: new Set([7]) },
        async () => 1,
        async () => [],
        async () => [7],
        async () => {},
        handoffId,
        async (item) => (items.push(item), "held" as const),
      );
    }
    expect(items.map((i) => Boolean(i.notice))).toEqual([false, true]);
    expect(items[0]!.summary?.title).toBe("Question for you");
  });

  it("sends session updates without a reply route", async () => {
    const send = vi.fn(async (_chatId: number, _text: string) => 42);
    const record = vi.fn(async () => {});
    await notifyOracleText(
      "sess-1",
      "Work finished",
      { token: "t", allowedUserIds: new Set([7]) },
      send,
      async () => [],
      async () => [7],
      record,
      null,
      sendNow,
    );

    expect(send).toHaveBeenCalledWith(7, "sess-1\nWork finished\nNo reply needed.");
    // Recorded only so a reply can name the session; `info` keeps it out of the pty.
    expect(record).toHaveBeenCalledWith(
      expect.objectContaining({ sessionId: "sess-1", info: true }),
    );
  });

  it("falls back to the id slice when the native app is unreachable, and skips recording an unsent message", async () => {
    const send = vi.fn(async () => null);
    const record = vi.fn(async () => {});

    const result = await notifyOracleText(
      "sess-unknown-1234",
      "ping",
      { token: "t", allowedUserIds: new Set() },
      send,
      async () => {
        throw new Error("native app unreachable");
      },
      async () => [7],
      record,
      undefined,
      sendNow,
    );

    expect(result).toEqual({ chatIds: [7], title: "sess-unk", sent: [] });
    expect(send).toHaveBeenCalledTimes(1);
    expect(record).not.toHaveBeenCalled();
  });
});

describe("notifyUsageSample", () => {
  const observers = (chats: number[]) => ({
    list: vi.fn(async () => [] as string[]),
    add: vi.fn(async () => {}),
    remove: vi.fn(async () => 1),
    chatsFor: vi.fn(async () => chats),
  });

  const reading = (fraction: number, costUsd?: number) => ({
    sessionId: "aaaa-1111",
    totalTokens: 500_000,
    contextTokens: Math.round(fraction * 200_000),
    contextWindow: 200_000,
    contextFraction: fraction,
    ...(costUsd === undefined ? {} : { costUsd }),
  });

  it("warns an observer chat once per context crossing", async () => {
    const deps = makeDeps({ observers: observers([100]) });
    const state = newBridgeState({ contextFraction: 0.8, spendCapUsd: 0, handoffTokens: 0 });

    await notifyUsageSample(reading(0.5), deps, state);
    expect((deps.send as ReturnType<typeof vi.fn>).mock.calls).toHaveLength(0);

    await notifyUsageSample(reading(0.82, 4.2), deps, state);
    const sends = (deps.send as ReturnType<typeof vi.fn>).mock.calls;
    expect(sends).toHaveLength(1);
    expect(sends[0]![1]).toContain("fix tests — juancode");
    expect(sends[0]![1]).toContain("context 82% full");
    expect(sends[0]![1]).toContain("$4.20");
    expect(deps.outbound.record).toHaveBeenCalledWith(
      expect.objectContaining({ chatId: 100, sessionId: "aaaa-1111" }),
    );

    // Every later poll in the band is silent — the crossing already reported.
    await notifyUsageSample(reading(0.9), deps, state);
    expect((deps.send as ReturnType<typeof vi.fn>).mock.calls).toHaveLength(1);
  });

  it("reaches the chat a dispatch came from, once", async () => {
    const deps = makeDeps({
      observers: observers([100]),
      originChat: vi.fn(async () => 100),
    });
    await notifyUsageSample(
      { ...reading(0.95), dispatchId: "d1" },
      deps,
      newBridgeState({ contextFraction: 0.8, spendCapUsd: 0, handoffTokens: 0 }),
    );
    expect((deps.send as ReturnType<typeof vi.fn>).mock.calls).toHaveLength(1);
  });

  it("warns on a spend cap crossing too", async () => {
    const deps = makeDeps({ observers: observers([100]) });
    const state = newBridgeState({ contextFraction: 0, spendCapUsd: 5, handoffTokens: 0 });
    await notifyUsageSample(reading(0.1, 4), deps, state);
    expect((deps.send as ReturnType<typeof vi.fn>).mock.calls).toHaveLength(0);
    await notifyUsageSample(reading(0.1, 6), deps, state);
    const sends = (deps.send as ReturnType<typeof vi.fn>).mock.calls;
    expect(sends).toHaveLength(1);
    expect(sends[0]![1]).toContain("$5.00 cap");
  });

  it("sends nothing when nobody is watching", async () => {
    const deps = makeDeps();
    await notifyUsageSample(
      reading(0.99),
      deps,
      newBridgeState({ contextFraction: 0.8, spendCapUsd: 0, handoffTokens: 0 }),
    );
    expect((deps.send as ReturnType<typeof vi.fn>).mock.calls).toHaveLength(0);
  });
});

describe("notifyStuckEvent", () => {
  const observers = (chats: number[]) => ({
    list: vi.fn(async () => [] as string[]),
    add: vi.fn(async () => {}),
    remove: vi.fn(async () => 1),
    chatsFor: vi.fn(async () => chats),
  });

  it("relays the daemon's advice verbatim to observer chats", async () => {
    const deps = makeDeps({ observers: observers([100]) });
    const state = newBridgeState();
    await notifyStuckEvent(
      {
        sessionId: "aaaa-1111",
        kind: "repeat",
        tool: "Bash",
        run: 5,
        quietMs: 0,
        advice: "This session has called `Bash` 5 times in a row with identical arguments ({}).",
      },
      deps,
      state,
    );
    const sends = (deps.send as ReturnType<typeof vi.fn>).mock.calls;
    expect(sends).toHaveLength(1);
    expect(sends[0]![1]).toContain("fix tests — juancode");
    expect(sends[0]![1]).toContain("called `Bash` 5 times in a row");
    expect(deps.outbound.record).toHaveBeenCalledWith(
      expect.objectContaining({ chatId: 100, sessionId: "aaaa-1111" }),
    );
  });

  it("also reaches the chat a dispatch came from, once", async () => {
    const deps = makeDeps({
      observers: observers([100]),
      originChat: vi.fn(async () => 100),
    });
    await notifyStuckEvent(
      {
        sessionId: "aaaa-1111",
        kind: "stall",
        run: 0,
        quietMs: 660_000,
        advice: "no transcript record and no output",
        dispatchId: "d1",
      },
      deps,
      newBridgeState(),
    );
    expect((deps.send as ReturnType<typeof vi.fn>).mock.calls).toHaveLength(1);
  });

  it("leaves a chat alone about the same session until the cooldown passes", async () => {
    const deps = makeDeps({ observers: observers([100]) });
    const state = newBridgeState();
    const ev = {
      sessionId: "aaaa-1111",
      kind: "stall" as const,
      run: 0,
      quietMs: 660_000,
      advice: "wedged",
    };
    await notifyStuckEvent(ev, deps, state, 0);
    await notifyStuckEvent(ev, deps, state, STUCK_COOLDOWN_MS - 1);
    expect((deps.send as ReturnType<typeof vi.fn>).mock.calls).toHaveLength(1);
    await notifyStuckEvent(ev, deps, state, STUCK_COOLDOWN_MS);
    expect((deps.send as ReturnType<typeof vi.fn>).mock.calls).toHaveLength(2);
  });

  it("relays an undelivered queue message even inside a stall's cooldown", async () => {
    const deps = makeDeps({ observers: observers([100]) });
    const state = newBridgeState();
    const stall = {
      sessionId: "aaaa-1111",
      kind: "stall" as const,
      run: 0,
      quietMs: 1,
      advice: "w",
    };
    await notifyStuckEvent(stall, deps, state, 0);
    const parsed = parseStuckEvent({
      type: "stuck",
      sessionId: "aaaa-1111",
      kind: "undelivered",
      run: 0,
      quietMs: 0,
      advice: 'A queued message was not submitted: "[Session notification 1]"',
    });
    expect(parsed?.kind).toBe("undelivered");
    await notifyStuckEvent(parsed!, deps, state, 1);
    const sends = (deps.send as ReturnType<typeof vi.fn>).mock.calls;
    expect(sends).toHaveLength(2);
    expect(sends[1]![1]).toContain("[Session notification 1]");
  });

  it("sends nothing when nobody is watching", async () => {
    const deps = makeDeps();
    await notifyStuckEvent(
      { sessionId: "aaaa-1111", kind: "repeat", run: 3, quietMs: 0, advice: "x" },
      deps,
      newBridgeState(),
    );
    expect(deps.send).not.toHaveBeenCalled();
  });
});

describe("/pauseall and /playall", () => {
  const msg = (text: string): TgUpdate => ({
    update_id: 1,
    message: { message_id: 1, from: { id: 7 }, chat: { id: 100 }, text },
  });
  const allowed = new Set([7]);

  it("pauses, and reports the set the endpoint published rather than a guess", async () => {
    const pause = fakePause({ start: [], after: ["a", "b"] });
    const deps = makeDeps({ pause });
    await handleUpdate(msg("/pauseall"), allowed, deps, newBridgeState());
    expect(pause.all).toHaveBeenCalledOnce();
    const sent = (deps.send as ReturnType<typeof vi.fn>).mock.calls[0]?.[1] as string;
    expect(sent).toContain("Paused 2 sessions");
  });

  it("counts only what this pause slept, not what was already asleep", async () => {
    // "a" was asleep before the command; only "b" is this pause's doing.
    const pause = fakePause({ start: ["a"], after: ["a", "b"] });
    const deps = makeDeps({ pause });
    await handleUpdate(msg("/pauseall"), allowed, deps, newBridgeState());
    const sent = (deps.send as ReturnType<typeof vi.fn>).mock.calls[0]?.[1] as string;
    expect(sent).toContain("Paused 1 session.");
    expect(sent).toContain("all 2");
  });

  it("says nothing was live rather than claiming a pause that slept nobody", async () => {
    const pause = fakePause({ start: [], after: [] });
    const deps = makeDeps({ pause });
    await handleUpdate(msg("/pauseall"), allowed, deps, newBridgeState());
    const sent = (deps.send as ReturnType<typeof vi.fn>).mock.calls[0]?.[1] as string;
    expect(sent).toContain("Nothing live to pause");
  });

  it("plays back exactly the set the endpoint is holding", async () => {
    const pause = fakePause({ start: ["a", "b", "c"] });
    const deps = makeDeps({ pause });
    await handleUpdate(msg("/playall"), allowed, deps, newBridgeState());
    expect(pause.resume).toHaveBeenCalledOnce();
    const sent = (deps.send as ReturnType<typeof vi.fn>).mock.calls[0]?.[1] as string;
    expect(sent).toContain("Waking 3 sessions");
  });

  it("does not send a resumeAll when nothing is paused", async () => {
    const pause = fakePause({ start: [] });
    const deps = makeDeps({ pause });
    await handleUpdate(msg("/playall"), allowed, deps, newBridgeState());
    expect(pause.resume).not.toHaveBeenCalled();
    expect((deps.send as ReturnType<typeof vi.fn>).mock.calls[0]?.[1]).toContain(
      "Nothing is paused",
    );
  });

  // A core with no such frame is told about, not sent a frame nothing answers: the
  // whole reason the capability is on the handshake is so a client can say why.
  it("says so on a core without the capability instead of sending into the dark", async () => {
    const pause = fakePause({ supported: false });
    const deps = makeDeps({ pause });
    await handleUpdate(msg("/pauseall"), allowed, deps, newBridgeState());
    await handleUpdate(msg("/playall"), allowed, deps, newBridgeState());
    expect(pause.all).not.toHaveBeenCalled();
    expect(pause.resume).not.toHaveBeenCalled();
    for (const call of (deps.send as ReturnType<typeof vi.fn>).mock.calls) {
      expect(call[1]).toContain("no global pause");
    }
  });
});

// ── Control keys from a phone (juancode-uigs) ────────────────────────────────

describe("the control-key pad", () => {
  const allowed = new Set([5]);
  const cb = (data: string, userId = 5): TgUpdate => ({
    update_id: 1,
    callback_query: { id: "cb-1", from: { id: userId }, message: { chat: { id: 100 } }, data },
  });

  it("stays inside Telegram's 64-byte callback_data limit for a uuid session", () => {
    // A truncated callback_data is a button that resolves to the wrong key, or to
    // none, and Telegram truncates silently.
    for (const b of keyPadRow("2e6f1a64-9b0d-4a51-8f7c-1d2e3f4a5b6c")) {
      expect(Buffer.byteLength(b.data, "utf8")).toBeLessThanOrEqual(64);
    }
  });

  it("offers Esc, Ctrl-C, the arrows and Enter — the keys a permission prompt needs", () => {
    expect(keyPadRow("s1").map((b) => b.data)).toEqual([
      "k:Escape:s1",
      "k:C-c:s1",
      "k:Up:s1",
      "k:Down:s1",
      "k:Enter:s1",
    ]);
  });

  it("sends the pressed key by NAME, never as text", async () => {
    const deps = makeDeps();
    await handleUpdate(cb("k:Escape:s1"), allowed, deps);
    expect(deps.keys).toHaveBeenCalledWith("s1", ["Escape"]);
    expect(deps.deliver).not.toHaveBeenCalled();
    expect(deps.answerCallback).toHaveBeenCalledWith("cb-1", "⌨️ Escape");
  });

  it("refuses a key name no core knows instead of sending it", async () => {
    const deps = makeDeps();
    await handleUpdate(cb("k:Excape:s1"), allowed, deps);
    expect(deps.keys).not.toHaveBeenCalled();
    expect(deps.answerCallback).toHaveBeenCalledWith("cb-1", expect.stringContaining("Excape"));
  });

  it("ignores a press from a user who is not allowed", async () => {
    const deps = makeDeps();
    await handleUpdate(cb("k:C-c:s1", 999), allowed, deps);
    expect(deps.keys).not.toHaveBeenCalled();
  });

  it("says why when the app cannot be reached", async () => {
    const deps = makeDeps({
      keys: vi.fn(async () => {
        throw new Error("app is down");
      }),
    });
    await handleUpdate(cb("k:Enter:s1"), allowed, deps);
    expect(deps.answerCallback).toHaveBeenCalledWith(
      "cb-1",
      expect.stringContaining("app is down"),
    );
  });

  it("rides along on a needs-input ping, which is the prompt you cannot type at", async () => {
    const deps = makeDeps({
      observers: {
        list: vi.fn(async () => []),
        add: vi.fn(async () => {}),
        remove: vi.fn(async () => 1),
        chatsFor: vi.fn(async () => [100]),
      },
    });
    const state = newBridgeState();
    await notifySessionEvent(
      { sessionId: "s1", state: "waiting_input", notify: true },
      deps,
      state,
    );
    const opts = (deps.send as ReturnType<typeof vi.fn>).mock.calls[0]?.[2];
    expect(opts?.keyboard).toEqual([keyPadRow("s1")]);
  });

  it("stays off a finish ping, where there is nothing to steer", async () => {
    const deps = makeDeps({
      observers: {
        list: vi.fn(async () => []),
        add: vi.fn(async () => {}),
        remove: vi.fn(async () => 1),
        chatsFor: vi.fn(async () => [100]),
      },
    });
    await notifySessionEvent(
      { sessionId: "s1", state: "idle", notify: true },
      deps,
      newBridgeState(),
    );
    const opts = (deps.send as ReturnType<typeof vi.fn>).mock.calls[0]?.[2];
    expect(opts).toBeUndefined();
  });

  it("posts a standalone pad for /keys <n>", async () => {
    const deps = makeDeps();
    const state = newBridgeState();
    await handleUpdate(msg(5, "/sessions"), allowed, deps, state);
    await handleUpdate(msg(5, "/keys 1"), allowed, deps, state);
    const last = (deps.send as ReturnType<typeof vi.fn>).mock.calls.at(-1);
    expect(last?.[1]).toContain("Tap a key");
    expect(last?.[2]?.keyboard).toEqual([keyPadRow(SESSIONS[0]!.id)]);
  });

  it("says so when /keys names nothing", async () => {
    const deps = makeDeps();
    await handleUpdate(msg(5, "/keys nope"), allowed, deps, newBridgeState());
    const last = (deps.send as ReturnType<typeof vi.fn>).mock.calls.at(-1);
    expect(last?.[1]).toContain("No session matches");
  });
});

describe("/chains", () => {
  const msg = (text: string): TgUpdate => ({
    update_id: 1,
    message: { message_id: 1, from: { id: 7 }, chat: { id: 100 }, text },
  });
  const allowed = new Set([7]);
  const book = [
    {
      slug: "auth-rewrite",
      state: "active" as const,
      createdAt: 1,
      closedAt: null,
      members: [
        { kind: "session" as const, ref: SESSIONS[0]!.id, addedAt: 1 },
        { kind: "beads" as const, ref: "juancode-dbo.10", title: "chain tools", addedAt: 2 },
      ],
    },
    { slug: "old-thing", state: "inactive" as const, createdAt: 1, closedAt: 5, members: [] },
  ];
  const sent = (deps: TelegramDeps) =>
    (deps.send as ReturnType<typeof vi.fn>).mock.calls.map((c) => c[1] as string);

  it("lists the active chains, numbered, and shows one by its number", async () => {
    const deps = makeDeps({ chains: fakeChainDeps({ book, sessions: SESSIONS }) });
    const state = newBridgeState();
    await handleUpdate(msg("/chains"), allowed, deps, state);
    expect(sent(deps)[0]).toContain("1. auth-rewrite · 1 session, 1 beads issue");
    expect(sent(deps)[0]).not.toContain("old-thing");

    await handleUpdate(msg("/chains 1"), allowed, deps, state);
    const shown = sent(deps)[1]!;
    expect(shown).toContain("auth-rewrite · active");
    expect(shown).toContain(SESSIONS[0]!.title);
    expect(shown).toContain("juancode-dbo.10 · chain tools");
  });

  it("lists every chain with `all`, and shows one by slug", async () => {
    const deps = makeDeps({ chains: fakeChainDeps({ book }) });
    await handleUpdate(msg("/chains all"), allowed, deps, newBridgeState());
    expect(sent(deps)[0]).toContain("2. old-thing (closed) · empty");
    await handleUpdate(msg("/chains old-thing"), allowed, deps, newBridgeState());
    expect(sent(deps)[1]).toContain("No members yet.");
  });

  it("says so when the daemon has no chains or the chain is unknown", async () => {
    const deps = makeDeps({ chains: fakeChainDeps({ supported: false }) });
    await handleUpdate(msg("/chains"), allowed, deps, newBridgeState());
    expect(sent(deps)[0]).toMatch(/^⚠️ Chains are unavailable/);

    const known = makeDeps({ chains: fakeChainDeps({ book }) });
    await handleUpdate(msg("/chains nope"), allowed, known, newBridgeState());
    expect(sent(known)[0]).toBe('⚠️ No chain named "nope".');
    await handleUpdate(msg("/chains 9"), allowed, known, newBridgeState());
    expect(sent(known)[1]).toContain("No chain #9");
  });

  it("never reaches the Oracle", async () => {
    const deps = makeDeps({ chains: fakeChainDeps({ book }) });
    await handleUpdate(msg("/chains"), allowed, deps, newBridgeState());
    expect(deps.chat).not.toHaveBeenCalled();
  });
});

// ── Trust-gate approvals from the phone (juancode-ia9j.23) ───────────────────

describe("approval buttons", () => {
  it("pings the owner, Approve releases the waiting call, a second tap does nothing", async () => {
    const gate = new TrustGate(":memory:", () => ({
      deny: [],
      ask: [{ tool: "*" }],
      allow: [],
      connectors: {},
    }));
    const edits: string[] = [];
    const deps = makeDeps({
      ownerChats: async () => [100],
      approve: (id, d) => gate.resolve(id, d),
      edit: async (_c, _m, text) => void edits.push(text),
    });
    const sent = new Map();
    const pending = new Promise<Extract<GateEvent, { type: "pending" }>>((resolve) => {
      const l = (ev: GateEvent) => {
        void notifyGateEvent(ev, deps, sent);
        if (ev.type === "pending") resolve(ev);
      };
      gateEvents.on("event", l);
    });

    const call = gate.preToolUse({ tool_name: "Bash", tool_input: { command: "git push" } });
    const { approval } = await pending;
    await new Promise((r) => setImmediate(r)); // the prompt is sent long before any tap
    const keyboard = vi.mocked(deps.send).mock.calls[0]![2]!.keyboard!;
    expect(keyboard[0]!.map((b) => b.data)).toEqual([
      `a:y:${approval.id}`,
      `a:A:${approval.id}`,
      `a:n:${approval.id}`,
    ]);
    const tap = (data: string): TgUpdate => ({
      update_id: 1,
      callback_query: { id: "cb", from: { id: 5 }, message: { chat: { id: 100 } }, data },
    });

    await handleUpdate(tap(keyboard[0]![0]!.data), new Set([5]), deps);
    const out = (await call) as { hookSpecificOutput: { permissionDecision: string } };
    expect(out.hookSpecificOutput.permissionDecision).toBe("allow");
    expect(edits).toEqual([expect.stringContaining("✅ Approved")]);

    await handleUpdate(tap(keyboard[0]![2]!.data), new Set([5]), deps);
    expect(deps.answerCallback).toHaveBeenLastCalledWith("cb", expect.stringContaining("expired"));
    gateEvents.removeAllListeners();
    gate.close();
  });
});

describe("approval prompts across a sidecar restart", () => {
  it("edits the old prompt after a restart, and Details shows the full args", async () => {
    const dir = mkdtempSync(join(tmpdir(), "approval-refs-"));
    const path = join(dir, "assistant.sqlite");
    const noRules = () => ({ deny: [], ask: [{ tool: "*" }], allow: [], connectors: {} });
    const gate1 = new TrustGate(path, noRules, 50);
    const store = new ApprovalRefs(path);
    const edits: string[] = [];
    const deps = makeDeps({
      ownerChats: async () => [100],
      edit: async (_c, _m, text) => void edits.push(text),
      approvalArgs: (id) => store.approval(id),
    });
    const pending = new Promise<GateEvent>((resolve) =>
      gateEvents.once("event", (ev) => resolve(ev)),
    );
    const command = `git push origin main # ${"x".repeat(5000)}`;
    // The simulated dead process still has a timer in this test worker. Drain
    // its abandoned call before deleting the fixture; it may reject after close.
    const abandoned = gate1
      .preToolUse({ tool_name: "Bash", tool_input: { command } })
      .catch(() => {});
    const ev = (await pending) as Extract<GateEvent, { type: "pending" }>;
    await notifyGateEvent(ev, deps, new Map(), store);
    gate1.close(); // the sidecar dies with the prompt still on the phone

    new TrustGate(path, noRules).close(); // the next sidecar's gate expires it, silently
    await reconcileApprovalPrompts(deps, store);
    expect(edits).toEqual([expect.stringContaining("⌛ Expired")]);
    expect(store.all()).toEqual([]);

    await handleUpdate(
      {
        update_id: 1,
        callback_query: {
          id: "cb",
          from: { id: 5 },
          message: { chat: { id: 100 } },
          data: `a:i:${ev.approval.id}`,
        },
      },
      new Set([5]),
      deps,
    );
    const details = vi.mocked(deps.send).mock.calls.at(-1)![1];
    expect(details).toContain("git push origin main");
    expect(details.length).toBeLessThanOrEqual(4096);
    await abandoned;
    store.close();
    rmSync(dir, { recursive: true, force: true });
  });

  it("keeps the ref when the edit fails, and edits it on the next pass", async () => {
    const dir = mkdtempSync(join(tmpdir(), "approval-refs-"));
    const path = join(dir, "assistant.sqlite");
    const noRules = () => ({ deny: [], ask: [{ tool: "*" }], allow: [], connectors: {} });
    const gate1 = new TrustGate(path, noRules, 50);
    const store = new ApprovalRefs(path);
    const edits: string[] = [];
    let online = false;
    const deps = makeDeps({
      ownerChats: async () => [100],
      edit: async (_c, _m, text) => {
        if (!online) throw new Error("fetch failed");
        edits.push(text);
      },
    });
    const pending = new Promise<GateEvent>((resolve) =>
      gateEvents.once("event", (ev) => resolve(ev)),
    );
    const abandoned = gate1
      .preToolUse({ tool_name: "Bash", tool_input: { command: "git push" } })
      .catch(() => {});
    await notifyGateEvent(await pending, deps, new Map(), store);
    gate1.close();
    new TrustGate(path, noRules).close(); // restart: expired

    const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
    await reconcileApprovalPrompts(deps, store); // network down at startup
    warn.mockRestore();
    expect(store.all()).toHaveLength(1);
    online = true;
    await reconcileApprovalPrompts(deps, store);
    expect(edits).toEqual([expect.stringContaining("⌛ Expired")]);
    expect(store.all()).toEqual([]);
    await abandoned;
    store.close();
    rmSync(dir, { recursive: true, force: true });
  });
});

describe("presence-aware routing of observer pings", () => {
  const MIN = 60_000;
  const waiting = { sessionId: "aaaa-1111", state: "waiting_input" as const, notify: true };
  const finished = { sessionId: "aaaa-1111", state: "idle" as const, notify: true };

  function setup(
    opts: { mode?: RoutingConfig["mode"]; appConnected?: boolean; quiet?: () => boolean } = {},
  ) {
    const presence = new Presence({
      locked: async () => false,
      idleSeconds: async () => 0,
      appConnected: () => opts.appConnected ?? true,
    });
    const edits: { messageId: number; text: string }[] = [];
    const router = new NotifyRouter(
      presence,
      () => ({ ...DEFAULT_ROUTING, mode: opts.mode ?? "auto" }),
      async (_chatId, messageId, text) => void edits.push({ messageId, text }),
      opts.quiet,
    );
    const deps = makeDeps({
      observers: {
        list: vi.fn(async () => [] as string[]),
        add: vi.fn(async () => {}),
        remove: vi.fn(async () => 1),
        chatsFor: vi.fn(async () => [100]),
      },
      route: (item) => router.route(item),
      resolve: (key) => router.resolve(key),
    });
    const sends = () => (deps.send as ReturnType<typeof vi.fn>).mock.calls;
    return { presence, router, deps, state: newBridgeState(), sends, edits };
  }

  it("a sent needs_input answered on the Mac is edited once, keypad dropped", async () => {
    const { deps, state, sends, edits } = setup({ appConnected: false });
    await notifySessionEvent(waiting, deps, state);
    expect(sends()).toHaveLength(1);
    await notifySessionEvent({ ...waiting, state: "busy", notify: false }, deps, state);
    expect(edits).toEqual([{ messageId: 900, text: `${sends()[0]![1]}\n\n✓ Handled` }]);
    await notifySessionEvent(finished, deps, state); // the finish ping is new, not an edit
    expect(edits).toHaveLength(1);
    expect(sends()).toHaveLength(2);
  });

  it("a chain_ask ping is edited once when its handoff is answered in the app", async () => {
    const { router, deps, edits } = setup();
    await router.track(askKey("h1"), [{ chatId: 100, messageId: 77, text: "❓ slot-03?" }]);
    const handoff = {
      id: "h1",
      chainSlug: "c",
      source: { kind: "session", sessionId: "aaaa-1111" },
      target: { kind: "human" },
      summary: "❓ slot-03?",
      createdAt: 0,
      updatedAt: 0,
    } as const;
    await resolveAnsweredAsks([{ ...handoff, state: "pending" }], deps);
    expect(edits).toEqual([]);
    await resolveAnsweredAsks([{ ...handoff, state: "closed" }], deps);
    await resolveAnsweredAsks([{ ...handoff, state: "closed" }], deps); // whole-book replay
    expect(edits).toEqual([{ messageId: 77, text: "❓ slot-03?\n\n✓ Handled" }]);
  });

  it("at desk: a finished turn sends nothing to Telegram", async () => {
    const { deps, state, sends } = setup();
    await notifySessionEvent(finished, deps, state);
    expect(sends()).toHaveLength(0);
  });

  it("at desk: needs_input waits 5 min, then sends once with the keypad", async () => {
    vi.useFakeTimers();
    try {
      const { deps, state, sends } = setup();
      await notifySessionEvent(waiting, deps, state);
      await notifySessionEvent(waiting, deps, state); // a WS replay must not reset or double it
      await vi.advanceTimersByTimeAsync(5 * MIN - 1);
      expect(sends()).toHaveLength(0);
      await vi.advanceTimersByTimeAsync(1);
      expect(sends()).toHaveLength(1);
      expect(sends()[0]![2]).toEqual({ keyboard: [keyPadRow("aaaa-1111")] });
      expect(deps.outbound.record).toHaveBeenCalledWith(
        expect.objectContaining({ chatId: 100, messageId: 900, sessionId: "aaaa-1111" }),
      );
      await vi.advanceTimersByTimeAsync(30 * MIN);
      expect(sends()).toHaveLength(1);
    } finally {
      vi.useRealTimers();
    }
  });

  it("at desk: needs_input answered on the Mac before 5 min is never sent", async () => {
    vi.useFakeTimers();
    try {
      const { deps, state, sends } = setup();
      await notifySessionEvent(waiting, deps, state);
      await vi.advanceTimersByTimeAsync(2 * MIN);
      await notifySessionEvent({ ...waiting, state: "busy", notify: false }, deps, state);
      await vi.advanceTimersByTimeAsync(30 * MIN);
      expect(sends()).toHaveLength(0);
    } finally {
      vi.useRealTimers();
    }
  });

  it("at desk then away: a held needs_input is sent at once", async () => {
    vi.useFakeTimers();
    try {
      const { presence, deps, state, sends } = setup();
      await notifySessionEvent(waiting, deps, state);
      presence.reportFromApp(true);
      await vi.advanceTimersByTimeAsync(0);
      expect(sends()).toHaveLength(1);
      await vi.advanceTimersByTimeAsync(10 * MIN); // the escalation timer was cancelled
      expect(sends()).toHaveLength(1);
    } finally {
      vi.useRealTimers();
    }
  });

  it("away: needs_input and a finished turn send immediately", async () => {
    const { deps, state, sends } = setup({ appConnected: false });
    await notifySessionEvent(waiting, deps, state);
    expect(sends()).toHaveLength(1);
    await notifySessionEvent(finished, deps, state);
    expect(sends()).toHaveLength(2);
  });

  it("mode=always at desk sends everything immediately, as before routing", async () => {
    const { deps, state, sends } = setup({ mode: "always" });
    await notifySessionEvent(waiting, deps, state);
    await notifySessionEvent(finished, deps, state);
    expect(sends()).toHaveLength(2);
  });

  it("at desk: an undelivered prompt is held, a stuck loop and usage are dropped", async () => {
    vi.useFakeTimers();
    try {
      const { deps, state, sends } = setup();
      const stuck = (kind: "repeat" | "undelivered") =>
        ({ sessionId: "aaaa-1111", kind, run: 0, quietMs: 0, advice: "x" }) as const;
      await notifyStuckEvent(stuck("repeat"), deps, state);
      await notifyStuckEvent(stuck("undelivered"), deps, state);
      expect(sends()).toHaveLength(0);
      await vi.advanceTimersByTimeAsync(5 * MIN);
      expect(sends()).toHaveLength(1);
      expect(sends()[0]![1]).toContain("📭");
    } finally {
      vi.useRealTimers();
    }
  });

  const pendingApproval = (id: string): GateEvent => ({
    type: "pending",
    approval: {
      id,
      hash: "h",
      tool: "Bash",
      summary: "git push",
      sessionId: null,
      state: "pending",
      createdAt: "",
      resolvedAt: null,
    },
    why: "ask rule",
    reason: null,
  });

  it("at desk: an approval answered on the Mac never reaches Telegram; an open one escalates", async () => {
    vi.useFakeTimers();
    try {
      const { deps, sends } = setup();
      deps.ownerChats = async () => [100];
      const sent = new Map();
      await notifyGateEvent(pendingApproval("ap-1"), deps, sent);
      await notifyGateEvent(pendingApproval("ap-2"), deps, sent);
      await vi.advanceTimersByTimeAsync(MIN);
      await notifyGateEvent({ type: "resolved", id: "ap-1", state: "approved" }, deps, sent);
      expect(sends()).toHaveLength(0);
      await vi.advanceTimersByTimeAsync(4 * MIN);
      expect(sends()).toHaveLength(1);
      expect(sends()[0]![2]!.keyboard![0]![0]!.data).toBe("a:y:ap-2");
    } finally {
      vi.useRealTimers();
    }
  });

  it("quiet hours hold blocking even when away, let urgent through, and release when over", async () => {
    let quiet = true;
    const { router, deps, state, sends } = setup({ appConnected: false, quiet: () => quiet });
    await notifySessionEvent(waiting, deps, state);
    expect(sends()).toHaveLength(0);
    const urgent = vi.fn(async () => {});
    expect(await router.route({ key: "dispatch:d-1", class: "urgent", send: urgent })).toBe("sent");
    expect(urgent).toHaveBeenCalledTimes(1);
    await router.flushQuiet();
    expect(sends()).toHaveLength(0);
    quiet = false;
    await router.flushQuiet();
    expect(sends()).toHaveLength(1);
    expect(router.heldKeys()).toEqual([]);
  });

  it("at desk: oracle notify says held, and escalates with its reply route", async () => {
    vi.useFakeTimers();
    try {
      const { router } = setup();
      const send = vi.fn(async () => 42);
      const record = vi.fn(async () => {});
      const result = await notifyOracleText(
        "sess-1",
        "which slot?",
        { token: "t", allowedUserIds: new Set([7]) },
        send,
        async () => [],
        async () => [7],
        record,
        "handoff-1",
        (item) => router.route(item),
      );
      expect(result).toEqual({ chatIds: [], title: "sess-1", routed: "held" });
      expect(send).not.toHaveBeenCalled();
      await vi.advanceTimersByTimeAsync(5 * MIN);
      expect(send).toHaveBeenCalledTimes(1);
      expect(record).toHaveBeenCalledWith(expect.objectContaining({ handoffId: "handoff-1" }));
    } finally {
      vi.useRealTimers();
    }
  });
});

describe("poll loop with a slow hand-over", () => {
  let dir: string;
  let bridge: AbortController | null = null;
  const prevDir = process.env.JUANCODE_ORACLE_DIR;

  beforeEach(() => {
    dir = mkdtempSync(join(tmpdir(), "telegram-loop-"));
    process.env.JUANCODE_ORACLE_DIR = dir;
  });

  afterEach(() => {
    bridge?.abort();
    bridge = null;
    vi.unstubAllGlobals();
    if (prevDir === undefined) delete process.env.JUANCODE_ORACLE_DIR;
    else process.env.JUANCODE_ORACLE_DIR = prevDir;
    rmSync(dir, { recursive: true, force: true });
  });

  /** A Bot API holding `updates`: like Telegram, it drops one only once a later poll's
   *  offset passes it, so a new bridge gets the unconfirmed ones again. */
  function fakeTelegram(updates: TgUpdate[]) {
    vi.stubGlobal(
      "fetch",
      vi.fn(async (url: string) => {
        const offset = Number(new URL(url).searchParams.get("offset"));
        await new Promise((done) => setTimeout(done, 2));
        const result = updates.filter((u) => u.update_id >= offset);
        return new Response(JSON.stringify({ ok: true, result }));
      }),
    );
  }

  /** `chat` turns that end only when the test says so. */
  function heldChat() {
    const started: { text: string; sessionId: string | null; chatId: number }[] = [];
    const settle = new Map<string, { ok: (sessionId: string) => void; fail: () => void }>();
    const chat: TelegramDeps["chat"] = (text, sessionId, chatId) => {
      started.push({ text, sessionId, chatId });
      return new Promise((resolve, reject) =>
        settle.set(text, {
          ok: (sessionId) => resolve({ sessionId, note: "", prompt: false }),
          fail: () => reject(new Error("turn blew up")),
        }),
      );
    };
    return { chat, started, settle, texts: () => started.map((t) => t.text) };
  }

  const inbox: TelegramDeps["inbox"] = {
    claim: claimUpdate,
    begin: beginTurn,
    finish: finishTurn,
    unfinished: unfinishedTurns,
  };

  const start = (deps: TelegramDeps) => {
    const none = () => {};
    const config = { token: "tok", allowedUserIds: new Set([5]) };
    bridge = startTelegramBridge(config, deps, none, none, none, none, none);
  };

  const at = (id: number, text: string, chatId = 100): TgUpdate => ({
    ...msg(5, text, chatId, id),
    update_id: id,
  });

  it("handles replies, buttons and commands while a turn runs, in its chat and others", async () => {
    const { chat, texts } = heldChat();
    const deps = makeDeps({
      chat,
      inbox,
      outbound: {
        record: vi.fn(async () => {}),
        lookup: vi.fn(async (_chat: number, id: number) =>
          id === 33 ? { sessionId: "aaaa-1111", title: "fix tests" } : null,
        ),
      },
    });
    const reply = at(2, "ship it");
    reply.message!.reply_to_message = { message_id: 33 };
    fakeTelegram([
      at(1, "long job"),
      reply,
      {
        update_id: 3,
        callback_query: {
          id: "cb",
          from: { id: 5 },
          message: { message_id: 3, chat: { id: 100 } },
          data: "k:esc:aaaa-1111",
        },
      },
      at(4, "/help"),
      at(5, "/help", 200),
      at(6, "hi from elsewhere", 200),
    ]);
    start(deps);

    await vi.waitFor(() => expect(texts()).toEqual(["long job", "hi from elsewhere"]));
    expect(deps.queue).toHaveBeenCalledWith("aaaa-1111", ["ship it"]);
    expect(deps.keys).toHaveBeenCalledWith("aaaa-1111", ["esc"]);
    expect(deps.send).toHaveBeenCalledWith(100, expect.stringContaining("/sessions"));
    expect(deps.send).toHaveBeenCalledWith(200, expect.stringContaining("/sessions"));
  });

  it("runs one chat's messages one at a time and in order", async () => {
    const { chat, texts, settle, started } = heldChat();
    const deps = makeDeps({
      chat,
      inbox,
      getSession: chatBinding,
      setSession: bindChat,
    });
    const voice = { ...voiceMsg(5, "F", { messageId: 2 }), update_id: 2 };
    fakeTelegram([at(1, "first"), voice, at(3, "third"), at(4, "/help")]);
    start(deps);

    await vi.waitFor(() =>
      expect(deps.send).toHaveBeenCalledWith(100, expect.stringContaining("/sessions")),
    );
    expect(texts()).toEqual(["first"]);
    expect(deps.react).toHaveBeenCalledWith(100, 3, "👀"); // waiting, but received
    settle.get("first")!.ok("s-1");
    await vi.waitFor(() => expect(texts()).toEqual(["first", "transcribed text"]));
    settle.get("transcribed text")!.ok("s-1");
    await vi.waitFor(() => expect(texts()).toHaveLength(3));
    expect(started[2]).toEqual({ text: "third", sessionId: "s-1", chatId: 100 });
  });

  it("survives a turn that throws: the chat's queue and the loop both go on", async () => {
    vi.spyOn(console, "error").mockImplementation(() => {});
    const updates = [at(1, "bad"), at(2, "next")];
    const { chat, texts, settle } = heldChat();
    const deps = makeDeps({ chat, inbox });
    fakeTelegram(updates);
    start(deps);

    await vi.waitFor(() => expect(texts()).toEqual(["bad"]));
    settle.get("bad")!.fail();
    await vi.waitFor(() => expect(texts()).toEqual(["bad", "next"]));
    updates.push(at(3, "/help"));
    await vi.waitFor(() =>
      expect(deps.send).toHaveBeenCalledWith(100, expect.stringContaining("/sessions")),
    );
  });

  it("never re-runs a redelivered turn after a restart, and tells the chat", async () => {
    // Every poll returns everything: the confirmation of the first poll never arrived.
    const updates = [at(1, "book it"), at(2, "and this")];
    const before = heldChat();
    fakeTelegram(updates);
    start(makeDeps({ chat: before.chat, inbox }));
    await vi.waitFor(async () => {
      expect(before.texts()).toEqual(["book it"]);
      expect(await unfinishedTurns()).toHaveLength(2);
    });
    bridge!.abort(); // the process dies with one turn running and one queued

    const after = heldChat();
    const deps = makeDeps({ chat: after.chat, inbox });
    updates.push(at(3, "new one"));
    start(deps);
    await vi.waitFor(() => expect(after.texts()).toEqual(["new one"]));
    expect(deps.send).toHaveBeenCalledTimes(2);
    expect(deps.send).toHaveBeenCalledWith(100, expect.stringContaining("book it"));
    expect(deps.send).toHaveBeenCalledWith(100, expect.stringContaining("and this"));
    expect((await unfinishedTurns()).map((t) => t.updateId)).toEqual([3]);
  });

  it("keeps /new fresh: turns accepted before it finish in the old thread", async () => {
    await bindChat(100, "old");
    const { chat, started, settle, texts } = heldChat();
    const updates = [at(1, "a"), at(2, "b"), at(3, "/new")];
    const deps = makeDeps({
      chat,
      inbox,
      getSession: chatBinding,
      setSession: bindChat,
    });
    fakeTelegram(updates);
    start(deps);
    await vi.waitFor(() =>
      expect(deps.send).toHaveBeenCalledWith(100, expect.stringContaining("new conversation")),
    );
    updates.push(at(4, "c"));
    settle.get("a")!.ok("old-2");
    await vi.waitFor(() => expect(texts()).toEqual(["a", "b"]));
    settle.get("b")!.ok("old-3");
    await vi.waitFor(() => expect(texts()).toEqual(["a", "b", "c"]));
    expect(started.map((t) => t.sessionId)).toEqual(["old", "old-2", null]);
  });
});

describe("the answer goes back to the chat that asked", () => {
  let dir: string;
  const prev = process.env.JUANCODE_ORACLE_DIR;
  beforeEach(() => {
    dir = mkdtempSync(join(tmpdir(), "oracle-awaits-test-"));
    process.env.JUANCODE_ORACLE_DIR = dir;
  });
  afterEach(() => {
    if (prev === undefined) delete process.env.JUANCODE_ORACLE_DIR;
    else process.env.JUANCODE_ORACLE_DIR = prev;
    rmSync(dir, { recursive: true, force: true });
  });

  const stillQueued = new Set<string>();
  const awaiting = (overrides: Partial<TelegramDeps> = {}) =>
    makeDeps({
      awaits: {
        add: awaitReply,
        list: awaitedReplies,
        remove: dropAwaited,
        queuedIds: async () => stillQueued,
      },
      // At the desk the router drops info pings; an awaited answer must not use it.
      route: vi.fn(async () => "dropped" as const),
      ...overrides,
    });
  const finish: SessionActivityEvent = { sessionId: "aaaa-1111", state: "idle", notify: true };
  const busy: SessionActivityEvent = { sessionId: "aaaa-1111", state: "busy", notify: false };
  const turn = async (deps: TelegramDeps, state: BridgeState) => {
    await notifySessionEvent(busy, deps, state);
    await notifySessionEvent(finish, deps, state);
  };

  it("sends a reply's answer once, even after a restart", async () => {
    const note = { sessionId: "aaaa-1111", title: "fix tests" };
    const deps = awaiting({
      outbound: { record: vi.fn(async () => {}), lookup: vi.fn(async () => note) },
    });
    const reply = msg(5, "status?");
    reply.message!.reply_to_message = { message_id: 33 };
    await handleUpdate(reply, new Set([5]), deps);

    const restarted = awaiting();
    const state = newBridgeState();
    await turn(restarted, state);
    await turn(restarted, state);
    expect(restarted.send).toHaveBeenCalledTimes(1);
    expect(restarted.send).toHaveBeenCalledWith(100, expect.stringContaining("fix tests"));
  });

  it("waits out the turn that was running when the message was queued", async () => {
    await awaitReply(100, "aaaa-1111", "q1");
    const deps = awaiting();
    const state = newBridgeState();
    stillQueued.add("q1");
    await turn(deps, state);
    expect(deps.send).not.toHaveBeenCalled();
    stillQueued.delete("q1");
    await turn(deps, state);
    await turn(deps, state);
    expect(deps.send).toHaveBeenCalledTimes(1);
  });

  it("tells the chat that asked about a chain worker, and nobody else", async () => {
    await awaitReply(100, "aaaa-1111", "q1");
    const chain = {
      slug: "c",
      members: [
        { kind: "session", ref: "boss", role: "orchestrator" },
        { kind: "session", ref: "aaaa-1111" },
      ],
    } as unknown as Chain;
    const deps = awaiting({
      chains: fakeChainDeps({ book: [chain] }),
      observers: { ...makeDeps().observers, chatsFor: vi.fn(async () => [200]) },
      originChat: vi.fn(async () => 300),
    });
    const state = newBridgeState();
    await turn(deps, state);
    await turn(deps, state);
    expect(vi.mocked(deps.send).mock.calls.map((c) => c[0])).toEqual([100]);
    expect(deps.route).not.toHaveBeenCalled();
  });

  // An Assistant conversation (juancode-krvn.16): the whole reply, from the transcript.
  const said = (seq: number, role: SessionMessage["role"], text: string, atMs = Date.now()) => ({
    seq,
    role,
    text,
    atMs,
  });
  const chatting = (messages: SessionMessage[], overrides: Partial<TelegramDeps> = {}) =>
    awaiting({
      isConversation: async () => true,
      getSession: vi.fn(async () => "aaaa-1111"),
      messages: async () => messages,
      ...overrides,
    });
  const owe = (text = "how is it going", itemId = "q1", at = Date.now() - 60_000) =>
    awaitReply(100, "aaaa-1111", itemId, at, text);

  it("answers a conversation's chat with the full reply, which a reply continues", async () => {
    await owe();
    const long = "y".repeat(5000);
    const deps = chatting([said(1, "user", "how is\nit going"), said(2, "assistant", long)], {
      observers: { ...makeDeps().observers, chatsFor: vi.fn(async () => [100]) }, // no ping on top
    });
    const state = newBridgeState();
    await turn(deps, state);
    const texts = vi.mocked(deps.send).mock.calls.map((c) => c[1]);
    expect(texts.join("")).toBe(long);
    expect(deps.outbound.record).toHaveBeenCalledWith(expect.objectContaining({ chat: true }));

    const ref = { sessionId: "aaaa-1111", title: "fix tests", chat: true };
    const next = makeDeps({
      outbound: { record: vi.fn(async () => {}), lookup: vi.fn(async () => ref) },
      getSession: vi.fn(async () => "other"),
    });
    const reply = msg(5, "and then?");
    reply.message!.reply_to_message = { message_id: 33 };
    await handleUpdate(reply, new Set([5]), next);
    expect(next.chat).toHaveBeenCalledWith("and then?", "aaaa-1111", 100);
    expect(next.setSession).not.toHaveBeenCalled();
  });

  it("delivers once an answer whose turn ended while the sidecar was down", async () => {
    await owe();
    const deps = chatting([
      said(1, "user", "how is it going"),
      said(2, "toolCall", "{}"),
      said(3, "assistant", "all green"),
      said(4, "user", "typed on the Mac later"),
      said(5, "assistant", "not for the phone"),
    ]);
    const state = newBridgeState();
    // Running, with no activity reported since the restart: the transcript decides.
    deps.turnEnded = async () => false;
    await sweepAwaits(deps, state);
    expect(deps.send).not.toHaveBeenCalled();
    deps.turnEnded = async () => true;
    await Promise.all([sweepAwaits(deps, state), notifySessionEvent(finish, deps, state)]);
    await sweepAwaits(deps, state);
    expect(vi.mocked(deps.send).mock.calls).toEqual([[100, "all green"]]);
  });

  it("does not take a working turn's text for its answer, and says when it died", async () => {
    await owe();
    const messages = [
      said(1, "user", "how is it going"),
      said(2, "assistant", "let me look"),
      said(3, "toolCall", "{}"),
    ];
    const state = newBridgeState();
    state.activity.set("aaaa-1111", "idle");
    const deps = chatting(messages);
    await sweepAwaits(deps, state);
    expect(deps.send).not.toHaveBeenCalled();
    const dead = [{ ...SESSIONS[0]!, status: "exited" }];
    const after = chatting(messages.slice(0, 1), { sessions: async () => dead });
    await sweepAwaits(after, state);
    await sweepAwaits(after, state);
    expect(vi.mocked(after.send).mock.calls).toEqual([
      [100, expect.stringContaining("stopped before it answered")],
    ]);
  });

  it("keeps the answer owed while Telegram is unreachable", async () => {
    vi.spyOn(console, "error").mockImplementation(() => {});
    await owe();
    const messages = [said(1, "user", "how is it going"), said(2, "assistant", "all green")];
    const state = newBridgeState();
    state.activity.set("aaaa-1111", "idle");
    const down = chatting(messages, { send: vi.fn(async () => Promise.reject(new Error("net"))) });
    await sweepAwaits(down, state);
    const up = chatting(messages);
    await sweepAwaits(up, state);
    expect(up.send).toHaveBeenCalledTimes(1);
  });

  it("tells the waiting chat about a prompt that holds its answer up", async () => {
    await owe();
    const deps = chatting([], { route: undefined });
    const ask = { sessionId: "aaaa-1111", state: "waiting_input", notify: true } as const;
    await notifySessionEvent(ask, deps, newBridgeState());
    expect(deps.send).toHaveBeenCalledWith(100, expect.any(String), {
      keyboard: [keyPadRow("aaaa-1111")],
    });
    expect(await awaitedReplies("aaaa-1111")).toHaveLength(1);
  });

  it("keeps every record and subscription written at the same time", async () => {
    const chats = [1, 2, 3, 4, 5, 6];
    await Promise.all(chats.map((c) => awaitReply(c, "s")));
    await Promise.all(chats.map((c) => observeSession(c, "s")));
    expect(await awaitedReplies("s")).toHaveLength(chats.length);
    expect(await observerChats("s")).toEqual(chats);
  });
});
