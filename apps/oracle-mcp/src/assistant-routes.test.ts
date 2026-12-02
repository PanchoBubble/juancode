import express from "express";
import { afterEach, describe, expect, it } from "vitest";
import type { Server } from "node:http";
import { AssistantStore } from "./assistant-store.ts";
import { AssistantService } from "./assistant-service.ts";
import { assistantOwnerRequest, registerAssistantRoutes } from "./assistant-routes.ts";

const servers: Server[] = [];
const stores: AssistantStore[] = [];
const services: AssistantService[] = [];
afterEach(async () => {
  for (const server of servers.splice(0))
    await new Promise<void>((resolve) => {
      server.closeAllConnections();
      server.close(() => resolve());
    });
  for (const s of services.splice(0)) await s.stop();
  for (const store of stores.splice(0)) store.close();
});
const headers = {
  Authorization: "Bearer synthetic-owner-token",
  "X-Juancode-Assistant": "1",
  "Content-Type": "application/json",
};
async function server() {
  const store = new AssistantStore(":memory:");
  stores.push(store);
  const service = new AssistantService(store, {
    generate: async () => {
      throw new Error("No live model allowed in route tests");
    },
  });
  services.push(service);
  const app = express();
  registerAssistantRoutes(app, service, "synthetic-owner-token");
  const listener = app.listen(0, "127.0.0.1");
  servers.push(listener);
  await new Promise<void>((resolve) => listener.once("listening", resolve));
  const address = listener.address() as { port: number };
  return { url: `http://127.0.0.1:${address.port}/api/assistant`, service };
}

describe("scoped assistant HTTP boundary", () => {
  it("requires authenticated local native owner, rejects proxy/browser/remote requests even with shared token", () => {
    const request = (address: string, extra: Record<string, string | undefined> = {}) => ({
      socket: { remoteAddress: address },
      headers: { authorization: headers.Authorization, "x-juancode-assistant": "1", ...extra },
    });
    expect(assistantOwnerRequest(request("127.0.0.1"), "synthetic-owner-token")).toBe(true);
    expect(assistantOwnerRequest(request("::1"), "synthetic-owner-token")).toBe(true);
    for (const address of ["198.51.100.1", "", "10.0.0.2"])
      expect(assistantOwnerRequest(request(address), "synthetic-owner-token")).toBe(false);
    for (const extra of [
      { origin: "http://127.0.0.1:4281" },
      { origin: "https://evil.test" },
      { "x-forwarded-for": "127.0.0.1" },
      { forwarded: "for=127.0.0.1" },
      { "cf-access-jwt-assertion": "access-is-not-owner" },
      { "tailscale-user-login": "owner" },
    ])
      expect(assistantOwnerRequest(request("127.0.0.1", extra), "synthetic-owner-token")).toBe(
        false,
      );
  });

  it("rejects unauthenticated and malformed requests without mutation, returns durable owner state with no-store", async () => {
    const { url, service } = await server();
    const action = {
      version: 1,
      key: "consent",
      type: "source",
      sourceKind: "chat",
      accountId: "owner",
      enabled: true,
      disclosure: "analysis-v1",
    };
    for (const bad of [
      { "Content-Type": "application/json" },
      { ...headers, Authorization: "Bearer wrong" },
      { ...headers, Origin: "https://example.test" },
      { ...headers, "X-Forwarded-For": "127.0.0.1" },
    ]) {
      const response = await fetch(`${url}/mutate`, {
        method: "POST",
        headers: bad,
        body: JSON.stringify(action),
      });
      expect(response.status).toBe(403);
    }
    expect(service.snapshot().coverage.find((c) => c.sourceKind === "chat")?.status).toBe(
      "disabled",
    );
    for (const body of [
      { ...action, send: true },
      { ...action, disclosure: undefined },
      {
        version: 1,
        key: "empty",
        type: "message",
        conversationId: service.conversationId,
        text: " ",
      },
      { ...action, sourceKind: "shell" },
    ]) {
      const response = await fetch(`${url}/mutate`, {
        method: "POST",
        headers,
        body: JSON.stringify(body),
      });
      expect([400, 409]).toContain(response.status);
    }
    expect(service.snapshot().messages).toEqual([]);
    const response = await fetch(`${url}/mutate`, {
      method: "POST",
      headers,
      body: JSON.stringify(action),
    });
    expect(response.status).toBe(200);
    expect(response.headers.get("cache-control")).toBe("no-store");
    const first = (await response.json()) as { conversationId: string };
    const replay = await fetch(`${url}/mutate`, {
      method: "POST",
      headers,
      body: JSON.stringify(action),
    });
    expect(((await replay.json()) as { conversationId: string }).conversationId).toBe(
      first.conversationId,
    );
    const snapshot = await fetch(`${url}/snapshot`, { headers });
    expect(((await snapshot.json()) as { sources: unknown[] }).sources).toEqual([]);
    expect((await fetch(`${url}/snapshot`)).status).toBe(403);
  });

  it("rejects foreign owner targets and dispatch/send fields without creating conversation or executing", async () => {
    const { url, service } = await server();
    for (const action of [
      { type: "message", conversationId: "someone-else", text: "synthetic" },
      { type: "forget", memoryId: "foreign" },
      { type: "item", itemId: "foreign", action: "done" },
      { type: "dispatch", itemId: "foreign", confirmed: true },
      {
        type: "source",
        sourceKind: "gmail",
        accountId: "unconfigured",
        enabled: true,
        disclosure: "analysis-v1",
      },
    ]) {
      const response = await fetch(`${url}/mutate`, {
        method: "POST",
        headers,
        body: JSON.stringify({ version: 1, key: "foreign", ...action }),
      });
      expect([400, 409]).toContain(response.status);
    }
    expect(service.store.conversations("owner")).toEqual([service.conversationId]);
    expect(service.snapshot().messages).toEqual([]);
    expect(service.store.actions("owner")).toEqual([]);
  });
});
