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
  store.putItem({ ...base, id: "open", kind: "reminder", state: "proposed", whyNow: "Reply to Ana" });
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
