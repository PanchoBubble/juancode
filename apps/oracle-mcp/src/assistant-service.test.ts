import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it, vi } from "vitest";
import { AssistantStore } from "./assistant-store.ts";
import {
  AssistantService,
  MessageTooLong,
  type AssistantAdapter,
  type OwnerNotify,
} from "./assistant-service.ts";
import { createFixtureSourceAdapter } from "./assistant-sources.ts";
import type { SourceRecord } from "./assistant-types.ts";
import { z } from "zod";
import { createSlackSource } from "./assistant-slack-source.ts";
import { createGmailSource, GMAIL_READONLY_SCOPE } from "./assistant-gmail-source.ts";
import type { generateAssistant } from "./assistant-runner.ts";

const time = "2026-12-02T12:00:00.000Z";
const text = "I prefer risk review before email.";
const source = {
  version: 1 as const,
  sourceKind: "slack" as const,
  accountId: "synthetic",
  externalId: "m1",
  revision: "1",
  threadId: "t1",
  authorId: "owner",
  occurredAt: time,
  fetchedAt: time,
  uri: "https://example.test/synthetic",
  text,
  ownerAuthored: true,
};
const coverage = {
  version: 1 as const,
  sourceKind: "slack" as const,
  accountId: "synthetic",
  scope: "selected-channel",
  status: "fixture" as const,
  lastSuccessAt: time,
  coveredFrom: null,
  coveredTo: null,
  reason: "Synthetic only",
};
const stores: AssistantStore[] = [];
const services: AssistantService[] = [];
const dirs: string[] = [];
afterEach(async () => {
  for (const s of services.splice(0)) await s.stop();
  for (const s of stores.splice(0)) s.close();
  for (const d of dirs.splice(0)) rmSync(d, { recursive: true, force: true });
  vi.useRealTimers();
});
const storeAt = (path = ":memory:") => {
  const s = new AssistantStore(path);
  stores.push(s);
  return s;
};
const directory = () => {
  const d = mkdtempSync(join(tmpdir(), "assistant-service-synthetic-"));
  dirs.push(d);
  return d;
};
function generator(store: AssistantStore): typeof generateAssistant {
  return async (input, schema) => {
    const request = input as { task: string; evidence: SourceRecord[] };
    if (request.task.startsWith("Extract")) {
      const s = request.evidence[0]!;
      return schema.parse({
        version: 1,
        claims: [
          {
            kind: "preference",
            subject: "owner:owner",
            predicate: "review_order",
            value: s.text,
            scope: JSON.parse(request.task.match(/Scope: ("[^"\n]+")/)![1]!),
            confidence: 0.95,
            quote: s.text,
          },
        ],
      });
    }
    if (request.task.startsWith("Return JSON"))
      return schema.parse({
        version: 1,
        reply: "Saved preference for risk review.",
        checkpoint: {
          intent: "Risk review",
          decisions: [],
          openQuestions: [],
          memoryIds: [],
          evidenceIds: [],
        },
      });
    const memory = store.memories("owner").find((m) => m.state === "active");
    return schema.parse({
      version: 1,
      suggestions: memory
        ? [
            {
              workRef: memory.scope,
              whyNow: `Prioritize ${memory.value}`,
              nextSteps: ["Review risk list"],
              uncertainty: "External sources may be unavailable",
              memoryIds: [memory.id],
              evidenceIds: memory.sourceRefs,
            },
          ]
        : [],
    });
  };
}
function setup(store = storeAt(), options: ConstructorParameters<typeof AssistantService>[1] = {}) {
  const service = new AssistantService(store, {
    now: () => time,
    generate: generator(store),
    ...options,
  });
  services.push(service);
  return service;
}
const enable = (s: AssistantService, key = "consent") =>
  s.mutate({
    version: 1,
    key,
    type: "source",
    sourceKind: "chat",
    accountId: "owner",
    enabled: true,
    disclosure: "analysis-v1",
  });
const chat = (key = "message") => ({
  version: 1,
  key,
  type: "message",
  conversationId: "owner-assistant-chat",
  text,
});
const refresh = (key = "refresh") => ({
  version: 1,
  key,
  type: "refresh",
  timezone: "Europe/London",
});

describe("owner-local assistant composition", () => {
  it("refuses a user turn that cannot fit the context budget with a reason the app shows", async () => {
    const s = setup();
    await enable(s);
    await expect(s.mutate({ ...chat(), text: "€".repeat(1600) })).rejects.toThrow(MessageTooLong);
  });
  it("persists owner chat before generation, deduplicates retries, extracts memory, plans and survives restart", async () => {
    const path = join(directory(), "synthetic.sqlite");
    const store = storeAt(path);
    const generate = vi.fn(generator(store));
    const registry = {
      sources: () => [createFixtureSourceAdapter({ version: 1, coverage, records: [source] })],
      identities: { '["slack","synthetic","owner"]': "owner:owner" },
      threadScopes: { '["slack","synthetic","t1"]': "owner-assistant" },
    };
    const s = setup(store, {
      ...registry,
      generate: async (request, schema, options) =>
        schema.parse(await generate(request, schema, options)),
    });
    expect(
      s
        .snapshot()
        .coverage.map((c) => c.status)
        .sort(),
    ).toEqual(
      [
        "disabled",
        "disabled",
        ...Array(5).fill("unavailable"), // gmail, slack, call, github, beads
      ].sort(),
    );
    await expect(s.mutate(chat())).rejects.toThrow();
    expect(store.messages(s.conversationId)).toHaveLength(0);
    await enable(s);
    expect(s.snapshot().coverage.find((c) => c.sourceKind === "chat")?.status).toBe("ok");
    const reply = await s.mutate(chat());
    expect(reply.messages.map((m) => m.role)).toEqual(["user", "assistant"]);
    await vi.waitFor(() => expect(s.memories().memories[0]?.value).toBe(text));
    await s.mutate(chat());
    expect(generate).toHaveBeenCalledTimes(2);
    await s.mutate({
      version: 1,
      key: "fixture-slack",
      type: "source",
      sourceKind: "slack",
      accountId: "synthetic",
      enabled: true,
      disclosure: "analysis-v1",
    });
    const plan = await s.mutate(refresh());
    const listed = s.memories();
    expect(listed.memories[0]?.sourceRefs).toHaveLength(2);
    // The snapshot leaves memories out; their route carries the evidence they cite.
    expect(plan.memories).toEqual([]);
    expect(listed.sources.map((r) => r.sourceKind).sort()).toEqual(["chat", "slack"]);
    expect(plan.brief?.coverage.find((c) => c.sourceKind === "slack")?.status).toBe("fixture");
    expect(plan.brief?.itemIds).toHaveLength(1);
    expect(plan.items[0]?.whyNow).toContain(text);
    expect(plan.brief?.coverage.find((c) => c.sourceKind === "gmail")?.status).toBe("unavailable");
    // The refresh posts its written brief into the chat, once.
    expect(plan.messages.map((m) => m.role)).toEqual(["user", "assistant", "assistant"]);
    expect(plan.messages[2]!.text).toContain("**Suggested tasks**");
    await s.stop();
    store.close();
    stores.splice(stores.indexOf(store), 1);
    const reopened = setup(storeAt(path), registry);
    expect(reopened.snapshot().coverage.find((c) => c.sourceKind === "slack")?.status).toBe(
      "fixture",
    );
    expect(reopened.snapshot().messages).toHaveLength(3);
    expect((await reopened.mutate(chat())).messages).toHaveLength(3);
    expect(reopened.snapshot().brief?.id).toBe(plan.brief?.id);
    expect(reopened.memories().memories[0]?.value).toBe(text);
  });

  it("still plans the day when memory extraction rejects a claim", async () => {
    const store = storeAt();
    const base = generator(store);
    const s = setup(store, {
      sources: () => [createFixtureSourceAdapter({ version: 1, coverage, records: [source] })],
      generate: async (request, schema, options) =>
        (request as { task: string }).task.startsWith("Extract")
          ? schema.parse({
              version: 1,
              claims: [
                {
                  kind: "preference",
                  subject: "Maya Chen",
                  predicate: "review_order",
                  value: text,
                  scope: "anything",
                  confidence: 0.9,
                  quote: text,
                },
              ],
            })
          : base(request, schema, options),
    });
    await enable(s);
    await s.mutate({
      version: 1,
      key: "fixture-slack",
      type: "source",
      sourceKind: "slack",
      accountId: "synthetic",
      enabled: true,
      disclosure: "analysis-v1",
    });
    const plan = await s.mutate(refresh());
    expect(plan.brief).toBeDefined();
    expect(plan.memories).toEqual([]);
  });

  it("marks a card done while a refresh waits on the model, and the refresh keeps it done", async () => {
    const store = storeAt();
    let release = () => {};
    let hold = false;
    const real = generator(store);
    const s = setup(store, {
      generate: async (...args) => {
        if (hold) await new Promise<void>((r) => (release = r));
        return real(...args);
      },
    });
    await enable(s);
    await s.mutate(chat());
    await s.mutate(refresh());
    const card = s.snapshot().items.find((i) => i.kind === "suggestion" && i.state === "proposed")!;
    hold = true;
    const slow = s.mutate(refresh("slow-refresh"));
    await new Promise((r) => setTimeout(r, 10)); // the refresh is now inside the model call
    const started = performance.now();
    const done = await s.mutate({
      version: 1,
      key: "done",
      type: "item",
      itemId: card.id,
      action: "done",
    });
    const ms = performance.now() - started;
    expect(done.items.find((i) => i.id === card.id)?.state).toBe("completed");
    expect(ms).toBeLessThan(250); // juancode-c41p: queued behind the refresh it waited for the model
    hold = false;
    release();
    await slow;
    expect(s.store.getItem(card.id)?.state).toBe("completed");
  });

  it("'→ Task' moves a card out of the inbox, keeps its state, and survives a refresh", async () => {
    const s = setup();
    await enable(s);
    await s.mutate(chat());
    await s.mutate(refresh());
    const card = s.snapshot().items.find((i) => i.kind === "suggestion" && i.state === "proposed")!;
    expect(card.triagedAt).toBeUndefined();
    const after = await s.mutate({
      version: 1,
      key: "task",
      type: "item",
      itemId: card.id,
      action: "task",
    });
    const triaged = after.items.find((i) => i.id === card.id)!;
    expect(triaged.state).toBe("proposed");
    expect(triaged.triagedAt).toBeDefined();
    await s.mutate(refresh("again"));
    expect(s.store.getItem(card.id)?.triagedAt).toBe(triaged.triagedAt);
  });

  it("round trips correction, forget, snooze/done/dismiss, schedule and idempotency conflict without resurrection", async () => {
    const s = setup();
    await enable(s);
    await s.mutate(chat());
    await s.mutate(refresh());
    const memory = s.memories().memories[0]!;
    await s.mutate({
      version: 1,
      key: "correct",
      type: "correct",
      memoryId: memory.id,
      value: "Owner exact edit",
    });
    expect(s.memories().memories[0]?.ownerOverride).toBe(true);
    await expect(
      s.mutate({
        version: 1,
        key: "correct",
        type: "correct",
        memoryId: memory.id,
        value: "Different",
      }),
    ).rejects.toThrow("conflict");
    expect(s.memories().memories[0]?.value).toBe("Owner exact edit");
    const item = {
      version: 1 as const,
      assistantId: "owner",
      id: "reminder",
      kind: "reminder" as const,
      state: "proposed" as const,
      sourceRefs: [],
      whyNow: "Synthetic reminder",
      dueAt: "2026-12-02T13:00:00.000Z",
    };
    s.store.putItem(item);
    await s.mutate({
      version: 1,
      key: "schedule",
      type: "schedule",
      disclosure: "analysis-v1",
      schedule: {
        version: 1,
        id: "r1",
        assistantId: "owner",
        kind: "reminder",
        timezone: "UTC",
        expression: "once",
        enabled: true,
        dueAt: item.dueAt,
        itemId: item.id,
      },
    });
    for (const [key, action, state] of [
      ["snooze", "snooze", "snoozed"],
      ["done", "done", "completed"],
      ["dismiss", "dismiss", "completed"],
    ]) {
      await s.mutate({
        version: 1,
        key,
        type: "item",
        itemId: item.id,
        action,
        ...(action === "snooze" ? { until: "2026-12-02T14:00:00.000Z" } : {}),
      });
      expect(s.store.getItem(item.id)?.state).toBe(state);
    }
    expect(s.scheduler.deliverableOutbox()).toEqual([]);
    await s.mutate({ version: 1, key: "forget", type: "forget", memoryId: memory.id });
    await s.mutate(refresh("after-forget"));
    expect(s.snapshot().items.filter((i) => i.state === "proposed")).toEqual([]);
    expect(s.snapshot().sources).toEqual([]);
    expect(s.memories().sources).toEqual([]);
    // Only the brief written after the forget is still context.
    expect(s.store.contextMessages(s.conversationId).map((m) => m.id)).toEqual([
      expect.stringMatching(/^brief:refresh-/),
    ]);
    expect(s.snapshot().messages.filter((m) => !m.id.startsWith("brief:"))).toHaveLength(2);
  });

  it("clearing a card removes it from the snapshot and a producer rewriting its id cannot bring it back", async () => {
    const s = setup();
    await enable(s);
    const item = {
      version: 1 as const,
      assistantId: "owner",
      id: "plan:abc",
      kind: "suggestion" as const,
      state: "proposed" as const,
      sourceRefs: [],
      whyNow: "Reply to Ana",
      dueAt: null,
    };
    s.store.putItem(item);
    await s.mutate({ version: 1, key: "clear", type: "item", itemId: item.id, action: "dismiss" });
    expect(s.snapshot().items.map((i) => i.id)).not.toContain(item.id);
    expect(s.store.getItem(item.id)).toBeUndefined();
    s.store.putItem({ ...item, whyNow: "Reply to Ana, now urgent" });
    expect(s.snapshot().items.map((i) => i.id)).not.toContain(item.id);
  });

  it("serializes bounded fixture adapter polls, stores same-store cursors and does not analyze denied sources", async () => {
    const read = vi.fn(
      createFixtureSourceAdapter({ version: 1, coverage, records: [source] }).readPage,
    );
    const store = storeAt();
    const generate = vi.fn(generator(store));
    const s = setup(store, {
      generate: async (request, schema, options) =>
        schema.parse(await generate(request, schema, options)),
      sources: () => [
        { sourceKind: "slack", accountId: "synthetic", scope: coverage.scope, readPage: read },
      ],
      identities: { '["slack","synthetic","owner"]': "owner:owner" },
      threadScopes: { '["slack","synthetic","t1"]': "synthetic-work" },
    });
    await enable(s);
    await s.mutate({
      version: 1,
      key: "slack-consent",
      type: "source",
      sourceKind: "slack",
      accountId: "synthetic",
      enabled: true,
      disclosure: "analysis-v1",
    });
    await Promise.all([s.mutate(refresh("r1")), s.mutate(refresh("r2"))]);
    expect(read).toHaveBeenCalledTimes(2);
    expect(
      s.snapshot().coverage.find((c) => c.sourceKind === "slack" && c.accountId === "synthetic")
        ?.status,
    ).toBe("fixture");
    expect(s.memories().memories[0]?.value).toBe(text);
    const previous = generate.mock.calls.length;
    await s.mutate({
      version: 1,
      key: "disconnect",
      type: "source",
      sourceKind: "slack",
      accountId: "synthetic",
      enabled: false,
      purge: false,
    });
    s.store.putSource({ ...source, externalId: "queued", revision: "2" });
    await s.memory.runPending();
    expect(generate).toHaveBeenCalledTimes(previous);
    expect(s.store.sources().some((r) => r.text === text)).toBe(true);
    await s.mutate({
      version: 1,
      key: "purge",
      type: "source",
      sourceKind: "slack",
      accountId: "synthetic",
      enabled: false,
      purge: true,
    });
    expect(s.store.sources().every((r) => r.text === "")).toBe(true);
  });

  it("interrupts generation on consent withdrawal, keeps one recoverable message and fences late results", async () => {
    let entered!: () => void;
    const ready = new Promise<void>((r) => {
      entered = r;
    });
    let release!: () => void;
    const wait = new Promise<void>((r) => {
      release = r;
    });
    const store = storeAt();
    const normal = generator(store);
    const s = setup(store, {
      generate: async (req, schema, options) => {
        entered();
        await wait;
        expect(options?.signal?.aborted).toBe(true);
        return normal(req, schema, options);
      },
    });
    await enable(s);
    const turn = s.mutate(chat());
    const refused = expect(turn).rejects.toThrow();
    await ready;
    expect(s.snapshot().messages).toHaveLength(1);
    const queued = s.mutate({ ...chat("queued"), text: "Must not be analyzed after withdrawal" });
    const queuedRefused = expect(queued).rejects.toThrow();
    const disconnect = s.mutate({
      version: 1,
      key: "withdraw",
      type: "source",
      sourceKind: "chat",
      accountId: "owner",
      enabled: false,
      purge: false,
    });
    release();
    await refused;
    await queuedRefused;
    await disconnect;
    expect(s.snapshot().messages).toHaveLength(1);
    expect(s.snapshot().recovery).toBeNull();
    await expect(s.mutate(chat())).rejects.toThrow();
    expect(s.snapshot().messages).toHaveLength(1);
    expect(s.memories().memories).toEqual([]);
  });

  it("requires explicit source and file consent; restart never renews a file selection", async () => {
    const path = join(directory(), "synthetic.sqlite");
    const s = setup(storeAt(path));
    await enable(s);
    await expect(
      s.mutate({
        version: 1,
        key: "bad",
        type: "source",
        sourceKind: "gmail",
        accountId: "real",
        enabled: true,
        disclosure: "analysis-v1",
      }),
    ).rejects.toThrow();
    const file = join(directory(), "synthetic-notes.md");
    writeFileSync(file, "Selected synthetic notes only");
    await expect(
      s.mutate({
        version: 1,
        key: "no-consent",
        type: "importCall",
        selectedPath: file,
        documentId: "selected",
        format: "notes",
      }),
    ).rejects.toThrow();
    // No claims avoids asserting unknown note authorship or event dates.
    const importer = setup(s.store, {
      generate: async (_req, schema) => schema.parse({ version: 1, claims: [] }),
    });
    await importer.mutate({
      version: 1,
      key: "import",
      type: "importCall",
      selectedPath: file,
      documentId: "selected",
      format: "notes",
      disclosure: "analysis-v1",
    });
    expect(s.store.sources().find((r) => r.sourceKind === "call")?.text).toContain(
      "Selected synthetic notes",
    );
    expect(
      s.store
        .coverage()
        .find((c) => c.sourceKind === "call" && c.accountId.startsWith("owner-selected-call"))
        ?.status,
    ).toBe("partial");
    await importer.stop();
    await s.stop();
    s.store.close();
    stores.splice(stores.indexOf(s.store), 1);
    const reopened = setup(storeAt(path));
    expect(
      reopened.snapshot().coverage.find((c) => c.accountId.startsWith("owner-selected-call"))
        ?.status,
    ).toBe("disabled");
    await expect(
      reopened.mutate({
        version: 1,
        key: "renew",
        type: "source",
        sourceKind: "call",
        accountId: reopened
          .snapshot()
          .coverage.find((c) => c.accountId.startsWith("owner-selected-call"))!.accountId,
        enabled: true,
        disclosure: "analysis-v1",
      }),
    ).rejects.toThrow();
  });

  it("owns one timer and stops without queued workers; preserves durable polling/backoff across restart", async () => {
    vi.useFakeTimers();
    const read = vi.fn(async () => ({
      version: 1 as const,
      records: [],
      nextCursor: null,
      coverage: {
        ...coverage,
        status: "partial" as const,
        reason: "Rate limited; honor Retry-After",
      },
    }));
    const path = join(directory(), "synthetic.sqlite");
    const options = {
      sources: () => [
        {
          sourceKind: "slack",
          accountId: "synthetic",
          scope: coverage.scope,
          readPage: read,
        } satisfies AssistantAdapter,
      ],
    };
    const s = setup(storeAt(path), options);
    await enable(s);
    await s.mutate({
      version: 1,
      key: "enable-slack",
      type: "source",
      sourceKind: "slack",
      accountId: "synthetic",
      enabled: true,
      disclosure: "analysis-v1",
    });
    await s.mutate(refresh());
    s.start();
    s.start();
    await vi.advanceTimersByTimeAsync(180_000);
    expect(read).toHaveBeenCalledTimes(1);
    expect(vi.getTimerCount()).toBe(1);
    await s.stop();
    expect(vi.getTimerCount()).toBe(0);
    s.store.close();
    stores.splice(stores.indexOf(s.store), 1);
    const reopened = setup(storeAt(path), options);
    await reopened.mutate(refresh("restart"));
    expect(read).toHaveBeenCalledTimes(1);
  });

  it("composes configured Gmail using the same store and keeps absent approved credentials unavailable", async () => {
    const s = setup(storeAt(), {
      sources: (store) => [
        createGmailSource(
          {
            accountId: "synthetic@example.test",
            labelIds: ["INBOX"],
            excludedLabelIds: [],
            from: "2026-12-01T00:00:00Z",
            to: "2026-12-03T00:00:00Z",
            readAndAnalyze: true,
            synthetic: true,
          },
          { store },
        ),
      ],
    });
    await enable(s);
    await s.mutate({
      version: 1,
      key: "gmail",
      type: "source",
      sourceKind: "gmail",
      accountId: "synthetic@example.test",
      enabled: true,
      disclosure: "analysis-v1",
    });
    await s.mutate(refresh());
    expect(
      s.snapshot().coverage.find((c) => c.accountId === "synthetic@example.test")?.status,
    ).toBe("unavailable");
    expect(s.store.sources()).toEqual([]);
  });
  it("does not carry consent to changed source scopes; requires purge before reauthorization", async () => {
    const path = join(directory(), "synthetic.sqlite");
    const make = (scope: string) => () => {
      const adapter = createFixtureSourceAdapter({
        version: 1,
        coverage: { ...coverage, scope },
        records: [source],
      });
      return [{ ...adapter, readPage: adapter.readPage }];
    };
    const first = setup(storeAt(path), {
      sources: make(coverage.scope),
      identities: { '["slack","synthetic","owner"]': "owner:owner" },
      threadScopes: { '["slack","synthetic","t1"]': "synthetic-work" },
    });
    await enable(first);
    await first.mutate({
      version: 1,
      key: "original-source",
      type: "source",
      sourceKind: "slack",
      accountId: "synthetic",
      enabled: true,
      disclosure: "analysis-v1",
    });
    await first.mutate(refresh());
    await first.stop();
    first.store.close();
    stores.splice(stores.indexOf(first.store), 1);
    const replacement = createFixtureSourceAdapter({
      version: 1,
      coverage: { ...coverage, scope: "different-channel" },
      records: [source],
    });
    const read = vi.fn(replacement.readPage);
    const next = setup(storeAt(path), {
      sources: () => [{ ...replacement, readPage: read }],
      generate: async (_req, schema) => schema.parse({ version: 1, suggestions: [] }),
    });
    await next.mutate(refresh("before-new-consent"));
    expect(read).not.toHaveBeenCalled();
    await expect(
      next.mutate({
        version: 1,
        key: "different-scope",
        type: "source",
        sourceKind: "slack",
        accountId: "synthetic",
        enabled: true,
        disclosure: "analysis-v1",
      }),
    ).rejects.toThrow();
    expect(read).not.toHaveBeenCalled();
    expect(next.snapshot().settings.find((s) => s.accountId === "synthetic")?.enabled).toBe(false);
    await next.mutate({
      version: 1,
      key: "keep-old-evidence",
      type: "source",
      sourceKind: "slack",
      accountId: "synthetic",
      enabled: false,
    });
    await expect(
      next.mutate({
        version: 1,
        key: "cannot-bypass-purge",
        type: "source",
        sourceKind: "slack",
        accountId: "synthetic",
        enabled: true,
        disclosure: "analysis-v1",
      }),
    ).rejects.toThrow();
    await next.mutate({
      version: 1,
      key: "purge-old-evidence",
      type: "source",
      sourceKind: "slack",
      accountId: "synthetic",
      enabled: false,
      purge: true,
    });
    await next.mutate({
      version: 1,
      key: "approve-current-scope",
      type: "source",
      sourceKind: "slack",
      accountId: "synthetic",
      enabled: true,
      disclosure: "analysis-v1",
    });
    expect(next.snapshot().settings.find((s) => s.accountId === "synthetic")?.enabled).toBe(true);
  });

  it("re-enabling a purged source after a scope change reads, extracts and plans again (juancode-79n2.1)", async () => {
    const path = join(directory(), "synthetic.sqlite");
    const registry = {
      identities: { '["slack","synthetic","owner"]': "owner:owner" },
      threadScopes: { '["slack","synthetic","t1"]': "synthetic-work" },
    };
    const slack = (key: string, enabled: boolean, purge?: boolean) => ({
      version: 1,
      key,
      type: "source",
      sourceKind: "slack",
      accountId: "synthetic",
      enabled,
      ...(enabled ? { disclosure: "analysis-v1" } : { purge }),
    });
    const firstStore = storeAt(path);
    const first = setup(firstStore, {
      ...registry,
      generate: generator(firstStore),
      sources: () => [createFixtureSourceAdapter({ version: 1, coverage, records: [source] })],
    });
    await enable(first);
    await first.mutate(slack("old-scope", true));
    await first.mutate(refresh());
    expect(first.store.memories("owner").some((m) => m.state === "active")).toBe(true);
    await first.stop();
    firstStore.close();
    stores.splice(stores.indexOf(firstStore), 1);

    const fresh = { ...source, externalId: "m2", text: "I prefer design review first." };
    const replacement = createFixtureSourceAdapter({
      version: 1,
      coverage: { ...coverage, scope: "new-scope" },
      records: [source, fresh], // m1 overlaps the purged old-scope record
    });
    const read = vi.fn(replacement.readPage);
    const store = storeAt(path);
    const next = setup(store, {
      ...registry,
      generate: generator(store),
      sources: () => [{ ...replacement, readPage: read }],
    });
    next.start(); // its first tick runs while slack is still off; the next is 60 s away
    await next.mutate(slack("purge", false, true));
    await next.mutate(slack("reenable", true));
    // No refresh: the re-enable alone triggers the read.
    await vi.waitFor(() => {
      expect(read).toHaveBeenCalled();
      expect(store.memories("owner").filter((m) => m.state === "active").length).toBeGreaterThan(0);
    });
    for (const r of [source, fresh]) {
      expect(store.isSuppressed(r)).toBe(false);
      expect(store.getSource(r)?.text).toBe(r.text);
    }
    const coverageRows = next.snapshot().coverage.filter((c) => c.accountId === "synthetic");
    expect(coverageRows.map((c) => c.scope)).toEqual(["new-scope"]);
    expect(store.sourceCursors("slack").every((c) => c.id.includes("new-scope"))).toBe(true);
    const plan = await next.mutate(refresh("after-reenable"));
    expect(next.memories().memories.some((m) => m.state === "active")).toBe(true);
    expect(plan.items.length).toBeGreaterThan(0);
  });

  it("propagates the scheduler deadline through analysis and drains cancellation before shutdown", async () => {
    vi.useFakeTimers();
    let entered!: () => void;
    const ready = new Promise<void>((resolve) => {
      entered = resolve;
    });
    let aborted = false;
    const store = storeAt();
    const normal = generator(store);
    const s = setup(store, {
      generate: async (input, schema, options) => {
        const task = (input as { task: string }).task;
        if (task.startsWith("Extract") || task.startsWith("Return JSON"))
          return normal(input, schema, options);
        entered();
        return new Promise<never>((_resolve, reject) => {
          options!.signal!.addEventListener(
            "abort",
            () => {
              aborted = true;
              reject(new Error("Synthetic cancellation"));
            },
            { once: true },
          );
        });
      },
    });
    await enable(s);
    await s.mutate(chat());
    await s.mutate({
      version: 1,
      key: "daily",
      type: "schedule",
      disclosure: "analysis-v1",
      schedule: {
        version: 1,
        id: "daily",
        assistantId: "owner",
        kind: "brief",
        expression: "0 8 * * *",
        timezone: "UTC",
        enabled: true,
      },
    });
    s.start();
    await ready;
    await vi.advanceTimersByTimeAsync(100_001);
    expect(aborted).toBe(true);
    expect(s.snapshot().brief).toBeUndefined();
    await s.stop();
    expect(vi.getTimerCount()).toBe(0);
  });
  it("says why a source was not read, and catches the brief up once when it comes back (juancode-g5ej.2)", async () => {
    let clock = time;
    const store = storeAt();
    const later = "2026-12-02T15:00:00.000Z";
    const s = setup(store, {
      now: () => clock,
      sources: () => [
        createFixtureSourceAdapter({
          version: 1,
          coverage: { ...coverage, lastSuccessAt: later },
          records: [source],
        }),
      ],
      identities: { '["slack","synthetic","owner"]': "owner:owner" },
      threadScopes: { '["slack","synthetic","t1"]': "synthetic-work" },
    });
    await enable(s);
    await s.mutate(refresh());
    // Slack is registered but awaiting consent: the footer names the time and the reason.
    expect(s.snapshot().brief?.text).toMatch(
      /_As of 12:00, not fully read: slack \(Configured scoped source; explicit analysis consent required\)\._/,
    );
    const catchups = () =>
      store.messages("owner-assistant-chat").filter((m) => m.id.startsWith("catchup:"));
    // Polling while slack is still off says nothing.
    const poll = () =>
      (s as unknown as { poll(signal: AbortSignal, force: boolean): Promise<void> }).poll(
        new AbortController().signal,
        true,
      );
    await poll();
    expect(catchups()).toHaveLength(0);

    clock = later;
    await s.mutate({
      version: 1,
      key: "enable-slack",
      type: "source",
      sourceKind: "slack",
      accountId: "synthetic",
      enabled: true,
      disclosure: "analysis-v1",
    });
    await poll();
    await poll();
    await poll();
    expect(catchups().map((m) => m.text)).toEqual([
      expect.stringMatching(/^Update: slack is being read now\. The brief as of 12:00 /),
    ]);
  });

  it("gives the scheduled brief's 60 s budget to the plan alone, not a slow source poll (juancode-66ma)", async () => {
    vi.useFakeTimers();
    const store = storeAt();
    const normal = generator(store);
    const fixture = createFixtureSourceAdapter({ version: 1, coverage, records: [source] });
    const wait = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));
    const s = setup(store, {
      sources: () => [
        {
          ...fixture,
          readPage: async (request) => (await wait(30_000), fixture.readPage(request)),
        },
      ],
      identities: { '["slack","synthetic","owner"]': "owner:owner" },
      threadScopes: { '["slack","synthetic","t1"]': "synthetic-work" },
      // The live planner took 33 s on the owner's data.
      generate: async (input, schema, options) => {
        const task = (input as { task: string }).task;
        if (!task.startsWith("Extract") && !task.startsWith("Return JSON")) await wait(33_000);
        return normal(input, schema, options);
      },
    });
    await enable(s);
    await s.mutate({
      version: 1,
      key: "enable-slack",
      type: "source",
      sourceKind: "slack",
      accountId: "synthetic",
      enabled: true,
      disclosure: "analysis-v1",
    });
    await s.mutate({
      version: 1,
      key: "daily",
      type: "schedule",
      disclosure: "analysis-v1",
      schedule: {
        version: 1,
        id: "daily",
        assistantId: "owner",
        kind: "brief",
        expression: "0 8 * * *",
        timezone: "UTC",
        enabled: true,
      },
    });
    s.start();
    await vi.advanceTimersByTimeAsync(180_000);
    expect(s.snapshot().brief?.itemIds).toHaveLength(1);
  });
  it("denied cached jobs cannot starve authorized chat extraction and resume only after consent", async () => {
    const s = setup(storeAt(), {
      sources: () => [createFixtureSourceAdapter({ version: 1, coverage, records: [source] })],
      identities: { '["slack","synthetic","owner"]': "owner:owner" },
      threadScopes: { '["slack","synthetic","t1"]': "synthetic-work" },
    });
    await enable(s);
    for (let i = 0; i < 40; i++) s.store.putSource({ ...source, externalId: `denied-${i}` });
    await s.mutate(chat());
    await vi.waitFor(() => expect(s.memories().memories).toHaveLength(1));
    expect(s.memories().memories[0]?.sourceRefs[0]?.sourceKind).toBe("chat");
    await s.mutate({
      version: 1,
      key: "allow-cached",
      type: "source",
      sourceKind: "slack",
      accountId: "synthetic",
      enabled: true,
      disclosure: "analysis-v1",
    });
    expect(await s.memory.runPending(1)).toBe(1);
    expect(
      s.memories().memories.some((m) => m.sourceRefs.some((r) => r.sourceKind === "slack")),
    ).toBe(true);
  });
});

