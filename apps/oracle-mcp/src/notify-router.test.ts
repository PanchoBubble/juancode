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
});
