import { createHash } from "node:crypto";
import { z } from "zod";
import type { AssistantStore } from "./assistant-store.ts";
import { AssistantMemory, threadKey } from "./assistant-memory.ts";
import { AssistantContext, ContextRefused, type SyncOutcome } from "./assistant-context.ts";
import { AssistantPlan, clock, sameEventThreads } from "./assistant-plan.ts";
import {
  AssistantNotifications,
  notificationActionSchema,
  isDesignNotification,
  ownerQuietNow,
  QUIET_HOURS_KEY,
  quietHoursSchema,
} from "./assistant-notifications.ts";
import { AssistantScheduler, type CheckRunner } from "./assistant-scheduler.ts";
import { generateAssistant } from "./assistant-runner.ts";
import { matterLine, triageRecords, TRIAGE_BATCH } from "./assistant-triage.ts";
import { createAuthorizedCallSource } from "./assistant-call-source.ts";
import type { ReadOnlySourceAdapter } from "./assistant-sources.ts";
import { SourcePageSchema } from "./assistant-sources.ts";
import {
  sourceKindSchema,
  scheduleSchema,
  timezoneSchema,
  sourceKey,
  sourceRefSchema,
  type Coverage,
  type SourceRecord,
  type SourceRef,
  type Memory,
} from "./assistant-types.ts";

type SourceStatus = SyncOutcome & Pick<Coverage, "coveredFrom" | "coveredTo">;
const id = z.string().trim().min(1).max(128);
const consent = z.literal("analysis-v1");
export const ASSISTANT_DISCLOSURE =
  "Selected source text and metadata are processed by the configured constrained Claude CLI/model provider (which may use its network host). Minimal cited excerpts are cached locally; nonessential cache expires after 30 days. Owner chat and durable memories remain until deleted, corrected or forgotten. Disconnect stops reads and analysis; choose whether to purge local evidence. Source access authorizes no sends or agent dispatch. Asleep/off Macs catch up after wake.";
const base = { version: z.literal(1), key: id };
export const assistantMutationSchema = z.discriminatedUnion("type", [
  z
    .object({
      ...base,
      type: z.literal("message"),
      conversationId: id,
      text: z.string().trim().min(1).max(1600),
    })
    .strict(),
  z
    .object({
      ...base,
      type: z.literal("notification"),
      notificationId: id,
      action: notificationActionSchema,
      until: z.string().datetime().optional(),
    })
    .strict(),
  z.object({ ...base, type: z.literal("markRead"), ids: z.array(id).min(1).max(1000) }).strict(),
  z.object({ ...base, type: z.literal("refresh"), timezone: timezoneSchema }).strict(),
  z
    .object({
      ...base,
      type: z.literal("correct"),
      memoryId: id,
      value: z.string().trim().min(1).max(1024),
    })
    .strict(),
  z.object({ ...base, type: z.literal("forget"), memoryId: id }).strict(),
  z
    .object({
      ...base,
      type: z.literal("item"),
      itemId: id,
      action: z.enum(["open", "review", "snooze", "dismiss", "done", "start", "task"]),
      until: z.string().datetime().optional(),
    })
    .strict(),
  z
    .object({
      ...base,
      type: z.literal("source"),
      sourceKind: sourceKindSchema,
      accountId: id,
      enabled: z.boolean(),
      disclosure: consent.optional(),
      purge: z.boolean().optional(),
    })
    .strict(),
  z
    .object({ ...base, type: z.literal("schedule"), schedule: scheduleSchema, disclosure: consent })
    .strict(),
  z.object({ ...base, type: z.literal("reconcile"), conversationId: id, turnId: id }).strict(),
  z
    .object({
      ...base,
      type: z.literal("quietHours"),
      // null clears the global setting (the brief schedule's quiet hours apply again).
      quietHours: quietHoursSchema.extend({ timezone: timezoneSchema }).nullable(),
    })
    .strict(),
  z
    .object({
      ...base,
      type: z.literal("importCall"),
      selectedPath: z.string().min(1).max(2048),
      documentId: id,
      format: z.enum(["notes", "transcript"]),
      disclosure: consent,
    })
    .strict(),
]);
export type AssistantMutation = z.infer<typeof assistantMutationSchema>;
export type AssistantAdapter = ReadOnlySourceAdapter & {
  disconnect?: () => void;
  revoke?: () => void;
};
const settingSchema = z.object({
  enabled: z.boolean(),
  scope: z.string().optional(),
  nextPollAt: z.number(),
  cooldown: z.boolean().optional(),
});
const receiptSchema = z.object({
  digest: z.string(),
  state: z.enum(["pending", "done", "interrupted"]),
});
/** How long a Do-it card may sit accepted before it returns to To do. */
const ACCEPT_TIMEOUT_MS = 30 * 60_000;
const digest = (value: unknown) => createHash("sha256").update(JSON.stringify(value)).digest("hex");
const sourceLabel = (kind: string) =>
  kind === "gmail" ? "Mail" : kind === "slack" ? "Slack" : "Calendar";
const accountKey = (kind: string, account: string) => `source:${JSON.stringify([kind, account])}`;
const TRIAGE_PENDING = "triagePending";
const TRIAGE_FYI = "triageFyi";
const keysSchema = z.array(z.string());
// One fyi line per thread or calendar event (key); plain strings are lines stored before keys existed.
const fyiSchema = z.array(z.union([z.string(), z.object({ key: z.string(), line: z.string() })]));
const TRIAGE_FAILURE = "triageFailure";
const TRIAGE_DROPPED = "triageDropped";
const failureSchema = z.object({ tries: z.number(), retryAt: z.number() });
// A backlog past this many untriaged records drops the oldest; the count is kept and surfaces as one fyi line.
const TRIAGE_BACKLOG = 200;
// A failed batch stays pending and is retried after 1, 2, 4... minutes (capped at 30); after this many tries it is dropped so one poison batch cannot block the queue.
const TRIAGE_MAX_TRIES = 5;
// Between briefs, new triage verdicts wait here and reach the chat as one line at most hourly.
const CHAT_UPDATE = "chatUpdate";
const CHAT_UPDATE_EVERY = 60 * 60_000;
const chatUpdateSchema = z.object({
  lastAt: z.number(),
  pending: z.array(
    z.object({ key: z.string(), line: z.string(), needsOwner: z.boolean(), at: z.string() }),
  ),
  // Thread/event keys already posted; a revision of the same thread never posts again.
  sent: z.array(z.string()),
});
const PR_URL = /https:\/\/github\.com\/[\w.-]+\/[\w.-]+\/pull\/\d+/g;
/** Slack threads that involve the owner: a DM, one that tags them, one they wrote in, or one linking their own PR. */
function ownerThreads(sources: SourceRecord[]): Set<string> {
  const prs = new Set(
    sources.filter((s) => s.sourceKind === "github" && s.ownerAuthored).map((s) => s.externalId),
  );
  return new Set(
    sources
      .filter(
        (s) =>
          s.sourceKind === "slack" &&
          (s.ownerAuthored || s.addressesOwner || s.text.match(PR_URL)?.some((u) => prs.has(u))),
      )
      .map(threadKey),
  );
}
/** Owner nudge sink (notify_owner): one card and at most one ping per matterKey. */
export type OwnerNotify = (input: {
  matterKey: string;
  title: string;
  body: string;
  link?: string;
}) => Promise<unknown>;