describe("precise trusted source cooldown", () => {
  it.each([2000, 5000, 86_400_000])(
    "persists %ims atomically and surfaces eligibility across SQLite restart",
    async (delay) => {
      let now = Date.parse(time);
      const retryAt = new Date(now + delay).toISOString();
      const read = vi.fn(async () => ({
        version: 1 as const,
        records: [],
        nextCursor: "retained-checkpoint",
        retryAt,
        coverage: { ...coverage, status: "partial" as const, reason: "Provider cooldown" },
      }));
      const options = {
        now: () => new Date(now).toISOString(),
        sources: () => [
          {
            sourceKind: "slack" as const,
            accountId: "synthetic",
            scope: coverage.scope,
            readPage: read,
          },
        ],
      };
      const path = join(directory(), "retry.sqlite");
      const s = setup(storeAt(path), options);
      await enable(s);
      await s.mutate({
        version: 1,
        key: "slack",
        type: "source",
        sourceKind: "slack",
        accountId: "synthetic",
        enabled: true,
        disclosure: "analysis-v1",
      });
      await s.mutate(refresh());
      expect(read).toHaveBeenCalledTimes(1);
      expect(s.snapshot().coverage.find((c) => c.accountId === "synthetic")?.reason).toContain(
        `next eligible poll ${retryAt}`,
      );
      expect(s.snapshot().coverage.find((c) => c.accountId === "synthetic")?.reason).not.toContain(
        "fallback",
      );
      expect(s.store.sourceCursor("slack", "synthetic", coverage.scope)).toBe(
        "retained-checkpoint",
      );
      await s.stop();
      s.store.close();
      stores.splice(stores.indexOf(s.store), 1);
      const reopened = setup(storeAt(path), options);
      now += delay - 1;
      await reopened.mutate(refresh("before"));
      expect(read).toHaveBeenCalledTimes(1);
      now++;
      await reopened.mutate(refresh("eligible"));
      expect(read).toHaveBeenCalledTimes(2);
    },
  );

  it("rolls back the exact fence with a failed page commit", async () => {
    const store = storeAt();
    const retryAt = new Date(Date.parse(time) + 2000).toISOString();
    const s = setup(store, {
      sources: () => [
        {
          sourceKind: "slack",
          accountId: "synthetic",
          scope: coverage.scope,
          readPage: async () => ({
            version: 1,
            records: [],
            nextCursor: "new",
            retryAt,
            coverage: { ...coverage, status: "partial", reason: "Rate limited" },
          }),
        },
      ],
    });
    await enable(s);
    await s.mutate({
      version: 1,
      key: "slack",
      type: "source",
      sourceKind: "slack",
      accountId: "synthetic",
      enabled: true,
      disclosure: "analysis-v1",
    });
    const ingest = store.ingest.bind(store);
    vi.spyOn(store, "ingest").mockImplementation((input) => {
      ingest(input);
      throw new Error("synthetic commit failure");
    });
    await s.mutate(refresh());
    expect(store.sourceCursor("slack", "synthetic", coverage.scope)).toBeUndefined();
    expect(
      store.serviceState(
        'source:["slack","synthetic"]',
        z.object({ cooldown: z.boolean(), nextPollAt: z.number() }),
      ),
    ).toEqual({ cooldown: false, nextPollAt: Date.parse(time) + 15 * 60_000 });
  });
});

