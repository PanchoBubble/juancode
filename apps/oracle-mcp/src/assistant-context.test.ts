import { afterEach, expect, it } from "vitest";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { AssistantStore } from "./assistant-store.ts";
import {
  AssistantContext,
  CONTEXT_LIMITS,
  estimateContextTokens,
} from "./assistant-context.ts";
import {
  createFakeAssistantGenerator,
  type generateAssistant,
  InvalidOutputError,
  type AssistantGenerationRequest,
} from "./assistant-runner.ts";
import type { SourceRecord } from "./assistant-types.ts";
const now = "2026-12-02T08:00:00.000Z";
const source: SourceRecord = {
  version: 1,
  sourceKind: "chat",
  accountId: "fixture",
  externalId: "fact",
  revision: "r1",
  threadId: "thread",
  authorId: "owner",
  occurredAt: now,
  fetchedAt: now,
  uri: "https://example.com/synthetic",
  text: "I prefer short plans.",
  ownerAuthored: true,
};
const ref = {
  sourceKind: source.sourceKind,
  accountId: source.accountId,
  externalId: source.externalId,
  revision: source.revision,
};
const checkpoint = {
  intent: "Review synthetic release",
  decisions: ["Use corrected memory"],
  openQuestions: ["Which day?"],
  memoryIds: [] as string[],
  evidenceIds: [],
};
const output = {
  version: 1,
  reply: "Which day?",
  checkpoint,
  questionEvidence: [{ question: "Which day?", memoryIds: [], evidenceIds: [] }],
};
const stores = new Set<AssistantStore>();
const dirs: string[] = [];
afterEach(() => {
  for (const s of stores) s.close();
  stores.clear();
  for (const d of dirs.splice(0)) rmSync(d, { recursive: true, force: true });
});
function open(file = ":memory:") {
  const s = new AssistantStore(file);
  stores.add(s);
  return s;
}
function setup(s = open()) {
  s.ensureAssistant("owner");
  const conversation = s.createConversation("owner", "conversation");
  return { s, conversation };
}
function memory(s: AssistantStore) {
  s.putSource(source);
  s.putMemory({
    version: 1,
    id: "memory",
    assistantId: "owner",
    kind: "preference",
    subject: "owner",
    predicate: "length",
    value: "short",
    scope: "fixture",
    confidence: 1,
    sourceRefs: [ref],
    observedAt: now,
    state: "active",
    ownerOverride: false,
  });
}
function items(s: AssistantStore) {
  for (const id of ["pending", "active"])
    s.putItem({
      version: 1,
      id,
      assistantId: "owner",
      kind: "dispatch",
      state: "accepted",
      sourceRefs: [],
      whyNow: "synthetic",
      dueAt: null,
    });
  s.confirmAction({
    version: 1,
    id: "confirmation",
    assistantId: "owner",
    itemId: "active",
    key: "action",
    payload: { task: "synthetic only" },
    confirmedAt: now,
  });
  s.recordDispatch("action", "dispatch-running");
}
function seed(request: unknown) {
  const task = (request as AssistantGenerationRequest).task;
  return JSON.parse(task.slice(task.indexOf("\n") + 1));
}
function context(
  s: AssistantStore,
  generate: typeof generateAssistant = createFakeAssistantGenerator(output),
  extra = {},
) {
  return new AssistantContext(s, { assistantId: "owner", generate, now: () => now, ...extra });
}

