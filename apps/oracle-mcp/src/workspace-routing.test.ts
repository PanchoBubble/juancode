import {
  realpathSync,
  chmodSync,
  mkdtempSync,
  readFileSync,
  readdirSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it, vi } from "vitest";
import { RoutingJournal, SubmissionUncertain } from "./routing-journal.ts";
import {
  WorkspaceRouter,
  type WorkspaceRoutingDeps,
  type WorkspaceRequest,
} from "./workspace-routing.ts";
import { WorkspaceDecisions, type DecisionDeps } from "./workspace-decisions.ts";
import { createIssue } from "./oracle.ts";
import type { OracleIssue } from "./beads-read.ts";
import type { Chain } from "./native-events.ts";
import type { SessionSummary } from "./telegram-format.ts";

const dirs: string[] = [];
function journal() {
  const dir = mkdtempSync(join(tmpdir(), "workspace-routing-test-"));
  dirs.push(dir);
  return new RoutingJournal(dir);
}
afterEach(() => dirs.splice(0).forEach((dir) => rmSync(dir, { recursive: true, force: true })));
const issue = (id = "test-ab.1", title = "Recover sessions", issueType = "task"): OracleIssue => ({
  id,
  title,
  issueType,
  status: "open",
  priority: 2,
  parent: null,
  ready: true,
  deps: [],
  updatedAt: null,
  closedAt: null,
});
const session = (id: string, cwd = "/fixture/project"): SessionSummary => ({
  id,
  cwd,
  provider: "codex",
  title: id,
  status: "running",
  archived: false,
  updatedAt: 1,
});
const chain = (owner = true): Chain => ({
  slug: "chain",
  state: "active",
  createdAt: 1,
  closedAt: null,
  epic: "test-ab",
  members: [
    { kind: "session", ref: "child", ticket: "test-ab.1", addedAt: 1 },
    ...(owner
      ? [{ kind: "session" as const, ref: "owner", role: "orchestrator", addedAt: 1 }]
      : []),
  ],
});
const request: WorkspaceRequest = {
  requestId: "entry-1",
  project: "/fixture/project",
  text: "Fix session recovery",
};
function routing(over: Partial<WorkspaceRoutingDeps> = {}) {
  const deps: WorkspaceRoutingDeps = {
    issues: vi.fn(async () => [issue(), issue("test-ab", "Recovery", "epic")]),
    sessions: vi.fn(async () => [session("owner"), session("child")]),
    chains: () => [chain()],
    create: vi.fn(async () => "test-new"),
    dispatch: vi.fn(async () => ({
      dispatchId: "dispatch",
      state: "started" as const,
      started: true,
      queued: false,
      willStart: true,
      duplicateOf: null,
      sessionId: "new",
      ticket: "test-new",
      queuedReason: null,
      advice: "",
      message: "",
    })),
    deliver: vi.fn(async () => {}),
    ...over,
  };
  const j = journal();
  return {
    deps,
    j,
    router: new WorkspaceRouter(j, deps),
    restart: () => new WorkspaceRouter(new RoutingJournal(j.directory), deps),
  };
}
function decisions(over: Partial<DecisionDeps> = {}) {
  const deps: DecisionDeps = {
    sessions: vi.fn(async () => [session("owner"), session("child")]),
    chains: () => [chain()],
    create: vi.fn(async () => ({ ok: true, op: "create" })),
    close: vi.fn(async () => ({ ok: true, op: "close" })),
    deliver: vi.fn(async () => {}),
    notify: vi.fn(async () => ({ chatIds: [1] })),
    ...over,
  };
  const j = journal();
  return {
    deps,
    j,
    service: new WorkspaceDecisions(j, deps),
    restart: () => new WorkspaceDecisions(new RoutingJournal(j.directory), deps),
  };
}

