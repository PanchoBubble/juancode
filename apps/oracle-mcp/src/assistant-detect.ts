import { execFile } from "node:child_process";
import { createHash } from "node:crypto";
import { homedir } from "node:os";
import { z } from "zod";
import type { AssistantStore } from "./assistant-store.ts";

/** A check's cheap change detector (juancode-ia9j.30): runs before the model, no model itself. */
export const detectorSchema = z.discriminatedUnion("type", [
  z
    .object({
      type: z.literal("url"),
      url: z.string().url(),
      regex: z
        .string()
        .max(500)
        .optional()
        .describe("Only compare what this matches (its first group if it has one)"),
    })
    .strict(),
  z.object({ type: z.literal("command"), command: z.string().min(1).max(2000) }).strict(),
  z.object({ type: z.literal("source"), source: z.enum(["gmail", "slack", "calendar"]) }).strict(),
]);
export type Detector = z.infer<typeof detectorSchema>;

const TIMEOUT_MS = 30_000;
const SNAPSHOT_MAX = 32_000;
const DIFF_MAX = 4_000;
export const DETECTOR_FAILURE_LIMIT = 3;

/** What the detector saw; the stored baseline the next due time compares against. */
export const detectorStateSchema = z.object({
  /** canonical detector config: a changed detector starts a new baseline. */
  config: z.string(),
  hash: z.string().optional(),
  snapshot: z.string().optional(),
  failures: z.number().int().nonnegative(),
});
export type DetectorState = z.infer<typeof detectorStateSchema>;
export const detectorStateKey = (scheduleId: string) => `detector:${scheduleId}`;

function runCommand(command: string): Promise<string> {
  return new Promise((resolve, reject) =>
    execFile(
      "/bin/sh",
      ["-c", command],
      { cwd: homedir(), timeout: TIMEOUT_MS, maxBuffer: 4 * 1024 * 1024 },
      (error, stdout, stderr) =>
        error
          ? reject(new Error(`${error.message.split("\n")[0]} ${String(stderr).slice(0, 300)}`))
          : resolve(String(stdout)),
    ),
  );
}

async function fetchText(url: string): Promise<string> {
  const response = await fetch(url, { signal: AbortSignal.timeout(TIMEOUT_MS) });
  if (!response.ok) throw new Error(`GET ${url}: HTTP ${response.status}`);
  return response.text();
}

/** The text a detector compares. Throws on failure. */
export async function observe(detector: Detector, store: AssistantStore): Promise<string> {
  if (detector.type === "command") return runCommand(detector.command);
  if (detector.type === "source")
    return store
      .sourceCursors(detector.source)
      .map((c) => `${c.id} ${c.cursor}`)
      .join("\n");
  const body = await fetchText(detector.url);
  // The regex runs on the raw body (it may target attributes); without one an HTML page is diffed as visible text.
  if (!detector.regex) return /<(!doctype|html|body)\b/i.test(body) ? visibleText(body) : body;
  return [...body.matchAll(new RegExp(detector.regex, "g"))].map((m) => m[1] ?? m[0]).join("\n");
}

const ENTITIES: Record<string, string> = {
  amp: "&",
  lt: "<",
  gt: ">",
  quot: '"',
  apos: "'",
  nbsp: " ",
};

/** HTML to its visible text, one line per block element. shortcut: regex tag stripping, no real parser; fine for change detection. */
export function visibleText(html: string): string {
  return html
    .replace(/<!--[\s\S]*?-->/g, "")
    .replace(/<(script|style|noscript|template|svg|head)\b[\s\S]*?<\/\1\s*>/gi, "")
    .replace(
      /<\/?(p|div|br|li|ul|ol|tr|table|section|article|header|footer|nav|main|h[1-6]|pre|blockquote|hr)\b[^>]*>/gi,
      "\n",
    )
    .replace(/<[^>]*>/g, "")
    .replace(/&(#x[0-9a-f]+|#\d+|[a-z]+);/gi, (m, e: string) => {
      const code =
        e[0] === "#"
          ? Number.parseInt(
              e.slice(e[1]?.toLowerCase() === "x" ? 2 : 1),
              e[1]?.toLowerCase() === "x" ? 16 : 10,
            )
          : NaN;
      return Number.isNaN(code) ? (ENTITIES[e.toLowerCase()] ?? m) : String.fromCodePoint(code);
    })
    .split("\n")
    .map((l) => l.replace(/\s+/g, " ").trim())
    .filter(Boolean)
    .join("\n");
}

export const digest = (text: string) => createHash("sha256").update(text).digest("hex");
export const snapshotOf = (text: string) => text.slice(0, SNAPSHOT_MAX);

/** Lines only in `before` (-) and only in `after` (+), capped; order-insensitive by design. */
export function boundedDiff(before: string, after: string): string {
  const a = before.split("\n");
  const b = after.split("\n");
  const inA = new Set(a);
  const inB = new Set(b);
  const out = [
    ...a.filter((l) => !inB.has(l)).map((l) => `- ${l}`),
    ...b.filter((l) => !inA.has(l)).map((l) => `+ ${l}`),
  ].join("\n");
  if (!out) return "(changed, but no line was added or removed: only order or truncation)";
  return out.length > DIFF_MAX ? `${out.slice(0, DIFF_MAX)}\n… (diff truncated)` : out;
}
