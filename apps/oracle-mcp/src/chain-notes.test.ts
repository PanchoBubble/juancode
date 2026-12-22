import { mkdtemp, readFile, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { fakeChainDeps } from "./chains-fake.ts";
import {
  chainNotesFor,
  chainNotesJson,
  chainNotesPath,
  noteKey,
  postChainNote,
  readChainNotes,
} from "./chain-notes.ts";
import type { Chain } from "./native-events.ts";

const chain: Chain = {
  id: "c0ffee00-1111-2222-3333-444455556666",
  slug: "c0ffee00-1111-2222-3333-444455556666",
  name: "Board access",
  state: "active",
  createdAt: 1,
  closedAt: null,
  members: [{ kind: "session", ref: "sess-worker", addedAt: 1 }],
};
const sessions = [
  {
    id: "sess-worker",
    provider: "claude",
    cwd: "/repo",
    title: "worker",
    status: "running",
    archived: false,
    updatedAt: 1,
    cliSessionId: "cli-123",
  },
];

let dir: string;
beforeEach(async () => {
  dir = await mkdtemp(join(tmpdir(), "chain-notes-"));
});
afterEach(async () => {
  await rm(dir, { recursive: true, force: true });
});

describe("chain notes", () => {
  it("finds the chain from the CLI session id and stamps the writer", async () => {
    const deps = fakeChainDeps({ book: [chain], sessions });
    const { note } = await postChainNote(
      deps,
      { fromSessionId: "cli-123", text: "tests green" },
      dir,
    );
    expect(note).toMatchObject({ author: "sess-worker", authorName: "worker", kind: "note" });
    await postChainNote(
      deps,
      { chain: "board access", text: "ship by friday", kind: "summary", asHuman: true },
      dir,
    );
    const notes = await readChainNotes(chain.id!, dir);
    expect(notes.map((n) => [n.author, n.kind])).toEqual([
      ["sess-worker", "note"],
      ["you", "summary"],
    ]);
    const text = await chainNotesFor(deps, { chain: chain.id }, undefined, dir);
    expect(text).toContain("ship by friday");
    expect(text).toContain("tests green");
    const json = await chainNotesJson(deps, { chain: chain.id }, undefined, dir);
    expect(json).toMatchObject({
      chain: chain.id,
      name: "Board access",
      summary: { text: "ship by friday", kind: "summary" },
    });
    expect(json.notes.map((n) => n.text)).toEqual(["tests green"]);
  });

  it("refuses a session outside any chain and an id that leaves the directory", async () => {
    const deps = fakeChainDeps({ book: [{ ...chain, members: [] }], sessions });
    await expect(postChainNote(deps, { fromSessionId: "cli-123", text: "x" }, dir)).rejects.toThrow(
      /not in a chain/,
    );
    expect(() => chainNotesPath("../etc", dir)).toThrow();
  });

  it("keeps loading old notes and filters by kind, with attachments", async () => {
    const deps = fakeChainDeps({ book: [chain], sessions });
    const { appendFile } = await import("node:fs/promises");
    // A line written before kinds beyond note|summary and attachments existed.
    await appendFile(
      chainNotesPath(chain.id!, dir),
      '{"at":1,"author":"you","kind":"note","text":"old one"}\n',
    );
    await postChainNote(
      deps,
      {
        chain: chain.id,
        text: "read the spec",
        kind: "context",
        attachments: [
          { kind: "file", ref: "docs/spec.md" },
          { kind: "bogus" as "file", ref: "x" },
        ],
      },
      dir,
    );
    await postChainNote(deps, { chain: chain.id, text: "over to you", kind: "handoff" }, dir);
    const all = await chainNotesJson(deps, { chain: chain.id }, undefined, dir);
    expect(all.notes.map((n) => n.text)).toEqual(["old one", "read the spec", "over to you"]);
    const ctx = await chainNotesJson(deps, { chain: chain.id }, undefined, dir, "context");
    expect(ctx.notes).toEqual([
      expect.objectContaining({
        text: "read the spec",
        attachments: [{ kind: "file", ref: "docs/spec.md" }],
      }),
    ]);
    const text = await chainNotesFor(deps, { chain: chain.id }, undefined, dir, "context");
    expect(text).toContain("attached: file docs/spec.md");
    expect(text).not.toContain("old one");
  });

  it("hides a removed note from agents until it is restored, and never drops the line", async () => {
    const deps = fakeChainDeps({ book: [chain], sessions });
    const { appendFile } = await import("node:fs/promises");
    const file = chainNotesPath(chain.id!, dir);
    for (const text of ["first headline", "second headline"])
      await postChainNote(deps, { chain: chain.id, text, kind: "summary" }, dir);
    const headline = (await readChainNotes(chain.id!, dir))[1]!;
    const edit = (op: string) =>
      appendFile(
        file,
        JSON.stringify({ at: 9, author: "you", op, note: noteKey(headline) }) + "\n",
      );
    await edit("remove");
    const text = await chainNotesFor(deps, { chain: chain.id }, undefined, dir);
    expect(text).toContain("first headline");
    expect(text).not.toContain("second headline");
    await edit("restore");
    expect((await readChainNotes(chain.id!, dir)).map((n) => n.text)).toEqual([
      "first headline",
      "second headline",
    ]);
  });

  it("derives the same note id as the app", () => {
    // The same fixture and hash are in ChainNotesTests.swift.
    const note = {
      at: 1765800000000,
      author: "sess-1",
      kind: "note" as const,
      text: "línea 1\n“two” 🧵",
    };
    expect(noteKey(note)).toBe("bd2c9c7789824386c71caafe279956cff05845455a29b265008085ac0cfe410a");
  });

  it("skips a torn line instead of failing the read", async () => {
    const deps = fakeChainDeps({ book: [chain], sessions });
    await postChainNote(deps, { chain: chain.id, text: "one" }, dir);
    const { appendFile } = await import("node:fs/promises");
    await appendFile(chainNotesPath(chain.id!, dir), '{"broken"\n');
    await postChainNote(deps, { chain: chain.id, text: "two" }, dir);
    expect((await readChainNotes(chain.id!, dir)).map((n) => n.text)).toEqual(["one", "two"]);
    expect(await readFile(chainNotesPath(chain.id!, dir), "utf8")).toContain("broken");
  });
});
