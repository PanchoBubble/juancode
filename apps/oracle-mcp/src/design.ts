// Design docs (juancode-st5u): headless @open-pencil/core hosting for `.fig` files a project
// keeps under `designs/`. One in-memory graph per open file, shared by the HTTP routes the
// native app reads and the `design_*` MCP tools agents edit with; every edit is saved back
// to the file atomically. Core (~237MB incl. CanvasKit WASM) is imported on first use only.

import { createHash } from "node:crypto";
import { open, readdir, stat, readFile, rename, writeFile } from "node:fs/promises";
import { homedir, userInfo } from "node:os";
import { basename, extname, join, resolve } from "node:path";
import type * as Api from "@open-pencil/core/figma-api";
import type * as Fig from "@open-pencil/core/io/formats/fig";
import type * as Raster from "@open-pencil/core/io/formats/raster";
import type * as NodeFs from "@open-pencil/core/node/fs";
import type * as Text from "@open-pencil/core/text";
import type { ToolDef } from "@open-pencil/core/tools";
import type { WebSocket } from "ws";
import type { DocRoom } from "./design-room.ts";
import { publishDesignEvent, type DesignEvent, type DesignEventNode } from "./design-events.ts";

/** Where a project keeps its design docs, relative to its root. */
export const DESIGNS_DIR = "designs";

const NETWORK_TOOLS = new Set([
  "search_stock_photos",
  "generate_image",
  "generate_vector",
  "search_web",
  "search_icons",
  "insert_icon",
  "get_icons",
]);

const FONT_DIRS = [
  "/System/Library/Fonts",
  "/System/Library/Fonts/Supplemental",
  "/Library/Fonts",
  join(homedir(), "Library/Fonts"),
];

type Core = {
  parseFigFile: typeof Fig.parseFigFile;
  exportFigFile: typeof Fig.exportFigFile;
  headlessRenderNodes: typeof Raster.headlessRenderNodes;
  writeFileAtomic: typeof NodeFs.writeFileAtomic;
  FigmaAPI: typeof Api.FigmaAPI;
  tools: ToolDef[];
  fonts: SystemFonts;
};

type SystemFonts = {
  catalog: ReturnType<typeof Text.installedFamilies>;
  load: (family: string, style: string) => Promise<ArrayBuffer | null>;
};

export type SceneGraph = Awaited<ReturnType<Core["parseFigFile"]>>;

let corePromise: Promise<Core> | null = null;

function core(): Promise<Core> {
  corePromise ??= (async () => {
    const [fig, raster, fs, api, tools, text] = await Promise.all([
      import("@open-pencil/core/io/formats/fig"),
      import("@open-pencil/core/io/formats/raster"),
      import("@open-pencil/core/node/fs"),
      import("@open-pencil/core/figma-api"),
      import("@open-pencil/core/tools"),
      import("@open-pencil/core/text"),
    ]);
    const fonts = await installSystemFonts(text);
    return {
      fonts,
      parseFigFile: fig.parseFigFile,
      exportFigFile: fig.exportFigFile,
      headlessRenderNodes: raster.headlessRenderNodes,
      writeFileAtomic: fs.writeFileAtomic,
      FigmaAPI: api.FigmaAPI,
      tools: tools.ALL_TOOLS.filter(
        (t) =>
          t.availability === "default" &&
          tools.isToolExposed(t, "mcp") &&
          !NETWORK_TOOLS.has(t.name) &&
          !t.capabilities.some((c) => c === "network:access" || c === "code:execute"),
      ),
    };
  })();
  corePromise.catch(() => (corePromise = null));
  return corePromise;
}

/** Lists the faces in the macOS font folders (table directories only) and hands core a
 *  loader for them, so a doc's text draws in its own fonts; core asks per family/style. */
async function installSystemFonts(text: typeof Text): Promise<SystemFonts> {
  const files = (
    await Promise.all(
      FONT_DIRS.map((d) =>
        readdir(d).then(
          (names) => names.filter((n) => /\.(ttf|otf|ttc)$/i.test(n)).map((n) => join(d, n)),
          () => [],
        ),
      ),
    )
  ).flat();
  type Handle = { file: string; index: number };
  const faces = (
    await Promise.all(
      files.map(async (file) => {
        const fh = await open(file).catch(() => null);
        if (!fh) return [];
        try {
          const size = (await fh.stat()).size;
          const reader = text.headReader({
            size,
            async read(position, length) {
              if (position + length > size) return null;
              const buf = new Uint8Array(length);
              await fh.read(buf, 0, length, position);
              return buf;
            },
          });
          return await text.readInstalledFaces<Handle>(reader, (f) => ({ file, index: f.index }));
        } catch {
          return [];
        } finally {
          await fh.close();
        }
      }),
    )
  ).flat();
  const fonts: SystemFonts = {
    catalog: text.installedFamilies(faces),
    load: (family, style) =>
      text.loadInstalledFace(faces, family, style, async ({ file, index }) => {
        const data = await readFile(file).catch(() => null);
        return data ? { data: new Uint8Array(data), index } : null;
      }),
  };
  text.fontManager.setHostFontCatalog(fonts.catalog);
  text.fontManager.setHostFontLoader(fonts.load);
  return fonts;
}

