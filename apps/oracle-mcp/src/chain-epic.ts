// chain_set_epic (juancode-hd99.8): a goal-based Start chain dispatch has no epic yet;
// the orchestrator creates one while planning and then links it to its own chain here.
// The daemon checks ownership (only the chain's orchestrator, only its own chain) and
// refuses to overwrite a different epic; this side checks the epic is a real epic in
// the orchestrator's own project, so a typo or another repo's id never lands.

import { resolveDispatchOrigin } from "./dispatch-origin.ts";
import type { ChainResult } from "./native-events.ts";
import type { SessionSummary } from "./telegram-format.ts";

export interface ChainEpicDeps {
  sessions: () => Promise<SessionSummary[]>;
  /** The issue's type in the project at `cwd`, or null when bd does not know it. */
  issueType: (cwd: string, id: string) => Promise<string | null>;
  setEpic: (sessionId: string, epic: string) => Promise<ChainResult>;
}

const REFUSALS: Record<string, string> = {
  "chain-epic-conflict": "this chain already has a different epic; it is not overwritten",
  "chain-epic-not-orchestrator": "only the chain's orchestrator can link its epic",
  "chain-not-found": "the session is not in a chain",
  "chain-epic-invalid": "that is not a valid ticket id",
  "chain-unavailable": "this juancode core cannot link chain epics (update and restart it)",
  "chain-timeout": "the core did not answer; nothing is known to have changed, retry",
};

export async function chainSetEpic(
  deps: ChainEpicDeps,
  args: { fromSessionId: string; epic: string },
): Promise<string> {
  const epic = args.epic.trim();
  const sessions = await deps.sessions();
  const sessionId = await resolveDispatchOrigin(args.fromSessionId, { sessions: async () => sessions });
  const session = sessions.find((s) => s.id === sessionId);
  if (!session) throw new Error(`No session "${args.fromSessionId}".`);
  const type = await deps.issueType(session.cwd, epic);
  if (type === null) throw new Error(`No issue ${epic} in ${session.cwd}; nothing was linked.`);
  if (type !== "epic") throw new Error(`${epic} is a ${type}, not an epic; nothing was linked.`);
  const result = await deps.setEpic(session.id, epic);
  if (!result.ok) {
    const why = REFUSALS[result.error ?? ""] ?? result.error ?? "unknown error";
    throw new Error(`Could not link ${epic}: ${why}.`);
  }
  return `Linked epic ${epic} to this chain.`;
}
