import { afterEach, beforeEach, describe, expect, it } from "vitest";
import express from "express";
import { mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { createServer, type Server } from "node:http";
import type { AddressInfo } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { WebSocketServer, type WebSocket as WsSocket } from "ws";
import {
  answeringTurn,
  fromTelegram,
  listConversations,
  openConversation,
  SendProblem,
  sendToConversation,
  waits,
} from "./assistant-conversation.ts";
import { bindChat, chatBinding } from "./chat-bindings.ts";
import { registerChatRoutes } from "./chat-routes.ts";
import { startActivityListener, stopActivityListener } from "./native-events.ts";
import { resolveObserverChatIds } from "./observer-trigger.ts";
import { invalidateSessionsSnapshot } from "./oracle.ts";
import { remoteAuth } from "./remote-auth.ts";
import type { SessionMessage } from "./session-reads.ts";
import { awaitedReplies } from "./telegram-observe.ts";

type Frame = Record<string, unknown> & { type: string };
type Row = Record<string, unknown> & { id: string };

const PHONE = "11111111-aaaa-4aaa-8aaa-000000000001";
const LOST = "22222222-aaaa-4aaa-8aaa-000000000002";
const TELEGRAM = "33333333-aaaa-4aaa-8aaa-000000000003";
const HOOKS = JSON.stringify({ hooks: "/api/assistant/hook/PreToolUse" });

describe("the Assistant's conversations from Telegram and the phone", () => {
  let dir: string;
  let server: Server;
  let web: Server;
  let sockets: Set<WsSocket>;
  let frames: Frame[];
  let rows: Row[];
  let messages: Record<string, SessionMessage[]>;
  /** What the daemon does with a frame instead of its usual answer. */
  let override: (frame: Frame, reply: (f: object) => void) => boolean;
  /** Runs once a message was typed into its session. */
  let onTyped: (sessionId: string, text: string) => void;
  const saved = { ...process.env };
  const normal = { ...waits };

  const broadcast = (f: object) => sockets.forEach((s) => s.send(JSON.stringify(f)));
  const activity = (sessionId: string, state: string, notify = false) =>
    broadcast({ type: "activity", sessionId, state, notify });
  const row = (id: string, more: object = {}): Row => ({
    id,
    provider: "claude",
    cwd: dir,
    title: `title ${id}`,
    status: "running",
    archived: false,
    createdAt: 1,
    updatedAt: 5000,
    ...more,
  });
  const file = (name: string) => join(dir, name);
  const sent = (type: string) => frames.filter((f) => f.type === type);

  function answer(frame: Frame, reply: (f: object) => void) {
    const id = frame.sessionId as string;
    const known = rows.find((r) => r.id === id);
    const queue = (items: object[]) => reply({ type: "queue", sessionId: id, items });
    if (frame.type === "adoptExternal") {
      if (rows.some((r) => r.cliSessionId === frame.cliSessionId)) return; // as the daemon: silence
      const made = row(`jc-${rows.length}`, { cliSessionId: frame.cliSessionId, title: "oracle" });
      rows.push(made);
      reply({ type: "created", session: made });
    } else if (frame.type === "create") {
      const made = row(`jc-${rows.length}`, { provider: frame.provider });
      rows.push(made);
      reply({ type: "created", session: made });
      activity(made.id, "idle");
    } else if (frame.type === "setMeta") {
      Object.assign(known!, frame.title ? { title: frame.title } : { archived: frame.archived });
      reply({ type: "sessionMeta", sessionId: id, session: known });
    } else if (frame.type === "setSkipPermissions") {
      reply({ type: "attached", sessionId: id, session: known });
    } else if (frame.type === "reactivate") {
      Object.assign(known!, { status: "running", dormant: false });
      reply({ type: "attached", sessionId: id, session: known });
      activity(id, "idle");
    } else if (frame.type === "kill") {
      known!.status = "exited";
      broadcast({ type: "exit", sessionId: id });
    } else if (frame.type === "subscribeQueue") {
      queue([]);
    } else if (frame.type === "queueMessage") {
      queue([{ id: `q${sent("queueMessage").length}`, text: frame.text }]);
      onTyped(id, frame.text as string);
    }
  }

  beforeEach(async () => {
    dir = realpathSync(mkdtempSync(join(tmpdir(), "conversation-test-")));
    Object.assign(waits, { ask: 300, start: 300, poll: 10 });
    [frames, rows, messages, sockets] = [[], [], {}, new Set()];
    override = () => false;
    onTyped = () => {};

    const history = join(dir, "projects", dir.replace(/[^a-zA-Z0-9]/g, "-"));
    mkdirSync(history, { recursive: true });
    for (const id of [PHONE, TELEGRAM]) writeFileSync(join(history, `${id}.jsonl`), "{}\n");
    mkdirSync(file(".claude"));
    writeFileSync(file(".claude/settings.json"), HOOKS);
    writeFileSync(
      file("oracle-chat-sessions.json"),
      JSON.stringify([
        { id: PHONE, title: "Trip", createdAt: 100, updatedAt: 200 },
        { id: LOST, title: "Old one", createdAt: 100, updatedAt: 100 },
      ]),
    );
    writeFileSync(
      file("oracle-telegram-sessions.json"),
      JSON.stringify([{ chatId: 100, sessionId: TELEGRAM, updatedAt: 1 }]),
    );

    server = createServer((req, res) => {
      const id = /^\/api\/sessions\/([^/]+)\/messages/.exec(req.url ?? "")?.[1];
      res.setHeader("content-type", "application/json");
      res.end(JSON.stringify(id ? { sessionId: id, messages: messages[id] ?? [] } : rows));
    });
    new WebSocketServer({ server, path: "/ws" }).on("connection", (sock) => {
      sockets.add(sock);
      sock.on("close", () => sockets.delete(sock));
      const reply = (f: object) => sock.send(JSON.stringify(f));
      reply({ type: "serverInfo", protocolVersion: 1, capabilities: ["queue"] });
      sock.on("message", (data) => {
        const frame = JSON.parse(data.toString()) as Frame;
        frames.push(frame);
        if (!override(frame, reply)) answer(frame, reply);
      });
    });
    await new Promise<void>((r) => server.listen(0, "127.0.0.1", r));
    Object.assign(process.env, {
      JUANCODE_ORACLE_DIR: dir,
      JUANCODE_CLAUDE_PROJECTS_DIR: join(dir, "projects"),
      JUANCODE_API: `http://127.0.0.1:${(server.address() as AddressInfo).port}`,
      JUANCODE_CODEX_BIN: "/nonexistent/codex",
      JUANCODE_OPENCODE_BIN: "/nonexistent/opencode",
      ALLOWED_USER_IDS: "",
    });
    invalidateSessionsSnapshot();
    startActivityListener();

    const app = express();
    app.use(remoteAuth("pairing-token"));
    app.use(express.json());
    registerChatRoutes(app);
    web = await new Promise<Server>((r) => {
      const s = app.listen(0, "127.0.0.1", () => r(s));
    });
  });

  afterEach(async () => {
    stopActivityListener();
    sockets.forEach((s) => s.terminate());
    for (const s of [server, web]) {
      s.closeAllConnections();
      await new Promise((r) => s.close(r));
    }
    Object.assign(waits, normal);
    for (const key of Object.keys(process.env)) if (!(key in saved)) delete process.env[key];
    Object.assign(process.env, saved);
    rmSync(dir, { recursive: true, force: true });
  });

  const post = (path: string, body: object, headers: Record<string, string> = {}) =>
    fetch(`http://127.0.0.1:${(web.address() as AddressInfo).port}${path}`, {
      method: "POST",
      headers: { "content-type": "application/json", ...headers },
      body: JSON.stringify(body),
    });

  it("turns a chat's saved conversation into a session once, leaving both old files as they were", async () => {
    const files = ["oracle-telegram-sessions.json", "oracle-chat-sessions.json"];
    const before = files.map((f) => readFileSync(file(f), "utf8"));
    const id = await chatBinding(100);
    expect(id).toBe(TELEGRAM);
    const first = await sendToConversation(id, fromTelegram("hi", 100), { telegramChatId: 100 });
    await bindChat(100, first.sessionId);
    const again = await sendToConversation(await chatBinding(100), "more");
    expect(again.sessionId).toBe(first.sessionId);
    // The two saved phone chats, opened twice at the same moment.
    const [a, b] = await Promise.all([openConversation(PHONE), openConversation(PHONE)]);
    expect(a.id).toBe(b.id);
    expect((await openConversation(PHONE)).title).toBe("Trip");

    expect(sent("adoptExternal").map((f) => [f.cliSessionId, f.cwd])).toEqual([
      [TELEGRAM, dir],
      [PHONE, dir],
    ]);
    expect(await awaitedReplies(first.sessionId)).toEqual([
      expect.objectContaining({ chatId: 100, text: expect.stringMatching(/^hi \[From Telegram/) }),
    ]);
    await bindChat(100, null); // /new: the old file must not bring the old one back
    expect(await chatBinding(100)).toBeNull();
    expect(await resolveObserverChatIds()).toEqual([100]);
    expect(files.map((f) => readFileSync(file(f), "utf8"))).toEqual(before);
  });

  it("finds a saved conversation the Mac already opened, even without its record", async () => {
    rows.push(row("jc-mac", { cliSessionId: PHONE }));
    expect((await openConversation(PHONE)).id).toBe("jc-mac");
    expect(sent("adoptExternal")).toHaveLength(0);
    expect((await listConversations()).map((c) => c.id)).toEqual(["jc-mac", LOST]);
  });

  it("says why a saved conversation can't be opened, and keeps it", async () => {
    await expect(openConversation(LOST)).rejects.toThrow(/“Old one”.*no longer has its history/);
    override = (f) => f.type === "adoptExternal"; // silence: deleted in juancode before
    await expect(openConversation(PHONE)).rejects.toThrow(/deleted there. It is still saved/);
    override = (f, reply) => {
      if (f.type === "adoptExternal") reply({ type: "error", message: "claude not found" });
      return f.type === "adoptExternal";
    };
    await expect(openConversation(PHONE)).rejects.toThrow(/claude not found/);
    override = () => false;
    expect((await openConversation(PHONE)).title).toBe("Trip");
    await expect(openConversation("../../etc/passwd")).rejects.toThrow(/no longer exists/);
  });

  it("wakes a closed, sleeping conversation before queueing", async () => {
    rows.push(row("s", { status: "exited", dormant: true, archived: true }));
    await sendToConversation("s", "hi");
    expect(rows[0]).toMatchObject({ archived: false, status: "running" });
    const order = frames.map((f) => f.type);
    expect(order.indexOf("reactivate")).toBeLessThan(order.indexOf("queueMessage"));
  });

  it("reports what kept a message out, and which conversation it was for", async () => {
    rows.push(row("s"), row("asleep", { status: "exited" }));
    const refusing = (type: string, answer: object) => {
      override = (f, reply) => {
        if (f.type === type) reply({ sessionId: f.sessionId, ...answer });
        return f.type === type;
      };
    };
    refusing("queueMessage", { type: "error", message: "queue is full" });
    const failed = await sendToConversation("s", "hi").catch((e: unknown) => e);
    expect(failed).toBeInstanceOf(SendProblem);
    expect(failed).toMatchObject({
      sessionId: "s",
      message: expect.stringMatching(/queue is full/),
    });
    refusing("reactivate", { type: "unresumable", reason: "its history is gone" });
    await expect(sendToConversation("asleep", "hi")).rejects.toThrow(/its history is gone/);

    process.env.JUANCODE_API = "http://127.0.0.1:1";
    await expect(sendToConversation("s", "hi")).rejects.toThrow(/Couldn't reach the juancode app/);
  });

  it("never sends into a conversation that would not ask before sending", async () => {
    rows.push(row("s"), row("k", { provider: "kimi" }), row("c", { provider: "codex" }));
    for (const id of ["k", "c"])
      await expect(sendToConversation(id, "hi")).rejects.toThrow(/would not ask before sending/);
    writeFileSync(file(".claude/settings.json"), "{}");
    await expect(sendToConversation("s", "hi")).rejects.toThrow(/would not ask before sending/);
    await expect(sendToConversation(null, "hi")).rejects.toThrow(
      /No conversation could be started/,
    );
    expect(sent("queueMessage")).toHaveLength(0);
    expect(sent("create")).toHaveLength(0);
  });

  it("starts on Codex when Claude can't, says so, and only when Codex asks first", async () => {
    const claudeFails = (f: Frame, reply: (f: object) => void) => {
      const hit = f.type === "create" && f.provider === "claude";
      if (hit) reply({ type: "error", message: "claude not found" });
      return hit;
    };
    override = claudeFails;
    const refused = await sendToConversation(null, "hi").catch((e: Error) => e.message);
    expect(refused).toMatch(/Claude: claude not found.*Codex: Could not confirm/);
    expect(sent("create")).toHaveLength(1);

    const hook = {
      eventName: "preToolUse",
      command: "curl /api/assistant/hook/PreToolUse",
      trustStatus: "trusted",
      enabled: true,
      matcher: ".*",
    };
    const stub = file("codex");
    const list = JSON.stringify({ id: 2, result: { data: [{ hooks: [hook] }] } });
    writeFileSync(
      stub,
      `#!/bin/sh\nread a\necho '{"id":1,"result":{}}'\nread b\nread c\necho '${list}'\nread d\n`,
      { mode: 0o755 },
    );
    process.env.JUANCODE_CODEX_BIN = stub;
    const ok = await sendToConversation(null, "hi");
    expect(ok.note).toMatch(/on Codex.*claude not found/);
    const made = rows.find((r) => r.id === ok.sessionId);
    expect(made).toMatchObject({ provider: "codex", cwd: dir, title: "hi" });
  }, 30_000);

  it("streams a turn once: accepted first, each message, then done", async () => {
    rows.push(row("s"));
    onTyped = (id, text) => {
      const at = Date.now();
      messages[id] = [
        { seq: 1, role: "user", text, atMs: at },
        { seq: 2, role: "assistant", text: "looking", atMs: at },
        { seq: 3, role: "toolCall", text: "{}", atMs: at },
      ];
      activity(id, "busy");
      setTimeout(() => {
        messages[id]!.push({ seq: 4, role: "assistant", text: "done it", atMs: at });
        activity(id, "idle", true);
      }, 100);
    };
    const body = await (await post("/api/chat/stream", { text: "go", sessionId: "s" })).text();
    const events = [...body.matchAll(/event: (\w+)\ndata: (.*)/g)].map((m) => [m[1], m[2]]);
    expect(events).toEqual([
      ["accepted", '{"sessionId":"s"}'],
      ["delta", '{"text":"looking"}'],
      ["delta", '{"text":"\\n\\ndone it"}'],
      ["done", '{"sessionId":"s","isError":false}'],
    ]);
    expect(sent("queueMessage")).toHaveLength(1);
  });

  it("opens a saved phone chat with its history, and closes without deleting", async () => {
    messages["jc-0"] = [
      { seq: 1, role: "user", text: "where to?" },
      { seq: 2, role: "toolCall", text: "{}" },
      { seq: 3, role: "assistant", text: "Lisbon" },
    ];
    const opened = await (await post("/api/chat/sessions/open", { id: PHONE })).json();
    expect(opened).toEqual({
      id: "jc-0",
      title: "Trip",
      messages: [
        { role: "user", text: "where to?" },
        { role: "assistant", text: "Lisbon" },
      ],
    });
    const lost = await post("/api/chat/sessions/open", { id: LOST });
    expect([lost.status, await lost.text()]).toEqual([502, expect.stringMatching(/history/)]);

    await post("/api/chat/sessions/delete", { id: "jc-0" });
    await post("/api/chat/sessions/delete", { id: LOST });
    expect(rows[0]).toMatchObject({ archived: true, status: "exited" });
    expect(await listConversations()).toEqual([]);
    expect(JSON.parse(readFileSync(file("oracle-chat-sessions.json"), "utf8"))).toHaveLength(2);
  });

  it("refuses a remote caller without the pairing token on every chat route", async () => {
    rows.push(row("s"));
    // cf-* is how a request that came through the tunnel is told from a local one.
    const remote = { "cf-connecting-ip": "203.0.113.9", "x-forwarded-for": "203.0.113.9" };
    for (const path of ["", "/stream", "/sessions/open", "/sessions/delete"]) {
      const res = await post(`/api/chat${path}`, { text: "x", id: "s", sessionId: "s" }, remote);
      expect([path, res.status]).toEqual([path, 401]);
    }
    expect(frames.filter((f) => !f.type.startsWith("subscribe"))).toEqual([]);
  });

  it("matches a turn by what was sent and when, not by an older look-alike", () => {
    const m = (seq: number, role: SessionMessage["role"], text: string, atMs: number) => ({
      seq,
      role,
      text,
      atMs,
    });
    const log = [
      m(1, "user", "yes", 10),
      m(2, "assistant", "old", 11),
      m(3, "user", "yes", 30),
      m(4, "assistant", "new", 31),
      m(5, "user", "other", 40),
    ];
    expect(answeringTurn(log, { text: "yes", at: 20 })!.map((x) => x.text)).toEqual(["new"]);
    expect(answeringTurn(log, { text: "yes", at: 50 })).toBeNull();
  });
});