type Doc = {
  path: string;
  mtimeMs: number;
  size: number;
  graph: SceneGraph;
  figma: Api.FigmaAPI;
  renders: Map<string, Uint8Array>;
  /** `node@scale` -> when the viewer last asked for that render (juancode-jx9m.12). */
  asked: Map<string, number>;
  /** Bumped per mutating call, so a pre-render queued behind a newer edit skips itself. */
  rev: number;
};

const docs = new Map<string, Promise<Doc>>();
/** An open doc costs 10-100+ MB of heap (populated graph + renders), and every worktree's copy
 *  of a .fig is its own path, so the cache is bounded: least recently used out past the cap,
 *  and any doc idle this long is dropped (juancode-3rvh.3). Safe because every edit is saved
 *  inside its op: an evicted doc just reloads from disk on next use. A doc whose room is `held`
 *  (a canvas is open, or its edits are still unsaved) is never evicted. */
const MAX_OPEN_DOCS = 6;
const DOC_IDLE_MS = 10 * 60_000;
const idleTimers = new Map<string, NodeJS.Timeout>();
/** The live room of each open doc that a canvas has asked for (juancode-wq6i.11). */
const rooms = new Map<string, DocRoom>();

function closeRoom(path: string, reason: string): void {
  rooms.get(path)?.close(reason);
  rooms.delete(path);
}

function forgetDoc(path: string, reason = "the design was closed"): void {
  closeRoom(path, reason);
  docs.delete(path);
  clearTimeout(idleTimers.get(path));
  idleTimers.delete(path);
}

/** Mark `path` as just used: newest in LRU order, idle clock restarted, oldest evicted. */
function touchDoc(path: string, entry: Promise<Doc>): void {
  docs.delete(path);
  docs.set(path, entry);
  clearTimeout(idleTimers.get(path));
  idleTimers.set(
    path,
    setTimeout(() => {
      if (docs.get(path) !== entry) return;
      if (rooms.get(path)?.held) touchDoc(path, entry);
      else forgetDoc(path);
    }, DOC_IDLE_MS).unref(),
  );
  for (const oldest of docs.keys()) {
    if (docs.size <= MAX_OPEN_DOCS) break;
    if (oldest !== path && !rooms.get(oldest)?.held) forgetDoc(oldest);
  }
}
/** Per-file op chain: a tool call, its save and a render never interleave on one graph. */
const queues = new Map<string, Promise<unknown>>();

function serial<T>(path: string, op: () => Promise<T>): Promise<T> {
  const run = (queues.get(path) ?? Promise.resolve()).then(op, op);
  queues.set(
    path,
    run.catch(() => undefined),
  );
  return run;
}

function checkPath(path: string): string {
  const abs = resolve(path);
  if (extname(abs).toLowerCase() !== ".fig") throw new Error(`not a .fig design doc: ${path}`);
  return abs;
}

async function load(path: string): Promise<Doc> {
  const c = await core();
  const st = await stat(path);
  const bytes = await readFile(path);
  const graph = await c.parseFigFile(
    bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength) as ArrayBuffer,
    { populate: "all" },
  );
  const figma = new c.FigmaAPI(graph);
  figma.exportImage = (ids, o) =>
    c.headlessRenderNodes(graph, o.pageId ?? figma.currentPageId, ids, o);
  return {
    path,
    mtimeMs: st.mtimeMs,
    size: st.size,
    graph,
    figma,
    renders: new Map(),
    asked: new Map(),
    rev: 0,
  };
}

/** The open doc for a file, reloaded when the file changed on disk since (the user saved it
 *  from another editor). We save after every edit, so there are none to lose here, except a
 *  canvas's from the last moment: the file on disk wins and the room tells the canvas. */
async function doc(path: string): Promise<Doc> {
  const cached = docs.get(path);
  if (cached) {
    const d = await cached.catch(() => null);
    const st = await stat(path).catch((e: NodeJS.ErrnoException) => {
      if (e.code === "ENOENT") forgetDoc(path, "the file was deleted");
      throw e;
    });
    if (d && d.mtimeMs === st.mtimeMs && d.size === st.size) {
      touchDoc(path, cached);
      return d;
    }
    closeRoom(path, "the file changed on disk");
  }
  const next = load(path);
  touchDoc(path, next);
  next.catch(() => {
    if (docs.get(path) === next) forgetDoc(path);
  });
  // Another editor saved it: the viewer refetches the whole doc (juancode-r9e3.1).
  if (cached)
    void next.then(
      (d) =>
        publishDesignEvent({
          kind: "edit",
          path,
          mtimeMs: d.mtimeMs,
          frames: [],
          nodes: [],
          summary: "reloaded from disk",
          at: Date.now(),
        }),
      () => {},
    );
  return next;
}

