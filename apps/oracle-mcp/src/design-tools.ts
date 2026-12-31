import type { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import type { Express, Request, Response } from "express";
import { stat } from "node:fs/promises";
import { basename, resolve } from "node:path";
import { z } from "zod";
import {
  ArchitectureRefused,
  listArchitectureDocs,
  listArchitectureViews,
} from "./architecture.ts";
import { registerArchitectureCheckTool } from "./architecture-check.ts";
import type { OwnerNotify } from "./assistant-service.ts";
import {
  addFrameComment,
  callDesignTool,
  DesignNotFound,
  designTools,
  designToolSchema,
  contentHash,
  listDesignDocs,
  listFrameComments,
  listFrames,
  renderFrame,
  stopDesignAgent,
  updateFrameComment,
} from "./design.ts";
import {
  ChatError,
  getChat,
  lastEditSession,
  markDelivery,
  replyTurn,
  saveDraft,
  sendTurn,
  watchDesignEdits,
} from "./design-chat.ts";
import { handoffInFlight } from "./session-handoff.ts";
import { registerDesignEventRoute } from "./design-events.ts";
import { registerCanvasRoutes } from "./design-room-socket.ts";
import {
  docRecipient,
  docSession,
  docSessions,
  sessionDocs,
  linkDocSession,
} from "./design-sessions.ts";
import { resolveDispatchOrigin } from "./dispatch-origin.ts";
import { onSessionEvent, onSessionExit } from "./native-events.ts";
import { sessionsSnapshot } from "./oracle.ts";
import { parseSessionList } from "./telegram-format.ts";
import { fail, ok, tool } from "./tool-result.ts";

// Core has ~110 tools; registering each would put every schema in every oracle session's
// context. Agents discover them with design_tools and run them through design_call instead.
// Design replies and questions stay in the Design chat and comment threads.
export function registerDesignTools(server: McpServer, _notify?: OwnerNotify): void {
  registerChatReplyTool(server);
  registerArchitectureCheckTool(server);
  server.registerTool(
    "design_docs",
    {
      title: "List a project's design docs",
      description:
        "List the .fig design docs a project keeps under <project>/designs/ (recursive). Returns {path, name}[]; pass a path to design_frames / design_call.",
      inputSchema: { project: z.string().min(1).describe("Absolute project path") },
      annotations: { readOnlyHint: true },
    },
    tool(async ({ project }) => ok(JSON.stringify(await listDesignDocs(project)))),
  );
  server.registerTool(
    "design_frames",
    {
      title: "List pages and frames of a design doc",
      description:
        "Pages of a .fig doc with their top-level frames (id, name, width, height). Opens the doc headless on first use (a few seconds).",
      inputSchema: { path: z.string().min(1).describe("Absolute path of the .fig file") },
      annotations: { readOnlyHint: true },
    },
    tool(async ({ path }) => ok(JSON.stringify(await listFrames(path)))),
  );
  server.registerTool(
    "design_comments",
    {
      title: "List a frame's comment threads with their regions",
      description:
        "A frame's comment threads, resolved ones too: text, replies, and the region the commenter drew (frame-local points; width and height 0 for a pin) with the layer ids inside it (nodeIds). Prefer this to design_call list_comments, which shows only the point anchor. Get the frame id from design_frames; reply with design_call reply_to_comment / resolve_comment.",
      inputSchema: {
        path: z.string().min(1).describe("Absolute path of the .fig file"),
        frame: z.string().min(1).describe("Frame id from design_frames"),
      },
      annotations: { readOnlyHint: true },
    },
    tool(async ({ path, frame }) => ok(JSON.stringify(await listFrameComments(path, frame)))),
  );
  server.registerTool(
    "design_tools",
    {
      title: "List OpenPencil design tools",
      description:
        'Without name: every design tool (name, mutates, description) runnable with design_call. With name: that tool\'s input JSON Schema. Start with get_page_tree, describe, get_jsx; edit with update_node / set_* / render; export_image returns a PNG. States of one screen (default/hover, before/after, now/proposed) go in one top-level Section, or are named "Screen / State", so the juancode Designs panel shows them as one screen with switchable states.',
      inputSchema: { name: z.string().optional() },
      annotations: { readOnlyHint: true },
    },
    tool(async ({ name }) =>
      ok(
        JSON.stringify(
          name
            ? await designToolSchema(name)
            : (await designTools()).map((t) => ({
                name: t.name,
                mutates: t.mutates,
                description: t.description,
              })),
        ),
      ),
    ),
  );
  server.registerTool(
    "design_call",
    {
      title: "Run an OpenPencil design tool on a doc",
      description:
        "Run one design tool (see design_tools) against the doc at path. Every session and the juancode app share one in-memory copy per file; a tool that mutates saves the .fig back to disk atomically. Network tools are not offered.",
      inputSchema: {
        path: z.string().min(1).describe("Absolute path of the .fig file"),
        tool: z.string().min(1).describe("Tool name from design_tools"),
        args: z.record(z.unknown()).optional().describe("The tool's input object"),
        fromSessionId: z
          .string()
          .optional()
          .describe(
            "Your own session id ($CLAUDE_CODE_SESSION_ID in a Claude Code shell, or a juancode session id). Pass it on every call: the juancode Designs viewer links the doc you edit to your session, sends you the owner's comments on it, and shows your cursor on the live canvas.",
          ),
        pins: z
          .array(z.string().min(1))
          .optional()
          .describe(
            "Design chat pins (comment ids) this call addresses, from the chat turn's prompt; links the edit to them in the owner's chat.",
          ),
      },
    },
    async ({ path, tool: name, args, fromSessionId, pins }) => {
      let result: unknown;
      try {
        const sessionId = fromSessionId?.trim()
          ? ((await resolveDispatchOrigin(fromSessionId).catch(() => null)) ?? undefined)
          : undefined;
        const who = sessionId ? await sessionTitle(sessionId) : undefined;
        result = await callDesignTool(path, name, args ?? {}, { sessionId, who, pins });
        // Only an edit links the doc: an agent reading another doc for reference must not
        // become the one its comments go to.
        const edits = (await designTools()).find((t) => t.name === name)?.mutates;
        if (edits && sessionId) {
          linkDocSession(
            resolve(path),
            sessionId,
            false,
            docSession(path) ? undefined : await lastEditSession(path),
          );
        }
      } catch (e) {
        return fail(e instanceof Error ? e.message : String(e));
      }
      const r = result as { base64?: unknown; mimeType?: unknown } | null;
      if (r && typeof r.base64 === "string" && typeof r.mimeType === "string") {
        const { base64, ...meta } = r;
        return {
          content: [
            { type: "image" as const, data: base64, mimeType: r.mimeType },
            { type: "text" as const, text: JSON.stringify(meta) },
          ],
        };
      }
      return ok(JSON.stringify(result ?? null));
    },
  );
}

/** The name on the agent's cursor, as juancode lists its session. */
async function sessionTitle(id: string): Promise<string | undefined> {
  const rows = await sessionsSnapshot().catch(() => []);
  return parseSessionList(rows).find((s) => s.id === id)?.title;
}

/** Save the reply and question pins in Design, alongside design_call. */
function registerChatReplyTool(server: McpServer): void {
  server.registerTool(
    "design_chat_reply",
    {
      title: "Answer a design chat turn",
      description:
        "Finish a design chat turn the owner sent from the juancode Designs panel: your reply text and, per pin, addressed (its comment gets your note as a reply and is resolved) or question (the note is your question; the comment stays open). Call once per turn, after the design_call edits.",
      inputSchema: {
        path: z.string().min(1).describe("The doc the prompt names (.fig or model.c4)"),
        turn: z.number().int().positive().describe("The turn number from the prompt"),
        text: z.string().trim().min(1).describe("What you changed, for the owner"),
        pins: z
          .array(
            z.object({
              id: z.string().min(1).describe("The pin's comment id (or P1, P2… as in the prompt)"),
              status: z.enum(["addressed", "question"]),
              note: z.string().optional(),
            }),
          )
          .default([]),
        fromSessionId: z.string().optional().describe("Your own session id, as on design_call"),
      },
    },
    tool(async ({ path, turn, text, pins, fromSessionId }) => {
      const sessionId = fromSessionId?.trim()
        ? ((await resolveDispatchOrigin(fromSessionId).catch(() => null)) ?? undefined)
        : undefined;
      const entry = await replyTurn(path, { turn, text, pins, sessionId });
      return ok(JSON.stringify(entry));
    }),
  );
}

const NewComment = z.object({
  path: z.string().min(1),
  frame: z.string().min(1),
  region: z.object({
    x: z.number().finite(),
    y: z.number().finite(),
    width: z.number().finite().min(0),
    height: z.number().finite().min(0),
  }),
  text: z.string().trim().min(1),
});

const RegionSchema = z.object({
  x: z.number().finite(),
  y: z.number().finite(),
  width: z.number().finite().min(0),
  height: z.number().finite().min(0),
});

const ChatDraft = z.object({
  path: z.string().min(1),
  id: z.string().min(1).optional(),
  text: z.string().default(""),
  to: z.string().min(1).optional(),
  pins: z
    .array(
      z.object({
        key: z.string().min(1),
        frameId: z.string().min(1),
        region: RegionSchema,
        text: z.string().default(""),
        commentId: z.string().min(1).optional(),
        // The layers the owner selected; without them, those under the region.
        nodeIds: z.array(z.string().min(1)).optional(),
      }),
    )
    .default([]),
});

const ChatSend = z.object({
  path: z.string().min(1),
  draftId: z.string().min(1),
  to: z.string().min(1),
});

const DocLink = z.object({
  path: z.string().min(1),
  sessionId: z.string().min(1),
});

const ChatDelivery = z.object({
  path: z.string().min(1),
  turn: z.number().int().positive(),
  ok: z.boolean(),
  reason: z.string().optional(),
});

const FrameDelete = z.object({
  path: z.string().min(1),
  ids: z.array(z.string().min(1)).min(1),
});

const CommentUpdate = z.object({
  path: z.string().min(1),
  id: z.string().min(1),
  reply: z.string().trim().min(1).optional(),
  resolved: z.boolean().optional(),
});

function q(req: Request, key: string): string | null {
  const v = req.query[key];
  return typeof v === "string" && v ? v : null;
}

function designErr(res: Response, e: unknown): void {
  const msg = e instanceof Error ? e.message : String(e);
  if (e instanceof ChatError) return void res.status(400).json({ error: msg });
  const notFound = e instanceof DesignNotFound || (e as { code?: string })?.code === "ENOENT";
  const refused = e instanceof ArchitectureRefused || /not a \.fig/.test(msg);
  res.status(notFound ? 404 : refused ? 400 : 500).json({ error: msg });
}

/** The Architecture tab's topics, listed beside the `.fig` docs and told apart by `kind`. */
async function architectureEntries(project: string) {
  const docs = await Promise.all(
    (await listArchitectureDocs(resolve(project))).map(async (d) => {
      const st = await stat(d.path).catch(() => null);
      if (!st) return [];
      const hash = await contentHash(d.path, st);
      return [{ ...d, kind: "architecture", mtimeMs: st.mtimeMs, contentHash: hash }];
    }),
  );
  return docs.flat();
}

/** Routes the native Designs panel reads (juancode-st5u.3). Behind remoteAuth like the rest. */
export function registerDesignRoutes(app: Express): void {
  registerDesignEventRoute(app);
  registerCanvasRoutes(app);
  watchDesignEdits();
  onSessionEvent((e) => e.state !== "busy" && stopDesignAgent(e.sessionId));
  onSessionExit((e) => stopDesignAgent(e.sessionId));
  // The design chat (juancode-r9e3.4).
  app.get("/api/designs/chat", async (req, res) => {
    const path = q(req, "path");
    if (!path) return void res.status(400).json({ error: "path required" });
    try {
      res.json(await getChat(path));
    } catch (e) {
      designErr(res, e);
    }
  });
  app.post("/api/designs/chat/draft", async (req, res) => {
    const body = ChatDraft.safeParse(req.body);
    if (!body.success) return void res.status(400).json({ error: body.error.message });
    const { path, ...draft } = body.data;
    try {
      res.json(await saveDraft(path, draft));
    } catch (e) {
      designErr(res, e);
    }
  });
  app.post("/api/designs/chat/send", async (req, res) => {
    const body = ChatSend.safeParse(req.body);
    if (!body.success) return void res.status(400).json({ error: body.error.message });
    // It would reach a session that is about to sleep. The draft stays for its successor.
    if (handoffInFlight(body.data.to)) {
      return void res
        .status(409)
        .json({ error: "That session is being handed off. Send once the new one starts." });
    }
    try {
      res.json(await sendTurn(body.data.path, body.data.draftId, body.data.to));
    } catch (e) {
      designErr(res, e);
    }
  });
  app.post("/api/designs/chat/delivery", async (req, res) => {
    const body = ChatDelivery.safeParse(req.body);
    if (!body.success) return void res.status(400).json({ error: body.error.message });
    const { path, turn, ok: delivered, reason } = body.data;
    try {
      res.json(await markDelivery(path, turn, delivered, reason));
    } catch (e) {
      designErr(res, e);
    }
  });
  // The owner's pick in the viewer's To menu (juancode-khpn.7): kept like an agent's edit link,
  // so it survives an app relaunch instead of living in the app's memory only.
  app.post("/api/designs/session", (req, res) => {
    const body = DocLink.safeParse(req.body);
    if (!body.success) return void res.status(400).json({ error: body.error.message });
    linkDocSession(resolve(body.data.path), body.data.sessionId, true);
    res.json({ ok: true });
  });
  app.get("/api/designs", async (req, res) => {
    const project = q(req, "project");
    if (!project) return void res.status(400).json({ error: "project required" });
    try {
      const docs = [...(await listDesignDocs(project)), ...(await architectureEntries(project))];
      res.json(
        await Promise.all(
          docs.map(async (d) => {
            return {
              ...d,
              sessionId: docSession(d.path, await lastEditSession(d.path)),
              recipientId: docRecipient(d.path),
              sessionIds: docSessions(d.path),
            };
          }),
        ),
      );
    } catch (e) {
      designErr(res, e);
    }
  });
  app.get("/api/designs/associations", (req, res) => {
    const sessionId = q(req, "sessionId");
    if (!sessionId) return void res.status(400).json({ error: "sessionId required" });
    try {
      res.json({ sessionId, paths: sessionDocs(sessionId) });
    } catch (e) {
      designErr(res, e);
    }
  });
  app.get("/api/designs/frames", async (req, res) => {
    const path = q(req, "path");
    if (!path) return void res.status(400).json({ error: "path required" });
    try {
      const architecture = basename(path) === "model.c4";
      res.json(await (architecture ? listArchitectureViews(path) : listFrames(path)));
    } catch (e) {
      designErr(res, e);
    }
  });
  // Area comments (juancode-st5u.4): a frame's threads with their regions, and the
  // person's own new comment, reply, resolve or reopen.
  app.get("/api/designs/comments", async (req, res) => {
    const path = q(req, "path");
    const frame = q(req, "frame");
    if (!path || !frame) return void res.status(400).json({ error: "path and frame required" });
    try {
      res.json(await listFrameComments(path, frame));
    } catch (e) {
      designErr(res, e);
    }
  });
  app.post("/api/designs/comments", async (req, res) => {
    const body = NewComment.safeParse(req.body);
    if (!body.success) return void res.status(400).json({ error: body.error.message });
    const { path, frame, region, text } = body.data;
    try {
      res.json(await addFrameComment(path, frame, region, text));
    } catch (e) {
      designErr(res, e);
    }
  });
  app.post("/api/designs/comments/update", async (req, res) => {
    const body = CommentUpdate.safeParse(req.body);
    if (!body.success) return void res.status(400).json({ error: body.error.message });
    const { path, id, ...change } = body.data;
    try {
      await updateFrameComment(path, id, change);
      res.json({ ok: true });
    } catch (e) {
      designErr(res, e);
    }
  });
  // Deletes frames (or a whole section) from the panel; saved like any agent edit.
  app.post("/api/designs/frames/delete", async (req, res) => {
    const body = FrameDelete.safeParse(req.body);
    if (!body.success) return void res.status(400).json({ error: body.error.message });
    try {
      await callDesignTool(body.data.path, "delete_nodes", { ids: body.data.ids });
      res.json({ ok: true });
    } catch (e) {
      designErr(res, e);
    }
  });
  app.get("/api/designs/frame.png", async (req, res) => {
    const path = q(req, "path");
    const id = q(req, "id");
    const scale = Number(q(req, "scale") ?? 1);
    if (!path || !id) return void res.status(400).json({ error: "path and id required" });
    if (!(scale > 0 && scale <= 4)) return void res.status(400).json({ error: "scale in (0, 4]" });
    try {
      res
        .type("png")
        .set("cache-control", "no-store")
        .send(Buffer.from(await renderFrame(path, id, scale)));
    } catch (e) {
      designErr(res, e);
    }
  });
}
