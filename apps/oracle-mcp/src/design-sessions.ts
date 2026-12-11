// Which juancode session last edited each design doc (juancode-khpn.4): the Designs
// viewer's "Edited by" link and where the owner's comments go by default. Kept in a
// small JSON file so a sidecar restart does not blank every link. Not in the doc's
// committed side store: session ids do not belong in git.

import { mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, join } from "node:path";

export const designSessionsPath = () =>
  process.env.JUANCODE_DESIGN_SESSIONS_FILE || join(homedir(), ".juancode", "design-sessions.json");

let cache: Map<string, string> | null = null;

function load(): Map<string, string> {
  if (cache) return cache;
  try {
    const raw = JSON.parse(readFileSync(designSessionsPath(), "utf8")) as Record<string, unknown>;
    cache = new Map(
      Object.entries(raw).filter((e): e is [string, string] => typeof e[1] === "string"),
    );
  } catch {
    cache = new Map(); // none yet, or unreadable: start empty rather than fail the tool
  }
  return cache;
}

/** The session linked to the doc at this absolute path, if any. */
export function docSession(path: string): string | undefined {
  return load().get(path);
}

/** Links the doc to the session and saves the map. shortcut: entries for deleted docs or
 *  sessions are never pruned (the app ignores unknown ids); prune if the file grows. */
export function linkDocSession(path: string, sessionId: string): void {
  const map = load();
  if (map.get(path) === sessionId) return;
  map.set(path, sessionId);
  const file = designSessionsPath();
  try {
    mkdirSync(dirname(file), { recursive: true });
    writeFileSync(`${file}.tmp`, JSON.stringify(Object.fromEntries(map), null, 2));
    renameSync(`${file}.tmp`, file);
  } catch {
    // The link still holds in memory; losing it on restart is the old behavior.
  }
}

/** Tests: forget the in-memory copy so the next read loads the file. */
export function resetDocSessionsForTest(): void {
  cache = null;
}
