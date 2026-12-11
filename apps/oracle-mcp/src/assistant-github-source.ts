// Read-only work evidence for the daily brief: the owner's open PRs (GitHub search plus the
// daemon's tracked-PR list) and open beads tickets across juancode projects. Polled in the
// background like the other sources, never during the plan; one short record per PR/ticket.
import { execFile } from "node:child_process";
import { createHash } from "node:crypto";
import { lstat } from "node:fs/promises";
import { basename, join } from "node:path";
import { promisify } from "node:util";
import { bindBeadsBrief } from "./beads-brief.ts";
import { listProjects } from "./oracle.ts";
import { trackedPrs, type TrackedPrInfo } from "./native-events.ts";
import type { AssistantStore } from "./assistant-store.ts";
import type {
  Coverage,
  ReadOnlySourceAdapter,
  SourcePage,
  SourceRecord,
} from "./assistant-sources.ts";

const exec = promisify(execFile);
/** Records per source: the planner only takes a few of each kind, so more is just store churn. */
const MAX_RECORDS = 20;
const hash = (v: unknown) =>
  createHash("sha256").update(JSON.stringify(v)).digest("hex").slice(0, 32);

type Kind = "github" | "beads";
type Item = Omit<SourceRecord, "version" | "sourceKind" | "accountId" | "revision" | "fetchedAt">;

/** A whole-snapshot page: current items, plus a tombstone for each stored item that is gone. */
function snapshotPage(
  store: AssistantStore,
  kind: Kind,
  accountId: string,
  scope: string,
  items: Item[],
  now: string,
  partial?: string,
): SourcePage {
  const latest = new Map<string, SourceRecord>();
  for (const s of store.sources())
    if (s.sourceKind === kind && s.accountId === accountId) {
      const prev = latest.get(s.externalId);
      if (!prev || Date.parse(s.fetchedAt) >= Date.parse(prev.fetchedAt))
        latest.set(s.externalId, s);
    }
  const records: SourceRecord[] = items.map((item) => ({
    version: 1,
    sourceKind: kind,
    accountId,
    // Unchanged items keep their revision (no new row); one back after a tombstone needs a new one.
    revision: hash([item.text, item.occurredAt, latest.get(item.externalId)?.deleted ? now : 0]),
    fetchedAt: now,
    ...item,
  }));
  const live = new Set(records.map((r) => r.externalId));
  for (const s of latest.values())
    if (!live.has(s.externalId) && !s.deleted)
      records.push({
        version: 1,
        sourceKind: kind,
        accountId,
        externalId: s.externalId,
        revision: "gone:" + s.revision,
        threadId: s.threadId,
        authorId: s.authorId,
        occurredAt: s.occurredAt,
        fetchedAt: now,
        uri: s.uri,
        text: "",
        ownerAuthored: s.ownerAuthored,
        deleted: true,
      });
  return {
    version: 1,
    records,
    coverage: {
      version: 1,
      sourceKind: kind,
      accountId,
      scope,
      status: partial ? "partial" : "ok",
      lastSuccessAt: now,
      coveredFrom: null,
      coveredTo: now,
      reason: partial ?? null,
    },
    nextCursor: null,
  };
}

/** A failed read is a missing source for the brief, not a failed brief. */
function unavailablePage(kind: Kind, accountId: string, scope: string, reason: string): SourcePage {
  const coverage: Coverage = {
    version: 1,
    sourceKind: kind,
    accountId,
    scope,
    status: "unavailable",
    lastSuccessAt: null,
    coveredFrom: null,
    coveredTo: null,
    reason,
  };
  return { version: 1, records: [], coverage, nextCursor: null };
}

// ── GitHub ────────────────────────────────────────────────────────────────────

