import type { Server } from "node:http";
import express from "express";
import { afterEach, describe, expect, it, vi } from "vitest";
import { AssistantStore } from "./assistant-store.ts";
import { AssistantService } from "./assistant-service.ts";
import { registerAssistantRoutes } from "./assistant-routes.ts";
import {
  mobileAssistantCredentialBoundary,
  registerMobileAssistantRoutes,
} from "./assistant-mobile.ts";
import { remoteAuth } from "./remote-auth.ts";
import { TrustGate } from "./assistant-gate.ts";

const ownerToken = "synthetic-owner-token";
const ownerHeaders = {
  Authorization: `Bearer ${ownerToken}`,
  "X-Juancode-Assistant": "1",
  "Content-Type": "application/json",
};
const cleanup: (() => Promise<void>)[] = [];
afterEach(async () => {
  for (const close of cleanup.splice(0).reverse()) await close();
});
const allowAll = () => ({ deny: [], ask: [], allow: [], connectors: {} });
async function host(path = ":memory:", gate = new TrustGate(":memory:", allowAll)) {
  cleanup.push(async () => gate.close());
  const store = new AssistantStore(path);
  const generate = vi.fn(async () => {
    throw new Error("Synthetic only: model forbidden");
  });
  const service = new AssistantService(store, { generate });
  const app = express();
  app.use(mobileAssistantCredentialBoundary);
  registerMobileAssistantRoutes(app, service, ownerToken, () => gate);
  app.use(remoteAuth(ownerToken));
  registerAssistantRoutes(app, service, ownerToken);
  const dispatch = vi.fn((_req, res: express.Response) => {
    res.json({ dispatched: true });
  });
  app.all("/api/dispatch", dispatch);
  app.all("/api/sessions", dispatch);
  const server: Server = app.listen(0, "127.0.0.1");
  await new Promise<void>((resolve) => server.once("listening", resolve));
  const url = `http://127.0.0.1:${(server.address() as { port: number }).port}`;
  let closed = false;
  const close = async () => {
    if (closed) return;
    closed = true;
    await new Promise<void>((resolve) => {
      server.closeAllConnections();
      server.close(() => resolve());
    });
    await service.stop();
    store.close();
    expect(generate).not.toHaveBeenCalled();
    expect(dispatch).not.toHaveBeenCalled();
  };
  cleanup.push(close);
  const request = (path: string, headers: Record<string, string> = ownerHeaders, body?: unknown) =>
    fetch(`${url}${path}`, {
      headers,
      ...(body === undefined ? {} : { method: "POST", body: JSON.stringify(body) }),
    });
  const grant = async (deviceId = "synthetic-phone") => {
    const response = await request("/api/assistant/mobile-devices/grant", ownerHeaders, {
      deviceId,
      consent: "mobile-assistant-v1",
    });
    expect(response.status).toBe(200);
    const data = (await response.json()) as { macId: string; token: string };
    return {
      ...data,
      base: `/api/mobile-assistant/v1/macs/${data.macId}`,
      headers: {
        Authorization: `Bearer ${data.token}`,
        "Content-Type": "application/json",
        "X-Forwarded-For": "198.51.100.10",
      },
    };
  };
  return { store, service, request, grant, close };
}
describe("paired mobile Assistant boundary (synthetic loopback)", () => {
  it("requires direct owner consent, distinct device bearer, Mac binding and durable revocation", async () => {
    const h = await host();
    for (const headers of [
      {},
      { ...ownerHeaders, Origin: "https://evil.test" },
      { ...ownerHeaders, "X-Forwarded-For": "127.0.0.1" },
    ]) {
      expect(
        (
          await h.request("/api/assistant/mobile-devices/grant", headers, {
            deviceId: "phone",
            consent: "mobile-assistant-v1",
          })
        ).status,
      ).toBe(403);
    }
    for (const body of [
      { deviceId: "phone" },
      { deviceId: "phone", consent: "analysis-v1" },
      { deviceId: "phone", consent: "mobile-assistant-v1", url: "https://evil.test" },
    ])
      expect(
        (await h.request("/api/assistant/mobile-devices/grant", ownerHeaders, body)).status,
      ).toBe(400);
    const g = await h.grant();
    for (const headers of [
      {},
      ownerHeaders,
      { Authorization: g.token },
      { ...g.headers, Authorization: `${g.headers.Authorization}bad` },
      { ...g.headers, Origin: "https://evil.test" },
      { "CF-Access-Jwt-Assertion": "untrusted" },
    ] as Record<string, string>[])
      expect((await h.request(`${g.base}/approvals`, headers)).status).toBe(401);
    expect((await h.request(`${g.base}/approvals?token=${g.token}`, {})).status).toBe(401);
    expect(
      (await h.request(g.base.replace(g.macId, "another-mac") + "/approvals", g.headers)).status,
    ).toBe(404);
    const other = await host();
    const otherGrant = await other.grant();
    expect((await other.request(`${otherGrant.base}/approvals`, g.headers)).status).toBe(401);
    const second = await h.grant("second-phone");
    expect(
      (
        await h.request("/api/assistant/mobile-devices/revoke", ownerHeaders, {
          deviceId: "synthetic-phone",
        })
      ).status,
    ).toBe(200);
    expect((await h.request(`${g.base}/approvals`, g.headers)).status).toBe(401);
    expect((await h.request(`${second.base}/approvals`, second.headers)).status).toBe(200);
    const rotated = await h.grant("second-phone");
    expect(rotated.macId).toBe(second.macId);
    expect((await h.request(`${second.base}/approvals`, second.headers)).status).toBe(401);
    expect(
      JSON.stringify(await (await h.request("/api/assistant/mobile-devices")).json()),
    ).not.toMatch(/tokenHash|jca1\./);
  });

  it("denies unsupported mutations, URL input, private/dispatch/proxy paths including loopback and Access", async () => {
    const h = await host();
    const g = await h.grant();
    const action = { version: 1, key: "bad", action: "done" };
    // The Today/Inbox/item routes are gone with the phone's board; only approvals remain.
    for (const path of [
      "today",
      "inbox",
      "items/x",
      "items/x/actions",
      "receipts/x",
      "mutate",
      "chat",
      "sources",
      "dispatch",
      "refresh",
      "proxy",
    ]) {
      expect((await h.request(`${g.base}/${path}`, g.headers, action)).status).toBe(404);
    }
    for (const headers of [
      g.headers,
      { ...g.headers, "CF-Access-Jwt-Assertion": "untrusted" },
      { Authorization: `Bearer ${g.token}` },
    ])
      for (const path of [
        "/api/assistant/snapshot",
        "/api/assistant/mutate",
        "/api/dispatch",
        "/api/sessions",
        "/api/assistant/mobile-devices/grant",
      ])
        expect((await h.request(path, headers, action)).status).toBe(403);
    expect((await h.request(`/api/dispatch?token=${g.token}`, {})).status).toBe(403);
    expect((await h.request("/api/assistant/snapshot", ownerHeaders)).status).toBe(200);
    expect(
      (
        await h.request("/api/assistant/snapshot", {
          ...ownerHeaders,
          "X-Forwarded-For": "127.0.0.1",
        })
      ).status,
    ).toBe(403);
  });

  it("lists pending gate approvals minimized and resolves one exactly once", async () => {
    const gate = new TrustGate(":memory:", () => ({
      deny: [],
      ask: [{ tool: "*" }],
      allow: [],
      connectors: {},
    }));
    const h = await host(":memory:", gate);
    const g = await h.grant();
    expect((await h.request(`${g.base}/approvals`, {})).status).toBe(401);
    const decision = gate.preToolUse({
      tool_name: "Bash",
      tool_input: { command: "git push origin main", description: "PRIVATE reason" },
    });
    const list = (await (await h.request(`${g.base}/approvals`, g.headers)).json()) as {
      approvals: Record<string, string>[];
    };
    expect(list.approvals).toHaveLength(1);
    const card = list.approvals[0]!;
    expect(Object.keys(card).sort()).toEqual(["createdAt", "id", "summary", "tool"]);
    expect(card.tool).toBe("Bash");
    expect(JSON.stringify(card)).not.toContain("PRIVATE");
    const answer = (decision: string) =>
      h.request(`${g.base}/approvals/${card.id}`, g.headers, { version: 1, decision });
    expect((await answer("always")).status).toBe(400);
    expect((await answer("approve")).status).toBe(200);
    expect(await decision).toMatchObject({ hookSpecificOutput: { permissionDecision: "allow" } });
    expect((await answer("deny")).status).toBe(409);
  });
});
