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
});
