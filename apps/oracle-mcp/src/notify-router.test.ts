import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { describe, expect, it, vi } from "vitest";
import { DEFAULT_ROUTING, NotifyRouter, OPEN_TTL_MS, readRoutingConfig } from "./notify-router.ts";

describe("readRoutingConfig", () => {
  it("defaults when the file is missing, and per field when a value is bad", () => {
    const dir = mkdtempSync(join(tmpdir(), "notify-routing-"));
    try {
      const path = join(dir, "notify-routing.json");
      expect(readRoutingConfig(path)).toEqual(DEFAULT_ROUTING);
      writeFileSync(path, JSON.stringify({ mode: "always", escalateMinutes: 1, idleMinutes: -2 }));
      expect(readRoutingConfig(path)).toEqual({
        ...DEFAULT_ROUTING,
        mode: "always",
        escalateMinutes: 1,
      });
      writeFileSync(path, "{not json");
      expect(readRoutingConfig(path)).toEqual(DEFAULT_ROUTING);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });
});

describe("NotifyRouter", () => {
  it("mode=never drops blocking even when away, but urgent always sends", async () => {
    const presence = { isAway: async () => true, onAway: () => () => {} };
    const router = new NotifyRouter(presence, () => ({ ...DEFAULT_ROUTING, mode: "never" }));
    const send = vi.fn(async () => {});
    await router.route({ key: "a", class: "blocking", send });
    expect(send).not.toHaveBeenCalled();
    await router.route({ key: "b", class: "urgent", send });
    expect(send).toHaveBeenCalledTimes(1);
    expect(router.heldKeys()).toEqual([]);
  });

  it("logs one line per decision: key, class, outcome and the presence reason", async () => {
    const log = vi.spyOn(console, "log").mockImplementation(() => {});
    try {
      let reason = "present";
      const presence = {
        isAway: async () => reason !== "present",
        awayReason: async () => reason,
        onAway: () => () => {},
      };
      const router = new NotifyRouter(presence, () => DEFAULT_ROUTING);
      const send = vi.fn(async () => {});
      await router.route({ key: "i", class: "info", send });
      await router.route({ key: "b", class: "blocking", send });
      reason = "read failure"; // app connected, lock/idle unreadable: at the desk, not paged
      await router.route({ key: "r", class: "blocking", send });
      reason = "locked";
      await router.route({ key: "b2", class: "blocking", send });
      const notice = { title: "t", body: "b" };
      await router.route({ key: "n", class: "blocking", send, notice });
      const lines = log.mock.calls.map((c) => String(c[0]));
      expect(lines).toEqual([
        'notify-router key=i class=info outcome=dropped why="present"',
        'notify-router key=b class=blocking outcome=held why="present"',
        'notify-router key=r class=blocking outcome=held why="read failure"',
        'notify-router key=b2 class=blocking outcome=sent why="away: locked"',
        'notify-router key=n class=blocking outcome=sent why="away: locked" mac=banner',
      ]);
      expect(send).toHaveBeenCalledTimes(2);
      void router.resolve("b");
      void router.resolve("r");
    } finally {
      log.mockRestore();
    }
  });

  it("a held item resolved before it escalates is dropped, and a re-ask gets a fresh deadline", async () => {
    vi.useFakeTimers();
    const log = vi.spyOn(console, "log").mockImplementation(() => {});
    try {
      const presence = { isAway: async () => false, onAway: () => () => {} };
      const router = new NotifyRouter(presence, () => DEFAULT_ROUTING);
      const send = vi.fn(async () => {});
      await router.route({ key: "s", class: "blocking", send });
      await vi.advanceTimersByTimeAsync(4 * 60_000);
      await router.resolve("s"); // answered on the Mac
      expect(router.heldKeys()).toEqual([]);
      expect(log).toHaveBeenLastCalledWith(
        'notify-router key=s class=blocking outcome=dropped why="resolved while held"',
      );
      await router.route({ key: "s", class: "blocking", send }); // asks again
      await vi.advanceTimersByTimeAsync(4 * 60_000); // 8 min after the first ask, 4 after this
      expect(send).not.toHaveBeenCalled();
      await vi.advanceTimersByTimeAsync(60_000);
      expect(send).toHaveBeenCalledTimes(1);
    } finally {
      log.mockRestore();
      vi.useRealTimers();
    }
  });

  it("an edit failure is logged, other messages are still edited and routing goes on", async () => {
    const presence = { isAway: async () => true, onAway: () => () => {} };
    const edit = vi.fn(async (_c: number, m: number) => {
      if (m === 1) throw new Error("400 message to edit not found");
    });
    const router = new NotifyRouter(presence, () => DEFAULT_ROUTING, edit);
    const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
    try {
      await router.route({
        key: "s",
        class: "blocking",
        send: async () => [
          { chatId: 9, messageId: 1, text: "a" },
          { chatId: 9, messageId: 2, text: "b" },
        ],
      });
      await router.resolve("s");
      expect(edit).toHaveBeenCalledTimes(2);
      expect(edit).toHaveBeenLastCalledWith(9, 2, "b\n\n✓ Handled");
      expect(warn).toHaveBeenCalledWith("notify s edit failed:", "400 message to edit not found");
      const send = vi.fn(async () => {});
      await router.route({ key: "t", class: "blocking", send });
      expect(send).toHaveBeenCalledTimes(1);
    } finally {
      warn.mockRestore();
    }
  });

  it("an item resolved while its send was in flight is edited at once", async () => {
    const presence = { isAway: async () => true, onAway: () => () => {} };
    const edit = vi.fn(async () => {});
    const router = new NotifyRouter(presence, () => DEFAULT_ROUTING, edit);
    await router.route({
      key: "s",
      class: "blocking",
      send: async () => [{ chatId: 9, messageId: 1, text: "a" }],
      isResolved: () => true,
    });
    expect(edit).toHaveBeenCalledTimes(1);
    await router.resolve("s");
    expect(edit).toHaveBeenCalledTimes(1);
  });

  it("lists items with a notice until they resolve, with a stable id and escalation time", async () => {
    const presence = { isAway: async () => false, onAway: () => () => {} };
    const router = new NotifyRouter(presence, () => DEFAULT_ROUTING);
    let answered = false;
    const send = vi.fn(async () => {});
    const notice = { title: "Question for you", body: "slot-03 or main?", sessionId: "s1" };
    const ask = { key: "ask:h1", class: "blocking" as const, send, notice };
    await router.route({ ...ask, isResolved: () => answered });
    await router.route({
      key: "usage:s1",
      class: "info",
      send,
      notice: { ...notice, title: "Usage" },
    });
    await router.route({ key: "session:s2", class: "blocking", send }); // has its own banner
    const [q, u, ...rest] = router.openItems();
    expect(rest).toEqual([]);
    expect(q).toMatchObject({ ...notice, class: "blocking" });
    expect(q!.heldUntil).toBeGreaterThan(Date.now());
    expect(u).toMatchObject({ title: "Usage", class: "info", heldUntil: null });

    // A replay of the same question keeps its id: the app must not banner it twice.
    await router.route({ ...ask, isResolved: () => answered });
    expect(router.openItems()[0]!.id).toBe(q!.id);

    answered = true; // answered in the app: gone without anyone calling resolve()
    expect(router.openItems().map((i) => i.title)).toEqual(["Usage"]);
    await router.resolve("usage:s1");
    expect(router.openItems()).toEqual([]);

    // Nothing can resolve a notice with no isResolved, so it ages out.
    await router.route({ key: "oracle:s1:1", class: "blocking", send, notice });
    expect(router.openItems(Date.now() + OPEN_TTL_MS + 1)).toEqual([]);
    await router.resolve("ask:h1"); // clears the escalation timer
    await router.resolve("oracle:s1:1");
  });

  it("clearing a feed row (Today's Task/Clear) does not wait on a hung Telegram edit", async () => {
    const presence = { isAway: async () => true, onAway: () => () => {} };
    const edit = vi.fn(() => new Promise<void>(() => {})); // Telegram never answers
    const router = new NotifyRouter(presence, () => DEFAULT_ROUTING, edit);
    const summary = { title: "Needs your input", body: "", sessionId: "s1" };
    await router.route({
      key: "session:s1",
      class: "blocking",
      send: async () => [{ chatId: 9, messageId: 1, text: "a" }],
      summary,
    });
    const [row] = router.feedItems();
    expect(await router.dismiss([row!.id])).toHaveLength(1);
    expect(router.feedItems()).toEqual([]);
    expect(edit).toHaveBeenCalledTimes(1); // still marked handled there, in the background
  });

  it("keeps routed items in the Today feed; clearing one resolves it so it never escalates", async () => {
    vi.useFakeTimers();
    try {
      const presence = { isAway: async () => false, onAway: () => () => {} };
      const router = new NotifyRouter(presence, () => DEFAULT_ROUTING);
      const send = vi.fn(async () => {});
      const summary = { title: "Needs your input", body: "", sessionId: "s1" };
      await router.route({ key: "session:s1", class: "blocking", send, summary });
      await router.route({ key: "plain", class: "blocking", send }); // nothing to show
      await router.route({ key: "session:s1", class: "blocking", send, summary }); // replay
      const [row, ...rest] = router.feedItems();
      expect(rest).toEqual([]);
      expect(row).toMatchObject({ ...summary, key: "session:s1", resolved: false });
      expect(router.openItems()).toEqual([]); // summary is not a banner

      await router.dismiss([row!.id]);
      expect(router.feedItems()).toEqual([]);
      expect(router.heldKeys()).toEqual(["plain"]);
      await vi.advanceTimersByTimeAsync(DEFAULT_ROUTING.escalateMinutes * 60_000);
      expect(send).toHaveBeenCalledTimes(1); // only "plain" escalated

      await router.route({ key: "a", class: "info", send, summary, isResolved: () => true });
      await router.route({ key: "b", class: "info", send, summary });
      expect(router.feedItems().map((e) => [e.key, e.resolved])).toEqual([
        ["a", true],
        ["b", false],
      ]);
      await router.dismiss();
      expect(router.feedItems()).toEqual([]);
    } finally {
      vi.useRealTimers();
    }
  });
});
