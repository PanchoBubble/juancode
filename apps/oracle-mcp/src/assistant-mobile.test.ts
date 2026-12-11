import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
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
import { todayItemDone, todayItems } from "./today-tools.ts";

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
async function host(path = ":memory:", gate?: TrustGate) {
  const store = new AssistantStore(path);
  const generate = vi.fn(async () => {
    throw new Error("Synthetic only: model forbidden");
  });
  const service = new AssistantService(store, { generate });
  const app = express();
  app.use(mobileAssistantCredentialBoundary);
  registerMobileAssistantRoutes(app, service, ownerToken, gate && (() => gate));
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
  const seed = (id = "synthetic-item") =>
    store.putItem({
      version: 1,
      id,
      assistantId: "owner",
      kind: "reminder",
      state: "proposed",
      dueAt: "2026-12-02T12:00:00.000Z",
      sourceRefs: [],
      whyNow: "PRIVATE-EVIDENCE https://untrusted.test",
    });
  return { store, service, request, grant, seed, close };
}
type Item = { id: string; revision: string; state: string; dueAt: string; actions: string[] };
const readItem = async (
  h: Awaited<ReturnType<typeof host>>,
  g: Awaited<ReturnType<Awaited<ReturnType<typeof host>>["grant"]>>,
  id = "synthetic-item",
) => {
  const response = await h.request(`${g.base}/items/${id}`, g.headers);
  expect(response.status).toBe(200);
  return ((await response.json()) as { item: Item }).item;
};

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
      expect((await h.request(`${g.base}/today`, headers)).status).toBe(401);
    expect((await h.request(`${g.base}/today?token=${g.token}`, {})).status).toBe(401);
    expect(
      (await h.request(g.base.replace(g.macId, "another-mac") + "/today", g.headers)).status,
    ).toBe(404);
    const other = await host();
    const otherGrant = await other.grant();
    expect((await other.request(`${otherGrant.base}/today`, g.headers)).status).toBe(401);
    const second = await h.grant("second-phone");
    expect(
      (
        await h.request("/api/assistant/mobile-devices/revoke", ownerHeaders, {
          deviceId: "synthetic-phone",
        })
      ).status,
    ).toBe(200);
    expect((await h.request(`${g.base}/inbox`, g.headers)).status).toBe(401);
    expect((await h.request(`${second.base}/today`, second.headers)).status).toBe(200);
    const rotated = await h.grant("second-phone");
    expect(rotated.macId).toBe(second.macId);
    expect((await h.request(`${second.base}/today`, second.headers)).status).toBe(401);
    expect(
      JSON.stringify(await (await h.request("/api/assistant/mobile-devices")).json()),
    ).not.toMatch(/tokenHash|jca1\./);
  });

  it("discloses only minimal saved projections; empty states stay empty without generation", async () => {
    const h = await host();
    const g = await h.grant();
    const empty = (await (await h.request(`${g.base}/today`, g.headers)).json()) as {
      brief: unknown;
      items: Item[];
    };
    expect(empty.brief).toBeNull();
    expect(empty.items).toEqual([]);
    h.seed();
    h.store.appendMessage({
      version: 1,
      id: "private-message",
      conversationId: h.service.conversationId,
      role: "user",
      text: "PRIVATE-CHAT",
      createdAt: "2026-12-02T12:00:00.000Z",
    });
    h.store.putBrief({
      version: 1,
      id: "synthetic-brief",
      assistantId: "owner",
      localDate: "2026-12-02",
      timezone: "UTC",
      generatedAt: "2026-12-02T12:00:00.000Z",
      coverage: [],
      itemIds: ["synthetic-item"],
    });
    for (const route of ["today", "inbox", "items/synthetic-item"]) {
      const response = await h.request(`${g.base}/${route}`, g.headers);
      expect(response.status).toBe(200);
      expect(response.headers.get("cache-control")).toBe("no-store");
      const text = await response.text();
      expect(text).not.toMatch(
        /PRIVATE|whyNow|sourceRefs|conversationId|messages|accountId|scope|reason|https?:|disclosure|tokenHash/,
      );
    }
    const item = await readItem(h, g);
    expect(Object.keys(item).sort()).toEqual([
      "actions",
      "dueAt",
      "id",
      "kind",
      "revision",
      "state",
    ]);
  });

  it("fences stale actions, serializes concurrent retries, and persists Mac/grants/results across restart", async () => {
    const dir = mkdtempSync(join(tmpdir(), "mobile-assistant-synthetic-"));
    cleanup.push(async () => {
      rmSync(dir, { recursive: true, force: true });
    });
    const path = join(dir, "assistant.sqlite");
    const h = await host(path);
    const g = await h.grant();
    h.seed();
    const item = await readItem(h, g);
    const apply = vi.spyOn(h.service, "applyItemAction");
    const action = { version: 1, key: "snooze-once", revision: item.revision, action: "snooze" };
    const route = `${g.base}/items/${item.id}/actions`;
    const responses = await Promise.all(
      Array.from({ length: 4 }, () => h.request(route, g.headers, action)),
    );
    for (const response of responses) expect(response.status).toBe(200);
    const first = (await responses[0]!.json()) as { item: Item };
    for (const response of responses.slice(1)) expect(await response.json()).toEqual(first);
    expect(apply).toHaveBeenCalledTimes(1);
    expect(first.item.state).toBe("snoozed");
    expect((await h.request(route, g.headers, { ...action, action: "done" })).status).toBe(409);
    expect(
      (await h.request(route, g.headers, { ...action, key: "stale-done", action: "done" })).status,
    ).toBe(409);
    expect(
      (await h.request(`${g.base}/items/${item.id}?revision=${item.revision}`, g.headers)).status,
    ).toBe(409);
    await h.close();
    const restarted = await host(path);
    expect((await restarted.grant("another-phone")).macId).toBe(g.macId);
    expect(await (await restarted.request(route, g.headers, action)).json()).toEqual(first);
    expect((await readItem(restarted, g)).dueAt).toBe(first.item.dueAt);
    expect(
      (
        await restarted.request("/api/assistant/mobile-devices/revoke", ownerHeaders, {
          deviceId: "synthetic-phone",
        })
      ).status,
    ).toBe(200);
    await restarted.close();
    const revoked = await host(path);
    expect((await revoked.request(route, g.headers, action)).status).toBe(401);
  });

  it("Open/Review are read-only, Done/Dismiss use the shared behavior and cannot revive terminal work", async () => {
    const h = await host();
    const g = await h.grant();
    for (const terminal of ["done", "dismiss"]) {
      h.seed(terminal);
      const item = await readItem(h, g, terminal);
      const before = h.store.getItem(terminal);
      for (const action of ["open", "review"]) {
        expect(
          (
            await h.request(`${g.base}/items/${terminal}/actions`, g.headers, {
              version: 1,
              key: `${terminal}-${action}`,
              revision: item.revision,
              action,
            })
          ).status,
        ).toBe(200);
        expect(h.store.getItem(terminal)).toEqual(before);
      }
      expect(
        (
          await h.request(`${g.base}/items/${terminal}/actions`, g.headers, {
            version: 1,
            key: terminal,
            revision: item.revision,
            action: terminal,
          })
        ).status,
      ).toBe(200);
      const after = await readItem(h, g, terminal);
      expect(after.state).toBe(terminal === "done" ? "completed" : "dismissed");
      expect(
        (
          await h.request(`${g.base}/items/${terminal}/actions`, g.headers, {
            version: 1,
            key: "revive",
            revision: after.revision,
            action: "snooze",
          })
        ).status,
      ).toBe(409);
    }
  });

  it("resolves exact saved receipt/Mac/revision and refuses stale or untrusted notification links", async () => {
    const h = await host();
    const g = await h.grant();
    h.seed();
    const item = h.store.getItem("synthetic-item")!;
    const dueAt = new Date(Date.now() - 60_000).toISOString();
    h.store.putItem({ ...item, dueAt });
    h.service.scheduler.configure({
      version: 1,
      id: "synthetic-reminder",
      assistantId: "owner",
      kind: "reminder",
      itemId: item.id,
      dueAt,
      timezone: "UTC",
      expression: "once",
      enabled: true,
    });
    await h.service.scheduler.tick();
    const inbox = (await (await h.request(`${g.base}/inbox`, g.headers)).json()) as {
      receipts: { id: string; itemId: string; revision: string }[];
    };
    const receipt = inbox.receipts[0]!;
    expect(receipt.itemId).toBe(item.id);
    const route = `${g.base}/receipts/${receipt.id}?revision=${receipt.revision}`;
    expect((await h.request(route, g.headers)).status).toBe(200);
    expect((await h.request(`${g.base}/receipts/${receipt.id}`, g.headers)).status).toBe(400);
    expect(
      (await h.request(`${g.base}/receipts/${receipt.id}?revision=${"0".repeat(64)}`, g.headers))
        .status,
    ).toBe(409);
    expect((await h.request(`${route}&url=https://untrusted.test`, g.headers)).status).toBe(401);
    h.store.putItem({ ...item, state: "completed" });
    expect((await h.request(route, g.headers)).status).toBe(409);
  });

  it("fences schedule changes and rolls back both reminder effects and retry records on failure", async () => {
    const h = await host();
    const g = await h.grant();
    h.seed();
    h.seed("second-item");
    const beforeSchedule = await readItem(h, g);
    h.service.scheduler.configure({
      version: 1,
      id: "scheduled",
      assistantId: "owner",
      kind: "reminder",
      itemId: beforeSchedule.id,
      dueAt: beforeSchedule.dueAt,
      timezone: "UTC",
      expression: "once",
      enabled: true,
    });
    const route = `${g.base}/items/${beforeSchedule.id}/actions`;
    const action = {
      version: 1,
      key: "atomic-snooze",
      revision: beforeSchedule.revision,
      action: "snooze",
    };
    expect((await h.request(route, g.headers, action)).status).toBe(409);
    const current = await readItem(h, g);
    action.revision = current.revision;
    const before = h.store.schedules("owner");
    const write = h.store.putServiceState.bind(h.store);
    const fail = vi.spyOn(h.store, "putServiceState").mockImplementation((key, value) => {
      if (key.startsWith("mobile-assistant:action:")) throw new Error("Synthetic disk failure");
      write(key, value);
    });
    expect((await h.request(route, g.headers, action)).status).toBe(409);
    expect(await readItem(h, g)).toEqual(current);
    expect(h.store.schedules("owner")).toEqual(before);
    fail.mockRestore();
    const applied = await h.request(route, g.headers, action);
    expect(applied.status).toBe(200);
    const saved = await applied.json();
    const schedules = h.store.schedules("owner");
    expect(schedules[0]!.dueAt).not.toBe(before[0]!.dueAt);
    expect(await (await h.request(route, g.headers, action)).json()).toEqual(saved);
    expect(h.store.schedules("owner")).toEqual(schedules);
    const second = await readItem(h, g, "second-item");
    expect(
      (
        await h.request(`${g.base}/items/second-item/actions`, g.headers, {
          ...action,
          revision: second.revision,
        })
      ).status,
    ).toBe(409);
    // System invalidation is never treated as a new mobile proposal.
    h.store.putItem({ ...h.store.getItem("second-item")!, state: "dismissed" });
    const terminal = await readItem(h, g, "second-item");
    expect(
      (
        await h.request(`${g.base}/items/second-item/actions`, g.headers, {
          ...action,
          key: "invalidated",
          revision: terminal.revision,
        })
      ).status,
    ).toBe(409);
  });

  it("Today Done stays consistent across the agent tools, the Mac mutation and the phone (juancode-kpnx.4)", async () => {
    const h = await host();
    const g = await h.grant();
    h.seed("a");
    h.seed("b");
    const done = (id: string, rev: string, key: string) =>
      h.request(`${g.base}/items/${id}/actions`, g.headers, {
        version: 1,
        key,
        revision: rev,
        action: "done",
      });
    const staleA = await readItem(h, g, "a");

    // Agent Done reaches the phone: completed, open-only actions, no source text leaked.
    expect(await todayItemDone(h.service, "a")).toBe("Marked done");
    expect(await todayItemDone(h.service, "a")).toBe("Already completed; unchanged");
    const inbox = await (await h.request(`${g.base}/inbox`, g.headers)).json();
    expect(JSON.stringify(inbox)).not.toContain("PRIVATE-EVIDENCE");
    const a = (inbox as { items: Item[] }).items.find((i) => i.id === "a")!;
    expect([a.state, a.actions]).toEqual(["completed", ["open", "review"]]);
    expect(todayItems(h.service).map((i) => i.id)).toEqual(["b"]);

    // A phone holding the pre-Done revision is refused and the final state holds.
    expect((await done("a", staleA.revision, "stale")).status).toBe(409);
    expect(h.store.getItem("a")?.state).toBe("completed");

    // Phone Done reaches the Mac snapshot and the agent list; a replay and a stale retry keep it.
    const b = await readItem(h, g, "b");
    expect((await done("b", b.revision, "k1")).status).toBe(200);
    expect(h.service.snapshot().items.find((i) => i.id === "b")?.state).toBe("completed");
    expect(todayItems(h.service)).toEqual([]);
    expect((await done("b", b.revision, "k1")).status).toBe(200);
    expect((await done("b", b.revision, "k2")).status).toBe(409);
    expect(h.store.getItem("b")?.state).toBe("completed");

    // The Assistant device credential never reaches the agent MCP endpoint.
    for (const path of ["/mcp", `/mcp?token=${g.token}`])
      expect(
        (await h.request(path, g.headers, { jsonrpc: "2.0", id: 1, method: "tools/list" })).status,
      ).toBe(403);
  });

  it("denies unsupported mutations, URL input, private/dispatch/proxy paths including loopback and Access", async () => {
    const h = await host();
    const g = await h.grant();
    h.seed();
    const item = await readItem(h, g);
    const action = { version: 1, key: "bad", revision: item.revision, action: "done" };
    for (const body of [
      { ...action, action: "dispatch" },
      { ...action, until: "2027-01-01T00:00:00Z" },
      { ...action, url: "file:///etc/passwd" },
      { ...action, confirmed: true },
      { ...action, type: "source" },
    ])
      expect((await h.request(`${g.base}/items/${item.id}/actions`, g.headers, body)).status).toBe(
        400,
      );
    for (const path of ["mutate", "chat", "sources", "dispatch", "refresh", "proxy"]) {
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
    expect(h.store.getItem(item.id)?.state).toBe("proposed");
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
    cleanup.push(async () => gate.close());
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
