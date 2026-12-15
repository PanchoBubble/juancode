// Durable design/session associations. The last session remains the reply target;
// earlier sessions keep their output links after another agent edits the same doc.
import { mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, join, resolve } from "node:path";

export const designSessionsPath = () =>
  process.env.JUANCODE_DESIGN_SESSIONS_FILE || join(homedir(), ".juancode", "design-sessions.json");

type Links = Map<string, string[]>;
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
    const ids = typeof value === "string" ? [value] : value;
    if (!Array.isArray(ids) || !ids.every((id) => typeof id === "string" && id.length > 0)) {
      throw new Error(`Invalid design session history for ${path}`);
    }
    const key = resolve(path);
    links.set(key, [...new Set([...(links.get(key) ?? []), ...ids])]);
  }
  return (cache = links);
}

/** All linked sessions, oldest association first, with the current reply target last. */
export function docSessions(path: string): string[] {
  return [...(load().get(resolve(path)) ?? [])];
}

/** The current reply target. Preserves the existing Designs viewer contract. */
export function docSession(path: string): string | undefined {
  return docSessions(path).at(-1);
}

/** Includes documents no longer on disk: a removed design must not erase its output link.
 * Absolute paths provide project separation; never match by filename or ticket prefix. */
export function sessionDocs(sessionId: string): string[] {
  return [...load()]
    .filter(([, ids]) => ids.includes(sessionId))
    .map(([path]) => path)
    .sort();
}

/** Atomic save before publishing in memory; failures are reported to the caller. */
export function linkDocSession(path: string, sessionId: string): void {
  if (!sessionId.trim()) throw new Error("sessionId required");
  const key = resolve(path);
  const map = load();
  const ids = map.get(key) ?? [];
  if (ids.at(-1) === sessionId) return;
  const next = new Map(map);
  next.set(key, [...ids.filter((id) => id !== sessionId), sessionId]);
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