it.each(["gmail", "slack"] as const)(
  "composes %s HTTP-date retry through restart and native-visible coverage",
  async (kind) => {
    let now = Date.parse(time);
    const retryAt = new Date(now + 5000).toISOString();
    const transport = vi.fn(
      async () =>
        new Response(null, {
          status: 429,
          headers: { "retry-after": new Date(retryAt).toUTCString() },
        }),
    );
    const options = {
      now: () => new Date(now).toISOString(),
      sources: (store: AssistantStore) => {
        const access = {
          store,
          now: () => new Date(now).toISOString(),
          fetch: transport as typeof fetch,
        };
        return kind === "gmail"
          ? [
              createGmailSource(
                {
                  accountId: "synthetic@example.test",
                  labelIds: ["INBOX"],
                  excludedLabelIds: [],
                  from: "2026-12-01T00:00:00Z",
                  to: "2026-12-03T00:00:00Z",
                  readAndAnalyze: true,
                  synthetic: true,
                },
                {
                  ...access,
                  credential: async () => ({
                    accountId: "synthetic@example.test",
                    accessToken: "synthetic",
                    scopes: [GMAIL_READONLY_SCOPE],
                    expiresAt: "2026-12-04T00:00:00Z",
                  }),
                },
              ),
            ]
          : [
              createSlackSource(
                {
                  workspaceId: "T123",
                  ownerUserId: "U123",
                  credentialBindingId: "synthetic",
                  channels: [{ id: "C123", kind: "public" }],
                  from: "2026-12-01T00:00:00Z",
                  to: "2026-12-03T00:00:00Z",
                  readAndAnalyze: true,
                  synthetic: true,
                },
                {
                  ...access,
                  credential: async () => ({
                    workspaceId: "T123",
                    ownerUserId: "U123",
                    credentialBindingId: "synthetic",
                    accessToken: "synthetic",
                    scopes: ["channels:history"],
                    expiresAt: "2026-12-04T00:00:00Z",
                  }),
                },
              ),
            ];
      },
    };
    const path = join(directory(), "provider.sqlite");
    const s = setup(storeAt(path), options);
    await enable(s);
    const accountId = kind === "gmail" ? "synthetic@example.test" : "T123";
    await s.mutate({
      version: 1,
      key: "provider",
      type: "source",
      sourceKind: kind,
      accountId,
      enabled: true,
      disclosure: "analysis-v1",
    });
    await s.mutate(refresh());
    expect(transport).toHaveBeenCalledTimes(1);
    expect(s.snapshot().coverage.find((c) => c.accountId === accountId)?.reason).toContain(
      `next eligible poll ${retryAt}`,
    );
    await s.stop();
    s.store.close();
    stores.splice(stores.indexOf(s.store), 1);
    const reopened = setup(storeAt(path), options);
    now += 4999;
    await reopened.mutate(refresh("before-provider"));
    expect(transport).toHaveBeenCalledTimes(1);
    now++;
    await reopened.mutate(refresh("provider-due"));
    expect(transport).toHaveBeenCalledTimes(2);
  },
);

