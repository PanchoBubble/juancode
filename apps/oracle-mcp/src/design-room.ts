// One live room per open design doc (juancode-wq6i.11): @open-pencil/collab keeps a Yjs document in
// step with the sidecar's in-memory graph, and each canvas joins it over a WebSocket. design.ts owns
// the graph and the file; what a canvas sends is applied in that doc's queue, never beside a tool
// call or a save.

import { randomUUID } from "node:crypto";
import type { WebSocket } from "ws";
import {
  COLLAB_ACTIONS,
  createActionRegistry,
  openCollabRoom,
  type CollabRoom,
  type RoomEditor,
} from "@open-pencil/collab";
import type { SceneGraph, Touched } from "./design.ts";
import {
  decodeFrame,
  encodeFrame,
  ROOM_RESTARTED,
  type AgentCursor,
  type RoomMessage,
} from "./design-room-frame.ts";

const SAVE_DELAY_MS = 250;
const SAVE_RETRY_MS = 5_000;
const DISK_CHECK_MS = 2_000;
/** An agent's cursor goes this long after its last call, if nothing says it stopped sooner. */
const CURSOR_IDLE_MS = 30_000;
/** How long it stays once its session stopped: long enough to see where it ended. */
const CURSOR_LINGER_MS = 3_000;

const DOCUMENT_CHANNELS = new Set<string>([
  COLLAB_ACTIONS.yjsUpdate,
  COLLAB_ACTIONS.syncStep1,
  COLLAB_ACTIONS.syncReply,
]);

type Hooks = {
  /** Runs `op` in the doc's queue. */
  queue: (op: () => void) => void;
  /** Collects the layers that change until its `stop`. */
  watch: () => Touched;
  /** Saves what canvases changed; reports back through `saved` or `saveFailed`. */
  save: () => void;
  /** Looks whether the file changed on disk. */
  checkDisk: () => void;
};

type Client = { ws: WebSocket; joined: boolean };

export class DocRoom {
  private readonly epoch = randomUUID();
  private clients = new Map<string, Client>();
  private peerJoined: (id: string) => void = () => {};
  private peerLeft: (id: string) => void = () => {};
  private actions = createActionRegistry((ns, data, to) => this.send(ns, data, { to }));
  /** Handlers of the editor events a headless graph never emits. */
  private documentHandlers = new Set<() => void>();
  private room: CollabRoom;
  private touched: Pick<Touched, "ids" | "deleted"> = { ids: new Set(), deleted: new Map() };
  /** Whose message is being applied. */
  private from: string | undefined;
  /** Canvas edits received but still waiting for the doc's queue. */
  private inbox = 0;
  private dirty = false;
  /** Whether a canvas changed anything since the last `takeEdits`. */
  private edited = false;
  private saveError: string | undefined;
  private saveTimer: NodeJS.Timeout | null = null;
  private diskTimer: NodeJS.Timeout;
  private cursors = new Map<string, AgentCursor & { timer?: NodeJS.Timeout }>();
  private edits = 0;
  private closed = false;

  constructor(
    graph: SceneGraph,
    name: string,
    private hooks: Hooks,
  ) {
    this.room = openCollabRoom({
      roomId: name,
      editor: this.editor(graph, name),
      joinRoom: () => ({
        makeAction: this.actions.makeAction,
        onPeerJoin: (h) => void (this.peerJoined = h),
        onPeerLeave: (h) => void (this.peerLeft = h),
        signalingConnected: () => true,
        discoveryMs: 0,
        media: null,
        leave: async () => this.actions.clear(),
      }),
    });
    this.room.shareDocument();
    this.room.ydoc.on("updateV2", (update: Uint8Array, origin: unknown) => {
      if (origin !== "remote") return;
      // Relayed from here, not as received: a rejoining canvas's edits arrive in a sync reply.
      this.send(COLLAB_ACTIONS.yjsUpdate, update, { except: this.from });
      this.dirty = true;
      this.edited = true;
      this.saveSoon(SAVE_DELAY_MS);
      this.tellState();
    });
    this.diskTimer = setInterval(() => {
      if (this.clients.size) hooks.checkDisk();
    }, DISK_CHECK_MS).unref();
  }

