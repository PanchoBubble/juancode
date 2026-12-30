//! The schema, applied on every open.
//!
//! Migrations are numbered and idempotent: `user_version` records how far this file
//! has come, so opening an older database upgrades it in place and opening a current
//! one does nothing. A daemon that refused to start against last week's file would
//! make the restart guarantee worthless.

use anyhow::Result;
use rusqlite::Connection;

/// Ordered migrations. Append only — an existing entry is already in someone's file.
const MIGRATIONS: &[&str] = &[
    // 1: sessions, scrollback (with its grid), queue, tracked PRs, dispatch ledger.
    r#"
    CREATE TABLE sessions (
        id                TEXT PRIMARY KEY,
        provider          TEXT NOT NULL,
        cwd               TEXT NOT NULL,
        title             TEXT NOT NULL,
        status            TEXT NOT NULL,
        exit_code         INTEGER,
        created_at        INTEGER NOT NULL,
        updated_at        INTEGER NOT NULL,
        cli_session_id    TEXT,
        skip_permissions  INTEGER NOT NULL DEFAULT 0,
        worktree_path     TEXT,
        usage             TEXT,
        archived          INTEGER NOT NULL DEFAULT 0,
        dormant           INTEGER NOT NULL DEFAULT 0,
        kind              TEXT NOT NULL DEFAULT 'agent',
        parent_session_id TEXT,
        dispatch_id       TEXT
    );
    CREATE INDEX sessions_by_project ON sessions (cwd, created_at DESC);

    -- cols/rows are not metadata: without them the bytes can only be replayed by
    -- guessing a width, and a wrong guess garbles every hard wrap in the history.
    CREATE TABLE scrollback (
        session_id TEXT PRIMARY KEY REFERENCES sessions(id) ON DELETE CASCADE,
        cols       INTEGER NOT NULL,
        rows       INTEGER NOT NULL,
        bytes      BLOB NOT NULL
    );

    CREATE TABLE queue (
        id         TEXT PRIMARY KEY,
        session_id TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
        text       TEXT NOT NULL,
        created_at INTEGER NOT NULL,
        position   INTEGER NOT NULL
    );
    CREATE INDEX queue_by_session ON queue (session_id, position);

    CREATE TABLE tracked_prs (
        id         TEXT PRIMARY KEY,
        number     INTEGER NOT NULL,
        title      TEXT NOT NULL,
        url        TEXT NOT NULL,
        branch     TEXT NOT NULL,
        cwd        TEXT NOT NULL,
        session_id TEXT,
        state      TEXT NOT NULL,
        checks     TEXT NOT NULL,
        created_at INTEGER NOT NULL
    );

    CREATE TABLE dispatches (
        dispatch_id TEXT PRIMARY KEY,
        session_id  TEXT,
        created_at  INTEGER NOT NULL
    );
    "#,
    // 2: per-session goals. No `armed` column, and there is not meant to be one:
    // permission to start another round lives in daemon memory, so a restart always
    // comes back needing a fresh human authorization.
    //
    // No foreign key to `sessions` either. The goal plugin owns its own connection
    // and may mount before a session row is written, and a rail that refuses to
    // record a round cap because the session table is not ready yet is a rail that
    // fails open.
    r#"
    CREATE TABLE goals (
        session_id    TEXT PRIMARY KEY,
        objective     TEXT NOT NULL,
        phase         TEXT NOT NULL,
        revision      INTEGER NOT NULL,
        round_cap     INTEGER NOT NULL,
        rounds_used   INTEGER NOT NULL,
        block_code    TEXT,
        block_message TEXT,
        created_at    INTEGER NOT NULL,
        updated_at    INTEGER NOT NULL
    );
    CREATE INDEX goals_by_phase ON goals (phase);
    "#,
    // 3: where each session's transcript reader stopped.
    //
    // `cursor` is opaque on purpose: a claude cursor is a byte offset plus the file
    // identity it belongs to, an opencode one is a row key plus the tool calls still
    // in flight, and neither is this layer's business. `locator` is, though: a cursor
    // whose file the session no longer maps to is somebody else's offset, and
    // resuming from it would skip a whole transcript.
    //
    // `next_seq` is durable for the same reason the offset is. Records are promised
    // append-only per session, and a counter that restarted at zero would hand a
    // consumer two different records with the same sequence number.
    r#"
    CREATE TABLE transcript_cursors (
        session_id TEXT PRIMARY KEY REFERENCES sessions(id) ON DELETE CASCADE,
        source     TEXT NOT NULL,
        locator    TEXT NOT NULL,
        cursor     TEXT NOT NULL,
        next_seq   INTEGER NOT NULL,
        updated_at INTEGER NOT NULL
    );
    "#,
    // 4: the records themselves, so a pane opened after a restart has a history to
    // draw without re-parsing the CLI's own file from the top.
    //
    // The cursor above says where we stopped; it does not say what we read. Serving a
    // session's history off the source would mean a full re-parse of a jsonl that
    // routinely runs to tens of megabytes, on the open path, and it would come back
    // empty for any session whose CLI file has since been pruned or moved. So the
    // seam's output is cached here for the same reason the pty's bytes are cached in
    // `scrollback`: it is the second data plane, and both planes have to survive a
    // restart to be worth having.
    //
    // `record` is the whole `TranscriptRecord` as JSON, opaque to this layer. The
    // eight typed events are the transcripts crate's contract, not the store's, and a
    // column per field would have to be migrated every time that contract grows.
    //
    // `(session_id, seq)` is the identity: `seq` is promised append-only per session
    // across restarts, so the primary key is also the de-duplication rule for a poll
    // that re-read a record it had already stamped.
    r#"
    CREATE TABLE transcript_records (
        session_id TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
        seq        INTEGER NOT NULL,
        record     TEXT NOT NULL,
        PRIMARY KEY (session_id, seq)
    );
    "#,
    // 5: conversations a client has explicitly forgotten.
    //
    // A tombstone rather than nothing, because deleting a session's row makes its
    // `cli_session_id` unused again, and an unused conversation id is exactly what
    // `adopt_external` looks for: a delete would be undone by the next adopt or
    // discovery pass over the same CLI store (juancode-lxe3). The row is the id, not
    // the session, because the session is the thing that was thrown away and the
    // conversation is what must not come back.
    //
    // Retention pruning deliberately does NOT write here. "This project has too much
    // history" is not "forget this conversation", and tombstoning a pruned row would
    // make a whole project's worth of CLI conversations permanently un-adoptable.
    r#"
    CREATE TABLE forgotten_cli_sessions (
        cli_session_id TEXT PRIMARY KEY,
        session_id     TEXT NOT NULL,
        at             INTEGER NOT NULL
    );
    "#,
    // 6: what a tracked PR needs beyond its identity, now that something polls it.
    //
    // Migration 1 gave the table the row a sidebar draws — number, title, branch, the
    // session driving it — because that was all the watch list was. A poller needs two
    // more things, and both have to survive a restart to be worth having:
    //
    //   * `notifications`: decisions the agent refused to make on its own. Losing them
    //     on a restart loses the only record that a human was asked for something.
    //   * `baseline`: which comments and reviews have already been reacted to, and the
    //     last CI colour seen. Without it every restart re-baselines, so the poll after
    //     one is blind to whatever moved while the daemon was down.
    //
    // Both are JSON for the reason `transcript_records.record` is: a set of seen ids has
    // no column shape, and a column per notification field would need a migration every
    // time the engine's contract grows. `repo_nwo` is the identity an inbound GitHub
    // event carries, backfilled by the poll for rows written before it existed, and
    // `last_polled_at` is what the wire list is ordered by.
    r#"
    ALTER TABLE tracked_prs ADD COLUMN repo_nwo       TEXT;
    ALTER TABLE tracked_prs ADD COLUMN last_polled_at INTEGER;
    ALTER TABLE tracked_prs ADD COLUMN notifications  TEXT NOT NULL DEFAULT '[]';
    ALTER TABLE tracked_prs ADD COLUMN baseline       TEXT NOT NULL DEFAULT '{}';
    "#,
    // 7: the set a global pause is holding asleep.
    //
    // A table of its own rather than a column on `sessions`, because it is not a fact
    // about a session: `dormant` already says "asleep", and it has five producers (the
    // idle reaper, the live-session cap, a shutdown, a per-session `sleepSession` and
    // this pause). A play driven off `dormant` would wake sessions somebody slept
    // themselves weeks ago, so the pause needs its own record of WHICH rows it took.
    // Narrowing it back into a query over a persisted sleep reason is juancode-7dc5.
    //
    // No foreign key to `sessions`: a paused row that gets deleted while the pause is
    // in effect should drop out of the set silently, and a cascade would need the
    // sessions row to still exist at write time, which a rehydrate cannot promise.
    // The play filters on what the registry actually holds anyway.
    r#"
    CREATE TABLE global_pause (
        session_id TEXT PRIMARY KEY
    );
    "#,
    // 8: whose idea the title was.
    //
    // A column on `sessions` and not a table of its own, unlike `global_pause` above:
    // that one is a set the pause OWNS, with five other producers of `dormant` it must
    // not be confused with, whereas this is a fact about one row — the name in it came
    // from a person, so nothing derived may replace it.
    //
    // Persisted rather than kept in daemon memory, which is where the Swift core keeps
    // the identical flag (`Session.titleIsManual`). The desktop's mirror is a cache and
    // this daemon is the source of truth after a backfill, so a pin that died with the
    // process would be re-lost on the first OSC title after every restart — and a
    // restart is exactly when a resumed CLI repaints its window title.
    r#"
    ALTER TABLE sessions ADD COLUMN title_is_manual INTEGER NOT NULL DEFAULT 0;
    "#,
    // 9: the one index session search needs.
    //
    // An index on an expression, and not an fts5 table, because fts5 keeps a second
    // copy of everything it indexes and the corpus here is 436 MB of transcript JSON
    // (juancode-5bwj is that complaint about the desktop's mirror). What makes a plain
    // scan affordable is that almost none of that 436 MB is worth searching: on the
    // real store, tool calls and their results are 350 MB of it, and what somebody
    // actually said — a prompt, a reply, a thought — is 25 MB across 33k of 535k
    // records. This narrows to those rows, and the scan reads only them. It cost 8 MB
    // and 1.1s to build on a 610 MB file.
    //
    // `json_extract` rather than a `kind` column: the record is opaque to this layer
    // by design (see migration 4), and a column would mean migrating every row and
    // writing a field the transcripts crate already owns.
    r#"
    CREATE INDEX transcript_by_kind
        ON transcript_records (json_extract(record, '$.kind'));
    "#,
    // 10: the review surface — a person's staged notes, and the cache of a model pass.
    //
    // Two tables because they have opposite lifetimes. `diff_comments` is deliberate
    // human input and is kept until somebody clears it; `diff_reviews` is one row per
    // session, replaced wholesale by every pass, because a review is about the tree as
    // it is right now and last week's verdict is about a diff nobody can see.
    //
    // Both cascade off `sessions`, unlike `global_pause` above: a comment on a pruned
    // session names a file that may not be in the tree any more, so keeping it would be
    // keeping a note nobody can act on. The result is stored as the JSON this core
    // serves rather than as columns — it is a cache of a model's answer, and a schema
    // for it would be a migration every time the finding shape moves.
    r#"
    CREATE TABLE diff_comments (
        id             TEXT PRIMARY KEY,
        session_id     TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
        file           TEXT NOT NULL,
        side           TEXT NOT NULL,
        line           INTEGER NOT NULL,
        end_line       INTEGER NOT NULL,
        body           TEXT NOT NULL,
        created_at     INTEGER NOT NULL,
        quote          TEXT,
        commit_sha     TEXT,
        commit_subject TEXT
    );
    CREATE INDEX diff_comments_by_session ON diff_comments (session_id);

    CREATE TABLE diff_reviews (
        session_id TEXT PRIMARY KEY REFERENCES sessions(id) ON DELETE CASCADE,
        result     TEXT NOT NULL,
        created_at INTEGER NOT NULL
    );
    "#,
    // 11: the branch a reclaimed slot's session was on, so reopening it can check
    // that branch out into a fresh slot instead of losing the session with the slot.
    r#"
    ALTER TABLE sessions ADD COLUMN parked_branch TEXT;
    "#,
    // 12: chains — named groups of sessions, tracked PRs and tickets.
    //
    // The slug is the primary key because it is the chain's identity and its name at
    // once, and it never changes. `UNIQUE(kind, ref)` is the one-chain-per-item rule
    // itself, so a second chain cannot claim an item even if a writer forgets to move it.
    //
    // No foreign key from `ref` to anything: it names a session, a tracked PR, a beads
    // issue or a Linear ticket depending on `kind`, and two of those do not live in this
    // database at all. The cascade from `chains` is what makes deleting a chain untag
    // its members and nothing more.
    r#"
    CREATE TABLE chains (
        slug       TEXT PRIMARY KEY,
        state      TEXT NOT NULL,
        created_at INTEGER NOT NULL,
        closed_at  INTEGER
    );

    CREATE TABLE chain_members (
        kind       TEXT NOT NULL,
        ref        TEXT NOT NULL,
        chain_slug TEXT NOT NULL REFERENCES chains(slug) ON DELETE CASCADE,
        title      TEXT,
        url        TEXT,
        added_at   INTEGER NOT NULL,
        UNIQUE (kind, ref)
    );
    CREATE INDEX chain_members_by_chain ON chain_members (chain_slug, added_at);
    "#,
    // 13: whether a ticket member (beads, Linear) is done, as a client last reported
    // it. The daemon cannot look either kind up, and a chain only auto-closes once
    // every member is finished, so the report has to outlive a restart.
    r#"
    ALTER TABLE chain_members ADD COLUMN done INTEGER NOT NULL DEFAULT 0;
    "#,
    // 14: durable handoff history. Closure leaves rows in place; the partial unique
    // predecessor index makes a handoff advance a single-successor transaction.
    r#"
    CREATE TABLE handoffs (
        id TEXT PRIMARY KEY,
        chain_slug TEXT NOT NULL REFERENCES chains(slug) ON DELETE RESTRICT,
        source_kind TEXT NOT NULL, source_ref TEXT,
        target_kind TEXT NOT NULL, target_ref TEXT,
        beads_issue TEXT, summary TEXT NOT NULL,
        created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL,
        state TEXT NOT NULL, closure_reason TEXT,
        predecessor_id TEXT REFERENCES handoffs(id) ON DELETE RESTRICT,
        successor_id TEXT REFERENCES handoffs(id) ON DELETE RESTRICT,
        evidence_ref TEXT, delivery TEXT NOT NULL DEFAULT 'not_sent'
    );
    CREATE UNIQUE INDEX handoffs_one_successor ON handoffs(predecessor_id) WHERE predecessor_id IS NOT NULL;
    CREATE INDEX handoffs_by_chain ON handoffs(chain_slug, created_at, id);
    "#,
    // 15: the daemon-owned inbox. One atomic replacement preserves acknowledgement
    // and occurrence IDs together. The engine prunes deleted/archived sessions.
    r#"
    CREATE TABLE attention_book (
        id INTEGER PRIMARY KEY CHECK(id = 1),
        json TEXT NOT NULL
    );
    "#,
    // 16: stable UUID identity and a display name; keep old routing keys so saved
    // links and handoff references remain valid.
    r#"
    ALTER TABLE chains ADD COLUMN id TEXT;
    ALTER TABLE chains ADD COLUMN name TEXT;
    UPDATE chains SET id = lower(hex(randomblob(4))) || '-' || lower(hex(randomblob(2))) ||
        '-4' || substr(lower(hex(randomblob(2))), 2) || '-a' || substr(lower(hex(randomblob(2))), 2) ||
        '-' || lower(hex(randomblob(6))), name = slug;
    CREATE UNIQUE INDEX chains_by_id ON chains(id);
    "#,
    // 17: what a session was spawned with, so a handoff successor can inherit it. Both
    // NULL for every row that predates the column, which reads as "none", the same as a
    // session created without either.
    r#"
    ALTER TABLE sessions ADD COLUMN preset TEXT;
    ALTER TABLE sessions ADD COLUMN pinned_model TEXT;
    "#,
    // 18: how a seeded create's initial prompt fared, as JSON. NULL for every session
    // created without one, and for every row that predates the column.
    r#"
    ALTER TABLE sessions ADD COLUMN prompt_delivery TEXT;
    "#,
    // 19: a chain member's role label (juancode-8oa5.7). NULL is an unroled member.
    r#"
    ALTER TABLE chain_members ADD COLUMN role TEXT;
    "#,
    // 20: the chain a chain nests under (juancode-8oa5.9). NULL is a top-level chain;
    // deleting the parent lifts its children to the top rather than deleting them.
    r#"
    ALTER TABLE chains ADD COLUMN parent TEXT REFERENCES chains(slug) ON DELETE SET NULL;
    "#,
    // 21: idle auto-close (juancode-o3vs): the last activity recorded for a chain, and
    // whether it was closed for being idle, which is what lets activity reopen it.
    r#"
    ALTER TABLE chains ADD COLUMN active_at INTEGER NOT NULL DEFAULT 0;
    ALTER TABLE chains ADD COLUMN idle_closed INTEGER NOT NULL DEFAULT 0;
    "#,
    // 22: the beads epic a chain drives (juancode-gxoe.1), set by the orchestrator
    // dispatch that starts it. NULL is a chain with no epic.
    r#"
    ALTER TABLE chains ADD COLUMN epic TEXT;
    "#,
    // 23: chains as a workspace (juancode-lrb3.1): when a chain was pinned (NULL is not
    // pinned; the value orders the Pinned section) and the brief its members start from.
    r#"
    ALTER TABLE chains ADD COLUMN pinned_at INTEGER;
    ALTER TABLE chains ADD COLUMN brief TEXT;
    "#,
    // 24: the session a context-handover successor took over from (juancode-hd99.9).
    // NULL for every other session and every row that predates the column.
    r#"
    ALTER TABLE sessions ADD COLUMN successor_of TEXT;
    "#,
    // 25: the ticket id a session member works. NULL for non-session
    // members and sessions not tied to a single ticket.
    r#"
    ALTER TABLE chain_members ADD COLUMN ticket TEXT;
    "#,
    // 26: interaction and lifecycle history survives session deletion.
    r#"
    CREATE TABLE usage_events (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        ts INTEGER NOT NULL,
        kind TEXT NOT NULL,
        name TEXT NOT NULL,
        source TEXT,
        provider TEXT,
        model TEXT,
        session_id TEXT,
        meta TEXT
    );
    CREATE INDEX usage_events_by_ts ON usage_events (ts);
    CREATE INDEX usage_events_by_kind_name ON usage_events (kind, name, ts);
    "#,
    // 27: the live steering queue writes here (juancode-2jso.7). `in_flight` is set
    // before a message is typed, so a restart knows which one it must not type again.
    // Both have defaults, so an older daemon can still insert.
    r#"
    ALTER TABLE queue ADD COLUMN source    TEXT NOT NULL DEFAULT 'wire';
    ALTER TABLE queue ADD COLUMN in_flight INTEGER NOT NULL DEFAULT 0;
    "#,
    // 28: when the CLI last said something. Seeded from `updated_at` before the
    // boot hydrate gets to stamp it.
    r#"
    ALTER TABLE sessions ADD COLUMN last_activity_at INTEGER NOT NULL DEFAULT 0;
    UPDATE sessions SET last_activity_at = updated_at;
    "#,
    // 29: global freeform notes and immutable launch provenance. Chain membership
    // stays in chain_members as kind='note', so there is no second chain column.
    r#"
    CREATE TABLE notes (
        id             TEXT PRIMARY KEY,
        title          TEXT NOT NULL,
        body           TEXT NOT NULL,
        target_date    TEXT,
        project_cwd    TEXT,
        beads_issue_id TEXT,
        state          TEXT NOT NULL,
        created_at     INTEGER NOT NULL,
        updated_at     INTEGER NOT NULL,
        revision       INTEGER NOT NULL
    );
    CREATE INDEX notes_by_updated ON notes(updated_at DESC, id ASC);
    CREATE INDEX notes_by_target ON notes(target_date);

    CREATE TABLE note_session_links (
        id            TEXT PRIMARY KEY,
        note_id       TEXT NOT NULL,
        note_revision INTEGER NOT NULL,
        note_snapshot TEXT NOT NULL,
        dispatch_id   TEXT NOT NULL UNIQUE,
        session_id    TEXT,
        created_at    INTEGER NOT NULL
    );
    CREATE INDEX note_session_links_by_note ON note_session_links(note_id, created_at, id);
    "#,
];

