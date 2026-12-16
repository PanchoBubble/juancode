import { createHash } from "node:crypto";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, expect, it, vi } from "vitest";
import { z } from "zod";
import { isDesignNotification } from "./assistant-notifications.ts";
import { AssistantStore } from "./assistant-store.ts";
import { AssistantService } from "./assistant-service.ts";

const directories: string[] = [];
const stores: AssistantStore[] = [];
afterEach(() => {
  for (const store of stores.splice(0)) store.close();
  for (const dir of directories.splice(0)) rmSync(dir, { recursive: true, force: true });
});
function fixture() {
  const dir = mkdtempSync(join(tmpdir(), "assistant-notification-synthetic-"));
  directories.push(dir);
  const path = join(dir, "store.sqlite");
  const now = () => "2026-12-02T12:00:00.000Z";
  const generate = vi.fn(async () => {
    throw new Error("No model at reminder fire");
  });
  const open = () => {
    const store = new AssistantStore(path);
    stores.push(store);
    const service = new AssistantService(store, { now, generate });
    return { store, service };
  };
  const { store, service } = open();
  store.putItem({
    version: 1,
    id: "synthetic-item",
    assistantId: "owner",
    kind: "reminder",
    state: "proposed",
    sourceRefs: [],
    whyNow: "PRIVATE MAIL/SLACK EXCERPT",
    dueAt: now(),
  });
  service.scheduler.configure({
    version: 1,
    id: "synthetic-schedule",
    assistantId: "owner",
    kind: "reminder",
    itemId: "synthetic-item",
    dueAt: now(),
    timezone: "UTC",
    expression: "0 8 * * *",
    enabled: true,
  });
  return { store, service, open, generate };
}
const mutation = (id: string, action: string, key = `${id}-${action}`, until?: string) => ({
  version: 1,
  key,
  type: "notification",
  notificationId: id,
  action,
  ...(until ? { until } : {}),
});

it("commits one private stable receipt before delivery and survives send-before-ack restart", async () => {
  const f = fixture();
  await f.service.scheduler.tick();
  const receipt = f.service.snapshot().notifications[0]!;
  expect(receipt.state).toBe("pending");
  expect(receipt.itemId).toBe("synthetic-item");
  expect(JSON.stringify(receipt)).not.toContain("PRIVATE");
  expect(f.store.getOutbox(receipt.id)?.text).toBe("You have a reminder.");
  expect(f.store.serviceState(`notification:${receipt.id}`, z.unknown())).toEqual(
    expect.objectContaining({ id: receipt.id, state: "pending" }),
  );
  // Fake OS sink replaces by stable identifier even if process dies before ACK.
  const sink = new Map<string, string>();
  sink.set(receipt.id, "generic");
  const restored = f.open();
  await restored.service.scheduler.tick();
  expect(restored.service.snapshot().notifications).toEqual([receipt]);
  sink.set(restored.service.snapshot().notifications[0]!.id, "generic");
  expect(sink.size).toBe(1);
  const ack = mutation(receipt.id, "submitted");
  expect((await restored.service.mutate(ack)).notifications[0]?.state).toBe("submitted");
  await restored.service.mutate(ack);
  expect(f.open().service.snapshot().notifications[0]?.state).toBe("submitted");
  expect(f.generate).not.toHaveBeenCalled();
});

it("permission/Focus fallback retains actionable inbox and review/open have no execution", async () => {
  const f = fixture();
  await f.service.scheduler.tick();
  const receipt = f.service.snapshot().notifications[0]!;
  await f.service.mutate(mutation(receipt.id, "inbox"));
  const restored = f.open();
  expect(restored.service.snapshot().items[0]?.state).toBe("proposed");
  expect(restored.service.snapshot().notifications[0]?.state).toBe("inbox");
  for (const action of ["open", "review"])
    await restored.service.mutate(mutation(receipt.id, action));
  expect(restored.service.snapshot().items[0]?.dispatchId).toBeUndefined();
  expect(restored.service.snapshot().items[0]?.state).toBe("proposed");
  expect(f.generate).not.toHaveBeenCalled();
});

it("snooze retries are idempotent and old Done/Snooze cannot change a later occurrence", async () => {
  const f = fixture();
  await f.service.scheduler.tick();
  const old = f.service.snapshot().notifications[0]!;
  const action = mutation(old.id, "snooze", "snooze-once", "2026-12-02T13:00:00.000Z");
  await f.service.mutate(action);
  await f.service.mutate(action);
  const restored = f.open();
  await restored.service.mutate(mutation(old.id, "done", "late-done"));
  await restored.service.mutate(
    mutation(old.id, "snooze", "late-snooze", "2026-12-02T14:00:00.000Z"),
  );
  expect(restored.store.getItem(old.itemId!)?.state).toBe("snoozed");
  expect(restored.store.getItem(old.itemId!)?.dueAt).toBe("2026-12-02T13:00:00.000Z");
  expect(restored.service.snapshot().notifications).toEqual([]);
});

