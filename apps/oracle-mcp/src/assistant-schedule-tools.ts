import { randomUUID } from "node:crypto";
import { mkdirSync } from "node:fs";
import { dirname, join } from "node:path";
import type { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { z } from "zod";
import { detectorSchema } from "./assistant-detect.ts";
import type { AssistantService } from "./assistant-service.ts";
import type { CheckRunner, CheckRunRequest } from "./assistant-scheduler.ts";
import type { AssistantSchedule } from "./assistant-types.ts";
import { dispatch } from "./dispatch.ts";
import { getDispatchStatus } from "./dispatch-status.ts";
import { oracleDir } from "./oracle.ts";
import { ok, tool } from "./tool-result.ts";
import { triggersDisabledByEnv } from "./triggers.ts";

/** Background checks run beside the control dir, never in it: control-dir sessions are the
 *  owner's Assistant chat. The native app provisions it with the same .mcp.json and hooks. */
export const assistantWorkDir = () => join(dirname(oracleDir()), "assistant-work");

export function checkPrompt(r: CheckRunRequest): string {
  return [
    `Background check "${r.title}" (Assistant schedule ${r.scheduleId}${r.late ? ", running late after the Mac was asleep" : ""}). Nobody is watching this session, so do not ask questions.`,
    r.prompt,
    ...(r.change
      ? [
          `Its change detector saw this change since the last run (- removed, + added lines, bounded):\n${r.change}`,
        ]
      : []),
    `When done: if there is something the owner needs to know or act on, report it with the juancode notify_owner tool (matterKey "check:${r.scheduleId}" unless a more specific key fits). Otherwise finish silently, without notifying.`,
  ].join("\n\n");
}

/** The real runner: the ordinary dispatch path, a cheap Claude model, the triggers kill switch. */
export const dispatchCheckRunner: CheckRunner = {
  async start(r) {
    if (triggersDisabledByEnv()) return { skipped: "Checks are disabled by JUANCODE_TRIGGERS" };
    const project = assistantWorkDir();
    mkdirSync(project, { recursive: true });
    const outcome = await dispatch({
      project,
      prompt: checkPrompt(r),
      // Claude: the work dir's hooks and .mcp.json (notify_owner, trust gate) are Claude config.
      provider: "claude",
      taskType: "small-fix",
      ...(r.model ? { model: r.model } : {}),
      idempotencyKey: r.occurrenceId,
      subscribe: false,
      trigger: { kind: "schedule", id: r.scheduleId, detail: `check: ${r.title}` },
    });
    return { dispatchId: outcome.duplicateOf ?? outcome.dispatchId };
  },
  async running(dispatchId) {
    const status = await getDispatchStatus(dispatchId);
    // Queued (no session yet) counts as running: it will start by itself.
    return status.session ? status.session.status === "running" : !status.result;
  },
};

const hhmm = z.string().regex(/^([01]\d|2[0-3]):[0-5]\d$/);
const fields = {
  title: z.string().min(1).max(200).optional().describe("Short label shown in schedule_list"),
  prompt: z
    .string()
    .min(1)
    .max(8000)
    .optional()
    .describe(
      "What the background run checks. It starts with fresh context, so be self-contained.",
    ),
  cron: z
    .string()
    .optional()
    .describe(
      "5-field cron in the schedule's timezone, e.g. '0 9 * * 1-5' = weekdays at 9. At most every 15 minutes.",
    ),
  at: z
    .string()
    .datetime({ offset: true })
    .optional()
    .describe("ISO time for a one-shot check instead of cron"),
  timezone: z.string().optional().describe("IANA timezone (default: the Mac's)"),
  model: z.string().optional().describe("Model override (default: a cheap Claude model)"),
  quietHours: z
    .object({ start: hhmm, end: hhmm })
    .optional()
    .describe("Local HH:MM window when this check must not start"),
  detector: detectorSchema
    .optional()
    .describe(
      "Cheap change detector run before the model at each due time: url (GET, compare the body or what `regex` matches), command (shell, compare stdout, 30s timeout) or source (gmail|slack|calendar sync cursor). The baseline is captured when the check is saved (or at the first due time if that fetch failed); an HTML page is compared as visible text; after that, no change = no run and no notification, a change = a run that gets the diff. Fails 3 times in a row = the owner is told and the check pauses.",
    ),
};

function view(
  service: AssistantService,
  s: { schedule: AssistantSchedule; nextRun: string | null },
) {
  const runs = service.store.schedulerOccurrences(s.schedule.id);
  const last = runs.at(-1);
  const { assistantId: _a, version: _v, ...rest } = s.schedule;
  return {
    ...rest,
    ...(rest.dueAt ? { expression: undefined } : {}),
    nextRun: s.nextRun,
    lastRun: last
      ? {
          dueAt: last.dueAt,
          state: last.state,
          detector: last.detector,
          dispatchId: last.dispatchId,
          error: last.error,
        }
      : null,
  };
}

export function registerScheduleTools(server: McpServer, service: AssistantService): void {
  const scheduler = service.scheduler;
  const find = (id: string) => {
    const s = service.store.schedules(service.assistantId).find((x) => x.id === id);
    if (!s || s.kind !== "check") throw new Error(`No check schedule ${id}`);
    return s;
  };
  const save = async (s: AssistantSchedule) => {
    scheduler.configure(s);
    if (s.detector) await scheduler.captureBaseline(s);
    const entry = scheduler.inspect().find((x) => x.schedule.id === s.id)!;
    return ok(JSON.stringify(view(service, entry), null, 2));
  };

  server.registerTool(
    "schedule_create",
    {
      title: "Create a scheduled check",
      description:
        "Schedule a background check: when due, a separate agent run (fresh context, cheap model) does `prompt` and calls notify_owner only if the owner needs to know; a quiet run leaves no card. Give `cron` for a recurring check or `at` for a one-shot. Survives restarts; runs missed while the Mac slept coalesce into one late run; a run is skipped while the previous one is still going. Always give a `detector` when the thing checked can be observed cheaply (a page, a command's output, new mail/Slack/calendar records): then nothing runs until it changes.",
      inputSchema: fields,
    },
    tool(async (input) => {
      if (!input.title || !input.prompt) throw new Error("title and prompt are required");
      if (!!input.cron === !!input.at) throw new Error("Give exactly one of cron or at");
      return save({
        version: 1,
        id: `check:${randomUUID()}`,
        assistantId: service.assistantId,
        kind: "check",
        timezone: input.timezone ?? Intl.DateTimeFormat().resolvedOptions().timeZone,
        expression: input.cron ?? "once",
        enabled: true,
        title: input.title,
        prompt: input.prompt,
        ...(input.at ? { dueAt: new Date(input.at).toISOString() } : {}),
        ...(input.model ? { model: input.model } : {}),
        ...(input.quietHours ? { quietHours: input.quietHours } : {}),
        ...(input.detector ? { detector: input.detector } : {}),
      });
    }),
  );

  server.registerTool(
    "schedule_list",
    {
      title: "List scheduled checks",
      description: "List the Assistant's scheduled checks with their next and last run.",
      inputSchema: {},
    },
    tool(async () =>
      ok(
        JSON.stringify(
          scheduler
            .inspect()
            .filter((s) => s.schedule.kind === "check")
            .map((s) => view(service, s)),
          null,
          2,
        ),
      ),
    ),
  );

  server.registerTool(
    "schedule_update",
    {
      title: "Update a scheduled check",
      description:
        "Change a check's prompt, title, timing, model, quiet hours or detector, or pause/resume it with `enabled`. Only the fields given change.",
      inputSchema: {
        id: z.string().min(1),
        enabled: z.boolean().optional(),
        clearDetector: z
          .boolean()
          .optional()
          .describe("Remove the detector: the check runs at every due time"),
        ...fields,
      },
    },
    tool(async ({ id, cron, at, clearDetector, ...patch }) => {
      if (cron && at) throw new Error("Give at most one of cron or at");
      const old = find(id);
      const next: AssistantSchedule = {
        ...old,
        ...Object.fromEntries(Object.entries(patch).filter(([, v]) => v !== undefined)),
      };
      if (clearDetector) delete next.detector;
      if (cron) {
        next.expression = cron;
        delete next.dueAt;
      }
      if (at) {
        next.expression = "once";
        next.dueAt = new Date(at).toISOString();
      }
      return save(next);
    }),
  );

  server.registerTool(
    "schedule_delete",
    {
      title: "Delete a scheduled check",
      description: "Delete a check; it never runs again. A run already started is not stopped.",
      inputSchema: { id: z.string().min(1) },
    },
    tool(async ({ id }) => {
      find(id);
      service.store.deleteSchedule(service.assistantId, id);
      return ok(`Deleted ${id}`);
    }),
  );
}
