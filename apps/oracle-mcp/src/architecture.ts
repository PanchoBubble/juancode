// The Architecture tab's way in (juancode-mwep.2): a project's `architecture/<topic>/model.c4`
// files, one of them laid out by LikeC4, and the page that draws it. The only thing written is
// where boxes were moved to (juancode-mwep.3).

import { watch } from "node:fs";
import { readdir, stat } from "node:fs/promises";
import { basename, dirname, isAbsolute, join, relative, resolve, sep } from "node:path";
import { fileURLToPath } from "node:url";
import express, { type Express, type Response } from "express";
import type { LikeC4 } from "likec4";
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
 *  diagram would run that project's code here. A symlink could lead to one outside the folder.
 *  Returns what the folder holds now, so a changed file is never read without passing this. */
async function scan(dir: string): Promise<string> {
  const found: string[] = [];
  for (const entry of await readdir(dir, { withFileTypes: true })) {
    const path = join(dir, entry.name);
    if (entry.isSymbolicLink()) throw new ArchitectureRefused(`${path} is a symlink`);
    if (entry.isDirectory()) found.push(await scan(path));
    else if (isLikeC4NonJsonConfig(entry.name))
      throw new ArchitectureRefused(`${path} is a config file that runs code; use a .json config`);
    else {
      const info = await stat(path).catch(() => null); // gone since it was listed
      if (info) found.push(`${path} ${info.mtimeMs} ${info.size}`);
    }
  }
  return found.sort().join("\n");
}

export class ArchitectureRefused extends Error {}

export interface ArchitectureModel {
  /** LikeC4's layouted model. With errors, the last one that parsed, or null if none has. */
  data: unknown;
  errors: { file: string; line: number; message: string }[];
}

function topicDir(path: string): string {
  const dir = dirname(path);
  if (
    !isAbsolute(path) ||
    basename(path) !== "model.c4" ||
    basename(dirname(dir)) !== "architecture"
  )
    throw new ArchitectureRefused("not an architecture/<topic>/model.c4 path");
  return dir;
}

// Open projects are bounded as open .fig docs are (design.ts touchDoc).
const MAX_OPEN = 6;
const IDLE_MS = 10 * 60_000;
const open = new Map<string, { signature: string; likec4: LikeC4; timer?: NodeJS.Timeout }>();
/** Outlives the open project, so a model broken while it was closed still has a picture. */
const lastGood = new Map<string, unknown>();
const queues = new Map<string, Promise<unknown>>();

export const openArchitectures = (): string[] => [...open.keys()];

/** One op at a time per folder, so nothing is disposed or re-read under another. */
function serial<T>(dir: string, op: () => Promise<T>): Promise<T> {
  const run = (queues.get(dir) ?? Promise.resolve()).then(op, op);
  queues.set(
    dir,
    run.catch(() => undefined),
  );
  return run;
}

function close(dir: string): void {
  const entry = open.get(dir);
  if (!entry) return;
  open.delete(dir);
  clearTimeout(entry.timer);
  void serial(dir, () => entry.likec4.dispose()).catch((e: unknown) =>
    console.warn("[architecture] close:", e),
  );
}

/** The folder's project, reopened when anything in it changed: LikeC4 does not pick up new files. */
async function openProject(dir: string): Promise<LikeC4> {
  const signature = await scan(dir);
  let entry = open.get(dir);
  if (entry?.signature !== signature) {
    close(dir);
    // Imported on first use: it is large, and a sidecar without it must still start.
    const { LikeC4 } = await import("likec4");
    const likec4 = await LikeC4.fromWorkspace(dir, { printErrors: false, logger: false });
    entry = { signature, likec4 };
  }
  clearTimeout(entry.timer);
  entry.timer = setTimeout(() => close(dir), IDLE_MS).unref();
  open.delete(dir); // newest last
  open.set(dir, entry);
  for (const oldest of open.keys()) {
    if (open.size <= MAX_OPEN) break;
    close(oldest);
  }
  return entry.likec4;
}

