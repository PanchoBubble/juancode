<script setup lang="ts">
import { useEditorKeyboard } from "@open-pencil/vue/editor/keyboard";
import { usePosition } from "@open-pencil/vue/controls/position";
useEditorKeyboard(); // needs a component below provideEditor
const p = usePosition();
const keys = ["x", "y", "width", "height", "rotation"] as const;
const fields = keys.map((k) => ({ k, v: p.panelProp(k) }));
const set = (k: (typeof keys)[number], prev: unknown, e: Event) => {
  const v = Number((e.target as HTMLInputElement).value);
  if (!Number.isFinite(v)) return;
  p.updateProp(k, v);
  p.commitProp(k, v, Number(prev));
};
</script>
<template>
  <div v-if="p.active.value" class="fields">
    <strong>{{ p.node.value?.name ?? `${p.nodes.value.length} layers` }}</strong>
    <label v-for="f in fields" :key="f.k"
      >{{ f.k
      }}<input
        :value="typeof f.v.value === 'number' ? f.v.value : 'mixed'"
        @change="set(f.k, f.v.value, $event)"
    /></label>
  </div>
  <p v-else class="hint">
    Click a layer. Drag to move, pull a handle to resize, double-click text to edit, ⌘Z to undo.
  </p>
</template>
