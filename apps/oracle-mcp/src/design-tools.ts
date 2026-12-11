import type { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import type { Express, Request, Response } from "express";
import { resolve } from "node:path";
import { z } from "zod";
import {
  addFrameComment,
  callDesignTool,
  DesignNotFound,
  designTools,
  designToolSchema,
  listDesignDocs,
  listFrameComments,
  listFrames,
  ownerThreadNews,
  renderFrame,
  updateFrameComment,
} from "./design.ts";
import type { OwnerNotify } from "./assistant-service.ts";
import { resolveDispatchOrigin } from "./dispatch-origin.ts";
import { fail, ok, tool } from "./tool-result.ts";

/** The juancode session that last ran a design tool on each doc, by absolute path: the
 *  Designs viewer links to it. shortcut: in memory, lost on a sidecar restart; persist
 *  it if the link going blank after a restart matters. */
const docSessions = new Map<string, string>();

// Core has ~110 tools; registering each would put every schema in every oracle session's
// context. Agents discover them with design_tools and run them through design_call instead.
// `notify` is notify_owner's sink: an agent replying to or resolving the owner's comment pings them.
export function registerDesignTools(server: McpServer, notify?: OwnerNotify): void {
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
        "Without name: every design tool (name, mutates, description) runnable with design_call. With name: that tool's input JSON Schema. Start with get_page_tree, describe, get_jsx; edit with update_node / set_* / render; export_image returns a PNG. States of one screen (default/hover, before/after, now/proposed) go in one top-level Section, or are named \"Screen / State\", so the juancode Designs panel shows them as one screen with switchable states.",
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
            "Your own session id ($CLAUDE_CODE_SESSION_ID in a Claude Code shell, or a juancode session id). Pass it on every edit: the juancode Designs viewer links the doc to your session, and the owner's comments on it are sent to you.",
          ),
      },
    },
    async ({ path, tool: name, args, fromSessionId }) => {
      let result: unknown;
      try {
        result = await callDesignTool(path, name, args ?? {});
        const failed = (result as { error?: unknown } | null)?.error;
        if (notify && !failed)
          void ownerThreadNews(path, name, args ?? {})
            .then((news) => news && notify(news))
            .catch(() => {}); // the agent's call succeeded; a lost ping must not fail it
        // Only an edit links the doc: an agent reading another doc for reference must not
        // become the one its comments go to.
        const edits = (await designTools()).find((t) => t.name === name)?.mutates;
        if (edits && fromSessionId?.trim()) {
          const id = await resolveDispatchOrigin(fromSessionId);
          if (id) docSessions.set(resolve(path), id);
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
  const notFound = e instanceof DesignNotFound || (e as { code?: string })?.code === "ENOENT";
  res.status(notFound ? 404 : /not a \.fig/.test(msg) ? 400 : 500).json({ error: msg });
}

/** Routes the native Designs panel reads (juancode-st5u.3). Behind remoteAuth like the rest. */
export function registerDesignRoutes(app: Express): void {
  app.get("/api/designs", async (req, res) => {
    const project = q(req, "project");
    if (!project) return void res.status(400).json({ error: "project required" });
    try {
      const docs = await listDesignDocs(project);
      res.json(docs.map((d) => ({ ...d, sessionId: docSessions.get(d.path) })));
    } catch (e) {
      designErr(res, e);
    }
  });
  app.get("/api/designs/frames", async (req, res) => {
    const path = q(req, "path");
    if (!path) return void res.status(400).json({ error: "path required" });
    try {
      res.json(await listFrames(path));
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
