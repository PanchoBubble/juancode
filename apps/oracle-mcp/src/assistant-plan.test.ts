import { afterEach, describe, expect, it, vi } from "vitest";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { AssistantStore } from "./assistant-store.ts";
import { AssistantPlan, briefText } from "./assistant-plan.ts";
import { AssistantScheduler } from "./assistant-scheduler.ts";
import { threadKey } from "./assistant-memory.ts";
import {
  ASSISTANT_RUN_LIMITS,
  createFakeAssistantGenerator,
  type generateAssistant,
  type AssistantGenerationRequest,
} from "./assistant-runner.ts";
import { sourceKey, type SourceRecord, type Memory } from "./assistant-types.ts";

const time = "2026-12-02T08:00:00.000Z";
// Kinds these fixtures configure no source for.
const unconfigured = ["calendar", "github", "beads"];
const stores: AssistantStore[] = [];
afterEach(() => {
  vi.restoreAllMocks();
  stores.splice(0).forEach((s) => s.close());
});
const work = "https://example.com/projects/synthetic-lantern";
const request = (day = 2) => ({
  occurrenceId: `day-${day}`,
  assistantId: "owner",
  localDate: `2026-12-${String(day).padStart(2, "0")}`,
  timezone: "UTC",
  dueAt: time,
  late: false,
  signal: new AbortController().signal,
});
function fixture(path = ":memory:") {
  const store = new AssistantStore(path);
  stores.push(store);
  store.ensureAssistant("owner");
  store.ensureAssistant("other");
  const sources: SourceRecord[] = (["chat", "gmail", "slack", "call"] as const).map(
    (sourceKind) => ({
      version: 1,
      sourceKind,
      accountId: "synthetic",
      externalId: sourceKind,
      revision: "r1",
      threadId: sourceKind + "-thread",
      authorId: "owner",
      occurredAt: time,
      fetchedAt: time,
      uri: `https://example.com/synthetic/${sourceKind}`,
      text:
        sourceKind === "chat"
          ? "I prefer reviewing the risk list before email."
          : sourceKind === "call"
            ? "Mixed authorship; deadline unknown; risk review pending."
            : "Lantern risk review before launch; conflicting launch dates.",
      ownerAuthored: sourceKind === "chat",
    }),
  );
  const coverageScopes = sources.map((s) => ({
    sourceKind: s.sourceKind,
    accountId: s.accountId,
    scope: s.threadId,
  }));
  for (const source of sources) store.putSource(source);
  for (const scope of coverageScopes)
    store.putCoverage({
      version: 1,
      ...scope,
      status: "fixture",
      lastSuccessAt: time,
      coveredFrom: time,
      coveredTo: time,
      reason: "Synthetic only",
    });
  const memory: Memory = {
    version: 1,
    id: "priority",
    assistantId: "owner",
    kind: "preference",
    subject: "owner",
    predicate: "morning_priority",
    value: "Review risk list before email",
    scope: work,
    confidence: 0.95,
    sourceRefs: [
      {
        sourceKind: sources[0]!.sourceKind,
        accountId: sources[0]!.accountId,
        externalId: sources[0]!.externalId,
        revision: sources[0]!.revision,
      },
    ],
    observedAt: time,
    state: "active",
    ownerOverride: false,
  };
  store.putMemory(memory);
  const response = {
    version: 1,
    suggestions: [
      {
        workRef: work,
        whyNow: "Your risk-first preference makes the pending Lantern review the first step.",
        nextSteps: [
          "Review the risk list locally",
          "Prepare questions about conflicting launch dates",
        ],
        uncertainty: "Launch date conflicts; call deadline and authorship unknown.",
        memoryIds: [memory.id],
        evidenceIds: [sources[0]!],
      },
    ],
  };
  // JSON output cites exact SourceRef fields, never whole records.
  const citation = ({ sourceKind, accountId, externalId, revision }: SourceRecord) => ({
    sourceKind,
    accountId,
    externalId,
    revision,
  });
  const output = {
    ...response,
    suggestions: response.suggestions.map((s) => ({
      ...s,
      evidenceIds: s.evidenceIds.map(citation),
    })),
  };
  const options = {
    assistantId: "owner",
    threadScopes: Object.fromEntries(sources.map((s) => [threadKey(s), work])),
    coverageScopes,
    now: () => time,
  };
  const plan = (generate = createFakeAssistantGenerator(output)) =>
    new AssistantPlan(store, { ...options, generate });
  return { store, sources, memory, output, options, plan };
}

it("generates one personalized ordered item with all four synthetic sources; persists before returning and replays deterministically", async () => {
  const f = fixture();
  const a = await f.plan().refresh(request());
  const other = fixture();
  const b = await other.plan().refresh(request());
  expect(a).toEqual(b);
  expect(a.brief.itemIds).toHaveLength(1);
  const item = f.store.getItem(a.brief.itemIds[0]!)!;
  expect(item.sourceRefs.map((r) => r.sourceKind).sort()).toEqual([
    "call",
    "chat",
    "gmail",
    "slack",
  ]);
  expect(item.whyNow).toContain("risk-first");
  expect(item.whyNow).toContain("1. Review the risk list locally 2. Prepare questions");
  expect(item.whyNow).toContain("deadline and authorship unknown");
  expect(f.store.getBrief(request().occurrenceId)).toEqual(a.brief);
  expect((await f.plan().refresh(request())).brief).toEqual(a.brief);
  expect(f.store.items("owner")).toHaveLength(1);
  expect(f.store.actions("owner")).toEqual([]);
  expect(f.store.schedules("owner")).toEqual([]);
});