const errorsIn = (likec4: LikeC4, dir: string) =>
  likec4.getErrors().map((e) => ({
    file: relative(dir, e.sourceFsPath),
    line: e.range.start.line + 1,
    message: e.message,
  }));

export async function loadArchitecture(path: string): Promise<ArchitectureModel> {
  const dir = topicDir(path);
  return serial(dir, async () => {
    await stat(path);
    const likec4 = await openProject(dir);
    const errors = errorsIn(likec4, dir);
    if (!errors.length) lastGood.set(dir, (await likec4.layoutedModel()).$data);
    return { data: lastGood.get(dir) ?? null, errors };
  });
}

/** Writes or removes a view's `.likec4/<view>.likec4.snap`. Changes to the `.c4` source, which
 *  LikeC4's editor can also ask for, are refused. */
export async function saveArchitectureLayout(
  path: string,
  viewId: string,
  change: unknown,
): Promise<void> {
  const dir = topicDir(path);
  const op = (change as { op?: unknown } | null)?.op;
  if (op !== "save-view-snapshot" && op !== "reset-manual-layout")
    throw new ArchitectureRefused(`only the layout can be changed here, not ${String(op)}`);
  await serial(dir, async () => {
    const likec4 = await openProject(dir);
    if (errorsIn(likec4, dir).length)
      throw new ArchitectureRefused("the model has errors; fix them before moving boxes");
    const project = likec4.languageServices.projectsManager.ensureProject();
    // A .json config can point the snapshots anywhere.
    const out = resolve(
      project.folderUri.fsPath,
      project.config.manualLayouts?.outDir ?? ".likec4",
    );
    if (!out.startsWith(dir + sep))
      throw new ArchitectureRefused("manualLayouts.outDir points outside the diagram's folder");
    const done = await likec4.languageServices.editor.applyChange({
      viewId: viewId as never,
      change: change as never,
      projectId: project.id,
    });
    if (!done.success) throw new Error(done.error);
  });
}

/** Calls back after anything in the diagram's folder changes. LikeC4's own watching is slow. */
export function watchArchitecture(path: string, onChange: () => void): () => void {
  let timer: NodeJS.Timeout | undefined;
  const watcher = watch(topicDir(path), { recursive: true }, () => {
    clearTimeout(timer);
    timer = setTimeout(onChange, 100);
  });
  watcher.on("error", (e) => console.warn("[architecture] watch:", e.message));
  return () => {
    clearTimeout(timer);
    watcher.close();
  };
}

function fail(res: Response, e: unknown): void {
  const missing = (e as { code?: string }).code === "ENOENT";
  const status = e instanceof ArchitectureRefused ? 400 : missing ? 404 : 500;
  res.status(status).json({ error: e instanceof Error ? e.message : String(e) });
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
  await scan(dir); // refuses a folder that would run code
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
 *  refuses what that refuses. A model with errors keeps its last good views, so the tab stays on
 *  the diagram, which shows why. */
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
      fail(res, e);
    }
  });
  // Its own parser: a large view's snapshot is over the default 100kb.
  app.post("/api/architecture/layout", express.json({ limit: "10mb" }), async (req, res) => {
    const { path, viewId, change } = (req.body ?? {}) as Record<string, unknown>;
    if (typeof path !== "string" || typeof viewId !== "string")
      return void res.status(400).json({ error: "path and viewId required" });
    try {
      await saveArchitectureLayout(path, viewId, change);
      res.json({ ok: true });
    } catch (e) {
      fail(res, e);
    }
  });
  app.get("/api/architecture/events", (req, res) => {
    const { path } = req.query;
    if (typeof path !== "string") return void res.status(400).json({ error: "path required" });
    try {
      const stop = watchArchitecture(path, () => res.write("data: changed\n\n"));
      res.writeHead(200, { "content-type": "text/event-stream", "cache-control": "no-cache" });
      res.write(":\n\n");
      req.on("close", stop);
    } catch (e) {
      fail(res, e);
    }
  });
  serveCanvasPage(app, "/architecture/canvas", PAGE);
}
