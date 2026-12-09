import { afterEach, expect, it } from "vitest";
import express from "express";
import type { AddressInfo } from "node:net";
import { readTrustRules, registerAssistantGateRoutes, TrustGate } from "./assistant-gate.ts";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { AssistantStore } from "./assistant-store.ts";
import { OwnerNotifier, todayCardWriter } from "./assistant-notify-tool.ts";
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

it("every notification sent to Telegram lands once in Today's inbox; held ones only when sent", async () => {
  const dir = mkdtempSync(join(tmpdir(), "assistant-notify-"));
  dirs.push(dir);
  const store = new AssistantStore(join(dir, "assistant.sqlite"));
  store.ensureAssistant("owner");
  let away = false;
  const presence = { isAway: async () => away, onAway: () => () => {} };
  const router = new NotifyRouter(presence, () => DEFAULT_ROUTING);
  router.onSent = todayCardWriter(store, "owner");
  const sent: string[] = [];
  const approval = {
    key: "approval:a1",
    class: "blocking" as const,
    send: async () => void sent.push("approval"),
    summary: { title: "Approval needed", body: "git push" },
  };

  // At the desk a blocking item is held: no Telegram, so no card yet.
  expect(await router.route(approval)).toBe("held");
  expect(store.items("owner")).toHaveLength(0);

  away = true;
  expect(await router.route(approval)).toBe("sent");
  expect(await router.route(approval)).toBe("sent");
  expect(sent).toEqual(["approval", "approval"]);
  const cards = store.items("owner");
  expect(cards).toHaveLength(1);
  expect(cards[0]).toMatchObject({ state: "proposed", title: "Approval needed", body: "git push" });
  expect(cards[0]!.triagedAt).toBeUndefined();

  // A notify_owner ping already has its own card.
  await router.route({
    key: "owner:matter:x",
    class: "urgent",
    send: async () => {},
    summary: approval.summary,
  });
  expect(store.items("owner")).toHaveLength(1);
});

it("pushes the Today card to the Mac over /gate-events as the Telegram send lands", async () => {
  const dir = mkdtempSync(join(tmpdir(), "assistant-notify-"));
  dirs.push(dir);
  const store = new AssistantStore(join(dir, "assistant.sqlite"));
  store.ensureAssistant("owner");
  const router = new NotifyRouter(
    { isAway: async () => true, onAway: () => () => {} },
    () => DEFAULT_ROUTING,
  );
  router.onSent = todayCardWriter(store, "owner");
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
    let sentAt = 0;
    await router.route({
      key: "session:s1",
      class: "blocking",
      send: async () => void (sentAt = performance.now()),
      summary: { title: "needs your input", body: "s1 — repo" },
    });
    const chunk = (await reader.read()).value!;
    const ms = performance.now() - sentAt;
    const id = store.items("owner")[0]!.id;
    expect(chunk).toBe(`event: today\ndata: ${JSON.stringify({ id })}\n\n`);
    expect(ms).toBeLessThan(1_000);
  } finally {
    ac.abort();
    server.closeAllConnections();
    server.close();
    gate.close();
  }
});