const SELECTION_CHANGED =
  "Source selection changed; turn off and purge saved evidence, then enable with analysis consent";
const AWAITING_READ = "Enabled with analysis consent; awaiting scoped read";
const CHAT_COVERAGE = {
  status: "ok",
  reason: "Owner assistant chat only; no external source coverage",
} as const;

/** One owner-local composition. Adapters/identity maps are trusted host configuration, never model output. */
/** The user turn alone overflows the chat context budget; the app shows this text as is. */
export class MessageTooLong extends Error {
  constructor() {
    super("Message too long for the assistant. Shorten it and send again.");
  }
}
export class AssistantService {
  readonly assistantId = "owner";
  readonly conversationId = "owner-assistant-chat";
  readonly memory: AssistantMemory;
  readonly scheduler: AssistantScheduler;
  readonly notifications: AssistantNotifications;
  private context: AssistantContext;
  private plan: AssistantPlan;
  private adapters = new Map<string, AssistantAdapter>();
  private scopes: Pick<Coverage, "sourceKind" | "accountId" | "scope">[] = [
    { sourceKind: "chat", accountId: "owner", scope: "owner-assistant-chat" },
  ];
  private threadScopes: Record<string, string>;
  private lifetime = new AbortController();
  private revocation = new AbortController();
  private workSignal: AbortSignal = this.lifetime.signal;
  private chatSignal: AbortSignal = this.lifetime.signal;
  private queue: Promise<unknown> = Promise.resolve();
  private chatQueue: Promise<unknown> = Promise.resolve();
  private timer?: ReturnType<typeof setInterval>;
  private started = false;
  private ticking = false;
  private briefing?: Promise<unknown>;
  private sourceFactory: ((store: AssistantStore) => AssistantAdapter[]) | undefined;
  private disconnected = new Set<string>();
  private closed = false;
  private now: () => string;
  private generate: typeof generateAssistant;
  private notify: OwnerNotify | undefined;
  constructor(
    readonly store: AssistantStore,
    options: {
      sources?: (store: AssistantStore) => AssistantAdapter[];
      identities?: Readonly<Record<string, string>>;
      threadScopes?: Readonly<Record<string, string>>;
      generate?: typeof generateAssistant;
      now?: () => string;
      /** Starts background check runs; without it a due check fails and retries. */
      checks?: CheckRunner;
      /** Where triage sends needs-owner threads; without it triage only records fyi lines. */
      notify?: OwnerNotify;
    } = {},
  ) {
    this.threadScopes = {
      [JSON.stringify(["chat", "owner", this.conversationId])]: "owner-assistant",
      ...options.threadScopes,
    };
    this.sourceFactory = options.sources;
    this.now = options.now ?? (() => new Date().toISOString());
    store.ensureAssistant(this.assistantId);
    if (!store.conversations(this.assistantId).includes(this.conversationId))
      store.createConversation(this.assistantId, this.conversationId);
    const makeGenerate =
      (lane: "work" | "chat"): typeof generateAssistant =>
      (request, schema, settings) => {
        if (!this.enabled("chat", "owner"))
          return Promise.reject(new Error("Analysis consent required"));
        const signal = AbortSignal.any([
          this.lifetime.signal,
          this.revocation.signal,
          lane === "chat" ? this.chatSignal : this.workSignal,
          ...(settings?.signal ? [settings.signal] : []),
        ]);
        signal.throwIfAborted();
        return (options.generate ?? generateAssistant)(request, schema, {
          ...settings,
          signal,
        }).then((result) => {
          signal.throwIfAborted();
          return result;
        });
      };
    const workGenerate = makeGenerate("work");
    const chatGenerate = makeGenerate("chat");
    this.generate = workGenerate;
    this.notify = options.notify;
    this.memory = new AssistantMemory(store, {
      assistantId: this.assistantId,
      ...options,
      identities: {
        [JSON.stringify(["chat", "owner", "owner"])]: "owner:owner",
        ...options.identities,
      },
      threadScopes: this.threadScopes,
      generate: workGenerate,
    });
    this.context = new AssistantContext(store, {
      assistantId: this.assistantId,
      generate: chatGenerate,
      now: this.now,
    });
    this.plan = new AssistantPlan(store, {
      assistantId: this.assistantId,
      threadScopes: this.threadScopes,
      coverageScopes: this.scopes,
      includesRecord: (record) => {
        const adapter = this.adapters.get(accountKey(record.sourceKind, record.accountId));
        return (
          this.enabled(record.sourceKind, record.accountId) &&
          adapter?.includesRecord?.(record) === true
        );
      },
      generate: workGenerate,
      now: this.now,
      fyi: () => this.triageFyi(),
      conversationId: this.conversationId,
    });
    this.scheduler = new AssistantScheduler(
      store,
      this.assistantId,
      (request) => {
        const work = (async () => {
          // Only the plan runs here: tick() has just polled and extracted, and the scheduler's
          // 60 s budget cannot also fit a forced poll plus extraction calls (juancode-66ma).
          const result = await this.plan.generate(request);
          // Folded into this brief; a failed brief keeps them for the next one.
          this.store.putServiceState(TRIAGE_FYI, []);
          this.store.putServiceState(TRIAGE_DROPPED, 0);
          return result;
        })();
        this.briefing = work;
        return work;
      },
      () => new Date(this.now()),
      options.checks,
      this.conversationId,
    );
    this.notifications = new AssistantNotifications(store, this.scheduler, this.assistantId, () =>
      Date.parse(this.now()),
    );
    for (const adapter of options.sources?.(store) ?? []) this.register(adapter);
    // Repair chat rows enabled before chat coverage went straight to ok.
    for (const c of store.coverage())
      if (c.sourceKind === "chat" && c.reason === AWAITING_READ)
        store.putCoverage({ ...c, ...CHAT_COVERAGE });
    for (const kind of sourceKindSchema.options) {
      if (kind === "calendar") continue;
      if (!store.coverage().some((c) => c.sourceKind === kind))
        store.putCoverage(this.unconfiguredCoverage(kind));
    }
    for (const c of store
      .coverage()
      .filter(
        (c) =>
          c.sourceKind !== "chat" &&
          c.accountId !== "unconfigured" &&
          !this.adapters.has(accountKey(c.sourceKind, c.accountId)),
      )) {
      store.putCoverage({
        ...c,
        status: c.sourceKind === "call" ? "disabled" : "unavailable",
        reason:
          c.sourceKind === "call"
            ? "Reselect document and authorize import after restart"
            : "Approved account transport is not configured in this process; analysis inactive",
      });
      store.putServiceState(accountKey(c.sourceKind, c.accountId), {
        enabled: false,
        nextPollAt: 0,
      });
    }
  }
  private enabled(kind: string, account: string) {
    const setting = this.store.serviceState(accountKey(kind, account), settingSchema);
    const adapter = this.adapters.get(accountKey(kind, account));
    return setting?.enabled === true && (!adapter || setting.scope === adapter.scope);
  }
  private register(adapter: AssistantAdapter) {
    const key = accountKey(adapter.sourceKind, adapter.accountId);
    if (this.adapters.has(key))
      throw new Error("One coordinated selection per source account required");
    this.adapters.set(key, adapter);
    if (
      !this.store
        .coverage()
        .some(
          (c) =>
            c.sourceKind === adapter.sourceKind &&
            c.accountId === adapter.accountId &&
            c.scope === adapter.scope,
        )
    )
      this.store.putCoverage({
        version: 1,
        sourceKind: adapter.sourceKind,
        accountId: adapter.accountId,
        scope: adapter.scope,
        status: "disabled",
        lastSuccessAt: null,
        coveredFrom: null,
        coveredTo: null,
        reason: "Configured scoped source; explicit analysis consent required",
      });
    const setting = this.store.serviceState(key, settingSchema);
    if (setting?.scope && setting.scope !== adapter.scope) {
      const current = this.store
        .coverage()
        .find(
          (c) =>
            c.sourceKind === adapter.sourceKind &&
            c.accountId === adapter.accountId &&
            c.scope === adapter.scope,
        )!;
      this.store.putCoverage({
        ...current,
        status: "disabled",
        reason: SELECTION_CHANGED,
      });
    }
    this.scopes.push({
      sourceKind: adapter.sourceKind,
      accountId: adapter.accountId,
      scope: adapter.scope,
    });
  }
  private unconfiguredCoverage(kind: Coverage["sourceKind"]): Coverage {
    const chat = kind === "chat";
    return {
      version: 1,
      sourceKind: kind,
      accountId: chat ? "owner" : "unconfigured",
      scope: chat ? this.conversationId : "unconfigured",
      status: chat ? "disabled" : "unavailable",
      lastSuccessAt: null,
      coveredFrom: null,
      coveredTo: null,
      reason: chat
        ? "Enable analysis after reviewing the disclosure"
        : "No approved source/account/transport configured",
    };
  }
  /** Triage fyi lines plus the dropped-backlog line: read by the brief seed and by Today. */
  private triageFyi() {
    const dropped = this.store.serviceState(TRIAGE_DROPPED, z.number()) ?? 0;
    return [
      ...(this.store.serviceState(TRIAGE_FYI, fyiSchema) ?? []).map((e) =>
        typeof e === "string" ? e : e.line,
      ),
      ...(dropped
        ? [`triage: ${dropped} older mail/Slack/calendar items were not triaged (backlog full)`]
        : []),
    ];
  }
  /**
   * What snapshot() content depends on: the store's revision, the wall-clock minute (schedule and
   * quiet-hours math is minute-grained) and the adapters' scopes.
   */
  private snapshotKey() {
    const scopes = [...this.adapters].map(([key, adapter]) => `${key}=${adapter.scope}`).join();
    const minute = Math.floor(Date.parse(this.now()) / 60_000);
    return `${this.store.revision()}|${minute}|${scopes}`;
  }
  private cachedSnapshot?: {
    key: string;
    tag: string;
    value: ReturnType<AssistantService["buildSnapshot"]>;
  };
  /**
   * A digest of the last snapshot() result's content, so a rebuild that changed nothing keeps its
   * ETag. Undefined when that result was not cached (built inside a transaction).
   */
  get snapshotTag() {
    return this.cachedSnapshot?.tag;
  }
  snapshot() {
    for (const item of this.store.items(this.assistantId))
      if (
        item.state === "accepted" &&
        item.acceptedAt &&
        Date.parse(this.now()) - Date.parse(item.acceptedAt) > ACCEPT_TIMEOUT_MS
      )
        this.store.putItem({ ...item, state: "proposed", acceptedAt: undefined });
    // Building reads every table (50–150 ms on a real store); the app polls it every 15 s.
    if (this.cachedSnapshot?.key === this.snapshotKey()) return this.cachedSnapshot.value;
    const value = this.buildSnapshot();
    // Keyed after the build: notifications.pending() records new receipts as it reads. Never kept
    // from inside a transaction: a rollback would leave the key unchanged and the content wrong.
    this.cachedSnapshot = this.store.inTransaction
      ? undefined
      : { key: this.snapshotKey(), tag: digest(value), value };
    return value;
  }
  private buildSnapshot() {
    const items = this.store.items(this.assistantId);
    const rows = this.store.coverage();
    if (!rows.some((row) => row.sourceKind === "calendar"))
      rows.push(this.unconfiguredCoverage("calendar"));
    const coverage = rows.filter(
      (c) =>
        (!this.adapters.has(accountKey(c.sourceKind, c.accountId)) ||
          this.adapters.get(accountKey(c.sourceKind, c.accountId))!.scope === c.scope) &&
        (c.accountId !== "unconfigured" ||
          !rows.some(
            (other) => other.sourceKind === c.sourceKind && other.accountId !== "unconfigured",
          )),
    );
    const brief = this.store.briefs(this.assistantId).at(-1);
    const notifications = this.notifications.pending();
    return {
      version: 1,
      assistantId: this.assistantId,
      conversationId: this.conversationId,
      brief,
      coverage,
      disclosure: ASSISTANT_DISCLOSURE,
      mode: "connected",
      fyi: this.triageFyi(),
      items: items.filter((item) => !isDesignNotification(item)),
      // Memories are megabytes and only Settings lists them: see memories(). The empty list stays
      // because older apps fail to decode a snapshot without it.
      memories: [] as Memory[],
      sources: this.evidence(items.flatMap((i) => i.sourceRefs)),
      messages: this.store.messages(this.conversationId),
      // Without each schedule's occurrence history, which no client reads.
      schedules: this.scheduler.inspect().map(({ schedule, nextRun }) => {
        const { id, enabled, expression, timezone } = schedule;
        return { schedule: { id, enabled, expression, timezone }, nextRun };
      }),
      notifications,
      unreadCount: notifications.filter((r) => !r.read).length,
      quietHours: this.store.serviceState(QUIET_HOURS_KEY, quietHoursSchema.nullable()) ?? null,
      recovery: this.store.generationState(this.conversationId).turnId,
      settings: coverage.map((c) => ({
        sourceKind: c.sourceKind,
        accountId: c.accountId,
        enabled: this.enabled(c.sourceKind, c.accountId),
      })),
    };
  }
  /** Every live memory with the evidence it cites, for Settings > Assistant. */
  memories() {
    const memories = this.store.memories(this.assistantId);
    return {
      version: 1,
      memories,
      sources: this.evidence(memories.flatMap((m) => m.sourceRefs)),
    };
  }
  /** Only cited minimal evidence is exposed; list/status never returns the source corpus. */
  private evidence(refs: SourceRef[]) {
    // A Set, not refs.some per source: sourceKey parses, and sources × refs blocked the loop for seconds.
    const cited = new Set(refs.map(sourceKey));
    return this.store
      .sourcesByKey(cited)
      .filter((s) => !!s.text && cited.has(sourceKey(s)) && !this.store.isSuppressed(s));
  }
  private serial<T>(fn: () => Promise<T>, lane: "queue" | "chatQueue" = "queue"): Promise<T> {
    const work = this[lane]
      .catch(() => undefined)
      .then(() => {
        if (this.closed) throw new Error("Assistant stopped");
        return fn();
      });
    this[lane] = work;
    return work;
  }
  private beginOperation(lane: "work" | "chat", callerSignal?: AbortSignal) {
    const controller = new AbortController();
    const cancel = () => controller.abort();
    callerSignal?.addEventListener("abort", cancel, { once: true });
    if (callerSignal?.aborted) cancel();
    const signal = AbortSignal.any([
      this.lifetime.signal,
      this.revocation.signal,
      controller.signal,
    ]);
    if (lane === "work") this.workSignal = signal;
    else this.chatSignal = signal;
    return {
      signal,
      finish: () => {
        callerSignal?.removeEventListener("abort", cancel);
        if (lane === "work" && this.workSignal === signal) this.workSignal = this.lifetime.signal;
        if (lane === "chat" && this.chatSignal === signal) this.chatSignal = this.lifetime.signal;
      },
    };
  }
  private revokeOperations() {
    this.revocation.abort();
    this.revocation = new AbortController();
  }
  private pollSoon() {
    void this.serial(async () => {
      const op = this.beginOperation("work");
      try {
        await this.poll(op.signal);
        op.signal.throwIfAborted();
        if (this.enabled("chat", "owner")) await this.extractMemory();
      } finally {
        op.finish();
      }
    }).catch(() => undefined);
  }
  private extractMemorySoon() {
    void this.serial(async () => {
      const op = this.beginOperation("work");
      try {
        if (this.enabled("chat", "owner")) await this.extractMemory();
      } finally {
        op.finish();
      }
    }).catch(() => undefined);
  }
  start() {
    if (this.started || this.closed) return;
    this.started = true;
    const tick = () => {
      if (this.ticking) return;
      this.ticking = true;
      void this.serial(async () => {
        const op = this.beginOperation("work");
        try {
          await this.poll(op.signal);
          op.signal.throwIfAborted();
          await this.checkUpcomingMeetings();
          op.signal.throwIfAborted();
          await this.triageNew();
          op.signal.throwIfAborted();
          if (this.enabled("chat", "owner")) await this.extractMemory();
          op.signal.throwIfAborted();
          await this.scheduler.tick();
          await this.briefing?.catch(() => undefined);
        } finally {
          op.finish();
        }
      })
        .catch(() => undefined)
        .finally(() => {
          this.ticking = false;
        });
    };
    tick();
    this.timer = setInterval(tick, 60_000);
    this.timer.unref();
  }
  async stop() {
    this.closed = true;
    if (this.timer) clearInterval(this.timer);
    this.lifetime.abort();
    for (const adapter of this.adapters.values()) {
      adapter.disconnect?.();
      adapter.revoke?.();
    }
    await Promise.all([this.queue.catch(() => undefined), this.chatQueue.catch(() => undefined)]);
  }
  /** Memory is best-effort for the day plan: one rejected extraction (rolled back, retried
   *  later) must not stop the brief, or a single bad claim blocks every refresh. */
  private async extractMemory() {
    try {
      await this.memory.runPending(10);
    } catch (error) {
      console.error("assistant memory extraction failed; planning without it:", error);
    }
  }

