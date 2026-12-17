// `pnpm jc analytics`: formatted summary, --days/--json passthrough, --clear needs --yes,
// and clear errors when juancoded is unreachable or too old.
//
// Run: node --test scripts/analytics.test.mjs   (or `pnpm test:scripts`)

import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { createServer } from "node:http";
import { join } from "node:path";
import { after, before, test } from "node:test";
import { promisify } from "node:util";

const SCRIPT = join(import.meta.dirname, "analytics.mjs");
const run = promisify(execFile);

const summary = {
  window: { fromMs: Date.UTC(2026, 11, 1), toMs: null },
  sessions: {
    total: 10,
    agent: 8,
    editor: 2,
    worktree: 5,
    mainCheckout: 5,
    dispatched: 3,
    promptFailures: 1,
    totalTokens: 12345,
    costUsd: 4.5,
    medianDurationMs: 90_000,
    p90DurationMs: 7_200_000,
  },
  lifecycle: {
    created: 10,
    createFailed: 1,
    resumed: 2,
    restartedFresh: 0,
    slept: 3,
    exited: 9,
    deleted: 4,
    promptFailed: 1,
  },
  providers: [
    {
      provider: "claude",
      sessions: 10,
      worktree: 5,
      totalTokens: 12345,
      costUsd: 4.5,
      avgDurationMs: 1,
      promptFailures: 1,
      createFailures: 1,
    },
  ],
  models: [{ model: "claude-sonnet-5-5", sessions: 10, totalTokens: 12345, costUsd: 4.5 }],
  ui: {
    topActions: [
      { name: "sidebar.toggle", kind: "click", source: "mouse", count: 42 },
      { name: "palette.open", kind: "shortcut", source: null, count: 7 },
    ],
    byCategory: [],
  },
  daily: [{ date: "2026-12-16", sessions: 4, uiEvents: 30, costUsd: 1.25 }],
};

const requests = [];
let server;
let mode = "ok"; // ok | old
let base;

before(async () => {
  server = createServer((req, res) => {
    requests.push(`${req.method} ${req.url}`);
    res.setHeader("content-type", "application/json");
    if (mode === "old") {
      res.statusCode = 501;
      return res.end("{}");
    }
    res.end(JSON.stringify(req.method === "DELETE" ? { deleted: 17 } : summary));
  });
  await new Promise((r) => server.listen(0, "127.0.0.1", r));
  base = `http://127.0.0.1:${server.address().port}`;
});
after(() => server.close());

// Resolves with the exit code instead of throwing, so failures can be asserted on.
const cli = async (args, url = base) => {
  try {
    const { stdout, stderr } = await run("node", [SCRIPT, ...args], {
      env: { ...process.env, JUANCODED_URL: url },
    });
    return { code: 0, stdout, stderr };
  } catch (e) {
    return { code: e.code, stdout: e.stdout, stderr: e.stderr };
  }
};

test("default output is a readable summary of the last 30 days", async () => {
  requests.length = 0;
  const { code, stdout } = await cli([]);
  assert.equal(code, 0);
  assert.deepEqual(requests, ["GET /api/analytics/summary?days=30"]);
  for (const want of [
    "Sessions",
    "Providers",
    "Models",
    "Top UI clicks",
    "Daily trend",
    "claude-sonnet-5-5",
    "sidebar.toggle",
    "click/mouse",
    "12,345",
    "$4.50",
    "2.0h",
    "2026-12-16",
  ]) {
    assert.match(stdout, new RegExp(want.replace(/[$.]/g, "\\$&")), want);
  }
});

test("--days is forwarded and --top limits the action table", async () => {
  requests.length = 0;
  const { stdout } = await cli(["--days", "7", "--top", "1"]);
  assert.deepEqual(requests, ["GET /api/analytics/summary?days=7"]);
  assert.match(stdout, /sidebar\.toggle/);
  assert.doesNotMatch(stdout, /palette\.open/);
});

test("--json emits the daemon response as valid JSON", async () => {
  const { stdout } = await cli(["--json", "--days", "all"]);
  assert.deepEqual(JSON.parse(stdout), summary);
});

test("--clear refuses without --yes and sends nothing", async () => {
  requests.length = 0;
  const { code, stderr } = await cli(["--clear"]);
  assert.notEqual(code, 0);
  assert.match(stderr, /--yes/);
  assert.deepEqual(requests, []);
});

test("--clear --yes deletes events and reports the count", async () => {
  requests.length = 0;
  const { code, stdout } = await cli(["--clear", "--yes"]);
  assert.equal(code, 0);
  assert.deepEqual(requests, ["DELETE /api/analytics/events"]);
  assert.match(stdout, /deleted 17/);
});

test("an older daemon (501) exits non-zero with a restart hint", async () => {
  mode = "old";
  const { code, stderr } = await cli([]);
  mode = "ok";
  assert.notEqual(code, 0);
  assert.match(stderr, /predates analytics/);
});

test("an unreachable daemon exits non-zero with a clear message", async () => {
  const { code, stderr } = await cli([], "http://127.0.0.1:1");
  assert.notEqual(code, 0);
  assert.match(stderr, /not reachable/);
});