it("triages only new source records in one model call and nudges the needs-owner thread once", async () => {
  const store = storeAt();
  const base = generator(store);
  const triage = vi.fn();
  const notify = vi.fn(async () => "ok");
  let clock = Date.parse(time);
  let failFirst = true;
  const records = ["t1", "t2", "t3"].map((threadId, i) => ({
    ...source,
    externalId: `m${i}`,
    threadId,
    authorId: "someone",
    ownerAuthored: false,
    addressesOwner: true,
    text: `message ${i}`,
  }));
  const s = setup(store, {
    notify,
    now: () => new Date(clock).toISOString(),
    generate: async (request, schema, options) => {
      const r = request as { task: string; evidence: SourceRecord[] };
      if (r.task.startsWith("Extract")) return schema.parse({ version: 1, claims: [] });
      if (!r.task.startsWith("Triage")) return base(request, schema, options);
      triage(r.evidence.length);
      if (failFirst) {
        failFirst = false;
        throw new Error("model down");
      }
      return schema.parse({
        version: 1,
        threads: [
          { threadId: "t1", verdict: "needs-owner", why: "Asks you to approve the budget" },
          { threadId: "t2", verdict: "fyi", why: "Build is green" },
          { threadId: "t3", verdict: "ignore", why: "Newsletter" },
        ],
      });
    },
    sources: () => [
      {
        ...createFixtureSourceAdapter({ version: 1, coverage, records }),
        includesRecord: () => true,
        // Reads `records` at each poll, so the test can add a revision later.
        readPage: (request) =>
          createFixtureSourceAdapter({ version: 1, coverage, records }).readPage(request),
      },
    ],
  });
  await enable(s);
  await s.mutate({
    version: 1,
    key: "slack-consent",
    type: "source",
    sourceKind: "slack",
    accountId: "synthetic",
    enabled: true,
    disclosure: "analysis-v1",
  });
  await s.mutate(refresh("r1"));
  vi.spyOn(console, "error").mockImplementation(() => undefined);
  await s.triageNew();
  // A failed batch stays pending and backs off: no per-minute model loop.
  await s.triageNew();
  expect(triage.mock.calls).toEqual([[3]]);
  expect(notify).not.toHaveBeenCalled();
  // The backoff survives a restart: it lives in service state, not in the service.
  expect(store.serviceState("triageFailure", z.object({ tries: z.number() }))?.tries).toBe(1);
  clock += 61_000;
  await s.triageNew();
  expect(triage.mock.calls).toEqual([[3], [3]]);
  expect(notify).toHaveBeenCalledTimes(1);
  expect(notify).toHaveBeenCalledWith(
    expect.objectContaining({
      matterKey: "slack:synthetic:t1",
      title: "Asks you to approve the budget",
      body: expect.stringContaining("someone: message 0"),
    }),
  );
  const fyiLine = expect.stringMatching(/^slack \S+Z: Build is green$/);
  expect(s.snapshot().fyi).toEqual([fyiLine]);
  // The same records come back on the next poll: nothing new, no model call.
  await s.mutate(refresh("r2"));
  await s.triageNew();
  expect(triage).toHaveBeenCalledTimes(2);
  expect(notify).toHaveBeenCalledTimes(1);
  // A new revision of the fyi thread is triaged again but stays one line (juancode-ej3w).
  records.push({ ...records[1]!, revision: "2", text: "message 1, edited" });
  await s.mutate(refresh("r3"));
  await s.triageNew();
  expect(triage).toHaveBeenCalledTimes(3);
  expect(s.snapshot().fyi).toEqual([fyiLine]);
});