it("100 synthetic turns with large evidence stay within measured full-seed budgets without changing identity or replaying actions", async () => {
  const { s, conversation } = setup();
  memory(s);
  s.correctMemory("memory", "concise, corrected", now);
  items(s);
  for (let i = 0; i < 12; i++)
    s.putSource({
      ...source,
      externalId: `large-${i}`,
      text: "synthetic release evidence ".repeat(20_000),
    });
  const generations = new Set<string>();
  let calls = 0;
  const generate: typeof generateAssistant = async (request, schema) => {
    const current = seed(request);
    calls++;
    expect(current.assistantId).toBe("owner");
    expect(current.conversationId).toBe(conversation);
    expect(current.actions).toEqual([
      {
        id: "confirmation",
        itemId: "active",
        key: "action",
        state: "dispatched",
        dispatchId: "dispatch-running",
      },
    ]);
    expect(current.pending.some((p: { id: string }) => p.id === "pending")).toBe(true);
    expect(current.memories.some((m: { value: string }) => m.value === "concise, corrected")).toBe(
      true,
    );
    if (calls > 1) expect(current.checkpoint.openQuestions).toEqual(["Which day?"]);
    const task = (request as AssistantGenerationRequest).task;
    expect(Buffer.byteLength(task)).toBeLessThanOrEqual(
      CONTEXT_LIMITS.unknownWindow / 2 -
        CONTEXT_LIMITS.outputTokens -
        CONTEXT_LIMITS.overheadTokens,
    );
    expect(estimateContextTokens(task) + CONTEXT_LIMITS.outputTokens).toBeLessThanOrEqual(8000);
    return createFakeAssistantGenerator(output)(request, schema);
  };
  const service = context(s, generate);
  for (let i = 0; i < 100; i++) {
    const result = await service.turn(conversation, `Synthetic release turn ${i}`, i === 50);
    generations.add(result.generationId);
    expect(result.diagnostics.estimatedTokens).toBeLessThanOrEqual(CONTEXT_LIMITS.seedTokens);
    expect(result.diagnostics.omittedEvidence).toBeGreaterThan(0);
    if (i === 50) expect(result.diagnostics.rotationReason).toBe("forced");
  }
  expect(generations.size).toBe(100);
  expect(calls).toBe(100);
  expect(s.messages(conversation)).toHaveLength(200);
  expect(s.getAction("action")?.dispatchId).toBe("dispatch-running");
  expect(s.items("owner")).toHaveLength(2);
});

it("caps evidence with coverage, rejects oversized instructions/user input before persisting and omits oversized commitments", async () => {
  const { s, conversation } = setup();
  s.putSource({ ...source, text: "release ".repeat(10_000) });
  const first = await context(s).turn(conversation, "release");
  expect(first.diagnostics.cappedEvidence).toBe(1);
  const before = s.messages(conversation).length;
  await expect(
    context(s, undefined, { instructions: "x".repeat(8192) }).turn(conversation, "hi"),
  ).rejects.toThrow("budget");
  await expect(context(s).turn(conversation, "𐍈".repeat(4000))).rejects.toThrow("budget");
  expect(s.messages(conversation)).toHaveLength(before);
  memory(s);
  s.putMemory({
    ...s.getMemory("memory")!,
    id: "commitment",
    kind: "commitment",
    value: "x".repeat(9000),
  });
  const omitted = await context(s).turn(conversation, "hi");
  expect(omitted.diagnostics.omittedMemories).toBeGreaterThan(0);
});

it("answers a 1,600-character message with three ~400-byte active commitments (juancode-g5ej.1)", async () => {
  const { s, conversation } = setup();
  memory(s);
  for (const id of ["c1", "c2", "c3"])
    s.putMemory({
      ...s.getMemory("memory")!,
      id,
      kind: "commitment",
      state: "active",
      value: "Send the synthetic release notes ".repeat(10).slice(0, 320),
    });
  const text = "Please plan the synthetic release. ".repeat(50).slice(0, 1600);
  const result = await context(s, async (r, schema) => {
    expect(seed(r).user).toBe(text);
    return createFakeAssistantGenerator(output)(r, schema);
  }).turn(conversation, text);
  expect(result.response.reply).toBe("Which day?");
});

it("serializes concurrent turns even across controller instances and retains only settled checkpoint", async () => {
  const { s, conversation } = setup();
  let calls = 0;
  let release!: () => void;
  const wait = new Promise<void>((r) => {
    release = r;
  });
  const generate: typeof generateAssistant = async (r, schema) => {
    calls++;
    if (calls === 1) await wait;
    return createFakeAssistantGenerator(output)(r, schema);
  };
  const first = context(s, generate).turn(conversation, "first");
  const second = context(s, generate).turn(conversation, "second");
  await new Promise((r) => setTimeout(r, 5));
  expect(calls).toBe(1);
  expect(s.getCheckpoint(conversation)).toBeUndefined();
  release();
  await Promise.all([first, second]);
  expect(calls).toBe(2);
  expect(s.messages(conversation).map((m) => m.text)).toEqual([
    "first",
    "Which day?",
    "second",
    "Which day?",
  ]);
});

