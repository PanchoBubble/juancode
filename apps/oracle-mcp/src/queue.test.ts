import { afterEach, beforeEach, describe, expect, it } from "vitest";
import type { AddressInfo } from "node:net";
import { WebSocketServer, type WebSocket as WsSocket } from "ws";
import { queueMessages } from "./oracle.ts";
import { queueForSession } from "./notification-delivery.ts";
import { awaitedReplies } from "./telegram-observe.ts";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { startActivityListener, stopActivityListener } from "./native-events.ts";

// `queueMessages` opens a short-lived WS to the native server and sends one
// `queueMessage` per text, in order. We stand up a throwaway WS server on
// 127.0.0.1 (pointed at via JUANCODE_API) and assert the wire frames — this is the
// contract the native `WireProtocol.swift` decoder relies on.
describe("queueMessages", () => {
  let wss: WebSocketServer;
  let received: unknown[];
  let capabilities: string[];
  let answer: "accept" | "refuse" | "silent";
  let queued: { id: string; text: string }[];
  const prev = process.env.JUANCODE_API;

  beforeEach(async () => {
    received = [];
    capabilities = ["queue"];
    answer = "accept";
    queued = [];
    wss = new WebSocketServer({ host: "127.0.0.1", port: 0, path: "/ws" });
    wss.on("connection", (sock: WsSocket) => {
      // Frame 0 is the handshake on every real core, and `queueMessages` reads it
      // to feature-detect before sending, so the fake has to send one too.
      sock.send(JSON.stringify({ type: "serverInfo", protocolVersion: 1, capabilities }));
      const snapshot = (sessionId: string) =>
        sock.send(JSON.stringify({ type: "queue", sessionId, items: queued }));
      sock.on("message", (data) => {
        const frame = JSON.parse(data.toString());
        if (frame.type === "subscribeQueue") return snapshot(frame.sessionId);
        if (frame.type !== "queueMessage") return;
        received.push(frame);
        if (answer === "refuse") {
          const error = { type: "error", sessionId: frame.sessionId };
          sock.send(JSON.stringify({ ...error, message: "queue-item-not-found" }));
        } else if (answer === "accept") {
          queued.push({ id: `q${queued.length}`, text: frame.text });
          snapshot(frame.sessionId);
        }
      });
    });
    await new Promise<void>((resolve) => wss.on("listening", () => resolve()));
    const { port } = wss.address() as AddressInfo;
    process.env.JUANCODE_API = `http://127.0.0.1:${port}`;
  });

  afterEach(async () => {
    if (prev === undefined) delete process.env.JUANCODE_API;
    else process.env.JUANCODE_API = prev;
    await new Promise<void>((resolve) => wss.close(() => resolve()));
  });

  it("sends one queueMessage per text, in order", async () => {
    const ids = await queueMessages("sess-1", ["first", "second", "third"]);
    expect(ids).toEqual(["q0", "q1", "q2"]);
    // Give the server a tick to flush any in-flight frames.
    await new Promise((r) => setTimeout(r, 50));
    expect(received).toEqual([
      { type: "queueMessage", sessionId: "sess-1", text: "first" },
      { type: "queueMessage", sessionId: "sess-1", text: "second" },
      { type: "queueMessage", sessionId: "sess-1", text: "third" },
    ]);
  });

  it("trims and drops blank messages", async () => {
    await queueMessages("sess-2", ["  keep me  ", "   ", "", "also kept"]);
    await new Promise((r) => setTimeout(r, 50));
    expect(received).toEqual([
      { type: "queueMessage", sessionId: "sess-2", text: "keep me" },
      { type: "queueMessage", sessionId: "sess-2", text: "also kept" },
    ]);
  });

  it("is a no-op when there are no deliverable messages (opens no socket)", async () => {
    let connected = false;
    wss.on("connection", () => {
      connected = true;
    });
    await queueMessages("sess-3", ["", "   "]);
    await new Promise((r) => setTimeout(r, 50));
    expect(received).toEqual([]);
    expect(connected).toBe(false);
  });

  it("rejects with a clear error when the native app is unreachable", async () => {
    process.env.JUANCODE_API = "http://127.0.0.1:1"; // nothing listening
    await expect(queueMessages("sess-4", ["hi"])).rejects.toThrow();
  });

  // The rust core has no queue and ignores the frame, so a silent success would
  // report "queued" over a message nobody will ever deliver.
  it("refuses, naming the gap, when the core has no queue capability", async () => {
    capabilities = ["inputAck", "screen"];
    await expect(queueMessages("sess-5", ["hi"])).rejects.toThrow(/queue/);
    await new Promise((r) => setTimeout(r, 50));
    expect(received).toEqual([]);
  });

  it("queues the same text again, counting only the new item", async () => {
    queued = [{ id: "old", text: "yes" }];
    expect(await queueMessages("sess-6", ["yes"])).toEqual(["q1"]);
    expect(await queueMessages("sess-6", ["yes", "yes"])).toEqual(["q2", "q3"]);
    expect(received).toHaveLength(3);
  });

  it("fails on a refusal, and says the outcome is unknown on silence, without resending", async () => {
    answer = "refuse";
    await expect(queueForSession("sess-7", ["hi"])).rejects.toThrow(/refused/);
    answer = "silent";
    received.length = 0;
    await expect(queueMessages("sess-7", ["hi"], 200)).rejects.toThrow(/may or may not be queued/);
    expect(received).toHaveLength(1);
  });

  it("says a message to a session at a terminal prompt is held, and why", async () => {
    wss.once("connection", (sock: WsSocket) => {
      const activity = { type: "activity", sessionId: "sess-8", state: "waiting_input" };
      sock.send(JSON.stringify(activity));
    });
    startActivityListener();
    try {
      await new Promise((r) => setTimeout(r, 100));
      const result = await queueForSession("sess-8", ["hi"]);
      expect(result.state).toMatch(/held: a terminal prompt is open/);
    } finally {
      stopActivityListener();
    }
  });

  it("records that the chat given with a queued message is owed the answer", async () => {
    const dir = mkdtempSync(join(tmpdir(), "oracle-queue-test-"));
    const before = process.env.JUANCODE_ORACLE_DIR;
    process.env.JUANCODE_ORACLE_DIR = dir;
    try {
      await queueForSession("sess-9", ["hi"], 100);
      expect(await awaitedReplies("sess-9")).toEqual([
        expect.objectContaining({ chatId: 100, itemId: "q0" }),
      ]);
    } finally {
      if (before === undefined) delete process.env.JUANCODE_ORACLE_DIR;
      else process.env.JUANCODE_ORACLE_DIR = before;
      rmSync(dir, { recursive: true, force: true });
    }
  });
});
