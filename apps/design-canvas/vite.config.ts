import { fileURLToPath } from "node:url";
import { openPencil } from "@open-pencil/core/node/vite";
import { defineConfig } from "vite"; // Vite 8: with 7 the build fails on core's Node-only imports

export default defineConfig({
  base: "./", // the sidecar serves it at /designs/canvas/
  plugins: [openPencil()],
  resolve: {
    alias: [
      {
        find: /^node:process$/,
        replacement: fileURLToPath(new URL("src/node-process.ts", import.meta.url)),
      },
    ],
  },
  worker: { format: "es" },
  // No inlined assets: the sidecar's CSP allows `self`, not data: scripts or workers.
  build: { emptyOutDir: true, target: "safari17", assetsInlineLimit: 0 },
});
