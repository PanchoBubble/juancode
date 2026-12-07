import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { describe, expect, it, vi } from "vitest";
import { DEFAULT_ROUTING, NotifyRouter, readRoutingConfig } from "./notify-router.ts";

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
});