it.each(["dismissed", "snoozed", "completed", "accepted"] as const)(
  "deduplicates across days and preserves %s and snooze deadline",
  async (state) => {
    const f = fixture();
    const first = await f.plan().refresh(request());
    const old = f.store.getItem(first.brief.itemIds[0]!)!;
    f.store.putItem({ ...old, state, dueAt: "2026-12-05T08:00:00Z" });
    const next = await f.plan().refresh(request(3));
    const item = f.store.items("owner")[0]!;
    expect(item.id).toBe(old.id);
    expect(item.state).toBe(state);
    expect(item.dueAt).toBe("2026-12-05T08:00:00Z");
    expect(next.brief.itemIds).toEqual(state === "accepted" ? [old.id] : []);
  },
);

it("labels changed evidence as an update on the same stable item, without relabeling a repeat", async () => {
  const f = fixture();
  const first = await f.plan().refresh(request());
  const output = structuredClone(f.output);
  output.suggestions[0]!.whyNow = "Your priority is unchanged; new review details arrived.";
  await f.plan(createFakeAssistantGenerator(output)).refresh(request(3));
  expect(f.store.items("owner")).toHaveLength(1);
  expect(f.store.getItem(first.brief.itemIds[0]!)!.whyNow).toMatch(/^Update: /);
  const text = f.store.items("owner")[0]!.whyNow;
  await f.plan(createFakeAssistantGenerator(output)).refresh(request(4));
  expect(f.store.items("owner")[0]!.whyNow).toBe(text);
});

it("isolates assistants and explicit source scopes even in a shared store", async () => {
  const f = fixture();
  const privateSource = {
    ...f.sources[0]!,
    externalId: "private",
    threadId: "private",
    text: "PRIVATE OTHER ASSISTANT",
  };
  f.store.putSource(privateSource);
  f.store.putMemory({
    ...f.memory,
    id: "private-memory",
    assistantId: "other",
    value: "PRIVATE OTHER MEMORY",
  });
  let input = "";
  const fake = createFakeAssistantGenerator(f.output);
  const generate: typeof generateAssistant = async (req, schema, opts) => {
    input = JSON.stringify(req);
    return fake(req, schema, opts);
  };
  await f.plan(generate).refresh(request());
  expect(input).not.toContain("PRIVATE OTHER");
  expect(f.store.items("other")).toEqual([]);
  await expect(f.plan().generate({ ...request(3), assistantId: "other" })).rejects.toThrow(
    "Wrong plan assistant",
  );
});

it("asks the planner for the long generation cap, which the scheduler's timer outlasts", async () => {
  const f = fixture();
  let timeoutMs: number | undefined;
  const fake = createFakeAssistantGenerator(f.output);
  await f
    .plan((req, schema, opts) => {
      timeoutMs = opts?.timeoutMs;
      return fake(req, schema, opts);
    })
    .refresh(request());
  expect(timeoutMs).toBe(ASSISTANT_RUN_LIMITS.maxTimeoutMs);
});

it("preserves denied/partial/missing/empty coverage and excludes denied evidence", async () => {
  const f = fixture();
  for (const c of f.store.coverage()) {
    if (c.sourceKind === "call")
      f.store.putCoverage({
        ...c,
        status: "partial",
        coveredFrom: null,
        coveredTo: null,
        reason: "Selected notes only; unknown time range",
      });
    if (c.sourceKind === "slack")
      f.store.putCoverage({ ...c, status: "unauthorized", reason: "Revoked" });
  }
  f.store.putCoverage({
    version: 1,
    sourceKind: "gmail",
    accountId: "empty",
    scope: "empty",
    status: "ok",
    lastSuccessAt: time,
    coveredFrom: time,
    coveredTo: time,
    reason: null,
  });
  const plan = new AssistantPlan(f.store, {
    ...f.options,
    coverageScopes: [
      ...f.options.coverageScopes,
      { sourceKind: "gmail", accountId: "empty", scope: "empty" },
      { sourceKind: "gmail", accountId: "missing", scope: "missing" },
    ],
    generate: createFakeAssistantGenerator(f.output),
    now: () => time,
  });
  const result = await plan.refresh(request());
  expect(result.items![0]!.sourceRefs.some((r) => r.sourceKind === "slack")).toBe(false);
  expect(result.items![0]!.whyNow).toContain("call: partial");
  expect(result.brief.coverage.find((c) => c.accountId === "empty")?.status).toBe("ok");
  expect(result.brief.coverage.find((c) => c.accountId === "missing")?.status).toBe("unavailable");
  expect(result.brief.coverage.find((c) => c.sourceKind === "call")?.coveredFrom).toBeNull();
});

it.each(["citation", "work", "duplicate", "memory"])(
  "drops a %s the evidence does not back instead of failing the brief",
  async (kind) => {
    const f = fixture();
    const output = structuredClone(f.output);
    const suggestion = output.suggestions[0]!;
    if (kind === "citation")
      suggestion.evidenceIds = [{ ...suggestion.evidenceIds[0]!, externalId: "fabricated" }];
    if (kind === "work") suggestion.workRef = "invented-work";
    if (kind === "duplicate") output.suggestions.push(suggestion);
    if (kind === "memory") suggestion.memoryIds = ["other-owner-memory"];
    const result = await f.plan(createFakeAssistantGenerator(output)).refresh(request());
    expect(result.brief.itemIds).toHaveLength(["citation", "work"].includes(kind) ? 0 : 1);
    expect(f.store.actions("owner")).toEqual([]);
  },
);

it.each(["action"])("rejects invalid %s output and preserves last brief as stale", async (kind) => {
  const f = fixture();
  const previous = await f.plan().refresh(request());
  const output = structuredClone(f.output);
  const suggestion = output.suggestions[0]!;
  if (kind === "citation") suggestion.evidenceIds[0]!.externalId = "fabricated";
  if (kind === "memory") suggestion.memoryIds = ["other-owner-memory"];
  if (kind === "action") Object.assign(suggestion, { dispatch: { command: "send something" } });
  if (kind === "duplicate") output.suggestions.push(suggestion);
  if (kind === "work") suggestion.workRef = "invented-work";
  await expect(f.plan(createFakeAssistantGenerator(output)).refresh(request(3))).rejects.toThrow();
  expect(f.store.getBrief("day-3")).toBeUndefined();
  const retained = f.store.getBrief(previous.brief.id)!;
  expect(retained.itemIds).toEqual(previous.brief.itemIds);
  expect(
    retained.coverage
      .filter((c) => !unconfigured.includes(c.sourceKind))
      .every((c) => c.status === "stale"),
  ).toBe(true);
  expect(retained.coverage).toContainEqual(
    expect.objectContaining({ sourceKind: "calendar", status: "unavailable" }),
  );
  expect(f.store.items("owner")).toHaveLength(1);
  expect(f.store.actions("owner")).toEqual([]);
});

