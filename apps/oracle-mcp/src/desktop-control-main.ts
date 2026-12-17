// Separate opt-in stdio entry point: no live sidecar, relay, settings or env loader.
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import { createDesktopServer } from "./desktop-control-tools.ts";

const server = createDesktopServer();
for (const signal of ["SIGINT", "SIGTERM"] as const) {
  process.once(signal, () => {
    void server.close();
  });
}
try {
  await server.connect(new StdioServerTransport());
} catch {
  // Never log exceptions, arguments, labels or screenshots. stdout is MCP only.
  process.stderr.write("Desktop MCP unavailable\n");
  await server.close();
  process.exitCode = 1;
}
