import { inspectCheckout, checkoutMatches, type WorkspaceCheckout } from "./workspace-checkout.ts";
import { isAbsolute, join, resolve } from "node:path";
import type { OracleIssue } from "./beads-read.ts";
import { dispatch, type DispatchOutcome, type DispatchRequest } from "./dispatch.ts";
import { ticketIdsInPrompt } from "./dispatch-guard.ts";
import { chains, type Chain } from "./native-events.ts";
import { deliverSessionNotification } from "./notification-delivery.ts";
import { createIssue, listIssuesIn, oracleDir, sessionsSnapshot } from "./oracle.ts";
import { listDispatches } from "./dispatch-registry.ts";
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
  taskType?: DispatchRequest["taskType"];
  worktree?: boolean;
  checkout?: WorkspaceCheckout;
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

  private originalProjects: ReadonlyMap<string, string> = new Map();

  private belongs(session: SessionSummary, project: string): boolean {
    return (
      (this.originalProjects.get(session.id) ??
        (session.dispatchId
          ? this.originalProjects.get(`dispatch:${session.dispatchId}`)
          : undefined) ??
        session.originalProject ??
        resolve(session.cwd)) === project
    );
  }

  private async checkResume(
    input: WorkspaceRequest,
    session: SessionSummary,
    checkout?: WorkspaceCheckout,
  ) {
    if (
      (checkout && !(await checkoutMatches(input.project, session.cwd, checkout))) ||
      (input.provider && input.provider !== session.provider) ||
      (input.model &&
        (input.model === "default" ? !!session.pinnedModel : input.model !== session.pinnedModel))
    ) {
      throw new Error(
        "Task owner conflicts with requested checkout, branch or provider settings; inspect its session before resuming",
      );
    }
  }

  async submit(raw: WorkspaceRequest): Promise<WorkspaceRoute> {
    if (!raw.requestId?.trim() || !raw.text?.trim() || !isAbsolute(raw.project)) {
      throw new Error("requestId, text and an absolute project path are required");
    }
    this.originalProjects = this.journal.sessionProjects();
    const input = { ...raw, project: resolve(raw.project) };
    const key = `request:${input.project}:${input.requestId}`;
    return this.journal.flow(key, input, async () => {
      const plan = await this.journal.plan(`${key}:plan`, input, async () => {
        const checkout = input.checkout
          ? await inspectCheckout(input.project, input.checkout)
          : undefined;
        const book = this.deps.chains();
        if (!book) throw new Error("Chain snapshot unavailable; routing was not attempted");
        const [issues, sessions] = await Promise.all([
          this.deps.issues(input.project),
          this.deps.sessions(),
        ]);
        const source = input.fromSessionId
          ? sessions.find((s) => s.id === input.fromSessionId)
          : undefined;
        if (input.fromSessionId && (!source || !this.belongs(source, input.project))) {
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
            this.belongs(s, input.project) &&
            !s.archived &&
            s.status === "running" &&
            !s.dormant &&
            sessionTicket(s.id, book) === existing?.id,
        );
        if (live.length > 1)
          throw new Error("Multiple sessions own this task; select its owner explicitly");
        if (live[0]) await this.checkResume(input, live[0], checkout);
        return { existing, parent, sourceId: source?.id, resumeId: live[0]?.id, checkout };
      });
      const { existing, parent, sourceId, resumeId, checkout } = plan;
      // Revalidate frozen checkout immediately before unconfirmed effects. A done
      // dispatch/resume step is read from its receipt without touching git again.
      if (checkout && !this.journal.read(`${key}:dispatch`) && !resumeId) {
        await inspectCheckout(input.project, checkout);
      }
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
                  this.belongs(s, input.project) &&
                  s.status === "running" &&
                  !s.dormant &&
                  !s.archived &&
                  sessionTicket(s.id, book) === ticket,
              )
            ) {
              throw new Error("Task owner changed before request delivery");
            }
            await this.checkResume(input, sessions.find((s) => s.id === resumeId)!, checkout);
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
                this.belongs(s, input.project) &&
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
          taskType: input.taskType,
          worktree: checkout ? checkout.mode === "new" : input.worktree,
          checkout,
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
    sessions: async () => {
      const [snapshot, records] = await Promise.all([
        sessionsSnapshot(),
        listDispatches(Number.MAX_SAFE_INTEGER),
      ]);
      const projects = new Map(records.map((record) => [record.dispatchId, record.project]));
      return parseSessionList(snapshot).map((session) => {
        const project = session.dispatchId ? projects.get(session.dispatchId) : undefined;
        return { ...session, ...(project ? { originalProject: project } : {}) };
      });
    },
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