  /** A canvas is open or its edits are not in the file yet: the doc must stay in memory. */
  get held(): boolean {
    return this.clients.size > 0 || this.unsaved;
  }

  /** Edits are not in the file yet, or an agent's save took them along and nobody was told. */
  get unsaved(): boolean {
    return this.dirty || this.edited || this.inbox > 0;
  }

  attach(ws: WebSocket): void {
    if (ws.readyState !== ws.OPEN) return;
    const id = randomUUID();
    const client: Client = { ws, joined: false };
    this.clients.set(id, client);
    ws.on("message", (raw: Buffer, binary) => {
      try {
        if (binary) this.receive(id, client, new Uint8Array(raw));
        else this.enter(id, client, raw.toString());
      } catch (e) {
        console.warn("[design room] dropped a bad message:", e);
      }
    });
    ws.on("close", () =>
      // Queued behind what it sent, so its last edits are applied first.
      this.run(() => {
        this.clients.delete(id);
        if (client.joined) this.peerLeft(id);
      }),
    );
    this.tell(ws, { epoch: this.epoch, ...this.state() });
  }

  /** Tells the room that variables or document settings may have changed: it hears of them only
   *  through editor events, which FigmaAPI does not send. */
  documentChanged(): void {
    for (const h of this.documentHandlers) h();
  }

  /** An agent's call: its cursor moves to `at`, or stays where it is when the call named no layer. */
  agentAt(id: string, who: string, at: string[], edited: boolean): void {
    if (this.closed) return;
    let cursor = this.cursors.get(id);
    if (!cursor) {
      if (!at.length) return;
      const taken = new Set([...this.cursors.values()].map((c) => c.color));
      let color = 0;
      while (taken.has(color)) color++;
      this.cursors.set(id, (cursor = { id, who, color, at }));
    }
    cursor.who = who;
    if (at.length) cursor.at = at;
    if (at.length && edited) cursor.edit = { seq: ++this.edits, ids: at };
    this.expire(id, CURSOR_IDLE_MS);
    this.tellCursors();
  }

  /** The agent's session stopped working or ended. */
  agentStopped(id: string): void {
    if (this.cursors.has(id)) this.expire(id, CURSOR_LINGER_MS);
  }

  private expire(id: string, ms: number): void {
    const cursor = this.cursors.get(id)!;
    clearTimeout(cursor.timer);
    cursor.timer = setTimeout(() => {
      this.cursors.delete(id);
      this.tellCursors();
    }, ms).unref();
  }

  private cursorState(): RoomMessage {
    const cursors = [...this.cursors.values()].map(({ timer: _, ...c }) => c);
    return { ...this.state(), cursors };
  }

  private tellCursors(): void {
    for (const { ws, joined } of this.clients.values())
      if (joined) this.tell(ws, this.cursorState());
  }

  /** What canvases changed since the last call. */
  takeEdits(): Pick<Touched, "ids" | "deleted"> & { edited: boolean } {
    const taken = { ...this.touched, edited: this.edited };
    this.edited = false;
    this.touched = { ids: new Set(), deleted: new Map() };
    if (this.saveTimer) clearTimeout(this.saveTimer);
    this.saveTimer = null;
    return taken;
  }

  /** The file now holds everything in the graph. */
  saved(): void {
    if (!this.dirty) return;
    this.dirty = false;
    this.saveError = undefined;
    this.tellState();
  }

  saveFailed(e: unknown): void {
    if (this.closed) return;
    this.dirty = true;
    this.saveError = e instanceof Error ? e.message : String(e);
    if (this.saveTimer) clearTimeout(this.saveTimer);
    this.saveTimer = null;
    this.saveSoon(SAVE_RETRY_MS);
    this.tellState();
  }

