// Durable author attribution and session history; edits never change the author.
import { mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, join, resolve } from "node:path";

export const designSessionsPath = () =>
  process.env.JUANCODE_DESIGN_SESSIONS_FILE || join(homedir(), ".juancode", "design-sessions.json");

type Record = { ids: string[]; author?: string; recipient?: string; legacy?: boolean };
type Links = Map<string, Record>;
let cache: Links | null = null;

function load(): Links {
  if (cache) return cache;
  let raw: unknown;
  try {
    raw = JSON.parse(readFileSync(designSessionsPath(), "utf8"));
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") return (cache = new Map());
    throw error; // Never overwrite unreadable history with an empty map.
  }
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) {
    throw new Error("Invalid design session history");
  }
  const links: Links = new Map();
  for (const [path, value] of Object.entries(raw)) {
    // Legacy files stored only the most recent session as a string.
    const record =
      value && typeof value === "object" && !Array.isArray(value) ? (value as Record) : undefined;
    const ids = record ? record.ids : typeof value === "string" ? [value] : value;
    if (
      record &&
      [record.author, record.recipient].some(
        (id) => id !== undefined && (typeof id !== "string" || !id.trim()),
      )
    )
      throw new Error("Invalid design session identity");
    if (!Array.isArray(ids) || !ids.every((id) => typeof id === "string" && id.length > 0)) {
      throw new Error(`Invalid design session history for ${path}`);
    }
    const key = resolve(path);
    links.set(key, {
      ids: [...new Set([...(links.get(key)?.ids ?? []), ...ids])],
      author: record ? record.author : ids[0],
      recipient: record?.recipient,
      legacy: record ? record.legacy : true,
    });
  }
  return (cache = links);
}

/** All linked sessions, in original association order. */
export function docSessions(path: string): string[] {
  return [...(load().get(resolve(path))?.ids ?? [])];
}

/** The author; legacy history uses its earliest retained association. */
export function docSession(path: string, evidence?: string): string | undefined {
  const record = load().get(resolve(path));
  return (record?.legacy ? evidence : undefined) ?? record?.author ?? evidence;
}

/** Includes documents no longer on disk: a removed design must not erase its output link.
 * Absolute paths provide project separation; never match by filename or ticket prefix. */
export function sessionDocs(sessionId: string): string[] {
  return [...load()]
    .filter(([, record]) => record.ids.includes(sessionId))
    .map(([path]) => path)
    .sort();
}

/** Atomic save before publishing in memory; failures are reported to the caller. */
export function linkDocSession(
  path: string,
  sessionId: string,
  explicit = false,
  evidence?: string,
): void {
  if (!sessionId.trim()) throw new Error("sessionId required");
  const key = resolve(path);
  const map = load();
  const record = map.get(key);
  const ids = record?.ids ?? [];
  const next = new Map(map);
  next.set(key, {
    ids: [...new Set([...ids, sessionId])],
    author: record?.author ?? (explicit ? undefined : (evidence ?? sessionId)),
    recipient: explicit ? sessionId : record?.recipient,
    legacy: record?.legacy,
  });
  const file = designSessionsPath();
  mkdirSync(dirname(file), { recursive: true });
  writeFileSync(`${file}.tmp`, JSON.stringify(Object.fromEntries(next), null, 2));
  renameSync(`${file}.tmp`, file);
  cache = next;
}

/** Tests: reload the durable book as a fresh sidecar would. */
export function resetDocSessionsForTest(): void {
  cache = null;
}

export function docRecipient(path: string): string | undefined {
  return load().get(resolve(path))?.recipient;
}