async function save(d: Doc): Promise<void> {
  const room = rooms.get(d.path);
  try {
    const c = await core();
    await c.writeFileAtomic(d.path, await c.exportFigFile(d.graph), { symlink: "follow" });
    const st = await stat(d.path);
    d.mtimeMs = st.mtimeMs;
    d.size = st.size;
  } catch (e) {
    room?.saveFailed(e);
    throw e;
  }
  room?.saved();
}

// ── Public surface ────────────────────────────────────────────────────────────

/** `mtimeMs` is the doc's change signal (juancode-g6gr): every save, ours or another
 *  editor's, moves it, so a viewer polling this list refetches only what changed. */
export type DesignDocEntry = { path: string; name: string; mtimeMs: number; contentHash?: string };

/** Bytes hash by path, kept while `mtimeMs`+`size` hold: a git checkout that rewrites
 *  unchanged bytes moves `mtimeMs` but not `contentHash`, so the viewer keeps it read
 *  (juancode-map-designs-close). */
const contentHashes = new Map<string, { mtimeMs: number; size: number; hash: string }>();

export async function contentHash(
  path: string,
  st: { mtimeMs: number; size: number },
): Promise<string | undefined> {
  const known = contentHashes.get(path);
  if (known && known.mtimeMs === st.mtimeMs && known.size === st.size) return known.hash;
  const bytes = await readFile(path).catch(() => null);
  if (!bytes) return undefined;
  const hash = createHash("sha256").update(bytes).digest("hex");
  contentHashes.set(path, { mtimeMs: st.mtimeMs, size: st.size, hash });
  return hash;
}

/** The `.fig` files under `<project>/designs/`, recursively. No core load. */
export async function listDesignDocs(project: string): Promise<DesignDocEntry[]> {
  const root = join(resolve(project), DESIGNS_DIR);
  const entries = await readdir(root, { recursive: true, withFileTypes: true }).catch(() => []);
  const docs = await Promise.all(
    entries
      .filter((e) => e.isFile() && extname(e.name).toLowerCase() === ".fig")
      .map(async (e) => {
        const path = join(e.parentPath, e.name);
        const st = await stat(path).catch(() => null); // deleted between readdir and stat
        if (!st) return [];
        const hash = await contentHash(path, st);
        const doc: DesignDocEntry = {
          path,
          name: path.slice(root.length + 1),
          mtimeMs: st.mtimeMs,
        };
        if (hash) doc.contentHash = hash;
        return [doc];
      }),
  );
  return docs.flat().sort((a, b) => a.name.localeCompare(b.name));
}

/** `group` is the top-level Section the frame sits in: the panel shows a section's
 *  frames as the states of one screen. */
export type DesignFrame = {
  id: string;
  name: string;
  width: number;
  height: number;
  group?: { id: string; name: string };
};
export type DesignPage = {
  id: string;
  name: string;
  frames: DesignFrame[];
  components: { id: string; name: string; frameId: string }[];
};

/** Pages of a doc and their top-level layers (the frames); a top-level Section lists
 *  its children instead, each marked with the section. */
export async function listFrames(path: string): Promise<DesignPage[]> {
  const abs = checkPath(path);
  return serial(abs, async () => designPages((await doc(abs)).graph));
}

function designPages(graph: SceneGraph): DesignPage[] {
  const frame = (id: string, group?: DesignFrame["group"]): DesignFrame[] => {
    const n = graph.getNode(id);
    return n
      ? [{ id: n.id, name: n.name, width: n.width, height: n.height, ...(group && { group }) }]
      : [];
  };
  return graph.getPages().map((p) => ({
    id: p.id,
    name: p.name,
    components: graph.flattenTree(p.id).flatMap(({ node }) => {
      if (node.type !== "COMPONENT" && node.type !== "COMPONENT_SET") return [];
      const frameId = frameOf(graph, node.id);
      return frameId ? [{ id: node.id, name: node.name, frameId }] : [];
    }),
    frames: p.childIds.flatMap((id) => {
      const n = graph.getNode(id);
      if (n?.type !== "SECTION" || n.childIds.length === 0) return frame(id);
      return n.childIds.flatMap((c) => frame(c, { id: n.id, name: n.name }));
    }),
  }));
}

/** A frame (any node id) as PNG, cached until the next edit or on-disk change. */
export async function renderFrame(path: string, nodeId: string, scale = 1): Promise<Uint8Array> {
  const abs = checkPath(path);
  return serial(abs, async () => {
    const d = await doc(abs);
    d.asked.set(`${nodeId}@${scale}`, Date.now());
    return renderIn(d, nodeId, scale);
  });
}

/** The cached render or a fresh one; the caller holds the doc's `serial` slot. */
async function renderIn(d: Doc, nodeId: string, scale: number): Promise<Uint8Array> {
  const key = `${nodeId}@${scale}`;
  const hit = d.renders.get(key);
  if (hit) return hit;
  const node = d.graph.getNode(nodeId);
  const page = node && pageOf(d.graph, nodeId);
  if (!node || !page) throw new DesignNotFound(`no node ${nodeId} in ${d.path}`);
  const c = await core();
  const png = await c.headlessRenderNodes(d.graph, page, [nodeId], { scale, format: "PNG" });
  if (!png) throw new Error(`renderer returned no image for ${nodeId}`);
  d.renders.set(key, png);
  return png;
}

