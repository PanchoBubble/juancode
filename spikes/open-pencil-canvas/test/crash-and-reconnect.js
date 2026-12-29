const wait = (ms) => new Promise((r) => setTimeout(r, ms));
const N = window.webkit.messageHandlers.native;
const ev = (type, x, y, o = {}) => N.postMessage({ type, x, y, ...o });
const T = {};
for (let i = 0; i < 150 && !window.spike?.marks.shown; i++) await wait(100);
await wait(800);
const E = spike.editor,
  s = E.state,
  G = E.graph;
const call = async (tool, args) =>
  (
    await fetch("/api/call", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ tool, args, sessionId: "agent-1" }),
    })
  ).json();
const rect = document.querySelector("canvas").getBoundingClientRect();
const at = (x, y) => [rect.left + x * s.zoom + s.panX, rect.top + y * s.zoom + s.panY];
const med = (a) => {
  const b = [...a].sort((x, y) => x - y);
  return { median: +b[b.length >> 1].toFixed(1), max: +b.at(-1).toFixed(1), n: b.length };
};
const pos = (n) => ({ x: n.x, y: n.y, w: n.width, h: n.height });
const drag = async (a, b, mid) => {
  await ev("move", ...a);
  await wait(40);
  await ev("down", ...a);
  for (let i = 1; i <= 12; i++) {
    await ev("drag", a[0] + ((b[0] - a[0]) * i) / 12, a[1] + ((b[1] - a[1]) * i) / 12);
    if (i === 6 && mid) await mid();
    await wait(16);
  }
  await ev("up", ...b);
  await wait(120);
};
const srv = async (id) => {
  const n = await call("get_node", { id });
  return { x: n.x, y: n.y, w: n.width, h: n.height, name: n.name };
};
const page = G.getPages()[0];
const sections = page.childIds.map((i) => G.getNode(i));
const f = G.getNode(sections[0].childIds[0]),
  g = G.getNode(sections[1].childIds[0]);
const st = async (v, max = 200) => {
  for (let i = 0; i < max && spike.status.value !== v; i++) await wait(50);
  return spike.status.value;
};
// same field, both sides, then undo
E.updateNodeWithUndo(f.id, { x: 100 }, "Move");
await wait(600);
await call("update_node", { id: f.id, x: 300 });
await wait(200);
E.undoAction();
await wait(500);
T.sameField = {
  canvas: f.x,
  server: (await srv(f.id)).x,
  note: "owner 24->100, agent ->300, owner undo",
};
// edit just before a crash (inside the save delay)
const n0 = [...G.getAllNodes()].length,
  z = s.zoom;
E.updateNodeWithUndo(g.id, { name: "saved before crash" }, "Rename");
await wait(700);
E.updateNodeWithUndo(g.id, { x: g.x + 5 }, "Move");
const lost = g.x;
fetch("/api/crash", { method: "POST" }).catch(() => {});
T.offline = await st("offline");
T.readOnly = (() => {
  try {
    E.updateNodeWithUndo(f.id, { x: 1 }, "x");
    return f.x === 1 ? "edited" : "ignored";
  } catch (e) {
    return String(e.message).slice(0, 80);
  }
})();
const t0 = performance.now();
T.back = await st("saved");
T.reconnectMs = Math.round(performance.now() - t0);
await wait(1500);
T.afterRestart = {
  nodes: [n0, [...G.getAllNodes()].length],
  sameZoom: z === s.zoom,
  name: G.getNode(g.id)?.name,
  x: [lost, G.getNode(g.id)?.x],
  server: await srv(g.id),
  pages: G.getPages().length,
};
await call("update_node", { id: g.id, name: "agent after restart" });
await wait(200);
T.agentStillLive = G.getNode(g.id).name;
E.updateNodeWithUndo(g.id, { y: 55 }, "Move");
await wait(800);
T.ownerStillSaved = (await srv(g.id)).y;
E.undoAction();
await wait(100);
E.undoAction();
await wait(600);
T.undoAcrossRestart = { canvas: [g.x, g.y], server: await srv(g.id) };
T.errs = window.__errs.slice(0, 5);
return JSON.stringify(T, null, 1);