pub fn migrate(conn: &Connection) -> Result<()> {
    // Foreign keys are off by default in SQLite, and the cascade from `sessions` to
    // `scrollback`/`queue` is the only thing stopping a pruned session from leaving
    // its byte ring behind forever.
    conn.execute_batch("PRAGMA foreign_keys = ON; PRAGMA journal_mode = WAL;")?;
    let current: i64 = conn.query_row("PRAGMA user_version", [], |r| r.get(0))?;
    for (index, sql) in MIGRATIONS.iter().enumerate() {
        let version = index as i64 + 1;
        if version <= current {
            continue;
        }
        conn.execute_batch(&format!(
            "BEGIN; {sql} PRAGMA user_version = {version}; COMMIT;"
        ))?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn usage_events_upgrade_from_25_is_idempotent_and_preserves_rows() {
        let conn = Connection::open_in_memory().unwrap();
        for sql in &MIGRATIONS[..25] {
            conn.execute_batch(sql).unwrap();
        }
        conn.execute_batch(
            "PRAGMA user_version = 25;
            INSERT INTO sessions(id,provider,cwd,title,status,created_at,updated_at)
            VALUES('old','claude','/p','Old','exited',0,100);",
        )
        .unwrap();
        migrate(&conn).unwrap();
        let title: String = conn
            .query_row("SELECT title FROM sessions WHERE id='old'", [], |r| {
                r.get(0)
            })
            .unwrap();
        assert_eq!(title, "Old", "migration preserves historical sessions");
        let active: i64 = conn
            .query_row("SELECT last_activity_at FROM sessions", [], |r| r.get(0))
            .unwrap();
        assert_eq!(
            active, 100,
            "an old row's activity starts at its updated_at"
        );
        conn.execute_batch("INSERT INTO usage_events(ts,kind,name,session_id) VALUES(0,'lifecycle','session.created','old');
            DELETE FROM sessions WHERE id='old';").unwrap();
        migrate(&conn).unwrap();
        let version: i64 = conn
            .query_row("PRAGMA user_version", [], |r| r.get(0))
            .unwrap();
        assert_eq!(version, MIGRATIONS.len() as i64);
        let events: i64 = conn
            .query_row("SELECT count(*) FROM usage_events", [], |r| r.get(0))
            .unwrap();
        assert_eq!(events, 1);
        let indexes: i64 = conn.query_row("SELECT count(*) FROM sqlite_master WHERE type='index' AND name IN ('usage_events_by_ts','usage_events_by_kind_name')", [], |r| r.get(0)).unwrap();
        assert_eq!(indexes, 2);
    }

    /// The upgrade every existing install takes, on a real file: rows already there are
    /// untouched, a note can then join an old chain, and both are there after a reopen.
    #[test]
    fn the_notes_migration_upgrades_a_populated_file_and_survives_a_reopen() {
        use crate::chain_store::ChainStore;
        use crate::note_store::NoteStore;
        use crate::SqliteStore;
        use juancoded_core::note::{NoteFields, NoteState};

        let dir = std::env::temp_dir().join(format!("jcd-notes-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("store.db");
        const TABLES: [&str; 5] = ["sessions", "chains", "chain_members", "handoffs", "queue"];
        let dump = |conn: &Connection| -> Vec<Vec<String>> {
            TABLES
                .iter()
                .map(|table| {
                    let mut stmt = conn
                        .prepare(&format!("SELECT * FROM {table} ORDER BY 1, 2"))
                        .unwrap();
                    let columns = stmt.column_count();
                    let rows = stmt
                        .query_map([], |row| {
                            (0..columns)
                                .map(|i| row.get_ref(i).map(|v| format!("{v:?}")))
                                .collect::<rusqlite::Result<Vec<_>>>()
                                .map(|cells| cells.join("|"))
                        })
                        .unwrap();
                    rows.collect::<rusqlite::Result<Vec<_>>>().unwrap()
                })
                .collect()
        };
        let before = {
            let conn = Connection::open(&path).unwrap();
            for sql in &MIGRATIONS[..28] {
                conn.execute_batch(sql).unwrap();
            }
            conn.execute_batch(
                "PRAGMA user_version = 28;
                INSERT INTO sessions(id,provider,cwd,title,status,created_at,updated_at,last_activity_at)
                VALUES('s1','claude','/p','Kept','exited',1,2,3);
                INSERT INTO chains(slug,state,created_at,id,name,brief)
                VALUES('old','active',1,'11111111-1111-4111-a111-111111111111','Old','Brief');
                INSERT INTO chain_members(kind,ref,chain_slug,title,added_at,role)
                VALUES('session','s1','old','Agent',1,'implementer');
                INSERT INTO handoffs(id,chain_slug,source_kind,target_kind,summary,created_at,updated_at,state)
                VALUES('h1','old','human','human','Review',1,1,'pending');",
            )
            .unwrap();
            dump(&conn)
        };
        assert_eq!(before[0].len(), 1);

        let id = {
            let store = SqliteStore::open(&path).unwrap();
            assert_eq!(dump(&store.conn_for_notes()), before);
            let fields = NoteFields {
                title: "New".into(),
                body: String::new(),
                target_date: None,
                project_cwd: None,
                beads_issue_id: None,
                chain_id: Some("old".into()),
                state: NoteState::Active,
            };
            store.create_note(&fields, 5).unwrap().note.id
        };
        let store = SqliteStore::open(&path).unwrap();
        let note = store.note(&id).unwrap().unwrap();
        assert_eq!(
            note.chain_id.as_deref(),
            Some("11111111-1111-4111-a111-111111111111")
        );
        assert_eq!(store.chains().unwrap()[0].members.len(), 2);
        let after = dump(&store.conn_for_notes());
        for (table, rows) in before.iter().enumerate() {
            assert!(
                rows.iter().all(|row| after[table].contains(row)),
                "{} lost a row",
                TABLES[table]
            );
        }
        drop(store);
        std::fs::remove_dir_all(dir).ok();
    }

    #[test]
    fn chain_identity_migration_preserves_names_members_and_handoffs() {
        let conn = Connection::open_in_memory().unwrap();
        for sql in &MIGRATIONS[..15] {
            conn.execute_batch(sql).unwrap();
        }
        conn.execute_batch("PRAGMA user_version = 15;
            INSERT INTO chains(slug,state,created_at) VALUES('old-name','active',1);
            INSERT INTO chain_members(kind,ref,chain_slug,added_at) VALUES('beads','issue-1','old-name',1);
            INSERT INTO handoffs(id,chain_slug,source_kind,target_kind,summary,created_at,updated_at,state)
            VALUES('handoff-1','old-name','human','human','Review',1,1,'pending');").unwrap();
        migrate(&conn).unwrap();
        let (id, name): (String, String) = conn
            .query_row(
                "SELECT id,name FROM chains WHERE slug='old-name'",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap();
        assert!(uuid::Uuid::parse_str(&id).is_ok());
        assert_eq!(name, "old-name");
        let epic: Option<String> = conn
            .query_row("SELECT epic FROM chains WHERE slug='old-name'", [], |r| {
                r.get(0)
            })
            .unwrap();
        assert_eq!(epic, None, "an existing chain migrates with no epic");
        let (pinned, brief): (Option<i64>, Option<String>) = conn
            .query_row(
                "SELECT pinned_at, brief FROM chains WHERE slug='old-name'",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap();
        assert_eq!(
            (pinned, brief),
            (None, None),
            "an existing chain migrates unpinned with no brief"
        );
        migrate(&conn).unwrap();
        let again: String = conn
            .query_row("SELECT id FROM chains", [], |r| r.get(0))
            .unwrap();
        assert_eq!(id, again);
        let links: i64 = conn.query_row("SELECT count(*) FROM chain_members m JOIN handoffs h ON h.chain_slug=m.chain_slug JOIN chains c ON c.slug=m.chain_slug", [], |r| r.get(0)).unwrap();
        assert_eq!(links, 1);
    }

    #[test]
    fn migrating_twice_is_a_no_op_and_leaves_the_version_at_the_head() {
        let conn = Connection::open_in_memory().unwrap();
        migrate(&conn).unwrap();
        migrate(&conn).unwrap();
        let version: i64 = conn
            .query_row("PRAGMA user_version", [], |r| r.get(0))
            .unwrap();
        assert_eq!(version, MIGRATIONS.len() as i64);
    }

    #[test]
    fn the_cascade_from_sessions_is_actually_enabled() {
        let conn = Connection::open_in_memory().unwrap();
        migrate(&conn).unwrap();
        let on: i64 = conn
            .query_row("PRAGMA foreign_keys", [], |r| r.get(0))
            .unwrap();
        assert_eq!(on, 1, "the scrollback cascade depends on this");
    }
}
