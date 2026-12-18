// Periodic loop wake-up cron for orchestrated chains (juancode-sj5t).
// Watches active chains whose orchestrator is running and idle, and wakes it through
// the ordinary session steering queue when:
//   (a) a chain_ask handoff from that session was closed with an answer whose delivery
//       is still not_sent (recovers missed daemon deliveries without double-delivering),
//   (b) one or more subscribed child sessions exited or settled idle without a delivered
//       notification, or
//   (c) the orchestrator has been idle past the loop heartbeat threshold while an unfinished
//       dispatch has a live target or a chain member is busy or waiting for input.
// Never interrupts a busy/waiting session or types over a human draft, and deduplicates
// wake-ups per state fingerprint so an unchanged idle chain is never nagged.

import type { PromptDelivery } from "./dispatch-status.ts";
import { join } from "node:path";
import { RoutingJournal } from "./routing-journal.ts";
import {
  chains,
  handoffs,
  markHandoffDelivered,
  sessionActivity,
  type Chain,
  type Handoff,
  type HandoffResult,
} from "./native-events.ts";
import { deliverSessionNotification, hasQueuedMessages } from "./notification-delivery.ts";
import { oracleDir, sessionsSnapshot } from "./oracle.ts";
import type {
  SessionNotification,
  SessionNotifications,
  SessionSubscription,
} from "./session-notifications.ts";
import type { LiveActivity } from "./telegram-format.ts";

export const DEFAULT_LOOP_WAKE_MS = 4 * 60_000;
export const LOOP_WAKE_CHECK_EVERY_MS = 60_000;

export function configuredLoopWakeMs(env: NodeJS.ProcessEnv = process.env): number {
  const raw = Number(env.JUANCODE_LOOP_WAKE_MS);
  return Number.isFinite(raw) && raw > 0 ? raw : DEFAULT_LOOP_WAKE_MS;
}

export interface LoopWakeupSession {
  id: string;
  title: string;
  status: string;
  updatedAt: number;
  archived?: boolean;
  dormant?: boolean;
  dispatchId?: string | null;
  promptDelivery?: PromptDelivery;
}

export interface LoopWakeupDeps {
  chains: () => Chain[] | null;
  handoffs: () => Handoff[] | null;
  sessions: () => Promise<LoopWakeupSession[]>;
  subscriptions: () => Promise<SessionSubscription[]>;
  inbox: (subscriber: string) => Promise<SessionNotification[]>;
  activity: (sessionId: string) => LiveActivity | undefined;
  deliver: (sessionId: string, text: string) => Promise<void>;
  markHandoffDelivered: (handoffId: string) => Promise<HandoffResult>;
  /** Durable reservation for answer recovery; unknown submissions never replay. */
  answerJournal?: RoutingJournal;
  retryNotifications?: () => Promise<void>;
  /** True when a human currently has an unsubmitted draft in the session's input box. */
  hasDraft?: (sessionId: string) => boolean | Promise<boolean>;
  /** True when the session already has pending items waiting in its daemon queue. */
  hasPendingQueue?: (sessionId: string) => boolean | Promise<boolean>;
  now: () => number;
}

interface MissedChild {
  sessionId: string;
  title: string;
  state: string;
  updatedAt: number;
  dispatchId?: string;
}

/** True for a session->human chain_ask handoff whose closure_reason is an answer for
 *  the asking session (mirrors `Handoff::answer_recipient` in juancoded-core). */
export function isAnswerableHumanHandoff(handoff: Handoff): boolean {
  if (handoff.source.kind !== "session" || handoff.target.kind !== "human") return false;
  const asker = handoff.source.sessionId;
  const nl = handoff.summary.indexOf("\n");
  if (nl < 0) return true;
  const header = handoff.summary.slice(0, nl);
  const prefix = `Result of session ${asker} (`;
  const isUpdate =
    header.startsWith(prefix) &&
    !header.slice(prefix.length).startsWith("waiting_input) for ") &&
    header.endsWith(", which is no longer running (exited or asleep), so no agent received it:");
  return !isUpdate;
}

export function formatHandoffAnswer(handoff: Handoff): string {
  return [
    `[Chain handoff answer ${handoff.id}]`,
    `Your chain_ask question (handoff ${handoff.id}) was answered by the human:`,
    (handoff.closureReason ?? "").trim(),
  ].join("\n");
}

