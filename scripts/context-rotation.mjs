#!/usr/bin/env node
// Compares what a Claude session costs after a handoff, a /compact and Claude's own
// auto-compact, over the 20 model calls that follow each switch.
//   node scripts/context-rotation.mjs [--days 30]
// Read-only: ~/.claude/projects transcripts and ~/.juancode/data/context-rotations.jsonl.
// Tasks differ between groups, so read the medians as a trend. The cost of writing the
// note or the summary is not included.

import { existsSync, readFileSync, readdirSync, statSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import { pathToFileURL } from "node:url";
import { parseArgs } from "node:util";

const CALLS = 20;
const RELEVANT = /"usage"|"compact_boundary"|\/compact<\/command-name>|You are taking over from/;

/** One transcript: its model calls in order, and where its context was replaced. */
export function readTranscript(lines) {
  const calls = new Map();
  const switches = [];
  for (const line of lines) {
    if (!RELEVANT.test(line)) continue;
    let m;
    try {
      m = JSON.parse(line);
    } catch {
      continue; // a line still being written
    }
    if (m.isSidechain) continue;
    const message = m.message ?? {};
    if (m.type === "user") {
      const text = JSON.stringify(message.content ?? "").replaceAll('\\"', '"');
      if (calls.size === 0 && text.includes("You are taking over from the juancode session"))
        switches.push({ kind: "handoff", at: 0 });
      // The command is recorded after the boundary it made.
      const last = switches.at(-1);
      if (last?.kind === "manual compact" && /<command-args>.*oracle_session_search/.test(text))
        last.kind = "juancode compact";
    } else if (m.subtype === "compact_boundary") {
      const kind = m.compactMetadata?.trigger === "auto" ? "auto-compact" : "manual compact";
      switches.push({ kind, at: calls.size });
    } else if (m.type === "assistant" && message.usage && message.id) {
      // One request spans several lines: the last usage counts, the tool calls add up.
      const call = calls.get(message.id) ?? { model: message.model, searches: 0 };
      const u = message.usage;
      call.fresh = (u.input_tokens ?? 0) + (u.cache_creation_input_tokens ?? 0);
      call.cached = u.cache_read_input_tokens ?? 0;
      call.output = u.output_tokens ?? 0;
      for (const block of Array.isArray(message.content) ? message.content : []) {
        if (block.type === "tool_use" && block.name?.endsWith("oracle_session_search"))
          call.searches++;
      }
      calls.set(message.id, call);
    }
  }
  return { calls: [...calls.values()], switches };
}

const sum = (list, f) => list.reduce((n, x) => n + f(x), 0);

/** One row per switch followed by enough calls to compare. */
export function windows(transcripts) {
  return transcripts.flatMap((t) =>
    t.switches.flatMap((s, i) => {
      const end = Math.min(s.at + CALLS, t.switches[i + 1]?.at ?? Infinity);
      const w = t.calls.slice(s.at, end);
      if (w.length < CALLS) return [];
      return [
        {
          kind: s.kind,
          model: w[0].model,
          first: w[0].fresh + w[0].cached,
          last: w.at(-1).fresh + w.at(-1).cached,
          fresh: sum(w, (c) => c.fresh),
          cached: sum(w, (c) => c.cached),
          output: sum(w, (c) => c.output),
          searched: w.some((c) => c.searches > 0) ? 1 : 0,
        },
      ];
    }),
  );
}

export function median(values) {
  const v = [...values].sort((a, b) => a - b);
  const mid = v.length >> 1;
  return v.length % 2 ? v[mid] : (v[mid - 1] + v[mid]) / 2;
}

function table(rows) {
  const groups = new Map();
  for (const r of rows) {
    for (const key of [`${r.kind} · all models`, `${r.kind} · ${r.model}`])
      groups.set(key, [...(groups.get(key) ?? []), r]);
  }
  const k = (list, f) => `${Math.round(median(list.map((r) => r[f])) / 1000)}k`;
  return Object.fromEntries(
    [...groups].sort().map(([key, list]) => [
      key,
      {
        n: list.length,
        "ctx call 1": k(list, "first"),
        [`ctx call ${CALLS}`]: k(list, "last"),
        "new tokens": k(list, "fresh"),
        "cached reread": k(list, "cached"),
        output: k(list, "output"),
        "searched history": `${Math.round((100 * sum(list, (r) => r.searched)) / list.length)}%`,
      },
    ]),
  );
}

function main() {
  const { days } = parseArgs({ options: { days: { type: "string", default: "30" } } }).values;
  if (!/^[1-9]\d*$/.test(days)) throw new Error("--days must be a positive number");
  const since = Date.now() - Number(days) * 86_400_000;
  const root = join(homedir(), ".claude", "projects");
  const files = readdirSync(root, { withFileTypes: true })
    .filter((d) => d.isDirectory())
    .flatMap((d) => readdirSync(join(root, d.name)).map((f) => join(root, d.name, f)))
    .filter((f) => f.endsWith(".jsonl") && statSync(f).mtimeMs >= since);
  const transcripts = files.map((f) => readTranscript(readFileSync(f, "utf8").split("\n")));
  console.log(`Medians over the ${CALLS} model calls after each switch, last ${days} days`);
  console.table(table(windows(transcripts)));

  const log = join(homedir(), ".juancode", "data", "context-rotations.jsonl");
  if (!existsSync(log)) return console.log("No automatic rotations logged yet.");
  const counts = {};
  for (const line of readFileSync(log, "utf8").split("\n").filter(Boolean)) {
    const r = JSON.parse(line);
    if (Date.parse(r.at) < since) continue;
    const key = `${r.mode} ${r.event} (${r.provider})`;
    counts[key] = (counts[key] ?? 0) + 1;
  }
  console.log("Automatic rotations:");
  console.table(counts);
}

if (import.meta.url === pathToFileURL(process.argv[1]).href) main();
