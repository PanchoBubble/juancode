// Deliberately no load-env, Oracle index, settings, source registry or Telegram imports.
import { createNodApp } from "./nod-mcp.ts";

try {
  const { app, port } = await createNodApp(process.env);
  const server = app.listen(port, "127.0.0.1", () => {
    console.log(`nod-readonly listening on http://127.0.0.1:${port}/mcp`);
  });
  server.on("error", () => {
    console.error("Nod pilot could not bind its loopback port");
    process.exitCode = 1;
  });
  for (const signal of ["SIGINT", "SIGTERM"] as const) {
    process.once(signal, () => {
      server.closeAllConnections();
      server.close();
    });
  }
} catch {
  console.error(
    "Nod pilot refused startup: check explicit token/port and canonical embedded Beads binding",
  );
  process.exitCode = 1;
}
