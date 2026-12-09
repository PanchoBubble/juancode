// purge-resurrected-sessions: dry run writes nothing, --apply deletes only tombstoned
// sessions (and their rows) after a backup, and refuses while a daemon answers.
//
// Run: node --test scripts/purge-resurrected-sessions.test.mjs   (or `pnpm test:scripts`)

import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { after, test } from "node:test";
import { promisify } from "node:util";

const SCRIPT = join(import.meta.dirname, "purge-resurrected-sessions.mjs");
const dir = mkdtempSync(join(tmpdir(), "purge-resurrected-"));
after(() => rmSync(dir, { recursive: true, force: true }));
const db = join(dir, "juancoded-rust.db");
const mirror = join(dir, "mirror.db");

{
  const d = new DatabaseSync(db);
  d.exec(`
    PRAGMA journal_mode=WAL;
    CREATE TABLE sessions (id TEXT PRIMARY KEY, title TEXT NOT NULL, status TEXT NOT NULL,
      created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL, parent_session_id TEXT);
    CREATE TABLE scrollback (session_id TEXT PRIMARY KEY REFERENCES sessions(id) ON DELETE CASCADE, bytes BLOB);
    CREATE TABLE transcript_records (session_id TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE, seq INTEGER, record TEXT);
    CREATE TABLE forgotten_cli_sessions (cli_session_id TEXT PRIMARY KEY, session_id TEXT NOT NULL, at INTEGER NOT NULL);
    CREATE TABLE chain_members (kind TEXT NOT NULL, ref TEXT NOT NULL, chain_slug TEXT NOT NULL, added_at INTEGER NOT NULL);
    CREATE TABLE handoffs (id TEXT PRIMARY KEY, source_ref TEXT, target_ref TEXT);
    INSERT INTO sessions VALUES ('dead', 'resurrected', 'exited', 1, 2, NULL), ('live', 'kept', 'exited', 1, 2, NULL);
    INSERT INTO scrollback VALUES ('dead', x'00'), ('live', x'00');
    INSERT INTO transcript_records VALUES ('dead', 1, '{}'), ('live', 1, '{}');
    INSERT INTO forgotten_cli_sessions VALUES ('cli-dead', 'dead', 3);
    INSERT INTO chain_members VALUES ('session', 'dead', 'c', 1), ('session', 'live', 'c', 1), ('bead', 'dead', 'c', 1);
    INSERT INTO handoffs VALUES ('h', 'dead', 'live');
  `);
  d.close();
  const m = new DatabaseSync(mirror);
  m.exec(
    "CREATE TABLE sessions (id TEXT PRIMARY KEY); INSERT INTO sessions VALUES ('dead'), ('live');",
  );
  m.close();
}

const run = (...extra) =>
  promisify(execFile)(process.execPath, [SCRIPT, "--db", db, "--mirror", mirror, ...extra]);
const ids = (table, col = "session_id") => {
  const d = new DatabaseSync(db, { readOnly: true });
  const rows = d
    .prepare(`SELECT ${col} AS v FROM ${table} ORDER BY 1`)
    .all()
    .map((r) => r.v);
  d.close();
  return rows;
};

test("dry run reports and writes nothing", async () => {
  const before = readFileSync(db);
  const { stdout } = await run();
  assert.match(stdout, /daemon: not running/);
  assert.match(stdout, /sessions\s+1\n/);
  assert.match(stdout, /resurrected/);
  assert.match(stdout, /1 of these rows present/);
  assert.deepEqual(readFileSync(db), before);
  assert.deepEqual(ids("sessions", "id"), ["dead", "live"]);
});

test("--apply refuses while a daemon answers the run file's port", async () => {
  const server = createServer().listen(0, "127.0.0.1");
  await new Promise((r) => server.once("listening", r));
  writeFileSync(join(dir, "juancoded.run"), `pid=1\nport=${server.address().port}\n`);
  try {
    await assert.rejects(run("--apply"), (err) => err.code === 2 && /refusing/.test(err.stderr));
    assert.deepEqual(ids("sessions", "id"), ["dead", "live"]);
  } finally {
    server.close();
    rmSync(join(dir, "juancoded.run"));
  }
});

test("--apply backs up, then deletes only the tombstoned session and its rows", async () => {
  await run("--apply");
  assert.deepEqual(ids("sessions", "id"), ["live"]);
  assert.deepEqual(ids("scrollback"), ["live"]);
  assert.deepEqual(ids("transcript_records"), ["live"]);
  assert.deepEqual(ids("chain_members", "kind || ':' || ref"), ["bead:dead", "session:live"]);
  assert.deepEqual(ids("forgotten_cli_sessions"), ["dead"]); // tombstone kept
  assert.deepEqual(ids("handoffs", "source_ref"), ["dead"]); // history kept
  const backup = readdirSync(dir).find((f) => f.startsWith("juancoded-rust.db.bak-"));
  assert.ok(backup);
  const b = new DatabaseSync(join(dir, backup), { readOnly: true });
  assert.equal(b.prepare("SELECT count(*) AS n FROM sessions").get().n, 2);
  b.close();
});
