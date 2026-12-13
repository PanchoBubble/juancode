// Project-scoped Beads evidence. No discovery, service startup or permissive fallback.
import { execFile } from "node:child_process";
import { lstat, readFile, readdir, realpath } from "node:fs/promises";
import { isAbsolute, join, normalize, relative, resolve } from "node:path";
import { promisify } from "node:util";
import { z } from "zod";
import { parseBdJson, toIssues } from "./beads-read.ts";

const exec = promisify(execFile);
const issueId = z.string().regex(/^[A-Za-z0-9][A-Za-z0-9._-]{0,80}$/);
const timestamp = z
  .string()
  .datetime({ offset: true })
  .refine((s) => !s.startsWith("0001-") && Number.isFinite(Date.parse(s)));
const row = z.object({
  id: issueId,
  title: z.string().max(2000),
  status: z.string().min(1),
  priority: z.number().int().min(0).max(4),
  updated_at: timestamp,
  closed_at: timestamp.nullish(),
  dependency_count: z.number().int().nonnegative(),
});
const rows = z.array(row).max(1001);
const edges = z
  .array(
    z.object({
      issue_id: issueId,
      depends_on_id: issueId,
      type: z.string().min(1),
    }),
  )
  .max(10000);

async function optionalFile(path: string): Promise<string> {
  try {
    const info = await lstat(path);
    if (!info.isFile() || info.size > 65536) throw new Error("Unsupported configuration file");
    return await readFile(path, "utf8");
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") return "";
    throw error;
  }
}

function activeLines(text: string): string[] {
  return text.split("\n").filter((line) => line.trim() && !line.trim().startsWith("#"));
}

const limits = { issues: 1000, ready: 1000, recentCompleted: 20 } as const;

function within(root: string, path: string): boolean {
  const r = relative(root, path);
  return r !== ".." && !r.startsWith("../") && !isAbsolute(r);
}

async function canonical(path: string): Promise<string> {
  if (!isAbsolute(path) || normalize(path) !== path || (await realpath(path)) !== path) {
    throw new Error("Noncanonical Beads binding");
  }
  return path;
}

async function noLinks(path: string, budget = { remaining: 10000 }): Promise<void> {
  const info = await lstat(path);
  if (--budget.remaining < 0 || (!info.isFile() && !info.isDirectory())) {
    throw new Error("Unsupported Beads store tree");
  }
  if (info.isDirectory()) {
    for (const entry of await readdir(path)) await noLinks(join(path, entry), budget);
  }
}

export interface BeadsBinding {
  project: string;
  store: string;
}

/** Inputs must already be canonical; unsupported routing/configuration fails closed.
 * env supplies inherited PATH/HOME/TMPDIR and is checked for Beads overrides.
 */
