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
T.marks = spike.marks;
T.nodes = [...G.getAllNodes()].length;
const f = G.getNode(sections[0].childIds[0] ?? sections[0].id);
E.select([]);
// what fits on screen: zoom to the first frame
E.select([f.id]);
E.zoomToSelection();
E.select([]);
await wait(500);
const within = (n, id) => {
  for (let p = n; p; p = G.getNode(p.parentId)) if (p.id === id) return true;
};
const texts = [...G.getAllNodes()].filter(
  (n) => n.type === "TEXT" && !n.id.includes(";") && within(n, page.id),
);
const text = texts.find((n) => within(n, f.id)) ?? texts[0];
if (!within(text, f.id)) {
  E.select([text.parentId]);
  E.zoomToSelection();
  E.select([]);
  await wait(600);
}
const once = (e, ok) =>
  new Promise((r) => {
    const off = E.onEditorEvent(e, (...a) => {
      if (ok(...a)) {
        off();
        r(performance.now());
      }
    });
  });
const lat = { toGraph: [], toScreen: [], callReturns: [] };
for (let i = 0; i < 20; i++) {
  const t0 = performance.now();
  let tg = 0;
  const g = once("node:updated", (id) => id === text.id).then((t) => {
    tg = t;
    return new Promise((r) => {
      const off = E.onEditorEvent("render:presented", () => {
        off();
        r(performance.now());
      });
    });
  });
  const c = call("update_node", { id: text.id, text: "Edit " + i }).then(() => performance.now());
  lat.toScreen.push((await g) - t0);
  lat.toGraph.push(tg - t0);
  lat.callReturns.push((await c) - t0);
  await wait(120);
}
T.latency = Object.fromEntries(Object.entries(lat).map(([k, v]) => [k, med(v)]));
// one render call that builds a card
const before = [...G.getAllNodes()].length;
const t0 = performance.now();
let first = 0;
const off = E.onEditorEvent("node:created", () => (first ||= performance.now()));
const r = await call("render", {
  jsx: '<Frame name="Agent card" x={40} y={-400} w={360} h={200} bg="#2b2b44" rounded={16} flex="col" p={20} gap={10}><Text size={22} color="#fff">Agent card</Text><Text size={14} color="#bbb">Made by one render call</Text><Frame name="Button" bg="#4466ff" rounded={8} px={14} py={8}><Text color="#fff" size={14}>Open</Text></Frame></Frame>',
});
await wait(300);
off();
T.render = {
  error: r?.error,
  firstLayerMs: Math.round(first - t0),
  added: [...G.getAllNodes()].length - before,
};
// pan and zoom with real wheel events, frame pacing
const pace = async (n, o) => {
  const ts = [];
  let on = true;
  const loop = (t) => {
    ts.push(t);
    if (on) requestAnimationFrame(loop);
  };
  requestAnimationFrame(loop);
  const z = s.zoom,
    x = s.panX;
  for (let i = 0; i < n; i++) {
    await ev("wheel", rect.left + 400, 400, o(i));
    await wait(8);
  }
  on = false;
  await wait(400);
  const d = ts.slice(1).map((t, i) => t - ts[i]);
  return {
    ...med(d),
    over33: d.filter((v) => v > 33).length,
    zoom: [+z.toFixed(3), +s.zoom.toFixed(3)],
    panDx: Math.round(s.panX - x),
  };
};
E.zoomToFit();
await wait(500);
E.zoomToFit();
await wait(600);
T.pan = await pace(100, (i) => ({ dx: i < 50 ? 12 : -12, dy: i < 50 ? 6 : -6 }));
{
  E.select([f.id]);
  E.zoomToSelection();
  E.select([]);
  await wait(800);
  T.panClose = await pace(100, (i) => ({ dx: i < 50 ? 12 : -12, dy: i < 50 ? 6 : -6 }));
}
T.zoom = await pace(80, (i) => ({ dy: i < 40 ? 10 : -10, cmd: true }));
T.pid = await ev("mem");
T.server = await (await fetch("/api/stats")).json();
T.errs = window.__errs;

return JSON.stringify(T);
