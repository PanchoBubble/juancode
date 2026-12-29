import { afterEach, describe, expect, it } from "vitest";
import { mkdtempSync, rmSync, statSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { createHash } from "node:crypto";
import { DatabaseSync } from "node:sqlite";
import { AssistantStore } from "./assistant-store.ts";
import {
  sourceKey,
  type Memory,
  type SourceRecord,
  type AssistantItem,
  type Coverage,
} from "./assistant-types.ts";

const now = "2026-12-02T08:00:00.000Z";
const later = "2026-12-02T08:01:00.000Z";
const source: SourceRecord = {
  version: 1,
  sourceKind: "gmail",
  accountId: "owner",
  externalId: "email-1",
  revision: "r1",
  threadId: "thread",
  authorId: "owner",
  occurredAt: now,
  fetchedAt: now,
  uri: "https://example.test/email-1",
  text: "Prefers morning meetings",
  ownerAuthored: true,
};
const ref = {
  sourceKind: source.sourceKind,
  accountId: source.accountId,
  externalId: source.externalId,
  revision: source.revision,
};
const memory: Memory = {
  version: 1,
  id: "memory",
  assistantId: "assistant",
  kind: "preference",
  subject: "owner",
  predicate: "meeting time",
  value: "morning",
  scope: "work",
  confidence: 0.9,
  sourceRefs: [ref],
  observedAt: now,
  state: "active",
  ownerOverride: false,
};
const item: AssistantItem = {
  version: 1,
  id: "item",
  assistantId: "assistant",
  kind: "suggestion",
  state: "proposed",
  sourceRefs: [ref],
  whyNow: "Plan meetings",
  dueAt: null,
};
const coverage: Coverage = {
  version: 1,
  sourceKind: "gmail",
  accountId: "owner",
  scope: "inbox",
  status: "fixture",
  lastSuccessAt: now,
  coveredFrom: now,
  coveredTo: now,
  reason: null,
};
const stores = new Set<AssistantStore>();
const dirs: string[] = [];
afterEach(() => {
  for (const store of stores) store.close();
  stores.clear();
  for (const dir of dirs.splice(0)) rmSync(dir, { recursive: true, force: true });
});
function path() {
  const dir = mkdtempSync(join(tmpdir(), "assistant-store-"));
  dirs.push(dir);
  return join(dir, "private", "assistant.sqlite");
}
function make(file = path()) {
  const store = new AssistantStore(file);
  stores.add(store);
  store.ensureAssistant("assistant");
  return store;
}
function close(store: AssistantStore) {
  store.close();
  stores.delete(store);
}
function seed(store: AssistantStore) {
  store.putSource(source);
  store.putMemory(memory);
  store.putItem(item);
}
function checkpoint(store: AssistantStore) {
  store.createConversation("assistant", "conversation");
  store.appendMessage({
    version: 1,
    id: "message",
    conversationId: "conversation",
    role: "user",
    text: "hello",
    createdAt: now,
  });
  store.putCheckpoint({
    version: 1,
    conversationId: "conversation",
    throughMessageId: "message",
    summary: "summary",
    updatedAt: now,
  });
}
function schedule(store: AssistantStore) {
  store.putSchedule({
    version: 1,
    id: "schedule",
    assistantId: "assistant",
    kind: "brief",
    timezone: "Europe/London",
    expression: "0 8 * * *",
    enabled: true,
  });
  return store.putOccurrence({
    version: 1,
    id: "occurrence",
    scheduleId: "schedule",
    key: "2026-12-02",
    dueAt: now,
  });
}

describe("assistant SQLite contract", () => {
  it("reopens stable identity and insertion-ordered messages without relying on CLI IDs", () => {
    const file = path();
    let store = make(file);
    expect(store.ensureAssistant("assistant")).toBe("assistant");
    store.createConversation("assistant", "conversation");
    for (const [id, createdAt] of [
      ["second-by-time", later],
      ["first-by-time", now],
    ]) {
      store.appendMessage({
        version: 1,
        id: id!,
        conversationId: "conversation",
        role: "user",
        text: id!,
        createdAt: createdAt!,
      });
    }
    const ownerId = store.ensureAssistant();
    const messages = store.messages("conversation");
    store.appendMessage(messages[0]!);
    expect(() => store.appendMessage({ ...messages[0]!, text: "changed" })).toThrow(
      "different content",
    );
    close(store);
    store = make(file);
    expect(store.messages("conversation")).toEqual(messages);
    expect(store.ensureAssistant()).toBe(ownerId);
    expect(store.conversations("assistant")).toEqual(["conversation"]);
    expect(statSync(file).mode & 0o777).toBe(0o600);
    expect(statSync(join(file, "..")).mode & 0o777).toBe(0o700);
  });

  it("migrates an existing version-zero identity table without removing rows", () => {
    const file = path();
    const initial = make(file);
    close(initial);
    const db = new DatabaseSync(file);
    db.exec("PRAGMA user_version=0; INSERT INTO assistants VALUES ('old-assistant')");
    db.close();
    const store = make(file);
    expect(store.createConversation("old-assistant", "old-conversation")).toBe("old-conversation");
    close(store);
    const inspect = new DatabaseSync(file);
    try {
      expect(inspect.prepare("PRAGMA user_version").get()!.user_version).toBe(1);
    } finally {
      inspect.close();
    }
  });

  it("backfills triagedAt once so items proposed before triage stay the owner's tasks", () => {
    const file = path();
    const initial = make(file);
    seed(initial);
    close(initial);
    const db = new DatabaseSync(file);
    db.exec("DELETE FROM assistant_service_state WHERE key='triage-backfill'");
    db.close();
    const store = make(file);
    expect(store.items("assistant").find((i) => i.id === item.id)?.triagedAt).toBeTruthy();
    // Runs once: a proposal made after the backfill still lands in the inbox.
    store.putItem({ ...item, id: "fresh" });
    close(store);
    const reopened = make(file);
    expect(reopened.items("assistant").find((i) => i.id === "fresh")?.triagedAt).toBeUndefined();
  });

  it("purges the old telegram:* Today cards once at startup, leaving other items", () => {
    const file = path();
    const initial = make(file);
    initial.putItem({ ...item, id: "telegram:abc", sourceRefs: [] });
    initial.putItem({ ...item, id: "matter:keep", sourceRefs: [] });
    close(initial);
    const db = new DatabaseSync(file);
    db.exec("DELETE FROM assistant_service_state WHERE key='telegram-cards-purged'");
    db.close();
    const store = make(file);
    expect(store.items("assistant").map((i) => i.id)).toEqual(["matter:keep"]);
    store.putItem({ ...item, id: "telegram:new", sourceRefs: [] });
    close(store);
    expect(
      make(file)
        .items("assistant")
        .map((i) => i.id),
    ).toContain("telegram:new");
  });

  it("keeps the owner's tasks through blanket invalidation unless they cite erased evidence", () => {
    const store = make();
    seed(store);
    const task = { ...item, id: "task", sourceRefs: [], title: "Call Ana", triagedAt: now };
    store.putItem(task);
    store.putItem({ ...item, id: "cited-task", triagedAt: now });
    store.putSource({ ...source, externalId: "other", text: "unrelated" });
    store.putMemory({
      ...memory,
      id: "other",
      predicate: "x",
      sourceRefs: [{ ...ref, externalId: "other" }],
    });
    // An unrelated source deletion (a removed calendar event) must not wipe the task.
    store.retractSource({ ...ref, externalId: "other" });
    expect(store.getItem("task")).toMatchObject({ state: "proposed", title: "Call Ana" });
    expect(store.getItem("cited-task")).toMatchObject({ state: "proposed", whyNow: item.whyNow });
    expect(store.getItem(item.id)).toMatchObject({ state: "dismissed", whyNow: "" });
    store.retractSource(ref);
    expect(store.getItem("task")).toMatchObject({ state: "proposed", title: "Call Ana" });
    expect(store.getItem("cited-task")).toMatchObject({ state: "dismissed", whyNow: "" });
  });

  it("never blanks an owner task's title: invalidation, re-triage and rewrites keep it", () => {
    const store = make();
    seed(store);
    // Captured at creation: a task with only whyNow gets it as its title.
    store.putItem({ ...item, id: "task", triagedAt: now });
    expect(store.getItem("task")!.title).toBe(item.whyNow);
    store.invalidateMemoryEvidence(memory);
    expect(store.getItem("task")).toMatchObject({ state: "dismissed", title: item.whyNow });
    store.retractSource(ref);
    expect(store.getItem("task")!.title).toBe(item.whyNow);
    // A re-triage or sync rewrite that carries no text keeps the task's.
    store.putItem({ ...item, id: "task", whyNow: "", title: "", triagedAt: undefined });
    expect(store.getItem("task")).toMatchObject({ title: item.whyNow, triagedAt: now });
  });

  it("restores owner tasks wiped by earlier invalidation, once", () => {
    const file = path();
    const initial = make(file);
    const wiped = { ...item, id: "wiped", sourceRefs: [], whyNow: "", triagedAt: now };
    initial.putItem(wiped);
    close(initial);
    const db = new DatabaseSync(file);
    db.prepare("UPDATE items SET body=? WHERE id='wiped'").run(
      JSON.stringify({ ...wiped, state: "dismissed", invalidatedState: "proposed" }),
    );
    db.exec("DELETE FROM assistant_service_state WHERE key='triaged-invalidation-repair'");
    db.close();
    const store = make(file);
    const restored = store.getItem("wiped")!;
    expect(restored).toMatchObject({ state: "proposed", triagedAt: now });
    expect(restored.title).toBeTruthy();
    expect(restored.invalidatedState).toBeUndefined();
  });

  it("clearing an item deletes it for good: later writes of the same id are ignored", () => {
    const store = make();
    seed(store);
    store.putItem(item);
    store.clearItem(item.id);
    expect(store.getItem(item.id)).toBeUndefined();
    expect(store.items("assistant")).toHaveLength(0);
    store.putItem({ ...item, state: "proposed", whyNow: "A changed body" });
    expect(store.getItem(item.id)).toBeUndefined();
    expect(store.isCleared(item.id)).toBe(true);
  });

  it("turns existing dismissed rows into cleared ones, once, and keeps system invalidations", () => {
    const file = path();
    const initial = make(file);
    seed(initial);
    initial.putItem({ ...item, id: "owner-dismissed" });
    initial.putItem({ ...item, id: "invalidated" });
    close(initial);
    const db = new DatabaseSync(file);
    const set = (id: string, extra: object) =>
      db
        .prepare("UPDATE items SET body=json_patch(body,?) WHERE id=?")
        .run(JSON.stringify({ state: "dismissed", ...extra }), id);
    set("owner-dismissed", {});
    set("invalidated", { invalidatedState: "proposed" });
    db.exec("DELETE FROM assistant_service_state WHERE key='dismissed-items-cleared'");
    db.close();
    const store = make(file);
    expect(store.getItem("owner-dismissed")).toBeUndefined();
    expect(store.isCleared("owner-dismissed")).toBe(true);
    expect(store.getItem("invalidated")).toMatchObject({ state: "dismissed" });
    expect(store.isCleared("invalidated")).toBe(false);
  });

  it("opens a v1 database that predates cleared_items and clears its dismissed item", () => {
    const file = path();
    const initial = make(file);
    seed(initial);
    initial.putItem({ ...item, id: "owner-dismissed" });
    close(initial);
    const db = new DatabaseSync(file);
    db.prepare("UPDATE items SET body=json_patch(body,?) WHERE id=?").run(
      JSON.stringify({ state: "dismissed" }),
      "owner-dismissed",
    );
    db.exec(
      "DROP TABLE cleared_items; DELETE FROM assistant_service_state WHERE key='dismissed-items-cleared'",
    );
    db.close();
    const store = make(file);
    expect(store.getItem("owner-dismissed")).toBeUndefined();
    expect(store.isCleared("owner-dismissed")).toBe(true);
  });

  it("rejects a future schema without clearing data", () => {
    const file = path();
    const store = make(file);
    close(store);
    const db = new DatabaseSync(file);
    db.exec("PRAGMA user_version=99");
    db.close();
    expect(() => new AssistantStore(file)).toThrow("Unsupported assistant schema");
    const inspect = new DatabaseSync(file);
    try {
      expect(inspect.prepare("SELECT id FROM assistants").get()!.id).toBe("assistant");
    } finally {
      inspect.close();
    }
  });

  it("deduplicates immutable revisions, distinguishes accounts and persists page cursors atomically", () => {
    const store = make();
    store.ingest({ sources: [source], coverage, cursor: "page2" });
    expect(store.putSource({ ...source, text: "changed replay" }).text).toBe(source.text);
    store.putSource({ ...source, accountId: "other", text: "other account" });
    expect(store.getSource({ ...ref, accountId: "other" })!.text).toBe("other account");
    expect(store.sourceCursor("gmail", "owner", "inbox")).toBe("page2");
    expect(store.coverage()).toEqual([coverage]);
    expect(() =>
      store.ingest({
        sources: [{ ...source, revision: "r2" }],
        coverage: { ...coverage, version: 2 } as unknown as Coverage,
        cursor: "page3",
      }),
    ).toThrow();
    expect(store.getSource({ ...ref, revision: "r2" })).toBeUndefined();
    expect(store.sourceCursor("gmail", "owner", "inbox")).toBe("page2");
    expect(sourceKey({ ...ref, accountId: "a:b", externalId: "c" })).not.toBe(
      sourceKey({ ...ref, accountId: "a", externalId: "b:c" }),
    );
  });

  it("rejects dangling evidence and rolls back an entire extraction and checkpoint", () => {
    const store = make();
    store.putSource(source);
    checkpoint(store);
    expect(() =>
      store.transaction(() => {
        store.putMemory(memory);
        store.putCheckpoint({ ...store.getCheckpoint("conversation")!, summary: "new summary" });
        store.putItem({ ...item, sourceRefs: [{ ...ref, revision: "missing" }] });
      }),
    ).toThrow(/FOREIGN KEY/);
    expect(store.getMemory(memory.id)).toBeUndefined();
    expect(store.getItem(item.id)).toBeUndefined();
    expect(store.getCheckpoint("conversation")!.summary).toBe("summary");
    store.putMemory(memory);
    expect(() =>
      store.putMemory({
        ...memory,
        value: "broken",
        sourceRefs: [{ ...ref, revision: "missing" }],
      }),
    ).toThrow();
    expect(store.getMemory(memory.id)).toEqual(memory);
  });

  it("checks assistant and conversation ownership, preserves briefs on invalid updates", () => {
    const store = make();
    seed(store);
    checkpoint(store);
    const brief = {
      version: 1 as const,
      id: "brief",
      assistantId: "assistant",
      localDate: "2026-12-02",
      timezone: "Europe/London",
      generatedAt: now,
      coverage: [coverage],
      itemIds: [item.id],
    };
    store.putBrief(brief);
    expect(() => store.putBrief({ ...brief, itemIds: [item.id, "missing"] })).toThrow();
    expect(store.getBrief("brief")).toEqual(brief);
    store.ensureAssistant("other");
    store.createConversation("other", "other-conversation");
    expect(() => store.putItem({ ...item, assistantId: "other" })).toThrow("another assistant");
    expect(() =>
      store.putCheckpoint({
        ...store.getCheckpoint("conversation")!,
        conversationId: "other-conversation",
      }),
    ).toThrow("another conversation");
    expect(() =>
      store.putSchedule({
        version: 1,
        id: "bad",
        assistantId: "assistant",
        kind: "brief",
        expression: "0 8 * * *",
        enabled: true,
        timezone: "Not/AZone",
      }),
    ).toThrow();
  });

  it.each(["correction", "forget", "permission", "delete"])(
    "%s erases the private question text the deleted chat left, and keeps the rest",
    (change) => {
      const store = make();
      seed(store);
      checkpoint(store);
      const question = (id: string, sourceRefs: (typeof ref)[]) => ({
        id,
        text: `${id}?`,
        textHash: id,
        sourceRefs,
        memories: [],
      });
      store.putPendingQuestions("conversation", [question("safe", []), question("private", [ref])]);
      if (change === "correction") store.correctMemory(memory.id, "evening", later);
      if (change === "forget") store.forgetMemory(memory.id);
      if (change === "permission") store.putCoverage({ ...coverage, status: "unauthorized" });
      if (change === "delete")
        store.putSource({ ...source, revision: "r2", fetchedAt: later, deleted: true, text: "" });
      expect(store.pendingQuestions("conversation").map((q) => [q.id, q.text])).toEqual([
        ["safe", "safe?"],
        ["private", null],
      ]);
      expect(store.getCheckpoint("conversation")).toBeUndefined();
      expect(store.messages("conversation").map((m) => m.text)).toEqual(["hello"]);
    },
  );

  it("opens a store the deleted chat used without touching its messages or turn state", () => {
    const file = path();
    const old = make(file);
    checkpoint(old);
    close(old);
    const rows = (db: DatabaseSync) =>
      ["messages", "assistant_generations"].map((t) => db.prepare(`SELECT * FROM ${t}`).all());
    const db = new DatabaseSync(file);
    db.exec(`CREATE TABLE assistant_generations (
      id TEXT PRIMARY KEY REFERENCES conversations(id), body TEXT NOT NULL
    ); INSERT INTO assistant_generations VALUES ('conversation','{"turnId":"cut-off"}');`);
    const before = rows(db);
    db.close();
    const store = make(file);
    expect(store.messages("conversation").map((m) => m.text)).toEqual(["hello"]);
    close(store);
    const after = new DatabaseSync(file);
    expect(rows(after)).toEqual(before);
    after.close();
  });

  it("keeps owner corrections across restart and invalidates derived context atomically", () => {
    const file = path();
    let store = make(file);
    seed(store);
    checkpoint(store);
    expect(() =>
      store.transaction(() => {
        store.correctMemory(memory.id, "evening", later);
        throw new Error("fail");
      }),
    ).toThrow("fail");
    expect(store.getMemory(memory.id)).toEqual(memory);
    expect(store.getCheckpoint("conversation")).toBeDefined();
    store.putItem({
      ...item,
      id: "dispatched-item",
      state: "dispatched",
      dispatchId: "existing-dispatch",
    });
    store.correctMemory(memory.id, "afternoon", later);
    close(store);
    store = make(file);
    expect(store.getMemory(memory.id)).toMatchObject({ value: "afternoon", ownerOverride: true });
    expect(store.getCheckpoint("conversation")).toBeUndefined();
    expect(store.getItem("dispatched-item")).toMatchObject({
      state: "dispatched",
      dispatchId: "existing-dispatch",
    });
    expect(store.getItem(item.id)).toMatchObject({ state: "dismissed", whyNow: "" });
    expect(() => store.putMemory(memory)).toThrow("cannot be overwritten");
  });

  it("lifts legacy purge suppression keys that have no tombstone, keeps owner forgets", () => {
    const file = path();
    const initial = make(file);
    seed(initial);
    const plain = { ...source, externalId: "plain", text: "Lunch on Friday" };
    initial.putSource(plain);
    initial.forgetMemory(memory.id); // owner forget: key + tombstone on email-1
    close(initial);
    // What a pre-79n2.1 purge left on a record with no derived memory: blank text + its key.
    const db = new DatabaseSync(file);
    const key = createHash("sha256")
      .update(JSON.stringify(["gmail", "owner", "plain"]))
      .digest("hex");
    db.prepare("INSERT INTO forgotten_keys(id) VALUES (?)").run(key);
    db.prepare("UPDATE sources SET body=json_set(body,'$.text','') WHERE id=?").run(
      sourceKey(plain),
    );
    db.exec("DELETE FROM assistant_service_state WHERE key='legacy-purge-keys-lifted'");
    db.close();
    const store = make(file);
    expect(store.isSuppressed(plain)).toBe(false);
    expect(store.putSource(plain).text).toBe(plain.text);
    expect(store.isSuppressed(source)).toBe(true);
    expect(store.putSource(source).text).toBe("");
  });

  it("atomically forgets shared evidence, purges revisions and suppresses re-extraction", () => {
    const file = path();
    let store = make(file);
    seed(store);
    checkpoint(store);
    store.putSource({ ...source, revision: "r2", text: "new revision" });
    store.putMemory({
      ...memory,
      id: "shared",
      predicate: "other fact",
      sourceRefs: [{ ...ref, revision: "r2" }],
    });
    store.enqueueExtraction(ref);
    expect(() =>
      store.transaction(() => {
        store.forgetMemory(memory.id);
        throw new Error("fail");
      }),
    ).toThrow("fail");
    expect(store.getSource(ref)!.text).toBe(source.text);
    expect(store.memories("assistant")).toHaveLength(2);
    store.forgetMemory(memory.id);
    store.forgetMemory(memory.id);
    close(store);
    store = make(file);
    expect(store.memories("assistant")).toEqual([]);
    expect(store.getMemory(memory.id)).toMatchObject({
      state: "forgotten",
      value: "",
      subject: "forgotten",
    });
    expect(store.getSource(ref)!.text).toBe("");
    expect(store.getSource({ ...ref, revision: "r2" })!.text).toBe("");
    expect(store.putSource({ ...source, revision: "r3" }).text).toBe("");
    expect(() => store.putMemory({ ...memory, id: "resurrected" })).toThrow("forgotten");
    expect(() => store.putItem({ ...item, id: "resurrected-item" })).toThrow("forgotten");
    expect(() => store.enqueueExtraction({ ...ref, revision: "r3" })).toThrow("Forgotten");
    expect(store.leaseJob("extraction", later, 1000)).toBeUndefined();
  });

  it("deduplicates occurrences and outbox, respects due time and fences expired workers across handles", () => {
    const file = path();
    const store = make(file);
    const other = make(file);
    const occurrence = schedule(store);
    expect(store.putOccurrence({ ...occurrence, id: "duplicate" })).toEqual(occurrence);
    expect(store.leaseJob("occurrence", "2026-12-02T07:59:00Z", 1000)).toBeUndefined();
    const first = store.leaseJob("occurrence", now, 1000)!;
    expect(first.targetId).toBe(occurrence.id);
    expect(other.leaseJob("occurrence", now, 1000)).toBeUndefined();
    const second = other.leaseJob("occurrence", later, 1000)!;
    expect(second.id).toBe(first.id);
    expect(second.token).not.toBe(first.token);
    expect(() => store.completeJob(first.id, first.token, later, () => {})).toThrow("lease");
    const entry = {
      version: 1 as const,
      id: "outbox",
      occurrenceId: occurrence.id,
      key: "reminder1",
      text: "Reminder available",
    };
    expect(() =>
      other.completeJob(second.id, second.token, later, () => {
        other.putOutbox(entry);
        throw new Error("fail");
      }),
    ).toThrow("fail");
    expect(store.getOutbox(entry.id)).toBeUndefined();
    other.completeJob(second.id, second.token, later, () => other.putOutbox(entry));
    expect(store.putOutbox({ ...entry, id: "duplicate" })).toEqual(entry);
    expect(() => store.putOutbox({ ...entry, text: "different" })).toThrow("different content");
    expect(store.leaseJob("occurrence", later, 1000)).toBeUndefined();
    const delivery = store.leaseJob("outbox", later, 1000)!;
    store.completeJob(delivery.id, delivery.token, later, () => {});
    expect(other.leaseJob("outbox", later, 1000)).toBeUndefined();
    expect(() => store.leaseJob("outbox", now, -1)).toThrow("Invalid");
  });

  it("requires an exact persisted confirmation before recording a dispatch, with idempotent action keys", () => {
    const store = make();
    seed(store);
    expect(() => store.recordDispatch("action", "dispatch")).toThrow("not confirmed");
    const action = {
      version: 1 as const,
      id: "confirmation",
      assistantId: "assistant",
      itemId: item.id,
      key: "action",
      payload: { prompt: "Build the report", cwd: "/project" },
      confirmedAt: now,
    };
    store.confirmAction(action);
    expect(store.confirmAction({ ...action, id: "retry" })).toEqual(action);
    expect(() => store.confirmAction({ ...action, payload: { prompt: "something else" } })).toThrow(
      "different payload",
    );
    expect(() =>
      store.confirmAction({ ...action, payload: { bad: undefined } } as unknown as typeof action),
    ).toThrow();
    store.recordDispatch("action", "dispatch");
    store.recordDispatch("action", "dispatch");
    expect(store.getAction("action")!.dispatchId).toBe("dispatch");
    expect(store.getItem(item.id)).toMatchObject({ state: "dispatched", dispatchId: "dispatch" });
    expect(() => store.recordDispatch("action", "another-dispatch")).toThrow("already dispatched");
  });

  it("rejects malformed input and async transactions without destroying existing rows", () => {
    const store = make();
    seed(store);
    expect(() => store.putSource({ ...source, version: 2 } as unknown as SourceRecord)).toThrow();
    expect(() => store.putMemory({ ...memory, confidence: NaN })).toThrow();
    expect(() =>
      store.transaction(() => {
        store.putItem({ ...item, id: "rolled-back" });
        return Promise.resolve();
      }),
    ).toThrow("synchronous");
    expect(store.getItem("rolled-back")).toBeUndefined();
    expect(store.getMemory(memory.id)).toEqual(memory);
    close(store);
    expect(() => store.putSource(source)).toThrow();
  });
});
