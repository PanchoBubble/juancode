// Design docs (juancode-st5u): headless @open-pencil/core hosting for `.fig` files a project
// keeps under `designs/`. One in-memory graph per open file, shared by the HTTP routes the
// native app reads and the `design_*` MCP tools agents edit with; every edit is saved back
// to the file atomically. Core (~237MB incl. CanvasKit WASM) is imported on first use only.

import { open, readdir, stat, readFile } from "node:fs/promises";
import { homedir } from "node:os";
import { extname, join, resolve } from "node:path";
import type * as Api from "@open-pencil/core/figma-api";
import type * as Fig from "@open-pencil/core/io/formats/fig";
import type * as Raster from "@open-pencil/core/io/formats/raster";
import type * as NodeFs from "@open-pencil/core/node/fs";
import type * as Text from "@open-pencil/core/text";
import type { ToolDef } from "@open-pencil/core/tools";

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
};

type SceneGraph = Awaited<ReturnType<Core["parseFigFile"]>>;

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
    await installSystemFonts(text);
    return {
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
async function installSystemFonts(text: typeof Text): Promise<void> {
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
  text.fontManager.setHostFontCatalog(text.installedFamilies(faces));
  text.fontManager.setHostFontLoader((family, style) =>
    text.loadInstalledFace(faces, family, style, async ({ file, index }) => {
      const data = await readFile(file).catch(() => null);
      return data ? { data: new Uint8Array(data), index } : null;
    }),
  );
}

type Doc = {
  path: string;
  mtimeMs: number;
  size: number;
  graph: SceneGraph;
  figma: Api.FigmaAPI;
  renders: Map<string, Uint8Array>;
};

const docs = new Map<string, Promise<Doc>>();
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
  return { path, mtimeMs: st.mtimeMs, size: st.size, graph, figma, renders: new Map() };
}

/** The open doc for a file, reloaded when the file changed on disk since (the user saved it
 *  from another editor). We save after every edit, so there are never edits to lose here. */
async function doc(path: string): Promise<Doc> {
  const cached = docs.get(path);
  if (cached) {
    const d = await cached.catch(() => null);
    const st = await stat(path);
    if (d && d.mtimeMs === st.mtimeMs && d.size === st.size) return d;
  }
  const next = load(path);
  docs.set(path, next);
  next.catch(() => docs.delete(path));
  return next;
}

async function save(d: Doc): Promise<void> {
  const c = await core();
  await c.writeFileAtomic(d.path, await c.exportFigFile(d.graph), { symlink: "follow" });
  const st = await stat(d.path);
  d.mtimeMs = st.mtimeMs;
  d.size = st.size;
}

// ── Public surface ────────────────────────────────────────────────────────────

/** `mtimeMs` is the doc's change signal (juancode-g6gr): every save, ours or another
 *  editor's, moves it, so a viewer polling this list refetches only what changed. */
export type DesignDocEntry = { path: string; name: string; mtimeMs: number };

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
        return st ? [{ path, name: path.slice(root.length + 1), mtimeMs: st.mtimeMs }] : [];
      }),
  );
  return docs.flat().sort((a, b) => a.name.localeCompare(b.name));
}

export type DesignFrame = { id: string; name: string; width: number; height: number };
export type DesignPage = { id: string; name: string; frames: DesignFrame[] };

/** Pages of a doc and their top-level layers (the frames). */
export async function listFrames(path: string): Promise<DesignPage[]> {
  const abs = checkPath(path);
  return serial(abs, async () => {
    const { graph } = await doc(abs);
    return graph.getPages().map((p) => ({
      id: p.id,
      name: p.name,
      frames: p.childIds.flatMap((id) => {
        const n = graph.getNode(id);
        return n ? [{ id: n.id, name: n.name, width: n.width, height: n.height }] : [];
      }),
    }));
  });
}

/** A frame (any node id) as PNG, cached until the next edit or on-disk change. */
export async function renderFrame(path: string, nodeId: string, scale = 1): Promise<Uint8Array> {
  const abs = checkPath(path);
  return serial(abs, async () => {
    const d = await doc(abs);
    const key = `${nodeId}@${scale}`;
    const hit = d.renders.get(key);
    if (hit) return hit;
    const node = d.graph.getNode(nodeId);
    const page = node && pageOf(d.graph, nodeId);
    if (!node || !page) throw new DesignNotFound(`no node ${nodeId} in ${abs}`);
    const c = await core();
    const png = await c.headlessRenderNodes(d.graph, page, [nodeId], { scale, format: "PNG" });
    if (!png) throw new Error(`renderer returned no image for ${nodeId}`);
    d.renders.set(key, png);
    return png;
  });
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
  return toolJSONSchema(toolInputFor(t, "mcp"));
}

/** Runs one core tool against the doc's shared graph; a mutating tool saves the file. */
export async function callDesignTool(
  path: string,
  name: string,
  args: Record<string, unknown>,
): Promise<unknown> {
  const abs = checkPath(path);
  return serial(abs, async () => {
    const t = (await designTools()).find((x) => x.name === name);
    if (!t) throw new DesignNotFound(`unknown design tool: ${name}`);
    const { parseToolArgs } = await import("@open-pencil/core/tools");
    const parsed = parseToolArgs(name, t.input, args);
    const d = await doc(abs);
    await t.loadFonts(d.figma, parsed);
    const result = await t.execute(d.figma, parsed);
    if (t.mutates) {
      d.renders.clear();
      await save(d);
    }
    return result;
  });
}

/** Drops every open doc (tests). */
export function closeAllDesignDocs(): void {
  docs.clear();
  queues.clear();
}
