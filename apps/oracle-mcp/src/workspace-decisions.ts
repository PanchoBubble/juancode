import { createHash } from "node:crypto";
import { resolve } from "node:path";
import {
  chains,
  handoffs,
  type Handoff,
  createHandoff,
  closeHandoff,
  markHandoffDelivered,
  type Chain,
  type HandoffInput,
  type HandoffResult,
} from "./native-events.ts";
import { deliverSessionNotification } from "./notification-delivery.ts";
import { sessionsSnapshot } from "./oracle.ts";
import type { RoutingJournal } from "./routing-journal.ts";
import { parseSessionList, type SessionSummary } from "./telegram-format.ts";
import { notifyOracleText } from "./telegram.ts";
import { sessionTicket, workspaceJournal } from "./workspace-routing.ts";

export interface DecisionRequest {
  requestId?: string;
  sessionId: string;
  text: string;
  /** Only the receiving orchestrator may escalate this unresolved question. */
  escalationOf?: string;
  details?: DecisionDetails;
}
export interface DecisionDetails {
  question: string;
  options: string[];
  recommended: string;
  blocked: string;
}
export interface WorkspaceDecision {
  id: string;
  project: string;
  chainSlug: string;
  source: string;
  target: string | "human";
  text: string;
  ticket?: string;
  details?: DecisionDetails;
  escalationOf?: string;
}
export interface DecisionDeps {
  sessions: () => Promise<SessionSummary[]>;
  chains: () => Chain[] | null;
  handoffs: () => Handoff[] | null;
  create: (handoff: HandoffInput) => Promise<HandoffResult>;
  close: (id: string, answer: string) => Promise<HandoffResult>;
  deliver: (session: string, text: string) => Promise<void>;
  /** Mark a human answer this sidecar delivered itself, so recovery never resends it. */
  delivered: (id: string) => Promise<unknown>;
  notify: (session: string, text: string, id: string) => Promise<unknown>;
}

/** Who holds `id`'s work now: follow context handoffs (`successorOf`) to the newest
 *  successor. A session never handed off (and "human") is its own heir. */
export function heir(id: string, sessions: readonly SessionSummary[] = []): string {
  const seen = new Set([id]);
  for (let at = id; ; ) {
    const next = sessions
      .filter((s) => s.successorOf === at)
      .sort((a, b) => (b.createdAt ?? 0) - (a.createdAt ?? 0))[0];
    if (!next || seen.has(next.id)) return at;
    seen.add((at = next.id));
  }
}

/** Find the nearest orchestrator, checking parent cycles and ambiguous ownership.
 * A child never falls through to the human merely because its owner is offline. */
export function decisionOwner(
  source: string,
  book: Chain[],
  sessions?: readonly SessionSummary[],
): { chain: Chain; owner?: string } {
  // A predecessor keeps its chain seat and role beside its successor, so every
  // member is read as its heir: one handoff chain is one owner, not two.
  const now = heir(source, sessions);
  const holds = (c: Chain, id: string) =>
    c.members.some((m) => m.kind === "session" && m.ref === id);
  const chain = book.find((c) => holds(c, source)) ?? book.find((c) => holds(c, now));
  if (!chain) throw new Error("This session is not in a chain");
  const visited = new Set<string>();
  let at: Chain | undefined = chain;
  while (at) {
    if (visited.has(at.slug)) throw new Error("Cycle in orchestrator ancestry");
    visited.add(at.slug);
    const owners = [
      ...new Set(
        at.members
          .filter((m) => m.kind === "session" && m.role === "orchestrator")
          .map((m) => heir(m.ref, sessions)),
      ),
    ];
    if (owners.length > 1) throw new Error("Ambiguous orchestrator ownership");
    if (owners[0] && owners[0] !== now) return { chain, owner: owners[0] };
    if (!at.parent) break;
    const parent: Chain | undefined = book.find((c) => c.slug === at!.parent);
    if (!parent) throw new Error("Orchestrator parent chain is unavailable");
    at = parent;
  }
  // Fallback for legacy / unroled orchestrator chains: if the source was dispatched by
  // another session in its chain (or an ancestor chain), that dispatcher owns its decisions.
  if (sessions) {
    const parentId = (
      sessions.find((s) => s.id === source) ?? sessions.find((s) => s.id === now)
    )?.parentSessionId;
    const boss = parentId && heir(parentId, sessions);
    if (parentId && boss && boss !== now) {
      let cur: Chain | undefined = chain;
      const seen = new Set<string>();
      while (cur && !seen.has(cur.slug)) {
        seen.add(cur.slug);
        if (holds(cur, parentId) || holds(cur, boss)) {
          return { chain, owner: boss };
        }
        cur = cur.parent ? book.find((c) => c.slug === cur!.parent) : undefined;
      }
    }
  }
  return { chain };
}