function formatMissedChildrenWakeup(chain: Chain, missed: MissedChild[]): string {
  const lines = missed.map(
    (m) =>
      `- ${m.sessionId} (${m.state}${m.title ? `, "${m.title}"` : ""}${m.dispatchId ? `, dispatch ${m.dispatchId}` : ""})`,
  );
  return [
    `[Loop wake-up: child updates in chain ${chain.name ?? chain.slug}]`,
    "One or more subscribed child sessions settled or exited without a delivered notification:",
    ...lines,
    "Inspect their transcripts/screens (oracle_session_transcript / oracle_session_screen), check commits/tickets, and continue driving the loop.",
  ].join("\n");
}

function formatHeartbeatWakeup(
  chain: Chain,
  idleMinutes: number,
  openSubCount: number,
  activeChildren: Array<{ id: string; title: string; state: string }>,
): string {
  const childLines = activeChildren.map(
    (c) => `- ${c.id} (${c.state}${c.title ? `, "${c.title}"` : ""})`,
  );
  return [
    `[Loop wake-up: heartbeat for chain ${chain.name ?? chain.slug}]`,
    `You have been idle for ${idleMinutes} min while this loop still has ${openSubCount} open subscription${openSubCount === 1 ? "" : "s"} and ${activeChildren.length} active child session${activeChildren.length === 1 ? "" : "s"}.`,
    ...childLines,
    "Check child screens/transcripts, git commits, and beads tickets to ensure nothing is silently blocked, and keep driving the loop.",
  ].join("\n");
}

function parsePromptDelivery(raw: unknown): PromptDelivery | undefined {
  if (!raw || typeof raw !== "object") return undefined;
  const r = raw as Record<string, unknown>;
  if (typeof r.state !== "string") return undefined;
  return {
    state: r.state,
    ...(typeof r.verified === "boolean" ? { verified: r.verified } : {}),
    ...(typeof r.reason === "string" ? { reason: r.reason } : {}),
    at: typeof r.at === "number" ? r.at : 0,
  };
}

export function parseWakeupSessions(raw: unknown): LoopWakeupSession[] {
  const list = Array.isArray(raw) ? raw : ((raw as { sessions?: unknown[] })?.sessions ?? []);
  if (!Array.isArray(list)) return [];
  const out: LoopWakeupSession[] = [];
  for (const item of list) {
    if (!item || typeof item !== "object") continue;
    const r = item as Record<string, unknown>;
    if (typeof r.id !== "string" || !r.id) continue;
    const promptDelivery = parsePromptDelivery(r.promptDelivery);
    out.push({
      id: r.id,
      title: typeof r.title === "string" ? r.title.trim() : "",
      status: typeof r.status === "string" ? r.status : "unknown",
      updatedAt: typeof r.updatedAt === "number" ? r.updatedAt : 0,
      archived: r.archived === true,
      dormant: r.dormant === true,
      dispatchId: typeof r.dispatchId === "string" ? r.dispatchId : null,
      ...(promptDelivery ? { promptDelivery } : {}),
    });
  }
  return out;
}

function isRunningLive(s: LoopWakeupSession | undefined): s is LoopWakeupSession {
  return Boolean(s && s.status === "running" && !s.dormant && !s.archived);
}

export class LoopWakeupCron {
  // shortcut: in memory, so a sidecar restart starts a fresh idle clock; daemon-side
  // handoff delivery=sent and queue exact-text dedup prevent double delivery across restarts.
  private idleSince = new Map<string, number>();
  private lastActedAt = new Map<string, number>();
  private lastMissedFingerprint = new Map<string, string>();
  private lastHeartbeatFingerprint = new Map<string, string>();
  private lastWakeAt = new Map<string, number>();
  private deliveredHandoffs = new Set<string>();

  constructor(
    private deps: LoopWakeupDeps,
    private wakeIntervalMs = DEFAULT_LOOP_WAKE_MS,
  ) {}

  private observeActivity(sessionId: string, now: number): LiveActivity | undefined {
    const act = this.deps.activity(sessionId);
    if (act === "busy") {
      this.idleSince.delete(sessionId);
      this.lastActedAt.set(sessionId, now);
    } else if (act === "idle") {
      if (!this.idleSince.has(sessionId)) this.idleSince.set(sessionId, now);
    } else {
      this.idleSince.delete(sessionId);
    }
    return act;
  }

  private async canDeliverNow(sessionId: string): Promise<boolean> {
    if (this.deps.hasDraft && (await this.deps.hasDraft(sessionId))) return false;
    if (this.deps.hasPendingQueue && (await this.deps.hasPendingQueue(sessionId))) return false;
    return true;
  }