  /** Small-model triage of records first seen since the last pass: needs-owner nudges once
   *  per thread (notify_owner dedupes by matterKey), fyi waits for the next brief. */
  async triageNew(): Promise<void> {
    await this.triageBatch();
    this.postChatUpdate();
  }

  /** One chat line when new needs-owner threads (or several fyi) arrived since the last one:
   *  at most hourly, never in quiet hours, each thread or event once. */
  private postChatUpdate() {
    const state = this.store.serviceState(CHAT_UPDATE, chatUpdateSchema);
    const now = Date.parse(this.now());
    if (
      !state?.pending.length ||
      !this.enabled("chat", "owner") ||
      now - state.lastAt < CHAT_UPDATE_EVERY ||
      ownerQuietNow(this.store, this.assistantId, now) ||
      (!state.pending.some((p) => p.needsOwner) && state.pending.length < 3)
    )
      return;
    const timezone =
      this.store.briefs(this.assistantId).at(-1)?.timezone ??
      this.store.schedules(this.assistantId)[0]?.timezone ??
      "UTC";
    const items = [...state.pending].sort((a, b) => Number(b.needsOwner) - Number(a.needsOwner));
    const since = clock(items.map((p) => p.at).sort()[0]!, timezone);
    this.store.appendMessage({
      version: 1,
      id: `update:${this.now()}`,
      conversationId: this.conversationId,
      role: "assistant",
      text: `Since ${since}: ${items.map((p) => p.line).join("; ")}.`,
      createdAt: this.now(),
    });
    this.store.putServiceState(CHAT_UPDATE, {
      lastAt: now,
      pending: [],
      sent: [...state.sent, ...items.map((p) => p.key)].slice(-500),
    });
  }

