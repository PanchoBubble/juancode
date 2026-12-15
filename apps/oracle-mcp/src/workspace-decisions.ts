import { createHash } from "node:crypto";
import { resolve } from "node:path";
import {
  chains,
  createHandoff,
  closeHandoff,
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
  create: (handoff: HandoffInput) => Promise<HandoffResult>;
  close: (id: string, answer: string) => Promise<HandoffResult>;
  deliver: (session: string, text: string) => Promise<void>;
  notify: (session: string, text: string, id: string) => Promise<unknown>;
}

/** Find the nearest orchestrator, checking parent cycles and ambiguous ownership.
 * A child never falls through to the human merely because its owner is offline. */
export function decisionOwner(source: string, book: Chain[]): { chain: Chain; owner?: string } {
  const chain = book.find((c) => c.members.some((m) => m.kind === "session" && m.ref === source));
  if (!chain) throw new Error("This session is not in a chain");
  const visited = new Set<string>();
  let at: Chain | undefined = chain;
  while (at) {
    if (visited.has(at.slug)) throw new Error("Cycle in orchestrator ancestry");
    visited.add(at.slug);
    const owners = at.members.filter((m) => m.kind === "session" && m.role === "orchestrator");
    if (owners.length > 1) throw new Error("Ambiguous orchestrator ownership");
    if (owners[0] && owners[0].ref !== source) return { chain, owner: owners[0].ref };
    if (!at.parent) break;
    const parent: Chain | undefined = book.find((c) => c.slug === at!.parent);
    if (!parent) throw new Error("Orchestrator parent chain is unavailable");
    at = parent;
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

  async ask(input: DecisionRequest): Promise<WorkspaceDecision> {
    if (!input.sessionId?.trim() || !input.text?.trim())
      throw new Error("Decision source and text are required");
    const book = this.deps.chains();
    if (!book) throw new Error("Chain snapshot unavailable");
    const sessions = await this.deps.sessions();
    const source = sessions.find((s) => s.id === input.sessionId);
    if (!source) throw new Error("Decision source session is unknown");
    const { chain, owner } = decisionOwner(source.id, book);
    const project = resolve(source.cwd);
    let text = input.text;
    if (input.escalationOf) {
      const original = this.get(input.escalationOf);
      if (original.target !== source.id || original.project !== project) {
        throw new Error("Only the receiving orchestrator may escalate this decision");
      }
      if (this.journal.read(`answer:${original.id}`))
        throw new Error("Decision already answered or answer is uncertain");
      text = `Unresolved decision from ${original.source} (decision ${original.id}):\n${original.text}\n\nOrchestrator context:\n${text}`;
    }
    if (owner) {
      const target = sessions.find((s) => s.id === owner);
      if (!target || resolve(target.cwd) !== project)
        throw new Error("Orchestrator is unavailable or belongs to another project");
    }
    const id = createHash("sha256")
      .update(
        JSON.stringify([
          project,
          source.id,
          input.requestId ?? input.text,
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
    await this.journal.run(`decision-notify:${id}`, saved, async () => {
      if (owner)
        await this.deps.deliver(
          owner,
          `[Workspace decision ${id}]\nFrom ${source.id}\n${text}\nResolve with workspace_decision_reply, or escalate with chain_ask(escalationOf: "${id}") and explain why human input is needed.`,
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
    if (
      resolve(input.project) !== decision.project ||
      input.actor !== decision.target ||
      !input.answer.trim()
    ) {
      throw new Error("Reply project, owner or answer does not match the decision");
    }
    const book = this.deps.chains();
    if (!book) throw new Error("Chain snapshot unavailable");
    const current = decisionOwner(decision.source, book);
    if (
      current.chain.slug !== decision.chainSlug ||
      (current.owner ?? "human") !== decision.target
    ) {
      throw new Error("Decision ownership changed; reply was not delivered");
    }
    const sessions = await this.deps.sessions();
    for (const id of [decision.source, ...(input.actor === "human" ? [] : [input.actor])]) {
      if (!sessions.some((s) => s.id === id && resolve(s.cwd) === decision.project))
        throw new Error("Reply party is unavailable or belongs to another project");
    }
    await this.journal.run(`answer:${input.id}`, input, async () => {
      checked(await this.deps.close(decision.id, input.answer));
      if (decision.target !== "human")
        await this.deps.deliver(
          decision.source,
          `[Workspace decision answer ${decision.id}]\n${input.answer}`,
        );
      return true;
    });
  }
}

export const workspaceDecisions = () =>
  new WorkspaceDecisions(workspaceJournal(), {
    sessions: async () => parseSessionList(await sessionsSnapshot()),
    chains,
    create: createHandoff,
    close: closeHandoff,
    deliver: deliverSessionNotification,
    notify: (session, text, id) =>
      notifyOracleText(session, text, undefined, undefined, undefined, undefined, undefined, id),
  });