  private orchestratorsOf(chain: Chain, subs: SessionSubscription[]): string[] {
    const sessionMembers = chain.members.filter((m) => m.kind === "session");
    const explicit = sessionMembers.filter((m) => m.role === "orchestrator").map((m) => m.ref);
    if (explicit.length > 0) return explicit;
    return sessionMembers.filter((m) => subs.some((s) => s.subscriber === m.ref)).map((m) => m.ref);
  }

  private activeChainChildren(
    chain: Chain,
    activeChains: Chain[],
    orchId: string,
    sessionById: Map<string, LoopWakeupSession>,
    dispatchTargets: Set<string>,
  ): LoopWakeupSession[] {
    const seen = new Set<string>();
    const out: LoopWakeupSession[] = [];
    const consider = (id: string) => {
      if (id === orchId || seen.has(id)) return;
      seen.add(id);
      const s = sessionById.get(id);
      if (!isRunningLive(s)) return;
      // A finished CLI stays running for history. Only a live dispatch gives
      // an idle member work to report (e.g. a question or an intermediate turn).
      const activity = this.deps.activity(id);
      if (dispatchTargets.has(id) || activity === "busy" || activity === "waiting_input")
        out.push(s);
    };
    for (const m of chain.members) {
      if (m.kind === "session") consider(m.ref);
    }
    for (const nested of activeChains) {
      if (nested.parent !== chain.slug) continue;
      for (const m of nested.members) {
        if (m.kind === "session") consider(m.ref);
      }
    }
    return out;
  }

