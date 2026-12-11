import { afterEach, describe, expect, it } from "vitest";
import { mkdirSync, mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { AssistantStore } from "./assistant-store.ts";
import { AssistantPlan } from "./assistant-plan.ts";
import { SourcePageSchema, type ReadOnlySourceAdapter } from "./assistant-sources.ts";
import type { AssistantGenerationRequest, generateAssistant } from "./assistant-runner.ts";
import { createBeadsSource, createGithubSource, type GhRunner } from "./assistant-github-source.ts";
import type { BeadsBriefReader } from "./beads-brief.ts";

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
const board = (issues: { id: string; status: string; priority: number }[]) =>
  (async () => ({
    binding: {},
    detail: async () => ({}),
    board: async () => ({
      state: "available",
      issues: issues.map((i) => ({
        ...i,
        title: `Ticket ${i.id}`,
        updatedAt: now,
        ready: true,
        blocked: false,
      })),
    }),
  })) as unknown as () => Promise<BeadsBriefReader>;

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
      bind: board([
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
      bind: board([{ id: "jc-1", status: "open", priority: 1 }]),
      now: () => now,
    });
    await ingest(store, github);
    await ingest(store, beads);
    // Both tools now fail.
    const brokenGh = createGithubSource(store, { gh: failing, tracked: () => [], now: () => now });
    const brokenBd = createBeadsSource(store, {
      projects: async () => [{ path }],
      bind: (async () => {
        throw new Error("bd missing");
      }) as never,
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
});
