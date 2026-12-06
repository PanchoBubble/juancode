import { afterEach, expect, it } from "vitest";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { AssistantStore } from "./assistant-store.ts";
import { OwnerNotifier } from "./assistant-notify-tool.ts";
import { AssistantNotifications } from "./assistant-notifications.ts";
import { AssistantScheduler } from "./assistant-scheduler.ts";

const dirs: string[] = [];
afterEach(() => {
  for (const dir of dirs.splice(0)) rmSync(dir, { recursive: true, force: true });
});

it("one card and one ping per matter; a quiet-hours ping goes out after they end", async () => {
  const dir = mkdtempSync(join(tmpdir(), "assistant-notify-"));
  dirs.push(dir);
  const store = new AssistantStore(join(dir, "assistant.sqlite"));
  store.ensureAssistant("owner");
  store.putServiceState("quietHours", { start: "22:00", end: "07:00", timezone: "UTC" });
  let now = Date.parse("2026-12-06T12:00:00Z");
  const sent: string[] = [];
  const notifier = new OwnerNotifier(
    store,
    "owner",
    async (t) => sent.push(t),
    () => now,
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
  await notifier.notify({ matterKey: "mail:2", title: "Mail", body: "Reply needed" });
  await notifier.flush();
  expect(sent).toHaveLength(1);
  // The Mac banner follows the same rules: one per matter, held during quiet hours.
  const held = banners.pending();
  expect(held.map((b) => [b.title, b.body, b.deliverable])).toEqual([
    ["PR 1", "CI failed", false],
    ["Mail", "Reply needed", false],
  ]);
  now = Date.parse("2026-12-07T07:01:00Z");
  await notifier.flush();
  expect(sent).toEqual(["PR 1\nCI failed", "Mail\nReply needed"]);
  expect(store.items("owner")).toHaveLength(2);
  expect(banners.pending().find((b) => b.title === "Mail")?.deliverable).toBe(true);
  store.close();
});
