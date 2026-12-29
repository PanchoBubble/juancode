// The spike's stand-in for the oracle sidecar: same design.ts, plus the room and the page.
// Usage: tsx server/index.ts <doc.fig> [port]   (give it a COPY of a design)
import express from "express";
import { readFileSync, writeFileSync } from "node:fs";
import { resolve } from "node:path";
import { WebSocketServer } from "ws";
import { callDesignTool, docRoom, hostFonts, listFrames, renderFrame } from "./design.ts";
import { registerDesignEventRoute } from "./design-events.ts";

const doc = resolve(process.argv[2] ?? "copy.fig");
const port = Number(process.argv[3] ?? 4391);
const origin = `http://127.0.0.1:${port}`;
const app = express();
app.use((req, res, next) => {
  if (req.headers.host !== `127.0.0.1:${port}` || (req.headers.origin ?? origin) !== origin)
    return void res.status(403).end();
  res.set(
    "content-security-policy",
    `default-src 'none';${process.env.SPIKE_TEST ? " frame-src 'self';" : ""} script-src 'self' 'wasm-unsafe-eval'; style-src 'self' 'unsafe-inline'; img-src 'self' data: blob:; font-src 'self' data: blob:; worker-src 'self' blob:; connect-src 'self' ws://127.0.0.1:${port}`,
  );
  next();
});
app.use(express.json({ limit: "4mb" }));
registerDesignEventRoute(app);
app.get("/api/doc", (_q, res) => void res.json({ path: doc, fonts: hostFonts?.catalog ?? [] }));
app.get("/api/frames", async (_q, res) => void res.json(await listFrames(doc)));
app.get("/api/frame.png", async (q, res) => {
  res.type("png").send(Buffer.from(await renderFrame(doc, String(q.query.id), 1)));
});
app.get("/api/font", async (q, res) => {
  const data = await hostFonts?.load(String(q.query.family), String(q.query.style));
  if (data) res.type("application/octet-stream").send(Buffer.from(data));
  else res.status(404).end();
});
// What design_call runs, without the MCP envelope: the "agent" side.
app.post("/api/call", async (req, res) => {
  try {
    const { tool, args, sessionId } = req.body;
    res.json((await callDesignTool(doc, tool, args ?? {}, { sessionId })) ?? null);
  } catch (e) {
    res.status(400).json({ error: String(e) });
  }
});
app.get("/api/stats", (_q, res) => void res.json(process.memoryUsage()));
if (process.env.SPIKE_TEST) {
  const original = readFileSync(process.env.SPIKE_ORIGINAL ?? doc);
  app.post("/api/crash", () => process.exit(9));
  app.post("/api/revert-on-disk", (_q, res) => (writeFileSync(doc, original), void res.json(1))); // like git checkout
}
app.use(express.static(resolve(import.meta.dirname, "../dist")));

const t0 = performance.now();
await listFrames(doc);
const server = app.listen(port, "127.0.0.1", () =>
  console.log(`${doc} opened in ${Math.round(performance.now() - t0)} ms, ${origin}`),
);
const wss = new WebSocketServer({ noServer: true, maxPayload: 256 * 1024 * 1024 });
server.on("upgrade", (req, socket, head) => {
  if (req.url !== "/room" || req.headers.origin !== origin) return void socket.destroy();
  wss.handleUpgrade(req, socket, head, (ws) => {
    docRoom(doc).then(
      (room) => room.attach(ws),
      () => ws.close(1011),
    );
  });
});