  private async triageBatch(): Promise<void> {
    const pending = this.store.serviceState(TRIAGE_PENDING, keysSchema) ?? [];
    if (!pending.length || !this.enabled("chat", "owner")) return;
    const failure = this.store.serviceState(TRIAGE_FAILURE, failureSchema) ?? {
      tries: 0,
      retryAt: 0,
    };
    if (Date.parse(this.now()) < failure.retryAt) return;
    const records = pending
      .slice(0, TRIAGE_BATCH)
      .map((key) => {
        const [sourceKind, accountId, externalId, revision] = JSON.parse(key) as unknown[];
        const ref = sourceRefSchema.safeParse({ sourceKind, accountId, externalId, revision });
        return ref.success ? this.store.getSource(ref.data) : undefined;
      })
      .filter((r): r is SourceRecord => !!r && this.currentRecord(r));
    let unsent = new Set<string>();
    let failed = false;
    try {
      const result = await triageRecords(records, this.generate);
      // Records cut by the request budget stay pending for the next pass.
      unsent = new Set(records.slice(result.sent).map(sourceKey));
      let fyi = this.store.serviceState(TRIAGE_FYI, fyiSchema) ?? [];
      // A Gmail invite counts as its calendar event, so the meeting is listed once.
      const sameEvent = sameEventThreads(records);
      const update = this.store.serviceState(CHAT_UPDATE, chatUpdateSchema) ?? {
        lastAt: 0,
        pending: [],
        sent: [],
      };
      const involved = ownerThreads(this.store.sources());
      for (const v of result.verdicts) {
        const record = records.find((r) => r.threadId === v.threadId)!;
        const key = threadKey(sameEvent.get(threadKey(record)) ?? record);
        // Slack threads the owner has no part in stay a line in Today: no chat update, no nudge.
        const ambient = record.sourceKind === "slack" && !involved.has(threadKey(record));
        if (v.verdict !== "ignore" && !ambient && !update.sent.includes(key)) {
          update.pending = update.pending.filter((p) => p.key !== key);
          update.pending.push({
            key,
            line: `${v.why.trim().slice(0, 200)} (${sourceLabel(record.sourceKind)})`,
            needsOwner: v.verdict === "needs-owner",
            at: this.now(),
          });
        }
        // "kind time: why": Today shows the time (message time, or the event's start) and a
        // source icon; the brief seed reads it as is. A later revision of the same thread or
        // event replaces its line instead of adding a second one.
        if (v.verdict === "fyi" || (ambient && v.verdict === "needs-owner")) {
          fyi = fyi.filter((e) => typeof e === "string" || e.key !== key);
          fyi.push({
            key,
            line: `${record.sourceKind} ${record.occurredAt}: ${v.why}`.slice(0, 300),
          });
        }
        if (v.verdict === "needs-owner" && !ambient)
          await this.notify?.({
            matterKey: `${record.sourceKind}:${record.accountId}:${record.threadId}`,
            // The card's title is the action the owner owes; the body says who and what.
            title: v.why.trim().slice(0, 200) || `${sourceLabel(record.sourceKind)} needs you`,
            body: matterLine(record),
            link: record.uri,
          });
      }
      this.store.putServiceState(TRIAGE_FYI, fyi.slice(-20));
      this.store.putServiceState(CHAT_UPDATE, { ...update, pending: update.pending.slice(-20) });
    } catch (error) {
      const tries = failure.tries + 1;
      failed = tries < TRIAGE_MAX_TRIES;
      this.store.putServiceState(
        TRIAGE_FAILURE,
        failed
          ? {
              tries,
              retryAt: Date.parse(this.now()) + Math.min(60_000 * 2 ** (tries - 1), 1_800_000),
            }
          : { tries: 0, retryAt: 0 },
      );
      console.error(
        failed ? "assistant triage failed; will retry:" : "assistant triage failed; batch dropped:",
        error instanceof Error ? error.message : error,
      );
    }
    if (failed) return;
    this.store.putServiceState(TRIAGE_FAILURE, { tries: 0, retryAt: 0 });
    const now = this.store.serviceState(TRIAGE_PENDING, keysSchema) ?? [];
    const done = new Set(pending.slice(0, TRIAGE_BATCH).filter((k) => !unsent.has(k)));
    this.store.putServiceState(
      TRIAGE_PENDING,
      now.filter((k) => !done.has(k)),
    );
  }