it("posts one hourly chat update naming only the new needs-owner thread, never twice, never in quiet hours", async () => {
  const store = storeAt();
  const base = generator(store);
  let clock = Date.parse(time);
  const slack: SourceRecord[] = [];
  const mail: SourceRecord[] = [];
  const mailCoverage = { ...coverage, sourceKind: "gmail" as const, scope: "inbox" };
  const adapter = (cov: typeof coverage | typeof mailCoverage, records: SourceRecord[]) => ({
    ...createFixtureSourceAdapter({ version: 1, coverage: cov, records }),
    includesRecord: () => true,
    readPage: (request: Parameters<ReturnType<typeof createFixtureSourceAdapter>["readPage"]>[0]) =>
      createFixtureSourceAdapter({ version: 1, coverage: cov, records }).readPage(request),
  });
  const s = setup(store, {
    notify: async () => "ok",
    now: () => new Date(clock).toISOString(),
    generate: async (request, schema, options) => {
      const r = request as { task: string; evidence: SourceRecord[] };
      if (r.task.startsWith("Extract")) return schema.parse({ version: 1, claims: [] });
      if (!r.task.startsWith("Triage")) return base(request, schema, options);
      return schema.parse({
        version: 1,
        threads: r.evidence.map((e) =>
          e.sourceKind === "slack"
            ? {
                threadId: e.threadId,
                verdict: "needs-owner",
                why: "Chris asks about Etisalat pricing",
              }
            : { threadId: e.threadId, verdict: "ignore", why: "Newsletter" },
        ),
      });
    },
    sources: () => [adapter(coverage, slack), adapter(mailCoverage, mail)],
  });
  await enable(s);
  for (const [kind, scope] of [
    ["slack", "slack"],
    ["gmail", "gmail"],
  ])
    await s.mutate({
      version: 1,
      key: `${scope}-consent`,
      type: "source",
      sourceKind: kind,
      accountId: "synthetic",
      enabled: true,
      disclosure: "analysis-v1",
    });
  const updates = () =>
    store.messages("owner-assistant-chat").filter((m) => m.id.startsWith("update:"));
  const msg = { ...source, authorId: "chris", ownerAuthored: false, addressesOwner: true };
  slack.push({ ...msg, externalId: "s1", threadId: "slack-t1", text: "Etisalat pricing?" });
  await s.mutate(refresh("r1"));
  await s.triageNew();
  mail.push({ ...msg, sourceKind: "gmail", externalId: "g1", threadId: "mail-t1", text: "Sale!" });
  clock += 60_000;
  await s.mutate(refresh("r2"));
  await s.triageNew();
  expect(updates().map((m) => m.text)).toEqual([
    "Since 12:00: Chris asks about Etisalat pricing (Slack).",
  ]);
  // A poll with nothing new posts nothing.
  clock += 60_000;
  await s.mutate(refresh("r3"));
  await s.triageNew();
  expect(updates()).toHaveLength(1);
  // A revision of the same thread within the hour (and after it) posts nothing.
  slack.push({ ...slack[0]!, revision: "2", text: "Etisalat pricing? Any news?" });
  clock += 60_000;
  await s.mutate(refresh("r4"));
  await s.triageNew();
  clock += 2 * 60 * 60_000;
  await s.triageNew();
  expect(updates()).toHaveLength(1);
  // A new thread during quiet hours waits for them to end.
  store.putServiceState("quietHours", { start: "00:00", end: "23:59", timezone: "UTC" });
  slack.push({ ...msg, externalId: "s2", threadId: "slack-t2", text: "Contract?" });
  await s.mutate(refresh("r5"));
  await s.triageNew();
  expect(updates()).toHaveLength(1);
  store.putServiceState("quietHours", null);
  await s.triageNew();
  expect(updates()).toHaveLength(2);
});

it("keeps Slack threads that do not involve the owner out of the update and the nudges, but in Today", async () => {
  const store = storeAt();
  const base = generator(store);
  const notify = vi.fn(async () => "ok");
  const msg = { ...source, authorId: "someone", ownerAuthored: false };
  const pr = "https://github.com/acme/app/pull/12";
  const slack: SourceRecord[] = [
    { ...msg, externalId: "a", threadId: "group", text: "Hi <@S097TS1NVGR>, an API key?" },
    { ...msg, externalId: "b", threadId: "other-pr", text: `Review <${pr}3|x>` },
    { ...msg, externalId: "c", threadId: "tagged", text: "Hi", addressesOwner: true },
    { ...msg, externalId: "d", threadId: "joined", text: "I will take it" },
    { ...msg, externalId: "e", threadId: "joined", text: "Thanks", ownerAuthored: true },
    { ...msg, externalId: "f", threadId: "own-pr", text: `Review <${pr}|x>` },
  ];
  const mail: SourceRecord[] = [
    { ...msg, sourceKind: "gmail", externalId: "g", threadId: "mail", text: "Demo video" },
  ];
  store.putSource({
    ...source,
    sourceKind: "github",
    externalId: pr,
    threadId: "acme/app#12",
    uri: pr,
  });
  const s = setup(store, {
    notify,
    generate: async (request, schema, options) => {
      const r = request as { task: string; evidence: SourceRecord[] };
      if (r.task.startsWith("Extract")) return schema.parse({ version: 1, claims: [] });
      if (!r.task.startsWith("Triage")) return base(request, schema, options);
      return schema.parse({
        version: 1,
        threads: [...new Set(r.evidence.map((e) => e.threadId))].map((threadId) => ({
          threadId,
          verdict: "needs-owner",
          why: threadId,
        })),
      });
    },
    sources: () =>
      [
        { cov: coverage, records: slack },
        { cov: { ...coverage, sourceKind: "gmail" as const, scope: "inbox" }, records: mail },
      ].map(({ cov, records }) => ({
        ...createFixtureSourceAdapter({ version: 1, coverage: cov, records }),
        includesRecord: () => true,
      })),
  });
  await enable(s);
  for (const sourceKind of ["slack", "gmail"] as const)
    await s.mutate({
      version: 1,
      key: `${sourceKind}-consent`,
      type: "source",
      sourceKind,
      accountId: "synthetic",
      enabled: true,
      disclosure: "analysis-v1",
    });
  await s.mutate(refresh("r1"));
  await s.triageNew();
  const update = store.messages("owner-assistant-chat").find((m) => m.id.startsWith("update:"));
  const kept = ["joined", "mail", "own-pr", "tagged"];
  expect(
    update?.text
      .replace(/^Since \S+ |\.$| \(\w+\)/g, "")
      .split("; ")
      .sort(),
  ).toEqual(kept);
  const titles = (notify.mock.calls as unknown as [{ title: string }][]).map(([n]) => n.title);
  expect(titles.sort()).toEqual(kept);
  expect(s.snapshot().fyi).toEqual([
    expect.stringMatching(/: group$/),
    expect.stringMatching(/: other-pr$/),
  ]);
});