function pageOf(graph: SceneGraph, nodeId: string): string | null {
  for (let n = graph.getNode(nodeId); n; n = n.parentId ? graph.getNode(n.parentId) : undefined)
    if (n.type === "CANVAS") return n.id;
  return null;
}

export class DesignNotFound extends Error {}

/** Core's tool definitions this sidecar offers: no network or code-eval tools. */
export async function designTools(): Promise<ToolDef[]> {
  return (await core()).tools;
}

/** A tool's input as the JSON Schema an MCP client would see. */
export async function designToolSchema(name: string): Promise<unknown> {
  const t = (await designTools()).find((x) => x.name === name);
  if (!t) throw new DesignNotFound(`unknown design tool: ${name}`);
  const { toolJSONSchema, toolInputFor } = await import("@open-pencil/core/tools");
  // Input mode: what the agent sends. Output mode cannot express core's numeric-string transforms.
  return toolJSONSchema(toolInputFor(t, "mcp"), { typeMode: "input" });
}

/** Who made a call, carried on its change event (juancode-r9e3.1, .6). */
export type CallMeta = { sessionId?: string; who?: string; pins?: string[] };
/** When each doc last published an activity event: at most one a second. */
const lastActivity = new Map<string, number>();

/** Runs one core tool against the doc's shared graph; a mutating tool saves the file and
 *  publishes one change event naming the frames and layers it touched. */
export async function callDesignTool(
  path: string,
  name: string,
  args: Record<string, unknown>,
  meta: CallMeta = {},
): Promise<unknown> {
  const abs = checkPath(path);
  return serial(abs, async () => {
    const d = await doc(abs);
    const touched = watchNodes(d.graph);
    const listSig = JSON.stringify(designPages(d.graph));
    let ran: Awaited<ReturnType<typeof exec>>;
    try {
      ran = await exec(d, name, args);
    } finally {
      touched.stop();
      rooms.get(abs)?.documentChanged();
    }
    const { result, mutates } = ran;
    const failed = (result as { error?: unknown } | null)?.error;
    if (meta.sessionId) {
      const at = cursorLayers(d.graph, mutates ? touched : null, args);
      rooms.get(abs)?.agentAt(meta.sessionId, meta.who || "Agent", at, mutates);
    }
    if (mutates) {
      const change = changeOf(d, touched);
      invalidateRenders(d, touched, change.frames);
      await save(d);
      const relist = JSON.stringify(designPages(d.graph)) !== listSig;
      // A failed call that changed nothing is not news.
      if (!failed || touched.ids.size || touched.deleted.size) {
        publishDesignEvent({
          ...change,
          relist,
          summary: change.summary ? `${name} on ${change.summary}` : name,
          kind: /comment/.test(name) ? "comment" : "edit",
          path: abs,
          mtimeMs: d.mtimeMs,
          tool: name,
          ...(meta.sessionId && { sessionId: meta.sessionId }),
          ...(meta.pins?.length && { pins: meta.pins }),
          at: Date.now(),
        });
      }
      prerender(abs, d, change.frames);
    } else if (meta.sessionId && Date.now() - (lastActivity.get(abs) ?? 0) >= 1000) {
      // Read-only calls feed the chat's "last tool" line only (juancode-jx9m.10): no save,
      // no mtime, so the panel refetches nothing.
      lastActivity.set(abs, Date.now());
      const id = typeof args.id === "string" ? args.id : undefined;
      const on = id && d.graph.getNode(id)?.name;
      publishDesignEvent({
        kind: "activity",
        path: abs,
        frames: [],
        nodes: [],
        sessionId: meta.sessionId,
        tool: name,
        summary: on ? `${name} on ${on}` : name,
        at: Date.now(),
      });
    }
    return result;
  });
}

/** A session stopped working or ended: its cursors leave the open canvases shortly. */
export function stopDesignAgent(sessionId: string): void {
  for (const room of rooms.values()) room.agentStopped(sessionId);
}

const MAX_CURSOR_LAYERS = 12;

/** Where a call puts its agent's cursor: the layers it changed (a parent of a deleted one, when that
 *  is all), else the ones it asked about. Only the outermost of nested ones. */
function cursorLayers(
  g: SceneGraph,
  touched: Pick<Touched, "ids" | "deleted"> | null,
  args: Record<string, unknown>,
): string[] {
  let ids = touched
    ? [...touched.ids]
    : [args.id, ...(Array.isArray(args.ids) ? args.ids : [])].filter((v) => typeof v === "string");
  if (touched && !ids.length) ids = [...touched.deleted.values()].filter((v) => v !== null);
  const set = new Set(ids);
  const outermost = (id: string): boolean => {
    const node = g.getNode(id);
    if (!node || node.type === "CANVAS") return false;
    for (let p = node.parentId; p; p = g.getNode(p)?.parentId ?? null) {
      if (set.has(p) && g.getNode(p)?.type !== "CANVAS") return false;
    }
    return true;
  };
  return [...set].filter(outermost).slice(0, MAX_CURSOR_LAYERS);
}

