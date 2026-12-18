import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { RoutingJournal } from "./routing-journal.ts";
import { describe, expect, it, vi } from "vitest";
import type { Chain, Handoff } from "./native-events.ts";
import type { SessionNotification, SessionSubscription } from "./session-notifications.ts";
import type { LiveActivity } from "./telegram-format.ts";
import {
  configuredLoopWakeMs,
  DEFAULT_LOOP_WAKE_MS,
  isAnswerableHumanHandoff,
  LoopWakeupCron,
  type LoopWakeupDeps,
  type LoopWakeupSession,
} from "./loop-wakeup.ts";

const MIN = 60_000;

const session = (id: string, over: Partial<LoopWakeupSession> = {}): LoopWakeupSession => ({
  id,
  title: id,
  status: "running",
  updatedAt: 1_000,
  archived: false,
  dormant: false,
  dispatchId: null,
  ...over,
});

const chain = (
  slug: string,
  members: Array<{ ref: string; role?: string }>,
  over: Partial<Chain> = {},
): Chain => ({
  slug,
  name: slug,
  state: "active",
  createdAt: 1,
  closedAt: null,
  members: members.map((m) => ({ kind: "session", ref: m.ref, addedAt: 1, role: m.role })),
  ...over,
});

const sub = (over: Partial<SessionSubscription> = {}): SessionSubscription => ({
  id: "sub-1",
  subscriber: "orch",
  targetType: "dispatch",
  targetId: "d-1",
  sourceSessionId: "child-1",
  states: ["idle", "waiting_input", "exited", "failed"],
  mode: "done",
  responseIncludes: null,
  lastState: "busy",
  ...over,
});

const askHandoff = (over: Partial<Handoff> = {}): Handoff => ({
  id: "h-1",
  chainSlug: "loop-1",
  source: { kind: "session", sessionId: "orch" },
  target: { kind: "human" },
  summary: "❓ Ship now?\n1. Ship\n2. Wait",
  createdAt: 1_000,
  updatedAt: 2_000,
  state: "closed",
  closureReason: "Option 1: ship it",
  delivery: "not_sent",
  ...over,
});

interface HarnessState {
  now: number;
  chains: Chain[];
  handoffs: Handoff[];
  sessions: LoopWakeupSession[];
  subscriptions: SessionSubscription[];
  inbox: Map<string, SessionNotification[]>;
  activities: Map<string, LiveActivity>;
  drafts: Set<string>;
  pendingQueues: Set<string>;
}

function makeHarness(
  initial: Partial<HarnessState> = {},
  wakeIntervalMs = 4 * MIN,
  overrides: Partial<LoopWakeupDeps> = {},
) {
  const state: HarnessState = {
    now: 10_000,
    chains: [
      chain("loop-1", [
        { ref: "orch", role: "orchestrator" },
        { ref: "child-1", role: "implementer" },
      ]),
    ],
    handoffs: [],
    sessions: [session("orch"), session("child-1", { dispatchId: "d-1", updatedAt: 5_000 })],
    subscriptions: [],
    inbox: new Map(),
    activities: new Map([
      ["orch", "idle"],
      ["child-1", "busy"],
    ]),
    drafts: new Set(),
    pendingQueues: new Set(),
    ...initial,
  };

  const deliver = vi.fn(async (_sessionId: string, _text: string) => {});
  const markHandoffDelivered = vi.fn(async (id: string) => ({
    ok: true,
    op: "markDelivered",
    id,
  }));

  const cron = new LoopWakeupCron(
    {
      chains: () => state.chains,
      handoffs: () => state.handoffs,
      sessions: async () => state.sessions,
      subscriptions: async () => state.subscriptions,
      inbox: async (subscriber) => state.inbox.get(subscriber) ?? [],
      activity: (id) => state.activities.get(id),
      deliver,
      markHandoffDelivered,
      hasDraft: (id) => state.drafts.has(id),
      hasPendingQueue: (id) => state.pendingQueues.has(id),
      now: () => state.now,
      ...overrides,
    },
    wakeIntervalMs,
  );

  return { state, cron, deliver, markHandoffDelivered };
}