  private currentRecord(record: SourceRecord) {
    const adapter = this.adapters.get(accountKey(record.sourceKind, record.accountId));
    return (
      this.enabled(record.sourceKind, record.accountId) &&
      adapter?.includesRecord?.(record) === true &&
      !record.deleted &&
      !this.store.isSuppressed(record)
    );
  }

  /** Revisit unchanged events as they approach; new-source triage alone cannot do this. */
  async checkUpcomingMeetings() {
    if (!this.notify || !this.enabled("chat", "owner")) return;
    const now = Date.parse(this.now());
    const latest = new Map<string, SourceRecord>();
    for (const record of this.store.sources())
      if (record.sourceKind === "calendar")
        latest.set(JSON.stringify([record.accountId, record.externalId]), record);
    for (const record of latest.values()) {
      const start = Date.parse(record.occurredAt);
      const coverage = this.store
        .coverage()
        .find(
          (c) =>
            c.sourceKind === record.sourceKind &&
            c.accountId === record.accountId &&
            c.scope === this.adapters.get(accountKey(record.sourceKind, record.accountId))?.scope,
        );
      if (
        !this.currentRecord(record) ||
        start < now ||
        start > now + 30 * 60_000 ||
        !coverage?.lastSuccessAt ||
        now - Date.parse(coverage.lastSuccessAt) > 30 * 60_000 ||
        !["ok", "partial", "fixture"].includes(coverage.status)
      )
        continue;
      await this.notify({
        matterKey: `meeting:${record.accountId}:${record.externalId}:${record.occurredAt}`,
        title: `Upcoming: ${record.text.split("\n", 1)[0]}`.slice(0, 200),
        body: `Starts ${record.occurredAt}`,
        link: record.uri,
      });
    }
  }

  /** Today's brief footer lists sources it did not read; say so once when one has been read since. */
  private catchUpBrief() {
    const brief = this.store.briefs(this.assistantId).at(-1);
    if (!brief) return;
    const day = new Intl.DateTimeFormat("en-CA", { timeZone: brief.timezone }).format(
      new Date(this.now()),
    );
    if (brief.localDate !== day) return;
    const live = this.store.coverage();
    const kinds = new Set(
      brief.coverage
        .filter(
          (b) =>
            ["disabled", "unavailable", "unauthorized"].includes(b.status) &&
            b.accountId !== "unconfigured" &&
            live.some(
              (c) =>
                c.sourceKind === b.sourceKind &&
                c.accountId === b.accountId &&
                ["ok", "partial", "fixture"].includes(c.status) &&
                !!c.lastSuccessAt &&
                c.lastSuccessAt > brief.generatedAt,
            ),
        )
        .map((b) => b.sourceKind),
    );
    const known = new Set(this.store.messages(this.conversationId).map((m) => m.id));
    for (const kind of kinds) {
      // One id per brief and kind: later polls find it and stay quiet.
      const id = `catchup:${brief.id}:${kind}`;
      if (known.has(id)) continue;
      this.store.appendMessage({
        version: 1,
        id,
        conversationId: this.conversationId,
        role: "assistant",
        text: `Update: ${kind} is being read now. The brief as of ${clock(brief.generatedAt, brief.timezone)} did not include it; ask for a refresh to fold it in.`,
        createdAt: this.now(),
      });
    }
  }

  private async poll(signal: AbortSignal, force = false, kinds?: ReadonlySet<string>) {
    await this.pollAdapters(signal, force, kinds);
    this.catchUpBrief();
  }