function checked(result: HandoffResult): boolean {
  if (!result.ok) throw new Error(`Decision write unconfirmed: ${result.error ?? "unknown"}`);
  return true;
}

export class WorkspaceDecisions {
  constructor(
    private journal: RoutingJournal,
    private deps: DecisionDeps,
  ) {}

  get(id: string): WorkspaceDecision {
    const record = this.journal.read(`decision:${id}`);
    if (record?.state !== "done")
      throw new Error("Decision is unavailable or submission is uncertain");
    return record.value as WorkspaceDecision;
  }

  /** Prose is a fallback, never a second decision or an implicit human escalation. */
  async routeProse(
    input: Omit<DecisionRequest, "requestId" | "escalationOf"> & {
      since: number;
      restored: boolean;
    },
  ): Promise<void> {
    const book = this.deps.chains();
    const history = this.deps.handoffs();
    if (!book || !history) throw new Error("Question routing snapshot unavailable");
    const sessions = await this.deps.sessions();
    const { owner } = decisionOwner(input.sessionId, book, sessions);
    if (!owner) throw new Error("Prose routing requires an orchestrator");
    const covered = history.some(
      (h) =>
        h.source.kind === "session" &&
        h.source.sessionId === input.sessionId &&
        (h.summary.startsWith("❓ ") || this.journal.read(`decision:${h.id}`)) &&
        (h.state !== "closed" ||
          (input.since > 0 && h.createdAt >= input.since) ||
          ((input.restored || input.since === 0) && input.text.includes(h.summary))),
    );
    if (!covered) {
      // Bind retries across app windows/relaunches to daemon history, not a UI clock.
      const previous = history.findLast(
        (h) =>
          h.source.kind === "session" &&
          h.source.sessionId === input.sessionId &&
          h.state === "closed",
      )?.id;
      await this.ask({
        ...input,
        requestId: `prose:${JSON.stringify([previous ?? null, input.text])}`,
      });
    }
  }

  async ask(input: DecisionRequest): Promise<WorkspaceDecision> {
    if (!input.sessionId?.trim() || !input.text?.trim())
      throw new Error("Decision source and text are required");
    const book = this.deps.chains();
    if (!book) throw new Error("Chain snapshot unavailable");
    const sessions = await this.deps.sessions();
    const source = sessions.find((s) => s.id === input.sessionId);
    if (!source) throw new Error("Decision source session is unknown");
    const { chain, owner } = decisionOwner(source.id, book, sessions);
    const project = resolve(source.cwd);
    let text = input.text;
    if (input.escalationOf) {
      const original = this.get(input.escalationOf);
      // Chain ownership decides, not cwd: the child may work in another checkout.
      if (heir(original.target, sessions) !== source.id) {
        throw new Error("Only the receiving orchestrator may escalate this decision");
      }
      if (this.journal.read(`answer:${original.id}`))
        throw new Error("Decision already answered or answer is uncertain");
      // A successor re-escalating what its predecessor already asked joins that question.
      const prior = this.journal.read(`decision-escalation:${original.id}`);
      if (prior?.state === "done") {
        const asked = this.get(String(prior.value));
        if (asked.source !== source.id) return asked;
      }
      text = `Unresolved decision from ${original.source} (decision ${original.id}):\n${original.text}\n\nOrchestrator context:\n${text}`;
    }
    // A chain may span repos (an orchestrator dispatching into another checkout), so
    // chain ownership, not the orchestrator's cwd, decides who receives the decision.
    if (owner && !sessions.some((s) => s.id === owner))
      throw new Error("Orchestrator is unavailable");
    const id = createHash("sha256")
      .update(
        JSON.stringify([
          project,
          source.id,
          input.escalationOf ?? input.requestId ?? input.text,
          input.escalationOf ?? null,
        ]),
      )
      .digest("hex");
    const decision = {
      id,
      project,
      chainSlug: chain.slug,
      source: source.id,
      target: owner ?? "human",
      text,
      ticket: sessionTicket(source.id, book),
      details: input.details,
      ...(input.escalationOf ? { escalationOf: input.escalationOf } : {}),
    };
    const saved = await this.journal.run(`decision:${id}`, decision, async () => {
      checked(
        await this.deps.create({
          id,
          chainSlug: chain.slug,
          source: { kind: "session", sessionId: source.id },
          target: owner ? { kind: "session", sessionId: owner } : { kind: "human" },
          summary: text,
          beadsIssue: decision.ticket,
        }),
      );
      return decision;
    });
    if (input.escalationOf) {
      await this.journal.run(`decision-escalation:${input.escalationOf}`, { id }, async () => id);
    }
    await this.journal.run(`decision-notify:${id}`, saved, async () => {
      if (owner)
        await this.deps.deliver(
          owner,
          `[Workspace decision ${id}]\nFrom ${source.id} (project ${project})\n${text}\nResolve with workspace_decision_reply (project "${project}"), or escalate with chain_ask(escalationOf: "${id}") and explain why human input is needed.`,
        );
      else await this.deps.notify(source.id, text, id);
      return true;
    });
    return saved;
  }

