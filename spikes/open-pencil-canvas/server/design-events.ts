// Design-change events (juancode-r9e3.1): one per edit to a design doc, pushed to the
// Designs panel over SSE (GET /api/designs/events) instead of it polling every 2.5 s.
// In-process bus; the design service publishes, the SSE route and the chat log subscribe.

import type { Express, Request, Response } from "express";
import { resolve, sep } from "node:path";

/** A touched layer, in its frame's local design points. */
export type DesignEventNode = {
  id: string;
  frameId: string;
  x: number;
  y: number;
  width: number;
  height: number;
};

export type DesignEvent = {
  /** edit: layers changed; comment: threads changed; chat: the doc's chat log changed;
   *  activity: a session ran a read-only tool (nothing changed, no mtime). */
  kind: "edit" | "comment" | "chat" | "activity";
  path: string;
  mtimeMs?: number;
  /** Top-level frames (Section children count) the call touched; empty = the whole doc. */
  frames: string[];
  nodes: DesignEventNode[];
  /** False when the frame list (ids, names, sizes) is unchanged, so a viewer skips relisting;
   *  absent means relist. */
  relist?: boolean;
  /** The juancode session that made the call, when it said (design_call fromSessionId). */
  sessionId?: string;
  tool?: string;
  summary?: string;
  /** Chat pins (core comment ids) the edit addresses (juancode-r9e3.6). */
  pins?: string[];
  at: number;
};

type Listener = (e: DesignEvent) => void;
const listeners = new Set<Listener>();
/** The last event per doc, replayed to a client that connects (no deeper replay). */
const last = new Map<string, DesignEvent>();

export function publishDesignEvent(e: DesignEvent): void {
  // Activity must not displace the edit a reconnecting client catches up from.
  if (e.kind !== "activity") last.set(e.path, e);
  for (const l of listeners) {
    try {
      l(e);
    } catch {
      // one bad subscriber must not stop the others or fail the edit
    }
  }
}

export function onDesignEvent(l: Listener): () => void {
  listeners.add(l);
  return () => listeners.delete(l);
}

/** GET /api/designs/events[?project=]: SSE `event: design`, behind remoteAuth like the rest. */
export function registerDesignEventRoute(app: Express): void {
  app.get("/api/designs/events", (req: Request, res: Response) => {
    const project = typeof req.query.project === "string" && req.query.project;
    const root = project ? resolve(project) + sep : null;
    const wanted = (e: DesignEvent) => !root || e.path.startsWith(root);
    res.writeHead(200, {
      "Content-Type": "text/event-stream; charset=utf-8",
      "Cache-Control": "no-cache, no-transform",
      Connection: "keep-alive",
      "X-Accel-Buffering": "no",
    });
    res.write(": open\n\n");
    const send = (e: DesignEvent) => {
      if (wanted(e)) res.write(`event: design\ndata: ${JSON.stringify(e)}\n\n`);
    };
    for (const e of last.values()) send(e);
    const off = onDesignEvent(send);
    const heartbeat = setInterval(() => res.write(": hb\n\n"), 25_000);
    res.on("close", () => {
      clearInterval(heartbeat);
      off();
    });
  });
}