it.each(["dismiss", "done"])(
  "%s fences fresh-key stale OS and inbox actions across restart",
  async (action) => {
    const f = fixture();
    await f.service.scheduler.tick();
    const receipt = f.service.snapshot().notifications[0]!;
    await f.service.mutate(mutation(receipt.id, action));
    const restored = f.open();
    await restored.service.mutate(
      mutation(receipt.id, "snooze", "stale", "2026-12-02T14:00:00.000Z"),
    );
    const stale = restored.service.mutate({
      version: 1,
      key: "stale-inbox",
      type: "item",
      itemId: receipt.itemId,
      action: "snooze",
      until: "2026-12-02T14:00:00.000Z",
    });
    // A cleared card is gone, so a stale action on it is refused; a done one is ignored.
    if (action === "done") await stale;
    else await expect(stale).rejects.toThrow("Invalid item action");
    expect(restored.store.getItem(receipt.itemId!)?.state).toBe(
      action === "done" ? "completed" : undefined,
    );
    await restored.service.scheduler.tick();
    expect(restored.service.snapshot().notifications).toEqual([]);
  },
);

it("changed content invalidates OS actions and unknown old IDs are inert and invalid actions fail without mutation", async () => {
  const f = fixture();
  await f.service.scheduler.tick();
  const receipt = f.service.snapshot().notifications[0]!;
  f.store.putItem({ ...f.store.getItem(receipt.itemId!)!, whyNow: "Corrected synthetic reminder" });
  await f.service.mutate(mutation(receipt.id, "done"));
  expect(f.store.getItem(receipt.itemId!)?.state).toBe("proposed");
  expect((await f.service.mutate(mutation("unknown", "done"))).requestState).toBe("done");
  await expect(f.service.mutate(mutation(receipt.id, "dispatch"))).rejects.toThrow();
  expect(f.generate).not.toHaveBeenCalled();
});

it("rolls action and acknowledgement back together, then recovers the same request key", async () => {
  const f = fixture();
  await f.service.scheduler.tick();
  const receipt = f.service.snapshot().notifications[0]!;
  const action = mutation(receipt.id, "done", "crash-before-commit");
  const original = f.store.putServiceState.bind(f.store);
  const fail = vi.spyOn(f.store, "putServiceState").mockImplementation((key, value) => {
    if (key === "receipt:crash-before-commit") throw new Error("Synthetic commit failure");
    original(key, value);
  });
  await expect(f.service.mutate(action)).rejects.toThrow("Synthetic commit failure");
  fail.mockRestore();
  expect(f.store.getItem(receipt.itemId!)?.state).toBe("proposed");
  expect(f.service.snapshot().notifications[0]?.state).toBe("pending");
  const restored = f.open();
  await restored.service.mutate(action);
  await restored.service.mutate(action);
  expect(restored.store.getItem(receipt.itemId!)?.state).toBe("completed");
});

it("quiet-hours suppress sending without invalidating a previously delivered item link", async () => {
  const f = fixture();
  await f.service.scheduler.tick();
  const receipt = f.service.snapshot().notifications[0]!;
  await f.service.mutate(mutation(receipt.id, "submitted"));
  f.service.scheduler.configure({
    ...f.store.schedules("owner")[0]!,
    quietHours: { start: "11:00", end: "14:00" },
  });
  expect(f.service.snapshot().notifications[0]).toEqual(
    expect.objectContaining({ id: receipt.id, deliverable: false }),
  );
  await f.service.mutate(mutation(receipt.id, "done"));
  expect(f.store.getItem(receipt.itemId!)?.state).toBe("completed");
});

it("expired offline snooze is acknowledged without moving the due instant or blocking the queue", async () => {
  const f = fixture();
  await f.service.scheduler.tick();
  const receipt = f.service.snapshot().notifications[0]!;
  const result = await f.service.mutate(
    mutation(receipt.id, "snooze", "expired-snooze", "2026-12-02T11:00:00.000Z"),
  );
  expect(result.requestState).toBe("done");
  expect(f.store.getItem(receipt.itemId!)?.state).toBe("proposed");
  expect(f.store.getItem(receipt.itemId!)?.dueAt).toBe("2026-12-02T12:00:00.000Z");
});

