import express from "express";
import { afterEach, describe, expect, it, vi } from "vitest";
import type { Server } from "node:http";
import { mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { AssistantStore } from "./assistant-store.ts";
import { AssistantService } from "./assistant-service.ts";
import { QUIET_HOURS_KEY } from "./assistant-notifications.ts";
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
  return { url: `http://127.0.0.1:${address.port}/api/assistant`, service, store };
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

  it("imports a private source grant only through the owner route and leaves analysis disabled", async () => {
    const dir = mkdtempSync(join(tmpdir(), "assistant-connect-test-"));
    vi.stubEnv("JUANCODE_ORACLE_DIR", dir);
    try {
      const { url, service } = await server();
      const path = join(dir, "grant.json");
      const saved = join(dir, "assistant-connections.json");
      const grant = {
        workspaceId: "T123",
        ownerUserId: "U123",
        credentialBindingId: "test",
        channels: [{ id: "C123", kind: "public" }],
        from: "2026-12-01T00:00:00Z",
        to: "2026-12-03T00:00:00Z",
        expiresAt: "2026-12-31T00:00:00Z",
        scopes: ["channels:history"],
        accessToken: "test-only",
      };
      writeFileSync(path, JSON.stringify(grant), { mode: 0o600 });
      const post = (requestHeaders: Record<string, string>, payload: object) =>
        fetch(`${url}/connections`, {
          method: "POST",
          headers: requestHeaders,
          body: JSON.stringify(payload),
        });
      const payload = { kind: "slack", path };
      expect((await post({ "Content-Type": "application/json" }, payload)).status).toBe(403);
      expect((await post({ ...headers, Origin: "http://127.0.0.1" }, payload)).status).toBe(403);
      expect((await post(headers, { ...payload, accessToken: "unexpected" })).status).toBe(400);
      expect(() => statSync(saved)).toThrow(/ENOENT/);

      const response = await post(headers, payload);
      expect(response.status).toBe(200);
      expect(response.headers.get("cache-control")).toBe("no-store");
      expect(await response.json()).toEqual({ saved: true });
      expect(JSON.parse(readFileSync(saved, "utf8"))).toEqual({ version: 1, slack: grant });
      expect(statSync(saved).mode & 0o777).toBe(0o600);
      expect(service.snapshot().coverage.find((c) => c.sourceKind === "slack")?.status).toBe(
        "unavailable",
      );
    } finally {
      vi.unstubAllEnvs();
      rmSync(dir, { recursive: true, force: true });
    }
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
    const memories = await fetch(`${url}/memories`, { headers });
    expect(await memories.json()).toEqual({ version: 1, memories: [], sources: [] });
    expect((await fetch(`${url}/memories`)).status).toBe(403);
  });

  it("answers an unchanged snapshot with 304 and serves fresh content after any write", async () => {
    const { url, store } = await server();
    const first = await fetch(`${url}/snapshot`, { headers });
    const etag = first.headers.get("etag")!;
    expect(etag).toBeTruthy();
    const again = await fetch(`${url}/snapshot`, {
      headers: { ...headers, "If-None-Match": etag },
    });
    expect(again.status).toBe(304);
    expect(await again.text()).toBe("");
    store.putServiceState(QUIET_HOURS_KEY, { start: "22:00", end: "07:00", timezone: "UTC" });
    const changed = await fetch(`${url}/snapshot`, {
      headers: { ...headers, "If-None-Match": etag },
    });
    expect(changed.status).toBe(200);
    expect(changed.headers.get("etag")).not.toBe(etag);
    expect(((await changed.json()) as { quietHours: unknown }).quietHours).toEqual({
      start: "22:00",
      end: "07:00",
      timezone: "UTC",
    });
  });

  it("does not answer 304 after another connection commits to the same database", async () => {
    const dir = mkdtempSync(join(tmpdir(), "assistant-etag-test-"));
    try {
      const store = new AssistantStore(join(dir, "assistant.sqlite"));
      stores.push(store);
      const service = new AssistantService(store);
      services.push(service);
      const app = express();
      registerAssistantRoutes(app, service, "synthetic-owner-token");
      const listener = app.listen(0, "127.0.0.1");
      servers.push(listener);
      await new Promise<void>((resolve) => listener.once("listening", resolve));
      const url = `http://127.0.0.1:${(listener.address() as { port: number }).port}/api/assistant`;
      const etag = (await fetch(`${url}/snapshot`, { headers })).headers.get("etag")!;
      const other = new AssistantStore(join(dir, "assistant.sqlite"));
      other.putServiceState(QUIET_HOURS_KEY, { start: "21:00", end: "06:00", timezone: "UTC" });
      other.close();
      const next = await fetch(`${url}/snapshot`, {
        headers: { ...headers, "If-None-Match": etag },
      });
      expect(next.status).toBe(200);
      expect(((await next.json()) as { quietHours: unknown }).quietHours).toEqual({
        start: "21:00",
        end: "06:00",
        timezone: "UTC",
      });
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  it("refuses the deleted chat from an older app at once, without storing it", async () => {
    const { url, service } = await server();
    const base = { version: 1, key: "old-app", conversationId: service.conversationId };
    for (const action of [
      { ...base, type: "message", text: "synthetic" },
      { ...base, type: "reconcile", turnId: "synthetic" },
    ]) {
      const response = await fetch(`${url}/mutate`, {
        method: "POST",
        headers,
        body: JSON.stringify(action),
        signal: AbortSignal.timeout(2_000),
      });
      expect(response.status).toBe(400);
      expect(await response.json()).toHaveProperty("error");
    }
    expect(service.snapshot().messages).toEqual([]);
  });

  it("rejects foreign owner targets and dispatch/send fields without creating conversation or executing", async () => {
    const { url, service } = await server();
    for (const action of [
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

it("round-trips private reminder receipts and stale actions through owner-only HTTP", async () => {
  const { url, service, store } = await server();
  const dueAt = new Date(Date.now() - 60_000).toISOString();
  store.putItem({
    version: 1,
    id: "http-synthetic-reminder",
    assistantId: "owner",
    kind: "reminder",
    state: "proposed",
    sourceRefs: [],
    whyNow: "Private synthetic excerpt",
    dueAt,
  });
  service.scheduler.configure({
    version: 1,
    id: "http-synthetic-schedule",
    assistantId: "owner",
    kind: "reminder",
    itemId: "http-synthetic-reminder",
    dueAt,
    timezone: "UTC",
    expression: "once",
    enabled: true,
  });
  await service.scheduler.tick();
  const snapshot = (await (await fetch(`${url}/snapshot`, { headers })).json()) as {
    notifications: { id: string; itemId: string }[];
  };
  const receipt = snapshot.notifications[0]!;
  expect(receipt.itemId).toBe("http-synthetic-reminder");
  expect(JSON.stringify(receipt)).not.toContain("excerpt");
  const action = (verb: string, key: string) => ({
    version: 1,
    key,
    type: "notification",
    notificationId: receipt.id,
    action: verb,
  });
  expect(
    (
      await fetch(`${url}/mutate`, {
        method: "POST",
        headers: { ...headers, Origin: "https://untrusted.test" },
        body: JSON.stringify(action("done", "untrusted")),
      })
    ).status,
  ).toBe(403);
  expect(store.getItem(receipt.itemId)?.state).toBe("proposed");
  for (const verb of ["submitted", "open", "done"]) {
    const body = JSON.stringify(action(verb, `http-${verb}`));
    for (let retry = 0; retry < 2; retry++) {
      const response = await fetch(`${url}/mutate`, { method: "POST", headers, body });
      expect(response.status).toBe(200);
      expect(((await response.json()) as { requestState: string }).requestState).toBe("done");
    }
  }
  const stale = {
    ...action("snooze", "stale-snooze"),
    until: new Date(Date.now() + 3_600_000).toISOString(),
  };
  expect(
    (await fetch(`${url}/mutate`, { method: "POST", headers, body: JSON.stringify(stale) })).status,
  ).toBe(200);
  expect(store.getItem(receipt.itemId)?.state).toBe("completed");
  expect(service.snapshot().notifications).toEqual([]);
});

describe("assistant hook route", () => {
  it("passes owner hook posts through with {} and refuses unauthenticated ones", async () => {
    // PreToolUse now reaches the trust gate, which logs to assistant.sqlite in the oracle dir.
    vi.stubEnv("JUANCODE_ORACLE_DIR", mkdtempSync(join(tmpdir(), "assistant-hook-test-")));
    const { url } = await server();
    const body = JSON.stringify({ hook_event_name: "PreToolUse", tool_name: "Bash" });
    for (const event of ["PreToolUse", "UserPromptSubmit", "Unknown"]) {
      const res = await fetch(`${url}/hook/${event}`, { method: "POST", headers, body });
      expect(res.status).toBe(200);
      expect(await res.json()).toEqual({});
    }
    const anon = await fetch(`${url}/hook/PreToolUse`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body,
    });
    expect(anon.status).toBe(403);
  });
});
