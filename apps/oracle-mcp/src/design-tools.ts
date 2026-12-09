import type { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import type { Express, Request, Response } from "express";
import { z } from "zod";
import {
  callDesignTool,
  DesignNotFound,
  designTools,
  designToolSchema,
  listDesignDocs,
  listFrames,
  renderFrame,
} from "./design.ts";
import { fail, ok, tool } from "./tool-result.ts";

// Core has ~110 tools; registering each would put every schema in every oracle session's
// context. Agents discover them with design_tools and run them through design_call instead.
export function registerDesignTools(server: McpServer): void {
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
    "design_tools",
    {
      title: "List OpenPencil design tools",
      description:
        "Without name: every design tool (name, mutates, description) runnable with design_call. With name: that tool's input JSON Schema. Start with get_page_tree, describe, get_jsx; edit with update_node / set_* / render; export_image returns a PNG.",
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
      },
    },
    async ({ path, tool: name, args }) => {
      let result: unknown;
      try {
        result = await callDesignTool(path, name, args ?? {});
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
      res.json(await listDesignDocs(project));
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