it("a failed or cut-off turn never blocks the next message, and a superseded turn cannot commit late", async () => {
  const dir = mkdtempSync(join(tmpdir(), "assistant-context-"));
  dirs.push(dir);
  const file = join(dir, "assistant.sqlite");
  const { s, conversation } = setup(open(file));
  const failing: typeof generateAssistant = async () => {
    throw new Error("synthetic interruption");
  };
  await expect(context(s, failing).turn(conversation, "keep my question")).rejects.toThrow(
    "interruption",
  );
  expect(s.generationState(conversation).turnId).toBeNull();
  // A process that died mid-turn leaves its fence behind.
  s.putGenerationState({ ...s.generationState(conversation), turnId: "dead-process" });
  s.close();
  stores.delete(s);
  const recovered = open(file);
  const service = context(recovered);
  expect(() => service.reconcileTurn(conversation, "wrong")).toThrow("reconciliation");
  await service.turn(conversation, "next message");
  expect(recovered.messages(conversation)[0]?.text).toBe("keep my question");
  expect(recovered.generationState(conversation).turnId).toBeNull();

  let release!: () => void;
  const wait = new Promise<void>((r) => {
    release = r;
  });
  const slow: typeof generateAssistant = async (r, schema) => {
    await wait;
    return createFakeAssistantGenerator(output)(r, schema);
  };
  const late = context(recovered, slow).turn(conversation, "late");
  await new Promise((r) => setTimeout(r, 5));
  service.reconcileTurn(conversation, recovered.generationState(conversation).turnId!);
  release();
  await expect(late).rejects.toThrow("reconciliation");
});

it("preserves unknown action outcomes on restart and refuses forced rollover mid-action", async () => {
  const dir = mkdtempSync(join(tmpdir(), "assistant-action-"));
  dirs.push(dir);
  const file = join(dir, "assistant.sqlite");
  const { s, conversation } = setup(open(file));
  s.putItem({
    version: 1,
    id: "item",
    assistantId: "owner",
    kind: "dispatch",
    state: "accepted",
    sourceRefs: [],
    whyNow: "synthetic",
    dueAt: null,
  });
  s.confirmAction({
    version: 1,
    id: "confirm",
    assistantId: "owner",
    itemId: "item",
    key: "unknown",
    payload: {},
    confirmedAt: now,
  });
  context(s).actionStarted(conversation, "unknown");
  s.close();
  stores.delete(s);
  const recovered = open(file);
  const service = context(recovered);
  expect(recovered.generationState(conversation).actionKey).toBe("unknown");
  await expect(service.turn(conversation, "rotate", true)).rejects.toThrow("reconciliation");
  expect(() => service.reconcileAction(conversation, "unknown", "recorded")).toThrow(
    "reconciliation",
  );
  recovered.recordDispatch("unknown", "existing-dispatch");
  service.reconcileAction(conversation, "unknown", "recorded");
  await service.turn(conversation, "continue", true);
  expect(recovered.getAction("unknown")?.dispatchId).toBe("existing-dispatch");
});

it.each(["forget", "permission", "delete", "correction"])(
  "%s invalidates old context before retrieval, without changing visible chat",
  async (change) => {
    const { s, conversation } = setup();
    memory(s);
    const service = context(s);
    await service.turn(conversation, "private-old-fact");
    if (change === "forget") s.forgetMemory("memory");
    if (change === "correction") s.correctMemory("memory", "corrected-new-value", now);
    if (change === "delete") {
      const deletion = s.putSource({ ...source, revision: "r2", deleted: true, text: "" });
      s.retractSource(deletion);
    }
    if (change === "permission")
      s.putCoverage({
        version: 1,
        sourceKind: "chat",
        accountId: "fixture",
        scope: "all",
        status: "unauthorized",
        lastSuccessAt: null,
        coveredFrom: null,
        coveredTo: null,
        reason: "synthetic",
      });
    let task = "";
    const generate: typeof generateAssistant = async (r, schema) => {
      task = (r as AssistantGenerationRequest).task;
      return createFakeAssistantGenerator(output)(r, schema);
    };
    const result = await context(s, generate).turn(conversation, "continue");
    expect(task).not.toContain("private-old-fact");
    expect(task).not.toContain('"value":"short"');
    if (change === "correction") expect(task).toContain("corrected-new-value");
    else expect(seed({ task }).memories).toEqual([]);
    expect(result.diagnostics.contextReset).toBe(true);
    expect(s.messages(conversation)[0]?.text).toBe("private-old-fact");
  },
);

