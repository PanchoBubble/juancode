// One live room per open doc: @open-pencil/collab keeps a Yjs document in step with the sidecar's
// in-memory graph, and every canvas joins it over a WebSocket. The sidecar owns the file.
import { randomUUID } from "node:crypto";
import type { WebSocket } from "ws";
import {
  createActionRegistry,
  openCollabRoom,
  type CollabRoom,
  type RoomEditor,
} from "@open-pencil/collab";
import { decodeFrame, encodeFrame } from "../shared/frame.ts";
import type { SceneGraph } from "./design.ts";

const SAVE_DELAY_MS = 250;
const RELAYED = new Set(["yjs-update", "awareness"]); // what other canvases need too

export class DocRoom {
  /** New for every room, so a canvas knows its old Yjs history does not fit this one. */
  readonly epoch = randomUUID();
  private sockets = new Map<string, WebSocket>();
  private join: (id: string) => void = () => {};
  private leave: (id: string) => void = () => {};
  private actions = createActionRegistry((ns, data, to) => {
    const frame = encodeFrame(ns, data);
    for (const [id, ws] of this.sockets) if (!to || to === id) ws.send(frame);
  });
  private history = new Set<() => void>();
  private room: CollabRoom;
  private touched = new Set<string>();
  private timer: NodeJS.Timeout | null = null;
  private stopTouch: () => void;

  constructor(
    graph: SceneGraph,
    name: string,
    private save: (ids: Set<string>) => Promise<void>,
  ) {
    const touch = (id: string) => void (graph.isApplyingPeerChanges && this.touched.add(id));
    this.stopTouch = graph.onNodeEvents({
      created: (n) => touch(n.id),
      updated: touch,
      deleted: touch,
      reparented: touch,
      reordered: touch,
    });
    this.room = openCollabRoom({
      roomId: name,
      editor: this.editor(graph, name),
      joinRoom: () => ({
        makeAction: this.actions.makeAction,
        onPeerJoin: (h) => void (this.join = h),
        onPeerLeave: (h) => void (this.leave = h),
        signalingConnected: () => true,
        discoveryMs: 0,
        media: null,
        leave: async () => this.actions.clear(),
      }),
    });
    this.room.shareDocument();
    this.room.ydoc.on("updateV2", (_u: Uint8Array, origin: unknown) => {
      if (origin === "remote") this.saveSoon();
    });
  }

  get peers(): number {
    return this.sockets.size;
  }

  attach(ws: WebSocket): void {
    const id = randomUUID();
    this.sockets.set(id, ws);
    ws.send(JSON.stringify({ epoch: this.epoch }));
    ws.on("message", (raw: Buffer, binary) => {
      if (!binary) return;
      const { ns, data } = decodeFrame(new Uint8Array(raw));
      this.actions.deliver(ns, data, id);
      if (RELAYED.has(ns)) for (const [other, s] of this.sockets) if (other !== id) s.send(raw);
    });
    ws.on("close", () => {
      this.sockets.delete(id);
      this.leave(id);
    });
    this.join(id);
  }

  /** Tells the room that variables may have changed: it reads them on history events only. */
  recordsChanged(): void {
    for (const h of this.history) h();
  }

  close(): void {
    this.stopTouch();
    this.room.dispose();
    for (const ws of this.sockets.values()) ws.close(4000, "room restarted");
    this.sockets.clear();
  }

  private saveSoon(): void {
    this.broadcast({ saved: false });
    this.timer ??= setTimeout(() => {
      this.timer = null;
      const ids = this.touched;
      this.touched = new Set();
      this.save(ids).then(
        () => this.timer || this.broadcast({ saved: true }),
        (e) => {
          console.error("[room] save failed", e);
          this.broadcast({ saveError: String(e) });
        },
      );
    }, SAVE_DELAY_MS);
  }

  private broadcast(msg: unknown): void {
    for (const ws of this.sockets.values()) ws.send(JSON.stringify(msg));
  }

  /** The headless graph as the room sees an editor: agents write to it through FigmaAPI. */
  private editor(graph: SceneGraph, name: string): RoomEditor {
    const page = () => graph.getPages()[0]?.id ?? graph.rootId;
    return {
      graph,
      isReadOnly: () => false,
      onEditorEvent: (event, handler) => {
        if (event.startsWith("node:")) return graph.onNodeEvents({ [event.slice(5)]: handler });
        if (event === "history:changed") {
          const h = handler as () => void;
          this.history.add(h);
          return () => this.history.delete(h);
        }
        return () => {};
      },
      requestRender: () => {},
      refreshVariables: () => {},
      refreshDocumentSettings: () => {},
      adoptChanges: (apply) => apply(),
      get currentPageId() {
        return page();
      },
      switchPage: async () => {},
      documentName: name,
      setDocumentName: () => {},
      onDocumentRenamed: () => () => {},
    };
  }
}
