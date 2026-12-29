// Oracle MCP sidecar (juancode-nsr). A small stateless Streamable-HTTP MCP server
// that fronts the local Oracle control surface so a remote client — e.g. the
// Claude mobile app's custom connector, reached through a Cloudflare Tunnel +
// Access — can see global issues, dispatch agents into projects, list running
// sessions, and ask the Oracle. The pty/agent work still happens on the Mac; this
// only relays intent (file mailboxes) and reads (bd + the native app's HTTP API).
//
// Local callers are trusted; anything through a proxy needs the pairing token
// (remote-auth.ts), Cloudflare Access in front or not. Never expose this port directly
// to the internet.

import { mkdirSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { randomUUID } from "node:crypto";
import { loadEnvFile } from "./load-env.ts";

// Seed config (e.g. TELEGRAM_BOT_TOKEN / ALLOWED_USER_IDS) from apps/oracle-mcp/.env
// when not already exported by the launching shell. Must run before anything reads
// process.env below. A real shell export always wins; a missing file is a no-op.
const loaded = loadEnvFile(join(dirname(fileURLToPath(import.meta.url)), "..", ".env"));
if (loaded.length) console.log(`oracle-mcp: loaded ${loaded.length} var(s) from .env`);
import express, { type Request, type Response } from "express";
import { codexChatStream } from "./chat-codex.ts";
import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { StreamableHTTPServerTransport } from "@modelcontextprotocol/sdk/server/streamableHttp.js";
import { z } from "zod";
import { workspaceCheckoutSchema } from "./workspace-checkout.ts";
import {
  appendAsk,
  createIssue,
  deleteSession,
  deliverReply,
  notRunning,
  listIssues,
  listProjects,
  projectIssue,
  projectOverview,
  listSessions,
  sessionsSnapshot,
  oracleChat,
  oracleChatStream,
  resetChat,
  sendKeys,
} from "./oracle.ts";
import {
  digest,
  fetchMessages,
  fetchScreenText,
  fetchScrollback,
  SCREEN_SCROLLBACK_ROWS,
  SessionNotRunning,
  UnservedRead,
} from "./session-reads.ts";
import { dispatch, DispatchConflictError } from "./dispatch.ts";
import { queueForSession } from "./notification-delivery.ts";
import { parseSessionList } from "./telegram-format.ts";
import {
  DISPATCH_PROVIDERS,
  isDispatchProvider,
  isTaskType,
  TASK_TYPE_HELP,
  TASK_TYPES,
} from "./dispatch-model.ts";
import { resolveDispatchOrigin } from "./dispatch-origin.ts";
import {
  getDispatchStatus,
  listDispatchStatuses,
  listWorkspaceDispatchStatuses,
  parseSessionStates,
} from "./dispatch-status.ts";
import { waitForDispatch } from "./dispatch-wait.ts";
import { listChatSessions, removeChatSession } from "./chat-store.ts";
import {
  observeSessionForOracle,
  unobserveSessionForOracle,
  outcomeLabel,
  type ObserveOutcome,
} from "./observer-trigger.ts";
import { consoleHtml, iconPng, webManifest } from "./ui.ts";
import { openScreenStream, type ScreenPatch } from "./screen-stream.ts";
import { KEY_NAMES, unknownKey, unknownKeyMessage } from "./keys.ts";
import { registerGithubWebhook } from "./github-webhook.ts";
import { AssistantStore } from "./assistant-store.ts";
import { AssistantService } from "./assistant-service.ts";
import { loadConnectedSources } from "./assistant-connected-sources.ts";
import { loadWorkSources } from "./assistant-github-source.ts";
import { registerAssistantRoutes } from "./assistant-routes.ts";
import {
  mobileAssistantCredentialBoundary,
  registerMobileAssistantRoutes,
} from "./assistant-mobile.ts";
import { loadOrCreateToken, originGuard, remoteAuth } from "./remote-auth.ts";
import { transcribeBytes } from "./transcribe.ts";
import { PhoneAlerts } from "./phone-alerts.ts";
import { presence } from "./presence.ts";
import { readTriggerConfig, triggerConfigFile, triggersDisabledByEnv } from "./triggers.ts";
import { readScheduleState, startScheduleTriggers, triggerStateFile } from "./trigger-schedules.ts";
import {
  heavyCancel,
  heavyMoveToFrontPriority,
  heavyQueue,
  heavySetPriority,
  heavySetSlots,
  onSessionEvent,
  sessionActivity,
  startActivityListener,
  subscribeHeavyQueue,
  supportsHeavyQueue,
} from "./native-events.ts";
import { getExcerpt, searchWithRefresh } from "./transcript-index.ts";
import { defaultChainDeps, sessionChainTokens, watchChains } from "./chains.ts";
import {
  CHAIN_NOTE_KINDS,
  chainNotesFor,
  chainNotesJson,
  postChainNote,
  type ChainNoteKind,
} from "./chain-notes.ts";
import {
  registerNotificationTools,
  notificationSubscriber,
  subscribeToSessionNotifications,
  notificationFilterSchema,
} from "./notification-tools.ts";
import { sessionLiveness, sessionNotifications } from "./session-notifications.ts";
import { startStallWatchdog } from "./stall-watchdog.ts";
import { startLoopWakeupCron } from "./loop-wakeup.ts";
import { readDispatchResults, startDispatchResultsWatcher } from "./dispatch-results.ts";
import {
  onSessionExit,
  onSessionDeleted,
  onSessionStuck,
  onNativeConnection,
} from "./native-events.ts";
import { registerAttentionTools } from "./attention-tools.ts";
import { closeDesignRooms } from "./design.ts";
import { serveDesignRooms } from "./design-room-socket.ts";
import { registerDesignRoutes, registerDesignTools } from "./design-tools.ts";
import { registerActivityTool, trustGate } from "./assistant-gate.ts";
import { registerMemoryTools } from "./assistant-memory-tools.ts";
import { registerSourceTools } from "./assistant-source-tools.ts";
import { watchMemoryExport } from "./assistant-recall.ts";
import { notifierFor, registerNotifyOwnerTool } from "./assistant-notify-tool.ts";
import { ownerQuietNow } from "./assistant-notifications.ts";
import { dispatchCheckRunner, registerScheduleTools } from "./assistant-schedule-tools.ts";
import { askHuman } from "./chain-ask.ts";
import { registerWorkspaceRoutes, registerWorkspaceTools } from "./workspace-routing-api.ts";
import { ackHandoff, closeChainHandoff, handOff } from "./chain-handoff.ts";
import { isRole, ROLES } from "./roles.ts";
import { registerChainTools } from "./chain-tools.ts";
import { autoHandoffPercent, compactionStates, startAutoHandoff } from "./auto-handoff.ts";
import { HandoffRefused, handoffReady, handOffSession, handoffSummary } from "./session-handoff.ts";
import { fail, ok, tool } from "./tool-result.ts";
import {
  notifyOracleText,
  notifyRouter,
  setNudgeHandler,
  startDispatchResultRelay,
  startTelegramBridge,
} from "./telegram.ts";

/** Where phone-composer uploads land. The Oracle's `claude -p` runs on this same
 *  machine, so a temp-dir path is directly readable once inlined into the message. */
const UPLOAD_DIR = join(tmpdir(), "oracle-uploads");

/** Strip a client-supplied filename down to a safe, space-free basename. */
function safeUploadName(raw: string): string {
  const base = raw.split(/[\\/]/).pop() ?? "";
  const cleaned = base.replace(/[^A-Za-z0-9._-]/g, "_").replace(/^\.+/, "");
  return cleaned.slice(-128) || "file";
}

/** A fresh MCP server per request (stateless mode) with the Oracle tools bound. */
function buildServer(): McpServer {
  const server = new McpServer({ name: "juancode-oracle", version: "0.1.0" });
  registerNotificationTools(server);

  server.registerTool(
    "oracle_list_issues",
    {
      title: "List Oracle global issues",
      description:
        "List the Oracle's GLOBAL bd tracker items (cross-project work). Returns id, title, status, priority, type, parent, and whether each is ready (unblocked).",
      inputSchema: {},
    },
    tool(async () => ok(JSON.stringify(await listIssues(), null, 2))),
  );

  server.registerTool(
    "oracle_create_issue",
    {
      title: "Create Oracle global issue",
      description:
        "Create a new item in the Oracle's GLOBAL tracker (for cross-project work). Reference per-project issue ids in the description rather than editing project trackers from here.",
      inputSchema: {
        title: z.string().min(1).describe("Short issue title"),
        description: z.string().optional().describe("Details / context for the issue"),
        type: z
          .enum(["bug", "feature", "task", "epic", "chore"])
          .optional()
          .describe("Issue type (default: task)"),
        priority: z
          .number()
          .int()
          .min(0)
          .max(4)
          .optional()
          .describe("0=critical … 4=backlog (default: 2)"),
      },
    },
    async (args) => {
      try {
        const { id } = await createIssue(args);
        return ok(id ? `Created ${id}: ${args.title}` : `Created issue: ${args.title}`);
      } catch (e) {
        return fail(e instanceof Error ? e.message : String(e));
      }
    },
  );

  server.registerTool(
    "oracle_dispatch",
    {
      title: "Dispatch an agent into a project",
      description:
        "Spawn (or seed) a real agent session in a project on the Mac. Delivered over the native app's WS with an ack: success returns the real session id, a bad path/provider returns the real error. If the app doesn't ack the dispatch is durably QUEUED and starts by itself — that is an accepted dispatch, not a failed one, so never re-post it. Posting the same request twice inside 10 minutes collapses onto the first dispatch, and a bd ticket that already has a live session is refused. Pass taskType and omit provider and model: the sidecar picks the model for that kind of work, with a fallback when it is unavailable.",
      inputSchema: {
        project: z.string().min(1).describe("Absolute path of the target project / work dir"),
        prompt: z.string().min(1).describe("The seed instruction sent to the agent"),
        provider: z
          .enum(DISPATCH_PROVIDERS)
          .optional()
          .describe(
            "Only when the user chose a provider: pins it and picks its best model for the taskType. Omit it otherwise",
          ),
        model: z
          .string()
          .trim()
          .min(1)
          .optional()
          .describe(
            "Only when the user chose a model (pass its provider too): overrides the routing; default keeps the CLI's own model. Omit it otherwise",
          ),
        taskType: z.enum(TASK_TYPES).optional().describe(TASK_TYPE_HELP),
        checkout: workspaceCheckoutSchema.optional(),
        worktree: z
          .boolean()
          .optional()
          .describe("Isolate the agent in a fresh git worktree (default: false)"),
        ticket: z
          .string()
          .optional()
          .describe(
            "The bd ticket id this dispatch works. Declaring it enforces one live session per ticket; otherwise it is read out of the prompt.",
          ),
        force: z
          .boolean()
          .optional()
          .describe(
            "Dispatch even when an identical request or the same ticket already has a live session (default: false)",
          ),
        subscribe: z
          .boolean()
          .optional()
          .describe(
            "Receive session alerts automatically (default true). Set false to dispatch without subscribing. Manage alerts with oracle_session_subscriptions, oracle_session_unsubscribe, and oracle_session_subscribe.",
          ),
        fromSessionId: z
          .string()
          .optional()
          .describe(
            "Your own session id: $CLAUDE_CODE_SESSION_ID in a Claude Code shell, or a juancode session id or unique prefix. The new session joins your chain, which is started for you if you are in none. Omitted, the dispatching Oracle is worked out from the live sessions.",
          ),
        role: z
          .enum(ROLES)
          .optional()
          .describe(
            "The new session's loop role. Its prompt template (duties, question format) is appended for you, so the prompt carries only the task; the role labels it on the chain card.",
          ),
      },
    },
    async (args) => {
      try {
        const fromSessionId = await resolveDispatchOrigin(args.fromSessionId);
        const outcome = await dispatch({ ...args, fromSessionId });
        return ok(
          `${outcome.message} ${outcome.advice} (dispatchId: ${outcome.dispatchId})` +
            (outcome.modelSelection ? ` (model: ${outcome.modelSelection.reason})` : "") +
            (outcome.subscriptionId ? ` (subscriptionId: ${outcome.subscriptionId})` : ""),
        );
      } catch (e) {
        return fail(e instanceof Error ? e.message : String(e));
      }
    },
  );

  server.registerTool(
    "oracle_dispatch_status",
    {
      title: "Check a dispatch's outcome",
      description:
        "Look up a dispatched agent by the dispatchId oracle_dispatch returned: the original dispatch args, the durable outcome (real sessionId, queued, or the actual error — including a queued dispatch that started later), and the session's current state when the native app knows it. Use this to answer 'what happened to my dispatch / did that agent finish'.",
      inputSchema: {
        dispatchId: z.string().min(1).describe("The dispatch id returned by oracle_dispatch"),
      },
    },
    async (args) => {
      try {
        return ok(JSON.stringify(await getDispatchStatus(args.dispatchId), null, 2));
      } catch (e) {
        return fail(e instanceof Error ? e.message : String(e));
      }
    },
  );

  server.registerTool(
    "oracle_list_sessions",
    {
      title: "List running sessions",
      description:
        "List the live + persisted agent sessions across all projects (id, title, cwd, provider, status), read from the native app's embedded server.",
      inputSchema: {},
    },
    tool(async () => ok(JSON.stringify(await listSessions(), null, 2))),
  );

  server.registerTool(
    "oracle_session_transcript",
    {
      title: "Read a session's recent turns",
      description:
        "Read what a running agent session has actually been doing: its recent transcript turns as chat (prompts, assistant prose, tool calls and their results), newest last. This is the structured plane, not the terminal picture — use oracle_session_screen for what the pane looks like. The native app must be running.",
      inputSchema: {
        id: z.string().min(1).describe("The session id (from oracle_list_sessions)"),
        limit: z
          .number()
          .int()
          .min(1)
          .max(500)
          .optional()
          .describe("How many of the most recent records to read (default 40)"),
      },
    },
    async (args) => {
      try {
        const read = await fetchMessages(args.id, args.limit ?? 40);
        return ok(digest(read.messages));
      } catch (e) {
        return fail(e instanceof Error ? e.message : String(e));
      }
    },
  );

  server.registerTool(
    "oracle_session_screen",
    {
      title: "Read a session's terminal",
      description:
        "Read what a session's terminal pane currently shows: the RENDERED screen, reconstructed from the live terminal state, so it is ordered, fully redrawn and already at the right width — no replay, no garble. Pass scrollback to include the history above the screen. For a session whose pty has been reaped there is no screen left, and this falls back to the retained bytes plus the grid they were parsed at (render them at THAT width or every wrapped line lands wrong). The native app must be running.",
      inputSchema: {
        id: z.string().min(1).describe("The session id (from oracle_list_sessions)"),
        scrollback: z
          .boolean()
          .optional()
          .describe("Include the scrollback history above the visible screen"),
      },
    },
    async (args) => {
      try {
        const rows = args.scrollback ? SCREEN_SCROLLBACK_ROWS : 0;
        return ok(await fetchScreenText(args.id, rows));
      } catch (e) {
        // A reaped session has no screen, and a core that doesn't serve /screen says so
        // — both leave the stored byte log as the only thing left to read.
        if (e instanceof SessionNotRunning || e instanceof UnservedRead) {
          try {
            return ok(JSON.stringify(await fetchScrollback(args.id), null, 2));
          } catch (fallback) {
            return fail(fallback instanceof Error ? fallback.message : String(fallback));
          }
        }
        return fail(e instanceof Error ? e.message : String(e));
      }
    },
  );

  server.registerTool(
    "oracle_delete_session",
    {
      title: "Delete a session",
      description:
        "Permanently delete an agent session by id: kills its pty, drops it from the store, and removes any auto-created git worktree (best-effort). The native app must be running.",
      inputSchema: {
        id: z.string().min(1).describe("The session id to delete (from oracle_list_sessions)"),
      },
    },
    async (args) => {
      try {
        await deleteSession(args.id);
        return ok(`Deleted session ${args.id}.`);
      } catch (e) {
        return fail(e instanceof Error ? e.message : String(e));
      }
    },
  );

  server.registerTool(
    "chain_ask",
    {
      title: "Route a decision to its owner",
      description:
        "Ask the nearest orchestrator first; only unresolved decisions reach the human, with context. With no orchestrator, route directly to the human. Retain requestId on retries. Use escalationOf to escalate a decision addressed to you. Stop and wait for the answer. Refuses outside a chain.",
      inputSchema: {
        sessionId: z
          .string()
          .min(1)
          .optional()
          .describe(
            "Your own juancode or CLI session id; inferred only for an unambiguous busy Oracle",
          ),
        question: z
          .string()
          .trim()
          .min(1)
          .describe(
            'Read alone, away from your reply: name the items it is about instead of "1, 2 and 4", and give a ticket id with what the work is',
          ),
        options: z
          .array(z.string().trim().min(1))
          .min(2)
          .max(4)
          .describe(
            '2-4 distinct choices, each saying what happens if picked, not a bare "Yes"/"No"',
          ),
        recommended: z.string().trim().min(1).describe("The default you would pick"),
        blocked: z.string().trim().min(1).describe("What stays blocked until they answer"),
        requestId: z.string().trim().min(1).optional(),
        escalationOf: z.string().trim().min(1).optional(),
      },
    },
    tool(async (args) => ok(await askHuman(args))),
  );

  server.registerTool(
    "chain_handoff",
    {
      title: "Hand work to another session in your chain",
      description:
        "Pass responsibility to another session in your own chain: records a pending handoff from you to it; it takes over by calling chain_handoff_ack. Refuses, writing nothing, when you are not in a chain or the target is not in the same one. For the human use chain_ask.",
      inputSchema: {
        sessionId: z
          .string()
          .min(1)
          .optional()
          .describe(
            "Your own juancode or CLI session id; inferred only for an unambiguous busy Oracle",
          ),
        to: z.string().min(1).describe("The receiving session's id (from oracle_list_sessions)"),
        summary: z.string().trim().min(1).describe("What is handed over and what is expected"),
        beadsIssue: z.string().trim().min(1).optional().describe("The beads id this is about"),
      },
    },
    tool(async (args) => ok(await handOff(args))),
  );

  server.registerTool(
    "chain_handoff_ack",
    {
      title: "Acknowledge a handoff",
      description:
        "Take responsibility for a handoff addressed to you. Refuses when it is not addressed to your session or is already closed.",
      inputSchema: {
        sessionId: z
          .string()
          .min(1)
          .optional()
          .describe(
            "Your own juancode or CLI session id; inferred only for an unambiguous busy Oracle",
          ),
        handoffId: z.string().min(1),
      },
    },
    tool(async (args) => ok(await ackHandoff(args))),
  );

  server.registerTool(
    "chain_handoff_close",
    {
      title: "Close a handoff with evidence",
      description:
        "Close a handoff you sent or received. `evidence` is the recorded reason: what was done and where to verify it (a commit, a test run, a link).",
      inputSchema: {
        sessionId: z
          .string()
          .min(1)
          .optional()
          .describe(
            "Your own juancode or CLI session id; inferred only for an unambiguous busy Oracle",
          ),
        handoffId: z.string().min(1),
        evidence: z.string().trim().min(1),
      },
    },
    tool(async (args) => ok(await closeChainHandoff(args))),
  );

  server.registerTool(
    "oracle_session_handoff",
    {
      title: "Hand a session off to a fresh one",
      description:
        "Replace a long-context session with a fresh one so its context stops being re-read every turn. Queues a request for a short handoff note (never typed over a draft), waits for the reply, spawns a successor in the same checkout with the same provider, model and permission mode whose first prompt is the note, records the handoff in the session's chain, and puts the old session to sleep (resumable, not killed). Refuses, changing nothing, when the session is not running, waits for input, or replies without a note. For manual requests; automatic context rotation is managed by the sidecar, not by an agent calling this tool on itself. Blocks until done (up to timeoutSeconds).",
      inputSchema: {
        sessionId: z
          .string()
          .min(1)
          .describe(
            "The session to hand off: its id or a unique prefix (from oracle_list_sessions)",
          ),
        timeoutSeconds: z
          .number()
          .int()
          .positive()
          .max(3600)
          .optional()
          .describe("How long to wait for the note (default 900)"),
      },
    },
    async (args) => {
      try {
        const outcome = await handOffSession(args.sessionId, undefined, {
          ...(args.timeoutSeconds ? { timeoutMs: args.timeoutSeconds * 1000 } : {}),
        });
        return ok(handoffSummary(outcome));
      } catch (e) {
        return fail(e instanceof Error ? e.message : String(e));
      }
    },
  );

  server.registerTool(
    "oracle_ask",
    {
      title: "Ask the Oracle",
      description:
        "Send a question/instruction to the live Oracle agent on the Mac (it reasons about cross-project work and can dispatch). Delivered via the Oracle's ask mailbox; the app spawns the Oracle if it isn't running.",
      inputSchema: {
        text: z.string().min(1).describe("The question or instruction for the Oracle"),
      },
    },
    async (args) => {
      try {
        await appendAsk(args.text);
        return ok("Delivered to the Oracle. Its reply shows in the Oracle chat on the Mac.");
      } catch (e) {
        return fail(e instanceof Error ? e.message : String(e));
      }
    },
  );

  server.registerTool(
    "oracle_queue_messages",
    {
      title: "Queue messages to a session",
      description:
        "Queue one or more messages to an agent session for in-order delivery. The daemon types one at a time once the session can take it: it waits out a running turn, an open terminal prompt, and a session that is not running. The reply says which applies. Success means the daemon confirmed the messages are queued, not that they were typed; on an error, follow what it says before sending again. The native app must be running.",
      inputSchema: {
        sessionId: z
          .string()
          .min(1)
          .describe("The session id to queue to (from oracle_list_sessions)"),
        messages: z
          .array(z.string().min(1))
          .min(1)
          .describe("One or more messages, delivered in this order, one per turn"),
        telegramChatId: z
          .number()
          .int()
          .optional()
          .describe("The Telegram chat that asked: the session's answer is sent back to it"),
      },
    },
    async (args) => {
      try {
        const r = await queueForSession(args.sessionId, args.messages, args.telegramChatId);
        const what = `${r.queued} message${r.queued === 1 ? "" : "s"}`;
        return ok(
          `Queued ${what} to session ${args.sessionId}: ${r.state}.${r.warning ? ` ${r.warning}` : ""}`,
        );
      } catch (e) {
        return fail(e instanceof Error ? e.message : String(e));
      }
    },
  );

  server.registerTool(
    "oracle_session_keys",
    {
      title: "Send control keys to a session",
      description:
        "Press named control keys in a running agent session's terminal — Escape to interrupt a turn, C-c to signal the CLI, Up/Down + Enter to answer a permission prompt. Unlike a reply, which is pasted as literal text, these arrive as real keystrokes. Use this when asked to 'interrupt', 'stop', 'escape', 'press ctrl-c', or to pick an option in a prompt. The native app must be running. Known keys: " +
        KEY_NAMES.join(", "),
      inputSchema: {
        sessionId: z
          .string()
          .min(1)
          .describe("The session id to send keys to (from oracle_list_sessions)"),
        keys: z
          .array(z.string().min(1))
          .min(1)
          .describe('Key names, pressed in this order, e.g. ["Down", "Enter"]'),
      },
    },
    async (args) => {
      const bad = unknownKey(args.keys);
      if (bad !== null) return fail(unknownKeyMessage(bad));
      try {
        await sendKeys(args.sessionId, args.keys);
        return ok(`Sent ${args.keys.join(", ")} to session ${args.sessionId}.`);
      } catch (e) {
        return fail(e instanceof Error ? e.message : String(e));
      }
    },
  );

  server.registerTool(
    "oracle_observe_session",
    {
      title: "Observe a session (Telegram alerts)",
      description:
        "Subscribe to a running session's genuine state transitions and get pinged on Telegram when it NEEDS YOUR INPUT or FINISHES (no mid-run spam). Use this when asked to 'observe', 'watch', 'subscribe to', or 'keep me posted on' a session. Fans out to every known Telegram chat (message the bot once, or set ALLOWED_USER_IDS, so it knows where to notify). Reply to the Telegram notification to answer straight into that session.",
      inputSchema: {
        sessionId: z
          .string()
          .min(1)
          .describe("The session id to observe (from oracle_list_sessions)"),
      },
    },
    async (args) => {
      try {
        return ok(observeMessage(await observeSessionForOracle(args.sessionId)));
      } catch (e) {
        return fail(e instanceof Error ? e.message : String(e));
      }
    },
  );

  server.registerTool(
    "oracle_unobserve_session",
    {
      title: "Stop observing a session",
      description:
        "Stop Telegram alerts for a session: unsubscribes every chat currently observing it. Use when asked to 'stop watching', 'unsubscribe from', or 'stop keeping me posted on' a session.",
      inputSchema: {
        sessionId: z
          .string()
          .min(1)
          .describe("The session id to stop observing (from oracle_list_sessions)"),
      },
    },
    async (args) => {
      try {
        return ok(unobserveMessage(await unobserveSessionForOracle(args.sessionId)));
      } catch (e) {
        return fail(e instanceof Error ? e.message : String(e));
      }
    },
  );

  server.registerTool(
    "oracle_notify_session",
    {
      title: "Send a Telegram notification about a session",
      description:
        "Push a one-off text message to Telegram about a specific session — a decision needed, a status update, anything worth a ping right now. Fans out to every known Telegram chat, same set oracle_observe_session targets. While the owner is at the Mac (or in quiet hours) it is held and sent only if still relevant after the escalation delay; the result says whether it was sent or held. Reply to it on Telegram to send text straight into that session's pty (no separate observe needed). Use this instead of oracle_ask when the message is FOR the human about a session, not a question routed to the Oracle's own chat.",
      inputSchema: {
        sessionId: z
          .string()
          .min(1)
          .describe("The session id this notification is about (from oracle_list_sessions)"),
        text: z.string().min(1).describe("The notification text"),
      },
    },
    async (args) => {
      try {
        const { chatIds, routed } = await notifyOracleText(args.sessionId, args.text);
        if (routed === "held") {
          return ok(
            "Held, not sent yet: the owner is at the Mac or in quiet hours. Telegram gets it after the escalation delay or when quiet hours end.",
          );
        }
        if (routed === "dropped") {
          return ok(
            "Not sent: notification routing mode is 'never' (~/.juancode/notify-routing.json).",
          );
        }
        if (chatIds.length === 0) {
          return fail(
            "No Telegram chat to notify — message the Oracle bot once (or set ALLOWED_USER_IDS), or set TELEGRAM_BOT_TOKEN.",
          );
        }
        const n = chatIds.length;
        return ok(`Sent to ${n} Telegram chat${n === 1 ? "" : "s"}.`);
      } catch (e) {
        return fail(e instanceof Error ? e.message : String(e));
      }
    },
  );

  // ── Recall over past sessions (juancode-48wz) ──────────────────────────────
  // Two steps on purpose: `search` returns a compact id + snippet list, `excerpt`
  // fetches bodies only for the ids worth reading. Dumping matches straight into
  // context is what makes transcript recall expensive.

  server.registerTool(
    "oracle_session_search",
    {
      title: "Search past session transcripts",
      description:
        "Keyword-search everything said in past agent sessions on this machine — Claude Code and opencode, all projects — and get back a COMPACT hit list: id, agent, session, project, branch, timestamp, one-line snippet. Use for 'what did we decide about X', 'which session touched Y', 'have I hit this error before'. Every hit says which agent said it. Full text is NOT returned — pass the ids you care about to oracle_session_excerpt. The index is built from each agent's own local session store and refreshes itself on each call.",
      inputSchema: {
        query: z
          .string()
          .min(1)
          .describe("Words to look for; every term must appear in a matching turn"),
        limit: z.number().int().min(1).max(100).optional().describe("Max hits (default 20)"),
        project: z
          .string()
          .optional()
          .describe(
            "Only sessions whose working directory contains this substring, e.g. 'juancode'",
          ),
        since: z.string().optional().describe("ISO timestamp lower bound, e.g. 2026-07-01"),
        agents: z
          .array(z.string())
          .optional()
          .describe("Only these agents, e.g. ['opencode']. Omit to search every agent."),
      },
    },
    async (args) => {
      try {
        const { hits, refresh } = searchWithRefresh(args.query, {
          limit: args.limit,
          project: args.project,
          since: args.since,
          agents: args.agents,
        });
        if (!hits.length) {
          return ok(
            `No matches for "${args.query}" across ${refresh.filesScanned} indexed session(s). Try fewer or broader terms.`,
          );
        }
        return ok(JSON.stringify(hits, null, 2));
      } catch (e) {
        return fail(e instanceof Error ? e.message : String(e));
      }
    },
  );

  server.registerTool(
    "oracle_session_excerpt",
    {
      title: "Read one transcript hit in full",
      description:
        "Fetch the full text behind a hit id from oracle_session_search, optionally with the surrounding turns of that session. Call it only for the ids that look relevant — one at a time — so recall stays cheap.",
      inputSchema: {
        id: z.number().int().describe("Hit id from oracle_session_search"),
        context: z
          .number()
          .int()
          .min(0)
          .max(20)
          .optional()
          .describe("Turns of surrounding context on each side (default 0)"),
      },
    },
    async (args) => {
      try {
        const excerpt = getExcerpt(args.id, args.context ?? 0);
        if (!excerpt) return fail(`No transcript entry with id ${args.id}.`);
        return ok(JSON.stringify(excerpt, null, 2));
      } catch (e) {
        return fail(e instanceof Error ? e.message : String(e));
      }
    },
  );

  registerChainTools(server);
  registerWorkspaceTools(server);
  registerAttentionTools(server);
  registerDesignTools(server, (n) => notifierFor(assistantService).notify(n));
  registerMemoryTools(server, assistantService);
  registerSourceTools(server, assistantService);
  registerNotifyOwnerTool(server, assistantService);
  registerScheduleTools(server, assistantService);
  registerActivityTool(server);

  return server;
}

/** Confirmation copy for an observe, shared by the MCP tool and POST /api/observe.
 *  Distinguishes an unknown id (native app reachable, no match) and a missing
 *  Telegram target (nothing to notify) so the user knows what to fix. */
function observeMessage(o: ObserveOutcome): string {
  if (o.reachable && !o.found) {
    return `No session with id ${o.sessionId}. Use oracle_list_sessions to find the right id.`;
  }
  const label = outcomeLabel(o);
  if (o.chatIds.length === 0) {
    return `Recorded an observer for ${label}, but no Telegram chat is set up yet — message the Oracle bot once (or set ALLOWED_USER_IDS) so it knows where to ping you.`;
  }
  const n = o.chatIds.length;
  const confirmed = o.reachable
    ? ""
    : " (native app unreachable — couldn't confirm the session, subscribed anyway)";
  return `Observing ${label}${confirmed}. ${n} Telegram chat${n === 1 ? "" : "s"} will be pinged when it needs input or finishes. Reply to that message to answer into the session.`;
}

/** Confirmation copy for an unobserve, shared by the MCP tool and POST /api/unobserve. */
function unobserveMessage(o: ObserveOutcome): string {
  const label = outcomeLabel(o);
  if (o.changed === 0) return `No one was observing ${label} — nothing to stop.`;
  return `Stopped observing ${label} (cleared ${o.changed} subscription${o.changed === 1 ? "" : "s"}).`;
}

const app = express();
app.use(originGuard);
app.use(mobileAssistantCredentialBoundary);
// Registered before the global json parser: the route needs the raw bytes for
// HMAC verification, and express.json() would consume application/json streams.
registerGithubWebhook(app);
// After the webhook (HMAC-verified on its own), before every other route.
const pairingToken = loadOrCreateToken();
const assistantStore = new AssistantStore();
const assistantService = new AssistantService(assistantStore, {
  sources: (store) => [...loadConnectedSources(store), ...loadWorkSources(store)],
  // assistantService is read at call time, after it exists.
  checks: {
    ...dispatchCheckRunner,
    notify: (n): Promise<string> => notifierFor(assistantService).notify(n),
  },
  notify: (n): Promise<string> => notifierFor(assistantService).notify(n),
});
watchMemoryExport(assistantService);
notifyRouter.quietNow = () =>
  ownerQuietNow(assistantService.store, assistantService.assistantId, Date.now());
setNudgeHandler(async (itemId, action) => {
  await assistantService.mutate({ version: 1, key: randomUUID(), type: "item", itemId, action });
});
registerMobileAssistantRoutes(app, assistantService, pairingToken, trustGate);
app.use(remoteAuth(pairingToken));
registerAssistantRoutes(app, assistantService, pairingToken, undefined, trustGate);
app.use(express.json());
registerDesignRoutes(app);
registerWorkspaceRoutes(app);
for (const signal of ["SIGINT", "SIGTERM"] as const)
  process.once(signal, () => {
    // Canvas edits first: they may still be waiting for their save.
    void Promise.allSettled([closeDesignRooms(), assistantService.stop()]).finally(() => {
      assistantStore.close();
      process.exit(0);
    });
  });

// Phone hold-to-talk (juancode-3aq8.8): raw audio in, `{text}` out, via the same local
// whisper the Telegram bridge uses. Behind remoteAuth like every route.
const AUDIO_EXTS: Record<string, string> = {
  "audio/mp4": ".m4a",
  "audio/m4a": ".m4a",
  "audio/x-m4a": ".m4a",
  "audio/wav": ".wav",
  "audio/x-wav": ".wav",
  "audio/mpeg": ".mp3",
  "audio/ogg": ".ogg",
};
app.post(
  "/api/transcribe",
  express.raw({ type: "audio/*", limit: "25mb" }),
  async (req: Request, res: Response) => {
    const ext = AUDIO_EXTS[(req.headers["content-type"] ?? "").split(";")[0]!.trim()];
    if (!ext || !Buffer.isBuffer(req.body) || req.body.length === 0) {
      res.status(400).json({ error: "send the recording as a non-empty audio/* body" });
      return;
    }
    try {
      res.json({ text: await transcribeBytes(req.body, ext) });
    } catch (e) {
      sendErr(res, e);
    }
  },
);

app.get("/healthz", (_req: Request, res: Response) => {
  res.json({ ok: true, service: "oracle-mcp" });
});

// ── Phone web console ────────────────────────────────────────────────────────
// A browser UI (served at `/`) + REST endpoints, for clients that can't use a
// custom MCP connector. Same surface as the MCP tools; auth is remote-auth.ts,
// same as `/mcp`.

app.get("/", (_req: Request, res: Response) => {
  res.type("html").send(consoleHtml);
});

const sendErr = (res: Response, e: unknown) =>
  res.status(500).send(e instanceof Error ? e.message : String(e));

app.get("/api/issues", async (_req: Request, res: Response) => {
  try {
    res.json(await listIssues());
  } catch (e) {
    sendErr(res, e);
  }
});

app.post("/api/issues", async (req: Request, res: Response) => {
  try {
    const { title, description, type, priority } = req.body ?? {};
    if (typeof title !== "string" || !title.trim()) {
      res.status(400).send("title is required");
      return;
    }
    res.json(await createIssue({ title, description, type, priority }));
  } catch (e) {
    sendErr(res, e);
  }
});

app.get("/api/projects", async (_req: Request, res: Response) => {
  try {
    res.json(await listProjects());
  } catch (e) {
    sendErr(res, e);
  }
});

/** The `?path=` (and `?id=`) a project route needs, or a 400 when one is missing. */
function projectQuery(req: Request, res: Response, ...keys: string[]): string[] | null {
  const vals = keys.map((k) => req.query[k]);
  if (vals.some((v) => typeof v !== "string" || !v)) {
    res.status(400).send(`${keys.join(" and ")} required`);
    return null;
  }
  return vals as string[];
}

app.get("/api/projects/overview", async (req: Request, res: Response) => {
  const q = projectQuery(req, res, "path");
  if (!q) return;
  try {
    res.json(await projectOverview(q[0]!));
  } catch (e) {
    sendErr(res, e);
  }
});

app.get("/api/projects/issue", async (req: Request, res: Response) => {
  const q = projectQuery(req, res, "path", "id");
  if (!q) return;
  try {
    res.json(await projectIssue(q[0]!, q[1]!));
  } catch (e) {
    sendErr(res, e);
  }
});

app.get("/api/sessions", async (_req: Request, res: Response) => {
  try {
    // The phone console's list: the app's default load, not every row.
    res.json(await sessionsSnapshot("recent"));
  } catch (e) {
    sendErr(res, e);
  }
});

app.post("/api/sessions/delete", async (req: Request, res: Response) => {
  try {
    const id = (req.body ?? {}).id;
    if (typeof id !== "string" || !id) {
      res.status(400).send("id is required");
      return;
    }
    await deleteSession(id);
    res.json({ ok: true });
  } catch (e) {
    sendErr(res, e);
  }
});

// chain_ask for HTTP callers (juancode-8oa5.1): same function as the MCP tool. A
// refusal (no chain, no such session) is a 409 whose `error` is the sentence to show.
app.post("/api/chain/ask", async (req: Request, res: Response) => {
  const b = req.body ?? {};
  const str = (v: unknown) => (typeof v === "string" ? v.trim() : "");
  const options = Array.isArray(b.options) ? b.options.map(str) : [];
  if (
    !str(b.question) ||
    !str(b.recommended) ||
    !str(b.blocked) ||
    options.length < 2 ||
    options.length > 4 ||
    options.some((o: string) => !o)
  ) {
    res.status(400).send("question, 2-4 options, recommended and blocked are required");
    return;
  }
  try {
    const message = await askHuman({
      sessionId: str(b.sessionId) || undefined,
      question: str(b.question),
      options,
      recommended: str(b.recommended),
      blocked: str(b.blocked),
      requestId: str(b.requestId) || undefined,
      escalationOf: str(b.escalationOf) || undefined,
    });
    res.json({ ok: true, message });
  } catch (e) {
    res.status(409).json({ ok: false, error: e instanceof Error ? e.message : String(e) });
  }
});

// A loop's budget check (juancode-8oa5.12): tokens spent by the caller's chain and the
// chains nested under it. 409 when the session is in no chain.
app.get("/api/chain/tokens", async (req: Request, res: Response) => {
  const sessionId = typeof req.query.sessionId === "string" ? req.query.sessionId.trim() : "";
  if (!sessionId) {
    res.status(400).send("sessionId is required");
    return;
  }
  try {
    res.json({ ok: true, ...(await sessionChainTokens(defaultChainDeps(), sessionId)) });
  } catch (e) {
    res.status(409).json({ ok: false, error: e instanceof Error ? e.message : String(e) });
  }
});

// Hand a session off to a fresh one (juancode-u5q): the native row action's way in,
// and the same function the oracle_session_handoff tool runs. Blocks until the note is
// in and the successor is up, or the handoff refuses — a refusal is a 409 whose
// `error` is the sentence to show, since the caller asked for something reasonable.
app.post("/api/sessions/:id/handoff", async (req: Request, res: Response) => {
  try {
    const seconds = Number((req.body ?? {}).timeoutSeconds);
    const gone = new AbortController();
    res.on("close", () => gone.abort());
    const outcome = await handOffSession(String(req.params.id), undefined, {
      ...(Number.isFinite(seconds) && seconds > 0
        ? { timeoutMs: Math.min(seconds, 3600) * 1000 }
        : {}),
      signal: gone.signal,
    });
    if (!res.writableEnded) res.json({ ok: true, ...outcome });
  } catch (e) {
    if (e instanceof HandoffRefused) {
      if (!res.writableEnded) res.status(409).json({ ok: false, error: e.message });
      return;
    }
    sendErr(res, e);
  }
});

// The agent's own "my handoff note is written" (the curl in the note request). Wakes
// the handoff waiting for it, or finishes one whose waiter already gave up.
app.post("/api/sessions/:id/handoff/ready", async (req: Request, res: Response) => {
  try {
    const outcome = await handoffReady(String(req.params.id));
    res.json(outcome === "signalled" ? { ok: true } : { ok: true, ...outcome });
  } catch (e) {
    if (e instanceof HandoffRefused) {
      res.status(409).json({ ok: false, error: e.message });
      return;
    }
    sendErr(res, e);
  }
});

// Assistant chats' in-place compaction (queued/running/done/failed), by session id.
// The app polls it for the chat pane and the sidebar chat rows (juancode-ioxf).
app.get("/api/compaction", (_req: Request, res: Response) => {
  res.json(compactionStates());
});

// The auto-handoff threshold the chain graph marks on context meters; null when off.
app.get("/api/auto-handoff", (_req: Request, res: Response) => {
  res.json({ percent: autoHandoffPercent() });
});

// ── Heavy queue ──────────────────────────────────────────────────────────────
// The phone's view of the global `heavy` slot queue. The core owns the registry and
// pushes the whole queue, so the first GET subscribes and later ones read the frame
// the core has already sent — no polling of anything on disk from here.

app.get("/api/heavy", (_req: Request, res: Response) => {
  if (!supportsHeavyQueue()) {
    res.json({ supported: false, queue: null });
    return;
  }
  subscribeHeavyQueue();
  res.json({ supported: true, queue: heavyQueue() });
});

app.post("/api/heavy/priority", (req: Request, res: Response) => {
  const { pid, prio, front } = req.body ?? {};
  if (typeof pid !== "number") {
    res.status(400).send("pid is required");
    return;
  }
  const queue = heavyQueue();
  // `front: true` is "run this next" without the phone having to know the
  // arithmetic; an explicit `prio` wins when a caller has its own number.
  const target =
    typeof prio === "number" ? prio : front && queue ? heavyMoveToFrontPriority(queue) : null;
  if (target === null) {
    res.status(400).send("prio or front is required");
    return;
  }
  if (!heavySetPriority(pid, target)) {
    res.status(501).send("this core has no heavy queue");
    return;
  }
  res.json({ ok: true, prio: target });
});

app.post("/api/heavy/slots", (req: Request, res: Response) => {
  const slots = (req.body ?? {}).slots;
  if (typeof slots !== "number" || slots < 1) {
    res.status(400).send("slots must be a number >= 1");
    return;
  }
  if (!heavySetSlots(slots)) {
    res.status(501).send("this core has no heavy queue");
    return;
  }
  res.json({ ok: true });
});

app.post("/api/heavy/cancel", (req: Request, res: Response) => {
  const pid = (req.body ?? {}).pid;
  if (typeof pid !== "number") {
    res.status(400).send("pid is required");
    return;
  }
  if (!heavyCancel(pid)) {
    res.status(501).send("this core has no heavy queue");
    return;
  }
  res.json({ ok: true });
});

// Chain notes: agents post progress and read the user's requests (chain-notes.ts).
app.post("/api/chain-notes", async (req: Request, res: Response) => {
  const { chain, fromSessionId, text, kind, asHuman, attachments } = req.body ?? {};
  if (
    typeof text !== "string" ||
    (chain !== undefined && typeof chain !== "string") ||
    (fromSessionId !== undefined && typeof fromSessionId !== "string") ||
    (kind !== undefined && !CHAIN_NOTE_KINDS.includes(kind)) ||
    (attachments !== undefined && !Array.isArray(attachments))
  ) {
    res.status(400).json({
      ok: false,
      error: `text (string) is required; kind is ${CHAIN_NOTE_KINDS.join("|")}; attachments is [{kind, ref}]`,
    });
    return;
  }
  try {
    const { chain: c, note } = await postChainNote(defaultChainDeps(), {
      chain,
      fromSessionId,
      text,
      kind,
      asHuman: asHuman === true,
      attachments,
    });
    res.json({ ok: true, chain: c.id ?? c.slug, note });
  } catch (err) {
    res.status(400).json({ ok: false, error: err instanceof Error ? err.message : String(err) });
  }
});

app.get("/api/chain-notes", async (req: Request, res: Response) => {
  const chain = typeof req.query.chain === "string" ? req.query.chain : undefined;
  const fromSessionId =
    typeof req.query.fromSessionId === "string" ? req.query.fromSessionId : undefined;
  // text/plain stays the default; ?format=json (or Accept: application/json) opts into JSON.
  const json = req.query.format === "json" || req.accepts(["text/plain", "json"]) === "json";
  const kind = req.query.kind;
  if (kind !== undefined && !CHAIN_NOTE_KINDS.includes(kind as ChainNoteKind)) {
    const error = `kind is ${CHAIN_NOTE_KINDS.join("|")}`;
    if (json) res.status(400).json({ ok: false, error });
    else res.status(400).type("text/plain").send(error);
    return;
  }
  try {
    const target = { chain, fromSessionId };
    const k = kind as ChainNoteKind | undefined;
    if (json) res.json(await chainNotesJson(defaultChainDeps(), target, undefined, undefined, k));
    else
      res
        .type("text/plain")
        .send(await chainNotesFor(defaultChainDeps(), target, undefined, undefined, k));
  } catch (err) {
    const error = err instanceof Error ? err.message : String(err);
    if (json) res.status(400).json({ ok: false, error });
    else res.status(400).type("text/plain").send(error);
  }
});

app.post("/api/dispatch", async (req: Request, res: Response) => {
  try {
    const {
      project,
      prompt,
      provider,
      worktree,
      telegramChatId,
      ticket,
      idempotencyKey,
      force,
      fromSessionId,
      subscribe,
      model,
      taskType,
      checkout,
      role,
    } = req.body ?? {};
    if (typeof project !== "string" || typeof prompt !== "string" || !project || !prompt) {
      res.status(400).send("project and prompt are required");
      return;
    }
    if (
      (checkout !== undefined && !workspaceCheckoutSchema.safeParse(checkout).success) ||
      (model !== undefined && (typeof model !== "string" || !model.trim())) ||
      (taskType !== undefined && !isTaskType(taskType)) ||
      (provider !== undefined && !isDispatchProvider(provider)) ||
      (subscribe !== undefined && typeof subscribe !== "boolean") ||
      (role !== undefined && role !== null && !isRole(role))
    ) {
      res
        .status(400)
        .send(`Invalid provider, model, taskType (${TASK_TYPES.join(", ")}), subscribe, or role`);
      return;
    }
    const outcome = await dispatch({
      subscribe,
      role: isRole(role) ? role : null,
      model,
      taskType,
      project,
      prompt,
      provider,
      worktree: worktree === true,
      checkout: checkout === undefined ? undefined : workspaceCheckoutSchema.parse(checkout),
      // The originating Telegram chat, when the caller (the headless Oracle mid-
      // Telegram-turn) knows it — lifecycle pings then route back to that chat.
      telegramChatId: typeof telegramChatId === "number" ? telegramChatId : null,
      ticket: typeof ticket === "string" && ticket ? ticket : null,
      idempotencyKey: typeof idempotencyKey === "string" && idempotencyKey ? idempotencyKey : null,
      force: force === true,
      // Only as given: an HTTP caller is the phone, a script, or a session running the
      // dispatch skill (which passes its $CLAUDE_CODE_SESSION_ID), so nothing is
      // inferred — a given id is only resolved to the juancode session it names.
      fromSessionId:
        typeof fromSessionId === "string" && fromSessionId.trim()
          ? await resolveDispatchOrigin(fromSessionId)
          : null,
    });
    res.json({ ok: true, ...outcome });
  } catch (e) {
    // A ticket that already has a live session is a 409, not a 500: the caller
    // asked for something reasonable and the answer is "you already have one".
    if (e instanceof DispatchConflictError) {
      res.status(409).json({
        ok: false,
        error: e.message,
        ticket: e.ticket,
        conflictingDispatchId: e.conflictingDispatchId,
        conflictingSessionId: e.conflictingSessionId,
        advice:
          'Do not retry this as-is. Track the dispatch named above, or re-post with "force": true.',
      });
      return;
    }
    sendErr(res, e);
  }
});

// Phone alerts (juancode-3aq8.7): ntfy topic + per-session bell, plus the two
// facts the Mac app reports (away = locked/display asleep, kept by presence.ts;
// driven = typed from the phone).
const phoneAlerts = new PhoneAlerts();
app.get("/api/phone-alerts", (_req: Request, res: Response) => {
  res.json(phoneAlerts.state());
});
app.put("/api/phone-alerts/sessions/:id", (req: Request, res: Response) => {
  if (typeof req.body?.enabled !== "boolean") {
    res.status(400).json({ error: "enabled must be a boolean" });
    return;
  }
  phoneAlerts.setEnabled(String(req.params.id), req.body.enabled);
  res.json(phoneAlerts.state());
});
app.post("/api/phone-alerts/presence", (req: Request, res: Response) => {
  presence.reportFromApp(req.body?.away === true);
  res.json({ ok: true });
});
// The router's open items, for Mac banners and their withdrawal (juancode-spvz.4).
app.get("/api/notifications", (_req: Request, res: Response) => {
  res.json({ items: notifyRouter.openItems() });
});
// The Today feed (juancode-la7e): everything routed, until the owner clears it. Clearing
// resolves the item, so it never escalates to Telegram. `ids` absent = clear all.
app.get("/api/notifications/feed", (_req: Request, res: Response) => {
  res.json({ items: notifyRouter.feedItems() });
});
app.post("/api/notifications/feed/clear", async (req: Request, res: Response) => {
  const ids: unknown = req.body?.ids;
  if (ids !== undefined && !(Array.isArray(ids) && ids.every((i) => typeof i === "string"))) {
    res.status(400).json({ error: "ids must be an array of strings" });
    return;
  }
  res.json({ cleared: (await notifyRouter.dismiss(ids as string[] | undefined)).length });
});
// Turns one feed row into a Today card (proposed, so it shows in Today with Do it / Done)
// and clears the row. `title` lets the app name the session the row is about.
app.post("/api/notifications/feed/:id/task", async (req: Request, res: Response) => {
  const id = String(req.params.id);
  const entry = notifyRouter.feedItems().find((e) => e.id === id);
  if (!entry) {
    res.status(404).json({ error: "no such feed item" });
    return;
  }
  const title =
    typeof req.body?.title === "string" && req.body.title.trim()
      ? req.body.title.trim()
      : entry.title;
  try {
    // A notify_owner row already has its card (matter:…): triage that one, never a copy.
    const matter = entry.key.startsWith("owner:")
      ? assistantStore.getItem(entry.key.slice(6))
      : null;
    if (matter && ["proposed", "snoozed", "accepted", "dispatched"].includes(matter.state)) {
      await assistantService.mutate({
        version: 1,
        key: randomUUID(),
        type: "item",
        itemId: matter.id,
        action: "task",
      });
      await notifyRouter.dismiss([id]);
      res.json({ itemId: matter.id });
      return;
    }
    assistantStore.putItem({
      version: 1,
      id: `feed:${id}`,
      assistantId: assistantService.assistantId,
      kind: "suggestion",
      state: "proposed",
      sourceRefs: [],
      whyNow: entry.title,
      title,
      body: entry.body,
      dueAt: null,
      triagedAt: new Date().toISOString(),
    });
    await notifyRouter.dismiss([id]);
    res.json({ itemId: `feed:${id}` });
  } catch (e) {
    sendErr(res, e);
  }
});
app.post("/api/phone-alerts/driven", (req: Request, res: Response) => {
  if (typeof req.body?.sessionId === "string") phoneAlerts.markDriven(req.body.sessionId);
  res.json({ ok: true });
});

// Durable subscriptions are also available to CLI skills over local HTTP.
const subscriptionInput = z.object({
  subscriber: z.string().min(1),
  targetType: z.enum(["session", "dispatch"]),
  targetId: z.string().min(1),
  ...notificationFilterSchema,
});
app.post("/api/session-subscriptions", async (req: Request, res: Response) => {
  const parsed = subscriptionInput.safeParse(req.body);
  if (!parsed.success) {
    res.status(400).json({ error: parsed.error.message });
    return;
  }
  try {
    res.json(await subscribeToSessionNotifications(parsed.data));
  } catch (e) {
    sendErr(res, e);
  }
});
app.get("/api/session-subscriptions", async (req: Request, res: Response) => {
  try {
    const subscriber =
      typeof req.query.subscriber === "string"
        ? await notificationSubscriber(req.query.subscriber)
        : undefined;
    res.json(await sessionNotifications().list(subscriber));
  } catch (e) {
    sendErr(res, e);
  }
});
app.delete("/api/session-subscriptions/:id", async (req: Request, res: Response) => {
  try {
    res.json({ removed: await sessionNotifications().unsubscribe(String(req.params.id)) });
  } catch (e) {
    sendErr(res, e);
  }
});
app.get("/api/session-notifications/:subscriber", async (req: Request, res: Response) => {
  try {
    res.json(
      await sessionNotifications().inbox(
        await notificationSubscriber(String(req.params.subscriber)),
      ),
    );
  } catch (e) {
    sendErr(res, e);
  }
});

// Recent dispatches with their durable outcomes + current session state, newest
// first — the console/Oracle's answer to "what happened to my dispatches".
// `?trigger=1` narrows it to the ones a cron schedule or GitHub label started.
app.get("/api/dispatches", async (req: Request, res: Response) => {
  try {
    if (req.query.scope === "workspace") {
      const statuses = await listWorkspaceDispatchStatuses();
      res.setHeader("X-Juancode-Dispatch-Scope", "workspace");
      res.json(statuses);
      return;
    }
    const limit = Number(req.query.limit);
    const all = await listDispatchStatuses(Number.isInteger(limit) && limit > 0 ? limit : 50);
    res.json(req.query.trigger === "1" ? all.filter((d) => d.request?.trigger) : all);
  } catch (e) {
    sendErr(res, e);
  }
});

// Block until a dispatched agent stops (asks for input, settles idle, exits) or its
// start fails, up to `?timeout=` seconds (default 600, max 3600). Meant to be run in
// the background by the dispatching session, which is then woken once instead of
// polling /api/dispatches turn after turn.
app.get("/api/dispatches/:id/wait", async (req: Request, res: Response) => {
  try {
    const seconds = Number(req.query.timeout);
    const timeoutMs =
      (Number.isFinite(seconds) && seconds > 0 ? Math.min(seconds, 3600) : 600) * 1000;
    const id = String(req.params.id);
    const gone = new AbortController();
    res.on("close", () => gone.abort());
    const result = await waitForDispatch(id, timeoutMs, {
      getStatus: (d) => getDispatchStatus(d),
      activity: sessionActivity,
      subscribe: onSessionEvent,
      signal: gone.signal,
    });
    if (!res.writableEnded && !gone.signal.aborted) res.json(result);
  } catch (e) {
    sendErr(res, e);
  }
});

// The trigger table as the sidecar currently reads it, plus each schedule's last
// fire. Read-only: the config is a hand-edited file, and this is how you check the
// sidecar agrees with what you wrote (`problems` lists anything it dropped).
app.get("/api/triggers", async (_req: Request, res: Response) => {
  try {
    const config = await readTriggerConfig();
    const state = await readScheduleState();
    res.json({
      configFile: triggerConfigFile(),
      stateFile: triggerStateFile(),
      killSwitch: triggersDisabledByEnv(),
      enabled: config.enabled && !triggersDisabledByEnv(),
      allowedProjects: config.allowedProjects,
      repos: config.repos,
      schedules: config.schedules.map((s) => ({ ...s, last: state[s.id] ?? null })),
      labels: config.labels,
      problems: config.problems,
    });
  } catch (e) {
    sendErr(res, e);
  }
});

app.post("/api/ask", async (req: Request, res: Response) => {
  try {
    const text = (req.body ?? {}).text;
    if (typeof text !== "string" || !text.trim()) {
      res.status(400).send("text is required");
      return;
    }
    await appendAsk(text);
    res.json({ ok: true });
  } catch (e) {
    sendErr(res, e);
  }
});

// Observe / unobserve a session for Telegram alerts (juancode-nez), so the phone
// console can toggle the same subscription the MCP tool / Telegram /observe do.
app.post("/api/observe", async (req: Request, res: Response) => {
  try {
    const sessionId = (req.body ?? {}).sessionId;
    if (typeof sessionId !== "string" || !sessionId) {
      res.status(400).send("sessionId is required");
      return;
    }
    const outcome = await observeSessionForOracle(sessionId);
    res.json({ ok: true, message: observeMessage(outcome), ...outcome });
  } catch (e) {
    sendErr(res, e);
  }
});

// Push a one-off Telegram notification about a session and set up reply-routing
// for it, without waiting for a native state transition (juancode-nez follow-up:
// Oracle deciding, mid-turn, that this is worth a ping now).
app.post("/api/notify", async (req: Request, res: Response) => {
  try {
    const { sessionId, text } = req.body ?? {};
    if (typeof sessionId !== "string" || !sessionId) {
      res.status(400).send("sessionId is required");
      return;
    }
    if (typeof text !== "string" || !text.trim()) {
      res.status(400).send("text is required");
      return;
    }
    const { chatIds, title, routed } = await notifyOracleText(sessionId, text);
    res.json({ ok: true, chatIds, title, ...(routed ? { routed } : {}) });
  } catch (e) {
    sendErr(res, e);
  }
});

app.post("/api/unobserve", async (req: Request, res: Response) => {
  try {
    const sessionId = (req.body ?? {}).sessionId;
    if (typeof sessionId !== "string" || !sessionId) {
      res.status(400).send("sessionId is required");
      return;
    }
    const outcome = await unobserveSessionForOracle(sessionId);
    res.json({ ok: true, message: unobserveMessage(outcome), ...outcome });
  } catch (e) {
    sendErr(res, e);
  }
});

app.post("/api/chat", async (req: Request, res: Response) => {
  try {
    const { text, sessionId } = req.body ?? {};
    if (typeof text !== "string" || !text.trim()) {
      res.status(400).send("text is required");
      return;
    }
    res.json(await oracleChat(text, typeof sessionId === "string" ? sessionId : null));
  } catch (e) {
    sendErr(res, e);
  }
});

// Live chat over Server-Sent Events: the console POSTs here and reads the Oracle's
// reply as it streams (`event: delta`), then a terminal `event: done` carrying the
// (possibly new) session id. The console falls back to the blocking /api/chat above
// when SSE is unavailable (old browser, or a proxy that buffers the stream). Auth is
// the same as every other route.
app.post("/api/chat/stream", async (req: Request, res: Response) => {
  const { text, sessionId, provider } = req.body ?? {};
  if (typeof text !== "string" || !text.trim()) {
    res.status(400).send("text is required");
    return;
  }
  res.writeHead(200, {
    "Content-Type": "text/event-stream; charset=utf-8",
    "Cache-Control": "no-cache, no-transform",
    Connection: "keep-alive",
    // Disable proxy buffering (nginx/cloudflared) so deltas reach the phone live.
    "X-Accel-Buffering": "no",
  });
  // An initial comment opens the stream promptly through intermediaries.
  res.write(": open\n\n");
  const sse = (event: string, data: unknown) => {
    res.write(`event: ${event}\ndata: ${JSON.stringify(data)}\n\n`);
  };
  // Abort the underlying `claude` child if the phone navigates away mid-turn.
  const ac = new AbortController();
  res.on("close", () => ac.abort());
  try {
    const sid = typeof sessionId === "string" ? sessionId : null;
    const onDelta = (chunk: string) => sse("delta", { text: chunk });
    const done =
      provider === "codex"
        ? await codexChatStream(text, sid, onDelta)
        : await oracleChatStream(text, sid, onDelta, ac.signal);
    sse("done", { sessionId: done.sessionId, isError: done.isError });
  } catch (e) {
    sse("error", { message: e instanceof Error ? e.message : String(e) });
  } finally {
    res.end();
  }
});

// Read-only live view of a session's screen, streamed as SSE. Frames arrive over
// the sidecar's shared native WS (subscribeScreen row-diffs) and go out as
// pre-rendered row HTML: a full grid on connect, then only changed rows. The
// console never sends resize — it renders at the pty's own geometry, so watching
// from the phone can't destabilize the desktop terminal. Same anti-buffering
// headers as /api/chat/stream so frames reach the phone live through the tunnel.
app.get("/api/sessions/:id/screen", (req: Request, res: Response) => {
  const sessionId = typeof req.params.id === "string" ? req.params.id : "";
  if (!sessionId) {
    res.status(400).send("session id is required");
    return;
  }
  res.writeHead(200, {
    "Content-Type": "text/event-stream; charset=utf-8",
    "Cache-Control": "no-cache, no-transform",
    Connection: "keep-alive",
    "X-Accel-Buffering": "no",
  });
  res.write(": open\n\n");
  const send = (patch: ScreenPatch) => {
    res.write(`event: screen\ndata: ${JSON.stringify(patch)}\n\n`);
  };
  const release = openScreenStream(sessionId, send);
  // Periodic comment keeps the tunnel from idling the stream out between frames.
  const heartbeat = setInterval(() => res.write(": hb\n\n"), 25_000);
  res.on("close", () => {
    clearInterval(heartbeat);
    release();
  });
});

// Accept an image/audio file's raw bytes from the phone composer, persist them, and
// return the absolute path. The Oracle runs `claude -p` on this same Mac with
// --dangerously-skip-permissions, so a saved path inlined into the chat message is
// read by claude directly — mirrors apps/server's /api/uploads + the apps/web flow.
// `express.raw` handles any content type for this route only; the global json parser
// leaves non-json bodies untouched.
app.post("/api/uploads", express.raw({ type: () => true, limit: "100mb" }), (req, res) => {
  const body = req.body as Buffer;
  if (!Buffer.isBuffer(body) || body.length === 0) {
    res.status(400).json({ error: "empty upload" });
    return;
  }
  const name = safeUploadName(typeof req.query.name === "string" ? req.query.name : "");
  try {
    mkdirSync(UPLOAD_DIR, { recursive: true });
    const path = join(UPLOAD_DIR, `${randomUUID().slice(0, 8)}-${name}`);
    writeFileSync(path, body);
    res.json({ path });
  } catch (err) {
    res.status(500).json({ error: err instanceof Error ? err.message : String(err) });
  }
});

// Deliver a typed reply from the phone into a live session's pty (answers the
// agent's question / decision). Goes over the native server's WS `input`, so the
// native app must be running. See oracle.ts deliverReply for the submit framing.
app.post("/api/reply", async (req: Request, res: Response) => {
  try {
    const { sessionId, text } = req.body ?? {};
    if (typeof sessionId !== "string" || !sessionId) {
      res.status(400).send("sessionId is required");
      return;
    }
    if (typeof text !== "string" || !text.trim()) {
      res.status(400).send("text is required");
      return;
    }
    const list = await sessionsSnapshot().then(parseSessionList, () => undefined);
    if (list && notRunning(list.find((s) => s.id === sessionId) ?? null)) {
      res.status(409).send("Not sent: the session is not running. Resume it, then send again.");
      return;
    }
    await deliverReply(sessionId, text);
    res.json({ ok: true });
  } catch (e) {
    sendErr(res, e);
  }
});

// Send named control keys into a live session's pty (juancode-uigs) — Esc, Ctrl-C, an
// arrow. Separate from /api/reply because that path bracketed-pastes its text, and a
// paste is literal by definition: this is the route that can interrupt a runaway agent
// or answer a permission prompt, which claude drives with arrows + Enter. Accepts
// `keys: string[]` (or a single `key`); an unknown name is a 400 naming the vocabulary
// rather than text typed into the agent's prompt box.
app.post("/api/keys", async (req: Request, res: Response) => {
  try {
    const body = req.body ?? {};
    const sessionId = body.sessionId;
    if (typeof sessionId !== "string" || !sessionId) {
      res.status(400).send("sessionId is required");
      return;
    }
    const raw: unknown[] = Array.isArray(body.keys) ? body.keys : [body.key];
    const keys = raw.filter((k): k is string => typeof k === "string" && k.trim().length > 0);
    if (keys.length === 0) {
      res.status(400).send("keys (a non-empty string array) or key is required");
      return;
    }
    const bad = unknownKey(keys);
    if (bad !== null) {
      res.status(400).send(unknownKeyMessage(bad));
      return;
    }
    await sendKeys(sessionId, keys);
    res.json({ ok: true });
  } catch (e) {
    sendErr(res, e);
  }
});

// Queue one or more messages to a session (juancode-r82). Accepts `messages: string[]`
// (or a single `text`) and an optional `telegramChatId` owed the answers. Answers ok
// only once the daemon shows them in its in-memory queue, with what happens next.
app.post("/api/queue", async (req: Request, res: Response) => {
  try {
    const body = req.body ?? {};
    const sessionId = body.sessionId;
    if (typeof sessionId !== "string" || !sessionId) {
      res.status(400).send("sessionId is required");
      return;
    }
    const raw: unknown[] = Array.isArray(body.messages) ? body.messages : [body.text];
    const messages = raw.filter((m): m is string => typeof m === "string" && m.trim().length > 0);
    if (messages.length === 0) {
      res.status(400).send("messages (a non-empty string array) or text is required");
      return;
    }
    const chat = typeof body.telegramChatId === "number" ? body.telegramChatId : undefined;
    res.json({ ok: true, ...(await queueForSession(sessionId, messages, chat)) });
  } catch (e) {
    sendErr(res, e);
  }
});

// Past phone-chat sessions, so the console can list + continue any of them. Continuity
// is `claude --resume` under the hood; we persist only the session record, no transcript.
app.get("/api/chat/sessions", async (_req: Request, res: Response) => {
  try {
    res.json(await listChatSessions());
  } catch (e) {
    sendErr(res, e);
  }
});

app.post("/api/chat/sessions/delete", async (req: Request, res: Response) => {
  try {
    const id = (req.body ?? {}).id;
    if (typeof id !== "string" || !id) {
      res.status(400).send("id is required");
      return;
    }
    await removeChatSession(id);
    res.json({ ok: true });
  } catch (e) {
    sendErr(res, e);
  }
});

// Legacy: clears the pre-multi-session single-session pointer. The console now starts a
// fresh thread client-side (send with no sessionId) rather than calling this.
app.post("/api/chat/reset", async (_req: Request, res: Response) => {
  try {
    await resetChat();
    res.json({ ok: true });
  } catch (e) {
    sendErr(res, e);
  }
});

// ── PWA install assets ───────────────────────────────────────────────────────
// The phone console can be added to the home screen and launched standalone.
// Notifications are handled over Telegram — no service worker or Web Push here.

app.get("/manifest.webmanifest", (_req: Request, res: Response) => {
  res.type("application/manifest+json").json(webManifest);
});

const sendIcon = (_req: Request, res: Response) => {
  res.type("image/png").send(iconPng());
};
app.get("/icon-192.png", sendIcon);
app.get("/icon-512.png", sendIcon);

// Stateless MCP: a new server + transport per request, no session to retain.
app.post("/mcp", async (req: Request, res: Response) => {
  const server = buildServer();
  const transport = new StreamableHTTPServerTransport({ sessionIdGenerator: undefined });
  res.on("close", () => {
    void transport.close();
    void server.close();
  });
  await server.connect(transport);
  await transport.handleRequest(req, res, req.body);
});

// In stateless mode there's no server-initiated stream or session to GET/DELETE.
const methodNotAllowed = (_req: Request, res: Response) => {
  res.status(405).json({
    jsonrpc: "2.0",
    error: { code: -32000, message: "Method not allowed (stateless server)." },
    id: null,
  });
};
app.get("/mcp", methodNotAllowed);
app.delete("/mcp", methodNotAllowed);

const port = Number(process.env.ORACLE_MCP_PORT ?? 4281);
const host = process.env.ORACLE_MCP_HOST ?? "127.0.0.1";
const server = app.listen(port, host, (error?: Error) => {
  // Express 5 hands a bind failure (EADDRINUSE...) to this callback; without the check
  // we logged "listening" and ran on with no port.
  if (error) {
    console.error(`oracle-mcp failed to listen on ${host}:${port}:`, error);
    process.exit(1);
  }
  console.log(`oracle-mcp listening on http://${host}:${port}/mcp`);
  // Watch the native backend over WS and fan session activity out to subscribers
  // (the Telegram bridge). Owns the single long-lived client socket.
  assistantService.start();
  startAutoHandoff();
  const notifications = sessionNotifications();
  const report = (error: unknown) => console.warn("session notifications:", error);
  onSessionEvent((event) => {
    void notifications.publish(event).catch(report);
    void phoneAlerts.onEvent(event);
  });
  onSessionExit((event) => {
    void notifications.publish(event).catch(report);
  });
  onSessionStuck((ev) => {
    if (ev.kind === "undelivered")
      void notifications.undelivered(ev.sessionId, ev.advice).catch(report);
  });
  onSessionDeleted((id) => {
    void notifications.forgetSession(id).catch(report);
  });
  startStallWatchdog(
    () => notifications.list(),
    (subscriptionId, sessionId, text) =>
      notifications.raise(subscriptionId, sessionId, "stalled", text),
  );
  startLoopWakeupCron(notifications);
  const recover = async () => {
    // Replays only queue outbox rows; the one flush at the end reuses the snapshot
    // below instead of listing every session once per replayed exit.
    const quiet = { flush: false };
    // Whatever got queued still goes out if a step below throws; undefined lists anew.
    let raw: unknown;
    try {
      // A dispatch can fail while the sidecar is down; replay durable outcomes.
      for (const result of await readDispatchResults()) {
        if (!result.ok && result.dispatchId)
          await notifications.publish(
            {
              sessionId: result.sessionId ?? "",
              dispatchId: result.dispatchId,
              state: "failed",
              notify: true,
              error: result.error ?? "Dispatch failed",
            },
            quiet,
          );
      }
      // The one reconnect snapshot also covers processes that exited offline.
      raw = await listSessions();
      const sessions = parseSessionStates(raw);
      for (const session of sessions) {
        if (session.status === "exited")
          await notifications.publish(
            {
              sessionId: session.id,
              ...(session.dispatchId ? { dispatchId: session.dispatchId } : {}),
              state: "exited",
              notify: true,
            },
            quiet,
          );
      }
      // Sessions deleted while the sidecar was down; an empty list proves nothing.
      const known = new Set(sessions.map((s) => s.id));
      if (known.size)
        for (const row of await notifications.list())
          if (row.targetType === "session" && !known.has(row.targetId))
            await notifications.forgetSession(row.targetId);
    } finally {
      await notifications.retry(raw === undefined ? undefined : sessionLiveness(raw));
    }
  };
  onNativeConnection(() => {
    void recover().catch(report);
  });
  startDispatchResultsWatcher((result) => {
    if (!result.ok && result.dispatchId)
      void notifications
        .publish({
          sessionId: result.sessionId ?? "",
          dispatchId: result.dispatchId,
          state: "failed",
          notify: true,
          error: result.error ?? "Dispatch failed",
        })
        .catch(report);
  });
  startActivityListener();
  // Have the chain book in hand before the first chain_* tool or /chains asks.
  watchChains();
  // Telegram bridge (juancode-c6y): if TELEGRAM_BOT_TOKEN is set, long-poll Telegram
  // and route messages through the same Oracle backend as the browser chat.
  startTelegramBridge();
  // Relay durable dispatch outcomes (failures + queued-dispatch starts) to Telegram,
  // so a dispatch rejected on the Mac is visible to whoever asked for it.
  startDispatchResultRelay();
  // Cron-scheduled dispatches (juancode-chhr). Reads its table fresh every tick,
  // so an empty/absent oracle-triggers.json just means nothing fires.
  startScheduleTriggers();
});
serveDesignRooms(server, pairingToken);