it("source invalidation during generation fences the response and prevents stale checkpoint resurrection", async () => {
  const { s, conversation } = setup();
  memory(s);
  const generate: typeof generateAssistant = async (r, schema) => {
    s.forgetMemory("memory");
    return createFakeAssistantGenerator(output)(r, schema);
  };
  await expect(context(s, generate).turn(conversation, "private")).rejects.toThrow("source-change");
  expect(s.getCheckpoint(conversation)).toBeUndefined();
  expect(s.messages(conversation)).toHaveLength(1);
  expect(s.generationState(conversation).turnId).toBeNull();
});

it("uses conservative unknown windows, reserves output, reports actual usage and idle/budget rotation without text", async () => {
  const { s, conversation } = setup();
  await expect(
    context(s, undefined, { unknownWindow: 2048 }).turn(conversation, "hi"),
  ).rejects.toThrow("budget");
  const service = context(s, undefined, {
    modelWindow: 100_000,
    usage: () => ({ inputTokens: 13_000, outputTokens: 100 }),
  });
  const first = await service.turn(conversation, "secret-user-text");
  expect(first.diagnostics.actualTokens).toBe(13_100);
  expect(first.diagnostics.budgetTokens).toBe(32_000);
  const idle = await context(s, undefined, {
    modelWindow: 100_000,
    now: () => "2026-12-02T09:01:00.000Z",
  }).turn(conversation, "hi");
  expect(idle.diagnostics.rotationReason).toBe("idle");
  s.putGenerationState({ ...s.generationState(conversation), contextTokens: 40_000 });
  const budget = await context(s).turn(conversation, "hi");
  expect(budget.diagnostics.rotationReason).toBe("budget");
  expect(JSON.stringify(first.diagnostics)).not.toContain("secret-user-text");
});

it("drops unknown output keys instead of failing the turn", async () => {
  const { s, conversation } = setup();
  const extra = { ...output, dispatch: {}, checkpoint: { ...checkpoint, mood: "extra" } };
  const { response } = await context(s, createFakeAssistantGenerator(extra)).turn(
    conversation,
    "hi",
  );
  expect(response).toEqual(output);
  expect(JSON.parse(s.getCheckpoint(conversation)!.summary)).toEqual(checkpoint);
});

it.each([
  ["a malformed field", { ...checkpoint, intent: 7 }],
  ["an invented memory", { ...checkpoint, memoryIds: ["invented"] }],
  ["an extra key in a source ref", { ...checkpoint, evidenceIds: [{ ...ref, grant: true }] }],
  ["nothing at all", undefined],
])("shows the reply and keeps the previous checkpoint when it has %s", async (_name, bad) => {
  const { s, conversation } = setup();
  memory(s);
  await context(s).turn(conversation, "hi");
  const before = s.getCheckpoint(conversation);
  const questions = s.pendingQuestions(conversation);
  let calls = 0;
  await context(s, async (r, schema) => {
    calls++;
    return createFakeAssistantGenerator({ ...output, reply: "Still here", checkpoint: bad })(
      r,
      schema,
    );
  }).turn(conversation, "again");
  expect(calls).toBe(1);
  expect(s.messages(conversation).at(-1)?.text).toBe("Still here");
  expect(s.getCheckpoint(conversation)).toEqual(before);
  expect(s.pendingQuestions(conversation)).toEqual(questions);
});