it("keeps the 200 newest untriaged records and counts the dropped ones for the next brief", async () => {
  const store = storeAt();
  const records = Array.from({ length: 205 }, (_, i) => ({
    ...source,
    externalId: `m${i}`,
    threadId: `t${i}`,
    authorId: "someone",
    ownerAuthored: false,
    text: `message ${i}`,
  }));
  const s = setup(store, {
    sources: () => [
      {
        ...createFixtureSourceAdapter({ version: 1, coverage, records }),
        includesRecord: () => true,
      },
    ],
  });
  await enable(s);
  await s.mutate({
    version: 1,
    key: "slack-consent",
    type: "source",
    sourceKind: "slack",
    accountId: "synthetic",
    enabled: true,
    disclosure: "analysis-v1",
  });
  vi.spyOn(console, "warn").mockImplementation(() => undefined);
  await s.mutate(refresh("r1"));
  expect(store.serviceState("triagePending", z.array(z.string()))).toHaveLength(200);
  expect(store.serviceState("triageDropped", z.number())).toBe(5);
});

it("revisits unchanged upcoming meetings, ignores cancelled/stale events and honors consent", async () => {
  const store = storeAt();
  const notify = vi.fn(async () => "ok");
  let clock = Date.parse(time);
  const records: SourceRecord[] = [
    {
      ...source,
      sourceKind: "calendar",
      ownerAuthored: false,
      occurredAt: "2026-12-02T13:00:00.000Z",
      text: "Team sync\nMeeting details",
    },
  ];
  const calendarCoverage = { ...coverage, sourceKind: "calendar" as const };
  const s = setup(store, {
    notify,
    now: () => new Date(clock).toISOString(),
    sources: () => [
      {
        ...createFixtureSourceAdapter({ version: 1, coverage: calendarCoverage, records }),
        includesRecord: () => true,
      },
    ],
  });
  await enable(s);
  await s.mutate({
    version: 1,
    key: "calendar-consent",
    type: "source",
    sourceKind: "calendar",
    accountId: "synthetic",
    enabled: true,
    disclosure: "analysis-v1",
  });
  await s.mutate(refresh("meeting-read"));
  await s.checkUpcomingMeetings();
  expect(notify).not.toHaveBeenCalled();
  clock += 40 * 60_000;
  // Old evidence must not announce an event that may have been cancelled offline.
  await s.checkUpcomingMeetings();
  expect(notify).not.toHaveBeenCalled();
  store.putCoverage({ ...calendarCoverage, lastSuccessAt: new Date(clock).toISOString() });
  await s.checkUpcomingMeetings();
  expect(notify).toHaveBeenCalledWith(
    expect.objectContaining({
      title: "Upcoming: Team sync",
      body: "Starts 2026-12-02T13:00:00.000Z",
      link: source.uri,
    }),
  );
  const key = notify.mock.calls[0];
  await s.checkUpcomingMeetings();
  expect(notify.mock.calls[1]).toEqual(key); // OwnerNotifier dedupes this stable matter key.
  store.ingest({
    sources: [{ ...records[0]!, revision: "cancelled", deleted: true, text: "" }],
    coverage: calendarCoverage,
    cursor: "",
  });
  notify.mockClear();
  await s.checkUpcomingMeetings();
  expect(notify).not.toHaveBeenCalled();
  await s.mutate({
    version: 1,
    key: "calendar-off",
    type: "source",
    sourceKind: "calendar",
    accountId: "synthetic",
    enabled: false,
  });
  store.ingest({
    sources: [{ ...records[0]!, revision: "back" }],
    coverage: calendarCoverage,
    cursor: "",
  });
  await s.checkUpcomingMeetings();
  expect(notify).not.toHaveBeenCalled();
});

it("shows only current source scope and explains consent blocked by a changed selection", () => {
  const store = storeAt();
  store.putCoverage({ ...coverage, scope: "old-selection", status: "ok" });
  store.putServiceState('source:["slack","synthetic"]', {
    enabled: true,
    scope: "old-selection",
    nextPollAt: 0,
  });
  const s = setup(store, {
    sources: () => [createFixtureSourceAdapter({ version: 1, coverage, records: [] })],
  });
  const rows = s.snapshot().coverage.filter((c) => c.sourceKind === "slack");
  expect(rows).toHaveLength(1);
  expect(rows[0]).toMatchObject({
    scope: coverage.scope,
    status: "disabled",
    reason: expect.stringContaining("Source selection changed"),
  });
  expect(s.snapshot().settings.find((s) => s.sourceKind === "slack")?.enabled).toBe(false);
});

it("keeps the changed-selection reason when a changed selection is turned off without purge", async () => {
  const store = storeAt();
  store.ingest({
    sources: [source],
    coverage: { ...coverage, scope: "old-selection" },
    cursor: "",
  });
  store.putServiceState('source:["slack","synthetic"]', {
    enabled: true,
    scope: "old-selection",
    nextPollAt: 0,
  });
  const s = setup(store, {
    sources: () => [createFixtureSourceAdapter({ version: 1, coverage, records: [] })],
  });
  await s.mutate({
    version: 1,
    key: "slack-off-changed",
    type: "source",
    sourceKind: "slack",
    accountId: "synthetic",
    enabled: false,
    purge: false,
  });
  const rows = s.snapshot().coverage.filter((c) => c.sourceKind === "slack");
  expect(rows.length).toBeGreaterThan(0);
  for (const row of rows) {
    expect(row.status).toBe("disabled");
    expect(row.reason).toContain("Source selection changed");
  }
});

it("automatically polls consented mail/Slack and revisits meetings on the background tick", async () => {
  vi.useFakeTimers();
  const store = storeAt();
  const notify = vi.fn<OwnerNotify>(async () => "ok");
  const kinds = ["gmail", "slack", "calendar"] as const;
  const s = setup(store, {
    notify,
    sources: () =>
      kinds.map((kind) => ({
        ...createFixtureSourceAdapter({
          version: 1,
          coverage: { ...coverage, sourceKind: kind },
          records: [
            {
              ...source,
              sourceKind: kind,
              ownerAuthored: false,
              addressesOwner: true,
              externalId: kind,
              threadId: kind,
              occurredAt: "2026-12-02T12:20:00.000Z",
              text: "Review the budget",
            },
          ],
        }),
        includesRecord: () => true,
      })),
    generate: async (request, schema) => {
      const r = request as { task: string; evidence: SourceRecord[] };
      return schema.parse(
        r.task.startsWith("Triage")
          ? {
              version: 1,
              threads: r.evidence.map((e) => ({
                threadId: e.threadId,
                verdict: e.sourceKind === "calendar" ? "fyi" : "needs-owner",
                why: "Review budget",
              })),
            }
          : { version: 1, claims: [] },
      );
    },
  });
  await enable(s);
  for (const kind of kinds)
    await s.mutate({
      version: 1,
      key: `enable-${kind}`,
      type: "source",
      sourceKind: kind,
      accountId: "synthetic",
      enabled: true,
      disclosure: "analysis-v1",
    });
  s.start();
  await vi.advanceTimersByTimeAsync(0);
  expect(notify.mock.calls.map(([n]) => n.matterKey)).toEqual(
    expect.arrayContaining([
      "meeting:synthetic:calendar:2026-12-02T12:20:00.000Z",
      "gmail:synthetic:gmail",
      "slack:synthetic:slack",
    ]),
  );
  await s.stop();
});

it("continues to later sources after an earlier source exhausts its poll deadline", async () => {
  const deadlines: AbortController[] = [];
  const timeout = vi.spyOn(AbortSignal, "timeout").mockImplementation(() => {
    const controller = new AbortController();
    deadlines.push(controller);
    return controller.signal;
  });
  try {
    const store = storeAt();
    const readCalendar = vi.fn<AssistantAdapter["readPage"]>(async ({ signal } = {}) => {
      signal?.throwIfAborted();
      return {
        version: 1,
        records: [],
        nextCursor: null,
        coverage: { ...coverage, sourceKind: "calendar" },
      };
    });
    const s = setup(store, {
      sources: () => [
        {
          sourceKind: "slack",
          accountId: "synthetic",
          scope: coverage.scope,
          readPage: async () => {
            deadlines.at(-1)!.abort();
            throw new Error("Source poll deadline elapsed");
          },
        },
        {
          sourceKind: "calendar",
          accountId: "synthetic",
          scope: coverage.scope,
          readPage: readCalendar,
        },
      ],
    });
    await enable(s);
    for (const kind of ["slack", "calendar"])
      await s.mutate({
        version: 1,
        key: `enable-${kind}`,
        type: "source",
        sourceKind: kind,
        accountId: "synthetic",
        enabled: true,
        disclosure: "analysis-v1",
      });
    await s.mutate(refresh("poll-deadlines"));
    expect(readCalendar).toHaveBeenCalledOnce();
    expect(s.snapshot().coverage.find((c) => c.sourceKind === "calendar")?.lastSuccessAt).toBe(
      time,
    );
  } finally {
    timeout.mockRestore();
  }
});

