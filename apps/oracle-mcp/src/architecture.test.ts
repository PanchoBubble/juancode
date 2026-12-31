import { existsSync } from "node:fs";
import { mkdir, mkdtemp, rm, symlink, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { listArchitectureDocs, listArchitectureViews, loadArchitecture } from "./architecture.ts";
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