/** Drops only the renders an edit could have changed (juancode-jx9m.12). Anything we cannot
 *  place in a frame, a deletion, or a component edit (its instances live in other frames)
 *  clears them all, as does an empty frame list. */
function invalidateRenders(d: Doc, t: Pick<Touched, "ids" | "deleted">, frames: string[]): void {
  const g = d.graph;
  const inComponent = (id: string): boolean => {
    for (let n = g.getNode(id); n; n = n.parentId ? g.getNode(n.parentId) : undefined)
      if (n.type === "COMPONENT" || n.type === "COMPONENT_SET") return true;
    return false;
  };
  const all =
    !frames.length ||
    t.deleted.size > 0 ||
    [...t.ids].some((id) => !frameOf(g, id) || inComponent(id));
  if (all) return d.renders.clear();
  for (const key of d.renders.keys()) {
    const id = key.slice(0, key.lastIndexOf("@"));
    const f = g.getNode(id)?.type === "SECTION" ? null : frameOf(g, id);
    if (!f || frames.includes(f)) d.renders.delete(key);
  }
}

/** A render the viewer asked for within this long is worth refreshing before it asks again. */
const PRERENDER_WINDOW_MS = 5 * 60_000;

/** After an edit, re-render the touched frames at the scales the viewer last used, in a
 *  slot queued right behind the edit, so its fetch is a cache hit. The tool call does not
 *  wait; a newer edit queued before this runs makes it skip (its own pre-render follows). */
function prerender(abs: string, d: Doc, frames: string[]): void {
  const rev = ++d.rev;
  const now = Date.now();
  const wanted: [string, number][] = [];
  for (const [key, at] of d.asked) {
    if (now - at > PRERENDER_WINDOW_MS) d.asked.delete(key);
    else {
      const i = key.lastIndexOf("@");
      if (frames.includes(key.slice(0, i)))
        wanted.push([key.slice(0, i), Number(key.slice(i + 1))]);
    }
  }
  if (!wanted.length) return;
  void serial(abs, async () => {
    if (d.rev !== rev) return;
    for (const [id, scale] of wanted) await renderIn(d, id, scale);
  }).catch(() => undefined); // best effort: the viewer's own fetch renders it
}

export type Touched = { ids: Set<string>; deleted: Map<string, string | null>; stop: () => void };

/** Collects the node ids core reports changed until `stop`. */
function watchNodes(graph: SceneGraph): Touched {
  const ids = new Set<string>();
  const deleted = new Map<string, string | null>();
  const add = (id: string) => void ids.add(id);
  const stop = graph.onNodeEvents({
    created: (n: { id: string }) => add(n.id),
    updated: (id: string) => add(id),
    deleted: (id: string, parentId: string | null) => {
      ids.delete(id);
      deleted.set(id, parentId);
    },
    reparented: (id: string) => add(id),
    reordered: (id: string) => add(id),
  } as Parameters<SceneGraph["onNodeEvents"]>[0]);
  return { ids, deleted, stop };
}

/** The top-level frame holding `id` (a top-level Section's child counts, as in
 *  listFrames), or null for a page or a node outside any page. */
function frameOf(graph: SceneGraph, id: string): string | null {
  for (let n = graph.getNode(id); n?.parentId; ) {
    const p = graph.getNode(n.parentId);
    if (!p) return null;
    if (p.type === "CANVAS") return n.id;
    const gp = p.parentId ? graph.getNode(p.parentId) : undefined;
    if (p.type === "SECTION" && gp?.type === "CANVAS") return n.id;
    n = p;
  }
  return null;
}

const MAX_EVENT_NODES = 50;

function changeOf(
  d: Doc,
  t: Pick<Touched, "ids" | "deleted">,
): Pick<DesignEvent, "frames" | "nodes" | "summary"> {
  const g = d.graph;
  const frames = new Set<string>();
  const nodes: DesignEventNode[] = [];
  for (const id of t.ids) {
    const frameId = frameOf(g, id);
    const n = g.getNode(id);
    if (!frameId || !n) continue;
    frames.add(frameId);
    if (nodes.length >= MAX_EVENT_NODES) continue;
    const p = g.getAbsolutePosition(id);
    const o = g.getAbsolutePosition(frameId);
    nodes.push({ id, frameId, x: p.x - o.x, y: p.y - o.y, width: n.width, height: n.height });
  }
  for (const [id, parentId] of t.deleted) {
    const parent = parentId ? g.getNode(parentId) : undefined;
    // A deleted frame names itself; a deleted layer its frame.
    const f =
      !parent || parent.type === "CANVAS" || parent.type === "SECTION" ? id : frameOf(g, parent.id);
    if (f) frames.add(f);
  }
  const names = [...t.ids].flatMap((id) => g.getNode(id)?.name ?? []);
  const shown = [...new Set(names)].slice(0, 3);
  return {
    frames: [...frames],
    nodes,
    summary: shown.length ? `${shown.join(", ")}${names.length > 3 ? ", …" : ""}` : undefined,
  };
}