/** One GraphQL call covers both searches plus review decision and CI state (no per-PR fetches). */
const PR_QUERY = `fragment pr on PullRequest { number title url updatedAt isDraft reviewDecision repository { nameWithOwner } author { login } commits(last: 1) { nodes { commit { statusCheckRollup { state } } } } }
query { mine: search(query: "is:pr is:open archived:false author:@me", type: ISSUE, first: ${MAX_RECORDS}) { nodes { ...pr } } review: search(query: "is:pr is:open archived:false review-requested:@me", type: ISSUE, first: ${MAX_RECORDS}) { nodes { ...pr } } }`;

interface GqlPr {
  number?: number;
  title?: string;
  url?: string;
  updatedAt?: string;
  isDraft?: boolean;
  reviewDecision?: string | null;
  repository?: { nameWithOwner?: string };
  author?: { login?: string } | null;
  commits?: { nodes?: { commit?: { statusCheckRollup?: { state?: string } | null } }[] };
}

export type GhRunner = (args: string[], signal?: AbortSignal) => Promise<string>;
const runGh: GhRunner = async (args, signal) =>
  (await exec("gh", args, { timeout: 30_000, maxBuffer: 4 << 20, signal })).stdout;

/** Who the PR waits on, from the fields one search returns. */
function prLine(pr: GqlPr, mine: boolean, tracked?: TrackedPrInfo): string {
  const ci = pr.commits?.nodes?.[0]?.commit?.statusCheckRollup?.state;
  const failing = ci === "FAILURE" || ci === "ERROR" || tracked?.checks === "failing";
  const facts = [
    pr.isDraft ? "draft" : "",
    failing ? "checks failing" : ci === "PENDING" ? "checks pending" : "",
    pr.reviewDecision === "CHANGES_REQUESTED" ? "changes requested" : "",
    pr.reviewDecision === "APPROVED" ? "approved" : "",
    tracked ? `tracked in juancode (${tracked.state.replace("_", " ")})` : "",
  ].filter(Boolean);
  const waits = !mine
    ? `waiting on you to review (author @${pr.author?.login ?? "unknown"})`
    : failing || pr.reviewDecision === "CHANGES_REQUESTED" || pr.isDraft
      ? "your PR, waiting on you"
      : pr.reviewDecision === "APPROVED"
        ? "your PR, waiting on you to merge"
        : "your PR, waiting on reviewers";
  return [waits, ...facts].join("; ");
}

