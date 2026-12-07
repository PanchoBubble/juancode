// chain_ask through the router (juancode-spvz.3): a question answered on the Mac
// within the escalation delay never reaches Telegram.
import { describe, expect, it, vi } from "vitest";
import type * as NativeEvents from "./native-events.ts";
import type { Handoff } from "./native-events.ts";

let book: Handoff[] | null = null;
vi.mock("./native-events.ts", async (importOriginal) => ({
  ...(await importOriginal<typeof NativeEvents>()),
  handoffs: () => book,
}));

const { notifyOracleText } = await import("./telegram.ts");
const { DEFAULT_ROUTING, NotifyRouter } = await import("./notify-router.ts");

const MIN = 60_000;
const handoff = (state: Handoff["state"]): Handoff => ({
  id: "h-1",
  chainSlug: "c",
  source: { kind: "session", sessionId: "sess-1" },
  target: { kind: "human" },
  summary: "q",
  createdAt: 0,
  updatedAt: 0,
  state,
});

async function ask() {
  const atDesk = { isAway: async () => false, onAway: () => () => {} };
  const edits: number[] = [];
  const edit = async (_chat: number, messageId: number) => void edits.push(messageId);
  const router = new NotifyRouter(atDesk, () => DEFAULT_ROUTING, edit);
  const send = vi.fn(async () => 42);
  const result = await notifyOracleText(
    "sess-1",
    "which slot?",
    { token: "t", allowedUserIds: new Set([7]) },
    send,
    async () => [],
    async () => [7],
    async () => {},
    "h-1",
    (item) => router.route(item),
  );
  return { result, send, router, edits };
}

describe("chain_ask routing at desk", () => {
  it("acknowledged on the Mac within 5 min: never sent", async () => {
    vi.useFakeTimers();
    try {
      book = [handoff("pending")];
      const { result, send } = await ask();
      expect(result.routed).toBe("held");
      await vi.advanceTimersByTimeAsync(2 * MIN);
      book = [handoff("acknowledged")];
      await vi.advanceTimersByTimeAsync(10 * MIN);
      expect(send).not.toHaveBeenCalled();
    } finally {
      vi.useRealTimers();
    }
  });

  it("still pending after 5 min: sent", async () => {
    vi.useFakeTimers();
    try {
      book = [handoff("pending")];
      const { send } = await ask();
      await vi.advanceTimersByTimeAsync(5 * MIN);
      expect(send).toHaveBeenCalledTimes(1);
    } finally {
      vi.useRealTimers();
    }
  });

  // juancode-spvz.5 on top of .3: the escalated ping is cleared once when answered.
  it("escalated, then answered in the app: its message is edited once", async () => {
    vi.useFakeTimers();
    try {
      book = [handoff("pending")];
      const { router, edits } = await ask();
      await vi.advanceTimersByTimeAsync(5 * MIN);
      await router.resolve("ask:h-1");
      await router.resolve("ask:h-1"); // whole-book replay
      expect(edits).toEqual([42]);
    } finally {
      vi.useRealTimers();
    }
  });
});
