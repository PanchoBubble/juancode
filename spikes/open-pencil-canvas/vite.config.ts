import { resolve } from "node:path";
import vue from "@vitejs/plugin-vue";
import { defineConfig } from "vite"; // Vite 8: with 7 the build fails on core's Node-only imports
import { openPencil } from "@open-pencil/core/node/vite";

export default defineConfig({
  root: "web",
  plugins: [vue(), openPencil()],
  resolve: {
    alias: [
      { find: /^node:process$/, replacement: resolve(import.meta.dirname, "web/node-process.ts") },
    ],
  },
  worker: { format: "es" },
  build: { outDir: "../dist", emptyOutDir: true, target: "safari17", assetsInlineLimit: 0 },
});