// No live services, user repositories, tickets, sessions or notifications are touched.
describe("workspace request routing", () => {
  it("creates in the selected project with literal title/description and the delegated parent", async () => {
    const j = journal();
    const capture = join(j.directory, "capture.json");
    const bin = join(j.directory, "bd-fixture");
    writeFileSync(
      bin,
      `#!/usr/bin/env node
require('node:fs').writeFileSync(${JSON.stringify(capture)}, JSON.stringify({cwd:process.cwd(),args:process.argv.slice(2)}));
process.stdout.write(JSON.stringify({id:'fixture-abc.1'}));
`,
    );
    chmodSync(bin, 0o700);
    const previous = process.env.JUANCODE_BD_BIN;
    process.env.JUANCODE_BD_BIN = bin;
    try {
      const title = "--parent=wrong $(never-run) `never-run`";
      const description = "first line\nsecond line with 'quotes'";
      expect(
        (await createIssue({ cwd: j.directory, title, description, parent: "fixture-abc" })).id,
      ).toBe("fixture-abc.1");
      const call = JSON.parse(readFileSync(capture, "utf8"));
      expect(realpathSync(call.cwd)).toBe(realpathSync(j.directory));
      expect(call.args).toContain(`--title=${title}`);
      expect(call.args).toContain(`--description=${description}`);
      expect(call.args).toContain("--parent=fixture-abc");
    } finally {
      if (previous === undefined) delete process.env.JUANCODE_BD_BIN;
      else process.env.JUANCODE_BD_BIN = previous;
    }
  });

  it("retries read-only preflight failures without holding or creating work", async () => {
    let ready = false;
    const f = routing({ chains: () => (ready ? [chain()] : null) });
    await expect(f.router.submit(request)).rejects.toThrow(/snapshot unavailable/);
    expect(f.deps.create).not.toHaveBeenCalled();
    ready = true;
    expect(await f.restart().submit(request)).toMatchObject({ action: "dispatched" });
    expect(f.deps.create).toHaveBeenCalledTimes(1);
  });

  it("resumes an exact task title written as a natural-language request", async () => {
    const f = routing();
    expect(
      await f.router.submit({ ...request, text: 'Continue "Recover sessions"' }),
    ).toMatchObject({ action: "resumed", sessionId: "child" });
    expect(f.deps.create).not.toHaveBeenCalled();
  });

  it("refuses requests naming multiple tickets without picking the first", async () => {
    const f = routing();
    await expect(
      f.router.submit({ ...request, text: "Resume ticket test-ab.1 and ticket test-ab.2" }),
    ).rejects.toThrow(/multiple tasks/);
    expect(f.deps.create).not.toHaveBeenCalled();
    expect(f.deps.deliver).not.toHaveBeenCalled();
  });

  it("creates tracked direct work once across a sidecar restart, without resuming an unrelated session", async () => {
    const f = routing({ chains: () => [], sessions: async () => [session("untracked")] });
    const result = await f.router.submit(request);
    expect(result).toMatchObject({ ticket: "test-new", action: "dispatched" });
    expect(await f.restart().submit(request)).toEqual(result);
    expect(f.deps.create).toHaveBeenCalledExactlyOnceWith(
      request.project,
      request.text,
      false,
      undefined,
    );
    expect(f.deps.dispatch).toHaveBeenCalledTimes(1);
    expect(f.deps.deliver).not.toHaveBeenCalled();
  });
  it("creates an epic with an orchestrator when requested", async () => {
    const f = routing();
    await f.router.submit({ ...request, orchestrated: true });
    expect(f.deps.create).toHaveBeenCalledWith(request.project, request.text, true, undefined);
    expect(f.deps.dispatch).toHaveBeenCalledWith(
      expect.objectContaining({ role: "orchestrator", ticket: "test-new" }),
    );
  });
  it("resumes an exact named task in its original project, once", async () => {
    const f = routing();
    const input = { ...request, task: "Recover sessions" };
    expect(await f.router.submit(input)).toMatchObject({
      action: "resumed",
      sessionId: "child",
      ticket: "test-ab.1",
    });
    await f.restart().submit(input);
    expect(f.deps.deliver).toHaveBeenCalledTimes(1);
    expect(f.deps.create).not.toHaveBeenCalled();
    expect(f.deps.dispatch).not.toHaveBeenCalled();
  });
  it("recognizes a ticket named in natural language", async () => {
    const f = routing();
    await f.router.submit({ ...request, text: "Continue ticket test-ab.1 please" });
    expect(f.deps.deliver).toHaveBeenCalledWith(
      "child",
      expect.stringContaining("Continue ticket"),
    );
  });
  it("automatically creates delegated subtickets under the source ticket and inherits the chain", async () => {
    const f = routing();
    await f.router.submit({ ...request, fromSessionId: "owner" });
    expect(f.deps.create).toHaveBeenCalledWith(request.project, request.text, false, "test-ab");
    expect(f.deps.dispatch).toHaveBeenCalledWith(
      expect.objectContaining({ fromSessionId: "owner", ticket: "test-new" }),
    );
  });
  it("refuses cross-project delegation before creating work", async () => {
    const f = routing({ sessions: async () => [session("owner", "/other")] });
    await expect(f.router.submit({ ...request, fromSessionId: "owner" })).rejects.toThrow(
      /project/,
    );
    expect(f.deps.create).not.toHaveBeenCalled();
    expect(f.deps.dispatch).not.toHaveBeenCalled();
  });
  it("never resumes a same-ticket session from another project", async () => {
    const f = routing({ sessions: async () => [session("child", "/other")] });
    await f.router.submit({ ...request, task: "test-ab.1" });
    expect(f.deps.deliver).not.toHaveBeenCalled();
    expect(f.deps.dispatch).toHaveBeenCalledTimes(1);
  });
  it.each(["missing", "ambiguous"])(
    "refuses %s named work without creating a replacement",
    async (kind) => {
      const f = routing({
        issues: async () => (kind === "missing" ? [] : [issue(), issue("test-cd.1")]),
      });
      await expect(f.router.submit({ ...request, task: "Recover sessions" })).rejects.toThrow(
        /missing or ambiguous/,
      );
      expect(f.deps.create).not.toHaveBeenCalled();
    },
  );
  it.each(["create", "dispatch", "deliver"] as const)(
    "holds ambiguous %s acknowledgement failures across restart",
    async (kind) => {
      const f = routing({
        [kind]: vi.fn(async () => {
          throw new Error("lost ack after acceptance");
        }),
      });
      const input = kind === "deliver" ? { ...request, task: "test-ab.1" } : request;
      await expect(f.router.submit(input)).rejects.toThrow(/lost ack/);
      await expect(f.restart().submit(input)).rejects.toBeInstanceOf(SubmissionUncertain);
      expect(f.deps[kind]).toHaveBeenCalledTimes(1);
    },
  );
  it("reuses confirmed ticket and dispatch steps after a crash before the final receipt", async () => {
    const f = routing();
    await f.router.submit(request);
    // Simulate the final flow receipt not reaching disk while both side effects did.
    const path = readdirSync(f.j.directory)
      .map((p) => join(f.j.directory, p))
      .find((p) => {
        const r = JSON.parse(readFileSync(p, "utf8"));
        return r.value?.action === "dispatched";
      })!;
    const row = JSON.parse(readFileSync(path, "utf8"));
    row.state = "planned";
    delete row.value;
    writeFileSync(path, JSON.stringify(row));
    await f.restart().submit(request);
    expect(f.deps.create).toHaveBeenCalledTimes(1);
    expect(f.deps.dispatch).toHaveBeenCalledTimes(1);
    expect(f.deps.deliver).not.toHaveBeenCalled();
  });
  it("collapses concurrent retry attempts without creating a second ticket", async () => {
    let finish!: (id: string) => void;
    const f = routing({
      create: vi.fn(
        () =>
          new Promise<string>((r) => {
            finish = r;
          }),
      ),
    });
    const first = f.router.submit(request);
    await vi.waitFor(() => expect(finish).toBeTypeOf("function"));
    await expect(f.router.submit(request)).rejects.toBeInstanceOf(SubmissionUncertain);
    finish("test-new");
    await first;
    expect(f.deps.create).toHaveBeenCalledTimes(1);
  });
});