/** One core tool on an open doc, unsaved; the caller holds the doc's `serial` slot. */
async function exec(
  d: Doc,
  name: string,
  args: Record<string, unknown>,
): Promise<{ result: unknown; mutates: boolean }> {
  const t = (await designTools()).find((x) => x.name === name);
  if (!t) throw new DesignNotFound(`unknown design tool: ${name}`);
  const { parseToolArgs } = await import("@open-pencil/core/tools");
  const parsed = parseToolArgs(name, t.input, args);
  await t.loadFonts(d.figma, parsed);
  return { result: await t.execute(d.figma, parsed), mutates: t.mutates };
}

// ── Area comments (juancode-st5u.4) ──────────────────────────────────────────
// Core comments anchor to a point only, so a comment's region and the layers inside it
// live in a side store next to the doc (`<doc>.fig.regions.json`), keyed by the core
// comment id. The core comment is pinned on the frame at the region's top-left, so the
// OpenPencil app still shows it.

/** A rectangle in frame-local design points; width and height 0 for a pin. */
export type Region = { x: number; y: number; width: number; height: number };
type RegionEntry = Region & { frameId: string; nodeIds: string[] };

export type FrameComment = {
  id: string;
  text: string;
  author: string;
  createdAt: string;
  resolved: boolean;
  region: Region;
  /** Layers inside the region, as of when the comment was made. */
  nodeIds: string[];
  replies: { id: string; author: string; text: string; createdAt: string }[];
};

type CoreComment = Omit<FrameComment, "region" | "nodeIds"> & {
  node: { id: string } | null;
  position: { x: number; y: number };
};

const regionsFile = (abs: string) => `${abs}.regions.json`;

async function readRegions(abs: string): Promise<Record<string, RegionEntry>> {
  try {
    return JSON.parse(await readFile(regionsFile(abs), "utf8")) as Record<string, RegionEntry>;
  } catch {
    return {}; // none yet, or unreadable: comments then show as pins
  }
}

async function writeRegions(abs: string, regions: Record<string, RegionEntry>): Promise<void> {
  const tmp = `${regionsFile(abs)}.${process.pid}.tmp`;
  await writeFile(tmp, JSON.stringify(regions, null, 2) + "\n");
  await rename(tmp, regionsFile(abs));
}

/** Layers of `frameId` inside a canvas-space rect: the topmost wholly inside it, else the
 *  deepest one containing it (a pin's point), else the frame itself.
 *  shortcut: axis-aligned bounds, rotation ignored; use core's hit-testing if rotated layers matter. */
export function layersIn(graph: SceneGraph, frameId: string, r: Region): string[] {
  const inside: string[] = [];
  let deepest = frameId;
  const area = r.width > 0 && r.height > 0;
  const walk = (id: string) => {
    for (const childId of graph.getNode(id)?.childIds ?? []) {
      const n = graph.getNode(childId);
      if (!n || n.visible === false) continue;
      const p = graph.getAbsolutePosition(childId);
      const [x2, y2, rx2, ry2] = [p.x + n.width, p.y + n.height, r.x + r.width, r.y + r.height];
      if (area && p.x >= r.x && p.y >= r.y && x2 <= rx2 && y2 <= ry2) inside.push(childId);
      else if (p.x <= r.x && p.y <= r.y && x2 >= rx2 && y2 >= ry2) {
        deepest = childId;
        walk(childId);
      } else if (area && p.x < rx2 && x2 > r.x && p.y < ry2 && y2 > r.y) walk(childId);
    }
  };
  walk(frameId);
  return inside.length ? inside : [deepest];
}

/** A frame's comment threads, resolved ones too, oldest first. A thread made elsewhere
 *  (OpenPencil, an agent's add_comment) has no stored region and shows as a pin. */
export async function listFrameComments(path: string, frameId: string): Promise<FrameComment[]> {
  const abs = checkPath(path);
  return serial(abs, async () => {
    const d = await doc(abs);
    if (!d.graph.getNode(frameId)) throw new DesignNotFound(`no node ${frameId} in ${abs}`);
    const origin = d.graph.getAbsolutePosition(frameId);
    const { result } = await exec(d, "list_comments", { includeResolved: true });
    const regions = await readRegions(abs);
    return ((result as { comments?: CoreComment[] }).comments ?? [])
      .filter((c) => c.node?.id === frameId)
      .map(({ node: _node, position, ...c }) => {
        const stored = regions[c.id];
        const region = stored
          ? { x: stored.x, y: stored.y, width: stored.width, height: stored.height }
          : { x: position.x - origin.x, y: position.y - origin.y, width: 0, height: 0 };
        return { ...c, region, nodeIds: stored?.nodeIds ?? [] };
      });
  });
}

