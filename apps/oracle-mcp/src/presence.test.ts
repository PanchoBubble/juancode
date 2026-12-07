import { describe, expect, it, vi } from "vitest";
import { Presence, parseIdleSeconds, parseLocked, type PresenceReaders } from "./presence.ts";

function readers(over: Partial<PresenceReaders> = {}): PresenceReaders {
  return {
    locked: async () => false,
    idleSeconds: async () => 10,
    appConnected: () => true,
    ...over,
  };
}

describe("presence", () => {
  it("is present only when every signal says so", async () => {
    expect(await new Presence(readers()).isAway()).toBe(false);
  });

  it.each<[string, Partial<PresenceReaders>]>([
    ["locked", { locked: async () => true }],
    ["idle past the threshold", { idleSeconds: async () => 180 }],
    ["app disconnected", { appConnected: () => false }],
  ])("is away when %s", async (_name, over) => {
    expect(await new Presence(readers(over)).isAway()).toBe(true);
  });

  it("counts a failed lock/idle read as present, logging each distinct error once", async () => {
    const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
    try {
      let err = "ioreg: timeout";
      const p = new Presence(readers({ idleSeconds: () => Promise.reject(new Error(err)) }));
      expect(await p.isAway()).toBe(false);
      expect(await p.isAway()).toBe(false);
      err = "HIDIdleTime not found";
      expect(await p.isAway()).toBe(false);
      expect(warn.mock.calls.map((c) => c[1])).toEqual(["ioreg: timeout", "HIDIdleTime not found"]);
    } finally {
      warn.mockRestore();
    }
  });

  it.each<[string, Partial<PresenceReaders>, string]>([
    ["present", {}, "present"],
    ["locked", { locked: async () => true }, "locked"],
    ["idle", { idleSeconds: async () => 180 }, "idle"],
    ["app disconnected", { appConnected: () => false }, "app disconnected"],
    ["read failure", { locked: () => Promise.reject(new Error("ioreg")) }, "read failure"],
  ])("names the reason: %s", async (_name, over, reason) => {
    expect(await new Presence(readers(over)).awayReason()).toBe(reason);
  });

  it("is away while the app reports the display asleep, and fires onAway on that report", async () => {
    const p = new Presence(readers());
    let fired = 0;
    const off = p.onAway(() => fired++);
    p.reportFromApp(true);
    expect(await p.isAway()).toBe(true);
    p.reportFromApp(false);
    expect(await p.isAway()).toBe(false);
    expect(fired).toBe(1);
    off();
    p.reportFromApp(true);
    expect(fired).toBe(1);
  });

  it("parses ioreg output", () => {
    expect(parseLocked('  "IOConsoleLocked" = Yes\n')).toBe(true);
    expect(parseLocked('"IOConsoleLocked" = No')).toBe(false);
    expect(parseIdleSeconds('| |   "HIDIdleTime" = 254295916')).toBeCloseTo(0.254, 2);
    expect(() => parseLocked("nothing")).toThrow();
  });
});
