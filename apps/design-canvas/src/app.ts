// The live design canvas (juancode-wq6i.12): OpenPencil's editor on a doc's room. The native app
// shows it in a web view (DesignCanvas.swift) and drives it through `window.designCanvas`.
import {
  computed,
  defineComponent,
  h,
  onUnmounted,
  ref,
  shallowReactive,
  shallowRef,
  watch,
} from "vue";
import { createDefaultEditorState, createEditor } from "@open-pencil/core";
import { SceneGraph } from "@open-pencil/scene-graph";
import { provideEditor } from "@open-pencil/vue";
import { CanvasRoot, CanvasSurface } from "@open-pencil/vue/canvas";
import { useEditorKeyboard } from "@open-pencil/vue/editor/keyboard";
import { joinRoom } from "./room.ts";
import { useMarks, type MarkMessage, type Marks } from "./marks.ts";
import { useMinimap } from "./minimap.ts";
import { useCursors } from "./cursors.ts";

/** What an agent's last call changed: its layers, outlined under its name for a few seconds. Only
 *  drawn with a sidecar too old to send cursors (cursors.ts draws both). */
type Touch = { ids: string[]; who: string };
type Camera = { page: string; zoom: number; panX: number; panY: number };

/** What the app's bars and the status chip cover, so a fitted frame is clear of them. */
const COVERED = { top: 48, right: 0, bottom: 40, left: 0 };
const TOUCH_MS = 3000;
const MAX_OUTLINES = 12;
/** Kept across a reload of the page, which is how the app recovers a crashed web process. */
const CAMERA_KEY = "camera";

declare global {
  interface Window {
    /** Called by the native app. */
    designCanvas?: {
      show: (frame: string, component?: string) => void;
      touch: (touch: Touch) => void;
      marks: (marks: Marks) => void;
      fit: () => void;
      /** Before the web view goes away: ends the edit in progress and waits until it is sent. */
      leave: () => Promise<void>;
    };
    webkit?: {
      messageHandlers?: {
        designCanvas?: {
          postMessage: (m: { busy: boolean } | { ready: true } | MarkMessage) => void;
        };
      };
    };
  }
}

const send = (m: { busy: boolean } | { ready: true } | MarkMessage) =>
  window.webkit?.messageHandlers?.designCanvas?.postMessage(m);

/** Needs a component below the one that calls `provideEditor`. */
const Keyboard = defineComponent(() => {
  useEditorKeyboard();
  return () => null;
});

