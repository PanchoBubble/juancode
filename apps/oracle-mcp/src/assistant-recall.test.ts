import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, expect, test } from "vitest";
import { memoryForget, memorySave } from "./assistant-memory-tools.ts";
import { exportMemoryMd, recallForPrompt } from "./assistant-recall.ts";
import { AssistantService } from "./assistant-service.ts";
import { AssistantStore } from "./assistant-store.ts";

let cleanup: (() => Promise<void>) | undefined;
afterEach(async () => cleanup?.());

test("recall: a related prompt gets the memory, an unrelated one nothing; MEMORY.md follows save and forget", async () => {
  const dir = mkdtempSync(join(tmpdir(), "recall-"));
  const store = new AssistantStore(":memory:");
  const service = new AssistantService(store, {});
  cleanup = async () => {
    await service.stop();
    store.close();
    rmSync(dir, { recursive: true, force: true });
  };
  const { id } = memorySave(service, {
    area: "preferences",
    subject: "flight time",
    value: "prefers morning flights",
    quote: "I like morning flights",
  });

  const out = recallForPrompt(service, "Book me a flight to Lisbon next week") as {
    hookSpecificOutput?: { additionalContext: string };
  };
  expect(out.hookSpecificOutput?.additionalContext).toContain("prefers morning flights");
  expect(out.hookSpecificOutput!.additionalContext.length).toBeLessThanOrEqual(1500);
  expect(recallForPrompt(service, "What's the weather today?")).toEqual({});

  const file = join(dir, "MEMORY.md");
  exportMemoryMd(service, file);
  expect(readFileSync(file, "utf8")).toMatch(
    /## preferences\n\n- flight time: prefers morning flights \(stated\)/,
  );
  memoryForget(service, id);
  exportMemoryMd(service, file);
  expect(readFileSync(file, "utf8")).not.toContain("morning");
});

test("recall: whole words only (art is not party), plurals match, subject hits outrank value hits", async () => {
  const store = new AssistantStore(":memory:");
  const service = new AssistantService(store, {});
  cleanup = async () => {
    await service.stop();
    store.close();
  };
  memorySave(service, {
    area: "about",
    subject: "birthday",
    value: "likes a big party",
    quote: "big party",
  });
  memorySave(service, {
    area: "preferences",
    subject: "flights",
    value: "window seat",
    quote: "window seat",
  });
  memorySave(service, {
    area: "about",
    subject: "seat",
    value: "booked a flight once",
    quote: "booked a flight once",
  });

  expect(recallForPrompt(service, "show me some art")).toEqual({});
  const ctx = (
    recallForPrompt(service, "which flight?") as {
      hookSpecificOutput: { additionalContext: string };
    }
  ).hookSpecificOutput.additionalContext;
  expect(ctx.indexOf("window seat")).toBeGreaterThan(0);
  expect(ctx.indexOf("window seat")).toBeLessThan(ctx.indexOf("booked a flight"));
  // a long prompt with only a value-level hit is not relevant enough
  expect(recallForPrompt(service, "plan the party menu decorations schedule guests")).toEqual({});
});
