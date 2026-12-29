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
const f = G.getNode(sections[0].childIds[0]);
E.updateNodeWithUndo(f.id, { name: "Mine" }, "Rename");
const mk = async () => {
  const id = E.createShape("RECTANGLE", 100, 100, 200, 160, f.id);
  await wait(700);
  E.select([id]);
  E.zoomToSelection();
  await wait(400);
  return id;
};
const id = await mk();
const p = G.getAbsolutePosition(id);
const a = at(p.x + 100, p.y + 80);
let del;
await drag(a, [a[0] + 60, a[1] + 30], async () => {
  del = await call("delete_node", { id });
  if (del?.error) del = await call("delete_nodes", { ids: [id] });
});
await wait(700);
T.deletedWhileDragging = {
  del,
  canvas: !!G.getNode(id),
  server: await call("get_node", { id }).then((r) => r?.error ?? "exists"),
};
E.undoAction();
await wait(600);
T.thenUndo = {
  canvas: !!G.getNode(id),
  server: await call("get_node", { id }).then((r) => r?.error ?? "exists"),
  name: f.name,
};
// a real move by mouse
const id2 = await mk();
const n2 = G.getNode(id2),
  p2 = G.getAbsolutePosition(id2),
  b = at(p2.x + 100, p2.y + 80);
const m0 = pos(n2);
await drag(b, [b[0] + 60, b[1] + 30]);
await wait(700);
T.move = { from: m0, to: pos(n2), server: await srv(id2) };
const count = [...E.graph.getAllNodes()].length;
await fetch("/api/revert-on-disk", { method: "POST" });
await fetch("/api/frames");
await wait(3000);
T.afterDiskChange = {
  status: spike.status.value,
  count: [count, [...E.graph.getAllNodes()].length],
  gone: !E.graph.getNode(id2),
  name: E.graph.getNode(f.id)?.name,
};
E.undoAction();
await wait(700);
T.undoAfterDiskChange = {
  errs: window.__errs.slice(0, 5),
  exists: !!E.graph.getNode(id2),
  server: await call("get_node", { id: id2 }).then((r) => r?.error ?? "exists"),
};
return JSON.stringify(T, null, 1);