export const App = defineComponent({
  props: { path: { type: String, required: true }, frame: { type: String, default: null } },
  setup(props) {
    const graph = new SceneGraph();
    const editor = createEditor({
      graph,
      state: shallowReactive(createDefaultEditorState(graph.getPages()[0]!.id)),
    });
    provideEditor(editor);
    editor.setViewportChrome(COVERED);
    const { state } = editor;
    const failed = ref("");
    const ready = ref(false);
    const shown = ref(false);
    let wanted = props.frame;
    const marks = useMarks(editor, send);
    /** The frame the app has open, which the minimap marks. */
    const open = shallowRef<string | null>(props.frame);
    const nav = useMinimap(editor, open);

    /** The web view starts at no size, and a camera fitted to that is far off: waits until the
     *  canvas has reported the size it fills. */
    async function sized() {
      for (;;) {
        await new Promise(requestAnimationFrame);
        const { width, height } = editor.getViewportSize();
        if (ready.value && width > 1 && width === innerWidth && height === innerHeight) return;
      }
    }

    async function show(frame: string, component?: string) {
      open.value = frame;
      const id = component || frame;
      if (!shown.value) return void (wanted = id);
      let page = editor.graph.getNode(id);
      while (page && page.type !== "CANVAS")
        page = page.parentId ? editor.graph.getNode(page.parentId) : undefined;
      const node = editor.graph.getNode(id);
      if (!node || !page) return editor.zoomToFit();
      if (state.currentPageId !== page.id) await editor.switchPage(page.id);
      if (component) editor.select([component]);
      const { x, y } = editor.graph.getAbsolutePosition(id);
      editor.zoomToBounds(x, y, x + node.width, y + node.height);
    }

    const live = joinRoom(editor, props.path, async () => {
      const saved = JSON.parse(sessionStorage.getItem(CAMERA_KEY) ?? "null") as Camera | null;
      const back = saved && editor.graph.getNode(saved.page) ? saved : null;
      await editor.switchPage(back?.page ?? editor.graph.getPages()[0]!.id);
      await sized();
      shown.value = true;
      if (back) {
        Object.assign(state, { zoom: back.zoom, panX: back.panX, panY: back.panY });
        editor.requestRender();
      } else if (wanted) void show(wanted);
      else editor.zoomToFit();
      send({ ready: true }); // the app sends the marks it has
    });

    const cursors = useCursors(editor, live.cursors);

    let cameraTimer: ReturnType<typeof setTimeout> | undefined;
    watch(
      () => [state.currentPageId, state.zoom, state.panX, state.panY],
      () => {
        if (!shown.value) return;
        clearTimeout(cameraTimer);
        cameraTimer = setTimeout(() => {
          const { currentPageId: page, zoom, panX, panY } = state;
          sessionStorage.setItem(CAMERA_KEY, JSON.stringify({ page, zoom, panX, panY }));
        }, 200);
      },
    );

    // Esc is the canvas's while it has something to let go of; otherwise it closes the doc.
    const busy = computed(
      () =>
        marks.commenting.value ||
        state.selectedIds.size > 0 ||
        state.editingTextId !== null ||
        state.enteredContainerId !== null ||
        state.nodeEditState !== null ||
        state.activeTool !== "SELECT",
    );
    watch(busy, (busy) => send({ busy }), {
      immediate: true,
      flush: "sync",
    });

    const touch = shallowRef<Touch | null>(null);
    let touchTimer: ReturnType<typeof setTimeout> | undefined;
    window.designCanvas = {
      show: (frame, component) => void show(frame, component),
      fit: () => editor.zoomToFit(),
      leave: () => live.leave(),
      marks: (m) => (marks.data.value = m),
      touch(t) {
        touch.value = t;
        clearTimeout(touchTimer);
        touchTimer = setTimeout(() => (touch.value = null), TOUCH_MS);
      },
    };
    const outlines = computed(() => {
      void state.sceneVersion;
      void state.renderVersion;
      return ((!live.cursors.value && touch.value?.ids) || [])
        .slice(0, MAX_OUTLINES)
        .flatMap((id) => {
          const n = editor.graph.getNode(id);
          if (!n) return [];
          const p = editor.graph.getAbsolutePosition(id);
          return {
            id,
            style: {
              left: `${p.x * state.zoom + state.panX}px`,
              top: `${p.y * state.zoom + state.panY}px`,
              width: `${n.width * state.zoom}px`,
              height: `${n.height * state.zoom}px`,
            },
          };
        });
    });

    onUnmounted(() => live.stop());

    return () => {
      const problem = failed.value || live.problem.value;
      return h("main", { class: { commenting: marks.commenting.value }, ...marks.handlers }, [
        h(Keyboard),
        h(
          CanvasRoot,
          {
            showRulers: false,
            onReady: () => (ready.value = true),
            onFailed: (e: unknown) => (failed.value = String(e)),
          },
          { default: () => h(CanvasSurface, { class: "canvas" }) },
        ),
        outlines.value.map((o, i) =>
          h(
            "div",
            { key: o.id, class: "outline", style: o.style },
            i ? [] : [h("b", touch.value?.who)],
          ),
        ),
        cursors(),
        marks.view(),
        nav(),
        live.lost.value &&
          h("div", { class: "lost", role: "alert" }, [
            h("span", `Some of your edits were not kept: ${live.lost.value}.`),
            h("button", { onClick: () => (live.lost.value = "") }, "Dismiss"),
          ]),
        h(
          "div",
          {
            class: "status",
            role: "status",
            "data-status": failed.value ? "failed" : live.status.value,
          },
          [
            failed.value ? "The canvas could not start" : STATUS_TEXT[live.status.value],
            problem && h("small", problem),
          ],
        ),
      ]);
    };
  },
});

const STATUS_TEXT = {
  opening: "Opening…",
  saved: "Saved",
  saving: "Saving…",
  offline: "Offline · view only until the sidecar is back",
  "not saved": "Not saved, trying again",
  unavailable: "This design cannot be opened",
} as const;
