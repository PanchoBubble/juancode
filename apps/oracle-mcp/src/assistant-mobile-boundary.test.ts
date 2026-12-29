import { readFileSync } from "node:fs";
import { request as httpRequest, type Server } from "node:http";
import express, { type Request, type Response } from "express";
import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { StreamableHTTPServerTransport } from "@modelcontextprotocol/sdk/server/streamableHttp.js";
import ts from "typescript";
import { afterEach, expect, it, vi } from "vitest";
import {
  mobileAssistantCredentialBoundary,
  registerMobileAssistantRoutes,
} from "./assistant-mobile.ts";
import { registerAssistantRoutes } from "./assistant-routes.ts";
import { AssistantService } from "./assistant-service.ts";
import { AssistantStore } from "./assistant-store.ts";
import { originGuard, remoteAuth } from "./remote-auth.ts";
import { TrustGate } from "./assistant-gate.ts";

const owner = "synthetic-owner-only";
const cleanup: (() => Promise<void>)[] = [];
afterEach(async () => {
  for (const close of cleanup.splice(0).reverse()) await close();
});

async function host() {
  // Never import index.ts: it starts live services. Execute only its exact MCP handler.
  const source = readFileSync(new URL("./index.ts", import.meta.url), "utf8");
  const registrations = [
    "app.use(originGuard)",
    "app.use(mobileAssistantCredentialBoundary)",
    "registerGithubWebhook(app)",
    "registerMobileAssistantRoutes(app, assistantService, pairingToken",
    "app.use(remoteAuth(pairingToken))",
    "registerAssistantRoutes(app, assistantService, pairingToken",
    "app.use(express.json())",
    'app.post("/mcp",',
  ].map((text) => source.indexOf(text));
  expect(registrations.every((offset) => offset >= 0)).toBe(true);
  expect(registrations).toEqual([...registrations].sort((a, b) => a - b));
  const start = registrations.at(-1)!;
  const exactHandler = source.slice(start, source.indexOf("\n});", start) + 4);
  const store = new AssistantStore(":memory:");
  const gate = new TrustGate(":memory:", () => ({ deny: [], ask: [], allow: [], connectors: {} }));
  cleanup.push(async () => gate.close());
  const generate = vi.fn(async () => {
    throw new Error("Synthetic boundary: generation forbidden");
  });
  const service = new AssistantService(store, { generate });
  const noop = vi.fn(async () => ({ content: [{ type: "text" as const, text: "synthetic" }] }));
  const buildServer = vi.fn(() => {
    const server = new McpServer({ name: "synthetic-boundary", version: "1" });
    server.registerTool("synthetic_noop", { inputSchema: {} }, noop);
    return server;
  });
  const app = express();
  app.use(originGuard);
  app.use(mobileAssistantCredentialBoundary);
  // Synthetic sentinel in the real webhook's position; no webhook services or effects.
  const webhook = vi.fn((_req: Request, res: Response) => res.json({ synthetic: true }));
  app.all("/api/github-webhook", webhook);
  registerMobileAssistantRoutes(app, service, owner, () => gate);
  app.use(remoteAuth(owner));
  registerAssistantRoutes(app, service, owner);
  app.use(express.json());
  new Function(
    "app",
    "buildServer",
    "StreamableHTTPServerTransport",
    ts.transpileModule(exactHandler, { compilerOptions: { target: ts.ScriptTarget.ES2022 } })
      .outputText,
  )(app, buildServer, StreamableHTTPServerTransport);
  const generic = vi.fn((_req: Request, res: Response) => res.json({ synthetic: true }));
  app.use(generic);
  const server: Server = app.listen(0, "127.0.0.1");
  await new Promise<void>((resolve) => server.once("listening", resolve));
  cleanup.push(async () => {
    server.closeAllConnections();
    await new Promise<void>((resolve) => server.close(() => resolve()));
    await service.stop();
    store.close();
    expect(generate).not.toHaveBeenCalled();
  });
  // Raw HTTP preserves duplicate Authorization fields that fetch would join or replace.
  const request = (path: string, headers: string[] = [], body?: unknown) =>
    new Promise<{ status: number; text: string }>((resolve, reject) => {
      const req = httpRequest(
        {
          host: "127.0.0.1",
          agent: false,
          port: (server.address() as { port: number }).port,
          path,
          method: body === undefined ? "GET" : "POST",
          headers: [
            "Host",
            "127.0.0.1",
            "Content-Type",
            "application/json",
            "Accept",
            "application/json, text/event-stream",
            "Connection",
            "close",
            ...(body === undefined
              ? []
              : ["Content-Length", String(Buffer.byteLength(JSON.stringify(body)))]),
            ...headers,
          ],
        },
        (res) => {
          let text = "";
          res.setEncoding("utf8");
          res.on("data", (chunk: string) => {
            text += chunk;
          });
          res.on("end", () => resolve({ status: res.statusCode!, text }));
          res.on("error", reject);
        },
      );
      req.on("error", reject);
      req.end(body === undefined ? undefined : JSON.stringify(body));
    });
  const ownerHeaders = ["Authorization", `Bearer ${owner}`, "X-Juancode-Assistant", "1"];
  const granted = await request("/api/assistant/mobile-devices/grant", ownerHeaders, {
    deviceId: "synthetic-phone",
    consent: "mobile-assistant-v1",
  });
  expect(granted.status).toBe(200);
  const grant = JSON.parse(granted.text) as { token: string; macId: string };
  return { request, grant, ownerHeaders, buildServer, noop, generic, webhook };
}