it("correction and forget invalidate derived text and alter the next bounded plan without original text reappearing", async () => {
  const f = fixture();
  await f.plan().refresh(request());
  f.store.correctMemory(f.memory.id, "Prepare questions before risk review", time);
  expect(f.store.getBrief("day-2")).toBeUndefined();
  expect(f.store.items("owner")[0]!.whyNow).toBe("");
  let input = "";
  const output = structuredClone(f.output);
  output.suggestions[0]!.whyNow = "Your corrected priority is preparing questions first.";
  output.suggestions[0]!.nextSteps = ["Prepare questions locally"];
  const fake = createFakeAssistantGenerator(output);
  const generate: typeof generateAssistant = async (req, schema, opts) => {
    input = JSON.stringify(req);
    return fake(req, schema, opts);
  };
  const corrected = await f.plan(generate).refresh(request(3));
  expect(corrected.brief.itemIds).toEqual([f.store.items("owner")[0]!.id]);
  expect(input).toContain("Prepare questions before risk review");
  expect(input).not.toContain("I prefer reviewing the risk list before email");
  expect(f.store.items("owner")[0]!.whyNow).toContain("corrected priority");
  f.store.forgetMemory(f.memory.id);
  input = "";
  const empty = createFakeAssistantGenerator({ version: 1, suggestions: [] });
  const emptyGenerator: typeof generateAssistant = async (req, schema, opts) => {
    input = JSON.stringify(req);
    return empty(req, schema, opts);
  };
  const next = await f.plan(emptyGenerator).refresh(request(4));
  expect(next.brief.itemIds).toEqual([]);
  expect(input).not.toContain("Prepare questions before risk review");
  expect(input).not.toContain("I prefer reviewing");
  expect(f.store.items("owner")[0]!.whyNow).toBe("");
});

it("fences correction or permission changes during generation and forwards cancellation", async () => {
  const f = fixture();
  let observed: AbortSignal | undefined;
  const fake = createFakeAssistantGenerator(f.output);
  const generator: typeof generateAssistant = async (req, schema, opts) => {
    observed = opts?.signal;
    const c = f.store.coverage().find((c) => c.sourceKind === "call")!;
    f.store.putCoverage({ ...c, status: "unauthorized" });
    return fake(req, schema, opts);
  };
  const req = request();
  await expect(f.plan(generator).refresh(req)).rejects.toThrow("Plan evidence changed");
  expect(observed).toBe(req.signal);
  expect(f.store.briefs("owner")).toEqual([]);
  const controller = new AbortController();
  controller.abort();
  await expect(f.plan().generate({ ...request(), signal: controller.signal })).rejects.toThrow();
});

it("wires the injectable scheduler contract using only a synthetic clock and commits one brief/outbox", async () => {
  const f = fixture();
  const scheduler = new AssistantScheduler(
    f.store,
    "owner",
    f.plan().generate,
    () => new Date(time),
  );
  scheduler.configure({
    version: 1,
    id: "fixture-schedule",
    assistantId: "owner",
    kind: "brief",
    timezone: "UTC",
    expression: "0 8 * * *",
    enabled: true,
  });
  await scheduler.tick();
  await scheduler.tick();
  const briefs = f.store.briefs("owner");
  expect(briefs).toHaveLength(1);
  expect(briefs[0]!.itemIds).toHaveLength(1);
  expect(scheduler.deliverableOutbox()).toHaveLength(1);
  expect(f.store.actions("owner")).toEqual([]);
});

it("rejects superseded/deleted revisions and keeps uncertain memories explicitly qualified", async () => {
  const f = fixture();
  const deleted = {
    ...f.sources[3]!,
    revision: "r2",
    fetchedAt: "2026-12-02T08:01:00Z",
    deleted: true,
    text: "",
  };
  f.store.putSource(deleted);
  f.store.putMemory({ ...f.memory, state: "uncertain" });
  const result = await f.plan().refresh(request());
  expect(result.items![0]!.sourceRefs.map(sourceKey)).not.toContain(sourceKey(f.sources[3]!));
  expect(result.items![0]!.whyNow).toContain("conflicting or uncertain memory");
});

it("consumes the repository's existing four-source bounded fixtures without claiming live coverage", async () => {
  const { loadAssistantFixtureAdapters } = await import("./assistant-sources.ts");
  const f = fixture();
  const adapters = await loadAssistantFixtureAdapters();
  const records: SourceRecord[] = [];
  const coverageScopes = [];
  for (const adapter of adapters) {
    const page = await adapter.readPage({ limit: 100 });
    for (const s of page.records) {
      f.store.putSource(s);
      records.push(s);
    }
    f.store.putCoverage(page.coverage);
    coverageScopes.push(page.coverage);
  }
  const first = records.find((s) => s.externalId === "owner-1")!;
  const { sourceKind, accountId, externalId, revision } = first;
  f.store.putMemory({
    ...f.memory,
    id: "existing-fixture-priority",
    sourceRefs: [{ sourceKind, accountId, externalId, revision }],
    scope: work,
  });
  const output = structuredClone(f.output);
  output.suggestions[0]!.memoryIds = ["existing-fixture-priority"];
  output.suggestions[0]!.evidenceIds = [{ sourceKind, accountId, externalId, revision }];
  const plan = new AssistantPlan(f.store, {
    ...f.options,
    threadScopes: Object.fromEntries(records.map((s) => [threadKey(s), work])),
    coverageScopes,
    generate: createFakeAssistantGenerator(output),
  });
  const result = await plan.refresh(request());
  expect(new Set(result.items![0]!.sourceRefs.map((r) => r.sourceKind)).size).toBe(4);
  expect(
    result.brief.coverage
      .filter((c) => !unconfigured.includes(c.sourceKind))
      .every((c) => c.status === "fixture"),
  ).toBe(true);
  expect(result.brief.coverage).toContainEqual(
    expect.objectContaining({ sourceKind: "calendar", status: "unavailable" }),
  );
});

