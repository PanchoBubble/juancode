import { afterEach, describe, expect, it, vi } from "vitest";
import { mkdirSync, mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { AssistantStore } from "./assistant-store.ts";
import { AssistantPlan } from "./assistant-plan.ts";
import { SourcePageSchema, type ReadOnlySourceAdapter } from "./assistant-sources.ts";
import type { AssistantGenerationRequest, generateAssistant } from "./assistant-runner.ts";
import { createBeadsSource, createGithubSource, type GhRunner } from "./assistant-github-source.ts";
import { AssistantService } from "./assistant-service.ts";

const now = "2026-12-11T08:00:00.000Z";
const dirs: string[] = [];
afterEach(() => dirs.splice(0).forEach((d) => rmSync(d, { recursive: true, force: true })));

const pr = (number: number, extra: Record<string, unknown> = {}) => ({
  number,
  title: `PR ${number}`,
  url: `https://github.com/acme/app/pull/${number}`,
  updatedAt: now,
  isDraft: false,
  reviewDecision: null,
  repository: { nameWithOwner: "acme/app" },
  author: { login: "someone" },
  commits: { nodes: [{ commit: { statusCheckRollup: { state: "SUCCESS" } } }] },
  ...extra,
});
const gh =
  (mine: unknown[], review: unknown[]): GhRunner =>
  async () =>
    JSON.stringify({ data: { mine: { nodes: mine }, review: { nodes: review } } });
const failing: GhRunner = async () => {
  throw new Error("gh: not logged in");
};

function project() {
  const path = mkdtempSync(join(tmpdir(), "beads-src-"));
  dirs.push(path);
  mkdirSync(join(path, ".beads"));
  return path;
}
const board = (issues: { id: string; status: string; priority: number }[]) => async () =>
  issues.map((i) => ({
    ...i,
    title: `Ticket ${i.id}`,
    issueType: "task",
    parent: null,
    updatedAt: now,
    closedAt: null,
    ready: true,
    deps: [],
  }));

async function ingest(store: AssistantStore, adapter: ReadOnlySourceAdapter) {
  const page = SourcePageSchema.parse(await adapter.readPage());
  store.ingest({ sources: page.records, coverage: page.coverage, cursor: "" });
  return page;
}

async function plan(store: AssistantStore, adapters: ReadOnlySourceAdapter[]) {
  const requests: AssistantGenerationRequest[] = [];
  const generate = (async (request: AssistantGenerationRequest) => {
    requests.push(request);
    const ticket = request.evidence.find((e) => e.sourceKind === "beads");
    return {
      version: 1,
      suggestions: ticket
        ? [
            {
              workRef: JSON.stringify(["beads", "local", ticket.threadId]),
              title: "Finish the brief evidence ticket",
              whyNow: "It is in progress.",
              nextSteps: ["Review it"],
              uncertainty: "None",
              evidenceIds: [
                {
                  sourceKind: ticket.sourceKind,
                  accountId: ticket.accountId,
                  externalId: ticket.externalId,
                  revision: ticket.revision,
                },
              ],
            },
          ]
        : [],
    };
  }) as unknown as typeof generateAssistant;
  const result = await new AssistantPlan(store, {
    assistantId: "owner",
    threadScopes: {},
    coverageScopes: adapters.map(({ sourceKind, accountId, scope }) => ({
      sourceKind,
      accountId,
      scope,
    })),
    includesRecord: (r) => adapters.some((a) => a.includesRecord?.(r)),
    generate,
    now: () => now,
  }).refresh({
    occurrenceId: "day",
    assistantId: "owner",
    localDate: "2026-12-11",
    timezone: "UTC",
    dueAt: now,
    late: false,
    signal: new AbortController().signal,
  });
  return { result, request: requests[0]! };
}

describe("brief work sources", () => {
  it("puts PR and beads records in the plan request, and a suggestion can cite them", async () => {
    const store = new AssistantStore(":memory:");
    store.ensureAssistant("owner");
    const path = project();
    const github = createGithubSource(store, {
      gh: gh(
        [
          pr(1, {
            author: { login: "me" },
            commits: { nodes: [{ commit: { statusCheckRollup: { state: "FAILURE" } } }] },
          }),
        ],
        [pr(2)],
      ),
      tracked: () => [
        {
          number: 3,
          title: "Watched",
          url: "https://github.com/acme/lib/pull/3",
          cwd: "/x",
          state: "needs_decision",
          checks: "failing",
        },
      ],
      now: () => now,
    });
    const beads = createBeadsSource(store, {
      projects: async () => [{ path }],
      list: board([
        { id: "jc-1", status: "open", priority: 2 },
        { id: "jc-2", status: "in_progress", priority: 3 },
        { id: "jc-3", status: "blocked", priority: 0 },
      ]),
      now: () => now,
    });
    const ghPage = await ingest(store, github);
    expect(ghPage.records.map((r) => r.text.split("\n")[0])).toEqual([
      "acme/app#2 PR 2",
      "acme/app#1 PR 1",
      "acme/lib#3 Watched",
    ]);
    expect(ghPage.records[0]!.text).toContain("waiting on you to review");
    expect(ghPage.records[1]!.text).toContain("your PR, waiting on you; checks failing");
    const beadsPage = await ingest(store, beads);
    expect(beadsPage.records.map((r) => r.threadId)).toEqual(["jc-2", "jc-1"]);

    const { result, request } = await plan(store, [github, beads]);
    const kinds = request.evidence.map((e) => e.sourceKind);
    expect(kinds.filter((k) => k === "github")).toHaveLength(3);
    expect(kinds.filter((k) => k === "beads")).toHaveLength(2);
    expect(result.items).toHaveLength(1);
    expect(result.items![0]!.sourceRefs[0]!.sourceKind).toBe("beads");
  });

  it("a gh or bd failure is a missing source, not a failed brief", async () => {
    const store = new AssistantStore(":memory:");
    store.ensureAssistant("owner");
    const path = project();
    const github = createGithubSource(store, {
      gh: gh([], [pr(2)]),
      tracked: () => [],
      now: () => now,
    });
    const beads = createBeadsSource(store, {
      projects: async () => [{ path }],
      list: board([{ id: "jc-1", status: "open", priority: 1 }]),
      now: () => now,
    });
    await ingest(store, github);
    await ingest(store, beads);
    // Both tools now fail.
    const brokenGh = createGithubSource(store, { gh: failing, tracked: () => [], now: () => now });
    const brokenBd = createBeadsSource(store, {
      projects: async () => [{ path }],
      list: async () => {
        throw new Error("bd missing");
      },
      now: () => now,
    });
    expect((await ingest(store, brokenGh)).coverage.status).toBe("unavailable");
    expect((await ingest(store, brokenBd)).coverage.status).toBe("unavailable");
    const { result, request } = await plan(store, [brokenGh, brokenBd]);
    expect(request.evidence).toEqual([]);
    expect(result.brief.coverage.find((c) => c.sourceKind === "github")?.status).toBe(
      "unavailable",
    );
  });

  it("a PR that is no longer open is tombstoned and leaves the plan", async () => {
    const store = new AssistantStore(":memory:");
    store.ensureAssistant("owner");
    await ingest(
      store,
      createGithubSource(store, { gh: gh([], [pr(2), pr(4)]), tracked: () => [], now: () => now }),
    );
    const later = "2026-12-11T09:00:00.000Z";
    const github = createGithubSource(store, {
      gh: gh([], [pr(4)]),
      tracked: () => [],
      now: () => later,
    });
    const page = await ingest(store, github);
    expect(page.records.filter((r) => r.deleted).map((r) => r.threadId)).toEqual(["acme/app#2"]);
    // Unchanged PRs keep their revision, so a re-read adds no new row.
    expect(store.sources().filter((s) => s.threadId === "acme/app#4")).toHaveLength(1);
    const { request } = await plan(store, [github]);
    expect(request.evidence.map((e) => e.threadId)).toEqual(["acme/app#4"]);
  });

  const ids = (page: { records: { threadId: string; deleted?: boolean }[] }) =>
    page.records.filter((r) => !r.deleted).map((r) => r.threadId);

  it("keeps the projects already read on abort, and tombstones nothing it did not read", async () => {
    const store = new AssistantStore(":memory:");
    store.ensureAssistant("owner");
    const [a, b, c] = [project(), project(), project()];
    const projects = async () => [{ path: a }, { path: b }, { path: c }];
    const row = (id: string) => board([{ id, status: "open", priority: 1 }])();
    const all = createBeadsSource(store, {
      projects,
      list: (p) => row(p === a ? "a-1" : "x-" + p),
    });
    await ingest(store, all);
    const stop = new AbortController();
    const cut = createBeadsSource(store, {
      projects,
      // The second read never returns; the abort has to cut it off.
      list: (p) => {
        if (p === a) return row("a-1");
        stop.abort();
        return new Promise<never>(() => {});
      },
    });
    const page = await cut.readPage({ limit: 100, maxBytes: 262_144, signal: stop.signal });
    expect(page.coverage.status).toBe("partial");
    expect(page.coverage.reason).toContain("2 of 3 projects not read");
    expect(ids(page)).toEqual(["a-1"]);
    expect(page.records.some((r) => r.deleted)).toBe(false);

    const broken = createBeadsSource(store, {
      projects,
      list: (p) => (p === b ? Promise.reject(new Error("bad store")) : row("k-" + p)),
    });
    const after = await ingest(store, broken);
    expect(ids(after)).toHaveLength(2);
    expect(after.records.filter((r) => r.deleted).map((r) => r.externalId)).not.toContain(
      `${b}#x-${b}`,
    );
  });

  it("the service stores a partial read that used up its time limit", async () => {
    const store = new AssistantStore(":memory:");
    const [a, b] = [project(), project()];
    const limit = new AbortController();
    const spy = vi.spyOn(AbortSignal, "timeout").mockReturnValue(limit.signal);
    const service = new AssistantService(store, {
      sources: () => [
        createBeadsSource(store, {
          projects: async () => [{ path: a }, { path: b }],
          list: (p) => {
            if (p === a) return board([{ id: "a-1", status: "open", priority: 1 }])();
            limit.abort();
            return new Promise<never>(() => {});
          },
        }),
      ],
    });
    try {
      const enable = (sourceKind: string, accountId: string) =>
        service.mutate({
          version: 1,
          key: sourceKind,
          type: "source",
          sourceKind,
          accountId,
          enabled: true,
          disclosure: "analysis-v1",
        });
      await enable("chat", "owner");
      await enable("beads", "local");
      await service.readSources(["beads"], true);
      await vi.waitFor(() => {
        const c = store.coverage().find((r) => r.sourceKind === "beads");
        expect(c?.lastSuccessAt).toBeTruthy();
        expect(c?.status).toBe("partial");
      });
      expect(store.sources().map((r) => r.threadId)).toEqual(["a-1"]);
    } finally {
      spy.mockRestore();
      await service.stop();
    }
  });
});