  /** Inbox API. Human replies use the daemon's durable answer queue. An
   * orchestrator reply is queued to the original child, once. Any lost queue ack
   * holds the receipt and is never automatically replayed. */
  async reply(input: {
    id: string;
    project: string;
    actor: string;
    answer: string;
  }): Promise<void> {
    const decision = this.get(input.id);
    const mismatch = "Reply project, owner or answer does not match the decision";
    if (resolve(input.project) !== decision.project || !input.answer.trim())
      throw new Error(mismatch);
    const book = this.deps.chains();
    if (!book) throw new Error("Chain snapshot unavailable");
    const sessions = await this.deps.sessions();
    const target = heir(decision.target, sessions);
    if (input.actor !== target) throw new Error(mismatch);
    const current = decisionOwner(decision.source, book, sessions);
    if (current.chain.slug !== decision.chainSlug || (current.owner ?? "human") !== target) {
      throw new Error("Decision ownership changed; reply was not delivered");
    }
    const asker = heir(decision.source, sessions);
    const rows = sessions.filter((s) => s.id === asker || s.id === decision.source);
    if (
      !rows.some((s) => s.id === asker) ||
      !rows.some((s) => resolve(s.cwd) === decision.project)
    )
      throw new Error("Asking session is unavailable or belongs to another project");
    if (input.actor !== "human" && !sessions.some((s) => s.id === input.actor))
      throw new Error("Replying orchestrator is unavailable");
    // The daemon queues a human answer to the original asker only while it runs; once
    // it has handed off and stopped, the successor has to get it from here.
    const relay =
      decision.target === "human" &&
      asker !== decision.source &&
      !rows.some((s) => s.id === decision.source && s.status === "running" && !s.dormant);
    await this.journal.run(`answer:${input.id}`, input, async () => {
      checked(await this.deps.close(decision.id, input.answer));
      let resolved = decision.id;
      for (;;) {
        const escalation = this.journal.read(`decision-escalation:${resolved}`);
        if (escalation?.state !== "done") break;
        resolved = String(escalation.value);
        const closed = await this.deps.close(resolved, `Answered by orchestrator: ${input.answer}`);
        // A human may already have answered the escalation; its answer is immutable.
        if (closed.error !== "handoff-closed") checked(closed);
      }
      if (decision.target !== "human" || relay)
        await this.deps.deliver(
          asker,
          `[Workspace decision answer ${decision.id}]\n${input.answer}`,
        );
      if (relay) await this.deps.delivered(decision.id);
      return true;
    });
  }
}

export const workspaceDecisions = () =>
  new WorkspaceDecisions(workspaceJournal(), {
    sessions: async () => parseSessionList(await sessionsSnapshot()),
    chains,
    handoffs,
    create: createHandoff,
    close: closeHandoff,
    deliver: deliverSessionNotification,
    delivered: markHandoffDelivered,
    notify: (session, text, id) =>
      notifyOracleText(session, text, undefined, undefined, undefined, undefined, undefined, id),
  });
