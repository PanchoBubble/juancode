#!/usr/bin/env node
// `pnpm jc analytics`: usage summary from juancoded's /api/analytics/* routes.
//   --days <7|30|90|all|N>  window (default 30)   --top <N>  UI actions shown (default 20)
//   --json                  raw summary JSON       --clear --yes  delete every recorded event
// Env: JUANCODED_URL (full base URL) or JUANCODED_PORT (default 4290).

/* global fetch, AbortSignal */
import { parseArgs } from "node:util";

const base = process.env.JUANCODED_URL ?? `http://127.0.0.1:${process.env.JUANCODED_PORT ?? 4290}`;

const fail = (msg) => {
  process.stderr.write(`analytics: ${msg}\n`);
  process.exit(1);
};

let args;
try {
  args = parseArgs({
    options: {
      days: { type: "string", default: "30" },
      top: { type: "string", default: "20" },
      json: { type: "boolean", default: false },
      clear: { type: "boolean", default: false },
      yes: { type: "boolean", default: false },
    },
    strict: true,
  }).values;
} catch (e) {
  fail(
    `${e.message}\nusage: pnpm jc analytics [--days 7|30|90|all|N] [--top N] [--json] [--clear --yes]`,
  );
}
if (args.days !== "all" && !/^[1-9]\d*$/.test(args.days))
  fail("--days must be all or a positive number");
if (!/^[1-9]\d*$/.test(args.top)) fail("--top must be a positive number");
if (args.clear && !args.yes)
  fail("--clear deletes every recorded analytics event; rerun with --clear --yes to confirm");

async function call(path, method = "GET") {
  let res;
  try {
    res = await fetch(base + path, { method, signal: AbortSignal.timeout(10_000) });
  } catch (e) {
    fail(
      `juancoded is not reachable at ${base} (${e.cause?.code ?? e.message}); start it with \`pnpm jc start\``,
    );
  }
  const text = await res.text();
  if (res.status === 501 || res.status === 404) {
    fail(
      `this juancoded predates analytics (HTTP ${res.status}); restart it with \`pnpm jc restart\``,
    );
  }
  if (!res.ok) fail(`juancoded answered HTTP ${res.status}: ${text.slice(0, 200)}`);
  try {
    return JSON.parse(text);
  } catch {
    return fail(`juancoded answered non-JSON: ${text.slice(0, 200)}`);
  }
}

if (args.clear) {
  const { deleted } = await call("/api/analytics/events", "DELETE");
  process.stdout.write(
    args.json ? `${JSON.stringify({ deleted })}\n` : `deleted ${deleted} analytics events\n`,
  );
  process.exit(0);
}

const s = await call(`/api/analytics/summary?days=${args.days}`);
if (args.json) {
  process.stdout.write(`${JSON.stringify(s, null, 2)}\n`);
  process.exit(0);
}

const n = (v) => (v ?? 0).toLocaleString("en-US");
const pct = (a, b) => (b ? `${Math.round((100 * a) / b)}%` : "-");
const usd = (v) => `$${(v ?? 0).toFixed(2)}`;
const dur = (ms) => {
  if (ms == null) return "-";
  const sec = Math.round(ms / 1000);
  if (sec < 60) return `${sec}s`;
  if (sec < 3600) return `${Math.round(sec / 60)}m`;
  return `${(sec / 3600).toFixed(1)}h`;
};
const day = (ms) => new Date(ms).toISOString().slice(0, 10);

// Left-align the first column, right-align the rest.
function table(header, rows) {
  const all = [header, ...rows].map((r) => r.map(String));
  const w = header.map((_, i) => Math.max(...all.map((r) => r[i].length)));
  return all
    .map((r) => "  " + r.map((c, i) => (i === 0 ? c.padEnd(w[i]) : c.padStart(w[i]))).join("  "))
    .join("\n");
}
const section = (title, body) => process.stdout.write(`\n${title}\n${body}\n`);

const { window: win, sessions: ss, lifecycle: lc } = s;
const from = win.fromMs ? day(win.fromMs) : "the beginning";
const to = win.toMs ? day(win.toMs) : "now";
process.stdout.write(
  `juancode usage: ${from} -> ${to}  (${args.days === "all" ? "all time" : `last ${args.days} days`})\n` +
    `  ${n(ss.total)} sessions, ${n(ss.totalTokens)} tokens, ~${usd(ss.costUsd)} est. cost\n`,
);

section(
  "Sessions",
  [
    `  total ${n(ss.total)}  (agent ${n(ss.agent)}, editor ${n(ss.editor)})`,
    `  worktree ${pct(ss.worktree, ss.total)}, main checkout ${pct(ss.mainCheckout, ss.total)}, dispatched ${pct(ss.dispatched, ss.total)}`,
    `  prompt failures ${n(ss.promptFailures)}`,
    `  duration median ${dur(ss.medianDurationMs)}, p90 ${dur(ss.p90DurationMs)}`,
    `  lifecycle: created ${n(lc.created)}, create_failed ${n(lc.createFailed)}, resumed ${n(lc.resumed)}, ` +
      `restarted_fresh ${n(lc.restartedFresh)}, slept ${n(lc.slept)}, exited ${n(lc.exited)}, deleted ${n(lc.deleted)}`,
  ].join("\n"),
);

section(
  "Providers",
  s.providers.length
    ? table(
        ["provider", "sessions", "worktree", "tokens", "est. cost", "failures"],
        s.providers.map((p) => [
          p.provider,
          n(p.sessions),
          pct(p.worktree, p.sessions),
          n(p.totalTokens),
          usd(p.costUsd),
          n(p.promptFailures + p.createFailures),
        ]),
      )
    : "  none",
);

section(
  "Models",
  s.models.length
    ? table(
        ["model", "sessions", "tokens", "est. cost"],
        s.models.map((m) => [m.model, n(m.sessions), n(m.totalTokens), usd(m.costUsd)]),
      )
    : "  none",
);

const actions = s.ui.topActions.slice(0, Number(args.top));
section(
  "Top UI clicks & shortcuts",
  actions.length
    ? table(
        ["action", "kind/source", "count"],
        actions.map((a) => [a.name, a.source ? `${a.kind}/${a.source}` : a.kind, n(a.count)]),
      )
    : "  none",
);

const maxEvents = Math.max(1, ...s.daily.map((d) => d.uiEvents));
section(
  "Daily trend",
  s.daily.length
    ? table(
        ["day", "sessions", "ui events", "est. cost", ""],
        s.daily.map((d) => [
          d.date,
          n(d.sessions),
          n(d.uiEvents),
          usd(d.costUsd),
          "#".repeat(Math.ceil((20 * d.uiEvents) / maxEvents)),
        ]),
      ).replace(/ +$/gm, "")
    : "  none",
);
