#!/usr/bin/env node
// One-off cleanup for juancode-j06t (deleted sessions came back after a restart).
//
// Before 0018ae20 a deleted session was resurrected by the pty-exit upsert. Those
// rows are exactly the `sessions` whose id is in `forgotten_cli_sessions.session_id`,
// since only the delete path writes that table. (A deleted session that never had a
// cli_session_id left no tombstone and cannot be found this way.)
//
// Usage:
//   node scripts/purge-resurrected-sessions.mjs            dry run: counts + sample, writes nothing
//   node scripts/purge-resurrected-sessions.mjs --apply    delete (daemon must be stopped)
//   ... --db <path> --mirror <path>                        override paths (tests, copies)
//
// The tombstones in forgotten_cli_sessions are kept: they are what stops the
// conversation from being adopted again.
//
// The desktop mirror (~/.juancode/data/juancode-rust.db) is not written: the app's
// `backfill` drops every mirror row the daemon no longer lists on its next connect.
// The dry run reports how many are still there, so re-running it after the app is up
// shows whether that happened.

import { DatabaseSync } from "node:sqlite";
import { execFileSync } from "node:child_process";
import { connect } from "node:net";
import { once } from "node:events";
import { existsSync, readFileSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, resolve } from "node:path";

const args = process.argv.slice(2);
const value = (name, fallback) => {
  const i = args.indexOf(`--${name}`);
  return i >= 0 && args[i + 1] ? args[i + 1] : fallback;
};
const APPLY = args.includes("--apply");
const HOME = homedir();
const DB = resolve(value("db", `${HOME}/.juancode/rust-core/juancoded-rust.db`));
const MIRROR = resolve(value("mirror", `${HOME}/.juancode/data/juancode-rust.db`));

const die = (msg) => {
  console.error(`purge: ${msg}`);
  process.exit(2);
};

const DOOMED = "SELECT session_id FROM forgotten_cli_sessions";
// Deleted with the session: every table whose rows mean nothing without it. The
// FK tables cascade only when PRAGMA foreign_keys is on, so they are named here too.
const BY_SESSION_ID = [
  "scrollback",
  "queue",
  "transcript_cursors",
  "transcript_records",
  "diff_comments",
  "diff_reviews",
  "goals",
  "global_pause",
];
const DELETES = [
  ...BY_SESSION_ID.map((t) => [t, `${t} WHERE session_id IN (${DOOMED})`]),
  ["chain_members", `chain_members WHERE kind = 'session' AND ref IN (${DOOMED})`],
  ["sessions", `sessions WHERE id IN (${DOOMED})`],
];
// Reported, left alone: history (handoffs), or a pointer that just goes stale.
const KEPT = [
  ["handoffs", `handoffs WHERE source_ref IN (${DOOMED}) OR target_ref IN (${DOOMED})`],
  ["sessions (children: parent_session_id)", `sessions WHERE parent_session_id IN (${DOOMED})`],
  ["tracked_prs", `tracked_prs WHERE session_id IN (${DOOMED})`],
  ["dispatches", `dispatches WHERE session_id IN (${DOOMED})`],
];

// ---------------------------------------------------------------- liveness

async function listening(port) {
  const socket = connect({ port, host: "127.0.0.1" });
  socket.setTimeout(700);
  try {
    await Promise.race([
      once(socket, "connect"),
      once(socket, "timeout").then(() => {
        throw 0;
      }),
    ]);
    return true;
  } catch {
    return false;
  } finally {
    socket.destroy();
  }
}

/** Why the daemon looks alive for this DB; empty when it does not. */
async function daemonReasons(db) {
  const reasons = [];
  const runFile = `${dirname(db)}/juancoded.run`;
  if (existsSync(runFile)) {
    const kv = Object.fromEntries(
      readFileSync(runFile, "utf8")
        .split("\n")
        .filter((l) => l.includes("="))
        .map((l) => [l.slice(0, l.indexOf("=")), l.slice(l.indexOf("=") + 1)]),
    );
    const port = Number(kv.port) || 4290;
    if (await listening(port)) reasons.push(`juancoded answers :${port} (pid ${kv.pid})`);
  }
  let raw = "";
  try {
    raw = execFileSync("lsof", ["-nP", "-Fpc", "--", ...[db, `${db}-wal`].filter(existsSync)], {
      encoding: "utf8",
      stdio: ["ignore", "pipe", "ignore"],
    });
  } catch (err) {
    raw = err.stdout ?? ""; // lsof exits 1 if any named file is unheld, even when others are
  }
  let pid = null;
  for (const line of raw.split("\n")) {
    if (line.startsWith("p")) pid = line.slice(1);
    else if (line.startsWith("c") && pid)
      reasons.push(`pid ${pid} (${line.slice(1)}) has the DB open`);
  }
  return reasons;
}

