import { createApp } from "vue";
import { fontManager } from "@open-pencil/core/text";
import { App } from "./app.ts";
import "./style.css";

const query = new URLSearchParams(location.search);

/** Text must measure in the sidecar's fonts, or the canvas would lay it out differently from the
 *  agents; a web view cannot list the Mac's own. So nothing opens before the list is here. */
async function fontCatalog() {
  for (;;) {
    try {
      const r = await fetch("/api/designs/fonts");
      if (r.ok) return await r.json();
    } catch {
      // the sidecar is restarting
    }
    await new Promise((r) => setTimeout(r, 1000));
  }
}

fontManager.setHostFontCatalog(await fontCatalog());
fontManager.setHostFontLoader(async (family, style) => {
  const r = await fetch(`/api/designs/font?${new URLSearchParams({ family, style })}`);
  return r.ok ? r.arrayBuffer() : null;
});
createApp(App, { path: query.get("path") ?? "", frame: query.get("frame") }).mount("#app");