it("asks once more after invalid output, never a third time, and not after other failures", async () => {
  const { s, conversation } = setup();
  let calls = 0;
  const failing =
    (failures: number, error: Error): typeof generateAssistant =>
    async (r, schema) => {
      if (++calls <= failures) throw error;
      return createFakeAssistantGenerator(output)(r, schema);
    };
  const invalid = new InvalidOutputError("invalid output: not JSON");
  await context(s, failing(1, invalid)).turn(conversation, "one");
  expect(calls).toBe(2);
  expect(s.messages(conversation).map((m) => m.role)).toEqual(["user", "assistant"]);
  calls = 0;
  await expect(context(s, failing(9, invalid)).turn(conversation, "two")).rejects.toThrow(
    "invalid output",
  );
  expect(calls).toBe(2);
  calls = 0;
  await expect(
    context(s, failing(9, new Error("CLI failed"))).turn(conversation, "three"),
  ).rejects.toThrow("CLI failed");
  expect(calls).toBe(1);
});

it("refuses foreign conversation access", async () => {
  const { s } = setup();
  s.ensureAssistant("other");
  const other = s.createConversation("other");
  await expect(context(s).turn(other, "hi")).rejects.toThrow("Unknown assistant");
});

it("a deletion revision is effective before memory reconciliation and even on the first context turn", async () => {
  const { s, conversation } = setup();
  memory(s);
  const message = s.appendMessage({
    version: 1,
    id: "old",
    conversationId: conversation,
    role: "user",
    text: "private-stale-claim",
    createdAt: now,
  });
  s.putCheckpoint({
    version: 1,
    conversationId: conversation,
    throughMessageId: message.id,
    summary: JSON.stringify({ ...checkpoint, intent: "private-stale-claim" }),
    updatedAt: now,
  });
  s.putSource({ ...source, revision: "r2", deleted: true, text: "" });
  const generate: typeof generateAssistant = async (r, schema) => {
    expect((r as AssistantGenerationRequest).task).not.toContain("private-stale-claim");
    expect(seed(r).memories).toEqual([]);
    expect(seed(r).evidence).toEqual([]);
    expect(seed(r).pendingQuestions).toEqual([{ id: expect.any(String), text: null }]);
    return createFakeAssistantGenerator({
      ...output,
      checkpoint: { ...checkpoint, openQuestions: [] },
      questionEvidence: [],
      retainedQuestionIds: seed(r).pendingQuestions.map((q: { id: string }) => q.id),
    })(r, schema);
  };
  expect((await context(s, generate).turn(conversation, "continue")).diagnostics.contextReset).toBe(
    true,
  );
});

it("unanswered checkpoint questions cannot be silently dropped to fit a successor", async () => {
  const { s, conversation } = setup();
  await context(s).turn(conversation, "hi");
  const answered = {
    ...output,
    questionEvidence: [],
    checkpoint: { ...checkpoint, openQuestions: [] },
  };
  await context(s, createFakeAssistantGenerator(answered)).turn(conversation, "continue");
  expect(s.pendingQuestions(conversation).map((q) => q.text)).toEqual(["Which day?"]);
  expect(JSON.parse(s.getCheckpoint(conversation)!.summary).openQuestions).toEqual(["Which day?"]);
  const resolved = { ...answered, resolvedQuestions: ["Which day?"] };
  await context(s, createFakeAssistantGenerator(resolved)).turn(conversation, "Monday");
  expect(JSON.parse(s.getCheckpoint(conversation)!.summary).openQuestions).toEqual([]);
});

it("owner-corrected memory survives a later source revision without using superseded excerpts", async () => {
  const { s, conversation } = setup();
  memory(s);
  s.correctMemory("memory", "corrected-authority", now);
  s.putSource({
    ...source,
    revision: "r2",
    fetchedAt: "2026-12-02T09:00:00.000Z",
    text: "new synthetic source revision",
  });
  const generate: typeof generateAssistant = async (r, schema) => {
    expect(seed(r).memories[0].value).toBe("corrected-authority");
    expect(
      seed(r).evidence.every((e: { ref: { revision: string } }) => e.ref.revision === "r2"),
    ).toBe(true);
    return createFakeAssistantGenerator(output)(r, schema);
  };
  await context(s, generate).turn(conversation, "continue");
});