/** Leaves a comment on a frame's region: a core comment pinned at its top-left, plus the
 *  region and the layers inside it in the side store. */
export async function addFrameComment(
  path: string,
  frameId: string,
  region: Region,
  text: string,
): Promise<FrameComment> {
  return (await addFrameComments(path, [{ frameId, region, text }]))[0]!;
}

/** Several region comments in one serial op and one save, all or none (juancode-r9e3.4:
 *  a chat turn's pins). */
export async function addFrameComments(
  path: string,
  items: { frameId: string; region: Region; text: string; nodeIds?: string[] }[],
): Promise<FrameComment[]> {
  const abs = checkPath(path);
  return serial(abs, async () => {
    const d = await doc(abs);
    for (const { frameId } of items)
      if (!d.graph.getNode(frameId)) throw new DesignNotFound(`no node ${frameId} in ${abs}`);
    const out: FrameComment[] = [];
    const regions = await readRegions(abs);
    const { graph } = d;
    const before = structuredClone(graph.getNode(graph.rootId)?.pluginData ?? []);
    try {
      for (const { frameId, region, text, nodeIds: picked } of items) {
        const r = {
          x: region.x,
          y: region.y,
          width: Math.max(0, region.width),
          height: Math.max(0, region.height),
        };
        const origin = d.graph.getAbsolutePosition(frameId);
        const nodeIds = picked?.length
          ? picked
          : layersIn(d.graph, frameId, { ...r, x: origin.x + r.x, y: origin.y + r.y });
        const { result } = await exec(d, "add_comment", {
          text,
          node: frameId,
          x: r.x,
          y: r.y,
          author: userInfo().username,
        });
        const made = result as CoreComment & { error?: string };
        if (made.error) throw new Error(made.error);
        regions[made.id] = { ...r, frameId, nodeIds };
        const { node: _node, position: _position, ...c } = made;
        out.push({ ...c, region: r, nodeIds });
      }
    } catch (e) {
      // Nothing saved yet: core cannot delete a comment, so put back the document data that
      // holds them. Dropping the graph instead would take a canvas's unsaved edits with it.
      graph.updateNode(graph.rootId, { pluginData: before });
      throw e;
    }
    await writeRegions(abs, regions);
    await save(d);
    publishDesignEvent({
      kind: "comment",
      path: abs,
      mtimeMs: d.mtimeMs,
      frames: [...new Set(items.map((i) => i.frameId))],
      nodes: [],
      at: Date.now(),
    });
    return out;
  });
}

/** Every core comment thread of a doc, resolved ones too, as core lists them. */
export async function listDocComments(path: string): Promise<
  {
    id: string;
    text: string;
    author: string;
    resolved: boolean;
    replies: FrameComment["replies"];
  }[]
> {
  const r = (await callDesignTool(path, "list_comments", { includeResolved: true })) as {
    comments?: CoreComment[];
  };
  return (r.comments ?? []).map(({ id, text, author, resolved, replies }) => ({
    id,
    text,
    author,
    resolved,
    replies,
  }));
}

/** Replies to and optionally resolves or reopens several threads in one serial op and one
 *  save (juancode-r9e3.6: an agent's chat reply; the owner's quoted pins). Unknown ids throw
 *  before anything changes. */
export async function answerComments(
  path: string,
  items: { id: string; reply?: string; author: string; resolved?: boolean }[],
): Promise<void> {
  const abs = checkPath(path);
  await serial(abs, async () => {
    const d = await doc(abs);
    const { result } = await exec(d, "list_comments", { includeResolved: true });
    const known = new Set(
      ((result as { comments?: CoreComment[] }).comments ?? []).map((c) => c.id),
    );
    const missing = items.find((i) => !known.has(i.id));
    if (missing) throw new DesignNotFound(`no comment ${missing.id} in ${abs}`);
    let changed = false;
    for (const i of items) {
      if (i.reply) {
        await exec(d, "reply_to_comment", { id: i.id, text: i.reply, author: i.author });
        changed = true;
      }
      if (i.resolved !== undefined) {
        await exec(d, "resolve_comment", { id: i.id, resolved: i.resolved });
        changed = true;
      }
    }
    if (!changed) return;
    await save(d);
    publishDesignEvent({
      kind: "comment",
      path: abs,
      mtimeMs: d.mtimeMs,
      frames: [],
      nodes: [],
      at: Date.now(),
    });
  });
}

/** The layers of a frame under a frame-local region, without touching the doc (a draft pin). */
export async function layersInFrame(
  path: string,
  frameId: string,
  region: Region,
): Promise<string[]> {
  const abs = checkPath(path);
  return serial(abs, async () => {
    const d = await doc(abs);
    if (!d.graph.getNode(frameId)) throw new DesignNotFound(`no node ${frameId} in ${abs}`);
    const o = d.graph.getAbsolutePosition(frameId);
    return layersIn(d.graph, frameId, { ...region, x: o.x + region.x, y: o.y + region.y });
  });
}