const rpc = {
  jsonrpc: "2.0",
  id: 1,
  method: "tools/call",
  params: { name: "synthetic_noop", arguments: {} },
};
const proxies = [
  [],
  ["X-Forwarded-For", "198.51.100.77"],
  ["X-Forwarded-For", "198.51.100.77", "CF-Access-Jwt-Assertion", "synthetic-access"],
];

it("blocks scoped credentials before MCP, every generic API and the webhook, regardless of presentation", async () => {
  const h = await host();
  const token = h.grant.token;
  const presentations = [
    ...["Bearer ", "bearer ", "BEARER ", "bEaReR  ", "Bearer\t", "Bearer \t "].map((scheme) => ({
      query: "",
      headers: ["Authorization", scheme + token],
    })),
    { query: "", headers: ["Authorization", token] },
    { query: "", headers: ["Authorization", `Basic ${token}`] },
    {
      query: "",
      headers: ["Authorization", `Bearer ${owner}`, "authorization", `bearer ${token}`],
    },
    {
      query: "",
      headers: ["Authorization", `Bearer ${token}`, "AUTHORIZATION", `Bearer ${owner}`],
    },
    { query: "", headers: ["Authorization", `Bearer ${owner}, bearer ${token}`] },
    { query: "", headers: ["Authorization", `Bearer ${token}, Bearer ${owner}`] },
    { query: `?token=${token}`, headers: [] },
    { query: `?token=${token}`, headers: ["Authorization", `Bearer ${owner}`] },
    { query: `?token=${owner}&token=${token}`, headers: [] },
    { query: `?token=${token}&token=${owner}`, headers: [] },
    { query: `?token%5B%5D=${token}`, headers: [] },
    { query: `?token%5Bcredential%5D=${token}`, headers: [] },
    { query: `?%74oken=${encodeURIComponent(token)}`, headers: [] },
    { query: `?${"ignored=x&".repeat(1001)}token=${token}`, headers: [] },
  ];
  for (const proxy of proxies) {
    for (const { query, headers } of presentations) {
      for (const path of [
        "/mcp",
        "/api/dispatch",
        "/api/sessions",
        "/api/assistant/snapshot",
        "/api/assistant/mobile-devices/grant",
        "/api/github-webhook",
        "/healthz",
      ]) {
        const response = await h.request(path + query, [...headers, ...proxy], rpc);
        expect(response.status, `${path} ${JSON.stringify({ query, headers, proxy })}`).toBe(403);
      }
    }
  }
  expect(h.buildServer).not.toHaveBeenCalled();
  expect(h.noop).not.toHaveBeenCalled();
  expect(h.generic).not.toHaveBeenCalled();
  expect(h.webhook).not.toHaveBeenCalled();
});

it("accepts unambiguous mobile bearer variants and rejects ambiguous mobile presentations", async () => {
  const h = await host();
  const path = `/api/mobile-assistant/v1/macs/${h.grant.macId}/approvals`;
  const token = h.grant.token;
  for (const scheme of ["Bearer ", "bearer ", "BEARER ", "Bearer  ", "Bearer\t"]) {
    expect((await h.request(path, ["Authorization", scheme + token])).status).toBe(200);
  }
  for (const headers of [
    ["Authorization", `Bearer ${token}`, "authorization", `Bearer ${token}`],
    ["Authorization", `Bearer ${token}`, "authorization", `Bearer ${owner}`],
    ["Authorization", `Bearer ${owner}`, "authorization", `Bearer ${token}`],
    ["Authorization", `Bearer ${token}, Bearer ${token}`],
  ])
    expect((await h.request(path, headers)).status).toBe(401);
  for (const query of [
    `?token=${token}`,
    `?token=${owner}`,
    `?token[]=${token}`,
    `?token=${token}&token=${token}`,
  ]) {
    expect((await h.request(path + query, ["Authorization", `Bearer ${token}`])).status).toBe(401);
    expect((await h.request(path + query)).status).toBe(401);
  }
});

it("preserves ordinary loopback, tunnel and remote pairing and strict owner auth; rejects ambiguity before exceptions", async () => {
  const h = await host();
  for (const [query, headers] of [
    ["", []],
    [`?token=${owner}`, proxies[2]!],
    ...["Bearer ", "bearer ", "BEARER  ", "Bearer\t"].map((scheme) => [
      "",
      ["Authorization", scheme + owner, ...proxies[1]!],
    ]),
    [`?token=${owner}`, proxies[1]!],
  ] as [string, string[]][]) {
    const response = await h.request("/mcp" + query, headers, rpc);
    expect(response.status, response.text).toBe(200);
  }
  expect(h.noop).toHaveBeenCalledTimes(7);
  expect((await h.request("/mcp", proxies[1], rpc)).status).toBe(401);
  expect((await h.request("/mcp", proxies[2], rpc)).status).toBe(401);
  expect((await h.request("/api/assistant/snapshot", h.ownerHeaders)).status).toBe(200);
  expect(
    (await h.request("/api/assistant/snapshot", [...h.ownerHeaders, ...proxies[2]!])).status,
  ).toBe(403);
  for (const proxy of proxies) {
    for (const [query, headers] of [
      ["", ["Authorization", `Bearer ${owner}`, "Authorization", `Bearer ${owner}`]],
      ["", ["Authorization", `Bearer ${owner}, Bearer ${owner}`]],
      [`?token=${owner}`, ["Authorization", `Bearer ${owner}`]],
      [`?token=${owner}&token=${owner}`, []],
      [`?token[]=${owner}`, []],
    ] as [string, string[]][]) {
      expect((await h.request("/mcp" + query, [...headers, ...proxy], rpc)).status).toBe(401);
    }
  }
  expect(h.noop).toHaveBeenCalledTimes(7);
});