// ---------------------------------------------------------------- main

const iso = (ms) => (ms ? new Date(ms).toISOString().slice(0, 16).replace("T", " ") : "-");
const count = (db, from) => db.prepare(`SELECT count(*) AS n FROM ${from}`).get().n;

async function main() {
  if (!existsSync(DB)) die(`no such database: ${DB}`);
  const reasons = await daemonReasons(DB);
  console.log(`daemon store: ${DB}`);
  console.log(
    reasons.length ? `daemon RUNNING:\n  ${reasons.join("\n  ")}` : "daemon: not running",
  );
  if (APPLY && reasons.length)
    die(
      "refusing --apply while the daemon runs (it would write the rows back). Nothing was written.",
    );

  // Dry run: immutable=1 takes no locks and writes nothing, not even -shm. It skips
  // the WAL, so against a live daemon the counts can lag its latest commits.
  const db = APPLY
    ? new DatabaseSync(DB)
    : new DatabaseSync(`file:${DB}?immutable=1`, { readOnly: true });

  const tables = new Set(
    db
      .prepare("SELECT name FROM sqlite_master WHERE type='table'")
      .all()
      .map((r) => r.name),
  );
  const deletes = DELETES.filter(([t]) => tables.has(t));
  const plan = deletes.map(([t, from]) => [t, count(db, from)]);

  console.log(`\n${APPLY ? "deleting" : "would delete"}:`);
  for (const [t, n] of plan) console.log(`  ${t.padEnd(20)} ${n}`);
  console.log("left alone (no FK; stale refs are harmless):");
  for (const [t, from] of KEPT)
    if (tables.has(t.split(" ")[0])) console.log(`  ${t.padEnd(20)} ${count(db, from)}`);

  const sample = db
    .prepare(
      `SELECT id, title, status, created_at, updated_at FROM sessions WHERE id IN (${DOOMED}) ORDER BY updated_at DESC LIMIT 15`,
    )
    .all();
  if (sample.length) {
    console.log(
      `\nsample (newest first, ${sample.length} of ${plan.find(([t]) => t === "sessions")[1]}):`,
    );
    for (const r of sample) {
      console.log(
        `  ${r.id.slice(0, 8)}  created ${iso(r.created_at)}  updated ${iso(r.updated_at)}  ${r.status.padEnd(8)} ${r.title.slice(0, 60)}`,
      );
    }
  }

  if (APPLY) {
    const stamp = new Date().toISOString().replace(/[-:]/g, "").replace(/\..+/, "");
    const backup = `${DB}.bak-${stamp}`;
    db.exec(`VACUUM INTO '${backup.replaceAll("'", "''")}'`); // one consistent file, WAL included
    console.log(`\nbacked up to ${backup}`);
    db.exec("BEGIN IMMEDIATE");
    try {
      for (const [t, from] of deletes) {
        const { changes } = db.prepare(`DELETE FROM ${from}`).run();
        console.log(`  ${t.padEnd(20)} ${changes} deleted`);
      }
      db.exec("COMMIT");
    } catch (err) {
      db.exec("ROLLBACK");
      die(`rolled back, nothing deleted: ${err.message}`);
    }
  }

  // The mirror is the app's cache; its backfill drops rows the daemon no longer lists.
  if (existsSync(MIRROR)) {
    const ids = db
      .prepare(DOOMED)
      .all()
      .map((r) => r.session_id);
    const mirror = new DatabaseSync(`file:${MIRROR}?immutable=1`, { readOnly: true });
    const has = mirror.prepare("SELECT 1 FROM sessions WHERE id = ?");
    const n = ids.filter((id) => has.get(id)).length;
    mirror.close();
    console.log(
      `\ndesktop mirror ${MIRROR}: ${n} of these rows present` +
        (n
          ? " (the app drops them on its next connect, once the daemon no longer lists them)"
          : ""),
    );
  }
  db.close();
  if (!APPLY)
    console.log("\ndry run: nothing was written. --apply deletes (stop the daemon first).");
}

await main();
