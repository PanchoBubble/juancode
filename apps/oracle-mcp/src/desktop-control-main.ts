// Separate opt-in stdio entry point: no live sidecar, relay, settings or env loader.
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import { DesktopClient } from "./desktop-control-client.ts";
import { createDesktopServer } from "./desktop-control-tools.ts";

const args = process.argv.slice(2);
if (args.length !== 0 && (args.length !== 2 || args[0] !== "--socket" || !args[1])) {
  process.stderr.write("Usage: desktop-control-main.ts [--socket /absolute/path/native.sock]\n");
  process.exit(1);
}
// Alternate endpoints retain all filesystem checks and native peer authentication.
const server = createDesktopServer(new DesktopClient(args[1]));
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