describe("LoopWakeupCron", () => {
  it("never recovers a daemon delivery whose submission is uncertain", async () => {
    const h = makeHarness({ handoffs: [{ ...askHandoff(), delivery: "submitting" }] });
    await h.cron.tick();
    expect(h.deliver).not.toHaveBeenCalled();
    expect(h.markHandoffDelivered).not.toHaveBeenCalled();
  });

  it("holds a lost queue ack across sidecar restart instead of replaying an answer", async () => {
    const dir = mkdtempSync(join(tmpdir(), "handoff-recovery-test-"));
    try {
      const deliver = vi.fn(async () => {
        throw new Error("accepted but ack lost");
      });
      const first = makeHarness({ handoffs: [askHandoff()] }, 4 * MIN, {
        deliver,
        answerJournal: new RoutingJournal(dir),
      });
      const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
      try {
        await first.cron.tick();
        const second = makeHarness({ handoffs: [askHandoff()] }, 4 * MIN, {
          deliver,
          answerJournal: new RoutingJournal(dir),
        });
        await second.cron.tick();
        expect(deliver).toHaveBeenCalledTimes(1);
        expect(second.markHandoffDelivered).not.toHaveBeenCalled();
      } finally {
        warn.mockRestore();
      }
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  it("redelivers closed undelivered chain_ask handoffs once and marks them sent", async () => {
    const h = makeHarness({ handoffs: [askHandoff()] });

    await h.cron.tick();
    expect(h.deliver).toHaveBeenCalledTimes(1);
    const [target, text] = h.deliver.mock.calls[0]!;
    expect(target).toBe("orch");
    expect(text).toContain("h-1");
    expect(text).toContain("Option 1: ship it");
    expect(h.markHandoffDelivered).toHaveBeenCalledWith("h-1");

    // Even if the daemon handoff mirror still shows delivery=not_sent on the next tick,
    // idempotency prevents double delivery.
    h.state.now += MIN;
    await h.cron.tick();
    expect(h.deliver).toHaveBeenCalledTimes(1);
  });

  it("retries closed handoff delivery on the next tick after a transient deliver error", async () => {
    let failOnce = true;
    const h = makeHarness({ handoffs: [askHandoff()] }, 4 * MIN, {
      deliver: vi.fn(async () => {
        if (failOnce) {
          failOnce = false;
          throw new Error("socket down");
        }
      }),
    });
    const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
    try {
      await h.cron.tick();
      expect(h.markHandoffDelivered).not.toHaveBeenCalled();

      h.state.now += MIN;
      await h.cron.tick();
      expect(h.markHandoffDelivered).toHaveBeenCalledWith("h-1");
    } finally {
      warn.mockRestore();
    }
  });

  it("skips already-sent handoffs and escalated session-update handoffs", async () => {
    const sent = askHandoff({ id: "h-sent", delivery: "sent" });
    const escalated = askHandoff({
      id: "h-update",
      summary:
        "Result of session orch (idle) for parent, which is no longer running (exited or asleep), so no agent received it:\nRESULT\nstatus: done",
    });
    expect(isAnswerableHumanHandoff(escalated)).toBe(false);
    const h = makeHarness({ handoffs: [sent, escalated] });

    await h.cron.tick();
    expect(h.deliver).not.toHaveBeenCalled();
    expect(h.markHandoffDelivered).not.toHaveBeenCalled();
  });

  it("wakes an idle orchestrator when a subscribed child settled idle or exited without a delivered notification", async () => {
    const h = makeHarness({
      subscriptions: [sub({ lastState: "busy" })],
      activities: new Map([
        ["orch", "idle"],
        ["child-1", "idle"],
      ]),
    });

    await h.cron.tick();
    expect(h.deliver).toHaveBeenCalledTimes(1);
    const [target, text] = h.deliver.mock.calls[0]!;
    expect(target).toBe("orch");
    expect(text).toContain("child-1");
    expect(text).toContain("idle");

    // Repeated tick with no state change is deduplicated.
    h.state.now += MIN;
    await h.cron.tick();
    expect(h.deliver).toHaveBeenCalledTimes(1);

    // Child exiting changes the fingerprint and wakes once more.
    h.state.sessions[1] = session("child-1", {
      status: "exited",
      dispatchId: "d-1",
      updatedAt: 90_000,
    });
    h.state.now += MIN;
    await h.cron.tick();
    expect(h.deliver).toHaveBeenCalledTimes(2);
    expect(h.deliver.mock.calls[1]![1]).toContain("exited");
  });

  it("does not fire a missed-child wake-up when a delivered notification already covered the settle or prompt is still pending", async () => {
    const covered = makeHarness({
      subscriptions: [sub({ lastState: "idle" })],
      activities: new Map([
        ["orch", "idle"],
        ["child-1", "idle"],
      ]),
      inbox: new Map([
        [
          "orch",
          [
            {
              id: "n-1",
              subscriptionId: "sub-1",
              subscriber: "orch",
              sessionId: "child-1",
              state: "idle",
              at: 6_000,
              output: "done",
              delivered: true,
            },
          ],
        ],
      ]),
    });
    await covered.cron.tick();
    expect(covered.deliver).not.toHaveBeenCalled();

    const booting = makeHarness({
      subscriptions: [sub({ lastState: null })],
      sessions: [
        session("orch"),
        session("child-1", {
          dispatchId: "d-1",
          promptDelivery: { state: "pending", at: 9_000 },
        }),
      ],
      activities: new Map([
        ["orch", "idle"],
        ["child-1", "idle"],
      ]),
    });
    await booting.cron.tick();
    expect(booting.deliver).not.toHaveBeenCalled();
  });

  it("never interrupts a busy, waiting_input, drafting, or already-queued orchestrator", async () => {
    const h = makeHarness({
      handoffs: [askHandoff()],
      subscriptions: [sub({ lastState: "busy" })],
      activities: new Map([
        ["orch", "busy"],
        ["child-1", "idle"],
      ]),
    });

    // Busy: skip
    await h.cron.tick();
    expect(h.deliver).not.toHaveBeenCalled();

    // Waiting input: skip
    h.state.activities.set("orch", "waiting_input");
    h.state.now += MIN;
    await h.cron.tick();
    expect(h.deliver).not.toHaveBeenCalled();

    // Idle, but human is drafting: skip
    h.state.activities.set("orch", "idle");
    h.state.drafts.add("orch");
    h.state.now += MIN;
    await h.cron.tick();
    expect(h.deliver).not.toHaveBeenCalled();

    // Draft cleared, but queue already has a pending message: skip
    h.state.drafts.delete("orch");
    h.state.pendingQueues.add("orch");
    h.state.now += MIN;
    await h.cron.tick();
    expect(h.deliver).not.toHaveBeenCalled();

    // Queue drained: now delivers the closed handoff answer
    h.state.pendingQueues.delete("orch");
    h.state.now += MIN;
    await h.cron.tick();
    expect(h.deliver).toHaveBeenCalledTimes(1);
    expect(h.deliver.mock.calls[0]![1]).toContain("h-1");
  });

  it("stops after dispatch retirement even if idle terminals and a session watch stay open", async () => {
    const h = makeHarness({ subscriptions: [sub()] });
    await h.cron.tick();
    h.state.now += 4 * MIN;
    await h.cron.tick();
    expect(h.deliver).toHaveBeenCalledTimes(1);

    h.state.activities.set("child-1", "idle");
    h.state.subscriptions = [
      sub({ targetType: "session", targetId: "child-1", lastState: "idle" }),
    ];
    h.state.sessions[0]!.updatedAt = h.state.now;
    h.state.now += 5 * MIN;
    await h.cron.tick();
    expect(h.deliver).toHaveBeenCalledTimes(1);
    h.state.subscriptions = [];
    h.state.now += 5 * MIN;
    await h.cron.tick();
    expect(h.deliver).toHaveBeenCalledTimes(1);
  });

  it("does not heartbeat for missing or exited targets, but still recovers a missed exit", async () => {
    const h = makeHarness({
      sessions: [session("orch"), session("child-1", { status: "exited" })],
      subscriptions: [sub(), sub({ id: "lost", targetId: "gone", sourceSessionId: null })],
    });
    await h.cron.tick();
    expect(h.deliver.mock.calls[0]?.[1]).toContain("child updates");
    h.state.now += 5 * MIN;
    await h.cron.tick();
    expect(h.deliver).toHaveBeenCalledTimes(1);
  });

  it("keeps unfinished idle dispatches and busy nested work visible without listing idle peers", async () => {
    const h = makeHarness({ subscriptions: [sub({ lastState: "idle" })] });
    h.state.activities.set("child-1", "idle");
    h.state.sessions[0]!.updatedAt = h.state.now;
    h.state.chains.push(
      chain("nested", [{ ref: "peer" }, { ref: "worker" }], { parent: "loop-1" }),
    );
    h.state.sessions.push(session("peer"), session("worker"));
    h.state.activities.set("peer", "idle");
    h.state.activities.set("worker", "busy");
    await h.cron.tick();
    h.state.now += 5 * MIN;
    await h.cron.tick();
    const message = h.deliver.mock.calls[0]?.[1];
    expect(message).toContain("child-1");
    expect(message).toContain("worker");
    expect(message).not.toContain("peer");
  });

  it("sends one heartbeat after the wake interval while children remain active, deduplicates unchanged state, and stops when no active children remain", async () => {
    const h = makeHarness({
      subscriptions: [sub({ lastState: "busy" })],
      activities: new Map([
        ["orch", "idle"],
        ["child-1", "busy"],
      ]),
    });

    // Idle < 4 min: stays quiet
    await h.cron.tick();
    h.state.now += 3 * MIN;
    await h.cron.tick();
    expect(h.deliver).not.toHaveBeenCalled();

    // Reaches 4 min: one heartbeat fires
    h.state.now += MIN;
    await h.cron.tick();
    expect(h.deliver).toHaveBeenCalledTimes(1);
    expect(h.deliver.mock.calls[0]![1]).toContain("heartbeat");

    // Further ticks with unchanged state: no nagging
    h.state.now += 4 * MIN;
    await h.cron.tick();
    h.state.now += 10 * MIN;
    await h.cron.tick();
    expect(h.deliver).toHaveBeenCalledTimes(1);

    // Orchestrator takes a turn (busy -> idle), then idles another 4 min: one fresh heartbeat
    h.state.activities.set("orch", "busy");
    h.state.now += MIN;
    await h.cron.tick();
    h.state.activities.set("orch", "idle");
    h.state.now += MIN;
    await h.cron.tick();
    h.state.now += 4 * MIN;
    await h.cron.tick();
    expect(h.deliver).toHaveBeenCalledTimes(2);

    // All children exit and subscriptions close: no further nagging even after a new cycle
    h.state.subscriptions = [];
    h.state.sessions[1] = session("child-1", { status: "exited", dispatchId: "d-1" });
    h.state.activities.set("orch", "busy");
    h.state.now += MIN;
    await h.cron.tick();
    h.state.activities.set("orch", "idle");
    h.state.now += MIN;
    await h.cron.tick();
    h.state.now += 10 * MIN;
    await h.cron.tick();
    expect(h.deliver).toHaveBeenCalledTimes(2);
  });

  it("counts a session subscription as open in the heartbeat text", async () => {
    const h = makeHarness({
      subscriptions: [sub({ targetType: "session", targetId: "child-1", lastState: "busy" })],
    });
    await h.cron.tick();
    h.state.now += 4 * MIN;
    await h.cron.tick();
    expect(h.deliver).toHaveBeenCalledTimes(1);
    expect(h.deliver.mock.calls[0]![1]).toContain("1 open subscription and 1 active child");
  });

  it("restarts the heartbeat idle clock on a turn that moves updatedAt between ticks (never sampled busy)", async () => {
    const h = makeHarness({
      subscriptions: [sub({ lastState: "busy" })],
      sessions: [session("orch", { updatedAt: 0 }), session("child-1", { dispatchId: "d-1" })],
    });
    await h.cron.tick();
    h.state.now += 4 * MIN;
    await h.cron.tick();
    expect(h.deliver).toHaveBeenCalledTimes(1);

    // Brief turn between ticks: orch is idle at both samples, only updatedAt moved.
    h.state.now += 2 * MIN;
    h.state.sessions[0] = session("orch", { updatedAt: h.state.now });
    const actedAt = h.state.now;
    await h.cron.tick();
    h.state.now += 3 * MIN;
    await h.cron.tick();
    expect(h.deliver).toHaveBeenCalledTimes(1);

    h.state.now = actedAt + 4 * MIN;
    await h.cron.tick();
    expect(h.deliver).toHaveBeenCalledTimes(2);
    expect(h.deliver.mock.calls[1]![1]).toContain("idle for 4 min");
  });

  it("reads JUANCODE_LOOP_WAKE_MS with a sensible default", () => {
    expect(configuredLoopWakeMs({})).toBe(DEFAULT_LOOP_WAKE_MS);
    expect(configuredLoopWakeMs({ JUANCODE_LOOP_WAKE_MS: "180000" })).toBe(180_000);
    expect(configuredLoopWakeMs({ JUANCODE_LOOP_WAKE_MS: "0" })).toBe(DEFAULT_LOOP_WAKE_MS);
    expect(configuredLoopWakeMs({ JUANCODE_LOOP_WAKE_MS: "nope" })).toBe(DEFAULT_LOOP_WAKE_MS);
  });
});