it("late older revisions cannot revive evidence after a newer deletion", async () => {
  const { s, conversation } = setup();
  s.putSource({
    ...source,
    revision: "r2",
    fetchedAt: "2026-12-02T10:00:00.000Z",
    text: "",
    deleted: true,
  });
  s.putSource(source);
  const generate: typeof generateAssistant = async (r, schema) => {
    expect(seed(r).evidence).toEqual([]);
    return createFakeAssistantGenerator(output)(r, schema);
  };
  await context(s, generate).turn(conversation, "continue");
});

it("completed dispatch history stays durable without crowding out pending confirmations", async () => {
  const { s, conversation } = setup();
  for (let i = 0; i < 100; i++) {
    const id = `done-${i}`;
    s.putItem({
      version: 1,
      id,
      assistantId: "owner",
      kind: "dispatch",
      state: "accepted",
      sourceRefs: [],
      whyNow: "synthetic",
      dueAt: null,
    });
    s.confirmAction({
      version: 1,
      id,
      assistantId: "owner",
      itemId: id,
      key: id,
      payload: {},
      confirmedAt: now,
    });
    s.recordDispatch(id, `dispatch-${i}`);
    s.putItem({ ...s.getItem(id)!, state: "completed" });
  }
  const generate: typeof generateAssistant = async (r, schema) => {
    expect(seed(r).actions).toEqual([]);
    expect(seed(r).pending).toEqual([]);
    return createFakeAssistantGenerator(output)(r, schema);
  };
  await context(s, generate).turn(conversation, "continue");
  expect(s.actions("owner")).toHaveLength(100);
});

it("new unrelated evidence preserves the pending question while revoked evidence invalidates it", async () => {
  const { s, conversation } = setup();
  const service = context(s);
  await service.turn(conversation, "keep this question");
  s.putSource(source);
  const generate: typeof generateAssistant = async (r, schema) => {
    expect(seed(r).checkpoint.openQuestions).toEqual(["Which day?"]);
    return createFakeAssistantGenerator(output)(r, schema);
  };
  expect(
    (await context(s, generate).turn(conversation, "continue", true)).diagnostics.contextReset,
  ).toBe(false);
});