export function createGithubSource(
  store: AssistantStore,
  deps: { gh?: GhRunner; tracked?: () => TrackedPrInfo[] | null; now?: () => string } = {},
): ReadOnlySourceAdapter {
  const accountId = "gh";
  const scope = "open PRs you authored or were asked to review, and PRs juancode tracks";
  return {
    sourceKind: "github",
    accountId,
    scope,
    includesRecord: (r) => r.sourceKind === "github" && r.accountId === accountId,
    async readPage(request) {
      const now = deps.now?.() ?? new Date().toISOString();
      let data: { mine?: { nodes?: GqlPr[] }; review?: { nodes?: GqlPr[] } };
      try {
        const out = await (deps.gh ?? runGh)(
          ["api", "graphql", "-f", `query=${PR_QUERY}`],
          request?.signal,
        );
        data = (JSON.parse(out) as { data?: typeof data }).data ?? {};
      } catch {
        return unavailablePage("github", accountId, scope, "GitHub CLI read failed");
      }
      const tracked = (deps.tracked ?? trackedPrs)();
      const byUrl = new Map((tracked ?? []).map((t) => [t.url, t]));
      const items = new Map<string, Item>();
      const add = (pr: GqlPr, mine: boolean) => {
        if (!pr.url?.startsWith("https://") || !pr.number || items.has(pr.url)) return;
        const ref = `${pr.repository?.nameWithOwner ?? "?"}#${pr.number}`;
        items.set(pr.url, {
          externalId: pr.url,
          threadId: ref,
          authorId: pr.author?.login ?? "unknown",
          occurredAt: pr.updatedAt ?? now,
          uri: pr.url,
          text: `${ref} ${(pr.title ?? "").slice(0, 160)}\n${prLine(pr, mine, byUrl.get(pr.url))}`,
          ownerAuthored: mine,
        });
      };
      for (const pr of data.review?.nodes ?? []) add(pr, false);
      for (const pr of data.mine?.nodes ?? []) add(pr, true);
      // Tracked PRs the searches missed (another author's PR the owner watches).
      for (const t of tracked ?? [])
        add(
          {
            number: t.number,
            title: t.title,
            url: t.url,
            repository: { nameWithOwner: /github\.com\/([^/]+\/[^/]+)\//.exec(t.url)?.[1] },
          },
          true,
        );
      return snapshotPage(
        store,
        "github",
        accountId,
        scope,
        [...items.values()].slice(0, MAX_RECORDS),
        now,
        tracked ? undefined : "Tracked PR list not received from juancode yet",
      );
    },
  };
}

// ── Beads ─────────────────────────────────────────────────────────────────────

export interface BeadsDeps {
  projects?: () => Promise<{ path: string }[]>;
  bind?: typeof bindBeadsBrief;
  now?: () => string;
}

export function createBeadsSource(
  store: AssistantStore,
  deps: BeadsDeps = {},
): ReadOnlySourceAdapter {
  const accountId = "local";
  const scope = "open and in-progress beads tickets in juancode projects";
  return {
    sourceKind: "beads",
    accountId,
    scope,
    includesRecord: (r) => r.sourceKind === "beads" && r.accountId === accountId,
    async readPage() {
      const now = deps.now?.() ?? new Date().toISOString();
      let projects: { path: string }[];
      try {
        projects = await (deps.projects ?? listProjects)();
      } catch {
        return unavailablePage("beads", accountId, scope, "juancode project list unavailable");
      }
      const tickets: (Item & { rank: [number, number, number] })[] = [];
      let read = 0;
      let failed = 0;
      for (const project of projects) {
        const beads = join(project.path, ".beads");
        // A project without beads is not a failure.
        if (!(await lstat(beads).catch(() => null))?.isDirectory()) continue;
        try {
          const board = await (
            await (deps.bind ?? bindBeadsBrief)(
              { project: project.path, store: beads },
              process.env,
            )
          ).board();
          if (board.state === "unavailable") throw new Error(board.reason);
          read++;
          for (const t of board.issues) {
            if (t.status !== "open" && t.status !== "in_progress") continue;
            const updatedAt = t.updatedAt ?? now;
            tickets.push({
              externalId: `${project.path}#${t.id}`,
              threadId: t.id,
              authorId: "beads",
              occurredAt: updatedAt,
              uri: `juancode://beads/${encodeURIComponent(t.id)}`,
              text: `${t.id} [P${t.priority}, ${t.status}${t.blocked ? ", blocked" : t.ready ? ", ready" : ""}] ${t.title.slice(0, 160)}\nProject: ${basename(project.path)}`,
              ownerAuthored: true,
              rank: [t.status === "in_progress" ? 0 : 1, t.priority, -Date.parse(updatedAt)],
            });
          }
        } catch {
          failed++;
        }
      }
      if (failed && !read)
        return unavailablePage("beads", accountId, scope, "No beads store could be read");
      // In progress first, then priority, then most recently touched.
      tickets.sort(
        (a, b) => a.rank[0] - b.rank[0] || a.rank[1] - b.rank[1] || a.rank[2] - b.rank[2],
      );
      return snapshotPage(
        store,
        "beads",
        accountId,
        scope,
        tickets.slice(0, MAX_RECORDS).map(({ rank: _rank, ...item }) => item),
        now,
        failed ? `${failed} project beads store(s) unreadable` : undefined,
      );
    },
  };
}

/** The local work sources, for AssistantService's `sources` factory. */
export const loadWorkSources = (store: AssistantStore) => [
  createGithubSource(store),
  createBeadsSource(store),
];
