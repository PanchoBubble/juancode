// Read-only reconstruction of workspace queue requests. Neither mailbox offsets
// nor routing receipts are advanced here: inspecting a queue must never replay work.
import { readFile, readdir } from "node:fs/promises";
import { isAbsolute, join } from "node:path";
import { oracleDir } from "./oracle.ts";
import { listDispatches, type DispatchRecord } from "./dispatch-registry.ts";

type Row = Record<string, unknown>;
const object = (value: unknown): Row =>
  value && typeof value === "object" && !Array.isArray(value) ? (value as Row) : {};
const nonempty = (value: unknown): value is string =>
  typeof value === "string" && value.trim().length > 0;

async function readOptional(file: string): Promise<string> {
  try {
    return await readFile(file, "utf8");
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") return "";
    throw error;
  }
}

function request(raw: Row, outcome: Row = {}): DispatchRecord | null {
  if (
    !nonempty(raw.dispatchId) ||
    !nonempty(raw.project) ||
    !isAbsolute(raw.project) ||
    !nonempty(raw.ticket) ||
    !nonempty(raw.fromSessionId)
  )
    return null;
  return {
    dispatchId: raw.dispatchId,
    project: raw.project,
    ticket: raw.ticket,
    fromSessionId: raw.fromSessionId,
    prompt: typeof raw.prompt === "string" ? raw.prompt : "",
    provider: typeof raw.provider === "string" ? raw.provider : "claude",
    worktree: raw.worktree === true,
    telegramChatId: null,
    outcome: outcome.started === true ? "started" : "queued",
    sessionId: typeof outcome.sessionId === "string" ? outcome.sessionId : null,
    error: null,
    at: typeof raw.at === "number" ? raw.at : 0,
  };
}

/** Exhaustive durable requests, including resolved receipts for open drilldowns.
 * Explicit associations only; never parse a prompt or infer an origin from idle
 * sessions. Missing stores are empty; unreadable stores withdraw the snapshot. */
export async function readWorkspaceDispatchRequests(): Promise<DispatchRecord[]> {
  const directory = join(oracleDir(), "workspace-routing");
  const [mailbox, files, recent] = await Promise.all([
    readOptional(join(oracleDir(), "dispatch.jsonl")),
    readdir(directory).catch((error: NodeJS.ErrnoException) => {
      if (error.code === "ENOENT") return [] as string[];
      throw error;
    }),
    listDispatches(Number.MAX_SAFE_INTEGER),
  ]);
  const records = new Map<string, DispatchRecord>();
  const add = (record: DispatchRecord | null) => {
    if (!record) return;
    const previous = records.get(record.dispatchId);
    if (
      previous &&
      (previous.project !== record.project ||
        previous.ticket !== record.ticket ||
        previous.fromSessionId !== record.fromSessionId)
    ) {
      throw new Error(`Conflicting workspace dispatch associations: ${record.dispatchId}`);
    }
    records.set(record.dispatchId, record);
  };
  // Only complete JSONL lines are durable. A writer may be appending the tail.
  for (const line of mailbox.split("\n").slice(0, -1)) {
    if (!line.trim()) continue;
    add(request(object(JSON.parse(line))));
  }
  for (const file of files.filter((name) => name.endsWith(".json"))) {
    const receipt = object(JSON.parse(await readFile(join(directory, file), "utf8")));
    if (receipt.state !== "done") continue;
    const input = object(JSON.parse(String(receipt.input)));
    const nested = object(input.input);
    const args = nonempty(nested.requestId) ? nested : input;
    if (!nonempty(args.requestId)) continue;
    const value = object(receipt.value);
    const dispatch = nonempty(value.dispatchId) ? value : object(value.dispatch);
    // A duplicate receipt points at another request's dispatch. Its own origin
    // must never rebind that dispatch into a different chain or project.
    if (dispatch.state === "duplicate") continue;
    add(
      request(
        {
          ...args,
          dispatchId: dispatch.dispatchId,
          ticket: input.ticket ?? value.ticket,
        },
        dispatch,
      ),
    );
  }
  // Recent records carry timestamps and the full original request when present.
  for (const record of recent) {
    if (request(record as unknown as Row)) add(record);
  }
  return [...records.values()].sort(
    (a, b) => b.at - a.at || a.dispatchId.localeCompare(b.dispatchId),
  );
}