it("persists unread independently of delivery, supports read/unread and direct item actions", async () => {
  const f = fixture();
  await f.service.scheduler.tick();
  const receipt = f.service.snapshot().notifications[0]!;
  expect(f.service.snapshot().unreadCount).toBe(1);
  await f.service.mutate(mutation(receipt.id, "submitted"));
  expect(f.open().service.snapshot().unreadCount).toBe(1);
  await f.service.mutate(mutation(receipt.id, "read"));
  expect(f.open().service.snapshot().unreadCount).toBe(0);
  // A late delivery ACK cannot undo a read; read receipts cannot trigger a banner.
  await f.service.mutate(mutation(receipt.id, "inbox"));
  expect(f.service.snapshot().notifications[0]?.deliverable).toBe(false);
  await f.service.mutate(mutation(receipt.id, "unread"));
  expect(f.open().service.snapshot().unreadCount).toBe(1);
  await f.service.mutate({
    version: 1,
    key: "open-item",
    type: "item",
    itemId: receipt.itemId,
    action: "open",
  });
  expect(f.open().service.snapshot().unreadCount).toBe(0);
  expect(f.store.getItem(receipt.itemId!)?.state).toBe("proposed");
  expect(f.generate).not.toHaveBeenCalled();
});

it("hides historical design cards and receipts without deleting Design or genuine Assistant work", () => {
  const f = fixture();
  const titles = [
    "Design canvas was updated",
    "Design canvas has a question for you",
    "Design canvas needs your review",
    "Review the release",
  ];
  const matters = Object.fromEntries(
    titles.map((title, index) => {
      const id = `matter:synthetic-${index}`;
      f.store.putItem({
        version: 1,
        id,
        assistantId: "owner",
        kind: "suggestion",
        state: "proposed",
        sourceRefs: [],
        whyNow: title,
        title,
        dueAt: null,
      });
      return [
        id,
        {
          hash: "synthetic",
          lastNudgeAt: null,
          pending: null,
          banner: { id: `receipt-${index}`, high: false },
        },
      ];
    }),
  );
  f.store.putServiceState("notifyMatters", matters);
  // Materialize receipts as an older release would have done.
  for (let index = 0; index < titles.length; index++) {
    f.store.putServiceState(`notification:receipt-${index}`, {
      id: `receipt-${index}`,
      itemId: `matter:synthetic-${index}`,
      revision: createHash("sha256")
        .update(JSON.stringify(f.store.getItem(`matter:synthetic-${index}`)))
        .digest("hex"),
      state: "submitted",
      read: false,
    });
  }
  const snapshot = f.service.snapshot();
  expect(snapshot.items.map((i) => i.id)).toEqual(["synthetic-item", "matter:synthetic-3"]);
  expect(snapshot.notifications.map((r) => r.id)).toEqual(["receipt-3"]);
  expect(snapshot.unreadCount).toBe(1);
  expect(snapshot.notifications.every((r) => !r.itemId?.match(/synthetic-[012]$/))).toBe(true);
  expect(f.store.getItem("matter:synthetic-0")).toBeDefined();
  const restored = f.open().service.snapshot();
  expect(restored.items.map((i) => i.id)).toEqual(snapshot.items.map((i) => i.id));
});

it("keeps sourced Assistant work and ordinary cards even with design wording", () => {
  const item = {
    id: "matter:legacy",
    kind: "suggestion",
    sourceRefs: [],
    whyNow: "Design canvas was updated",
  };
  expect(isDesignNotification(item)).toBe(true);
  expect(isDesignNotification({ ...item, id: "task:real" })).toBe(false);
  expect(isDesignNotification({ ...item, sourceRefs: [{}] })).toBe(false);
  expect(isDesignNotification({ ...item, kind: "reminder" })).toBe(false);
  expect(isDesignNotification({ ...item, whyNow: "Review Design canvas was updated" })).toBe(false);
});

it("marks only captured inbox IDs in one durable mutation without resolving the task", async () => {
  const f = fixture();
  await f.service.scheduler.tick();
  const receipt = f.service.snapshot().notifications[0]!;
  const action = { version: 1, type: "markRead", key: "old", ids: ["gone"] };
  expect((await f.service.mutate(action)).unreadCount).toBe(1);
  await f.service.mutate({ ...action, key: "visible", ids: [receipt.id] });
  expect(f.open().service.snapshot().unreadCount).toBe(0);
  expect(f.store.getItem(receipt.itemId!)?.state).toBe("proposed");
});
