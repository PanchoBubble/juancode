import { execFileSync } from "node:child_process";
import { mkdir, mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterAll, beforeAll, describe, expect, it, vi } from "vitest";
import { checkArchitecture } from "./architecture-check.ts";
import { turnPrompt, type OwnerEntry } from "./design-chat.ts";
import { docRecipient, docSessions, resetDocSessionsForTest } from "./design-sessions.ts";

vi.mock("./dispatch-origin.ts", () => ({
  resolveDispatchOrigin: async (id: string) => `juancode-${id}`,
}));

const source = (title: string, extra = "") => `specification { element system }
model {
  a = system '${title}'
  b = system 'B'
  a -> b 'uses'
${extra}
}
views {
  view index { include * }
  view about of b { include * }
}
`;

describe("architecture_check", { timeout: 60_000 }, () => {
  let project: string;
  let model: string;

  beforeAll(async () => {
    project = await mkdtemp(join(tmpdir(), "juancode-architecture-check-"));
    process.env.JUANCODE_DESIGN_SESSIONS_FILE = join(project, "sessions.json");
    resetDocSessionsForTest();
    model = join(project, "architecture/a/model.c4");
    await mkdir(join(model, ".."), { recursive: true });
    await writeFile(model, source("A"));
    const git = (...args: string[]) =>
      execFileSync("git", ["-C", project, "-c", "user.name=t", "-c", "user.email=t@t", ...args]);
    git("init", "-q");
    git("add", "architecture");
    git("commit", "-qm", "model", "--no-verify", "--no-gpg-sign");
  });
  afterAll(async () => {
    delete process.env.JUANCODE_DESIGN_SESSIONS_FILE;
    resetDocSessionsForTest();
    await rm(project, { recursive: true, force: true });
  });

  it("links the session to the diagram, without making it the owner's pick", async () => {
    const result = await checkArchitecture(model, "s1");
    expect(result).toMatchObject({
      ok: true,
      errors: [],
      changedViews: { added: [], changed: [], removed: [] },
    });
    expect(docSessions(model)).toEqual(["juancode-s1"]);
    expect(docRecipient(model)).toBeUndefined();
  });

  it("reports an unknown element id with its file and line", async () => {
    await writeFile(join(model, "../more.c4"), "model {\n  a -> nope 'calls'\n}\n");
    const result = await checkArchitecture(model);
    expect(result.ok).toBe(false);
    expect(result.changedViews).toBeNull();
    expect(result.errors[0]).toMatchObject({ file: "more.c4", line: 2 });
    expect(result.errors[0]!.message).toContain("nope");
    await rm(join(model, "../more.c4"));
  });

  it("names only the views whose content differs from the last commit", async () => {
    await writeFile(model, "// a comment\n" + source("A"));
    expect((await checkArchitecture(model)).changedViews!.changed).toEqual([]);
    await writeFile(model, source("Renamed"));
    expect((await checkArchitecture(model)).changedViews!.changed).toEqual(["index", "about"]);
  });

  it("links nothing for a path that is not a diagram", async () => {
    const other = join(project, "model.c4");
    await writeFile(other, source("A"));
    await expect(checkArchitecture(other, "s2")).rejects.toThrow(/not an/);
    expect(docSessions(other)).toEqual([]);
  });

  it("gives each kind of doc its own chat turn", async () => {
    const turn: OwnerEntry = {
      kind: "owner",
      id: "m",
      turn: 1,
      at: 0,
      text: "Add a queue",
      to: "s1",
      state: "sending",
      pins: [],
    };
    const diagram = await turnPrompt(model, turn);
    expect(diagram).toContain(join(project, "architecture/a"));
    expect(diagram).toContain("architecture_check");
    expect(diagram).toContain("design_chat_reply");
    expect(diagram).not.toMatch(/design_call|get_jsx/);
    const design = await turnPrompt(join(project, "designs/card.fig"), turn);
    expect(design).toContain("design_call");
    expect(design).not.toContain("architecture_check");
  });
});
