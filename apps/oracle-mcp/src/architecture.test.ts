import { existsSync } from "node:fs";
import { mkdir, mkdtemp, readFile, rm, symlink, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { afterAll, beforeAll, describe, expect, it, vi } from "vitest";
import {
  listArchitectureDocs,
  listArchitectureViews,
  loadArchitecture,
  openArchitectures,
  saveArchitectureLayout,
  watchArchitecture,
} from "./architecture.ts";
import { turnPrompt } from "./design-chat.ts";

let project: string;
const model = (topic: string) => join(project, "architecture", topic, "model.c4");
const put = async (path: string, body: string) => {
  await mkdir(join(path, ".."), { recursive: true });
  await writeFile(path, body);
};

beforeAll(async () => {
  project = await mkdtemp(join(tmpdir(), "juancode-architecture-"));
});
afterAll(() => rm(project, { recursive: true, force: true }));

describe("architecture", () => {
  it("opens juancode's own model with a view per level", { timeout: 30_000 }, async () => {
    const repo = fileURLToPath(new URL("../../..", import.meta.url));
    const [doc] = await listArchitectureDocs(repo);
    const opened = await loadArchitecture(doc!.path);
    expect(opened.errors).toEqual([]);
    const { views } = opened.data as { views: Record<string, unknown> };
    expect(Object.keys(views)).toEqual(["index", "containers", "sidecar"]);
  });

  it("lists a topic's views as the Designs routes' frames", { timeout: 30_000 }, async () => {
    const repo = fileURLToPath(new URL("../../..", import.meta.url));
    const [doc] = await listArchitectureDocs(repo);
    const [page] = await listArchitectureViews(doc!.path);
    expect(page!.frames.map((f) => f.id)).toEqual(["index", "containers", "sidecar"]);
    expect(page!.frames.every((f) => f.name && f.width > 0 && f.height > 0)).toBe(true);
  });

  it("sends a chat turn on a diagram without design tools", async () => {
    const prompt = await turnPrompt(model("a"), {
      kind: "owner",
      id: "m",
      turn: 1,
      at: 0,
      text: "Add a queue",
      to: "s1",
      state: "sending",
      pins: [],
    });
    expect(prompt).toContain("Add a queue");
    expect(prompt).toContain("design_chat_reply");
    expect(prompt).not.toContain("design_call");
  });

  it(
    "reports a model that does not parse with its file and line",
    { timeout: 30_000 },
    async () => {
      await put(model("broken"), 'model {\n  a = nothing "x"\n}\n');
      const opened = await loadArchitecture(model("broken"));
      expect(opened.data).toBeNull();
      expect(opened.errors[0]).toMatchObject({ file: "model.c4", line: 2 });
    },
  );

  const SOURCE = `specification {
  element box
}
model {
  a = box "A"
  b = box "B"
  a -> b
}
views {
  view index {
    include *
  }
}
`;
  interface View {
    nodes: { id: string; x: number; y: number; title: string }[];
    _layout?: string;
  }
  interface Data {
    views: Record<string, View>;
    manualLayouts?: Record<string, View>;
  }
  const load = async (topic: string) => {
    const { data, errors } = await loadArchitecture(model(topic));
    return { data: data as Data, errors };
  };
  const move = async (topic: string) => {
    const view = structuredClone((await load(topic)).data.views.index!);
    view.nodes[0]!.x = 1234;
    await saveArchitectureLayout(model(topic), "index", {
      op: "save-view-snapshot",
      layout: { ...view, _layout: "manual" },
    });
  };

  it("keeps a moved box in the view's snapshot file", { timeout: 30_000 }, async () => {
    await put(model("moved"), SOURCE);
    await move("moved");
    const snapshot = join(project, "architecture/moved/.likec4/index.likec4.snap");
    expect(await readFile(snapshot, "utf8")).toContain("x: 1234");
    expect((await load("moved")).data.manualLayouts?.index?.nodes[0]?.x).toBe(1234);
    expect(await readFile(model("moved"), "utf8")).toBe(SOURCE);
  });

  it("shows edited and new files, and tells the page", { timeout: 30_000 }, async () => {
    await put(model("live"), SOURCE);
    await load("live");
    let changes = 0;
    const stop = watchArchitecture(model("live"), () => changes++);
    try {
      // FSEvents starts listening a moment after watch() returns.
      await new Promise((done) => setTimeout(done, 200));
      await put(model("live"), SOURCE.replace('"A"', '"Renamed"'));
      await vi.waitFor(() => expect(changes).toBe(1), { timeout: 5000 });
      expect((await load("live")).data.views.index!.nodes[0]!.title).toBe("Renamed");
      await put(join(project, "architecture/live/more.c4"), 'model {\n  c = box "C"\n}\n');
      await vi.waitFor(() => expect(changes).toBe(2), { timeout: 5000 });
      expect((await load("live")).data.views.index!.nodes).toHaveLength(3);
    } finally {
      stop();
    }
  });

  it("keeps the last good model while the source is broken", { timeout: 30_000 }, async () => {
    await put(model("half"), SOURCE);
    const good = (await load("half")).data;
    await put(model("half"), "model {\n");
    const broken = await load("half");
    expect(broken.errors.length).toBeGreaterThan(0);
    expect(broken.data).toBe(good);
    await expect(
      saveArchitectureLayout(model("half"), "index", { op: "reset-manual-layout" }),
    ).rejects.toThrow(/has errors/);
  });

  it("writes only layouts, only inside the folder", { timeout: 30_000 }, async () => {
    await put(model("guarded"), SOURCE);
    await expect(
      saveArchitectureLayout(model("guarded"), "index", { op: "change-autolayout" }),
    ).rejects.toThrow(/only the layout/);
    await put(
      join(project, "architecture/guarded/likec4.config.json"),
      JSON.stringify({ name: "guarded", manualLayouts: { outDir: "../../out" } }),
    );
    await expect(move("guarded")).rejects.toThrow(/outside/);
    expect(existsSync(join(project, "out"))).toBe(false);
  });

  it("closes idle projects and holds a bounded number", { timeout: 60_000 }, async () => {
    const dirs = [];
    for (let i = 0; i < 7; i++) {
      await put(model(`many${i}`), SOURCE);
      await load(`many${i}`);
      dirs.push(join(project, "architecture", `many${i}`));
    }
    expect(openArchitectures()).toEqual(dirs.slice(1));
    vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
    try {
      await load("many6"); // restarts its idle clock under the fake one
      await vi.advanceTimersByTimeAsync(10 * 60_000);
      expect(openArchitectures()).not.toContain(dirs[6]);
    } finally {
      vi.useRealTimers();
    }
  });

  it("never runs a project's code", async () => {
    const ran = join(project, "ran");
    await put(model("evil"), "model {}\n");
    const config = join(project, "architecture/evil/sub/likec4.config.ts");
    await put(
      config,
      `require("node:fs").writeFileSync(${JSON.stringify(ran)}, "");\nexport default {};\n`,
    );
    await expect(loadArchitecture(model("evil"))).rejects.toThrow(/runs code/);
    await expect(listArchitectureViews(model("evil"))).rejects.toThrow(/runs code/);
    await rm(config);
    await symlink(tmpdir(), join(project, "architecture/evil/out"));
    await expect(loadArchitecture(model("evil"))).rejects.toThrow(/symlink/);
    expect(existsSync(ran)).toBe(false);
  });

  it("only opens architecture/<topic>/model.c4", async () => {
    await expect(loadArchitecture(join(project, "model.c4"))).rejects.toThrow(/not an/);
  });
});
