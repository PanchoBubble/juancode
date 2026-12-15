import { mkdtempSync, rmSync, writeFileSync, mkdirSync, readFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import {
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
    expect(docSession("/p/designs/a.fig")).toBe("s3");
    expect(docSessions("/p/designs/a.fig")).toEqual(["s1", "s3"]);
    expect(sessionDocs("s1")).toEqual(["/p/designs/a.fig"]);
    expect(docSession("/p/designs/b.fig")).toBe("s2");
    expect(docSession("/p/designs/c.fig")).toBeUndefined();
  });
  it("migrates legacy links, keeps same-name projects separate and dedupes retries", () => {
    const file = process.env.JUANCODE_DESIGN_SESSIONS_FILE!;
    mkdirSync(join(dir, "sub"));
    writeFileSync(file, JSON.stringify({ "/p/designs/a.fig": "s1" }));
    linkDocSession("/other/designs/a.fig", "s2");
    linkDocSession("/p/designs/../designs/a.fig", "s3");
    linkDocSession("/p/designs/a.fig", "s3");
    resetDocSessionsForTest();
    expect(docSessions("/p/designs/a.fig")).toEqual(["s1", "s3"]);
    expect(sessionDocs("s2")).toEqual(["/other/designs/a.fig"]);
    linkDocSession("/p/designs/a.fig", "s1");
    expect(docSessions("/p/designs/a.fig")).toEqual(["s3", "s1"]);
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
