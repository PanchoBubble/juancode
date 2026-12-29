import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import {
  claimUpdate,
  clearTelegramSession,
  getTelegramSession,
  setTelegramSession,
} from "./telegram-store.ts";

describe("telegram session store", () => {
  let dir: string;
  const prev = process.env.JUANCODE_ORACLE_DIR;

  beforeEach(() => {
    dir = mkdtempSync(join(tmpdir(), "oracle-telegram-test-"));
    process.env.JUANCODE_ORACLE_DIR = dir;
  });

  afterEach(() => {
    if (prev === undefined) delete process.env.JUANCODE_ORACLE_DIR;
    else process.env.JUANCODE_ORACLE_DIR = prev;
    rmSync(dir, { recursive: true, force: true });
  });

  it("returns null for an unknown chat", async () => {
    expect(await getTelegramSession(42)).toBeNull();
  });

  it("binds a chat to a session id", async () => {
    await setTelegramSession(42, "sess-1", 1000);
    expect(await getTelegramSession(42)).toBe("sess-1");
  });

  it("rebinds the same chat to a new session id", async () => {
    await setTelegramSession(42, "sess-1", 1000);
    await setTelegramSession(42, "sess-2", 2000);
    expect(await getTelegramSession(42)).toBe("sess-2");
  });

  it("keeps chats independent", async () => {
    await setTelegramSession(1, "a", 1000);
    await setTelegramSession(2, "b", 1000);
    expect(await getTelegramSession(1)).toBe("a");
    expect(await getTelegramSession(2)).toBe("b");
  });

  it("clears a chat's binding so the next message starts fresh", async () => {
    await setTelegramSession(42, "sess-1", 1000);
    await clearTelegramSession(42);
    expect(await getTelegramSession(42)).toBeNull();
  });

  it("rejects an empty session id", async () => {
    await expect(setTelegramSession(42, "")).rejects.toThrow();
  });

  it("keeps every chat when turns finish at the same time", async () => {
    await Promise.all([1, 2, 3].map((chat) => setTelegramSession(chat, `s-${chat}`)));
    expect(await Promise.all([1, 2, 3].map(getTelegramSession))).toEqual(["s-1", "s-2", "s-3"]);
  });

  it("claims an update once, and accepts a lower id when Telegram renumbers", async () => {
    expect(await claimUpdate(900)).toBe(true);
    expect(await claimUpdate(900)).toBe(false);
    expect(await claimUpdate(12)).toBe(true);
  });

  it("tolerates a corrupt store file", async () => {
    writeFileSync(join(dir, "oracle-telegram-sessions.json"), "{ not json");
    expect(await getTelegramSession(42)).toBeNull();
  });
});
