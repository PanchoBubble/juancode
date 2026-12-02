// Run after compiling AssistantMobileCheck.swift; only synthetic loopback and in-memory SQLite.
import { createRequire } from "node:module";
import { spawn } from "node:child_process";
import assert from "node:assert/strict";
import { AssistantStore } from "../../oracle-mcp/src/assistant-store.ts";
import { AssistantService } from "../../oracle-mcp/src/assistant-service.ts";
import {
  mobileAssistantCredentialBoundary,
  registerMobileAssistantRoutes,
} from "../../oracle-mcp/src/assistant-mobile.ts";
const require = createRequire(new URL("../../oracle-mcp/package.json", import.meta.url));
assert(process.argv[2], "Pass the compiled AssistantMobileCheck executable");
const store = new AssistantStore(":memory:");
const service = new AssistantService(store, {
  generate: async () => {
    throw new Error("Generation forbidden");
  },
});
store.putItem({
  version: 1,
  id: "synthetic-item",
  assistantId: "owner",
  kind: "reminder",
  state: "proposed",
  dueAt: null,
  sourceRefs: [],
  whyNow: "PRIVATE synthetic evidence omitted from mobile",
});
const app = require("express")() as Parameters<typeof registerMobileAssistantRoutes>[0];
let redirectCount = 0;
app.use((req, res, next) => {
  if (req.headers.authorization === "Bearer synthetic-redirect") {
    redirectCount++;
    res.redirect(307, "/forbidden-redirect-target");
  } else next();
});
app.use(mobileAssistantCredentialBoundary);
registerMobileAssistantRoutes(app, service, "synthetic-owner-token");
app.use((_req, res) => {
  res.status(500).end();
  assert.fail("Unexpected owner/dispatch route");
});
const server = app.listen(0, "127.0.0.1");
await new Promise<void>((resolve) => server.once("listening", resolve));
try {
  const base = `http://127.0.0.1:${(server.address() as { port: number }).port}`;
  const response = await fetch(`${base}/api/assistant/mobile-devices/grant`, {
    method: "POST",
    headers: {
      Authorization: "Bearer synthetic-owner-token",
      "X-Juancode-Assistant": "1",
      "Content-Type": "application/json",
    },
    body: JSON.stringify({ deviceId: "synthetic-phone", consent: "mobile-assistant-v1" }),
  });
  assert.equal(response.status, 200);
  const grant = (await response.json()) as { macId: string; token: string };
  const child = spawn(process.argv[2], [base, grant.macId, grant.token], { stdio: "inherit" });
  // Bounded child; tear it down even if its checks hang.
  const timeout = setTimeout(() => child.kill("SIGKILL"), 30_000);
  try {
    const code = await new Promise<number | null>((resolve, reject) => {
      child.once("exit", resolve);
      child.once("error", reject);
    });
    assert.equal(code, 0);
  } finally {
    clearTimeout(timeout);
    if (child.exitCode === null) child.kill("SIGKILL");
  }
  assert.equal(store.getItem("synthetic-item")?.state, "completed");
  assert.equal(redirectCount, 1, "Phone must never follow the redirect");
} finally {
  server.closeAllConnections();
  await new Promise<void>((resolve) => server.close(() => resolve()));
  await service.stop();
  store.close();
}