export async function bindBeadsBrief(
  binding: BeadsBinding,
  env: NodeJS.ProcessEnv,
  options?: { readTimeoutMs?: number; depBatchSize?: number },
) {
  const readTimeoutMs = options?.readTimeoutMs ?? 15000;
  const depBatchSize = options?.depBatchSize ?? 100;
  // Reject overrides rather than quietly serving a different database than the operator expects.
  if (Object.keys(env).some((key) => /^(BEADS|BD|DOLT)_/.test(key))) {
    throw new Error("Remove Beads environment overrides before binding the reader");
  }
  const project = await canonical(binding.project);
  const store = await canonical(binding.store);
  if (!within(project, store) || store === project || !store.endsWith("/.beads")) {
    throw new Error("Beads store must be a .beads directory inside the selected project");
  }
  const data = join(store, "embeddeddolt");
  const childEnv: NodeJS.ProcessEnv = {
    PATH: env.PATH,
    HOME: env.HOME,
    TMPDIR: env.TMPDIR,
    BEADS_DIR: store,
    BEADS_DB: data,
    BEADS_NO_TELEMETRY: "1",
    BD_METRICS_DISABLED: "true",
    BD_NO_GIT_OPS: "true",
    BD_NO_HOOKS: "true",
    BD_IMPORT_AUTO: "false",
    BD_EXPORT_AUTO: "false",
    BD_BACKUP_ENABLED: "false",
    DO_NOT_TRACK: "1",
  };
  let pinned: string | undefined;
  async function validate() {
    // Beads merges user config even with BEADS_DIR. Permit only inert telemetry/git
    // preferences; reject routing/store settings without opening any other database.
    if (!env.HOME) throw new Error("Missing inherited HOME");
    const globalConfigs = await Promise.all(
      [
        join(env.HOME, ".beads", "config.yaml"),
        join(env.HOME, ".config", "bd", "config.yaml"),
        join(env.HOME, "Library", "Application Support", "bd", "config.yaml"),
      ].map(optionalFile),
    );
    for (const config of globalConfigs) {
      if (
        activeLines(config).some(
          (line) =>
            !/^(?:metrics:|(?: {2}| {4})(?:disabled|notice_shown): (?:true|false)|(?: {2}| {4})endpoint: ["']?[A-Za-z0-9:/._?&=%+@-]*["']?|no-git-ops: (?:true|false))$/.test(
              line,
            ),
        )
      ) {
        throw new Error("Unsupported user Beads configuration");
      }
    }
    await canonical(project);
    await canonical(store);
    await canonical(data);
    await noLinks(store);
    const rootStore = join(project, ".beads");
    await canonical(rootStore);
    if (rootStore !== store) {
      const redirect = (await readFile(join(rootStore, "redirect"), "utf8")).trim();
      // Only a direct redirect to the explicitly approved store is supported.
      if (resolve(rootStore, redirect) !== store) throw new Error("Beads redirect mismatch");
    }
    if ((await readdir(store)).includes("redirect")) throw new Error("Beads store redirects");
    for (const name of ["config.local.yaml", "routes.jsonl", "routes.json"]) {
      if ((await readdir(store)).includes(name)) throw new Error("Unsupported Beads override");
    }
    const metadataText = await readFile(join(store, "metadata.json"), "utf8");
    const metadata = z
      .object({
        database: z.literal("dolt"),
        backend: z.literal("dolt"),
        dolt_mode: z.literal("embedded"),
        dolt_database: z.string().regex(/^[A-Za-z0-9_-]+$/),
        project_id: z.string().uuid(),
      })
      .strict()
      .parse(JSON.parse(metadataText));
    const config = await readFile(join(store, "config.yaml"), "utf8");
    // shortcut: only minimal embedded config is supported; expand after independent review.
    if (
      activeLines(config).some(
        (line) => !/^issue[-_]prefix:\s*["']?[A-Za-z0-9_-]+["']?\s*$/.test(line),
      )
    ) {
      throw new Error("Unsupported Beads store configuration");
    }
    const st = await lstat(store);
    const dt = await lstat(data);
    const identity = JSON.stringify([
      project,
      store,
      st.dev,
      st.ino,
      dt.dev,
      dt.ino,
      metadata,
      config,
      globalConfigs,
    ]);
    if (pinned !== undefined && identity !== pinned) throw new Error("Beads store changed");
    pinned = identity;
  }
  async function read(args: string[]): Promise<unknown> {
    await validate();
    const { stdout } = await exec(
      "bd",
      ["--readonly", "--sandbox", "--db", data, ...args, "--json"],
      {
        cwd: project,
        env: childEnv,
        timeout: readTimeoutMs,
        maxBuffer: 8 * 1024 * 1024,
        killSignal: "SIGKILL",
      },
    );
    await validate();
    return parseBdJson(stdout);
  }
  async function identity() {
    const where = z.object({ path: z.literal(store), database_path: z.literal(data) });
    where.parse(await read(["where"]));
  }
  await identity();

  async function board() {
    try {
      await identity();
      // Sequential reads avoid embedded-engine lock contention; this is not an atomic snapshot.
      const all = rows.parse(await read(["list", "--brief", "--all", "--limit", "1001"]));
      const ready = rows.parse(await read(["ready", "--brief", "--limit", "1001"]));
      const closed = rows.parse(
        await read(["list", "--brief", "--status", "closed", "--sort", "closed", "--limit", "21"]),
      );
      if (
        [all, ready, closed].some((list) => new Set(list.map((r) => r.id)).size !== list.length) ||
        ready.some((r) => r.status === "closed") ||
        (all.length <= limits.issues && ready.some((r) => !all.some((a) => a.id === r.id))) ||
        closed.some((r) => r.status !== "closed" || !r.closed_at)
      ) {
        throw new Error("Invalid board evidence");
      }
      const selected = all.slice(0, limits.issues);
      const dependencies: z.infer<typeof edges> = [];
      for (let offset = 0; offset < selected.length; offset += depBatchSize) {
        const ids = selected.slice(offset, offset + depBatchSize).map((r) => r.id);
        const result = await read(["dep", "list", ...ids]);
        // bd returns target tickets for one ID, but source/target edges for multiple IDs.
        dependencies.push(
          ...(ids.length === 1
            ? z
                .array(z.object({ id: issueId, dependency_type: z.string().min(1) }))
                .max(10000)
                .parse(result)
                .map((d) => ({ issue_id: ids[0]!, depends_on_id: d.id, type: d.dependency_type }))
            : edges.parse(result)),
        );
      }
      if (
        dependencies.length > 10000 ||
        new Set(dependencies.map((d) => JSON.stringify([d.issue_id, d.depends_on_id]))).size !==
          dependencies.length ||
        dependencies.some((d) => !selected.some((r) => r.id === d.issue_id)) ||
        selected.some(
          // bd list counts direct blocks only, including resolved targets; other edge types remain bounded above.
          (r) =>
            dependencies.filter((d) => d.issue_id === r.id && d.type === "blocks").length !==
            r.dependency_count,
        )
      ) {
        throw new Error("Incomplete dependency evidence");
      }
      const byId = new Map(all.map((r) => [r.id, r]));
      const readyIds = new Set(ready.slice(0, limits.ready).map((r) => r.id));
      const issues = toIssues(selected, readyIds)
        .filter((r) => r.status !== "closed")
        .map((r) => {
          const deps = dependencies.filter((d) => d.issue_id === r.id && d.type === "blocks");
          const unresolved = deps.filter(
            (d) => byId.has(d.depends_on_id) && byId.get(d.depends_on_id)!.status !== "closed",
          );
          const unknown = deps.some((d) => !byId.has(d.depends_on_id));
          return {
            id: r.id,
            title: r.title,
            status: r.status,
            priority: r.priority,
            updatedAt: r.updatedAt,
            closedAt: r.closedAt,
            ready: r.ready ? true : ready.length > limits.ready ? null : false,
            blocked: unresolved.length > 0 ? true : unknown ? null : false,
            blockingEdges: deps.map((d) => ({
              id: d.depends_on_id,
              status: byId.get(d.depends_on_id)?.status ?? "unknown",
            })),
          };
        });
      closed.sort((a, b) => Date.parse(b.closed_at!) - Date.parse(a.closed_at!));
      const recentCompleted = toIssues(closed.slice(0, limits.recentCompleted), new Set()).map(
        (r) => ({
          id: r.id,
          title: r.title,
          status: r.status,
          priority: r.priority,
          updatedAt: r.updatedAt,
          closedAt: r.closedAt,
        }),
      );
      return {
        state:
          all.length || ready.length || closed.length ? ("available" as const) : ("empty" as const),
        issues,
        recentCompleted,
        coverage: {
          issues: all.length > limits.issues ? ("partial" as const) : ("complete" as const),
          ready: ready.length > limits.ready ? ("partial" as const) : ("complete" as const),
          recentCompleted:
            closed.length > limits.recentCompleted ? ("partial" as const) : ("complete" as const),
          limits,
          scope:
            "Default bd issue filters; excludes hidden infrastructure, templates, gates and ephemeral work. Sequential reads, not an atomic snapshot. Blocked describes direct blocks edges only; bd ready also accounts for inherited and other scheduling constraints. Missing dependency targets have unknown status. Recent completed work is bounded, not lifetime history.",
        },
      };
    } catch {
      // Never turn a failed read into an empty board, or expose backend errors/paths/secrets.
      return unavailable;
    }
  }

  // Detail covers the visible board window; capped-out/filtered tickets are never fetched.
  async function detail(id: string) {
    // Check membership before show: never resolve an arbitrary/missing ID via another store.
    if (!issueId.safeParse(id).success) return unavailable;
    try {
      const evidence = await board();
      if (evidence.state === "unavailable") return evidence;
      const issue =
        evidence.issues.find((r) => r.id === id) ??
        evidence.recentCompleted.find((r) => r.id === id);
      if (!issue) {
        return evidence.coverage.issues === "partial" ||
          evidence.coverage.recentCompleted === "partial"
          ? unavailable
          : { state: "not_found" as const, id };
      }
      const [ticket] = z.tuple([detailRow]).parse(await read(["show", id]));
      if (
        ticket.id !== id ||
        ticket.status !== issue.status ||
        ticket.updated_at !== issue.updatedAt
      ) {
        return unavailable;
      }
      return {
        state: "available" as const,
        ticket: {
          ...issue,
          description: ticket.description ?? "",
          design: ticket.design ?? "",
          acceptanceCriteria: ticket.acceptance_criteria ?? "",
          notes: ticket.notes ?? "",
          issueType: ticket.issue_type ?? null,
          createdAt: ticket.created_at ?? null,
          closeReason: ticket.close_reason ?? null,
        },
        coverage: evidence.coverage,
      };
    } catch {
      return unavailable;
    }
  }

  return { binding: Object.freeze({ project, store }), board, detail };
}

const unavailable = {
  state: "unavailable",
  reason: "Bound Beads store or read evidence unavailable",
} as const;
const detailRow = row.omit({ dependency_count: true }).extend({
  description: z.string().max(100000).nullish(),
  design: z.string().max(100000).nullish(),
  acceptance_criteria: z.string().max(100000).nullish(),
  notes: z.string().max(100000).nullish(),
  issue_type: z.string().max(100).nullish(),
  created_at: timestamp.nullish(),
  close_reason: z.string().max(100000).nullish(),
});

export type BeadsBriefReader = Awaited<ReturnType<typeof bindBeadsBrief>>;
export type BeadsBriefResult = Awaited<ReturnType<BeadsBriefReader["board"]>>;
export type BeadsDetailResult = Awaited<ReturnType<BeadsBriefReader["detail"]>>;
