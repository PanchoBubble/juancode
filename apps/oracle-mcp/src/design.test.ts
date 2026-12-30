import { copyFile, mkdir, mkdtemp, readFile, rm, stat, utimes } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { onDesignEvent, type DesignEvent } from "./design-events.ts";
import {
  addFrameComment,
  callDesignTool,
  closeAllDesignDocs,
  designTools,
  designToolSchema,
  listFrameComments,
  listDesignDocs,
  listFrames,
  ownerThreadNews,
  renderFrame,
  updateFrameComment,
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
      {
        path: fig,
        name: "app/card.fig",
        mtimeMs: (await stat(fig)).mtimeMs,
        contentHash: expect.stringMatching(/^[0-9a-f]{64}$/),
      },
    ]);
    // A checkout rewriting the same bytes moves mtimeMs but not contentHash.
    const [first] = await listDesignDocs(project);
    await utimes(fig, new Date(), new Date(Date.now() + 60_000));
    const [touched] = await listDesignDocs(project);
    expect(touched!.mtimeMs).not.toBe(first!.mtimeMs);
    expect(touched!.contentHash).toBe(first!.contentHash);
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
    const relisted = (await listDesignDocs(project))[0]!;
    expect(relisted.mtimeMs).not.toBe(listed!.mtimeMs);
    expect(relisted.contentHash).not.toBe(listed!.contentHash);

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

  it("area comments keep their region and layers; an agent's resolve shows on the frame", async () => {
    const card = (await listFrames(fig))[0]!.frames[0]!;
    const text = (await callDesignTool(fig, "find_nodes", { type: "TEXT" })) as {
      nodes: { id: string }[];
    };
    const textId = text.nodes[0]!.id;
    const area = await addFrameComment(
      fig,
      card.id,
      { x: 0, y: 0, width: 200, height: 120 },
      "Bigger",
    );
    expect(area.nodeIds).toContain(textId);
    const pin = await addFrameComment(
      fig,
      card.id,
      { x: 199, y: 119, width: 0, height: 0 },
      "Corner",
    );
    expect(pin.nodeIds).toEqual([card.id]); // nothing smaller under that point

    closeAllDesignDocs(); // comments persist in the .fig, regions in the side store
    const listed = await listFrameComments(fig, card.id);
    expect(listed.map((c) => [c.text, c.region, c.resolved])).toEqual([
      ["Bigger", { x: 0, y: 0, width: 200, height: 120 }, false],
      ["Corner", { x: 199, y: 119, width: 0, height: 0 }, false],
    ]);

    const mtime = (await stat(fig)).mtimeMs;
    await callDesignTool(fig, "reply_to_comment", { id: area.id, text: "Done", author: "agent" });
    await callDesignTool(fig, "resolve_comment", { id: area.id });
    expect((await stat(fig)).mtimeMs).not.toBe(mtime); // the viewer's change signal
    const after = (await listFrameComments(fig, card.id)).find((c) => c.id === area.id)!;
    expect(after).toMatchObject({ resolved: true, replies: [{ text: "Done" }] });

    // juancode-qm7c: the owner's thread answered by an agent is news; a reopen or another tool is not.
    expect(await ownerThreadNews(fig, "resolve_comment", { id: area.id })).toMatchObject({
      matterKey: `design:${fig}`,
      body: expect.stringContaining('resolved your comment "Bigger"'),
    });
    expect(
      await ownerThreadNews(fig, "reply_to_comment", { id: pin.id, text: "Ok" }),
    ).toMatchObject({ body: expect.stringContaining("Reply: Ok") });
    expect(
      await ownerThreadNews(fig, "resolve_comment", { id: area.id, resolved: false }),
    ).toBeNull();
    expect(await ownerThreadNews(fig, "get_page_tree", { id: area.id })).toBeNull();
    const theirs = (await callDesignTool(fig, "add_comment", {
      text: "Mine",
      node: card.id,
      x: 1,
      y: 1,
      author: "agent",
    })) as { id: string };
    expect(await ownerThreadNews(fig, "resolve_comment", { id: theirs.id })).toBeNull();

    await updateFrameComment(fig, area.id, { resolved: false });
    expect((await listFrameComments(fig, card.id))[0]!.resolved).toBe(false);
    await expect(updateFrameComment(fig, "nope", { resolved: true })).rejects.toThrow(/nope/);
  });

  it("lists a section's frames as one group, and deleting the section drops them", async () => {
    const made = (await callDesignTool(fig, "render", {
      jsx: '<Section name="Today" x={600}><Frame name="Planned" w={100} h={60} /><Frame name="Empty" w={100} h={60} x={140} /></Section>',
    })) as { id: string };
    const grouped = (await listFrames(fig))[0]!.frames.filter((f) => f.group);
    expect(grouped.map((f) => [f.name, f.group])).toEqual([
      ["Planned", { id: made.id, name: "Today" }],
      ["Empty", { id: made.id, name: "Today" }],
    ]);
    await callDesignTool(fig, "delete_nodes", { ids: [made.id] });
    closeAllDesignDocs(); // the delete was saved
    const frames = (await listFrames(fig))[0]!.frames;
    expect(frames.some((f) => f.group)).toBe(false);
    expect(frames.some((f) => f.name === "Card")).toBe(true);
  });

  it("relists nested components even when the containing frame stays the same", async () => {
    const copy = join(project, "designs", "components.fig");
    await copyFile(FIXTURE, copy);
    const frame = (await callDesignTool(copy, "render", {
      jsx: '<Frame name="Screen" w={200} h={100}><Frame name="Button" w={100} h={40}/></Frame>',
    })) as { id: string; children: string[] };
    expect((await listFrames(copy))[0]!.components).toEqual([]);
    const events: DesignEvent[] = [];
    const stop = onDesignEvent((e) => e.path === copy && events.push(e));
    try {
      await callDesignTool(copy, "convert_to_components", { ids: frame.children });
      expect(events.at(-1)?.relist).toBe(true);
      const [button] = (await listFrames(copy))[0]!.components;
      expect(button).toMatchObject({ name: "Button", frameId: frame.id });
      await callDesignTool(copy, "delete_nodes", { ids: [button!.id] });
      expect(events.at(-1)?.relist).toBe(true);
      expect((await listFrames(copy))[0]!.components).toEqual([]);
    } finally {
      stop();
    }
  });

  it("an edit to one frame keeps the other frame's render and skips the relist", async () => {
    const copy = join(project, "designs", "two-frames.fig");
    await copyFile(FIXTURE, copy);
    const events: DesignEvent[] = [];
    const stop = onDesignEvent((e) => e.path === copy && events.push(e));
    try {
      await callDesignTool(copy, "render", {
        jsx: '<Frame name="Other" w={100} h={60} x={400} bg="#00FF00" />',
      });
      const [card, other] = (await listFrames(copy))[0]!.frames;
      const otherBefore = await renderFrame(copy, other!.id, 1);
      const cardBefore = await renderFrame(copy, card!.id, 1);
      expect(events.at(-1)!.relist).toBe(true); // a new frame changes the list

      await callDesignTool(copy, "set_fill", { id: card!.id, color: "#0000FF" });
      expect(events.at(-1)).toMatchObject({ frames: [card!.id], relist: false });
      expect(await renderFrame(copy, other!.id, 1)).toBe(otherBefore); // still the cached bytes
      expect(await renderFrame(copy, card!.id, 1)).not.toEqual(cardBefore);
    } finally {
      stop();
    }
  });

  it("a doc pushed out of the bounded open-doc cache reopens with its saved edits", async () => {
    const text = (await callDesignTool(fig, "find_nodes", { type: "TEXT" })) as {
      nodes: { id: string }[];
    };
    await callDesignTool(fig, "set_text", { id: text.nodes[0]!.id, text: "Kept past eviction" });
    // More docs than the cache holds (worktree copies are separate paths), so `fig` is evicted.
    for (let i = 0; i < 8; i++) {
      const copy = join(project, "designs", `copy-${i}.fig`);
      await copyFile(FIXTURE, copy);
      await listFrames(copy);
    }
    const node = await callDesignTool(fig, "get_node", { id: text.nodes[0]!.id });
    expect(JSON.stringify(node)).toContain("Kept past eviction");
  });

  it("describes the input of every offered tool", async () => {
    for (const { name } of await designTools()) {
      await expect(designToolSchema(name), name).resolves.toMatchObject({ type: "object" });
    }
    // A numeric argument also takes a numeric string: the input, not the transformed number.
    await expect(designToolSchema("update_node")).resolves.toMatchObject({
      properties: { x: { anyOf: [{ type: "number" }, { type: "string" }] } },
    });
  });

  it("refuses paths that are not .fig", async () => {
    await expect(listFrames(join(project, "x.txt"))).rejects.toThrow(/not a \.fig/);
  });
});