  private async pollAdapters(signal: AbortSignal, force = false, kinds?: ReadonlySet<string>) {
    for (const [key, adapter] of this.adapters) {
      if (kinds && !kinds.has(adapter.sourceKind)) continue;
      const stop = AbortSignal.any([
        signal,
        this.workSignal,
        this.revocation.signal,
        this.lifetime.signal,
      ]);
      const timeout = AbortSignal.timeout(60_000);
      const deadline = AbortSignal.any([stop, timeout]);
      const setting = this.store.serviceState(key, settingSchema);
      if (
        !setting?.enabled ||
        setting.scope !== adapter.scope ||
        (setting.nextPollAt > Date.parse(this.now()) && (!force || setting.cooldown === true))
      )
        continue;
      // Persist before the read; crash/restart cannot create a tight retry loop.
      this.store.putServiceState(key, {
        ...setting,
        cooldown: false,
        nextPollAt: Date.parse(this.now()) + 15 * 60_000,
      });
      try {
        for (let pass = 0; pass < 4; pass++) {
          deadline.throwIfAborted();
          const cursor = this.store.sourceCursor(
            adapter.sourceKind,
            adapter.accountId,
            adapter.scope,
          );
          const page = SourcePageSchema.parse(
            await adapter.readPage({
              cursor: cursor || undefined,
              limit: 100,
              maxBytes: 262_144,
              signal: deadline,
            }),
          );
          // A source that ran out of time hands back what it did read, marked partial: keep it.
          const late = timeout.aborted && !stop.aborted;
          if (!late || page.coverage.status !== "partial") deadline.throwIfAborted();
          if (!this.enabled(adapter.sourceKind, adapter.accountId)) break;
          if (
            page.coverage.sourceKind !== adapter.sourceKind ||
            page.coverage.accountId !== adapter.accountId ||
            page.coverage.scope !== adapter.scope ||
            page.records.some(
              (r) => r.sourceKind !== adapter.sourceKind || r.accountId !== adapter.accountId,
            )
          )
            throw new Error("Adapter scope mismatch");
          const limited =
            page.retryAt !== undefined ||
            /rate limit|Retry-After/i.test(page.coverage.reason ?? "");
          this.store.transaction(() => {
            if (limited) {
              // Legacy adapters without a deadline retain the conservative restart fence.
              const nextPollAt =
                page.retryAt === undefined
                  ? Date.parse(this.now()) + 86_400_000
                  : Date.parse(page.retryAt);
              this.store.putServiceState(key, {
                ...setting,
                cooldown: true,
                nextPollAt,
              });
              page.coverage.reason = `${page.coverage.reason ?? "Provider cooldown"}; next eligible poll ${new Date(nextPollAt).toISOString()}${page.retryAt === undefined ? " (conservative 24-hour fallback; exact deadline unavailable)" : ""}`;
            }
            // Only text the owner did not write, first seen at this revision, is triaged.
            const fresh = page.records
              .filter(
                (r) =>
                  ["gmail", "slack", "calendar"].includes(r.sourceKind) &&
                  !r.deleted &&
                  !r.ownerAuthored &&
                  !this.store.getSource(r),
              )
              .map(sourceKey);
            this.store.ingest({
              sources: page.records,
              coverage: page.coverage,
              cursor: page.nextCursor ?? "",
            });
            if (fresh.length) {
              const all = [
                ...(this.store.serviceState(TRIAGE_PENDING, keysSchema) ?? []),
                ...fresh,
              ];
              const dropped = Math.max(0, all.length - TRIAGE_BACKLOG);
              if (dropped) {
                console.warn(`assistant triage backlog full; dropped ${dropped} oldest items`);
                this.store.putServiceState(
                  TRIAGE_DROPPED,
                  (this.store.serviceState(TRIAGE_DROPPED, z.number()) ?? 0) + dropped,
                );
              }
              this.store.putServiceState(TRIAGE_PENDING, all.slice(-TRIAGE_BACKLOG));
            }
          });
          if (
            !page.nextCursor ||
            page.nextCursor === cursor ||
            limited ||
            late ||
            ["unauthorized", "unavailable", "disabled"].includes(page.coverage.status)
          )
            break;
        }
      } catch {
        if (!this.enabled(adapter.sourceKind, adapter.accountId)) continue;
        const old = this.store
          .coverage()
          .find(
            (c) =>
              c.sourceKind === adapter.sourceKind &&
              c.accountId === adapter.accountId &&
              c.scope === adapter.scope,
          );
        this.store.putCoverage({
          version: 1,
          sourceKind: adapter.sourceKind,
          accountId: adapter.accountId,
          scope: adapter.scope,
          lastSuccessAt: null,
          coveredFrom: null,
          coveredTo: null,
          ...old,
          status: "partial",
          reason: "Read interrupted or failed; previous checkpoint retained",
        });
      }
    }
  }
  /** Forced poll of just these kinds on the work lane, so it never overlaps a background poll. */
  private async syncSources(kinds: readonly string[], signal: AbortSignal): Promise<SyncOutcome[]> {
    await this.serial(async () => {
      const op = this.beginOperation("work", signal);
      try {
        await this.poll(op.signal, true, new Set(kinds));
      } finally {
        op.finish();
      }
    });
    return this.sourceOutcomes(kinds);
  }
  /** Each kind's accounts as they stand: the current selection only, and never silently missing. */
  private sourceOutcomes(kinds: readonly string[]): SourceStatus[] {
    const rows = this.store.coverage();
    return kinds.flatMap((kind): SourceStatus[] => {
      const accounts = rows.filter((c) => {
        if (c.sourceKind !== kind) return false;
        const adapter = this.adapters.get(accountKey(c.sourceKind, c.accountId));
        if (adapter) return adapter.scope === c.scope;
        return (
          c.accountId !== "unconfigured" ||
          !rows.some((o) => o.sourceKind === kind && o.accountId !== "unconfigured")
        );
      });
      if (!accounts.length)
        return [
          {
            sourceKind: kind,
            accountId: null,
            enabled: false,
            status: "not-connected",
            lastSuccessAt: null,
            coveredFrom: null,
            coveredTo: null,
            reason: null,
          },
        ];
      return accounts.map((c) => {
        const enabled = this.enabled(c.sourceKind, c.accountId);
        return {
          sourceKind: kind,
          accountId: c.accountId,
          enabled,
          status: enabled ? c.status : "disabled",
          lastSuccessAt: c.lastSuccessAt,
          coveredFrom: c.coveredFrom,
          coveredTo: c.coveredTo,
          reason: c.reason?.slice(0, 120) ?? null,
        };
      });
    });
  }
  /**
   * On-demand read for an acting session: each source's status plus the current records of the
   * readable ones, under the same enable, account and window rules as the brief. `sync` re-reads
   * enabled sources first; nothing here can enable one.
   */
  async readSources(kinds: readonly string[], sync = false, signal = this.lifetime.signal) {
    if (this.closed) throw new Error("Assistant stopped");
    if (sync) await this.syncSources(kinds, signal);
    const sources = this.sourceOutcomes(kinds).map((s) => ({
      ...s,
      readable: s.enabled && !["disabled", "unauthorized", "unavailable"].includes(s.status),
    }));
    const readable = new Set(
      sources.filter((s) => s.readable).map((s) => accountKey(s.sourceKind, s.accountId!)),
    );
    // The newest revision of each item wins; a tombstone tied with it hides the item.
    const latest = new Map<string, SourceRecord>();
    for (const r of this.store.sources()) {
      if (!readable.has(accountKey(r.sourceKind, r.accountId))) continue;
      const key = JSON.stringify([r.sourceKind, r.accountId, r.externalId]);
      const prev = latest.get(key);
      const newer = prev
        ? Date.parse(r.fetchedAt) - Date.parse(prev.fetchedAt) ||
          Date.parse(r.occurredAt) - Date.parse(prev.occurredAt)
        : 1;
      if (newer > 0 || (newer === 0 && r.deleted)) latest.set(key, r);
    }
    return {
      sources,
      records: [...latest.values()].filter((r) => !!r.text && this.currentRecord(r)),
    };
  }
  async mutate(input: unknown, signal?: AbortSignal) {
    if (this.closed) throw new Error("Assistant stopped");
    const action = assistantMutationSchema.parse(input);
    const existingReceipt = this.store.serviceState(`receipt:${action.key}`, receiptSchema);
    if (existingReceipt && existingReceipt.digest !== digest(action))
      return Promise.reject(new Error("Idempotency key conflict"));
    // Owner revocation/correction takes effect before queued work can reuse obsolete evidence.
    if (
      !existingReceipt &&
      (action.type === "correct" ||
        action.type === "forget" ||
        (action.type === "source" && !action.enabled))
    ) {
      this.validate(action);
      this.revokeOperations();
      if (action.type === "source") {
        const adapter = this.adapters.get(accountKey(action.sourceKind, action.accountId));
        adapter?.disconnect?.();
        adapter?.revoke?.();
        this.disconnected.add(accountKey(action.sourceKind, action.accountId));
      }
      return this.store.transaction(() => {
        this.apply(action);
        this.store.putServiceState(`receipt:${action.key}`, {
          digest: digest(action),
          state: "done",
        });
        return { ...this.snapshot(), requestState: "done" };
      });
    }
    // Card actions are one synchronous write: queued behind a poll, triage or plan refresh
    // (model calls, up to minutes) they left the Today card hanging (juancode-c41p).
    if (action.type === "item" || action.type === "notification" || action.type === "markRead") {
      if (existingReceipt) return { ...this.snapshot(), requestState: existingReceipt.state };
      return this.store.transaction(() => {
        this.validate(action);
        this.apply(action);
        this.store.putServiceState(`receipt:${action.key}`, {
          digest: digest(action),
          state: "done",
        });
        return { ...this.snapshot(), requestState: "done" };
      });
    }
    signal?.throwIfAborted();
    const chatLane = action.type === "message" || action.type === "reconcile";
    return this.serial(
      async () => {
        signal?.throwIfAborted();
        const key = `receipt:${action.key}`;
        const hash = digest(action);
        const previous = this.store.serviceState(key, receiptSchema);
        if (previous) {
          if (previous.digest !== hash) throw new Error("Idempotency key conflict");
          if (action.type !== "message" || previous.state === "done")
            return { ...this.snapshot(), requestState: previous.state };
          // Chat turns run one at a time, so "pending" here is a turn a restart cut off.
          // Only the owner's newest message is retried in place; an older one needs a new key.
          const newest = this.store
            .messages(action.conversationId)
            .filter((m) => m.role === "user")
            .at(-1);
          if (newest?.id !== `chat-${digest(action.key)}`)
            return { ...this.snapshot(), requestState: "interrupted" };
        }
        const op = this.beginOperation(chatLane ? "chat" : "work", signal);
        try {
          op.signal.throwIfAborted();
          this.validate(action);
          if (action.type !== "message")
            this.store.putServiceState(key, { digest: hash, state: "pending" });
          if (action.type === "message") {
            const at = this.now();
            const messageId = `chat-${digest(action.key)}`;
            if (!previous)
              this.store.transaction(() => {
                this.store.putServiceState(key, { digest: hash, state: "pending" });
                this.store.appendMessage({
                  version: 1,
                  id: messageId,
                  conversationId: action.conversationId,
                  role: "user",
                  text: action.text,
                  createdAt: at,
                });
                this.store.ingest({
                  sources: [
                    {
                      version: 1,
                      sourceKind: "chat",
                      accountId: "owner",
                      externalId: messageId,
                      revision: "1",
                      threadId: action.conversationId,
                      authorId: "owner",
                      occurredAt: at,
                      fetchedAt: at,
                      uri: `juancode://assistant/chat/${messageId}`,
                      text: action.text,
                      ownerAuthored: true,
                    },
                  ],
                  coverage: {
                    version: 1,
                    sourceKind: "chat",
                    accountId: "owner",
                    scope: action.conversationId,
                    lastSuccessAt: at,
                    coveredFrom: null,
                    coveredTo: null,
                    ...CHAT_COVERAGE,
                  },
                  cursor: "",
                });
              });
            const first = await this.context.turn(
              action.conversationId,
              action.text,
              false,
              messageId,
            );
            // One sync per owner message: the follow-up turn's own sync request is ignored.
            if (first.response.sync?.length) {
              const syncResult = await this.syncSources(first.response.sync, op.signal);
              op.signal.throwIfAborted();
              await this.context.turn(
                action.conversationId,
                action.text,
                false,
                messageId,
                syncResult,
              );
            }
          } else if (action.type === "refresh") {
            await this.poll(op.signal, true);
            op.signal.throwIfAborted();
            await this.extractMemory();
            op.signal.throwIfAborted();
            await this.plan.refresh({
              occurrenceId: `refresh-${digest(action.key)}`,
              assistantId: this.assistantId,
              localDate: new Intl.DateTimeFormat("en-CA", {
                timeZone: action.timezone,
                year: "numeric",
                month: "2-digit",
                day: "2-digit",
              }).format(new Date(this.now())),
              timezone: action.timezone,
              dueAt: this.now(),
              late: false,
              signal: op.signal,
            });
          } else if (action.type === "importCall") {
            for (const [key, selected] of this.adapters) {
              if (selected.sourceKind !== "call") continue;
              selected.revoke?.();
              this.apply({
                version: 1,
                key: action.key,
                type: "source",
                sourceKind: "call",
                accountId: selected.accountId,
                enabled: false,
                purge: false,
              });
              this.adapters.delete(key);
            }
            const adapter = createAuthorizedCallSource({
              selectedPath: action.selectedPath,
              accountId: `owner-selected-call-${digest(action.documentId).slice(0, 32)}`,
              documentId: action.documentId,
              meetingId: action.documentId,
              format: action.format,
              readAndAnalyze: true,
              synthetic: false,
            });
            const old = this.adapters.get(accountKey("call", adapter.accountId));
            old?.revoke?.();
            this.adapters.delete(accountKey("call", adapter.accountId));
            this.scopes.splice(
              0,
              this.scopes.length,
              ...this.scopes.filter(
                (s) => !(s.sourceKind === "call" && s.accountId === adapter.accountId),
              ),
            );
            this.register(adapter);
            this.threadScopes[JSON.stringify(["call", adapter.accountId, action.documentId])] =
              `owner-call:${action.documentId}`;
            this.store.putServiceState(accountKey("call", adapter.accountId), {
              enabled: true,
              scope: adapter.scope,
              nextPollAt: 0,
            });
            await this.poll(op.signal, true);
            op.signal.throwIfAborted();
            await this.memory.runPending(10);
          } else {
            const result = this.store.transaction(() => {
              this.apply(action);
              this.store.putServiceState(key, { digest: hash, state: "done" });
              return { ...this.snapshot(), requestState: "done" };
            });
            // A (re-)enabled source reads now, not at the next 60s tick.
            if (action.type === "source" && action.enabled && this.started) this.pollSoon();
            return result;
          }
          this.store.putServiceState(key, { digest: hash, state: "done" });
          if (action.type === "message") this.extractMemorySoon();
          return { ...this.snapshot(), requestState: "done" };
        } catch (error) {
          // The client only gets a generic 409; keep the cause where the owner can find it.
          console.error(`assistant ${action.type} failed:`, error);
          if (this.store.serviceState(key, receiptSchema))
            this.store.putServiceState(key, { digest: hash, state: "interrupted" });
          if (error instanceof ContextRefused && error.coverage?.section === "mandatory")
            throw new MessageTooLong();
          throw new Error("Assistant request failed; reload for persisted state and recovery");
        } finally {
          op.finish();
        }
      },
      chatLane ? "chatQueue" : "queue",
    );
  }
  private validate(action: AssistantMutation) {
    if (
      ["message", "refresh", "importCall"].includes(action.type) &&
      !this.enabled("chat", "owner")
    )
      throw new Error("Analysis consent required");
    if (
      (action.type === "message" || action.type === "reconcile") &&
      action.conversationId !== this.conversationId
    )
      throw new Error("Unknown conversation");
    if (action.type === "message" && this.store.generationState(action.conversationId).actionKey)
      throw new Error("Conversation requires reconciliation");
    if (
      (action.type === "correct" || action.type === "forget") &&
      this.store.getMemory(action.memoryId)?.assistantId !== this.assistantId
    )
      throw new Error("Unknown memory");
    if (
      action.type === "item" &&
      (this.store.getItem(action.itemId)?.assistantId !== this.assistantId ||
        (action.action === "snooze" &&
          (!action.until || Date.parse(action.until) <= Date.parse(this.now()))))
    )
      throw new Error("Invalid item action");
    if (
      action.type === "source" &&
      action.enabled &&
      (action.disclosure !== "analysis-v1" ||
        (action.sourceKind !== "chat" &&
          !this.adapters.has(accountKey(action.sourceKind, action.accountId))) ||
        (action.sourceKind === "chat" && action.accountId !== "owner"))
    )
      throw new Error("Source unavailable or consent required");
    if (
      action.type === "source" &&
      !this.store
        .coverage()
        .some((c) => c.sourceKind === action.sourceKind && c.accountId === action.accountId)
    )
      throw new Error("Unknown source");
    if (action.type === "source" && action.enabled && action.sourceKind === "call")
      throw new Error("Reselect document to authorize import");
    if (action.type === "schedule" && action.schedule.assistantId !== this.assistantId)
      throw new Error("Unknown assistant");
  }
  /** Trusted host entry point; callers fence revision and receipt in the same transaction. */
  applyItemAction(action: Extract<AssistantMutation, { type: "item" }>) {
    if (this.closed) throw new Error("Assistant stopped");
    this.validate(action);
    const item = this.store.getItem(action.itemId)!;
    this.notifications.markItemRead(item.id);
    if (["completed", "dismissed", "failed"].includes(item.state)) return;
    if (action.action === "start" && item.state === "accepted") return; // already handed over
    // Triage: the card leaves the inbox for the owner's tasks; its state is unchanged.
    if (action.action === "task") {
      if (!item.triagedAt) this.store.putItem({ ...item, triagedAt: this.now() });
      return;
    }
    const schedule = this.store
      .schedules(this.assistantId)
      .find((s) => s.itemId === item.id && s.kind === "reminder");
    if (action.action === "dismiss") {
      // Clearing deletes the card for good: producers rewrite the same ids, so putItem skips it.
      if (schedule) this.scheduler.reminderAction(schedule.id, "cancel");
      this.store.clearItem(item.id);
    } else if (schedule && ["snooze", "done"].includes(action.action))
      this.scheduler.reminderAction(schedule.id, action.action as "snooze" | "done", action.until);
    else if (action.action !== "open" && action.action !== "review")
      this.store.putItem({
        ...item,
        state:
          action.action === "snooze"
            ? "snoozed"
            : action.action === "done"
              ? "completed"
              : "accepted", // 'start': handed to the Assistant chat ('Do it'), in progress
        dueAt: action.until ?? item.dueAt,
        acceptedAt: action.action === "start" ? this.now() : undefined,
      });
  }
  private apply(action: AssistantMutation) {
    switch (action.type) {
      case "markRead":
        this.notifications.markRead(new Set(action.ids));
        break;
      case "notification":
        this.notifications.act(action.notificationId, action.action, (itemId) => {
          if (
            action.action === "submitted" ||
            action.action === "inbox" ||
            action.action === "read" ||
            action.action === "unread"
          )
            return;
          // An offline snooze keeps its original instant; an expired click is a no-op.
          if (
            action.action === "snooze" &&
            action.until &&
            Date.parse(action.until) <= Date.parse(this.now())
          )
            return;
          const itemAction: AssistantMutation = {
            ...action,
            type: "item",
            itemId,
            action: action.action,
          };
          this.validate(itemAction);
          this.apply(itemAction);
        });
        break;
      case "correct":
        this.memory.correct(action.memoryId, action.value);
        break;
      case "forget":
        this.memory.forget(action.memoryId);
        break;
      case "reconcile":
        this.context.reconcileTurn(action.conversationId, action.turnId);
        break;
      case "schedule":
        this.scheduler.configure(action.schedule);
        break;
      case "quietHours":
        this.store.putServiceState(QUIET_HOURS_KEY, action.quietHours);
        break;
      case "item":
        this.applyItemAction(action);
        break;
      case "source": {
        const key = accountKey(action.sourceKind, action.accountId);
        if (action.enabled && this.disconnected.has(key) && action.sourceKind !== "chat") {
          const replacement = this.sourceFactory?.(this.store).find(
            (s) => accountKey(s.sourceKind, s.accountId) === key,
          );
          if (!replacement) throw new Error("Reselect source after disconnect");
          this.adapters.set(key, replacement);
          this.disconnected.delete(key);
        }
        const previous = this.store.serviceState(key, settingSchema);
        const scope = this.adapters.get(key)?.scope ?? this.conversationId;
        const blockedByChange =
          !!previous?.scope &&
          previous.scope !== scope &&
          this.store
            .sources()
            .some(
              (s) =>
                s.sourceKind === action.sourceKind && s.accountId === action.accountId && !!s.text,
            );
        if (action.enabled && blockedByChange)
          throw new Error(
            "Disconnect and purge old account evidence before authorizing a changed selection",
          );
        if (action.enabled)
          this.store.reenableSourceAccount(action.sourceKind, action.accountId, scope);
        this.store.putServiceState(key, {
          ...previous,
          scope: !action.enabled && !action.purge ? (previous?.scope ?? scope) : scope,
          enabled: action.enabled,
          nextPollAt: action.enabled ? 0 : (previous?.nextPollAt ?? 0),
        });
        if (!action.enabled && action.purge)
          this.memory.disconnect(action.sourceKind, action.accountId);
        for (const c of this.store
          .coverage()
          .filter((c) => c.sourceKind === action.sourceKind && c.accountId === action.accountId)) {
          this.store.putCoverage({
            ...c,
            status: action.enabled ? "partial" : "disabled",
            reason: action.enabled
              ? AWAITING_READ
              : blockedByChange && !action.purge
                ? SELECTION_CHANGED // keep the purge path visible to API/older clients
                : "Disconnected; analysis inactive",
            // Owner chat has no poll to replace "awaiting read": it is read in full locally.
            ...(action.enabled && action.sourceKind === "chat" ? CHAT_COVERAGE : {}),
          });
          if (!action.enabled && !action.purge) {
            this.store.invalidateContextHistory(this.assistantId);
            for (const memory of this.store.memories(this.assistantId))
              if (
                memory.sourceRefs.some(
                  (r) => r.sourceKind === action.sourceKind && r.accountId === action.accountId,
                )
              )
                this.store.invalidateMemoryEvidence(memory);
          }
        }
        break;
      }
    }
  }
}