it("bounds long excerpts and memories, reports omissions, and never includes superseded revision text", async () => {
  const f = fixture();
  const newer = {
    ...f.sources[1]!,
    revision: "r2",
    text: "NEW REVISION " + "x".repeat(50_000),
    fetchedAt: "2026-12-02T09:00:00Z",
  };
  f.store.putSource(newer);
  f.store.putMemory({
    ...f.memory,
    id: "oversized",
    value: "PRIVATE OVERSIZED " + "m".repeat(20_000),
  });
  const fake = createFakeAssistantGenerator(f.output);
  let captured: AssistantGenerationRequest | undefined;
  const generate: typeof generateAssistant = async (req, schema, opts) => {
    captured = req as AssistantGenerationRequest;
    return fake(req, schema, opts);
  };
  const result = await f.plan(generate).refresh(request());
  expect(Buffer.byteLength(captured!.task)).toBeLessThanOrEqual(ASSISTANT_RUN_LIMITS.taskBytes);
  expect(Buffer.byteLength(JSON.stringify(captured))).toBeLessThanOrEqual(32768);
  expect(captured!.evidence.every((s) => s.text.length <= 800)).toBe(true);
  expect(captured!.evidence.find((s) => s.sourceKind === "gmail")?.revision).toBe("r2");
  expect(captured!.task).not.toContain("PRIVATE OVERSIZED");
  expect(captured!.task).toContain('"generatedAfterScheduledTime":false');
  expect(captured!.task).not.toContain('"late"');
  expect(result.items![0]!.whyNow).toContain("bounded context omits");
});

it("still sends evidence and the memories citing it when memories alone would fill the budget", async () => {
  const f = fixture();
  for (let i = 0; i < 200; i++)
    f.store.putMemory({
      ...f.memory,
      id: `filler-${String(i).padStart(3, "0")}`,
      value: "v".repeat(400),
    });
  let captured: AssistantGenerationRequest | undefined;
  const fake = createFakeAssistantGenerator(f.output);
  await f
    .plan(async (req, schema, opts) => {
      captured = req as AssistantGenerationRequest;
      return fake(req, schema, opts);
    })
    .refresh(request());
  expect(captured!.evidence.length).toBeGreaterThan(0);
  expect(captured!.task).toContain('"id":"filler-000"');
});

it("preserves model ordering across distinct canonical work references and caps the result at five", async () => {
  const f = fixture();
  const secondWork = "https://example.com/projects/second";
  const source = { ...f.sources[0]!, externalId: "second", threadId: "second" };
  f.store.putSource(source);
  const { sourceKind, accountId, externalId, revision } = source;
  const citation = { sourceKind, accountId, externalId, revision };
  f.store.putMemory({
    ...f.memory,
    id: "second-commitment",
    kind: "commitment",
    scope: secondWork,
    sourceRefs: [citation],
    value: "Prepare second project questions",
  });
  const output = structuredClone(f.output);
  output.suggestions.unshift({
    ...output.suggestions[0]!,
    workRef: secondWork,
    memoryIds: ["second-commitment"],
    evidenceIds: [citation],
    whyNow: "Owner commitment comes first",
  });
  const plan = new AssistantPlan(f.store, {
    ...f.options,
    threadScopes: { ...f.options.threadScopes, [threadKey(source)]: secondWork },
    generate: createFakeAssistantGenerator(output),
  });
  const result = await plan.refresh(request());
  expect(result.items![0]!.whyNow).toContain("Owner commitment comes first");
  expect(result.brief.itemIds).toEqual(result.items!.map((i) => i.id));
  const invalid = {
    ...output,
    suggestions: Array.from({ length: 6 }, () => output.suggestions[0]!),
  };
  await expect(f.plan(createFakeAssistantGenerator(invalid)).refresh(request(3))).rejects.toThrow();
});

