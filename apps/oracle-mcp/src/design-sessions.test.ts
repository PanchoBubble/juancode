import { mkdtempSync, rmSync, writeFileSync, mkdirSync, readFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import {
  docRecipient,
  docSession,
  docSessions,
  sessionDocs,
  linkDocSession,
  resetDocSessionsForTest,
} from "./design-sessions.ts";

describe("design doc → session links", () => {
  let dir: string;
  beforeEach(() => {
    dir = mkdtempSync(join(tmpdir(), "design-sessions-"));
    process.env.JUANCODE_DESIGN_SESSIONS_FILE = join(dir, "sub", "links.json");
    resetDocSessionsForTest();
  });
  afterEach(() => {
    delete process.env.JUANCODE_DESIGN_SESSIONS_FILE;
    resetDocSessionsForTest();
    rmSync(dir, { recursive: true, force: true });
  });

  it("survives a restart", () => {
    linkDocSession("/p/designs/a.fig", "s1");
    linkDocSession("/p/designs/b.fig", "s2");
    linkDocSession("/p/designs/a.fig", "s3");
    resetDocSessionsForTest(); // a fresh sidecar reads the file
    expect(docSession("/p/designs/a.fig")).toBe("s1");
    expect(docSession("/p/designs/a.fig", "editor")).toBe("s1");
    expect(docSessions("/p/designs/a.fig")).toEqual(["s1", "s3"]);
    expect(sessionDocs("s1")).toEqual(["/p/designs/a.fig"]);
    expect(docSession("/p/designs/b.fig")).toBe("s2");
    expect(docSession("/p/designs/c.fig")).toBeUndefined();
  });
  it("migrates legacy links, keeps same-name projects separate and dedupes retries", () => {
    const file = process.env.JUANCODE_DESIGN_SESSIONS_FILE!;
    mkdirSync(join(dir, "sub"));
    writeFileSync(file, JSON.stringify({ "/p/designs/a.fig": "s1" }));
    expect(docSession("/p/designs/a.fig", "evidenced-author")).toBe("evidenced-author");
    linkDocSession("/other/designs/a.fig", "s2");
    linkDocSession("/p/designs/../designs/a.fig", "s3");
    linkDocSession("/p/designs/a.fig", "s3");
    resetDocSessionsForTest();
    expect(docSessions("/p/designs/a.fig")).toEqual(["s1", "s3"]);
    expect(sessionDocs("s2")).toEqual(["/other/designs/a.fig"]);
    linkDocSession("/p/designs/a.fig", "s1");
    expect(docSessions("/p/designs/a.fig")).toEqual(["s1", "s3"]);
  });
  it("keeps explicit recipients separate from authors across edits and reloads", () => {
    linkDocSession("/p/a.fig", "author");
    linkDocSession("/p/a.fig", "new-provider", true);
    linkDocSession("/p/a.fig", "editor");
    resetDocSessionsForTest();
    expect(docSession("/p/a.fig")).toBe("author");
    expect(docRecipient("/p/a.fig")).toBe("new-provider");
    expect(docSessions("/p/a.fig")).toEqual(["author", "new-provider", "editor"]);
  });
  it("records the first editor as author after an explicit recipient was picked", () => {
    linkDocSession("/p/a.fig", "recipient", true);
    linkDocSession("/p/a.fig", "author");
    linkDocSession("/p/a.fig", "later-editor");
    resetDocSessionsForTest();
    expect(docSession("/p/a.fig")).toBe("author");
    expect(docRecipient("/p/a.fig")).toBe("recipient");
  });
  it("recovers missing authors from durable edit evidence after a reload", () => {
    const file = process.env.JUANCODE_DESIGN_SESSIONS_FILE!;
    mkdirSync(join(dir, "sub"));
    writeFileSync(
      file,
      JSON.stringify({ "/p/a.fig": { ids: ["recipient"], recipient: "recipient" } }),
    );
    resetDocSessionsForTest();
    expect(docSession("/p/a.fig", "original-author")).toBe("original-author");
    expect(docRecipient("/p/a.fig")).toBe("recipient");
    linkDocSession("/p/a.fig", "later-editor", false, "original-author");
    resetDocSessionsForTest();
    expect(docSession("/p/a.fig")).toBe("original-author");
    expect(docRecipient("/p/a.fig")).toBe("recipient");
  });
  it("recovers legacy array authors from evidence without losing editor history", () => {
    const file = process.env.JUANCODE_DESIGN_SESSIONS_FILE!;
    mkdirSync(join(dir, "sub"));
    writeFileSync(file, JSON.stringify({ "/p/a.fig": ["editor", "author"] }));
    expect(docSession("/p/a.fig")).toBe("editor");
    expect(docSession("/p/a.fig", "author")).toBe("author");
    linkDocSession("/p/a.fig", "explicit", true);
    resetDocSessionsForTest();
    expect(docSession("/p/a.fig", "author")).toBe("author");
    expect(docSessions("/p/a.fig")).toEqual(["editor", "author", "explicit"]);
  });
  it("carries a worktree edit's link to the copy that lands in the main checkout", () => {
    const main = join(dir, "repo");
    const tree = join(dir, "repo-worktrees", "slot-1");
    mkdirSync(join(tree, "designs"), { recursive: true });
    writeFileSync(join(tree, ".git"), `gitdir: ${main}/.git/worktrees/slot-1\n`);
    linkDocSession(join(tree, "designs", "a.fig"), "drawer");
    linkDocSession(join(main, "designs", "b.fig"), "owner-side");
    linkDocSession(join(main, "designs", "b.fig"), "picked", true);
    linkDocSession(join(tree, "designs", "b.fig"), "older-worktree");
    rmSync(tree, { recursive: true }); // swept before the owner looks
    resetDocSessionsForTest();
    expect(docSession(join(main, "designs", "a.fig"))).toBe("drawer");
    expect(docSessions(join(main, "designs", "a.fig"))).toEqual(["drawer"]);
    expect(docSession(join(main, "designs", "b.fig"))).toBe("owner-side");
    expect(docRecipient(join(main, "designs", "b.fig"))).toBe("picked");
  });
  it("reports save failures without publishing unsaved associations", () => {
    linkDocSession("/p/a.fig", "s1");
    mkdirSync(`${process.env.JUANCODE_DESIGN_SESSIONS_FILE!}.tmp`);
    expect(() => linkDocSession("/p/a.fig", "s2")).toThrow();
    expect(docSession("/p/a.fig")).toBe("s1");
    resetDocSessionsForTest();
    expect(docSessions("/p/a.fig")).toEqual(["s1"]);
  });
  it("refuses corrupt history without erasing existing associations", () => {
    const file = process.env.JUANCODE_DESIGN_SESSIONS_FILE!;
    mkdirSync(join(dir, "sub"));
    writeFileSync(file, "broken");
    expect(() => linkDocSession("/p/designs/a.fig", "s1")).toThrow();
    expect(readFileSync(file, "utf8")).toBe("broken");
  });
});
