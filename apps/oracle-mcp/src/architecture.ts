// The Architecture tab's way in (juancode-mwep.2): a project's `architecture/<topic>/model.c4`
// files, one of them laid out by LikeC4, and the page that draws it. Read only.

import { readdir, stat } from "node:fs/promises";
import { basename, dirname, isAbsolute, join, relative } from "node:path";
import { fileURLToPath } from "node:url";
import type { Express } from "express";
import { isLikeC4NonJsonConfig } from "likec4/config";
import { canvasPageState, serveCanvasPage } from "./design-room-socket.ts";

const PAGE = fileURLToPath(new URL("../../architecture-canvas/dist", import.meta.url));

export async function listArchitectureDocs(
  project: string,
): Promise<{ name: string; path: string }[]> {
  const root = join(project, "architecture");
  const topics = await readdir(root).catch(() => []);
  const docs = await Promise.all(
    topics.sort().map(async (name) => {
      const path = join(root, name, "model.c4");
      const found = await stat(path).catch(() => null);
      return found?.isFile() ? [{ name, path }] : [];
    }),
  );
  return docs.flat();
}

/** LikeC4 runs a `likec4.config.ts`/`.js` it finds in the folder it loads, so opening a project's
 *  diagram would run that project's code here. A symlink could lead to one outside the folder. */
async function refuseCode(dir: string): Promise<void> {
  for (const entry of await readdir(dir, { withFileTypes: true })) {
    const path = join(dir, entry.name);
    if (entry.isSymbolicLink()) throw new ArchitectureRefused(`${path} is a symlink`);
    if (entry.isDirectory()) await refuseCode(path);
    else if (isLikeC4NonJsonConfig(entry.name))
      throw new ArchitectureRefused(`${path} is a config file that runs code; use a .json config`);
  }
}

export class ArchitectureRefused extends Error {}

export interface ArchitectureModel {
  /** LikeC4's layouted model, or null when there are errors. */
  data: unknown;
  errors: { file: string; line: number; message: string }[];
}

export async function loadArchitecture(path: string): Promise<ArchitectureModel> {
  const dir = dirname(path);
  if (
    !isAbsolute(path) ||
    basename(path) !== "model.c4" ||
    basename(dirname(dir)) !== "architecture"
  )
    throw new ArchitectureRefused("not an architecture/<topic>/model.c4 path");
  await stat(path);
  await refuseCode(dir);
  // Imported on first use: it is large, and a sidecar without it must still start.
  const { LikeC4 } = await import("likec4");
  const likec4 = await LikeC4.fromWorkspace(dir, { printErrors: false, logger: false });
  try {
    const errors = likec4.getErrors().map((e) => ({
      file: relative(dir, e.sourceFsPath),
      line: e.range.start.line + 1,
      message: e.message,
    }));
    if (errors.length) return { data: null, errors };
    return { data: (await likec4.layoutedModel()).$data, errors };
  } finally {
    await likec4.dispose();
  }
}

/** A fresh read for `architecture_check`: diagnostics, and a hash per view that changes when what
 *  the view shows does (not with comments, layout or hand-placed boxes). No hashes with errors. */
export async function inspectArchitecture(path: string) {
  const dir = dirname(path);
  if (
    !isAbsolute(path) ||
    basename(path) !== "model.c4" ||
    basename(dirname(dir)) !== "architecture"
  )
    throw new ArchitectureRefused("not an architecture/<topic>/model.c4 path");
  await stat(path);
  await refuseCode(dir);
  const { LikeC4 } = await import("likec4");
  const likec4 = await LikeC4.fromWorkspace(dir, { printErrors: false, logger: false });
  try {
    const at = (e: {
      message: string;
      sourceFsPath: string;
      range: { start: { line: number } };
    }) => ({
      file: relative(dir, e.sourceFsPath),
      line: e.range.start.line + 1,
      message: e.message,
    });
    const errors = likec4.getErrors().map(at);
    const warnings = likec4.getWarnings().map(at);
    const views: Record<string, string> = {};
    if (!errors.length)
      for (const [id, v] of Object.entries((await likec4.computedModel()).$data.views))
        views[id] = (v as { hash: string }).hash;
    return { errors, warnings, views };
  } finally {
    await likec4.dispose();
  }
}

/** A topic's views as the Designs routes' one page of frames. Loaded by `loadArchitecture`, so it
 *  refuses what that refuses. A model with errors has none; the diagram page shows why. */
export async function listArchitectureViews(path: string) {
  const { data } = await loadArchitecture(path);
  const views = Object.values(
    (data as { views?: Record<string, LaidOutView> } | null)?.views ?? {},
  );
  const frames = views.map((v) => ({
    id: v.id,
    name: v.title || v.id,
    width: v.bounds.width,
    height: v.bounds.height,
  }));
  return [{ id: "views", name: "Views", frames }];
}

interface LaidOutView {
  id: string;
  title?: string | null;
  bounds: { width: number; height: number };
}

export function registerArchitectureRoutes(app: Express): void {
  app.get("/api/architecture", async (req, res) => {
    const { project } = req.query;
    if (typeof project !== "string" || !isAbsolute(project))
      return void res.status(400).json({ error: "project required" });
    res.json({ page: canvasPageState(PAGE), docs: await listArchitectureDocs(project) });
  });
  app.get("/api/architecture/model", async (req, res) => {
    const { path } = req.query;
    if (typeof path !== "string") return void res.status(400).json({ error: "path required" });
    try {
      res.json(await loadArchitecture(path));
    } catch (e) {
      const missing = (e as { code?: string }).code === "ENOENT";
      const status = e instanceof ArchitectureRefused ? 400 : missing ? 404 : 500;
      res.status(status).json({ error: e instanceof Error ? e.message : String(e) });
    }
  });
  serveCanvasPage(app, "/architecture/canvas", PAGE);
}