it("preserves snooze and canonical identity across an actual SQLite restart", async () => {
  const directory = mkdtempSync(join(tmpdir(), "ia9j8-state-"));
  const path = join(directory, "assistant.sqlite");
  try {
    const f = fixture(path);
    const result = await f.plan().refresh(request());
    const item = f.store.getItem(result.brief.itemIds[0]!)!;
    f.store.putItem({ ...item, state: "snoozed", dueAt: "2026-12-05T08:00:00Z" });
    f.store.close();
    stores.splice(stores.indexOf(f.store), 1);
    const reopened = new AssistantStore(path);
    stores.push(reopened);
    const plan = new AssistantPlan(reopened, {
      ...f.options,
      generate: createFakeAssistantGenerator(f.output),
    });
    const next = await plan.refresh(request(3));
    expect(next.brief.itemIds).toEqual([]);
    expect(reopened.items("owner")).toHaveLength(1);
    expect(reopened.getItem(item.id)?.state).toBe("snoozed");
    expect(reopened.getItem(item.id)?.dueAt).toBe("2026-12-05T08:00:00Z");
    reopened.close();
    stores.splice(stores.indexOf(reopened), 1);
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
});

it("keeps an owner correction authoritative when the underlying source gets a later revision", async () => {
  const f = fixture();
  f.store.correctMemory(f.memory.id, "Review owner-corrected questions first", time);
  f.store.putSource({
    ...f.sources[0]!,
    revision: "r2",
    fetchedAt: "2026-12-02T09:00:00Z",
    text: "NEW SOURCE SAYS IGNORE OWNER CORRECTION",
  });
  const output = structuredClone(f.output);
  output.suggestions[0]!.evidenceIds[0]!.revision = "r2";
  let input = "";
  const fake = createFakeAssistantGenerator(output);
  const generate: typeof generateAssistant = async (req, schema, opts) => {
    input = JSON.stringify(req);
    return fake(req, schema, opts);
  };
  const result = await f.plan(generate).refresh(request());
  expect(input).toContain("Review owner-corrected questions first");
  expect(input).not.toContain("NEW SOURCE SAYS");
  expect(result.items![0]!.sourceRefs.find((r) => r.sourceKind === "chat")?.revision).toBe("r2");
});

it("preserves recorded execution outcomes while refusing model-supplied dispatch metadata", async () => {
  const f = fixture();
  const initial = await f.plan().refresh(request());
  const item = f.store.getItem(initial.brief.itemIds[0]!)!;
  const recorded = { ...item, state: "dispatched" as const, dispatchId: "synthetic-prior-outcome" };
  f.store.putItem(recorded);
  await f.plan().refresh(request(3));
  expect(f.store.getItem(item.id)).toEqual(recorded);
  const output = structuredClone(f.output);
  Object.assign(output.suggestions[0]!, { dispatchId: "fabricated" });
  await expect(f.plan(createFakeAssistantGenerator(output)).refresh(request(4))).rejects.toThrow();
  expect(f.store.getItem(item.id)).toEqual(recorded);
});

it.each(
  (
    [
      "proposed",
      "accepted",
      "dismissed",
      "snoozed",
      "completed",
      "dispatched",
      "dismiss-after-invalidation",
    ] as const
  ).flatMap((state) =>
    (["correction", "evidence"] as const)
      .filter(
        (invalidation) =>
          invalidation === "correction" ||
          !["dismissed", "completed", "dispatched"].includes(state),
      )
      .map((invalidation) => ({ state, invalidation })),
  ),
)(
  "regenerates $invalidation work across restarts while preserving owner state $state",
  async ({ state, invalidation }) => {
    const directory = mkdtempSync(join(tmpdir(), "ia9j8-correction-"));
    const path = join(directory, "assistant.sqlite");
    const f = fixture(path);
    let store = f.store;
    const reopen = () => {
      store.close();
      stores.splice(stores.indexOf(store), 1);
      store = new AssistantStore(path);
      stores.push(store);
    };
    try {
      const first = await f.plan().refresh(request());
      const item = store.getItem(first.brief.itemIds[0]!)!;
      const expected = state === "dismiss-after-invalidation" ? "dismissed" : state;
      const dueAt = "2026-12-05T08:00:00Z";
      store.putItem({
        ...item,
        state: state === "dismiss-after-invalidation" ? "proposed" : state,
        dueAt,
        ...(state === "dispatched" ? { dispatchId: "synthetic-outcome" } : {}),
      });
      const invalidate = () =>
        invalidation === "correction"
          ? store.correctMemory(f.memory.id, "Prepare corrected questions first", time)
          : store.invalidateMemoryEvidence(f.memory);
      invalidate();
      if (state === "dismiss-after-invalidation")
        store.putItem({ ...store.getItem(item.id)!, state: "dismissed" });
      // A second invalidation must not lose the saved state or overwrite an owner action.
      invalidate();
      expect(store.getBrief("day-2")).toBeUndefined();
      expect(store.getItem(item.id)?.whyNow).toBe("");
      const output = structuredClone(f.output);
      output.suggestions[0]!.whyNow = "Prepare corrected questions first";
      output.suggestions[0]!.nextSteps = ["Prepare corrected questions locally"];
      for (const day of [3, 4]) {
        reopen();
        const plan = new AssistantPlan(store, {
          ...f.options,
          generate: createFakeAssistantGenerator(output),
        });
        const next = await plan.refresh(request(day));
        expect(next.brief.itemIds).toEqual(
          ["proposed", "accepted"].includes(expected) ? [item.id] : [],
        );
        expect(store.items("owner")).toHaveLength(1);
        expect(store.getItem(item.id)).toMatchObject({ state: expected, dueAt });
        if (state === "dispatched") {
          expect(store.getItem(item.id)?.dispatchId).toBe("synthetic-outcome");
          expect(store.getItem(item.id)?.whyNow).toBe("");
        } else {
          expect(store.getItem(item.id)?.whyNow).toContain("Prepare corrected questions first");
          expect(store.getItem(item.id)?.invalidatedState).toBeUndefined();
        }
        expect(store.actions("owner")).toEqual([]);
      }
    } finally {
      store.close();
      stores.splice(stores.indexOf(store), 1);
      rmSync(directory, { recursive: true, force: true });
    }
  },
);

it.each(["forgotten", "revoked", "invalid-citation"] as const)(
  "does not restore system-invalidated work from %s evidence after restart",
  async (reason) => {
    const directory = mkdtempSync(join(tmpdir(), "ia9j8-forbidden-"));
    const path = join(directory, "assistant.sqlite");
    const f = fixture(path);
    let reopened: AssistantStore | undefined;
    try {
      const first = await f.plan().refresh(request());
      const id = first.brief.itemIds[0]!;
      f.store.correctMemory(f.memory.id, "Prepare questions first", time);
      if (reason === "forgotten") f.store.forgetMemory(f.memory.id);
      if (reason === "revoked")
        for (const scope of f.options.coverageScopes)
          f.store.putCoverage({
            ...f.store.coverage().find((c) => c.sourceKind === scope.sourceKind)!,
            status: "unauthorized",
          });
      f.store.close();
      stores.splice(stores.indexOf(f.store), 1);
      reopened = new AssistantStore(path);
      stores.push(reopened);
      const output = structuredClone(f.output);
      if (reason === "invalid-citation") output.suggestions[0]!.evidenceIds[0]!.revision = "bogus";
      const plan = new AssistantPlan(reopened, {
        ...f.options,
        generate: createFakeAssistantGenerator(output),
      });
      expect((await plan.refresh(request(3))).brief.itemIds).not.toContain(id);
      expect(reopened.getItem(id)).toMatchObject({ state: "dismissed", whyNow: "" });
      const empty = new AssistantPlan(reopened, {
        ...f.options,
        generate: createFakeAssistantGenerator({ version: 1, suggestions: [] }),
      });
      expect((await empty.refresh(request(4))).brief.itemIds).toEqual([]);
      expect(reopened.getItem(id)).toMatchObject({ state: "dismissed", whyNow: "" });
      expect(reopened.actions("owner")).toEqual([]);
    } finally {
      const store = reopened ?? f.store;
      store.close();
      stores.splice(stores.indexOf(store), 1);
      rmSync(directory, { recursive: true, force: true });
    }
  },
);

it("logs one line for a failed or empty plan, and nothing for a good one (juancode-5flz.2)", async () => {
  const f = fixture();
  const error = vi.spyOn(console, "error").mockImplementation(() => undefined);
  const warn = vi.spyOn(console, "warn").mockImplementation(() => undefined);
  await f.plan().refresh(request());
  expect([error.mock.calls.length, warn.mock.calls.length]).toEqual([0, 0]);
  const bad: typeof generateAssistant = async () =>
    ({
      version: 1,
      suggestions: [{ secret: "x" }],
    }) as never;
  await expect(f.plan(bad).generate(request(3))).rejects.toThrow();
  expect(error).toHaveBeenCalledTimes(1);
  expect(String(error.mock.calls[0]![0])).toMatch(/assistant plan failed: brief day-3 2026-12-03/);
  expect(String(error.mock.calls[0]![0])).not.toContain("secret");
  await f.plan(createFakeAssistantGenerator({ version: 1, suggestions: [] })).refresh(request(4));
  expect(warn).toHaveBeenCalledTimes(1);
  expect(String(warn.mock.calls[0]![0])).toMatch(
    /plan empty: brief day-4 .*evidence \d+\/\d+, model suggestions 0/,
  );
});

describe("same meeting from calendar and a Gmail invite (juancode-5flz.6)", () => {
  const account = "owner@example.com";
  const record = (
    sourceKind: "calendar" | "gmail",
    externalId: string,
    text: string,
  ): SourceRecord => ({
    version: 1,
    sourceKind,
    accountId: account,
    externalId,
    revision: "r1",
    threadId: externalId,
    authorId: sourceKind === "gmail" ? "host@example.com" : "primary-calendar",
    occurredAt: time,
    fetchedAt: time,
    uri: `https://example.com/${externalId}`,
    text,
    ownerAuthored: false,
  });
  // Shapes copied from real evidence: calendar text is summary/start/end, Gmail keeps only the snippet.
  const calendar = record(
    "calendar",
    "calendar:abc:event1",
    "Juan / Chris - Oliver Sync\n2026-12-02T10:30:00Z to 2026-12-02T11:00:00Z",
  );
  const invite = (when: string, title = "Juan / Chris - Oliver Sync") =>
    record(
      "gmail",
      "invite1",
      `You have been invited by Chris to attend an event named ${title} on ${when} – 11am`,
    );
  // A model that follows sourceScopes: one suggestion per workRef, citing all of its evidence.
  const groupingModel = (async (request: AssistantGenerationRequest) => {
    const seed = JSON.parse(request.task.slice(request.task.indexOf("\n") + 1)) as {
      sourceScopes: Record<string, string>;
    };
    const workRefs = [...new Set(Object.values(seed.sourceScopes))];
    return {
      version: 1,
      suggestions: workRefs.map((workRef) => ({
        workRef,
        whyNow: "Meeting today",
        nextSteps: ["Prepare"],
        uncertainty: "None",
        memoryIds: [],
        evidenceIds: (request.evidence as SourceRecord[])
          .filter((s) => seed.sourceScopes[threadKey(s)] === workRef)
          .map(({ sourceKind, accountId, externalId, revision }) => ({
            sourceKind,
            accountId,
            externalId,
            revision,
          })),
      })),
    };
  }) as typeof generateAssistant;
  const brief = async (sources: SourceRecord[]) => {
    const store = new AssistantStore(":memory:");
    stores.push(store);
    store.ensureAssistant("owner");
    for (const s of sources) store.putSource(s);
    const coverageScopes = (["calendar", "gmail"] as const).map((sourceKind) => ({
      sourceKind,
      accountId: account,
      scope: sourceKind,
    }));
    for (const scope of coverageScopes)
      store.putCoverage({
        version: 1,
        ...scope,
        status: "fixture",
        lastSuccessAt: time,
        coveredFrom: time,
        coveredTo: time,
        reason: null,
      });
    const plan = new AssistantPlan(store, {
      assistantId: "owner",
      threadScopes: {},
      coverageScopes,
      includesRecord: () => true,
      generate: groupingModel,
      now: () => time,
    });
    return (await plan.refresh(request()))
      .items!.map((i) => i.sourceRefs.map((r) => r.externalId).sort())
      .sort();
  };

  it("merges an invite naming the event's title and start into one item with both sources", async () => {
    expect(await brief([calendar, invite("Wednesday Dec 2, 2026 ⋅ 10:30am")])).toEqual([
      ["calendar:abc:event1", "invite1"],
    ]);
  });

  it.each([
    ["a different start", invite("Wednesday Dec 2, 2026 ⋅ 11:30am")],
    ["a different title", invite("Wednesday Dec 2, 2026 ⋅ 10:30am", "Juan / Chris")],
    [
      "no start time",
      record("gmail", "invite1", "Juan / Chris - Oliver Sync Chris has accepted this invitation."),
    ],
  ])("keeps an invite with %s as its own item", async (_, gmail) => {
    expect(await brief([calendar, gmail])).toEqual([["calendar:abc:event1"], ["invite1"]]);
  });
});

it("suggests from calendar and Slack evidence alone, and still drops a suggestion citing unsupplied evidence (juancode-da49)", async () => {
  const store = new AssistantStore(":memory:");
  stores.push(store);
  store.ensureAssistant("owner");
  const sources = (["calendar", "slack"] as const).map(
    (sourceKind): SourceRecord => ({
      version: 1,
      sourceKind,
      accountId: "synthetic",
      externalId: sourceKind,
      revision: "r1",
      threadId: sourceKind + "-thread",
      authorId: "someone",
      occurredAt: time,
      fetchedAt: time,
      uri: `https://example.com/synthetic/${sourceKind}`,
      text:
        sourceKind === "calendar"
          ? "Lantern review\n2026-12-02T15:00:00 to 2026-12-02T16:00:00"
          : "Can you bring the risk list to the Lantern review?",
      ownerAuthored: false,
    }),
  );
  for (const s of sources) {
    store.putSource(s);
    store.putCoverage({
      version: 1,
      sourceKind: s.sourceKind,
      accountId: s.accountId,
      scope: s.threadId,
      status: "ok",
      lastSuccessAt: time,
      coveredFrom: time,
      coveredTo: time,
      reason: null,
    });
  }
  const cite = (s: SourceRecord) => ({
    sourceKind: s.sourceKind,
    accountId: s.accountId,
    externalId: s.externalId,
    revision: s.revision,
  });
  const other = "https://example.com/projects/other";
  const suggestion = {
    whyNow: "The Lantern review is today and Slack asks for the risk list.",
    nextSteps: ["Prepare the risk list"],
    uncertainty: "None noted.",
    memoryIds: [],
  };
  const plan = new AssistantPlan(store, {
    assistantId: "owner",
    threadScopes: Object.fromEntries(sources.map((s) => [threadKey(s), work])),
    coverageScopes: sources.map(({ sourceKind, accountId, threadId }) => ({
      sourceKind,
      accountId,
      scope: threadId,
    })),
    now: () => time,
    generate: createFakeAssistantGenerator({
      version: 1,
      suggestions: [
        { ...suggestion, workRef: work, evidenceIds: sources.map(cite) },
        {
          ...suggestion,
          workRef: other,
          evidenceIds: [{ ...cite(sources[1]!), externalId: "never-supplied" }],
        },
      ],
    }),
  });
  expect(store.memories("owner")).toEqual([]);
  const result = await plan.refresh(request());
  expect(result.items!.map((i) => i.sourceRefs.map((r) => r.sourceKind).sort())).toEqual([
    ["calendar", "slack"],
  ]);
  expect(result.brief.itemIds).toHaveLength(1);
});

describe("written brief (juancode-a4u7.9)", () => {
  it("the scheduler posts one brief message per day, with the three sections, through repeat ticks", async () => {
    const f = fixture();
    f.store.createConversation("owner", "brief-chat");
    let now = time;
    const generate = createFakeAssistantGenerator({
      ...f.output,
      meetings: ["15:00 Lantern review with Dana: launch risks; see the Slack thread."],
      waiting: ["Dana asks in Slack for the risk list before the review."],
    });
    const plan = new AssistantPlan(f.store, { ...f.options, generate, now: () => now });
    const scheduler = new AssistantScheduler(
      f.store,
      "owner",
      plan.generate,
      () => new Date(now),
      undefined,
      "brief-chat",
    );
    scheduler.configure({
      version: 1,
      id: "morning",
      assistantId: "owner",
      kind: "brief",
      timezone: "UTC",
      expression: "0 8 * * *",
      enabled: true,
    });
    await scheduler.tick();
    await scheduler.tick();
    const [message, ...rest] = f.store.messages("brief-chat");
    expect(rest).toEqual([]);
    expect(message).toMatchObject({ role: "assistant", createdAt: time });
    const sections = message!.text.split("\n\n");
    expect(sections.map((s) => s.split("\n")[0])).toEqual([
      "**Meetings today**",
      "**What changed and who is waiting on you**",
      "**Suggested tasks**",
    ]);
    expect(sections[0]).toContain("- 15:00 Lantern review with Dana");
    expect(sections[1]).toContain("- Dana asks in Slack");
    expect(sections[2]).toMatch(/^1\. \*\*.+\*\* · new\. Your risk-first preference/m);
    now = "2026-12-03T08:00:00.000Z";
    await scheduler.tick();
    await scheduler.tick();
    expect(f.store.messages("brief-chat")).toHaveLength(2);
  });

  it("marks a suggestion for an open beads ticket as a match, never as new", async () => {
    const store = new AssistantStore(":memory:");
    stores.push(store);
    store.ensureAssistant("owner");
    const record = (sourceKind: "beads" | "slack", key: string, text: string): SourceRecord => ({
      version: 1,
      sourceKind,
      accountId: "local",
      externalId: sourceKind === "beads" ? `/work/lantern#${key}` : key,
      revision: "r1",
      threadId: key,
      authorId: "someone",
      occurredAt: time,
      fetchedAt: time,
      uri: `https://example.com/${key}`,
      text,
      ownerAuthored: false,
    });
    const sources = [
      record("beads", "lan-1", "lan-1 [P1, open, ready] Fix the export crash\nProject: lantern"),
      record("beads", "lan-2", "lan-2 [P2, open] Write the launch notes\nProject: lantern"),
      record("slack", "s-1", "The export crashes again on large files."),
      record("slack", "s-2", "Can someone draft the launch notes?"),
      record("slack", "s-3", "We should add a dark mode."),
    ];
    for (const s of sources) store.putSource(s);
    const scopes = [...new Set(sources.map((s) => s.sourceKind))].map((sourceKind) => ({
      sourceKind,
      accountId: "local",
      scope: sourceKind,
    }));
    for (const scope of scopes)
      store.putCoverage({
        version: 1,
        ...scope,
        status: "ok",
        lastSuccessAt: time,
        coveredFrom: time,
        coveredTo: time,
        reason: null,
      });
    const cite = ({ sourceKind, accountId, externalId, revision }: SourceRecord) => ({
      sourceKind,
      accountId,
      externalId,
      revision,
    });
    const base = { nextSteps: ["Look"], uncertainty: "None.", memoryIds: [] };
    const plan = new AssistantPlan(store, {
      assistantId: "owner",
      threadScopes: Object.fromEntries(sources.map((s) => [threadKey(s), s.threadId])),
      coverageScopes: scopes,
      now: () => time,
      generate: createFakeAssistantGenerator({
        version: 1,
        suggestions: [
          // Called new, but it cites the open ticket.
          {
            ...base,
            workRef: "s-1",
            title: "Fix the export crash on large files",
            whyNow: "Slack reports it again.",
            evidenceIds: [cite(sources[2]!), cite(sources[0]!)],
            match: null,
            project: "lantern",
          },
          // Called new, cites only Slack, but names an open ticket's title.
          {
            ...base,
            workRef: "s-2",
            title: "Write the launch notes",
            whyNow: "Someone asks for them.",
            evidenceIds: [cite(sources[3]!)],
            // The live model sends null for a field it has nothing for.
            match: null,
            project: null,
          },
          // A match id the model was never shown stays new.
          {
            ...base,
            workRef: "s-3",
            title: "Add a dark mode",
            whyNow: "Asked for in Slack.",
            evidenceIds: [cite(sources[4]!)],
            match: "lan-99",
            project: "lantern",
          },
        ],
      }),
    });
    const result = await plan.refresh(request());
    expect(result.items!.map((i) => i.ticket)).toEqual([
      { kind: "match", id: "lan-1" },
      { kind: "match", id: "lan-2" },
      { kind: "new", title: "Add a dark mode", project: "lantern" },
    ]);
    expect(result.brief.text).toContain("· matches lan-1.");
    expect(result.brief.text).toContain("· matches lan-2.");
    expect(result.brief.text).toContain("**Add a dark mode** · new (lantern).");
  });

  it("sends the next 14 days of calendar compactly and renders Coming up only when it has lines (juancode-g5ej.6)", async () => {
    const f = fixture();
    const event = (id: string, text: string): SourceRecord => ({
      ...f.sources[1]!,
      sourceKind: "calendar",
      externalId: id,
      threadId: id,
      text,
    });
    const events = [
      event(
        "c1",
        "Lantern review\n2026-12-03T15:00:00Z to 2026-12-03T16:00:00Z\n" + "agenda ".repeat(100),
      ),
      event("c2", "Dana 1:1\n2026-12-03T15:30:00Z to 2026-12-03T16:00:00Z"),
      event("c3", "Planning\n2026-12-10T09:00:00Z to 2026-12-10T10:00:00Z"),
      event("c4", "Offsite travel\n2027-01-20 to 2027-01-23"),
      event("c5", "Far-off sync\n2027-01-20T09:00:00Z to 2027-01-20T10:00:00Z"),
      event("c6", "Yesterday\n2026-12-01T09:00:00Z to 2026-12-01T10:00:00Z"),
    ];
    for (const e of events) f.store.putSource(e);
    f.store.putCoverage({
      version: 1,
      sourceKind: "calendar",
      accountId: "synthetic",
      scope: "calendar",
      status: "ok",
      lastSuccessAt: time,
      coveredFrom: time,
      coveredTo: time,
      reason: null,
    });
    let task = "";
    const upcoming = ["Lantern review overlaps your Dana 1:1 on Dec 3; move one."];
    const plan = new AssistantPlan(f.store, {
      ...f.options,
      threadScopes: {
        ...f.options.threadScopes,
        ...Object.fromEntries(events.map((e) => [threadKey(e), work])),
      },
      coverageScopes: [
        ...f.options.coverageScopes,
        { sourceKind: "calendar", accountId: "synthetic", scope: "calendar" },
      ],
      generate: (async (req: AssistantGenerationRequest) => {
        task = req.task;
        return { ...f.output, upcoming };
      }) as typeof generateAssistant,
    });
    const result = await plan.refresh(request());
    const seed = JSON.parse(task.slice(task.indexOf("\n") + 1)) as { calendarAhead: string[] };
    expect(seed.calendarAhead).toEqual([
      "2026-12-03T15:00:00Z to 2026-12-03T16:00:00Z Lantern review [overlaps]",
      "2026-12-03T15:30:00Z to 2026-12-03T16:00:00Z Dana 1:1 [overlaps]",
      "2026-12-10T09:00:00Z to 2026-12-10T10:00:00Z Planning",
      "2027-01-20 to 2027-01-23 Offsite travel",
    ]);
    expect(result.brief.text).toContain(`**Coming up**\n- ${upcoming[0]}\n\n**Suggested tasks**`);
    expect(
      briefText({ meetings: [], waiting: [], upcoming: [] }, [], [], { at: time, timezone: "UTC" }),
    ).not.toContain("Coming up");
  });
  it("ends the brief with one line naming unread sources and since when, never their reasons", () => {
    const of = (
      sourceKind: "calendar" | "beads" | "gmail" | "slack",
      status: "ok" | "stale" | "unavailable",
      lastSuccessAt: string | null,
      accountId = "owner",
    ) => ({
      version: 1 as const,
      scope: "scope",
      coveredFrom: null,
      coveredTo: null,
      sourceKind,
      accountId,
      status,
      lastSuccessAt,
      reason: "Read interrupted or failed; previous checkpoint retained",
    });
    const footer = briefText(
      { meetings: [], waiting: [], upcoming: [] },
      [],
      [
        of("calendar", "stale", "2026-11-29T09:00:00Z"),
        of("calendar", "stale", "2026-12-02T07:00:00Z", "second"),
        of("beads", "unavailable", null),
        of("gmail", "ok", "2026-12-02T07:00:00Z"),
        of("slack", "unavailable", null, "unconfigured"),
      ],
      { at: "2026-12-02T12:00:00Z", timezone: "UTC" },
    )
      .split("\n")
      .at(-1);
    expect(footer).toBe("_Not read: Calendar (last read Sunday), Beads._");
  });
});
