// Beads-only decoding shared with the isolated Nod reader. No service startup.
/** Parse `bd … --json` stdout, tolerating empty output (→ null). */
export function parseBdJson(stdout: string): unknown {
  const trimmed = stdout.trim();
  if (!trimmed) return null;
  return JSON.parse(trimmed);
}

export interface OracleIssue {
  id: string;
  title: string;
  status: string;
  priority: number;
  issueType: string;
  parent: string | null;
  ready: boolean;
  /** What this issue depends on, with bd's edge type (`blocks`, `parent-child`, …). */
  deps: { id: string; type: string }[];
  updatedAt: string | null;
  closedAt: string | null;
}

function asRecord(v: unknown): Record<string, unknown> {
  return v && typeof v === "object" ? (v as Record<string, unknown>) : {};
}

const str = (v: unknown): string | null => (typeof v === "string" && v ? v : null);

/** Map `bd list --json` rows onto the console's issue shape. */
export function toIssues(rows: unknown, readyIds: ReadonlySet<string>): OracleIssue[] {
  if (!Array.isArray(rows)) return [];
  return rows
    .map(asRecord)
    .filter((r) => typeof r.id === "string" && r.id.length > 0)
    .map((r) => {
      const id = String(r.id);
      const deps = (Array.isArray(r.dependencies) ? r.dependencies : [])
        .map(asRecord)
        .map((d) => ({ id: str(d.depends_on_id) ?? "", type: str(d.type) ?? "blocks" }))
        .filter((d) => d.id && d.id !== id);
      return {
        id,
        title: str(r.title) ?? "",
        status: str(r.status) ?? "open",
        priority: typeof r.priority === "number" ? r.priority : 2,
        issueType: str(r.issue_type) ?? "task",
        parent: str(r.parent) ?? deps.find((d) => d.type === "parent-child")?.id ?? null,
        ready: readyIds.has(id),
        deps,
        updatedAt: str(r.updated_at),
        closedAt: str(r.closed_at),
      };
    });
}
