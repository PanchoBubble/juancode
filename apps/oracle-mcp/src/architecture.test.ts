import { existsSync } from "node:fs";
import { mkdir, mkdtemp, rm, symlink, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { listArchitectureDocs, loadArchitecture } from "./architecture.ts";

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
    await rm(config);
    await symlink(tmpdir(), join(project, "architecture/evil/out"));
    await expect(loadArchitecture(model("evil"))).rejects.toThrow(/symlink/);
    expect(existsSync(ran)).toBe(false);
  });

  it("only opens architecture/<topic>/model.c4", async () => {
    await expect(loadArchitecture(join(project, "model.c4"))).rejects.toThrow(/not an/);
  });
});
