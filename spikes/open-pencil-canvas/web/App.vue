<script setup lang="ts">
import { computed, onUnmounted, reactive, ref, shallowReactive } from "vue";
import { createDefaultEditorState, createEditor } from "@open-pencil/core";
import { SceneGraph } from "@open-pencil/scene-graph";
import { provideEditor } from "@open-pencil/vue";
import { CanvasRoot, CanvasSurface } from "@open-pencil/vue/canvas";
import { joinSidecar } from "./room.ts";
import Layers from "./Layers.vue";
import Inspector from "./Inspector.vue";

const { path } = defineProps<{ path: string }>();
const graph = new SceneGraph();
const editor = createEditor({
  graph,
  state: shallowReactive(createDefaultEditorState(graph.getPages()[0]!.id)),
});
provideEditor(editor);
const marks: Record<string, number> = reactive({});
const fit = async () => {
  marks.document = performance.now();
  await editor.switchPage(editor.graph.getPages()[0]!.id);
  requestAnimationFrame(() => {
    editor.zoomToFit();
    requestAnimationFrame(() => (marks.shown = performance.now()));
  });
};
const live = joinSidecar(editor, fit);
const status = live.status;

// Agent presence comes from the design events the native panel already listens to.
type Touch = { ids: string[]; summary: string; until: number };
const touch = ref<Touch | null>(null);
const log = ref<string[]>([]);
const now = ref(Date.now());
const tick = setInterval(() => (now.value = Date.now()), 500);
const events = new EventSource("/api/designs/events");
events.addEventListener("design", (e) => {
  const d = JSON.parse((e as MessageEvent).data);
  if (d.path !== path || d.kind === "activity") return;
  log.value = [`${d.sessionId ?? "You"}: ${d.summary ?? d.kind}`, ...log.value].slice(0, 30);
  if (d.tool !== "canvas")
    touch.value = {
      ids: d.nodes.map((n: { id: string }) => n.id).slice(0, 12),
      summary: `${d.sessionId ?? "Agent"} · ${d.tool}`,
      until: Date.now() + 3000,
    };
});
const outlines = computed(() => {
  const s = editor.state;
  void s.sceneVersion;
  void s.renderVersion;
  if (!touch.value || touch.value.until < now.value) return [];
  return touch.value.ids.flatMap((id) => {
    const n = editor.graph.getNode(id);
    if (!n) return [];
    const p = editor.graph.getAbsolutePosition(id);
    return [
      {
        id,
        left: `${p.x * s.zoom + s.panX}px`,
        top: `${p.y * s.zoom + s.panY}px`,
        width: `${n.width * s.zoom}px`,
        height: `${n.height * s.zoom}px`,
      },
    ];
  });
});
const failed = ref("");
const onReady = () => void (marks.canvas = performance.now());
onUnmounted(() => (clearInterval(tick), events.close(), live.stop()));
Object.assign(window, { spike: { editor, live, marks, status } });
</script>

<template>
  <main>
    <aside>
      <header>Layers</header>
      <Layers />
    </aside>
    <section>
      <CanvasRoot :show-rulers="false" @ready="onReady" @failed="(e) => (failed = String(e))">
        <CanvasSurface class="canvas" />
      </CanvasRoot>
      <div v-for="(o, i) in outlines" :key="o.id" class="outline" :style="o">
        <b v-if="!i">{{ touch?.summary }}</b>
      </div>
      <div class="status" :data-status="status">{{ failed || status }}</div>
    </section>
    <aside>
      <header>Selection</header>
      <Inspector />
      <header>Activity</header>
      <ul>
        <li v-for="(l, i) in log" :key="i">{{ l }}</li>
      </ul>
    </aside>
  </main>
</template>