/** A frame's name, for prompts and chat entries. */
export async function frameName(path: string, frameId: string): Promise<string | null> {
  const abs = checkPath(path);
  return serial(abs, async () => (await doc(abs)).graph.getNode(frameId)?.name ?? null);
}

/** Replies to, resolves or reopens a thread, as the person at the app. */
export async function updateFrameComment(
  path: string,
  id: string,
  change: { reply?: string; resolved?: boolean },
): Promise<void> {
  const run = async (name: string, args: Record<string, unknown>) => {
    const r = (await callDesignTool(path, name, args)) as { error?: string } | null;
    if (r?.error) throw new DesignNotFound(r.error);
  };
  if (change.reply)
    await run("reply_to_comment", { id, text: change.reply, author: userInfo().username });
  if (change.resolved !== undefined)
    await run("resolve_comment", { id, resolved: change.resolved });
}

/** What to tell the owner when an agent's design_call replied to or resolved a thread the
 *  owner started (juancode-qm7c), or null: another tool, a reopen, or someone else's thread. */
export async function ownerThreadNews(
  path: string,
  tool: string,
  args: Record<string, unknown>,
): Promise<{ matterKey: string; title: string; body: string } | null> {
  const resolving = tool === "resolve_comment" && args.resolved !== false;
  if ((tool !== "reply_to_comment" && !resolving) || typeof args.id !== "string") return null;
  const { comments = [] } = (await callDesignTool(path, "list_comments", {
    includeResolved: true,
  })) as { comments?: CoreComment[] };
  const thread = comments.find((c) => c.id === args.id);
  if (!thread || thread.author !== userInfo().username) return null;
  const abs = resolve(path);
  const name = basename(abs, ".fig");
  const what = resolving ? "resolved" : "replied to";
  const reply = !resolving && typeof args.text === "string" ? `\n\nReply: ${args.text}` : "";
  return {
    matterKey: `design:${abs}`,
    title: `Design ${name} needs your review`,
    body: `An agent ${what} your comment "${thread.text}" in ${abs}.${reply}`,
  };
}

// ── Live canvas (juancode-wq6i.11) ───────────────────────────────────────────

/** Lets a canvas into the doc's live room, opening the room for the first one. */
export async function joinDesignRoom(path: string, ws: WebSocket): Promise<void> {
  const abs = checkPath(path);
  const { DocRoom } = await import("./design-room.ts");
  await serial(abs, async () => {
    const d = await doc(abs);
    let room = rooms.get(abs);
    if (!room) {
      room = new DocRoom(d.graph, basename(abs, ".fig"), {
        queue: (op) =>
          void serial(abs, async () => op()).catch((e) => console.error("[design room]", e)),
        watch: () => watchNodes(d.graph),
        save: () => void saveCanvasEdits(abs),
        checkDisk: () => void serial(abs, () => doc(abs)).catch(() => undefined),
      });
      rooms.set(abs, room);
    }
    room.attach(ws);
  });
}

/** Saves what canvases changed, in the doc's queue like any agent edit, and publishes it as an
 *  edit without a session, so no agent gets the credit. */
function saveCanvasEdits(abs: string): Promise<void> {
  return serial(abs, async () => {
    const room = rooms.get(abs);
    if (!room?.unsaved) return;
    try {
      const d = await doc(abs);
      if (rooms.get(abs) !== room) return; // changed on disk: that version won
      await save(d);
      const touched = room.takeEdits();
      const change = changeOf(d, touched);
      invalidateRenders(d, touched, change.frames);
      publishDesignEvent({
        ...change,
        // Not edited: the retry of an agent's save that had failed.
        summary: touched.edited ? `You edited ${change.summary ?? "the design"}` : "saved",
        kind: "edit",
        path: abs,
        mtimeMs: d.mtimeMs,
        tool: "canvas",
        at: Date.now(),
      });
      prerender(abs, d, change.frames);
    } catch (e) {
      console.error(`[design room] could not save ${abs}:`, e);
      if (rooms.get(abs) === room) room.saveFailed(e);
    }
  });
}

/** Hangs up on every canvas and writes the edits still waiting; call before the process exits. */
export async function closeDesignRooms(): Promise<void> {
  await Promise.all(
    [...rooms].map(([abs, room]) => {
      room.hangUp();
      return saveCanvasEdits(abs);
    }),
  );
}

/** The Mac's font families, for the canvas page: a web view cannot list them. */
export async function designFonts(): Promise<SystemFonts["catalog"]> {
  return (await core()).fonts.catalog;
}

export async function designFontFace(family: string, style: string): Promise<ArrayBuffer | null> {
  return (await core()).fonts.load(family, style);
}

/** How many docs are parsed and held open (tests). */
export const openDocCount = () => docs.size;

/** Drops every open doc (tests). */
export function closeAllDesignDocs(): void {
  for (const path of [...docs.keys()]) forgetDoc(path);
  queues.clear();
}