it("can retry a saved preflight failure without duplicating its message", async () => {
  const s = setup();
  await enable(s);
  for (let i = 0; i < 80; i++)
    s.store.putItem({
      version: 1,
      id: "work-" + i,
      assistantId: "owner",
      state: "accepted",
      kind: "reminder",
      whyNow: "test",
      sourceRefs: [],
      dueAt: null,
    });
  await expect(s.mutate(chat())).rejects.toThrow();
  expect(s.snapshot().recovery).toBeNull();
  for (const item of s.store.items("owner")) s.store.putItem({ ...item, state: "completed" });
  expect((await s.mutate(chat())).requestState).toBe("done");
  await s.mutate(chat());
  expect(s.snapshot().messages.map((m) => m.role)).toEqual(["user", "assistant"]);
});

it("answers the next message after a failed turn, and retries only the newest message in place", async () => {
  const store = storeAt();
  const base = generator(store);
  let broken = true;
  const s = setup(store, {
    generate: async (request, schema, options) => {
      if ((request as { task: string }).task.startsWith("Return JSON") && broken)
        throw new Error("synthetic failure");
      return base(request, schema, options);
    },
  });
  const errorSpy = vi.spyOn(console, "error").mockImplementation(() => undefined);
  try {
    await enable(s);
    await expect(s.mutate(chat("first"))).rejects.toThrow();
    expect(s.snapshot().recovery).toBeNull();
    await expect(s.mutate({ ...chat("second"), text: "Second" })).rejects.toThrow();
    broken = false;
    // A restart mid-turn leaves the receipt pending; retrying it still answers, once.
    const receipt = z.object({ digest: z.string(), state: z.string() });
    store.putServiceState("receipt:second", {
      ...store.serviceState("receipt:second", receipt)!,
      state: "pending",
    });
    expect((await s.mutate({ ...chat("second"), text: "Second" })).requestState).toBe("done");
    expect((await s.mutate({ ...chat("second"), text: "Second" })).requestState).toBe("done");
    expect((await s.mutate(chat("first"))).requestState).toBe("interrupted");
    expect(s.snapshot().messages.map((m) => [m.role, m.role === "user" ? m.text : ""])).toEqual([
      ["user", text],
      ["user", "Second"],
      ["assistant", ""],
    ]);
  } finally {
    errorSpy.mockRestore();
  }
});

it("rejects already-aborted and queued-aborted chat messages without mutating DB or wedging turnId", async () => {
  const store = storeAt();
  let enteredFirstChat!: () => void;
  const firstChatEntered = new Promise<void>((r) => {
    enteredFirstChat = r;
  });
  let releaseFirstChat!: () => void;
  const firstChatGate = new Promise<void>((r) => {
    releaseFirstChat = r;
  });
  let blockNextChat = false;
  const base = generator(store);
  const generate = vi.fn(
    async (request: unknown, schema: z.ZodTypeAny, options?: { signal?: AbortSignal }) => {
      const task = (request as { task: string }).task;
      if (task.startsWith("Return JSON") && blockNextChat) {
        blockNextChat = false;
        enteredFirstChat();
        await firstChatGate;
      }
      return base(request, schema, options);
    },
  );
  const s = setup(store, {
    generate: async (request, schema, options) =>
      schema.parse(await generate(request, schema, options)),
  });
  await enable(s);

  await expect(s.mutate(chat("already-aborted"), AbortSignal.abort())).rejects.toThrow();
  expect(store.messages(s.conversationId)).toEqual([]);
  expect(store.serviceState("receipt:already-aborted", z.unknown())).toBeUndefined();
  expect(store.generationState(s.conversationId).turnId).toBeNull();
  expect(generate).not.toHaveBeenCalled();

  blockNextChat = true;
  const slowChat = s.mutate(chat("blocking-chat"));
  await firstChatEntered;
  const controller = new AbortController();
  const queued = s.mutate(chat("queued-aborted"), controller.signal);
  const queuedRejection = expect(queued).rejects.toThrow();
  controller.abort();
  releaseFirstChat();
  await slowChat;
  await queuedRejection;

  expect(store.messages(s.conversationId).filter((m) => m.role === "user")).toHaveLength(1);
  expect(store.serviceState("receipt:queued-aborted", z.unknown())).toBeUndefined();
  expect(store.generationState(s.conversationId).turnId).toBeNull();

  const reply = await s.mutate(chat("after-abort"));
  expect(reply.requestState).toBe("done");
  expect(reply.messages.filter((m) => m.role === "user")).toHaveLength(2);
});

it("takes over a turn a restart cut off, but refuses chat while an action is fenced", async () => {
  const store = storeAt();
  const s = setup(store);
  await enable(s);
  const errorSpy = vi.spyOn(console, "error").mockImplementation(() => undefined);
  try {
    store.putGenerationState({
      ...store.generationState(s.conversationId),
      turnId: "stuck-turn",
    });
    expect((await s.mutate(chat("fenced-turn"))).requestState).toBe("done");
    expect(store.messages(s.conversationId)).toHaveLength(2);
    expect(store.generationState(s.conversationId).turnId).toBeNull();

    store.putGenerationState({
      ...store.generationState(s.conversationId),
      turnId: null,
      actionKey: "pending-action",
    });
    await expect(s.mutate(chat("fenced-action"))).rejects.toThrow();
    expect(store.messages(s.conversationId)).toHaveLength(2);
    expect(store.serviceState("receipt:fenced-action", z.unknown())).toBeUndefined();
    expect(store.generationState(s.conversationId).actionKey).toBe("pending-action");
  } finally {
    errorSpy.mockRestore();
  }
});

it("returns done immediately for chat replies even when memory extraction fails or is slow", async () => {
  const receiptState = z.object({ state: z.string() });

  const failingStore = storeAt();
  const failingBase = generator(failingStore);
  let extractFailures = 0;
  const failingService = setup(failingStore, {
    generate: async (request, schema, options) => {
      if ((request as { task: string }).task.startsWith("Extract")) {
        extractFailures++;
        throw new Error("invalid output: not JSON");
      }
      return failingBase(request, schema, options);
    },
  });
  const errorSpy = vi.spyOn(console, "error").mockImplementation(() => undefined);
  try {
    await enable(failingService);
    const failingReply = await failingService.mutate(chat("failing-extract"));
    expect(failingReply.requestState).toBe("done");
    expect(failingReply.messages.map((m) => m.role)).toEqual(["user", "assistant"]);
    await vi.waitFor(() => expect(extractFailures).toBe(1));
    expect(failingStore.serviceState("receipt:failing-extract", receiptState)?.state).toBe("done");
    expect(failingStore.generationState(failingService.conversationId).turnId).toBeNull();
  } finally {
    errorSpy.mockRestore();
  }

  const slowStore = storeAt();
  const slowBase = generator(slowStore);
  let releaseExtract!: () => void;
  let extractResolved = false;
  const extractGate = new Promise<void>((r) => {
    releaseExtract = r;
  });
  const slowService = setup(slowStore, {
    generate: async (request, schema, options) => {
      if ((request as { task: string }).task.startsWith("Extract")) {
        await new Promise<void>((resolve, reject) => {
          const onAbort = () => reject(options?.signal?.reason ?? new Error("Aborted"));
          if (options?.signal?.aborted) return onAbort();
          options?.signal?.addEventListener("abort", onAbort, { once: true });
          void extractGate.then(() => {
            options?.signal?.removeEventListener("abort", onAbort);
            resolve();
          });
        });
        extractResolved = true;
      }
      return slowBase(request, schema, options);
    },
  });
  await enable(slowService);
  const slowReply = await slowService.mutate(chat("slow-extract"));
  expect(extractResolved).toBe(false);
  expect(slowReply.requestState).toBe("done");
  expect(slowReply.messages.map((m) => m.role)).toEqual(["user", "assistant"]);
  expect(slowStore.serviceState("receipt:slow-extract", receiptState)?.state).toBe("done");
  releaseExtract();
  await vi.waitFor(() => expect(slowService.memories().memories[0]?.value).toBe(text));
});