it.each(["correction", "forget", "permission", "delete"])(
  "%s preserves unrelated question identity across forced rotation and redacts dependent private text",
  async (change) => {
    const dir = mkdtempSync(join(tmpdir(), "assistant-question-"));
    dirs.push(dir);
    const file = join(dir, "assistant.sqlite");
    const { s, conversation } = setup(open(file));
    memory(s);
    const privateQuestion = "Which private synthetic short preference?";
    await context(
      s,
      createFakeAssistantGenerator({
        ...output,
        checkpoint: { ...checkpoint, openQuestions: ["Which day?", privateQuestion] },
        questionEvidence: [
          ...output.questionEvidence,
          { question: privateQuestion, memoryIds: [], evidenceIds: [ref] },
        ],
      }),
    ).turn(conversation, "synthetic question fixture");
    const before = s.pendingQuestions(conversation);
    const safeId = before[0]!.id,
      privateId = before[1]!.id;
    if (change === "correction") s.correctMemory("memory", "corrected synthetic authority", now);
    if (change === "forget") s.forgetMemory("memory");
    if (change === "permission")
      s.putCoverage({
        version: 1,
        sourceKind: "chat",
        accountId: "fixture",
        scope: "all",
        status: "unauthorized",
        lastSuccessAt: null,
        coveredFrom: null,
        coveredTo: null,
        reason: "synthetic",
      });
    if (change === "delete")
      s.putSource({
        ...source,
        revision: "r2",
        fetchedAt: "2026-12-02T09:00:00.000Z",
        deleted: true,
        text: "",
      });
    // Redaction is durable at mutation time, before the next context controller runs.
    expect(s.pendingQuestions(conversation).map((q) => ({ id: q.id, text: q.text }))).toEqual([
      { id: safeId, text: "Which day?" },
      { id: privateId, text: null },
    ]);
    s.close();
    stores.delete(s);
    const recovered = open(file);
    const generate: typeof generateAssistant = async (r, schema) => {
      const input = seed(r);
      expect(input.checkpoint).toBeNull();
      expect(input.recent).toEqual([]);
      expect(input.pendingQuestions).toEqual([
        { id: safeId, text: "Which day?" },
        { id: privateId, text: null },
      ]);
      expect(JSON.stringify(input)).not.toContain(privateQuestion);
      expect(JSON.stringify(input)).not.toContain(source.text);
      if (change === "correction")
        expect(input.memories[0].value).toBe("corrected synthetic authority");
      else {
        expect(input.memories).toEqual([]);
        expect(input.evidence).toEqual([]);
      }
      expect(
        estimateContextTokens((r as AssistantGenerationRequest).task) + CONTEXT_LIMITS.outputTokens,
      ).toBeLessThanOrEqual(8000);
      return createFakeAssistantGenerator({
        ...output,
        questionEvidence: [],
        checkpoint: { ...checkpoint, openQuestions: [] },
        retainedQuestionIds: [privateId],
      })(r, schema);
    };
    const service = context(recovered, generate);
    await service.turn(conversation, "continue", true);
    expect(recovered.pendingQuestions(conversation).map((q) => q.id)).toEqual([safeId, privateId]);
    const retained = { ...output, retainedQuestionIds: [privateId] };
    await context(recovered, createFakeAssistantGenerator(retained)).turn(
      conversation,
      "continue",
      true,
    );
    expect(recovered.pendingQuestions(conversation).map((q) => q.id)).toEqual([safeId, privateId]);
    // Redacted questions require their stable ID; they cannot be reconstructed or resolved by old text.
    await context(
      recovered,
      createFakeAssistantGenerator({
        ...retained,
        checkpoint: { ...checkpoint, openQuestions: ["Which day?", privateQuestion] },
      }),
    ).turn(conversation, "continue", true);
    expect(recovered.getCheckpoint(conversation)!.summary).not.toContain(privateQuestion);
    expect(recovered.pendingQuestions(conversation).map((q) => q.id)).toEqual([safeId, privateId]);
    await context(
      recovered,
      createFakeAssistantGenerator({
        ...output,
        questionEvidence: [],
        checkpoint: { ...checkpoint, openQuestions: [] },
        resolvedQuestions: ["Which day?", privateId],
      }),
    ).turn(conversation, "Monday; acknowledge redacted question", true);
    expect(recovered.pendingQuestions(conversation)).toEqual([]);
  },
);

it("questions without provenance are conservatively redacted on forget, never silently lost", async () => {
  const { s, conversation } = setup();
  memory(s);
  await context(
    s,
    createFakeAssistantGenerator({ version: 1, reply: "synthetic", checkpoint }),
  ).turn(conversation, "synthetic");
  const id = s.pendingQuestions(conversation)[0]!.id;
  s.forgetMemory("memory");
  expect(s.pendingQuestions(conversation)[0]!.text).toBeNull();
  await context(
    s,
    createFakeAssistantGenerator({
      ...output,
      questionEvidence: [],
      checkpoint: { ...checkpoint, openQuestions: [] },
      resolvedQuestions: ["Which day?"],
    }),
  ).turn(conversation, "continue", true);
  expect(s.pendingQuestions(conversation)).toMatchObject([{ id, text: null }]);
  await context(
    s,
    createFakeAssistantGenerator({
      ...output,
      questionEvidence: [],
      checkpoint: { ...checkpoint, openQuestions: [] },
      retainedQuestionIds: [id],
    }),
  ).turn(conversation, "continue", true);
  expect(s.pendingQuestions(conversation)).toMatchObject([{ id, text: null }]);
});

it("mandatory pending questions cannot be dropped to fit the seed budget", async () => {
  const { s, conversation } = setup();
  await context(s).turn(conversation, "question");
  const questions = s.pendingQuestions(conversation);
  let called = false;
  await expect(
    context(
      s,
      async () => {
        called = true;
        throw Error("must not generate");
      },
      { instructions: "x".repeat(4096) },
    ).turn(conversation, "continue", true),
  ).rejects.toThrow("budget");
  expect(called).toBe(false);
  expect(s.pendingQuestions(conversation)).toEqual(questions);
});

