import { isAbsolute, join, resolve } from "node:path";
import type { OracleIssue } from "./beads-read.ts";
import { dispatch, type DispatchOutcome, type DispatchRequest } from "./dispatch.ts";
import { ticketIdsInPrompt } from "./dispatch-guard.ts";
import { chains, type Chain } from "./native-events.ts";
import { deliverSessionNotification } from "./notification-delivery.ts";
import { createIssue, listIssuesIn, oracleDir, sessionsSnapshot } from "./oracle.ts";
import { RoutingJournal } from "./routing-journal.ts";
import { parseSessionList, type SessionSummary } from "./telegram-format.ts";

/** Launcher API: retain requestId through retries. `task` is an exact ticket ID
 * or title selected by the caller. No fuzzy match may silently switch projects. */
export interface WorkspaceRequest {
  requestId: string;
  project: string;
  text: string;
  task?: string;
  fromSessionId?: string;
  orchestrated?: boolean;
  provider?: DispatchRequest["provider"];
  model?: string;
  worktree?: boolean;
}
export interface WorkspaceRoute {
  ticket: string;
  sessionId: string | null;
  action: "resumed" | "dispatched";
  dispatch?: DispatchOutcome;
}
export interface WorkspaceRoutingDeps {
  issues: (project: string) => Promise<OracleIssue[]>;
  sessions: () => Promise<SessionSummary[]>;
  chains: () => Chain[] | null;
  create: (
    project: string,
    text: string,
    orchestrated: boolean,
    parent?: string,
  ) => Promise<string>;
  dispatch: (request: DispatchRequest) => Promise<DispatchOutcome>;
  deliver: (session: string, text: string) => Promise<void>;
}

export function sessionTicket(id: string, book: Chain[]): string | undefined {
  for (const c of book) {
    const member = c.members.find((m) => m.kind === "session" && m.ref === id);
    if (member) return member.ticket ?? (member.role === "orchestrator" ? c.epic : undefined);
  }
}

export class WorkspaceRouter {
  constructor(
    private journal: RoutingJournal,
    private deps: WorkspaceRoutingDeps,
  ) {}

  async submit(raw: WorkspaceRequest): Promise<WorkspaceRoute> {
    if (!raw.requestId?.trim() || !raw.text?.trim() || !isAbsolute(raw.project)) {
      throw new Error("requestId, text and an absolute project path are required");
    }
    const input = { ...raw, project: resolve(raw.project) };
    const key = `request:${input.project}:${input.requestId}`;
    return this.journal.flow(key, input, async () => {
      const plan = await this.journal.plan(`${key}:plan`, input, async () => {
        const book = this.deps.chains();
        if (!book) throw new Error("Chain snapshot unavailable; routing was not attempted");
        const [issues, sessions] = await Promise.all([
          this.deps.issues(input.project),
          this.deps.sessions(),
        ]);
        const source = input.fromSessionId
          ? sessions.find((s) => s.id === input.fromSessionId)
          : undefined;
        if (input.fromSessionId && (!source || resolve(source.cwd) !== input.project)) {
          throw new Error("Dispatch source does not belong to the selected project");
        }
        const references = ticketIdsInPrompt(input.text);
        if (!input.task && references.length > 1)
          throw new Error("Request names multiple tasks; select one explicitly");
        const resume = /^(?:resume|continue|work on)\s+["“]?(.+?)["”]?$/i.exec(
          input.text.trim(),
        )?.[1];
        const named =
          input.task ??
          references[0] ??
          resume ??
          issues.find((i) => i.title.toLowerCase() === input.text.trim().toLowerCase())?.title;
        const matches = named
          ? issues.filter((i) => i.id === named || i.title.toLowerCase() === named.toLowerCase())
          : [];
        if (named && matches.length !== 1)
          throw new Error("Named task is missing or ambiguous in the selected project");
        const existing = matches[0];
        if (existing?.status === "closed")
          throw new Error("Named task is closed; reopen it before resuming");
        const parent = source ? sessionTicket(source.id, book) : undefined;
        if (source && (!parent || !issues.some((i) => i.id === parent))) {
          throw new Error("Delegated work requires a tracked source ticket in this project");
        }
        const live = sessions.filter(
          (s) =>
            !!existing &&
            resolve(s.cwd) === input.project &&
            !s.archived &&
            s.status === "running" &&
            !s.dormant &&
            sessionTicket(s.id, book) === existing?.id,
        );
        if (live.length > 1)
          throw new Error("Multiple sessions own this task; select its owner explicitly");
        return { existing, parent, sourceId: source?.id, resumeId: live[0]?.id };
      });
      const { existing, parent, sourceId, resumeId } = plan;
      const ticket =
        existing?.id ??
        (await this.journal.run(`${key}:ticket`, input, () =>
          this.deps.create(input.project, input.text, input.orchestrated === true, parent),
        ));
      if (resumeId) {
        await this.journal.run(
          `${key}:resume`,
          { session: resumeId, text: input.text },
          async () => {
            const sessions = await this.deps.sessions();
            const book = this.deps.chains();
            if (
              !book ||
              !sessions.some(
                (s) =>
                  s.id === resumeId &&
                  resolve(s.cwd) === input.project &&
                  s.status === "running" &&
                  !s.dormant &&
                  !s.archived &&
                  sessionTicket(s.id, book) === ticket,
              )
            ) {
              throw new Error("Task owner changed before request delivery");
            }
            await this.deps.deliver(
              resumeId,
              `[Workspace request ${input.requestId}]\n${input.text}`,
            );
            return true;
          },
        );
        return { ticket, sessionId: resumeId, action: "resumed" };
      }
      const outcome = await this.journal.run(`${key}:dispatch`, { ticket, input }, async () => {
        if (sourceId) {
          const sessions = await this.deps.sessions();
          const book = this.deps.chains();
          if (
            !book ||
            !sessions.some(
              (s) =>
                s.id === sourceId &&
                resolve(s.cwd) === input.project &&
                sessionTicket(s.id, book) === parent,
            )
          ) {
            throw new Error("Delegation ownership changed before dispatch");
          }
        }
        return this.deps.dispatch({
          project: input.project,
          prompt: `Work on ticket ${ticket}.\n${input.text}\nKeep all delegated work tracked as subtickets. Ask the orchestrator before escalating unresolved decisions to the human.`,
          ticket,
          provider: input.provider,
          model: input.model,
          worktree: input.worktree,
          fromSessionId: sourceId,
          role:
            input.orchestrated || existing?.issueType === "epic" ? "orchestrator" : "implementer",
          idempotencyKey: key,
        });
      });
      return { ticket, sessionId: outcome.sessionId, action: "dispatched", dispatch: outcome };
    });
  }
}

export const workspaceJournal = () => new RoutingJournal(join(oracleDir(), "workspace-routing"));
export const workspaceRouter = () =>
  new WorkspaceRouter(workspaceJournal(), {
    issues: listIssuesIn,
    sessions: async () => parseSessionList(await sessionsSnapshot()),
    chains,
    create: async (cwd, text, orchestrated, parent) => {
      const result = await createIssue({
        cwd,
        title: text.split("\n")[0]!.slice(0, 160),
        description: text,
        type: orchestrated ? "epic" : "task",
        parent,
      });
      if (!result.id) throw new Error("Beads did not confirm a ticket ID; inspect before retrying");
      return result.id;
    },
    dispatch,
    deliver: deliverSessionNotification,
  });