it("completes chat messages while a slow background tick poll and memory extraction are in flight without clobbering signals", async () => {
  const store = storeAt();
  const base = generator(store);
  const fixture = createFixtureSourceAdapter({ version: 1, coverage, records: [source] });
  const waitGate = (gate: Promise<void>, signal?: AbortSignal) =>
    new Promise<void>((resolve, reject) => {
      const onAbort = () => reject(signal?.reason ?? new Error("Aborted"));
      if (signal?.aborted) return onAbort();
      signal?.addEventListener("abort", onAbort, { once: true });
      void gate.then(() => {
        signal?.removeEventListener("abort", onAbort);
        resolve();
      });
    });

  let pollEntered!: () => void;
  const pollStarted = new Promise<void>((r) => {
    pollEntered = r;
  });
  let releasePoll!: () => void;
  const pollGate = new Promise<void>((r) => {
    releasePoll = r;
  });
  let pollSignal: AbortSignal | undefined;

  let extractEntered!: () => void;
  const extractStarted = new Promise<void>((r) => {
    extractEntered = r;
  });
  let releaseExtract!: () => void;
  const extractGate = new Promise<void>((r) => {
    releaseExtract = r;
  });
  let extractSignal: AbortSignal | undefined;
  let holdFirstExtract = true;

  let holdCancelledChat = false;
  let cancelledChatEntered!: () => void;
  const cancelledChatStarted = new Promise<void>((r) => {
    cancelledChatEntered = r;
  });

  const s = setup(store, {
    sources: () => [
      {
        ...fixture,
        readPage: async (request) => {
          pollSignal = request?.signal;
          pollEntered();
          await waitGate(pollGate, request?.signal);
          return fixture.readPage(request);
        },
      },
    ],
    identities: { '["slack","synthetic","owner"]': "owner:owner" },
    threadScopes: { '["slack","synthetic","t1"]': "owner-assistant" },
    generate: async (request, schema, options) => {
      const task = (request as { task: string }).task;
      if (task.startsWith("Extract") && holdFirstExtract) {
        holdFirstExtract = false;
        extractSignal = options?.signal;
        extractEntered();
        await waitGate(extractGate, options?.signal);
      } else if (task.startsWith("Return JSON") && holdCancelledChat) {
        holdCancelledChat = false;
        cancelledChatEntered();
        await waitGate(new Promise<void>(() => {}), options?.signal);
      }
      return base(request, schema, options);
    },
  });

  await enable(s);
  await s.mutate({
    version: 1,
    key: "slack-consent",
    type: "source",
    sourceKind: "slack",
    accountId: "synthetic",
    enabled: true,
    disclosure: "analysis-v1",
  });

  s.start();
  await pollStarted;

  const duringPoll = await s.mutate(chat("during-poll"));
  expect(duringPoll.requestState).toBe("done");
  expect(duringPoll.messages.map((m) => m.role)).toEqual(["user", "assistant"]);
  expect(pollSignal?.aborted).toBe(false);

  // Caller aborting an interactive chat turn must not abort the in-flight background poll,
  // and the next message must complete on the chat queue while poll is still blocked.
  const errorSpy = vi.spyOn(console, "error").mockImplementation(() => undefined);
  try {
    holdCancelledChat = true;
    const caller = new AbortController();
    const abortedTurn = s.mutate(chat("caller-cancelled"), caller.signal);
    const abortedExpectation = expect(abortedTurn).rejects.toThrow();
    await cancelledChatStarted;
    caller.abort();
    await abortedExpectation;
    expect(pollSignal?.aborted).toBe(false);
    expect(s.snapshot().recovery).toBeNull();
    expect((await s.mutate(chat("after-cancel"))).requestState).toBe("done");
    expect(pollSignal?.aborted).toBe(false);
  } finally {
    errorSpy.mockRestore();
  }

  releasePoll();
  await extractStarted;

  const duringExtract = await s.mutate(chat("during-extract"));
  expect(duringExtract.requestState).toBe("done");
  expect(extractSignal?.aborted).toBe(false);

  releaseExtract();
  await vi.waitFor(() => expect(s.memories().memories[0]?.value).toBe(text));
  await s.stop();
});

it("aborts both in-flight background tick and in-flight chat message immediately on owner revocation/correction", async () => {
  const store = storeAt();
  const base = generator(store);
  const fixture = createFixtureSourceAdapter({ version: 1, coverage, records: [source] });
  const waitAbort = (signal?: AbortSignal) =>
    new Promise<never>((_resolve, reject) => {
      const onAbort = () => reject(signal?.reason ?? new Error("Aborted"));
      if (signal?.aborted) return onAbort();
      signal?.addEventListener("abort", onAbort, { once: true });
    });

  let pollEntered!: () => void;
  const pollStarted = new Promise<void>((r) => {
    pollEntered = r;
  });
  let pollSignal: AbortSignal | undefined;
  let holdPoll = false;

  let chatEntered!: () => void;
  const chatStarted = new Promise<void>((r) => {
    chatEntered = r;
  });
  let chatSignal: AbortSignal | undefined;
  let holdChat = false;

  const s = setup(store, {
    sources: () => [
      {
        ...fixture,
        readPage: async (request) => {
          if (holdPoll) {
            holdPoll = false;
            pollSignal = request?.signal;
            pollEntered();
            await waitAbort(request?.signal);
          }
          return fixture.readPage(request);
        },
      },
    ],
    identities: { '["slack","synthetic","owner"]': "owner:owner" },
    threadScopes: { '["slack","synthetic","t1"]': "owner-assistant" },
    generate: async (request, schema, options) => {
      const task = (request as { task: string }).task;
      if (task.startsWith("Return JSON") && holdChat) {
        holdChat = false;
        chatSignal = options?.signal;
        chatEntered();
        await waitAbort(options?.signal);
      }
      return base(request, schema, options);
    },
  });

  await enable(s);
  await s.mutate(chat("seed"));
  await vi.waitFor(() => expect(s.memories().memories).toHaveLength(1));
  const memoryId = s.memories().memories[0]!.id;

  await s.mutate({
    version: 1,
    key: "slack-consent",
    type: "source",
    sourceKind: "slack",
    accountId: "synthetic",
    enabled: true,
    disclosure: "analysis-v1",
  });

  const errorSpy = vi.spyOn(console, "error").mockImplementation(() => undefined);
  try {
    holdPoll = true;
    s.start();
    await pollStarted;

    holdChat = true;
    const inFlightChat = s.mutate(chat("revoked-turn"));
    const chatRejected = expect(inFlightChat).rejects.toThrow();
    await chatStarted;

    expect(pollSignal?.aborted).toBe(false);
    expect(chatSignal?.aborted).toBe(false);

    await s.mutate({
      version: 1,
      key: "correct-memory",
      type: "correct",
      memoryId,
      value: "Owner corrected preference",
    });

    expect(pollSignal?.aborted).toBe(true);
    expect(chatSignal?.aborted).toBe(true);
    await chatRejected;

    expect(s.snapshot().recovery).toBeNull();
    const after = await s.mutate(chat("after-correct"));
    expect(after.requestState).toBe("done");
    await s.stop();
  } finally {
    errorSpy.mockRestore();
  }
});

it("chat sync request force-reads just the asked enabled sources, then answers again from the fresh record (juancode-g5ej.3)", async () => {
  const store = storeAt();
  const calendarCoverage = { ...coverage, sourceKind: "calendar" as const };
  const event = {
    ...source,
    sourceKind: "calendar" as const,
    ownerAuthored: false,
    externalId: "standup",
    threadId: "standup",
    text: "Standup moved to 16:00",
  };
  let reads = 0;
  const readCalendar = vi.fn<AssistantAdapter["readPage"]>(async () => ({
    version: 1,
    // The first (refresh) read finds nothing; the chat-requested sync brings the moved meeting.
    records: reads++ ? [event] : [],
    nextCursor: null,
    coverage: calendarCoverage,
  }));
  const readSlack = vi.fn<AssistantAdapter["readPage"]>();
  const tasks: string[] = [];
  const base = generator(store);
  const s = setup(store, {
    sources: () => [
      {
        sourceKind: "calendar",
        accountId: "synthetic",
        scope: coverage.scope,
        readPage: readCalendar,
      },
      { sourceKind: "slack", accountId: "synthetic", scope: coverage.scope, readPage: readSlack },
    ],
    generate: async (input, schema, options) => {
      const { task } = input as { task: string };
      if (!task.startsWith("Return JSON")) return base(input, schema, options);
      tasks.push(task);
      const seed = JSON.parse(task.slice(task.indexOf("\n{"))) as {
        syncResult?: { sourceKind: string; status: string }[];
        evidence: { excerpt: string }[];
      };
      const checkpoint = {
        intent: "",
        decisions: [],
        openQuestions: [],
        memoryIds: [],
        evidenceIds: [],
      };
      return schema.parse(
        seed.syncResult
          ? {
              version: 1,
              reply: [
                ...seed.evidence.map((e) => e.excerpt).filter((e) => e.includes("Standup")),
                ...seed.syncResult.map((r) => `${r.sourceKind} ${r.status}`),
              ].join("; "),
              checkpoint,
              // Ignored: one sync per owner message.
              sync: ["calendar"],
            }
          : {
              version: 1,
              reply: "Syncing calendar and Slack.",
              checkpoint,
              sync: ["calendar", "slack"],
            },
      );
    },
  });
  await enable(s);
  await s.mutate({
    version: 1,
    key: "enable-calendar",
    type: "source",
    sourceKind: "calendar",
    accountId: "synthetic",
    enabled: true,
    disclosure: "analysis-v1",
  });
  await s.mutate(refresh());
  expect(readCalendar).toHaveBeenCalledOnce();
  expect(
    store.serviceState(
      `source:${JSON.stringify(["calendar", "synthetic"])}`,
      z.object({ nextPollAt: z.number() }),
    )?.nextPollAt,
  ).toBeGreaterThan(Date.parse(time));

  await s.mutate({ ...chat("sync"), text: "Can you refresh my calendar and Slack?" });

  // nextPollAt is in the future, yet the requested sync read the calendar; Slack stays unread.
  expect(readCalendar).toHaveBeenCalledTimes(2);
  expect(readSlack).not.toHaveBeenCalled();
  expect(tasks).toHaveLength(2);
  expect(tasks[0]).toContain('"sources":[');
  const replies = store
    .messages("owner-assistant-chat")
    .filter((m) => m.role === "assistant")
    .map((m) => m.text);
  expect(replies.slice(-2)).toEqual([
    "Syncing calendar and Slack.",
    "Standup moved to 16:00; calendar fixture; slack disabled",
  ]);
});
