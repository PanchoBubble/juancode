// The minimap and zoom pill (juancode-wq6i.20), looking and behaving as the picture view's
// (AgentMapMinimap and AgentMapZoomPill in the native app).
import { computed, h, onUnmounted, shallowRef, type Ref } from "vue";
import type { Editor } from "@open-pencil/core";

const WIDTH = 126;
const HEIGHT = 80;
const MARGIN = 6;
/** √φ, the picture view's zoom step. */
const STEP = Math.sqrt((1 + Math.sqrt(5)) / 2);

export function useMinimap(editor: Editor, open: Ref<string | null>) {
  const { state } = editor;
  const size = shallowRef(editor.getViewportSize());
  const resized = () => {
    size.value = { width: innerWidth, height: innerHeight };
    // Keep fitted frames clear of the toolbar, including its raised position on narrow canvases.
    editor.setViewportChrome({ top: 0, right: 0, bottom: innerWidth <= 640 ? 88 : 52, left: 0 });
  };
  window.addEventListener("resize", resized);
  onUnmounted(() => window.removeEventListener("resize", resized));
  resized();

  /** The page's frames, those in sections too. Read again when the doc changes, not on a pan. */
  const frames = computed(() => {
    void [state.sceneVersion, state.renderVersion];
    const out: { id: string; x: number; y: number; width: number; height: number }[] = [];
    const add = (id: string) => {
      const n = editor.graph.getNode(id);
      if (!n?.visible) return;
      if (n.type === "SECTION") return n.childIds.forEach(add);
      const { x, y } = editor.graph.getAbsolutePosition(id);
      out.push({ id, x, y, width: n.width, height: n.height });
    };
    editor.graph.getNode(state.currentPageId)?.childIds.forEach(add);
    return out;
  });

  /** World → minimap: the frames' bounds fitted with a small margin. */
  const fit = computed(() => {
    const f = frames.value;
    if (!f.length) return null;
    const left = Math.min(...f.map((r) => r.x));
    const top = Math.min(...f.map((r) => r.y));
    const width = Math.max(...f.map((r) => r.x + r.width)) - left;
    const height = Math.max(...f.map((r) => r.y + r.height)) - top;
    const k = Math.min(
      (WIDTH - 2 * MARGIN) / Math.max(width, 1),
      (HEIGHT - 2 * MARGIN) / Math.max(height, 1),
    );
    return { k, x: WIDTH / 2 - (left + width / 2) * k, y: HEIGHT / 2 - (top + height / 2) * k };
  });

  function moveTo(e: PointerEvent) {
    const f = fit.value;
    if (!f) return;
    const box = (e.currentTarget as Element).getBoundingClientRect();
    editor.centerOn((e.clientX - box.left - f.x) / f.k, (e.clientY - box.top - f.y) / f.k);
  }

  function map() {
    const f = fit.value;
    if (!f) return null;
    // The visible area, kept inside the minimap so its outline never leaves it.
    const clamp = (v: number, max: number) => Math.min(Math.max(v, 1), max - 1);
    const at = (v: number, pan: number, offset: number) => ((v - pan) / state.zoom) * f.k + offset;
    const left = clamp(at(0, state.panX, f.x), WIDTH);
    const top = clamp(at(0, state.panY, f.y), HEIGHT);
    const right = clamp(at(size.value.width, state.panX, f.x), WIDTH);
    const bottom = clamp(at(size.value.height, state.panY, f.y), HEIGHT);
    return h(
      "svg",
      {
        class: "minimap",
        width: WIDTH,
        height: HEIGHT,
        role: "img",
        "aria-label": "Minimap",
        onPointerdown(e: PointerEvent) {
          if (e.button !== 0) return;
          (e.currentTarget as Element).setPointerCapture(e.pointerId);
          moveTo(e);
        },
        onPointermove(e: PointerEvent) {
          if ((e.currentTarget as Element).hasPointerCapture(e.pointerId)) moveTo(e);
        },
      },
      [
        frames.value.map((r) =>
          h("rect", {
            key: r.id,
            class: { open: r.id === open.value },
            x: r.x * f.k + f.x,
            y: r.y * f.k + f.y,
            width: r.width * f.k,
            height: r.height * f.k,
            rx: 2,
          }),
        ),
        h("rect", { class: "view", x: left, y: top, width: right - left, height: bottom - top }),
      ],
    );
  }

  const button = (label: string, name: string, onClick: () => void) =>
    h("button", { title: name, "aria-label": name, onClick }, label);

  // The press is kept from taking focus, so a text being edited on the canvas stays in its edit.
  return () =>
    h("div", { class: "nav", onMousedown: (e: Event) => e.preventDefault() }, [
      map(),
      h("div", { class: "zoom" }, [
        button("−", "Zoom out", () => editor.zoomToLevel(state.zoom / STEP)),
        h("span", `${Math.round(state.zoom * 100)}%`),
        button("+", "Zoom in", () => editor.zoomToLevel(state.zoom * STEP)),
        button("Fit", "Show every frame", () => editor.zoomToFit()),
      ]),
    ]);
}
