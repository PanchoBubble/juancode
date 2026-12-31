import react from "@vitejs/plugin-react";
import { defineConfig } from "vite";

export default defineConfig({
  base: "./", // the sidecar serves it at /architecture/canvas/
  plugins: [react()],
  // No inlined assets: the sidecar's CSP allows `self`, not data: scripts.
  build: { emptyOutDir: true, target: "safari17", assetsInlineLimit: 0 },
});
