import { chmod, copyFile, mkdir, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { createServer, request, type Server } from "node:http";
import type { AddressInfo } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import {
  createActionRegistry,
  openCollabRoom,
  RELAY_SERVER_PEER,
  type CollabRoom,
} from "@open-pencil/collab";
import { SceneGraph } from "@open-pencil/scene-graph";
import { afterAll, afterEach, beforeAll, beforeEach, describe, expect, it, vi } from "vitest";
import { WebSocket } from "ws";
import { onDesignEvent, type DesignEvent } from "./design-events.ts";
import { decodeFrame, encodeFrame, type RoomMessage } from "./design-room-frame.ts";
import { canvasPageState, ROOM_PATH, serveDesignRooms } from "./design-room-socket.ts";
import {
  addFrameComments,
  callDesignTool,
  closeAllDesignDocs,
  closeDesignRooms,
  listFrameComments,
  listFrames,
  stopDesignAgent,
} from "./design.ts";

const FIXTURE = fileURLToPath(new URL("../fixtures/design-card.fig", import.meta.url));
let port: number;

/** A canvas without the pixels: a graph of its own, kept in step over the real socket. */
class Canvas {
  graph = new SceneGraph();
  messages: RoomMessage[] = [];
  epoch: string | undefined;
  ws!: WebSocket;
  closed = false;
  private room: CollabRoom | null = null;
  private registry!: ReturnType<typeof createActionRegistry>;
  private join: (id: string) => void = () => {};
  private leave: (id: string) => void = () => {};

  constructor(private path: string) {}

  private open(holdsDocument: boolean): void {
    this.room?.dispose();
    const registry = (this.registry = createActionRegistry((ns, data) => {
      if (this.ws.readyState === WebSocket.OPEN) this.ws.send(encodeFrame(ns, data));
    }));
    const { graph } = this;
    this.room = openCollabRoom({
      roomId: "doc",
      holdsDocument,
      editor: {
        graph,
        isReadOnly: () => false,
        onEditorEvent: (event, handler) =>
          event.startsWith("node:")
            ? graph.onNodeEvents({ [event.slice(5)]: handler })
            : () => undefined,
        requestRender: () => {},
        refreshVariables: () => {},
        refreshDocumentSettings: () => {},
        adoptChanges: (apply) => apply(),
        get currentPageId() {
          return graph.getPages()[0]?.id ?? graph.rootId;
        },
        switchPage: async () => {},
        documentName: "",
        setDocumentName: () => {},
        onDocumentRenamed: () => () => {},
      },
      joinRoom: () => ({
        makeAction: registry.makeAction,
        onPeerJoin: (h) => void (this.join = h),
        onPeerLeave: (h) => void (this.leave = h),
        signalingConnected: () => true,
        discoveryMs: 0,
        media: null,
        leave: async () => registry.clear(),
      }),
    });
  }

  async connect(): Promise<this> {
    this.closed = false;
    const url = `ws://127.0.0.1:${port}${ROOM_PATH}?${new URLSearchParams({ path: this.path })}`;
    const ws = (this.ws = new WebSocket(url, { origin: `http://127.0.0.1:${port}` }));
    ws.on("message", (raw: Buffer, binary) => {
      if (binary) {
        const { ns, data } = decodeFrame(new Uint8Array(raw));
        return this.registry.deliver(ns, data, RELAY_SERVER_PEER);
      }
      const m = JSON.parse(raw.toString()) as RoomMessage;
      this.messages.push(m);
      if (!m.epoch) return;
      if (m.epoch !== this.epoch) this.open(this.epoch !== undefined);
      this.epoch = m.epoch;
      ws.send(JSON.stringify({ join: m.epoch }));
      this.join(RELAY_SERVER_PEER);
    });
    ws.on("close", () => {
      this.closed = true;
      this.leave(RELAY_SERVER_PEER);
    });
    await until(() => this.text());
    return this;
  }

  /** The fixture's one text layer. */
  text() {
    return [...this.graph.getAllNodes()].find((n) => n.type === "TEXT");
  }

  /** Moves a layer and waits until the edit has left for the sidecar. */
  async move(id: string, x: number): Promise<void> {
    this.graph.updateNode(id, { x });
    await Promise.resolve();
  }

  stop(): void {
    this.room?.dispose();
    this.ws.terminate();
  }
}

const until = (ok: () => unknown) =>
  vi.waitFor(() => expect(ok()).toBeTruthy(), { timeout: 8_000, interval: 10 });

it("says why the canvas page cannot be opened, until it is built", async () => {
  const dir = await mkdtemp(join(tmpdir(), "canvas-page-"));
  const dist = join(dir, "dist");
  try {
    expect(canvasPageState(dist)).toMatchObject({ available: false });
    await writeFile(`${dist}-error.log`, "Could not resolve vue\n");
    expect(canvasPageState(dist).reason).toMatch(/did not build[^]*Could not resolve vue/);
    await mkdir(dist);
    await writeFile(join(dist, "index.html"), "");
    expect(canvasPageState(dist)).toEqual({ available: true });
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
});

describe("live design rooms", { timeout: 60_000 }, () => {
  let dir: string;
  let fig: string;
  let server: Server;
  let events: DesignEvent[];
  let stopEvents: () => void;
  let canvases: Canvas[];

  beforeAll(async () => {
    server = createServer((_req, res) => res.end());
    serveDesignRooms(server, "secret");
    await new Promise<void>((done) => server.listen(0, "127.0.0.1", done));
    port = (server.address() as AddressInfo).port;
  });
  afterAll(() => new Promise<void>((done) => server.close(() => done())));

  beforeEach(async () => {
    dir = await mkdtemp(join(tmpdir(), "design-room-"));
    fig = join(dir, "card.fig");
    await copyFile(FIXTURE, fig);
    canvases = [];
    events = [];
    stopEvents = onDesignEvent((e) => e.path === fig && events.push(e));
  });
  afterEach(async () => {
    stopEvents();
    for (const c of canvases) c.stop();
    closeAllDesignDocs();
    await rm(dir, { recursive: true, force: true });
  });

  const canvas = async () => {
    const c = new Canvas(fig);
    canvases.push(c);
    return c.connect();
  };
  /** A layer as the file on disk has it: read from a copy, past the open doc. */
  const onDisk = async (id: string) => {
    const copy = join(dir, `read-${Math.random()}.fig`);
    await copyFile(fig, copy);
    return (await callDesignTool(copy, "get_node", { id })) as Record<string, unknown>;
  };
  const edits = () => events.filter((e) => e.tool === "canvas");

  it("keeps edits made at once by two canvases and an agent, everywhere and in the file", async () => {
    const [a, b] = [await canvas(), await canvas()];
    const text = a.text()!.id;
    const card = a.text()!.parentId!;
    const agent = callDesignTool(
      fig,
      "set_fill",
      { id: card, color: "#FF0000" },
      { sessionId: "s1" },
    );
    await a.move(text, 33);
    b.graph.updateNode(text, { y: 44 });
    await agent;
    await callDesignTool(fig, "create_collection", { name: "Tokens" });

    for (const c of [a, b])
      await until(() => {
        const [t, f] = [c.graph.getNode(text)!, c.graph.getNode(card)!];
        const { r, g } = f.fills[0]!.color!;
        return t.x === 33 && t.y === 44 && r === 1 && g === 0 && c.graph.variableCollections.size;
      });
    await until(() => edits().length && a.messages.at(-1)?.saved);
    expect(await onDisk(text)).toMatchObject({ x: 33, y: 44 });
    expect(await onDisk(card)).toMatchObject({ fills: [{ color: { r: 1, g: 0, b: 0 } }] });

    // The owner's edit is news, but no agent's.
    expect(edits()[0]).toMatchObject({ kind: "edit", frames: [card] });
    expect(edits().some((e) => e.sessionId)).toBe(false);
    const theirs = events.find((e) => e.sessionId === "s1")!;
    expect(theirs.nodes.map((n) => n.id)).not.toContain(text);
  });

  it("shows a cursor per working agent, on its layers, and never in the file", async () => {
    const a = await canvas();
    const text = a.text()!.id;
    const card = a.text()!.parentId!;
    const cursors = () => a.messages.findLast((m) => m.cursors)?.cursors ?? [];
    const one = { sessionId: "s1", who: "Fable" };

    // A call that names no layer has nowhere to put a cursor.
    await callDesignTool(fig, "get_page_tree", {}, one);
    await callDesignTool(fig, "set_text", { id: text, text: "Hello" }, one);
    await until(() => cursors().length === 1);
    expect(cursors()[0]).toMatchObject({
      id: "s1",
      who: "Fable",
      at: [text],
      edit: { ids: [text] },
    });
    // Sent with the save state, which is all a canvas one version older reads from the message.
    expect(a.messages.findLast((m) => m.cursors)!.saved).toBe(true);

    // A second agent, only reading: its own cursor and colour, and nothing outlined as changed.
    await callDesignTool(fig, "get_node", { id: card }, { sessionId: "s2", who: "Astra" });
    await until(() => cursors().length === 2);
    const [first, second] = cursors();
    expect(second).toMatchObject({ id: "s2", at: [card] });
    expect(second!.edit).toBeUndefined();
    expect(second!.color).not.toBe(first!.color);
    // One that joins late sees who is already there.
    const late = await canvas();
    await until(() => late.messages.find((m) => m.cursors)?.cursors?.length === 2);

    // A new layer is what the cursor goes to, not the frame it went into.
    const made = (await callDesignTool(
      fig,
      "create_shape",
      { type: "RECTANGLE", x: 4, y: 4, width: 10, height: 10, parent_id: card },
      one,
    )) as { id: string };
    await until(() => cursors()[0]?.at[0] === made.id);
    expect(cursors()[0]!.at).toEqual([made.id]);

    stopDesignAgent("s1");
    await until(() => cursors().length === 1);
    expect(cursors()[0]!.id).toBe("s2");
    expect((await readFile(fig)).includes("Astra")).toBe(false);
    expect(await onDisk(card)).not.toHaveProperty("cursor");
    expect(edits()).toEqual([]);
  });

  it("a canvas rejoins after a sidecar restart without doubling layers", async () => {
    const a = await canvas();
    const text = a.text()!.id;
    await a.move(text, 21);
    await until(() => edits().length);
    const layers = [...a.graph.getAllNodes()].length;
    const old = a.epoch!;

    closeAllDesignDocs(); // everything a restart forgets
    await until(() => a.closed);
    // A canvas still on the old history is turned away before it can send anything.
    const stale = new WebSocket(a.ws.url);
    stale.on("message", () => stale.send(JSON.stringify({ join: old })));
    expect(await new Promise((done) => stale.on("close", done))).toBe(4000);

    await a.connect();
    await until(() => a.epoch !== old && a.graph.getNode(text)?.x === 21);
    await a.move(text, 22);
    await until(() => edits().length === 2);
    expect(await onDisk(text)).toMatchObject({ x: 22 });
    await callDesignTool(fig, "set_text", { id: text, text: "Agent was here" });
    await until(() => a.graph.getNode(text)?.text === "Agent was here");
    expect([...a.graph.getAllNodes()].length).toBe(layers);
  });

  it("an edit lost with its socket reaches the other canvas once its author rejoins", async () => {
    const [a, b] = [await canvas(), await canvas()];
    const text = a.text()!.id;
    a.ws.terminate();
    await until(() => a.closed);
    await a.move(text, 55);
    await a.connect(); // same room, so the edit comes in the sync reply
    await until(() => b.graph.getNode(text)?.x === 55);
    await until(() => edits().length);
    expect(await onDisk(text)).toMatchObject({ x: 55 });
  });

  it("a file changed on disk wins, and the canvas moves to it and hears what it lost", async () => {
    const a = await canvas();
    const text = a.text()!.id;
    await a.move(text, 70);
    await until(() => edits().length);

    await a.move(text, 71);
    await until(() => a.messages.at(-1)?.saved === false);
    await copyFile(FIXTURE, fig); // like git checkout
    await until(() => a.closed);
    expect(a.messages.some((m) => /changed on disk/.test(m.editsLost ?? ""))).toBe(true);
    expect(await readFile(fig)).toEqual(await readFile(FIXTURE));

    await a.connect();
    const { x } = (await onDisk(text)) as { x: number };
    await until(() => a.graph.getNode(text)?.x === x);
    // With nobody touching the doc, the room still notices by itself.
    await copyFile(FIXTURE, fig);
    await until(() => a.closed);
  });

  it("never evicts a doc with a canvas open, by count or by idle time", async () => {
    vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
    let a: Canvas;
    try {
      const joining = canvas();
      await vi.waitUntil(() => canvases[0]?.text(), { timeout: 15_000 });
      a = await joining;
      vi.advanceTimersByTime(25 * 60_000);
    } finally {
      vi.useRealTimers();
    }
    for (let i = 0; i < 8; i++) {
      const copy = join(dir, `copy-${i}.fig`);
      await copyFile(FIXTURE, copy);
      await listFrames(copy);
    }
    expect(a.closed).toBe(false);
    const text = a.text()!.id;
    await callDesignTool(fig, "set_text", { id: text, text: "Still live" });
    await until(() => a.graph.getNode(text)?.text === "Still live");
    expect(a.closed).toBe(false);
  });

  it("tells the canvas a save failed, keeps the edit, and saves it once it can", async () => {
    const a = await canvas();
    const text = a.text()!.id;
    await chmod(fig, 0o444); // both: core writes in place where it cannot replace
    await chmod(dir, 0o555);
    try {
      await a.move(text, 80);
      await until(() => a.messages.at(-1)?.saveError);
      expect(a.messages.at(-1)!.saved).toBe(false);
    } finally {
      await chmod(dir, 0o755);
      await chmod(fig, 0o644);
    }
    await until(() => a.messages.at(-1)?.saved);
    expect(await onDisk(text)).toMatchObject({ x: 80 });
  });

  it("writes edits still waiting for their save when the sidecar stops", async () => {
    const a = await canvas();
    const text = a.text()!.id;
    await a.move(text, 90);
    await until(() => a.messages.at(-1)?.saved === false);
    await closeDesignRooms();
    expect(await onDisk(text)).toMatchObject({ x: 90 });
  });

  it("a comment batch that fails halfway takes no canvas edit with it", async () => {
    const a = await canvas();
    const text = a.text()!.id;
    const card = a.text()!.parentId!;
    await a.move(text, 60);
    await until(() => a.messages.at(-1)?.saved === false);
    const region = { x: 0, y: 0, width: 0, height: 0 };
    await expect(
      addFrameComments(fig, [
        { frameId: card, region, text: "Fine" },
        { frameId: card, region, text: "" }, // core refuses an empty comment
      ]),
    ).rejects.toThrow();
    expect(await listFrameComments(fig, card)).toEqual([]);
    await until(() => edits().length);
    expect(await onDisk(text)).toMatchObject({ x: 60 });
  });

  const upgrade = (headers: Record<string, string>, path = `${ROOM_PATH}?path=/x.fig`) =>
    new Promise<number>((done, fail) => {
      const req = request({
        host: "127.0.0.1",
        port,
        path,
        headers: {
          connection: "Upgrade",
          upgrade: "websocket",
          "sec-websocket-version": "13",
          "sec-websocket-key": "dGhlIHNhbXBsZSBub25jZQ==",
          ...headers,
        },
      });
      req.on("upgrade", (_res, socket) => (socket.destroy(), done(101)));
      req.on("response", (res) => (res.resume(), done(res.statusCode!)));
      req.on("error", fail).end();
    });
  const phone = { host: "mac.tail.ts.net", "x-forwarded-for": "100.64.0.2" };

  it.each([
    ["the sidecar's own page", {}, 101],
    ["a foreign origin", { origin: "https://evil.example" }, 403],
    ["a rebound host name", { host: "evil.example" }, 403],
    ["a remote client without the token", phone, 401],
    ["a remote client with the token", { ...phone, authorization: "Bearer secret" }, 101],
    ["a phone Assistant credential", { authorization: "Bearer jca1.x" }, 403],
  ])("answers an upgrade from %s", async (_name, headers, status) => {
    expect(await upgrade(headers as Record<string, string>)).toBe(status);
  });

  it("refuses upgrades on any other path", async () => {
    expect(await upgrade({}, "/mcp")).toBe(404);
  });
});
