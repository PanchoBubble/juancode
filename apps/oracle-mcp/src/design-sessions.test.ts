import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { docSession, linkDocSession, resetDocSessionsForTest } from "./design-sessions.ts";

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
    expect(docSession("/p/designs/b.fig")).toBe("s2");
    expect(docSession("/p/designs/c.fig")).toBeUndefined();
  });
});
