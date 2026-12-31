// `architecture_check` (juancode-mwep.5): agents edit a diagram's .c4 files with their own file
// tools, so this is where they learn what broke and which views they changed, and where the doc
// gets linked to the session, since a plain file edit does not say who made it.
//
// Not `likec4 validate`: it fails when a view arranged by hand is missing a new box.

import type { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { execFile } from "node:child_process";
import { mkdir, mkdtemp, realpath, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { basename, dirname, join, resolve } from "node:path";
import { promisify } from "node:util";
import { z } from "zod";
import { inspectArchitecture } from "./architecture.ts";
import { linkDocSession } from "./design-sessions.ts";
import { resolveDispatchOrigin } from "./dispatch-origin.ts";
import { ok, tool } from "./tool-result.ts";

const run = promisify(execFile);

/** The view hashes of the topic as last committed: {} for a new topic or outside git, null when
 *  the committed model itself does not load. Its source is copied out, never its configs. */
async function committedViews(dir: string): Promise<Record<string, string> | null> {
  const git = async (...args: string[]) =>
    (await run("git", ["-C", dir, ...args], { maxBuffer: 32 * 1024 * 1024 })).stdout;
  const listed = await git("ls-tree", "-r", "-z", "--name-only", "HEAD", "--", ".").catch(() => "");
  const files = listed.split("\0").filter((f) => /\.(c4|likec4)$/.test(f));
  if (!files.includes("model.c4")) return {};
  const temp = await mkdtemp(join(await realpath(tmpdir()), "juancode-architecture-head-"));
  try {
    const copy = join(temp, "architecture", basename(dir));
    for (const file of files) {
      await mkdir(dirname(join(copy, file)), { recursive: true });
      await writeFile(join(copy, file), await git("show", `HEAD:./${file}`));
    }
    const { errors, views } = await inspectArchitecture(join(copy, "model.c4"));
    return errors.length ? null : views;
  } finally {
    await rm(temp, { recursive: true, force: true });
  }
}

export async function checkArchitecture(path: string, fromSessionId?: string) {
  const abs = resolve(path);
  const { errors, warnings, views } = await inspectArchitecture(abs);
  // After the read, so a path that is not a diagram links nothing.
  const sessionId = fromSessionId?.trim()
    ? await resolveDispatchOrigin(fromSessionId).catch(() => null)
    : null;
  if (sessionId) linkDocSession(abs, sessionId);
  const before = errors.length ? null : await committedViews(dirname(abs));
  const changedViews = before && {
    added: Object.keys(views).filter((id) => !(id in before)),
    changed: Object.keys(views).filter((id) => id in before && before[id] !== views[id]),
    removed: Object.keys(before).filter((id) => !(id in views)),
  };
  return { ok: !errors.length, errors, warnings, changedViews };
}

export function registerArchitectureCheckTool(server: McpServer): void {
  server.registerTool(
    "architecture_check",
    {
      title: "Check an architecture diagram after editing it",
      description:
        "Run after editing the .c4 files of architecture/<topic>/. Returns errors and warnings with file and line, and the view ids added, changed or removed since the last commit (null while there are errors). Also links the diagram to your session in the juancode Architecture tab.",
      inputSchema: {
        path: z.string().min(1).describe("Absolute path of the topic's model.c4"),
        fromSessionId: z
          .string()
          .optional()
          .describe(
            "Your own session id ($CLAUDE_CODE_SESSION_ID, $CODEX_THREAD_ID, or a juancode session id)",
          ),
      },
    },
    tool(async ({ path, fromSessionId }) =>
      ok(JSON.stringify(await checkArchitecture(path, fromSessionId))),
    ),
  );
}
