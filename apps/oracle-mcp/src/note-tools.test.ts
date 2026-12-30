import type { AddressInfo } from "node:net";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { InMemoryTransport } from "@modelcontextprotocol/sdk/inMemory.js";
import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { WebSocketServer, type WebSocket } from "ws";
import { startActivityListener, stopActivityListener, type Note } from "./native-events.ts";
import { registerNoteTools } from "./note-tools.ts";

const NOTE: Note = {
  id: "n-1",
  title: "Release",
  body: "word ".repeat(100),
  targetDate: "2027-01-02",
  projectCwd: "/repo",
  beadsIssueId: null,
  chainId: "c-1",
  state: "active",
  createdAt: 1,
  updatedAt: 2,
  revision: 3,
};

/** The four tools over the real socket client, against a daemon holding one note. */
describe("note tools", () => {
  let wss: WebSocketServer;
  let socket: WebSocket | null;
  let received: Record<string, unknown>[];
  let held: Note;
  const prev = process.env.JUANCODE_API;

  beforeEach(async () => {
    received = [];
    socket = null;
    held = NOTE;
    wss = new WebSocketServer({ host: "127.0.0.1", port: 0 });
    wss.on("connection", (sock) => {
      socket = sock;
      sock.on("message", (data) => {
        const msg = JSON.parse(data.toString()) as Record<string, unknown>;
        received.push(msg);
        const answer = (rest: object) =>
          sock.send(JSON.stringify({ type: "noteResult", requestId: msg.requestId, ...rest }));
        if (msg.type === "getNote") answer({ op: "get", ok: true, note: held });
        if (msg.type === "searchNotes") answer({ op: "search", ok: true, notes: [held], total: 7 });
        if (msg.type === "createNote") answer({ op: "create", ok: true, note: held });
        if (msg.type === "updateNote") {
          if (msg.revision === held.revision) answer({ op: "update", ok: true, note: held });
          else answer({ op: "update", ok: false, error: "note-conflict", currentNote: held });
        }
      });
    });
    await new Promise<void>((resolve) => wss.on("listening", () => resolve()));
    process.env.JUANCODE_API = `http://127.0.0.1:${(wss.address() as AddressInfo).port}`;
  });

  afterEach(async () => {
    stopActivityListener();
    await new Promise<void>((resolve) => wss.close(() => resolve()));
    if (prev === undefined) delete process.env.JUANCODE_API;
    else process.env.JUANCODE_API = prev;
  });

  async function connect(capabilities: string[]) {
    startActivityListener();
    await expect.poll(() => socket).not.toBeNull();
    socket!.send(JSON.stringify({ type: "serverInfo", protocolVersion: 1, capabilities }));
    const server = new McpServer({ name: "test", version: "0" });
    registerNoteTools(server);
    const [a, b] = InMemoryTransport.createLinkedPair();
    await server.connect(b);
    const client = new Client({ name: "test", version: "0" });
    await client.connect(a);
    const call = async (name: string, args: Record<string, unknown>) => {
      const res = (await client.callTool({ name, arguments: args })) as {
        content: { text: string }[];
        isError?: boolean;
      };
      return { text: res.content[0]!.text, isError: res.isError === true };
    };
    if (capabilities.includes("notes")) {
      await expect.poll(async () => (await call("note_get", { id: "n-1" })).isError).toBe(false);
      received = [];
    }
    return call;
  }

  it("fills an update from the note it read, clears on null, and sends the caller's revision", async () => {
    const call = await connect(["notes"]);
    const args = { id: "n-1", revision: 3, title: "Ship", targetDate: null };
    expect((await call("note_update", args)).isError).toBe(false);
    const { requestId: _, ...sent } = received.find((m) => m.type === "updateNote")!;
    expect(sent).toEqual({
      type: "updateNote",
      id: "n-1",
      revision: 3,
      title: "Ship",
      body: NOTE.body,
      targetDate: null,
      projectCwd: "/repo",
      beadsIssueId: null,
      chainId: "c-1",
      state: "active",
    });
  });

  it("hands a stale edit the current note and does not retry it", async () => {
    const call = await connect(["notes"]);
    held = { ...NOTE, title: "The user's edit", revision: 4 };
    const { text, isError } = await call("note_update", { id: "n-1", revision: 3, body: "mine" });
    expect(isError).toBe(true);
    expect(text).toContain("note-conflict");
    expect(text).toContain("The user's edit");
    expect(received.filter((m) => m.type === "updateNote")).toHaveLength(1);
  });

  it("returns compact hits with the exact id, and the total", async () => {
    const call = await connect(["notes"]);
    const found = JSON.parse((await call("note_search", { query: "rel", state: "all" })).text);
    expect(received[0]).toMatchObject({ query: "rel", state: "all", limit: 20 });
    expect(found.total).toBe(7);
    expect(found.notes[0]).toMatchObject({ id: "n-1", revision: 3 });
    expect(found.notes[0].body).toBeUndefined();
    expect(found.notes[0].excerpt.length).toBeLessThan(NOTE.body.length);
  });

  it("refuses against a daemon without notes and sends it nothing", async () => {
    const call = await connect(["chains"]);
    const { text, isError } = await call("note_create", { title: "x" });
    expect(isError).toBe(true);
    expect(text).toContain("notes-unavailable");
    expect(received.some((m) => String(m.type).endsWith("Note"))).toBe(false);
  });
});
