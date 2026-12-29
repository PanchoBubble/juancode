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
// a second canvas in the same page (iframe): both directions
const fr = document.createElement("iframe");
fr.src = "/";
fr.style.cssText = "position:fixed;left:0;top:0;width:700px;height:400px;z-index:9";
document.body.append(fr);
for (let i = 0; i < 100 && !fr.contentWindow.spike?.marks.document; i++) await wait(100);
await wait(500);
const E2 = fr.contentWindow.spike.editor;
E.updateNodeWithUndo(f.id, { x: 61 }, "Move");
await wait(300);
T.twoCanvases = [E2.graph.getNode(f.id).x];
E2.updateNodeWithUndo(f.id, { y: 62 }, "Move");
await wait(700);
T.twoCanvases.push(f.y, await srv(f.id));
fr.remove();
// create here, reload there
const id = E.createShape("RECTANGLE", 10, 10, 50, 40, f.id);
await wait(800);
T.created = { id, server: await srv(id) };
// comments
const c = await call("add_comment", {
  text: "Pin from sidecar",
  node: f.id,
  x: 5,
  y: 5,
  author: "juan",
});
await wait(200);
T.commentInCanvas = JSON.stringify(G.getNode(G.rootId).pluginData).includes("Pin from sidecar");
// variable made by an agent
T.toolErr = await call("create_collection", { name: "Tokens" });
await wait(300);
T.varCollections = G.variableCollections.size;
// agent deletes the layer the owner is dragging
E.select([id]);
E.zoomToSelection();
await wait(400);
const p = G.getAbsolutePosition(id);
const a = at(p.x + 25, p.y + 20);
await drag(a, [a[0] + 60, a[1] + 30], () => call("delete_node", { id }));
await wait(700);
T.deletedWhileDragging = {
  canvas: !!G.getNode(id),
  server: await call("get_node", { id }).then((r) => r?.error ?? "exists"),
};
// undo of the owner's own create+agent delete does not break; then crash, ids after reload
const id2 = E.createShape("ELLIPSE", 80, 10, 50, 40, f.id);
await wait(900);
fetch("/api/crash", { method: "POST" }).catch(() => {});
for (let i = 0; i < 100 && spike.status.value !== "offline"; i++) await wait(50);
for (let i = 0; i < 200 && spike.status.value !== "saved"; i++) await wait(50);
await wait(1500);
T.idAfterRestart = {
  id2,
  canvas: !!G.getNode(id2),
  server: await call("get_node", { id: id2 }).then((r) => r?.error ?? r.name),
  count: [...G.getAllNodes()].length,
};
// file replaced on disk
await fetch("/api/revert-on-disk", { method: "POST" });
await fetch("/api/frames");
await wait(2500);
T.afterDiskChange = {
  status: spike.status.value,
  ellipseGone: !E.graph.getNode(id2),
  x: E.graph.getNode(f.id)?.x,
};
// sidecar render cost of the same edit, for comparison
const t1 = performance.now();
await (await fetch("/api/frame.png?id=" + f.id)).arrayBuffer();
T.pngMs = Math.round(performance.now() - t1);
T.errs = window.__errs.slice(0, 8);
return JSON.stringify(T, null, 1);
