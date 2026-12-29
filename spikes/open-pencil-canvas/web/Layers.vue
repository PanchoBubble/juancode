<script setup lang="ts">
import { TreeItem, TreeVirtualizer } from "reka-ui";
import { LayerTreeItem, LayerTreeRoot } from "@open-pencil/vue/primitives/LayerTree";
</script>
<template>
  <LayerTreeRoot v-slot="scope" :indent-per-level="12">
    <div class="tree">
      <TreeVirtualizer v-slot="{ item }" :estimate-size="24" :text-content="(n: any) => n.name">
        <TreeItem
          v-slot="{ isExpanded }"
          v-bind="item.bind"
          as-child
          @select="
            (e: any) => scope.actions.select(item.value.id, !!e.detail.originalEvent?.shiftKey)
          "
        >
          <LayerTreeItem
            v-slot="{ node, isSelected, padLeft }"
            :node="item.value as any"
            :level="item.level"
            :has-children="item.hasChildren"
          >
            <div class="row" :class="{ on: isSelected }" :style="{ paddingLeft: padLeft }">
              <i>{{ item.hasChildren ? (isExpanded ? "▾" : "▸") : "" }}</i
              >{{ node.name }}
            </div>
          </LayerTreeItem>
        </TreeItem>
      </TreeVirtualizer>
    </div>
  </LayerTreeRoot>
</template>