  async tick(): Promise<void> {
    const book = this.deps.chains();
    const activeChains = book?.filter((c) => c.state === "active") ?? [];
    if (!activeChains.length) {
      this.idleSince.clear();
      this.lastActedAt.clear();
      this.lastMissedFingerprint.clear();
      this.lastHeartbeatFingerprint.clear();
      this.lastWakeAt.clear();
      return;
    }

    const [sessionsList, subs] = await Promise.all([
      this.deps.sessions(),
      this.deps.subscriptions(),
    ]);
    const allHandoffs = this.deps.handoffs() ?? [];
    const now = this.deps.now();
    const sessionById = new Map(sessionsList.map((s) => [s.id, s]));
    const liveWatched = new Set<string>();
    const wokenThisTick = new Set<string>();

    for (const chain of activeChains) {
      const chainMemberIds = new Set(
        chain.members.filter((m) => m.kind === "session").map((m) => m.ref),
      );

      // (a) Undelivered closed chain_ask handoffs for any running, idle session in this chain.
      const pendingByAsker = new Map<string, Handoff[]>();
      for (const h of allHandoffs) {
        if (
          h.chainSlug !== chain.slug ||
          h.state !== "closed" ||
          !h.closureReason?.trim() ||
          (h.delivery !== undefined && h.delivery !== "not_sent") ||
          this.deliveredHandoffs.has(h.id) ||
          !isAnswerableHumanHandoff(h)
        ) {
          continue;
        }
        const asker = (h.source as { kind: "session"; sessionId: string }).sessionId;
        if (!chainMemberIds.has(asker)) continue;
        const list = pendingByAsker.get(asker) ?? [];
        list.push(h);
        pendingByAsker.set(asker, list);
      }

      for (const [asker, list] of pendingByAsker) {
        liveWatched.add(asker);
        const session = sessionById.get(asker);
        if (!isRunningLive(session)) {
          this.idleSince.delete(asker);
          continue;
        }
        if (this.observeActivity(asker, now) !== "idle") continue;
        if (!(await this.canDeliverNow(asker))) continue;
        for (const h of list) {
          try {
            const deliver = async () => {
              await this.deps.deliver(asker, formatHandoffAnswer(h));
              return true;
            };
            if (this.deps.answerJournal) {
              await this.deps.answerJournal.run(
                `handoff-answer:${h.id}`,
                {
                  sessionId: asker,
                  answer: h.closureReason,
                },
                deliver,
              );
            } else await deliver();
          } catch (e) {
            console.warn(`loop wakeup: failed to deliver handoff ${h.id} to ${asker}:`, e);
            break;
          }
          this.deliveredHandoffs.add(h.id);
          await this.deps.markHandoffDelivered(h.id).catch(() => {});
          wokenThisTick.add(asker);
          this.lastWakeAt.set(asker, now);
        }
      }

      // (b) & (c) Orchestrator checks for missed child settlements and loop heartbeats.
      for (const orchId of this.orchestratorsOf(chain, subs)) {
        liveWatched.add(orchId);
        const orch = sessionById.get(orchId);
        if (!isRunningLive(orch)) {
          this.idleSince.delete(orchId);
          continue;
        }
        if (this.observeActivity(orchId, now) !== "idle") continue;
        if (wokenThisTick.has(orchId)) continue;

        const orchSubs = subs.filter((s) => s.subscriber === orchId);
        let inbox = await this.deps.inbox(orchId);
        const undeliveredBefore = inbox.filter((n) => !n.delivered).length;
        if (undeliveredBefore > 0 && this.deps.retryNotifications) {
          if (await this.canDeliverNow(orchId)) {
            await this.deps.retryNotifications();
            inbox = await this.deps.inbox(orchId);
            const undeliveredAfter = inbox.filter((n) => !n.delivered).length;
            if (undeliveredAfter < undeliveredBefore) {
              wokenThisTick.add(orchId);
              this.lastWakeAt.set(orchId, now);
              continue;
            }
          } else {
            continue;
          }
        }

        const orchLastActed = Math.max(this.lastActedAt.get(orchId) ?? 0, orch.updatedAt ?? 0);
        const missed: MissedChild[] = [];
        const missedIds = new Set<string>();

        const heartbeatSubs: SessionSubscription[] = [];
        const dispatchTargets = new Set<string>();
        for (const sub of orchSubs) {
          const child =
            sub.targetType === "session"
              ? sessionById.get(sub.targetId)
              : sessionsList.find(
                  (s) =>
                    s.id === sub.sourceSessionId ||
                    (!sub.sourceSessionId && s.dispatchId === sub.targetId),
                );
          if (!child) continue;
          // Watches and queued dispatches still receive events. They do not by
          // themselves justify repeatedly waking an idle parent.
          if (isRunningLive(child) && sub.targetType === "dispatch") {
            dispatchTargets.add(child.id);
            heartbeatSubs.push(sub);
          }

          let childState: "exited" | "idle" | "waiting_input" | null = null;
          if (child.status === "exited" && !child.dormant) {
            childState = "exited";
          } else if (isRunningLive(child)) {
            if (child.promptDelivery?.state === "pending") continue;
            const childAct = this.deps.activity(child.id);
            if (childAct === "idle" || childAct === "waiting_input") childState = childAct;
          }
          if (!childState || !sub.states.includes(childState)) continue;

          const related = inbox.filter(
            (n) => n.subscriptionId === sub.id || n.sessionId === child.id,
          );
          const hasUndelivered = related.some((n) => !n.delivered);
          const latestDelivered = related
            .filter((n) => n.delivered && !n.unsubmitted && n.state === childState)
            .reduce((max, n) => Math.max(max, n.at), -1);

          const missedTransition = sub.lastState !== childState;
          const settledAfterOrchActed =
            child.updatedAt > 0 &&
            child.updatedAt >= orchLastActed &&
            latestDelivered < child.updatedAt;
          const noDeliveredForState =
            latestDelivered < 0 &&
            (missedTransition || childState === "exited" || child.updatedAt >= orchLastActed);

          if (hasUndelivered || settledAfterOrchActed || noDeliveredForState) {
            missedIds.add(child.id);
            missed.push({
              sessionId: child.id,
              title: child.title,
              state: childState,
              updatedAt: child.updatedAt,
              ...(child.dispatchId
                ? { dispatchId: child.dispatchId }
                : sub.targetType === "dispatch"
                  ? { dispatchId: sub.targetId }
                  : {}),
            });
          }
        }

        for (const n of inbox) {
          if (n.delivered || missedIds.has(n.sessionId)) continue;
          missedIds.add(n.sessionId);
          missed.push({
            sessionId: n.sessionId,
            title: sessionById.get(n.sessionId)?.title ?? "",
            state: n.state,
            updatedAt: n.at,
            ...(n.dispatchId ? { dispatchId: n.dispatchId } : {}),
          });
        }

        if (missed.length > 0) {
          const fingerprint = missed
            .map((m) => `${m.sessionId}:${m.state}:${m.updatedAt}`)
            .sort()
            .join(",");
          if (this.lastMissedFingerprint.get(orchId) !== fingerprint) {
            if (!(await this.canDeliverNow(orchId))) continue;
            try {
              await this.deps.deliver(orchId, formatMissedChildrenWakeup(chain, missed));
            } catch (e) {
              console.warn(`loop wakeup: failed to wake ${orchId} for missed children:`, e);
              continue;
            }
            this.lastMissedFingerprint.set(orchId, fingerprint);
            this.lastWakeAt.set(orchId, now);
            wokenThisTick.add(orchId);
            continue;
          }
        } else {
          this.lastMissedFingerprint.delete(orchId);
        }

        // (c) Keep heartbeat eligibility separate from missed-notification recovery.
        const activeChildren = this.activeChainChildren(
          chain,
          activeChains,
          orchId,
          sessionById,
          dispatchTargets,
        );
        if (heartbeatSubs.length === 0 && activeChildren.length === 0) {
          this.idleSince.delete(orchId);
          this.lastHeartbeatFingerprint.delete(orchId);
          continue;
        }
        // Idle clock restarts at the latest of: first idle sample, the orchestrator's last act
        // (a turn shorter than a tick is never sampled busy, but moves updatedAt), and the last
        // wake-up. That also keeps a full interval between wake-ups.
        const idleStart = Math.max(
          this.idleSince.get(orchId) ?? now,
          orchLastActed,
          this.lastWakeAt.get(orchId) ?? 0,
        );
        const idleFor = now - idleStart;
        if (idleFor < this.wakeIntervalMs) continue;

        const subSig = heartbeatSubs
          .map((s) => `${s.id}:${s.sourceSessionId ?? s.targetId}:${s.lastState ?? "none"}`)
          .sort()
          .join(",");
        const childSig = activeChildren
          .map((c) => `${c.id}:${this.deps.activity(c.id) ?? "unknown"}`)
          .sort()
          .join(",");
        const hbFingerprint = `hb|${chain.slug}|${orchLastActed}|${subSig}|${childSig}`;
        if (this.lastHeartbeatFingerprint.get(orchId) === hbFingerprint) continue;
        if (!(await this.canDeliverNow(orchId))) continue;

        const idleMinutes = Math.max(1, Math.round(idleFor / 60_000));
        try {
          await this.deps.deliver(
            orchId,
            formatHeartbeatWakeup(
              chain,
              idleMinutes,
              // Every open subscription, session watches included: heartbeatSubs only gates waking.
              orchSubs.length,
              activeChildren.map((c) => ({
                id: c.id,
                title: c.title,
                state: this.deps.activity(c.id) ?? "running",
              })),
            ),
          );
        } catch (e) {
          console.warn(`loop wakeup: failed to send heartbeat to ${orchId}:`, e);
          continue;
        }
        this.lastHeartbeatFingerprint.set(orchId, hbFingerprint);
        this.lastWakeAt.set(orchId, now);
      }
    }

    for (const id of this.idleSince.keys()) if (!liveWatched.has(id)) this.idleSince.delete(id);
    for (const id of this.lastActedAt.keys()) if (!liveWatched.has(id)) this.lastActedAt.delete(id);
    for (const id of this.lastMissedFingerprint.keys()) {
      if (!liveWatched.has(id)) this.lastMissedFingerprint.delete(id);
    }
    for (const id of this.lastHeartbeatFingerprint.keys()) {
      if (!liveWatched.has(id)) this.lastHeartbeatFingerprint.delete(id);
    }
    for (const id of this.lastWakeAt.keys()) if (!liveWatched.has(id)) this.lastWakeAt.delete(id);
  }
}

/** Starts the periodic loop wake-up check timer; it never keeps the process alive. */
export function startLoopWakeupCron(
  notifications: SessionNotifications,
  wakeIntervalMs = configuredLoopWakeMs(),
): () => void {
  const cron = new LoopWakeupCron(
    {
      chains,
      handoffs,
      sessions: async () => parseWakeupSessions(await sessionsSnapshot()),
      subscriptions: () => notifications.list(),
      inbox: (subscriber) => notifications.inbox(subscriber),
      activity: sessionActivity,
      deliver: deliverSessionNotification,
      markHandoffDelivered,
      answerJournal: new RoutingJournal(join(oracleDir(), "handoff-answer-delivery")),
      retryNotifications: () => notifications.retry(),
      hasPendingQueue: hasQueuedMessages,
      now: Date.now,
    },
    wakeIntervalMs,
  );
  let running = false;
  const timer = setInterval(() => {
    if (running) return;
    running = true;
    cron
      .tick()
      .catch((e: unknown) => console.warn("loop wakeup cron:", e))
      .finally(() => {
        running = false;
      });
  }, LOOP_WAKE_CHECK_EVERY_MS);
  timer.unref();
  return () => clearInterval(timer);
}