it.each(["correction", "forget"])(
  "upgrades legacy pending questions before %s can delete checkpoints",
  async (change) => {
    const dir = mkdtempSync(join(tmpdir(), "assistant-legacy-question-"));
    dirs.push(dir);
    const file = join(dir, "assistant.sqlite");
    const { s, conversation } = setup(open(file));
    memory(s);
    await context(s).turn(conversation, "synthetic legacy fixture");
    s.close();
    stores.delete(s);
    const legacy = new DatabaseSync(file);
    legacy.exec("DROP TABLE assistant_questions");
    legacy.close();
    const recovered = open(file);
    const id = recovered.pendingQuestions(conversation)[0]!.id;
    if (change === "correction") recovered.correctMemory("memory", "new synthetic value", now);
    else recovered.forgetMemory("memory");
    expect(recovered.getCheckpoint(conversation)).toBeUndefined();
    expect(recovered.pendingQuestions(conversation)).toMatchObject([{ id, text: null }]);
    const generate: typeof generateAssistant = async (r, schema) => {
      expect(seed(r).pendingQuestions).toEqual([{ id, text: null }]);
      return createFakeAssistantGenerator({
        ...output,
        questionEvidence: [],
        checkpoint: { ...checkpoint, openQuestions: [] },
      })(r, schema);
    };
    await context(recovered, generate).turn(conversation, "continue", true);
    expect(recovered.getCheckpoint(conversation)).toBeUndefined();
    expect(recovered.pendingQuestions(conversation)).toMatchObject([{ id, text: null }]);
  },
);

it("restoring permission cannot revive redacted questions, history or an in-flight completion", async () => {
  const { s, conversation } = setup();
  memory(s);
  await context(
    s,
    createFakeAssistantGenerator({ version: 1, reply: "private synthetic answer", checkpoint }),
  ).turn(conversation, "private synthetic turn");
  const id = s.pendingQuestions(conversation)[0]!.id;
  const coverage = {
    version: 1 as const,
    sourceKind: "chat" as const,
    accountId: "fixture",
    scope: "all",
    status: "unauthorized" as const,
    lastSuccessAt: null,
    coveredFrom: null,
    coveredTo: null,
    reason: "synthetic",
  };
  const generate: typeof generateAssistant = async (r, schema) => {
    s.putCoverage(coverage);
    s.putCoverage({ ...coverage, status: "ok" });
    return createFakeAssistantGenerator(output)(r, schema);
  };
  await expect(context(s, generate).turn(conversation, "continue", true)).rejects.toThrow(
    "source-change",
  );
  expect(s.getCheckpoint(conversation)).toBeUndefined();
  expect(s.contextMessages(conversation)).toEqual([]);
  expect(s.pendingQuestions(conversation)).toMatchObject([{ id, text: null }]);
  await context(s, async (r, schema) => {
    expect(seed(r).checkpoint).toBeNull();
    expect(seed(r).recent).toEqual([]);
    expect(seed(r).pendingQuestions).toEqual([{ id, text: null }]);
    return createFakeAssistantGenerator({
      ...output,
      questionEvidence: [],
      checkpoint: { ...checkpoint, openQuestions: [] },
      retainedQuestionIds: [id],
    })(r, schema);
  }).turn(conversation, "continue", true);
});

it("keeps confirmed work and answers chat with a large backlog of proposals and uncertain claims", async () => {
  const { s, conversation } = setup();
  memory(s);
  items(s);
  for (let i = 0; i < 140; i++) {
    s.putItem({ ...s.getItem("pending")!, id: "proposal-" + i, state: "proposed" });
    s.putMemory({
      ...s.getMemory("memory")!,
      id: "claim-" + i,
      state: "uncertain",
      kind: "commitment",
    });
  }
  const result = await context(s, async (r, schema) => {
    expect(seed(r).pending).toContainEqual(expect.objectContaining({ id: "pending" }));
    expect(seed(r).coverage.omittedProposals).toBeGreaterThan(0);
    expect(seed(r).user).toBe("Where do I enable Calendar?");
    return createFakeAssistantGenerator(output)(r, schema);
  }).turn(conversation, "Where do I enable Calendar?");
  expect(result.diagnostics.omittedMemories).toBeGreaterThan(0);
  expect(s.items("owner")).toHaveLength(142);
});
