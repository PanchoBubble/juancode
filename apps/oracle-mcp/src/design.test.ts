import { copyFile, mkdir, mkdtemp, readFile, rm, stat } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { afterAll, beforeAll, describe, expect, it } from "vitest";
import {
  callDesignTool,
  closeAllDesignDocs,
  listDesignDocs,
  listFrames,
  renderFrame,
} from "./design.ts";

// fixtures/design-card.fig: one page, one 200x120 "Card" frame holding a "Hello" text.
const FIXTURE = fileURLToPath(new URL("../fixtures/design-card.fig", import.meta.url));
const PNG_MAGIC = [0x89, 0x50, 0x4e, 0x47];

describe("design docs (headless @open-pencil/core)", { timeout: 60_000 }, () => {
  let project: string;
  let fig: string;

  beforeAll(async () => {
    project = await mkdtemp(join(tmpdir(), "design-test-"));
    await mkdir(join(project, "designs", "app"), { recursive: true });
    fig = join(project, "designs", "app", "card.fig");
    await copyFile(FIXTURE, fig);
  });
  afterAll(async () => {
    closeAllDesignDocs();
    await rm(project, { recursive: true, force: true });
  });

  it("lists the project's .fig docs, their frames, and renders a frame to PNG", async () => {
    expect(await listDesignDocs(project)).toEqual([
      { path: fig, name: "app/card.fig", mtimeMs: (await stat(fig)).mtimeMs },
    ]);
    const pages = await listFrames(fig);
    const card = pages[0]!.frames.find((f) => f.name === "Card")!;
    expect(card).toMatchObject({ width: 200, height: 120 });
    const png = await renderFrame(fig, card.id, 1);
    expect([...png.slice(0, 4)]).toEqual(PNG_MAGIC);
  });

  it("an agent edit is saved to disk, survives a reload, and refreshes the render", async () => {
    const card = (await listFrames(fig))[0]!.frames[0]!;
    const before = await renderFrame(fig, card.id, 1);
    const sizeBefore = (await stat(fig)).size;
    const [listed] = await listDesignDocs(project);

    const text = (await callDesignTool(fig, "find_nodes", { type: "TEXT" })) as {
      nodes: { id: string }[];
    };
    await callDesignTool(fig, "set_text", { id: text.nodes[0]!.id, text: "Saved by agent" });
    await callDesignTool(fig, "set_fill", { id: card.id, color: "#FF0000" });

    expect((await stat(fig)).size).toBeGreaterThan(sizeBefore / 2); // whole file, not a fragment
    expect(await renderFrame(fig, card.id, 1)).not.toEqual(before);
    // The viewer's change signal moved with the save.
    expect((await listDesignDocs(project))[0]!.mtimeMs).not.toBe(listed!.mtimeMs);

    closeAllDesignDocs(); // reopen from disk
    const reread = (await callDesignTool(fig, "find_nodes", { type: "TEXT" })) as {
      nodes: { id: string }[];
    };
    const node = (await callDesignTool(fig, "get_node", { id: reread.nodes[0]!.id })) as {
      characters?: string;
    };
    expect(JSON.stringify(node)).toContain("Saved by agent");
  });

  it("a failing tool call leaves the file untouched", async () => {
    const bytes = await readFile(fig);
    await expect(callDesignTool(fig, "set_text", { id: 42 })).rejects.toThrow();
    await expect(callDesignTool(fig, "search_web", { query: "x" })).rejects.toThrow(/unknown/);
    expect(await readFile(fig)).toEqual(bytes);
  });

  it("reloads a doc changed on disk by another editor instead of overwriting it", async () => {
    const card = (await listFrames(fig))[0]!.frames[0]!;
    await copyFile(FIXTURE, fig); // the user saved an older version elsewhere
    await callDesignTool(fig, "set_fill", { id: card.id, color: "#00FF00" });
    closeAllDesignDocs();
    const reread = (await callDesignTool(fig, "find_nodes", { type: "TEXT" })) as {
      nodes: { id: string }[];
    };
    const node = await callDesignTool(fig, "get_node", { id: reread.nodes[0]!.id });
    expect(JSON.stringify(node)).not.toContain("Saved by agent");
  });

  it("refuses paths that are not .fig", async () => {
    await expect(listFrames(join(project, "x.txt"))).rejects.toThrow(/not a \.fig/);
  });
});