describe("orchestrated decisions", () => {
  const ask = {
    sessionId: "child",
    requestId: "question-1",
    text: "Keep partial lines?\nKeep / discard\nBlocked: recovery",
  };
  it("routes child decisions to the orchestrator without human notification, once across restart", async () => {
    const f = decisions();
    const d = await f.service.ask(ask);
    await f.restart().ask(ask);
    expect(d.target).toBe("owner");
    expect(f.deps.create).toHaveBeenCalledTimes(1);
    expect(f.deps.deliver).toHaveBeenCalledExactlyOnceWith(
      "owner",
      expect.stringContaining(ask.text),
    );
    expect(f.deps.notify).not.toHaveBeenCalled();
  });
  it("routes directly to the human when no orchestrator exists", async () => {
    const f = decisions({ chains: () => [chain(false)] });
    const d = await f.service.ask(ask);
    await f.restart().ask(ask);
    expect(d.target).toBe("human");
    expect(f.deps.notify).toHaveBeenCalledTimes(1);
    expect(f.deps.deliver).not.toHaveBeenCalled();
    await f.service.reply({ id: d.id, project: d.project, actor: "human", answer: "Keep" });
    expect(f.deps.close).toHaveBeenCalledExactlyOnceWith(d.id, "Keep");
    expect(f.deps.deliver).not.toHaveBeenCalled(); // daemon owns the human answer queue
  });
  it("escalates unresolved decisions with the original question and orchestrator context", async () => {
    const f = decisions();
    const child = await f.service.ask(ask);
    const escalated = await f.service.ask({
      sessionId: "owner",
      requestId: "escalate-1",
      escalationOf: child.id,
      text: "Retention needs an owner policy",
    });
    expect(escalated.target).toBe("human");
    expect(escalated.text).toContain(ask.text);
    expect(escalated.text).toContain("Retention needs an owner policy");
    expect(escalated.escalationOf).toBe(child.id);
    await expect(f.service.ask({ ...ask, escalationOf: child.id })).rejects.toThrow(
      /receiving orchestrator/,
    );
  });
  it("delivers an orchestrator answer to its child exactly once across restart", async () => {
    const f = decisions();
    const d = await f.service.ask(ask);
    const reply = { id: d.id, project: d.project, actor: "owner", answer: "Keep" };
    await f.service.reply(reply);
    await f.restart().reply(reply);
    expect(f.deps.close).toHaveBeenCalledTimes(1);
    expect(f.deps.deliver).toHaveBeenLastCalledWith("child", expect.stringContaining("Keep"));
    expect(f.deps.deliver).toHaveBeenCalledTimes(2); // initial question + one answer
    await expect(f.service.reply({ ...reply, answer: "Discard" })).rejects.toThrow(
      /different input/,
    );
    await expect(
      f.service.ask({ sessionId: "owner", text: "Escalate", escalationOf: d.id }),
    ).rejects.toThrow(/already answered/);
  });
  it.each(["project", "actor"] as const)("rejects replies with the wrong %s", async (field) => {
    const f = decisions();
    const d = await f.service.ask(ask);
    await expect(
      f.service.reply({
        id: d.id,
        project: d.project,
        actor: "owner",
        answer: "Keep",
        [field]: "wrong",
      }),
    ).rejects.toThrow(/does not match/);
    expect(f.deps.close).not.toHaveBeenCalled();
  });
  it("refuses changed ownership instead of delivering to a new project or owner", async () => {
    let book = [chain()];
    const f = decisions({ chains: () => book });
    const d = await f.service.ask(ask);
    book = [chain(false)];
    await expect(
      f.service.reply({ id: d.id, project: d.project, actor: "owner", answer: "Keep" }),
    ).rejects.toThrow(/ownership changed/);
    expect(f.deps.close).not.toHaveBeenCalled();
  });
  it("refuses cross-project orchestrators without pinging the human", async () => {
    const f = decisions({ sessions: async () => [session("child"), session("owner", "/other")] });
    await expect(f.service.ask(ask)).rejects.toThrow(/another project/);
    expect(f.deps.notify).not.toHaveBeenCalled();
    expect(f.deps.create).not.toHaveBeenCalled();
  });
  it.each(["create", "deliver", "notify"] as const)(
    "does not replay uncertain question %s after restart",
    async (kind) => {
      const f = decisions({
        [kind]: vi.fn(async () => {
          throw new Error("ambiguous submission");
        }),
        ...(kind === "notify" ? { chains: () => [chain(false)] } : {}),
      });
      await expect(f.service.ask(ask)).rejects.toThrow(/ambiguous submission/);
      await expect(f.restart().ask(ask)).rejects.toBeInstanceOf(SubmissionUncertain);
      expect(f.deps[kind]).toHaveBeenCalledTimes(1);
    },
  );
  it("never replays an answer after an ambiguous queue delivery", async () => {
    const f = decisions();
    const d = await f.service.ask(ask);
    f.deps.deliver = vi.fn(async () => {
      throw new Error("queue accepted but ack lost");
    });
    const reply = { id: d.id, project: d.project, actor: "owner", answer: "Keep" };
    await expect(f.service.reply(reply)).rejects.toThrow(/ack lost/);
    await expect(f.restart().reply(reply)).rejects.toBeInstanceOf(SubmissionUncertain);
    expect(f.deps.close).toHaveBeenCalledTimes(1);
    expect(f.deps.deliver).toHaveBeenCalledTimes(1);
  });
  it("finds the parent orchestrator for nested chains", async () => {
    const parent = {
      ...chain(),
      slug: "parent",
      members: chain().members.filter((m) => m.ref === "owner"),
    };
    const child = { ...chain(false), parent: "parent" };
    const f = decisions({ chains: () => [child, parent] });
    expect((await f.service.ask(ask)).target).toBe("owner");
  });
  it("fails closed on corrupt durable state", async () => {
    const j = journal();
    await j.run("key", {}, async () => true);
    writeFileSync(join(j.directory, readdirSync(j.directory)[0]!), "invalid JSON");
    const effect = vi.fn(async () => true);
    await expect(new RoutingJournal(j.directory).run("key", {}, effect)).rejects.toThrow();
    expect(effect).not.toHaveBeenCalled();
  });
});
