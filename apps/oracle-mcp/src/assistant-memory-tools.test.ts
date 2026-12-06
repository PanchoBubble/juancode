import { afterEach, expect, test } from "vitest";
import { memoryFind, memoryForget, memoryList, memorySave } from "./assistant-memory-tools.ts";
import { AssistantService } from "./assistant-service.ts";
import { AssistantStore } from "./assistant-store.ts";

let cleanup: (() => Promise<void>) | undefined;
afterEach(async () => cleanup?.());

test("agent memory: save upserts, a new lookup finds it, forget sticks", async () => {
  const store = new AssistantStore(":memory:");
  const service = new AssistantService(store, {});
  cleanup = async () => {
    await service.stop();
    store.close();
  };
  const fact = { area: "preferences" as const, subject: "Flight time", value: "morning flights" };
  memorySave(service, { ...fact, quote: "remember I prefer morning flights" });
  const saved = memorySave(service, { ...fact, value: "early morning flights" });
  expect(memoryList(service)).toHaveLength(1);
  const [found] = memoryFind(service, { query: "which flights?" });
  expect(found).toMatchObject({ id: saved.id, value: "early morning flights", status: "stated" });

  memoryForget(service, saved.id);
  expect(store.getMemory(saved.id)).toMatchObject({ state: "forgotten", value: "" });
  expect(store.getMemory(saved.id)?.quote).toBeUndefined();
  expect(memoryFind(service, { query: "flights" })).toEqual([]);
  expect(() => memorySave(service, fact)).toThrow(/forget/);
  expect(memoryList(service)).toEqual([]);
});

test("agent memory: a forgotten memory comes back only when the owner states it again, and stays editable", () => {
  const store = new AssistantStore(":memory:");
  const service = new AssistantService(store, {});
  cleanup = async () => {
    await service.stop();
    store.close();
  };
  const fact = { area: "people" as const, subject: "Ana", value: "my sister" };
  const { id } = memorySave(service, { ...fact, quote: "Ana is my sister" });
  memoryForget(service, id);
  expect(() => memorySave(service, fact)).toThrow(/quote/);
  const back = memorySave(service, { ...fact, quote: "actually remember Ana is my sister" });
  expect(back).toMatchObject({ id, status: "stated", value: "my sister" });
  expect(memorySave(service, { ...fact, value: "my older sister" }).value).toBe("my older sister");
  expect(memoryFind(service, { query: "ana" })).toHaveLength(1);
});
