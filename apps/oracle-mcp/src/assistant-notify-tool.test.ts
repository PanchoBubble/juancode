import { afterEach, expect, it } from "vitest";
import express from "express";
import type { AddressInfo } from "node:net";
import { readTrustRules, registerAssistantGateRoutes, TrustGate } from "./assistant-gate.ts";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { AssistantStore } from "./assistant-store.ts";
import { OwnerNotifier } from "./assistant-notify-tool.ts";
import { AssistantNotifications } from "./assistant-notifications.ts";
import { AssistantScheduler } from "./assistant-scheduler.ts";
import { ownerQuietNow } from "./assistant-notifications.ts";
import { DEFAULT_ROUTING, NotifyRouter } from "./notify-router.ts";

const dirs: string[] = [];
afterEach(() => {
  for (const dir of dirs.splice(0)) rmSync(dir, { recursive: true, force: true });
});

it("one card and one ping per matter; the router holds a quiet-hours ping until they end", async () => {
  const dir = mkdtempSync(join(tmpdir(), "assistant-notify-"));
  dirs.push(dir);
  const store = new AssistantStore(join(dir, "assistant.sqlite"));
  store.ensureAssistant("owner");
  store.putServiceState("quietHours", { start: "22:00", end: "07:00", timezone: "UTC" });
  let now = Date.parse("2026-12-06T12:00:00Z");
  const sent: string[] = [];
  const away = { isAway: async () => true, onAway: () => () => {} };
  const router = new NotifyRouter(
    away,
    () => DEFAULT_ROUTING,
    undefined,
    () => ownerQuietNow(store, "owner", now),
  );
  const notifier = new OwnerNotifier(
    store,
    "owner",
    async (t) => sent.push(t),
    () => now,
    undefined,
    (item) => router.route(item),
  );
  const banners = new AssistantNotifications(
    store,
    new AssistantScheduler(
      store,
      "owner",
      async () => {
        throw new Error("no briefs here");
      },
      () => new Date(now),
    ),
    "owner",
    () => now,
  );
  const call = { matterKey: "pr:1", title: "PR 1", body: "CI failed" };

  await notifier.notify(call);
  await notifier.notify(call);
  expect(store.items("owner")).toHaveLength(1);
  expect(sent).toEqual(["PR 1\nCI failed"]);

  now = Date.parse("2026-12-06T23:00:00Z");
  expect(
    await notifier.notify({ matterKey: "mail:2", title: "Mail", body: "Reply needed" }),
  ).toMatch(/held/);
  await router.flushQuiet();
  expect(sent).toHaveLength(1);
  // urgency high goes out in quiet hours.
  await notifier.notify({ matterKey: "ci:3", title: "Prod", body: "down", urgency: "high" });
  expect(sent).toEqual(["PR 1\nCI failed", "Prod\ndown"]);
  // The Mac banner follows the same rules: one per matter, held during quiet hours.
  const held = banners.pending();
  expect(held.map((b) => [b.title, b.body, b.deliverable])).toEqual([
    ["PR 1", "CI failed", false],
    ["Mail", "Reply needed", false],
    ["Prod", "down", true],
  ]);
  now = Date.parse("2026-12-07T07:01:00Z");
  await router.flushQuiet();
  expect(sent).toEqual(["PR 1\nCI failed", "Prod\ndown", "Mail\nReply needed"]);
  expect(store.items("owner")).toHaveLength(3);
  expect(banners.pending().find((b) => b.title === "Mail")?.deliverable).toBe(true);
  store.close();
});

it("pushes the Today card to the Mac over /gate-events as notify_owner writes it", async () => {
  const dir = mkdtempSync(join(tmpdir(), "assistant-notify-"));
  dirs.push(dir);
  const store = new AssistantStore(join(dir, "assistant.sqlite"));
  store.ensureAssistant("owner");
  const notifier = new OwnerNotifier(
    store,
    "owner",
    async () => {},
    Date.now,
    undefined,
    async () => "sent",
  );
  const gate = new TrustGate(":memory:", () => readTrustRules("/nonexistent"), 5_000);
  const app = express();
  const routes = express.Router();
  registerAssistantGateRoutes(routes, () => gate);
  app.use(routes);
  const server = app.listen(0, "127.0.0.1");
  await new Promise((r) => server.once("listening", r));
  const ac = new AbortController();
  try {
    const { port } = server.address() as AddressInfo;
    const res = await fetch(`http://127.0.0.1:${port}/gate-events`, { signal: ac.signal });
    const reader = res.body!.pipeThrough(new TextDecoderStream()).getReader();
    expect((await reader.read()).value).toContain(": open");
    await notifier.notify({ matterKey: "pr:1", title: "PR 1", body: "CI failed" });
    const chunk = (await reader.read()).value!;
    const id = store.items("owner")[0]!.id;
    expect(chunk).toBe(`event: today\ndata: ${JSON.stringify({ id })}\n\n`);
  } finally {
    ac.abort();
    server.closeAllConnections();
    server.close();
    gate.close();
  }
});

it("a card the owner cleared is not recreated or pinged again, even with a changed body", async () => {
  const dir = mkdtempSync(join(tmpdir(), "assistant-notify-"));
  dirs.push(dir);
  const store = new AssistantStore(join(dir, "assistant.sqlite"));
  store.ensureAssistant("owner");
  const sent: string[] = [];
  const notifier = new OwnerNotifier(
    store,
    "owner",
    async (t) => sent.push(t),
    () => Date.now(),
  );
  await notifier.notify({ matterKey: "pr:2", title: "PR 2", body: "CI failed" });
  const [card] = store.items("owner");
  store.clearItem(card!.id);
  await notifier.notify({ matterKey: "pr:2", title: "PR 2", body: "CI failed again" });
  expect(store.items("owner")).toEqual([]);
  expect(sent).toHaveLength(1);
});

it("keeps materially changed cards unread during ping cooldown without resending repeats", async () => {
  const store = new AssistantStore(":memory:");
  try {
    store.ensureAssistant("owner");
    let sends = 0;
    const notifier = new OwnerNotifier(
      store,
      "owner",
      async () => {
        sends++;
      },
      () => Date.parse("2026-12-02T12:00:00Z"),
      undefined,
      async (item) => {
        await item.send();
        return "sent";
      },
    );
    const notifications = new AssistantNotifications(
      store,
      new AssistantScheduler(store, "owner", async () => {
        throw new Error("No model");
      }),
    );
    const input = { matterKey: "mail:thread", title: "Review budget", body: "Approval needed" };
    await notifier.notify(input);
    const first = notifications.pending()[0]!;
    notifications.act(first.id, "read", () => {});
    await notifier.notify(input);
    expect(notifications.pending()[0]?.read).toBe(true);
    await notifier.notify({ ...input, title: "Approve revised budget" });
    const updated = notifications.pending()[0]!;
    expect(updated.id).not.toBe(first.id);
    expect(updated.read).toBe(false);
    expect(updated.deliverable).toBe(false);
    expect(updated.title).toBe("Approve revised budget");
    expect(sends).toBe(1);
    notifications.act(first.id, "done", () => {
      throw new Error("Stale banner acted on new work");
    });
  } finally {
    store.close();
  }
});
