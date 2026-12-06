import { afterEach, expect, test } from "vitest";
import { AssistantService } from "./assistant-service.ts";
import { AssistantStore } from "./assistant-store.ts";
import { todayItemDone, todayItems } from "./today-tools.ts";

const opened: { store: AssistantStore; service: AssistantService }[] = [];
afterEach(async () => {
  for (const { store, service } of opened.splice(0)) {
    await service.stop();
    store.close();
  }
});

function setup() {
  const store = new AssistantStore(":memory:");
  const service = new AssistantService(store, {});
  opened.push({ store, service });
  const base = { version: 1 as const, assistantId: "owner", sourceRefs: [], dueAt: null };
  store.putItem({
    ...base,
    id: "open",
    kind: "reminder",
    state: "proposed",
    whyNow: "Reply to Ana",
  });
  store.putItem({ ...base, id: "gone", kind: "suggestion", state: "dismissed", whyNow: "Old" });
  return service;
}

test("an agent marks an open Today item done through the service", async () => {
  const service = setup();
  expect(todayItems(service).map((i) => i.id)).toEqual(["open"]);
  expect(await todayItemDone(service, "open")).toBe("Marked done");
  expect(service.snapshot().items.find((i) => i.id === "open")?.state).toBe("completed");
  expect(todayItems(service)).toEqual([]);
});

test("done never regresses a closed item and rejects an unknown id", async () => {
  const service = setup();
  expect(await todayItemDone(service, "gone")).toBe("Already dismissed; unchanged");
  expect(service.snapshot().items.find((i) => i.id === "gone")?.state).toBe("dismissed");
  await expect(todayItemDone(service, "nope")).rejects.toThrow("No Today item nope");
});

test("Do it accepts a card once and an unclaimed one returns to To do", async () => {
  const store = new AssistantStore(":memory:");
  let clock = "2026-12-06T10:00:00.000Z";
  const service = new AssistantService(store, { now: () => clock });
  opened.push({ store, service });
  store.putItem({
    version: 1,
    assistantId: "owner",
    sourceRefs: [],
    dueAt: null,
    id: "c",
    kind: "suggestion",
    state: "proposed",
    whyNow: "Reply",
  });
  const start = () =>
    service.mutate({
      version: 1,
      key: crypto.randomUUID(),
      type: "item",
      itemId: "c",
      action: "start",
    });
  const state = () => service.snapshot().items.find((i) => i.id === "c");
  await start();
  expect(state()?.state).toBe("accepted");
  clock = "2026-12-06T10:20:00.000Z";
  await start(); // a repeat start must not push the timeout out
  expect(state()?.state).toBe("accepted");
  clock = "2026-12-06T10:31:00.000Z";
  expect(state()?.state).toBe("proposed");
});
