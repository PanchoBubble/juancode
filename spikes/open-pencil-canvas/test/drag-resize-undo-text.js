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
  other = G.getNode(sections[1].childIds[0]);
T.frame = f.name;
E.select([f.id]);
await wait(100);
const p0 = G.getAbsolutePosition(f.id),
  before = pos(f),
  otherBefore = other.name;
const c = at(p0.x + f.width / 2, p0.y + 14);
await drag(c, [c[0] + 50, c[1] + 30], async () => {
  await call("update_node", { id: other.id, name: "Agent renamed other" });
  await call("update_node", { id: f.id, name: "Agent renamed same" });
});
T.selected = [...s.selectedIds].map((i) => G.getNode(i)?.name);
T.before = before;
T.afterDrag = pos(f);
T.agentSeenInCanvas = [other.name, f.name];
await wait(900);
T.status = spike.status.value;
T.serverAfterDrag = await srv(f.id);
const p1 = G.getAbsolutePosition(f.id);
const k = at(p1.x + f.width, p1.y + f.height);
await drag(k, [k[0] - 40, k[1] - 25]);
T.afterResize = pos(f);
await wait(700);
T.serverAfterResize = await srv(f.id);
// agent changes the same layer again, then the owner undoes twice (⌘Z)
await call("update_node", { id: f.id, opacity: 0.5 });
await wait(200);
await ev("key", 0, 0, { key: "z", code: 6, cmd: true });
await wait(200);
T.undo1 = { ...pos(f), opacity: f.opacity, name: f.name };
await ev("key", 0, 0, { key: "z", code: 6, cmd: true });
await wait(200);
T.undo2 = { ...pos(f), opacity: f.opacity, name: f.name, other: other.name };
await wait(700);
T.serverAfterUndo = await srv(f.id);
// both sides move the same layer, then undo
await drag(at(p0.x + f.width / 2, p0.y + 14), [c[0] + 50, c[1] + 30]);
const mine = pos(f);
await wait(500);
await call("update_node", { id: f.id, x: 777 });
await wait(200);
const theirs = pos(f);
await ev("key", 0, 0, { key: "z", code: 6, cmd: true });
await wait(200);
T.sameField = { mine, theirs, undone: pos(f) };
// text edit
const text =
  [...G.getAllNodes()].find((n) => n.type === "TEXT" && n.parentId === f.id) ??
  [...G.getAllNodes()].find((n) => n.type === "TEXT" && !n.id.includes(";"));
E.select([text.id]);
const tp = G.getAbsolutePosition(text.id);
E.zoomToSelection();
await wait(400);
const tc = at(tp.x + text.width / 2, tp.y + text.height / 2);
const old = text.text;
for (const k of [1, 2]) {
  await ev("down", ...tc, { clicks: k });
  await ev("up", ...tc, { clicks: k });
  await wait(60);
}
await wait(200);
T.editing = s.editingTextId === text.id;
for (const ch of "Hi") {
  await ev("key", 0, 0, { key: ch, code: 4 });
  await wait(60);
}
await ev("key", 0, 0, { key: "\u001b", code: 53 });
await wait(900);
const st = await call("get_node", { id: text.id });
T.text = { old, now: text.text, server: st.text ?? st.characters };
T.errs = window.__errs;
T.status2 = spike.status.value;
return JSON.stringify(T, null, 1);
