import type { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import type { Express, Request, Response } from "express";
import { isAbsolute, resolve } from "node:path";
import { z } from "zod";
import { workspaceRouter, workspaceJournal } from "./workspace-routing.ts";
import { workspaceDecisions } from "./workspace-decisions.ts";
import { ok, tool } from "./tool-result.ts";
import { TASK_TYPE_HELP, TASK_TYPES } from "./dispatch-model.ts";

import { getDispatchStatus } from "./dispatch-status.ts";
import type { WorkspaceRoute } from "./workspace-routing.ts";
import { workspaceCheckoutSchema } from "./workspace-checkout.ts";

const requestSchema = z
  .object({
    requestId: z.string().trim().min(1),
    project: z.string().refine(isAbsolute, "Absolute project path required"),
    text: z.string().trim().min(1),
    task: z.string().trim().min(1).optional(),
    fromSessionId: z.string().min(1).optional(),
    orchestrated: z.boolean().optional(),
    provider: z
      .enum(["claude", "codex", "opencode"])
      .optional()
      .describe("Only when the user chose one; omit it otherwise"),
    model: z
      .string()
      .trim()
      .min(1)
      .optional()
      .describe("Only when the user chose one; omit it otherwise"),
    taskType: z.enum(TASK_TYPES).optional().describe(TASK_TYPE_HELP),
    worktree: z.boolean().optional(),
    checkout: workspaceCheckoutSchema.optional(),
  })
  .strict();
const replySchema = z
  .object({
    id: z.string().min(1),
    project: z.string().refine(isAbsolute),
    actor: z.string().min(1),
    answer: z.string().trim().min(1),
  })
  .strict();

export function registerWorkspaceTools(server: McpServer): void {
  server.registerTool(
    "workspace_request",
    {
      description:
        "Route a request to an exact named task or create tracked work in the selected project. Retain requestId on retries. Supply your fromSessionId when delegating to create a linked subticket. orchestrated starts an epic orchestrator; otherwise a direct task. Uncertain submissions are held, never replayed.",
      inputSchema: requestSchema.shape,
    },
    tool(async (input) => ok(JSON.stringify(await workspaceRouter().submit(input)))),
  );
  server.registerTool(
    "workspace_decision_reply",
    {
      description:
        "Answer a workspace decision addressed to your session. actor is your full session ID (human for an inbox reply); project must match. Persists the answer and queues it once to the asking child. To escalate instead use chain_ask with escalationOf and context.",
      inputSchema: replySchema.shape,
    },
    tool(async (input) => {
      await workspaceDecisions().reply(input);
      return ok("Answer recorded; inspect the receipt for queue acceptance.");
    }),
  );
}

/** Registered behind index.ts's existing remoteAuth boundary. No UI or wire
 * protocol dependency: launchers and inboxes use the same services as MCP. */
export function registerWorkspaceRoutes(app: Express): void {
  const post = <T>(
    path: string,
    schema: z.ZodType<T>,
    action: (input: T) => Promise<unknown>,
    failure: (input: T) => object = () => ({}),
  ) => {
    app.post(path, async (req: Request, res: Response) => {
      const parsed = schema.safeParse(req.body);
      if (!parsed.success) {
        res.status(400).json({ ok: false, error: parsed.error.message });
        return;
      }
      try {
        res.json({ ok: true, result: await action(parsed.data) });
      } catch (e) {
        const error = e instanceof Error ? e.message : String(e);
        res.status(409).json({ ok: false, error, ...failure(parsed.data) });
      }
    });
  };
  post("/api/workspace/requests", requestSchema, (input) => workspaceRouter().submit(input));
  post(
    "/api/workspace/decisions/prose",
    z
      .object({
        sessionId: z.string().min(1),
        text: z.string().trim().min(1),
        since: z.number().int().nonnegative(),
        restored: z.boolean(),
      })
      .strict(),
    async (input) => {
      await workspaceDecisions().routeProse(input);
      return { recorded: true };
    },
  );
  post(
    "/api/workspace/decisions/reply",
    replySchema,
    async (input) => {
      await workspaceDecisions().reply(input);
      return { recorded: true };
    },
    // `submitted: false` = nothing was reserved, so the owner may safely send again.
    ({ id }) => ({ submitted: workspaceJournal().read(`answer:${id}`) !== null }),
  );
  app.get("/api/workspace/requests/:id", async (req, res) => {
    if (typeof req.query.project !== "string" || !isAbsolute(req.query.project)) {
      res.status(400).json({ error: "absolute project required" });
      return;
    }
    try {
      const receipt = workspaceJournal().read(
        `request:${resolve(req.query.project)}:${req.params.id}`,
      );
      // A queued create gets its session ID later from the native mailbox result.
      // Reading that confirmation never resubmits the original request.
      const value = receipt?.state === "done" ? (receipt.value as WorkspaceRoute) : undefined;
      if (value?.dispatch?.dispatchId && !value.sessionId) {
        const status = await getDispatchStatus(value.dispatch.dispatchId);
        const sessionId =
          status.session?.id ?? status.result?.sessionId ?? status.request?.sessionId;
        if (sessionId) receipt!.value = { ...value, sessionId };
      }
      const key = `request:${resolve(req.query.project)}:${req.params.id}`;
      const steps = Object.fromEntries(
        ["plan", "ticket", "dispatch", "resume"].map((step) => [
          step,
          workspaceJournal().read(`${key}:${step}`),
        ]),
      );
      res.status(receipt ? 200 : 404).json(receipt ? { ...receipt, steps } : null);
    } catch (e) {
      res.status(409).json({ error: String(e) });
    }
  });
  app.get("/api/workspace/decisions/:id", (req, res) => {
    try {
      const decision = workspaceDecisions().get(String(req.params.id));
      if (
        typeof req.query.project !== "string" ||
        resolve(req.query.project) !== decision.project
      ) {
        res.status(409).json({ error: "Decision project does not match" });
        return;
      }
      res.json({
        decision,
        answer: workspaceJournal().read(`answer:${decision.id}`),
        notification: workspaceJournal().read(`decision-notify:${decision.id}`),
      });
    } catch (e) {
      res.status(409).json({ error: String(e) });
    }
  });
}