  /** Ends the room; canvases connect again and get the doc as it is then. */
  close(reason: string): void {
    if (this.closed) return;
    const lost = this.dirty || this.inbox > 0;
    this.closed = true;
    clearInterval(this.diskTimer);
    for (const { timer } of this.cursors.values()) clearTimeout(timer);
    if (this.saveTimer) clearTimeout(this.saveTimer);
    this.saveTimer = null;
    this.room.dispose();
    for (const { ws } of this.clients.values()) {
      if (lost) this.tell(ws, { editsLost: reason });
      ws.close(ROOM_RESTARTED, reason);
    }
    this.clients.clear();
  }

  /** Hangs up on every canvas; what they already sent is still applied. */
  hangUp(): void {
    for (const { ws } of this.clients.values()) ws.close(1001, "sidecar stopping");
  }

  private enter(id: string, client: Client, text: string): void {
    const { join } = JSON.parse(text) as { join?: unknown };
    if (join === undefined || client.joined) return;
    // A canvas on an older history would merge a second copy of every layer into the file.
    if (join !== this.epoch) return client.ws.close(ROOM_RESTARTED, "another room's history");
    client.joined = true; // now, not in the queue: its first sync request is right behind
    this.run(() => this.peerJoined(id));
    if (this.cursors.size) this.tell(client.ws, this.cursorState());
  }

  private receive(id: string, client: Client, raw: Uint8Array): void {
    if (!client.joined || this.closed) return;
    const { ns, data } = decodeFrame(raw);
    if (ns === COLLAB_ACTIONS.awareness) {
      this.actions.deliver(ns, data, id);
      this.send(ns, data, { except: id });
    } else if (DOCUMENT_CHANNELS.has(ns)) {
      const edit = ns !== COLLAB_ACTIONS.syncStep1;
      if (edit) this.inbox++;
      this.run(() => {
        if (edit) this.inbox--;
        this.apply(id, ns, data);
      });
    }
  }

  private apply(id: string, ns: string, data: Uint8Array): void {
    const seen = this.hooks.watch();
    this.from = id;
    try {
      this.actions.deliver(ns, data, id);
    } finally {
      this.from = undefined;
      seen.stop();
      for (const n of seen.ids) this.touched.ids.add(n);
      for (const [n, parent] of seen.deleted) {
        this.touched.ids.delete(n);
        this.touched.deleted.set(n, parent);
      }
    }
  }

  private run(op: () => void): void {
    this.hooks.queue(() => {
      if (!this.closed) op();
    });
  }

  private saveSoon(ms: number): void {
    this.saveTimer ??= setTimeout(() => {
      this.saveTimer = null;
      this.hooks.save();
    }, ms).unref();
  }

  private state(): RoomMessage {
    return { saved: !this.dirty, ...(this.saveError && { saveError: this.saveError }) };
  }

  private tellState(): void {
    for (const { ws } of this.clients.values()) this.tell(ws, this.state());
  }

  private tell(ws: WebSocket, message: RoomMessage): void {
    ws.send(JSON.stringify(message));
  }

  private send(ns: string, data: Uint8Array, who: { to?: string; except?: string }): void {
    const frame = encodeFrame(ns, data);
    for (const [id, { ws, joined }] of this.clients)
      if (joined && id !== who.except && (!who.to || who.to === id)) ws.send(frame);
  }

  /** The headless graph as the room sees an editor: agents write to it through FigmaAPI. */
  private editor(graph: SceneGraph, name: string): RoomEditor {
    return {
      graph,
      isReadOnly: () => false,
      onEditorEvent: (event, handler) => {
        if (event.startsWith("node:")) return graph.onNodeEvents({ [event.slice(5)]: handler });
        if (event !== "history:changed" && !event.startsWith("document:")) return () => {};
        const h = handler as () => void;
        this.documentHandlers.add(h);
        return () => this.documentHandlers.delete(h);
      },
      requestRender: () => {},
      refreshVariables: () => {},
      refreshDocumentSettings: () => {},
      adoptChanges: (apply) => apply(),
      get currentPageId() {
        return graph.getPages()[0]?.id ?? graph.rootId;
      },
      switchPage: async () => {},
      documentName: name,
      setDocumentName: () => {},
      onDocumentRenamed: () => () => {},
    };
  }
}
