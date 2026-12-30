// Agents' cursors (juancode-wq6i.22). Agents have no pointer: the sidecar says which layers each one's
// last call was on, and its cursor sits at their lower right. Drawn over the canvas, so it is never
// part of the document, takes no clicks and leaves the camera alone.
import { computed, h, watch, type Ref } from "vue";
import type { Editor } from "@open-pencil/core";
import type { AgentCursor } from "../../oracle-mcp/src/design-room-frame.ts";

const COLORS = 5;
const GLIDE_MS = 350;

export function useCursors(editor: Editor, cursors: Ref<AgentCursor[] | undefined>) {
  const { state } = editor;
  const elements = new Map<string, Element>();
  const still = matchMedia("(prefers-reduced-motion: reduce)");

  /** A layer's box in page points, or null when it is on another page or gone. */
  function box(id: string) {
    const node = editor.graph.getNode(id);
    let page = node;
    while (page && page.type !== "CANVAS")
      page = page.parentId ? editor.graph.getNode(page.parentId) : undefined;
    if (!node || page?.id !== state.currentPageId) return null;
    const { x, y } = editor.graph.getAbsolutePosition(id);
    return { x, y, right: x + node.width, bottom: y + node.height };
  }

  const placed = computed(() => {
    void [state.sceneVersion, state.renderVersion];
    return (cursors.value ?? []).map((c) => {
      const boxes = c.at.flatMap((id) => box(id) ?? []);
      return {
        ...c,
        point: boxes.length
          ? {
              x: Math.max(...boxes.map((b) => b.right)),
              y: Math.max(...boxes.map((b) => b.bottom)),
            }
          : null,
      };
    });
  });

  // The glide is an offset that runs out, so a pan or zoom meanwhile does not lag behind.
  let last = new Map<string, { x: number; y: number }>();
  watch(
    placed,
    (now) => {
      const next = new Map<string, { x: number; y: number }>();
      for (const { id, point } of now) {
        if (!point) continue;
        next.set(id, point);
        const was = last.get(id);
        if (!was || still.matches || (was.x === point.x && was.y === point.y)) continue;
        const dx = (was.x - point.x) * state.zoom;
        const dy = (was.y - point.y) * state.zoom;
        elements.get(id)?.animate([{ translate: `${dx}px ${dy}px` }, { translate: "0 0" }], {
          duration: GLIDE_MS,
          easing: "ease-in-out",
        });
      }
      last = next;
    },
    { flush: "post" },
  );

  const px = (v: number) => `${v}px`;
  const screen = (x: number, y: number) => ({
    left: px(x * state.zoom + state.panX),
    top: px(y * state.zoom + state.panY),
  });

  return () => {
    const here = new Map<string, number>();
    return placed.value.map((c) => {
      const color = `color${c.color % COLORS}`;
      // Two agents on one layer: the second name goes under the first.
      const spot = c.point && `${c.point.x} ${c.point.y}`;
      const under = (spot && here.get(spot)) || 0;
      if (spot) here.set(spot, under + 1);
      return [
        (c.edit?.ids ?? []).map((id) => {
          const b = box(id);
          return (
            b &&
            h("div", {
              key: `${c.id} ${c.edit!.seq} ${id}`,
              class: ["changed", color],
              style: {
                ...screen(b.x, b.y),
                width: px((b.right - b.x) * state.zoom),
                height: px((b.bottom - b.y) * state.zoom),
              },
            })
          );
        }),
        c.point &&
          h(
            "div",
            {
              key: c.id,
              class: ["agent", color],
              style: screen(c.point.x, c.point.y),
              ref: (el) => void (el ? elements.set(c.id, el as Element) : elements.delete(c.id)),
            },
            [
              h("svg", { width: 12, height: 17, style: { left: "-4px", top: "-4px" } }, [
                h("path", { d: "M0 0V14L4 10.5L7 16.5L10 15L7 9.5L12 9Z" }),
              ]),
              h("b", { style: { marginTop: px(under * 22) } }, c.who),
            ],
          ),
      ];
    });
  };
}
