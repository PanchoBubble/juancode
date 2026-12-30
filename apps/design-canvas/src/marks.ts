// Pins and regions on the live canvas (juancode-wq6i.13). The app says which ones there are (the
// same pins and threads its picture view draws) and keeps the chat; the page draws them where the
// camera has their frame now, and reports clicks and new ones.
import { computed, h, onUnmounted, shallowRef, watch } from "vue";
import type { Editor } from "@open-pencil/core";

type Rect = { x: number; y: number; width: number; height: number };

/** A pin (0 × 0) or region in frame-local design points. */
export type Mark = Rect & {
  id: string;
  frame: string;
  label: string;
  /** draft, open, addressed or question for a chat pin; comment for any other thread. */
  state: string;
  title: string;
};
export type Marks = { frames: string[]; marks: Mark[]; selected: string };

/** What the page asks of the app. `at` is where on the page to open the composer or the thread. */
export type MarkMessage =
  | { open: string; at: { x: number; y: number } }
  | { pin: Rect & { frame: string; nodes: string[] }; at: { x: number; y: number } };

export function useMarks(editor: Editor, post: (m: MarkMessage) => void) {
  const { state } = editor;
  const data = shallowRef<Marks>({ frames: [], marks: [], selected: "" });
  const commenting = computed(() => state.activeTool === "COMMENT");
  const drag = shallowRef<{ from: [number, number]; to: [number, number] } | null>(null);

  const toScreen = (x: number, y: number) =>
    [x * state.zoom + state.panX, y * state.zoom + state.panY] as const;

  /** Where `frame` is now, or null when it is on another page or gone. */
  function frameRect(id: string): Rect | null {
    const node = editor.graph.getNode(id);
    let page = node;
    while (page && page.type !== "CANVAS")
      page = page.parentId ? editor.graph.getNode(page.parentId) : undefined;
    if (!node || page?.id !== state.currentPageId) return null;
    const { x, y } = editor.graph.getAbsolutePosition(id);
    return { x, y, width: node.width, height: node.height };
  }

  /** The graph changes in place, so these two counters are what says it did. */
  const moved = () => void [state.sceneVersion, state.renderVersion];

  const placed = computed(() => {
    moved();
    return data.value.marks.flatMap((m) => {
      const f = frameRect(m.frame);
      if (!f) return [];
      const [left, top] = toScreen(f.x + m.x, f.y + m.y);
      return { ...m, left, top, w: m.width * state.zoom, h: m.height * state.zoom };
    });
  });

  // A mark picked in the chat or the comments list comes into view.
  watch(
    () => data.value.selected,
    (id) => {
      const m = placed.value.find((m) => m.id === id);
      if (!m) return;
      const { width, height } = editor.getViewportSize();
      const bottom = height - editor.getViewportChrome().bottom - 12;
      if (m.left >= 24 && m.left <= width - 24 && m.top >= 24 && m.top <= bottom) return;
      state.panX += width / 2 - m.left;
      state.panY += height / 2 - m.top;
      editor.requestRender();
    },
  );

  /** The frame under a point of the canvas, the smallest where they overlap. */
  function frameAt(x: number, y: number) {
    return data.value.frames
      .flatMap((id) => {
        const r = frameRect(id);
        return r && x >= r.x && y >= r.y && x <= r.x + r.width && y <= r.y + r.height
          ? { id, ...r }
          : [];
      })
      .sort((a, b) => a.width * a.height - b.width * b.height)[0];
  }

  /** A drag shorter than a few points is a click: a pin. Both ends stay on the frame it began on. */
  function drop(from: [number, number], to: [number, number]) {
    const world = ([x, y]: [number, number]) =>
      [(x - state.panX) / state.zoom, (y - state.panY) / state.zoom] as const;
    const [ax, ay] = world(from);
    const frame = frameAt(ax, ay);
    if (!frame) return;
    const local = ([x, y]: readonly [number, number]) =>
      [
        Math.round(Math.min(Math.max(x - frame.x, 0), frame.width)),
        Math.round(Math.min(Math.max(y - frame.y, 0), frame.height)),
      ] as const;
    const a = local([ax, ay]);
    const b = local(world(to));
    const click = Math.hypot(to[0] - from[0], to[1] - from[1]) < 4;
    post({
      pin: {
        frame: frame.id,
        x: click ? a[0] : Math.min(a[0], b[0]),
        y: click ? a[1] : Math.min(a[1], b[1]),
        width: click ? 0 : Math.abs(b[0] - a[0]),
        height: click ? 0 : Math.abs(b[1] - a[1]),
        nodes: [],
      },
      at: { x: to[0], y: to[1] },
    });
  }

  /** The selected layers by the frame they are in. */
  const selection = computed(() => {
    moved();
    const frames = new Set(data.value.frames);
    const out = new Map<string, string[]>();
    for (const id of state.selectedIds) {
      let at = editor.graph.getNode(id);
      while (at && !frames.has(at.id))
        at = at.parentId ? editor.graph.getNode(at.parentId) : undefined;
      if (at) out.set(at.id, [...(out.get(at.id) ?? []), id]);
    }
    return out;
  });

  /** One pin per frame, over the box around the selected layers in it. */
  function sendSelection() {
    for (const [frame, nodes] of selection.value) {
      const f = frameRect(frame);
      if (!f) continue;
      const boxes = nodes.map((id) => ({
        ...editor.graph.getAbsolutePosition(id),
        node: editor.graph.getNode(id)!,
      }));
      const clamp = (v: number, max: number) => Math.round(Math.min(Math.max(v, 0), max));
      const x = clamp(Math.min(...boxes.map((b) => b.x)) - f.x, f.width);
      const y = clamp(Math.min(...boxes.map((b) => b.y)) - f.y, f.height);
      const width = clamp(Math.max(...boxes.map((b) => b.x + b.node.width)) - f.x, f.width) - x;
      const height = clamp(Math.max(...boxes.map((b) => b.y + b.node.height)) - f.y, f.height) - y;
      const [atX, atY] = toScreen(f.x + x, f.y + y);
      post({ pin: { frame, x, y, width, height, nodes }, at: { x: atX, y: atY } });
    }
  }

  // Comment mode takes the press before the editor's own handlers on the canvas see it; scrolling
  // and pinching still reach them.
  const onCanvas = (e: Event) => commenting.value && (e.target as Element).closest(".canvas");
  const point = (e: PointerEvent): [number, number] => [e.clientX, e.clientY];
  const handlers = {
    onPointerdownCapture(e: PointerEvent) {
      if (e.button !== 0 || !onCanvas(e)) return;
      e.stopPropagation();
      e.preventDefault();
      (e.currentTarget as Element).setPointerCapture(e.pointerId);
      drag.value = { from: point(e), to: point(e) };
    },
    onPointermove(e: PointerEvent) {
      if (drag.value) drag.value = { from: drag.value.from, to: point(e) };
    },
    onPointerup(e: PointerEvent) {
      const d = drag.value;
      drag.value = null;
      if (d) drop(d.from, point(e));
    },
    onPointercancel: () => (drag.value = null),
    onMousedownCapture: (e: Event) => void (onCanvas(e) && e.stopPropagation()),
    onDblclickCapture: (e: Event) => void (onCanvas(e) && e.stopPropagation()),
  };

  function onKey(e: KeyboardEvent) {
    if (e.key !== "Escape" || !commenting.value) return;
    e.stopImmediatePropagation();
    editor.setTool("SELECT");
    drag.value = null;
  }
  window.addEventListener("keydown", onKey, true);
  onUnmounted(() => window.removeEventListener("keydown", onKey, true));

  const box = (left: number, top: number, width: number, height: number) => ({
    left: `${left}px`,
    top: `${top}px`,
    width: `${width}px`,
    height: `${height}px`,
  });

  function button(name: string, path: string, tool?: "SELECT" | "HAND" | "COMMENT") {
    const active = state.activeTool === tool;
    return h(
      "button",
      {
        title: tool === "COMMENT" ? "Comment · Click to pin, drag for a region, Esc to stop" : name,
        "aria-label": name,
        "aria-pressed": tool ? active : undefined,
        disabled: !tool && !selection.value.size,
        onClick: tool
          ? () => editor.setTool(tool === "COMMENT" && active ? "SELECT" : tool)
          : sendSelection,
      },
      [h("svg", { viewBox: "0 0 24 24", "aria-hidden": true }, [h("path", { d: path })])],
    );
  }

  function view() {
    const d = drag.value;
    return [
      placed.value.map((m) => [
        (m.width > 0 || m.height > 0) &&
          h("div", {
            key: `${m.id} area`,
            class: ["region", m.state],
            style: box(m.left, m.top, m.w, m.h),
          }),
        h(
          "button",
          {
            key: m.id,
            class: ["pin", m.state, { selected: m.id === data.value.selected }],
            style: { left: `${m.left}px`, top: `${m.top}px` },
            title: m.title,
            "aria-label": `Pin ${m.label}, ${m.state}`,
            onClick: () => post({ open: m.id, at: { x: m.left + 9, y: m.top } }),
          },
          m.label,
        ),
      ]),
      d &&
        h("div", {
          class: "region draft",
          style: box(
            Math.min(d.from[0], d.to[0]),
            Math.min(d.from[1], d.to[1]),
            Math.abs(d.to[0] - d.from[0]),
            Math.abs(d.to[1] - d.from[1]),
          ),
        }),
      h("div", { class: "tools", role: "group", "aria-label": "Canvas tools" }, [
        button("Pointer", "M4 4l16 6-7 3-3 7Z", "SELECT"),
        button(
          "Hand",
          "M7 13V6a2 2 0 0 1 4 0v4-6a2 2 0 0 1 4 0v6-4a2 2 0 0 1 4 0v5-2a1.5 1.5 0 0 1 3 0v5a8 8 0 0 1-8 8c-4 0-6-1-11-7a2 2 0 0 1 3-3Z",
          "HAND",
        ),
        button("Comment", "M3 21l2-6a8 8 0 1 1 4 4Z", "COMMENT"),
        h("span"),
        button("Send selection to the agent", "M3 10l18-7-7 18-3-8Z M11 13L21 3"),
      ]),
    ];
  }

  return { data, commenting, handlers, view };
}
