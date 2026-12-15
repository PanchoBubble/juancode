import { afterEach, beforeEach, expect, it } from "vitest";
import { appendFileSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { execFileSync } from "node:child_process";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { DISPATCH_REGISTRY_CAP, recordDispatch, type DispatchRecord } from "./dispatch-registry.ts";
import { getDispatchStatus, listWorkspaceDispatchStatuses } from "./dispatch-status.ts";
import { RoutingJournal } from "./routing-journal.ts";

let directory: string;
const previous = process.env.JUANCODE_ORACLE_DIR;
beforeEach(() => {
  directory = mkdtempSync(join(tmpdir(), "dispatch-queue-"));
  process.env.JUANCODE_ORACLE_DIR = directory;
});
afterEach(() => {
  if (previous === undefined) delete process.env.JUANCODE_ORACLE_DIR;
  else process.env.JUANCODE_ORACLE_DIR = previous;
  rmSync(directory, { recursive: true, force: true });
});

const pending = (dispatchId: string, project = "/project-a"): DispatchRecord => ({
  dispatchId,
  project,
  ticket: "shared-1",
  fromSessionId: "lead-a",
  prompt: "task",
  provider: "codex",
  worktree: false,
  telegramChatId: null,
  outcome: "queued",
  sessionId: null,
  error: null,
  at: 1,
});
const append = (file: string, value: unknown) =>
  appendFileSync(join(directory, file), JSON.stringify(value) + "\n");

function restartedQueue(): unknown {
  return JSON.parse(
    execFileSync(
      process.execPath,
      [
        "--import",
        "tsx",
        "--input-type=module",
        "-e",
        `import { listWorkspaceDispatchStatuses } from ${JSON.stringify(fileURLToPath(new URL("./dispatch-status.ts", import.meta.url)))};
     console.log(JSON.stringify(await listWorkspaceDispatchStatuses(async () => [])));`,
      ],
      { encoding: "utf8", timeout: 30000 },
    ),
  );
}

it("keeps old mailbox tickets beyond 200 requests and reconciles after a process restart without writes", async () => {
  for (const id of ["old-assigned", "old-failed"]) {
    append("dispatch.jsonl", pending(id));
    await recordDispatch(pending(id));
  }
  for (let i = 0; i < DISPATCH_REGISTRY_CAP + 5; i++) {
    await recordDispatch({
      ...pending(`new-${i}`, "/project-b"),
      fromSessionId: "lead-b",
      at: i + 2,
    });
  }
  expect(readFileSync(join(directory, "oracle-dispatches.json"), "utf8")).not.toContain(
    "old-assigned",
  );
  const queued = await listWorkspaceDispatchStatuses(async () => []);
  expect(queued.filter((row) => row.request?.project === "/project-a")).toHaveLength(2);
  expect(queued.find((row) => row.dispatchId === "old-assigned")).toMatchObject({
    request: { ticket: "shared-1", fromSessionId: "lead-a", outcome: "queued" },
    result: null,
  });
  append("dispatch-results.jsonl", {
    dispatchId: "old-assigned",
    project: "/project-a",
    ok: true,
    sessionId: "worker-a",
    at: 10,
  });
  append("dispatch-results.jsonl", {
    dispatchId: "old-failed",
    project: "/project-a",
    ok: false,
    error: "Spawn failed",
    at: 11,
  });
  const before = ["dispatch.jsonl", "dispatch-results.jsonl", "oracle-dispatches.json"].map(
    (file) => readFileSync(join(directory, file), "utf8"),
  );
  const restarted = restartedQueue();
  expect(await getDispatchStatus("old-assigned", async () => [])).toMatchObject({
    request: { project: "/project-a", ticket: "shared-1", fromSessionId: "lead-a" },
    result: { ok: true, sessionId: "worker-a" },
  });
  expect(restarted).toEqual(await listWorkspaceDispatchStatuses(async () => []));
  expect(restarted).toEqual(
    expect.arrayContaining([
      expect.objectContaining({
        dispatchId: "old-assigned",
        result: expect.objectContaining({ sessionId: "worker-a", ok: true }),
      }),
      expect.objectContaining({
        dispatchId: "old-failed",
        result: expect.objectContaining({ error: "Spawn failed", ok: false }),
      }),
    ]),
  );
  expect(
    ["dispatch.jsonl", "dispatch-results.jsonl", "oracle-dispatches.json"].map((file) =>
      readFileSync(join(directory, file), "utf8"),
    ),
  ).toEqual(before);
});

it("recovers confirmed workspace steps even before the flow receipt commits and retains terminal results", async () => {
  const journal = new RoutingJournal(join(directory, "workspace-routing"));
  const input = { requestId: "r", project: "/project-a", fromSessionId: "lead-a", text: "task" };
  const outcome = {
    dispatchId: "workspace",
    state: "queued",
    started: false,
    queued: true,
    sessionId: null,
  };
  await journal.run(
    "request:/project-a:r:dispatch",
    { ticket: "shared-1", input },
    async () => outcome,
  );
  append("dispatch-results.jsonl", {
    dispatchId: "workspace",
    project: "/project-a",
    ok: false,
    error: "Bad checkout",
    at: 20,
  });
  const rows = await listWorkspaceDispatchStatuses(async () => []);
  expect(rows).toMatchObject([
    {
      dispatchId: "workspace",
      request: { project: "/project-a", ticket: "shared-1", fromSessionId: "lead-a" },
      result: { ok: false },
    },
  ]);
  await journal.flow("request:/project-a:r", input, async () => ({
    ticket: "shared-1",
    action: "dispatched",
    sessionId: null,
    dispatch: outcome,
  }));
  expect(restartedQueue()).toEqual(rows);
});

it("does not infer ticket or origin and rejects conflicting project bindings", async () => {
  append("dispatch.jsonl", { ...pending("missing-ticket"), ticket: undefined });
  append("dispatch.jsonl", { ...pending("missing-origin"), fromSessionId: undefined });
  append("dispatch.jsonl", pending("valid"));
  append("dispatch-results.jsonl", {
    dispatchId: "valid",
    project: "/project-b",
    ok: true,
    sessionId: "foreign",
    at: 1,
  });
  expect(await listWorkspaceDispatchStatuses(async () => [])).toMatchObject([
    { dispatchId: "valid", result: null },
  ]);
  const journal = new RoutingJournal(join(directory, "workspace-routing"));
  await journal.run(
    "duplicate",
    {
      ticket: "shared-1",
      input: { requestId: "retry", project: "/project-b", fromSessionId: "lead-b" },
    },
    async () => ({ dispatchId: "valid", state: "duplicate", started: true, sessionId: "foreign" }),
  );
  expect(await listWorkspaceDispatchStatuses(async () => [])).toMatchObject([
    {
      dispatchId: "valid",
      request: { project: "/project-a", fromSessionId: "lead-a" },
      result: null,
    },
  ]);
  append("dispatch.jsonl", pending("valid", "/project-b"));
  await expect(listWorkspaceDispatchStatuses(async () => [])).rejects.toThrow(
    "Conflicting workspace dispatch associations",
  );
});

it("ignores incomplete mailbox tails but withdraws unreadable durable snapshots", async () => {
  append("dispatch.jsonl", pending("valid"));
  appendFileSync(join(directory, "dispatch.jsonl"), '{"dispatchId":');
  expect(await listWorkspaceDispatchStatuses(async () => [])).toHaveLength(1);
  writeFileSync(join(directory, "dispatch.jsonl"), "broken\n");
  await expect(listWorkspaceDispatchStatuses(async () => [])).rejects.toThrow();
});
