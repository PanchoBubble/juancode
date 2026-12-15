// chain_ask (juancode-8oa5.1): an agent's one explicit way to ask the human. The
// question is a chain handoff with target Human — the daemon's existing record
// (pending -> acknowledged -> closed), not a new entity — plus one Telegram ping whose
// reply routes back into the asking session. The plain-text needs-input heuristic stays
// the net for agents that never call this.

import { randomUUID } from "node:crypto";
import { resolveDispatchOrigin } from "./dispatch-origin.ts";
import {
  chainForSession,
  createHandoff,
  supportsHandoffs,
  type HandoffInput,
  type HandoffResult,
} from "./native-events.ts";
import { notifyOracleText } from "./telegram.ts";
import { workspaceDecisions, type DecisionRequest } from "./workspace-decisions.ts";

export interface AskInput {
  /** The asking session's own id; inferred only for an unambiguous busy Oracle. */
  sessionId?: string;
  question: string;
  options: string[];
  recommended: string;
  blocked: string;
  requestId?: string;
  escalationOf?: string;
}

export interface AskDeps {
  origin: (given: string | undefined) => Promise<string | null>;
  chainSlugOf: (sessionId: string) => string | null;
  supported: () => boolean;
  createHandoff: (handoff: HandoffInput) => Promise<HandoffResult>;
  /** Ping the human; a reply to the ping answers `handoffId`. */
  notify: (
    sessionId: string,
    text: string,
    handoffId: string,
  ) => Promise<{ chatIds: number[]; routed?: "held" | "dropped" }>;
  newId: () => string;
  route?: (input: DecisionRequest) => Promise<{ id: string; target: string }>;
}

export const defaultAskDeps: AskDeps = {
  origin: (given) => resolveDispatchOrigin(given),
  chainSlugOf: (id) => chainForSession(id)?.slug ?? null,
  supported: supportsHandoffs,
  createHandoff,
  // Routed under askKey(handoffId): answered in the app = the ping is edited to say so
  // and loses its reply prompt (notify-router resolve).
  notify: (sessionId, text, handoffId) =>
    notifyOracleText(
      sessionId,
      text,
      undefined,
      undefined,
      undefined,
      undefined,
      undefined,
      handoffId,
    ),
  newId: randomUUID,
  route: (input) => workspaceDecisions().ask(input),
};

/** The question as the human reads it, in the handoff summary and on the phone. */
export function askText(a: AskInput): string {
  const options = a.options.map(
    (o, i) => `${i + 1}. ${o}${o === a.recommended ? " (recommended)" : ""}`,
  );
  return [
    `❓ ${a.question}`,
    ...options,
    ...(a.options.includes(a.recommended) ? [] : [`Recommended: ${a.recommended}`]),
    `Blocked: ${a.blocked}`,
  ].join("\n");
}

/** Route to the nearest orchestrator, or directly to the human without one.
 * Durable receipts prevent retries from recording or delivering a second question.
 * Outside a chain the call refuses before writing anything. */
export async function askHuman(input: AskInput, deps: AskDeps = defaultAskDeps): Promise<string> {
  const asker = await deps.origin(input.sessionId);
  if (!asker) {
    throw new Error("Supply your session id; the caller could not be identified unambiguously.");
  }
  const text = askText(input);
  if (deps.route) {
    const decision = await deps.route({
      sessionId: asker,
      text,
      requestId: input.requestId,
      escalationOf: input.escalationOf,
      details: {
        question: input.question,
        options: input.options,
        recommended: input.recommended,
        blocked: input.blocked,
      },
    });
    return `Decision ${decision.id} recorded for ${decision.target === "human" ? "the human" : `orchestrator ${decision.target}`}. Stop and wait; the answer arrives as your next input.`;
  }
  const { id, chainSlug, sent, held } = await handToHuman(asker, text, deps.newId(), deps);
  const ping = held
    ? "Telegram ping held while the human is at the Mac or in quiet hours; it goes out if still unanswered"
    : sent
      ? `pinged ${sent} Telegram chat${sent === 1 ? "" : "s"}`
      : "no Telegram chat was pinged";
  return `Question recorded for the human (handoff ${id}, chain ${chainSlug}); ${ping}. Stop and wait: the answer arrives as your next input.`;
}

/** The human-targeted handoff from `source`'s chain plus one best-effort ping. A
 *  repeated `id` with the same summary is the same handoff to the daemon, so a retry
 *  after a crash records nothing twice. Throws, having changed nothing, without a chain. */
export async function handToHuman(
  source: string,
  text: string,
  id: string,
  deps: Pick<AskDeps, "chainSlugOf" | "supported" | "createHandoff" | "notify"> = defaultAskDeps,
): Promise<{ id: string; chainSlug: string; sent: number; held: boolean }> {
  const chainSlug = deps.chainSlugOf(source);
  if (!chainSlug) {
    throw new Error(
      "This session is not in a chain, so there is nobody to route the question to. Ask in your normal reply instead.",
    );
  }
  if (!deps.supported()) {
    throw new Error("This core does not record handoffs (no chainHandoffs capability).");
  }
  const made = await deps.createHandoff({
    id,
    chainSlug,
    source: { kind: "session", sessionId: source },
    target: { kind: "human" },
    summary: text,
  });
  if (!made.ok) throw new Error(`Could not record the question (${made.error ?? "unknown"}).`);
  const { sent, held } = await deps.notify(source, text, id).then(
    (r) => ({ sent: r.chatIds.length, held: r.routed === "held" }),
    () => ({ sent: 0, held: false }),
  );
  return { id, chainSlug, sent, held };
}
