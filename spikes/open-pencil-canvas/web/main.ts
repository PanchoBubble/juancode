import { createApp } from "vue";
import { fontManager } from "@open-pencil/core/text";
import App from "./App.vue";
import "./style.css";

const doc = await (await fetch("/api/doc")).json();
// Text draws and measures in the sidecar's fonts: a web view cannot list the Mac's own.
fontManager.setHostFontCatalog(doc.fonts);
fontManager.setHostFontLoader(async (family, style) => {
  const r = await fetch(`/api/font?${new URLSearchParams({ family, style })}`);
  return r.ok ? r.arrayBuffer() : null;
});
createApp(App, { path: doc.path }).mount("#app");
