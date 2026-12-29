// The live canvas's way in (juancode-wq6i.11): the room WebSocket, the page and the Mac's fonts.

import type { Server } from "node:http";
import { fileURLToPath } from "node:url";
import express, { type Express } from "express";
import { WebSocketServer } from "ws";
import type { RoomMessage } from "./design-room-frame.ts";
import { designFontFace, designFonts, joinDesignRoom } from "./design.ts";
import { upgradeRefusal } from "./remote-auth.ts";

export const ROOM_PATH = "/api/designs/room";
/** Where the built canvas page goes; until it is built the route answers 404. */
const CANVAS_PAGE = fileURLToPath(new URL("../../design-canvas/dist", import.meta.url));

/** `ws://…/api/designs/room?path=<abs .fig path>`. Upgrades skip Express, so the origin and token
 *  rules of the other routes are applied here. */
export function serveDesignRooms(server: Server, pairingToken: string): void {
  // The size collab itself allows for one message.
  const wss = new WebSocketServer({ noServer: true, maxPayload: 256 * 1024 * 1024 });
  server.on("upgrade", (req, socket, head) => {
    socket.on("error", () => socket.destroy());
    const url = URL.parse(req.url ?? "", "http://localhost");
    const refused = upgradeRefusal(req, pairingToken) ?? (url?.pathname === ROOM_PATH ? null : 404);
    if (refused) {
      socket.end(`HTTP/1.1 ${refused} Refused\r\nConnection: close\r\nContent-Length: 0\r\n\r\n`);
      return;
    }
    wss.handleUpgrade(req, socket, head, (ws) => {
      ws.on("error", (e) => console.warn("[design room] socket:", e.message));
      joinDesignRoom(url?.searchParams.get("path") ?? "", ws).catch((e: unknown) => {
        const message: RoomMessage = { error: e instanceof Error ? e.message : String(e) };
        ws.send(JSON.stringify(message));
        ws.close(1011);
      });
    });
  });
}

export function registerCanvasRoutes(app: Express): void {
  app.get("/api/designs/fonts", async (_req, res) => {
    res.json(await designFonts());
  });
  app.get("/api/designs/font", async (req, res) => {
    const { family, style } = req.query;
    if (typeof family !== "string" || typeof style !== "string")
      return void res.status(400).json({ error: "family and style required" });
    const face = await designFontFace(family, style);
    if (!face) return void res.status(404).json({ error: `no font ${family} ${style}` });
    res.type("application/octet-stream").send(Buffer.from(face));
  });
  app.use(
    "/designs/canvas",
    (req, res, next) => {
      const { host } = req.headers;
      res.set(
        "content-security-policy",
        "default-src 'none'; script-src 'self' 'wasm-unsafe-eval'; style-src 'self' 'unsafe-inline'; " +
          "img-src 'self' data: blob:; font-src 'self' data: blob:; worker-src 'self' blob:; " +
          `connect-src 'self' ws://${host} wss://${host}; frame-ancestors 'none'; base-uri 'none'`,
      );
      next();
    },
    express.static(CANVAS_PAGE),
  );
}
