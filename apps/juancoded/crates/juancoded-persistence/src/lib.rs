//! The Rust core's own store: SQLite, one file, never the Swift core's.
//!
//! Two constraints shape everything here.
//!
//! 1. **One DB file per core.** A session started under the Swift core is simply not
//!    visible under this one, which is what makes flipping cores a restart rather
//!    than a migration. So the default path is `~/.juancode/rust-core/`, not the
//!    `~/.juancode/data/` the Swift core owns, and the file name says which core
//!    wrote it even if someone points both at one directory.
//! 2. **Scrollback carries the grid it was written at.** A byte ring with no record
//!    of its width can only be replayed by guessing, and a wrong guess lands hard
//!    wraps and absolute cursor moves in the wrong cells — the same garble the live
//!    path was fixed for. `scrollback` stores `cols`/`rows` beside the bytes, and
//!    every reader parses at that width.

use std::path::{Path, PathBuf};
use std::sync::Mutex;

use anyhow::{Context, Result};
use rusqlite::{params, Connection, OptionalExtension};

use juancoded_core::model::{ProviderId, SessionKind, SessionMeta, SessionStatus, SessionUsage};

pub mod analytics_store;
pub mod chain_store;
pub mod discovery;
pub mod import_swift;
pub mod note_store;
pub mod review_store;
pub mod schema;
pub mod search;

pub use search::SearchHit;

/// Scrollback bytes plus the grid they were parsed at. Never one without the other.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Scrollback {
    pub cols: u16,
    pub rows: u16,
    pub bytes: Vec<u8>,
}

impl Scrollback {
    /// The one grid that is not a grid: bytes whose source never recorded the width
    /// they were written at.
    ///
    /// Only the Swift-store importer writes it, and it exists because that store has
    /// no width to carry: its `sessions.scrollback` is a lossy UTF-8 column and there
    /// is no column beside it saying how wide the terminal was. The choice there is
    /// between inventing a number and admitting there isn't one, and inventing one is
    /// the garble this table's `cols`/`rows` exist to prevent — a hard wrap laid out
    /// at 120 columns and replayed at 80 is wrong in every line that reached the
    /// right margin.
    ///
    /// `(0, 0)` cannot collide with a real grid: a terminal with no columns has
    /// nothing to print. Readers take [`Scrollback::grid`] rather than the fields, so
    /// an unknown grid becomes `None` and falls back to whatever default the reader
    /// already uses for scrollback it does not have — which is exactly the fidelity
    /// this data has always had under the Swift core, where the client parsed it at
    /// its own width too.
    pub const UNKNOWN_GRID: (u16, u16) = (0, 0);

    /// The grid these bytes were parsed at, or `None` when the source never recorded
    /// one. Never read `cols`/`rows` directly to decide a replay width.
    pub fn grid(&self) -> Option<(u16, u16)> {
        if (self.cols, self.rows) == Self::UNKNOWN_GRID {
            None
        } else {
            Some((self.cols, self.rows))
        }
    }
}

/// One transcript record on its way to or from the store: the sequence number that
/// identifies it within its session, and the record itself as JSON.
///
/// The JSON is opaque here on purpose. The eight typed events are
/// `juancoded-transcripts`' contract; this layer's job is to keep them, in order,
/// bounded, and cascaded away with the session — not to know what a `toolResult` is.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TranscriptRow {
    pub seq: u64,
    pub json: String,
}

/// One queued steering message, in delivery order.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct QueuedMessage {
    pub id: String,
    pub session_id: String,
    pub text: String,
    pub created_at: i64,
}

/// One watched pull request, as the tracked-PR engine holds it. Stored here so the
/// watch list, its open decisions and its diff baseline all survive a restart.
///
/// The domain type rather than a row shape of its own: the engine and the store would
/// otherwise need a mapping between two structs that carry the same facts, and the
/// only thing a second struct could add is a way for them to disagree. `state` and
/// `checks` are still columns, derived on write, because they are what makes the table
/// readable by a human with a sqlite prompt.
pub use juancoded_core::pr::TrackedPr;

/// Where this core's DB lives.
///
/// `JUANCODED_DATA_DIR` first (the daemon's own knob), then `JUANCODE_DATA_DIR` so a
/// harness that only knows the Swift core's variable still isolates us, then the
/// default. The file name is fixed either way: sharing a directory with the Swift
/// core is survivable, sharing a file is not.
pub fn db_path() -> PathBuf {
    let dir = std::env::var("JUANCODED_DATA_DIR")
        .or_else(|_| std::env::var("JUANCODE_DATA_DIR"))
        .map(PathBuf::from)
        .unwrap_or_else(|_| {
            let home = std::env::var("HOME").unwrap_or_else(|_| "/tmp".into());
            PathBuf::from(home).join(".juancode").join("rust-core")
        });
    dir.join("juancoded-rust.db")
}

/// How many sessions a project keeps. 0 means unlimited, and 0 is the default —
/// the same default the Swift core has, for the same reason: the prune is a hard
/// delete, and a cap nobody asked for has already cost people sessions they wanted.
/// A default of 40 here meant that merely switching `JUANCODE_CORE=rust` enabled a
/// destructive sweep the Swift core had deliberately turned off, and irreversibly:
/// the desktop mirror follows whatever the daemon drops. A cap is opt-in on both
/// cores now — set `JUANCODE_SESSIONS_PER_PROJECT` to a positive number for one.
///
/// **This is daemon-scoped, and read exactly once, at daemon start.** The daemon
/// outlives the app: setting `JUANCODE_SESSIONS_PER_PROJECT` on an app launch line
/// changes nothing about a daemon that was already running, which is how a cap of 40
/// once pruned sessions somebody had just raised the cap to keep. The value this
/// returns is therefore only the truth for the process that called it — which is why
/// the effective cap goes out on `serverInfo.daemon.sessionsPerProject` and into the
/// run file, so a client can compare its own environment against the daemon's instead
/// of assuming they agree.
pub fn sessions_per_project() -> usize {
    std::env::var("JUANCODE_SESSIONS_PER_PROJECT")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(0)
}

/// How many transcript records a session keeps. 0 means unlimited.
///
/// The transcript plane's answer to `JUANCODE_SCROLLBACK`, and deliberately spelled
/// the same way: a bound per session, enforced on every write, so the cost of a
/// session that ran for a day is a number somebody chose rather than however much its
/// CLI happened to write. Records are small — every string inside one is already
/// clamped to `juancoded_transcripts::MAX_TEXT` — so the default is a count rather
/// than a byte budget, and 4000 is several hundred turns of history.
///
/// The **per-project** bound is not here and does not need to be: `transcript_records`
/// cascades from `sessions`, so pruning a project to `sessions_per_project()` takes
/// the transcripts of the sessions it dropped with it.
///
/// Daemon-scoped, like the cap above: read once, when the store's owner is built.
pub fn transcript_records_kept() -> usize {
    std::env::var("JUANCODE_TRANSCRIPT_RECORDS")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(4000)
}

/// The store contract. A trait rather than the concrete type so a test can stand in
/// an in-memory double, and so the cordis mount site is the only place that knows
/// this is SQLite at all.
pub trait SessionStore: Send + Sync {
    /// Atomic persisted inbox snapshot; unsupported stores fail explicitly.
    fn attention(&self) -> Result<String> {
        anyhow::bail!("attention unavailable")
    }
    fn save_attention(&self, _json: &str) -> Result<()> {
        anyhow::bail!("attention unavailable")
    }

    fn upsert(&self, meta: &SessionMeta) -> Result<()>;
    /// [`Self::upsert`] that never inserts: `false` when the row is gone. Every write
    /// but a create goes through this, so a late write from a deleted session (its pty
    /// exiting after the delete, a meta edit on a stale handle) cannot bring the row
    /// back as an exited ghost (juancode-j06t).
    fn update(&self, meta: &SessionMeta) -> Result<bool>;
    fn get(&self, id: &str) -> Result<Option<SessionMeta>>;
    fn all(&self) -> Result<Vec<SessionMeta>>;
    fn delete(&self, id: &str) -> Result<()>;
    /// Every CLI conversation id we already own, so an adopt cannot duplicate one.
    fn used_cli_session_ids(&self) -> Result<Vec<String>>;
    /// Record that a conversation was explicitly forgotten, so nothing adopts it
    /// back. Idempotent, and a no-op for a session that never had a CLI id.
    ///
    /// Separate from `delete` rather than folded into it, because the two have
    /// different callers: a client's delete means "forget this", and the retention
    /// sweep means "this project has too much history". Only the first one is a
    /// promise that the conversation stays gone.
    fn forget_cli_session(&self, cli_session_id: &str, session_id: &str) -> Result<()>;
    /// The conversation ids a client has forgotten, so `adopt_external` can refuse
    /// one instead of minting a fresh session for it.
    fn forgotten_cli_session_ids(&self) -> Result<Vec<String>>;

    fn save_scrollback(&self, id: &str, cols: u16, rows: u16, bytes: &[u8]) -> Result<()>;
    fn scrollback(&self, id: &str) -> Result<Option<Scrollback>>;
    /// Every stored scrollback row's grid, without its bytes: what a boot needs to
    /// size each session's grid, in one query instead of one per row.
    fn scrollback_grids(&self) -> Result<std::collections::HashMap<String, (u16, u16)>>;

    /// Append transcript records for one session and trim it back to `keep` (0 =
    /// unlimited), oldest first. Idempotent per `(session, seq)`: a record already
    /// stored is left as it is rather than duplicated, so a poll that re-read its own
    /// tail cannot put the same event on the wire twice.
    fn append_transcript(&self, id: &str, rows: &[TranscriptRow], keep: usize) -> Result<()>;
    /// The newest `limit` records for one session, oldest first — the order a
    /// consumer replays them in. `limit == 0` returns everything kept.
    fn transcript(&self, id: &str, limit: usize) -> Result<Vec<TranscriptRow>>;

    /// Sessions whose history mentions `query`, newest first, at most `limit`.
    ///
    /// On the store rather than on a client, because this is the only side that holds
    /// every session's history: a desktop mirror only learns a session's bytes by
    /// attaching to it, so searching there answers for the sessions that Mac happens
    /// to have opened and title-only for every other one (juancode-rz4c). See
    /// `search` for what is scanned and what it costs.
    fn search(&self, query: &str, limit: usize) -> Result<Vec<SearchHit>>;

    fn enqueue(&self, item: &QueuedMessage) -> Result<()>;
    /// Drop one queued message from one session's queue. `false` means there was
    /// nothing to drop, which is what a caller gets for a message already delivered
    /// or already cancelled — and the reason a watcher is not told about a change
    /// that did not happen.
    fn dequeue(&self, session_id: &str, message_id: &str) -> Result<bool>;
    fn queue(&self, session_id: &str) -> Result<Vec<QueuedMessage>>;

    fn upsert_tracked_pr(&self, pr: &TrackedPr) -> Result<()>;
    fn untrack_pr(&self, tracked_id: &str) -> Result<()>;
    fn tracked_prs(&self) -> Result<Vec<TrackedPr>>;

    /// The sessions a global pause is currently holding asleep, sorted.
    ///
    /// Persisted for the reason the tracked-PR list is: quitting while paused is half
    /// of why anyone pauses, and a set lost on restart strands every one of those rows
    /// asleep with nothing to tell them apart from a sleep somebody asked for.
    fn paused_sessions(&self) -> Result<Vec<String>>;

    /// Replace the paused set wholesale. The set IS the value — there are no deltas —
    /// so a partial write is the one shape a play must never read.
    fn set_paused_sessions(&self, ids: &[String]) -> Result<()>;

    /// Claim a dispatch id. `false` means someone already claimed it, which is how a
    /// dispatch delivered twice starts one session instead of two.
    fn claim_dispatch(&self, dispatch_id: &str, session_id: Option<&str>) -> Result<bool>;

    /// Trim a project's history to `keep` sessions, oldest exited first, and return
    /// what was removed. `keep == 0` keeps everything.
    ///
    /// An archived session is neither a candidate nor counted, which is what makes
    /// archiving the one way to keep a session past the cap — the promise the Swift
    /// core has always made for this same setting. Counting them would be worse than
    /// pointless: a project whose archive alone exceeded the cap would sweep away
    /// every unarchived session it had.
    ///
    /// The list it returns is the whole statement. Rows are gone from the store by
    /// the time it lands, and every other holder of those ids — the session map, a
    /// connected client's mirror — learns from this and nowhere else.
    fn prune_project(&self, cwd: &str, keep: usize) -> Result<Vec<String>>;

    /// Every project in the store, for a sweep that has no session in hand to name
    /// one. Distinct `cwd`s, in no particular order.
    fn project_cwds(&self) -> Result<Vec<String>>;
}

/// The real store. One connection behind one mutex: every write here is small and
/// the daemon's session count is in the tens, so a pool would be complexity for no
/// measured gain.
pub struct SqliteStore {
    conn: Mutex<Connection>,
    path: PathBuf,
}

impl SqliteStore {
    /// Open (creating the parent directory) and migrate.
    pub fn open(path: impl AsRef<Path>) -> Result<Self> {
        let path = path.as_ref().to_path_buf();
        if let Some(dir) = path.parent() {
            std::fs::create_dir_all(dir).with_context(|| format!("mkdir {}", dir.display()))?;
        }
        let conn = Connection::open(&path).with_context(|| format!("open {}", path.display()))?;
        schema::migrate(&conn)?;
        Ok(Self {
            conn: Mutex::new(conn),
            path,
        })
    }

    /// An unnamed in-memory database. Tests only, and the one place a store is not a file.
    pub fn in_memory() -> Result<Self> {
        let conn = Connection::open_in_memory()?;
        schema::migrate(&conn)?;
        Ok(Self {
            conn: Mutex::new(conn),
            path: PathBuf::from(":memory:"),
        })
    }

    /// Open the path this core's environment names.
    pub fn open_default() -> Result<Self> {
        Self::open(db_path())
    }

    pub fn path(&self) -> &Path {
        &self.path
    }

    fn conn(&self) -> std::sync::MutexGuard<'_, Connection> {
        self.conn.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// The same connection, reachable from the review surface in its own module.
    /// `pub(crate)` rather than `pub`: one lock over one connection is an invariant of
    /// this crate, and a handle handed outside it would be a second writer.
    pub(crate) fn conn_for_reviews(&self) -> std::sync::MutexGuard<'_, Connection> {
        self.conn()
    }

    pub(crate) fn conn_for_analytics(&self) -> std::sync::MutexGuard<'_, Connection> {
        self.conn()
    }

    /// The same connection again, for the chains in their own module. Same reason.
    pub(crate) fn conn_for_chains(&self) -> std::sync::MutexGuard<'_, Connection> {
        self.conn()
    }

    pub(crate) fn conn_for_notes(&self) -> std::sync::MutexGuard<'_, Connection> {
        self.conn()
    }
}

fn row_to_meta(row: &rusqlite::Row<'_>) -> rusqlite::Result<SessionMeta> {
    let provider: String = row.get("provider")?;
    let status: String = row.get("status")?;
    let kind: String = row.get("kind")?;
    let usage: Option<String> = row.get("usage")?;
    let prompt_delivery: Option<String> = row.get("prompt_delivery")?;
    Ok(SessionMeta {
        id: row.get("id")?,
        provider: ProviderId::parse(&provider).unwrap_or(ProviderId::Claude),
        cwd: row.get("cwd")?,
        title: row.get("title")?,
        status: if status == "running" {
            SessionStatus::Running
        } else {
            SessionStatus::Exited
        },
        exit_code: row.get("exit_code")?,
        created_at: row.get("created_at")?,
        updated_at: row.get("updated_at")?,
        last_activity_at: row.get("last_activity_at")?,
        cli_session_id: row.get("cli_session_id")?,
        skip_permissions: row.get::<_, i64>("skip_permissions")? != 0,
        worktree_path: row.get("worktree_path")?,
        usage: usage.and_then(|u| serde_json::from_str::<SessionUsage>(&u).ok()),
        archived: row.get::<_, i64>("archived")? != 0,
        dormant: row.get::<_, i64>("dormant")? != 0,
        title_is_manual: row.get::<_, i64>("title_is_manual")? != 0,
        kind: if kind == "editor" {
            SessionKind::Editor
        } else {
            SessionKind::Agent
        },
        parent_session_id: row.get("parent_session_id")?,
        dispatch_id: row.get("dispatch_id")?,
        preset: row.get("preset")?,
        pinned_model: row.get("pinned_model")?,
        parked_branch: row.get("parked_branch")?,
        prompt_delivery: prompt_delivery.and_then(|p| serde_json::from_str(&p).ok()),
        successor_of: row.get("successor_of")?,
    })
}

const SESSION_COLUMNS: &str = "id, provider, cwd, title, status, exit_code, created_at, \
     updated_at, cli_session_id, skip_permissions, worktree_path, usage, archived, dormant, \
     title_is_manual, kind, parent_session_id, dispatch_id, preset, pinned_model, parked_branch, \
     prompt_delivery, successor_of, last_activity_at";

impl SqliteStore {
    /// One statement either way, so a delete cannot land between an existence check
    /// and the write. `only_existing` turns the insert into a no-op for a missing row.
    fn write_meta(&self, meta: &SessionMeta, only_existing: bool) -> Result<bool> {
        let status = match meta.status {
            SessionStatus::Running => "running",
            SessionStatus::Exited => "exited",
        };
        let kind = match meta.kind {
            SessionKind::Agent => "agent",
            SessionKind::Editor => "editor",
        };
        let usage = meta
            .usage
            .as_ref()
            .and_then(|u| serde_json::to_string(u).ok());
        let prompt_delivery = meta
            .prompt_delivery
            .as_ref()
            .and_then(|p| serde_json::to_string(p).ok());
        let changed = self.conn().execute(
            "INSERT INTO sessions (id, provider, cwd, title, status, exit_code, created_at, \
             updated_at, cli_session_id, skip_permissions, worktree_path, usage, archived, \
             dormant, title_is_manual, kind, parent_session_id, dispatch_id, preset, pinned_model, \
             parked_branch, prompt_delivery, successor_of, last_activity_at) \
             SELECT ?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,?14,?15,?16,?17,?18,?19,?20,?21,?22,?24,?25 \
             WHERE ?23 = 0 OR EXISTS (SELECT 1 FROM sessions WHERE id = ?1) \
             ON CONFLICT(id) DO UPDATE SET provider=excluded.provider, cwd=excluded.cwd, \
             title=excluded.title, status=excluded.status, exit_code=excluded.exit_code, \
             updated_at=excluded.updated_at, cli_session_id=excluded.cli_session_id, \
             skip_permissions=excluded.skip_permissions, worktree_path=excluded.worktree_path, \
             usage=excluded.usage, archived=excluded.archived, dormant=excluded.dormant, \
             title_is_manual=excluded.title_is_manual, kind=excluded.kind, \
             parent_session_id=excluded.parent_session_id, dispatch_id=excluded.dispatch_id, \
             preset=excluded.preset, pinned_model=excluded.pinned_model, \
             parked_branch=excluded.parked_branch, prompt_delivery=excluded.prompt_delivery, \
             successor_of=excluded.successor_of, last_activity_at=excluded.last_activity_at",
            params![
                meta.id,
                meta.provider.as_str(),
                meta.cwd,
                meta.title,
                status,
                meta.exit_code,
                meta.created_at,
                meta.updated_at,
                meta.cli_session_id,
                i64::from(meta.skip_permissions),
                meta.worktree_path,
                usage,
                i64::from(meta.archived),
                i64::from(meta.dormant),
                i64::from(meta.title_is_manual),
                kind,
                meta.parent_session_id,
                meta.dispatch_id,
                meta.preset,
                meta.pinned_model,
                meta.parked_branch,
                prompt_delivery,
                only_existing,
                meta.successor_of,
                meta.last_activity_at,
            ],
        )?;
        Ok(changed > 0)
    }
}

impl SessionStore for SqliteStore {
    fn attention(&self) -> Result<String> {
        let conn = self.conn();
        Ok(conn
            .query_row("SELECT json FROM attention_book WHERE id=1", [], |r| {
                r.get(0)
            })
            .optional()?
            .unwrap_or_else(|| "[]".into()))
    }
    fn save_attention(&self, json: &str) -> Result<()> {
        self.conn().execute("INSERT INTO attention_book (id,json) VALUES (1,?1) ON CONFLICT(id) DO UPDATE SET json=excluded.json", [json])?;
        Ok(())
    }

    fn upsert(&self, meta: &SessionMeta) -> Result<()> {
        self.write_meta(meta, false).map(|_| ())
    }

    fn update(&self, meta: &SessionMeta) -> Result<bool> {
        self.write_meta(meta, true)
    }

    fn get(&self, id: &str) -> Result<Option<SessionMeta>> {
        let conn = self.conn();
        let sql = format!("SELECT {SESSION_COLUMNS} FROM sessions WHERE id = ?1");
        let meta = conn.query_row(&sql, params![id], row_to_meta).optional()?;
        Ok(meta)
    }

    fn all(&self) -> Result<Vec<SessionMeta>> {
        let conn = self.conn();
        let sql = format!("SELECT {SESSION_COLUMNS} FROM sessions ORDER BY created_at ASC");
        let mut stmt = conn.prepare(&sql)?;
        let rows = stmt.query_map([], row_to_meta)?;
        Ok(rows.collect::<rusqlite::Result<Vec<_>>>()?)
    }

    fn delete(&self, id: &str) -> Result<()> {
        self.conn()
            .execute("DELETE FROM sessions WHERE id = ?1", params![id])?;
        Ok(())
    }

    fn used_cli_session_ids(&self) -> Result<Vec<String>> {
        let conn = self.conn();
        let mut stmt =
            conn.prepare("SELECT cli_session_id FROM sessions WHERE cli_session_id IS NOT NULL")?;
        let rows = stmt.query_map([], |r| r.get::<_, String>(0))?;
        Ok(rows.collect::<rusqlite::Result<Vec<_>>>()?)
    }

    fn forget_cli_session(&self, cli_session_id: &str, session_id: &str) -> Result<()> {
        self.conn().execute(
            "INSERT INTO forgotten_cli_sessions (cli_session_id, session_id, at) \
             VALUES (?1,?2,?3) ON CONFLICT(cli_session_id) DO NOTHING",
            params![cli_session_id, session_id, juancoded_core::model::now_ms()],
        )?;
        Ok(())
    }

    fn forgotten_cli_session_ids(&self) -> Result<Vec<String>> {
        let conn = self.conn();
        let mut stmt = conn.prepare("SELECT cli_session_id FROM forgotten_cli_sessions")?;
        let rows = stmt.query_map([], |r| r.get::<_, String>(0))?;
        Ok(rows.collect::<rusqlite::Result<Vec<_>>>()?)
    }

    fn save_scrollback(&self, id: &str, cols: u16, rows: u16, bytes: &[u8]) -> Result<()> {
        self.conn().execute(
            "INSERT INTO scrollback (session_id, cols, rows, bytes) VALUES (?1,?2,?3,?4) \
             ON CONFLICT(session_id) DO UPDATE SET cols=excluded.cols, rows=excluded.rows, \
             bytes=excluded.bytes",
            params![id, i64::from(cols), i64::from(rows), bytes],
        )?;
        Ok(())
    }

    fn scrollback(&self, id: &str) -> Result<Option<Scrollback>> {
        let conn = self.conn();
        let row = conn
            .query_row(
                "SELECT cols, rows, bytes FROM scrollback WHERE session_id = ?1",
                params![id],
                |r| {
                    Ok(Scrollback {
                        cols: r.get::<_, i64>(0)? as u16,
                        rows: r.get::<_, i64>(1)? as u16,
                        bytes: r.get(2)?,
                    })
                },
            )
            .optional()?;
        Ok(row)
    }

    fn scrollback_grids(&self) -> Result<std::collections::HashMap<String, (u16, u16)>> {
        let conn = self.conn();
        let mut stmt = conn.prepare("SELECT session_id, cols, rows FROM scrollback")?;
        let rows = stmt.query_map([], |r| {
            Ok((
                r.get::<_, String>(0)?,
                (r.get::<_, i64>(1)? as u16, r.get::<_, i64>(2)? as u16),
            ))
        })?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    fn append_transcript(&self, id: &str, rows: &[TranscriptRow], keep: usize) -> Result<()> {
        if rows.is_empty() {
            return Ok(());
        }
        let mut conn = self.conn();
        let tx = conn.transaction()?;
        {
            // `OR IGNORE` and not `OR REPLACE`: the row already there was written from
            // the same source at the same sequence number, and rewriting it would
            // churn the file for no change.
            let mut insert = tx.prepare(
                "INSERT OR IGNORE INTO transcript_records (session_id, seq, record) \
                 VALUES (?1,?2,?3)",
            )?;
            for row in rows {
                insert.execute(params![id, row.seq as i64, row.json])?;
            }
        }
        if keep > 0 {
            // By sequence rather than by count-and-offset: `seq` is monotonic per
            // session, so "everything below the keep-th newest" is one comparison and
            // needs no second query to find the boundary.
            tx.execute(
                "DELETE FROM transcript_records WHERE session_id = ?1 AND seq <= \
                 (SELECT MAX(seq) FROM transcript_records WHERE session_id = ?1) - ?2",
                params![id, keep as i64],
            )?;
        }
        tx.commit()?;
        Ok(())
    }

    fn transcript(&self, id: &str, limit: usize) -> Result<Vec<TranscriptRow>> {
        let conn = self.conn();
        // Newest `limit` in the inner query, then flipped: a client replays history
        // forwards, and a tail is the half of a long session that is still interesting.
        let mut stmt = conn.prepare(
            "SELECT seq, record FROM (SELECT seq, record FROM transcript_records \
             WHERE session_id = ?1 ORDER BY seq DESC LIMIT ?2) ORDER BY seq ASC",
        )?;
        let cap = if limit == 0 { -1 } else { limit as i64 };
        let rows = stmt.query_map(params![id, cap], |r| {
            Ok(TranscriptRow {
                seq: r.get::<_, i64>(0)? as u64,
                json: r.get(1)?,
            })
        })?;
        Ok(rows.collect::<rusqlite::Result<Vec<_>>>()?)
    }

    fn search(&self, query: &str, limit: usize) -> Result<Vec<SearchHit>> {
        search::search(&self.conn(), query, limit)
    }

    fn enqueue(&self, item: &QueuedMessage) -> Result<()> {
        self.conn().execute(
            "INSERT INTO queue (id, session_id, text, created_at, position) \
             VALUES (?1,?2,?3,?4, COALESCE((SELECT MAX(position) FROM queue WHERE \
             session_id = ?2), 0) + 1)",
            params![item.id, item.session_id, item.text, item.created_at],
        )?;
        Ok(())
    }

    fn dequeue(&self, session_id: &str, message_id: &str) -> Result<bool> {
        // Scoped to the session on purpose: a message id is only ever handed out
        // alongside the session it belongs to, so a stale id from another session
        // must miss rather than delete somebody else's pending message.
        let removed = self.conn().execute(
            "DELETE FROM queue WHERE id = ?1 AND session_id = ?2",
            params![message_id, session_id],
        )?;
        Ok(removed > 0)
    }

    fn queue(&self, session_id: &str) -> Result<Vec<QueuedMessage>> {
        let conn = self.conn();
        let mut stmt = conn.prepare(
            "SELECT id, session_id, text, created_at FROM queue WHERE session_id = ?1 \
             ORDER BY position ASC",
        )?;
        let rows = stmt.query_map(params![session_id], |r| {
            Ok(QueuedMessage {
                id: r.get(0)?,
                session_id: r.get(1)?,
                text: r.get(2)?,
                created_at: r.get(3)?,
            })
        })?;
        Ok(rows.collect::<rusqlite::Result<Vec<_>>>()?)
    }

    fn upsert_tracked_pr(&self, pr: &TrackedPr) -> Result<()> {
        // Both JSON, for the reason `transcript_records.record` is: a set of seen
        // comment ids has no column shape, and a column per notification field would
        // have to be migrated every time the engine's contract grows.
        let notifications = serde_json::to_string(&pr.notifications)?;
        let baseline = serde_json::to_string(&pr.baseline)?;
        self.conn().execute(
            "INSERT INTO tracked_prs (id, number, title, url, branch, cwd, session_id, state, \
             checks, created_at, repo_nwo, last_polled_at, notifications, baseline) \
             VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,?14) \
             ON CONFLICT(id) DO UPDATE SET number=excluded.number, title=excluded.title, \
             url=excluded.url, branch=excluded.branch, cwd=excluded.cwd, \
             session_id=excluded.session_id, state=excluded.state, checks=excluded.checks, \
             repo_nwo=excluded.repo_nwo, last_polled_at=excluded.last_polled_at, \
             notifications=excluded.notifications, baseline=excluded.baseline",
            params![
                pr.id,
                pr.number,
                pr.title,
                pr.url,
                pr.branch,
                pr.cwd,
                pr.session_id,
                pr.state().as_str(),
                pr.baseline.checks.as_str(),
                pr.created_at,
                pr.repo_nwo,
                pr.last_polled_at,
                notifications,
                baseline,
            ],
        )?;
        Ok(())
    }

    fn untrack_pr(&self, tracked_id: &str) -> Result<()> {
        self.conn()
            .execute("DELETE FROM tracked_prs WHERE id = ?1", params![tracked_id])?;
        Ok(())
    }

    fn paused_sessions(&self) -> Result<Vec<String>> {
        let conn = self.conn();
        let mut stmt = conn.prepare("SELECT session_id FROM global_pause ORDER BY session_id")?;
        let rows = stmt.query_map([], |r| r.get::<_, String>(0))?;
        Ok(rows.collect::<rusqlite::Result<Vec<_>>>()?)
    }

    fn set_paused_sessions(&self, ids: &[String]) -> Result<()> {
        let mut conn = self.conn();
        // One transaction, because the delete and the insert are one value: a reader
        // that landed between them would see a pause that had been lifted.
        let tx = conn.transaction()?;
        tx.execute("DELETE FROM global_pause", [])?;
        {
            let mut stmt = tx.prepare("INSERT INTO global_pause (session_id) VALUES (?1)")?;
            for id in ids {
                stmt.execute(params![id])?;
            }
        }
        tx.commit()?;
        Ok(())
    }

    fn tracked_prs(&self) -> Result<Vec<TrackedPr>> {
        let conn = self.conn();
        let mut stmt = conn.prepare(
            "SELECT id, number, title, url, branch, cwd, session_id, created_at, repo_nwo, \
             last_polled_at, notifications, baseline FROM tracked_prs ORDER BY created_at ASC",
        )?;
        let rows = stmt.query_map([], |r| {
            // `state` and `checks` are deliberately not read back: both are derived
            // from the baseline and the open decisions, and reading a stored copy is
            // how a row starts disagreeing with itself. A payload that will not parse
            // costs the watch its history — the next poll re-baselines and emits
            // nothing — rather than costing the whole load its rows.
            let notifications: String = r.get(10)?;
            let baseline: String = r.get(11)?;
            Ok(TrackedPr {
                id: r.get(0)?,
                number: r.get(1)?,
                title: r.get(2)?,
                url: r.get(3)?,
                branch: r.get(4)?,
                cwd: r.get(5)?,
                session_id: r.get(6)?,
                created_at: r.get(7)?,
                repo_nwo: r.get(8)?,
                last_polled_at: r.get(9)?,
                notifications: serde_json::from_str(&notifications).unwrap_or_default(),
                baseline: serde_json::from_str(&baseline).unwrap_or_default(),
            })
        })?;
        Ok(rows.collect::<rusqlite::Result<Vec<_>>>()?)
    }

    fn claim_dispatch(&self, dispatch_id: &str, session_id: Option<&str>) -> Result<bool> {
        // The primary key does the arbitration: two concurrent claims cannot both
        // insert, so exactly one caller sees `true`.
        let inserted = self.conn().execute(
            "INSERT OR IGNORE INTO dispatches (dispatch_id, session_id, created_at) \
             VALUES (?1, ?2, ?3)",
            params![dispatch_id, session_id, juancoded_core::model::now_ms()],
        )?;
        Ok(inserted == 1)
    }

    fn prune_project(&self, cwd: &str, keep: usize) -> Result<Vec<String>> {
        if keep == 0 {
            return Ok(Vec::new());
        }
        let conn = self.conn();
        // Newest first, then everything past the cap goes. A running session is
        // never pruned: the cap is about history, not about killing live work. An
        // archived one is out of the ranking entirely — see the trait.
        let mut stmt = conn.prepare(
            // `id` breaks the tie for the same reason the session list does: two
            // sessions created inside one millisecond are ordinary here, and without
            // it which of them the cap drops is whatever SQLite happened to scan.
            "SELECT id FROM sessions WHERE cwd = ?1 AND status = 'exited' AND archived = 0 \
             ORDER BY created_at DESC, id DESC LIMIT -1 OFFSET ?2",
        )?;
        let doomed: Vec<String> = stmt
            .query_map(params![cwd, keep as i64], |r| r.get::<_, String>(0))?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        drop(stmt);
        for id in &doomed {
            conn.execute("DELETE FROM sessions WHERE id = ?1", params![id])?;
        }
        Ok(doomed)
    }

    fn project_cwds(&self) -> Result<Vec<String>> {
        let conn = self.conn();
        let mut stmt = conn.prepare("SELECT DISTINCT cwd FROM sessions")?;
        let cwds: Vec<String> = stmt
            .query_map([], |r| r.get::<_, String>(0))?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        Ok(cwds)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use juancoded_core::model::now_ms;

    fn meta(id: &str, cwd: &str, created_at: i64) -> SessionMeta {
        let mut m = SessionMeta::new(
            id.into(),
            ProviderId::Claude,
            cwd.into(),
            "proj".into(),
            now_ms(),
            false,
        );
        m.created_at = created_at;
        m
    }

    fn exited(id: &str, cwd: &str, created_at: i64) -> SessionMeta {
        let mut m = meta(id, cwd, created_at);
        m.status = SessionStatus::Exited;
        m.exit_code = Some(0);
        m
    }

    #[test]
    fn the_default_path_is_not_the_swift_cores_directory() {
        // Set deliberately: the check is that we never land in `data/juancode.db`,
        // whichever variable a harness happens to know about.
        let path = db_path();
        let shown = path.to_string_lossy();
        assert!(shown.ends_with("juancoded-rust.db"), "{shown}");
        assert!(!shown.contains("/data/juancode.db"), "{shown}");
    }

    #[test]
    fn a_session_round_trips_every_field_that_crosses_the_wire() {
        let store = SqliteStore::in_memory().unwrap();
        let mut m = meta("s1", "/tmp/proj", 10);
        m.cli_session_id = Some("cli-1".into());
        m.worktree_path = Some("/tmp/wt".into());
        m.dispatch_id = Some("d-1".into());
        m.usage = Some(SessionUsage {
            input_tokens: 1,
            output_tokens: 2,
            cache_read_tokens: 3,
            cache_write_tokens: 4,
            total_tokens: 10,
            cost_usd: Some(0.5),
            context_tokens: Some(4),
            context_window: Some(200_000),
            model: Some("claude-opus-5".into()),
        });
        store.upsert(&m).unwrap();
        assert_eq!(store.get("s1").unwrap().as_ref(), Some(&m));

        m.status = SessionStatus::Exited;
        m.exit_code = Some(7);
        store.upsert(&m).unwrap();
        let back = store.get("s1").unwrap().unwrap();
        assert_eq!(back.status, SessionStatus::Exited);
        assert_eq!(back.exit_code, Some(7));
        assert_eq!(store.all().unwrap().len(), 1);
    }

    #[test]
    fn handover_lineage_survives_a_restart() {
        let store = SqliteStore::in_memory().unwrap();
        let mut m = meta("new", "/tmp/proj", 10);
        m.successor_of = Some("old".into());
        store.upsert(&m).unwrap();
        assert_eq!(
            store.get("new").unwrap().unwrap().successor_of.as_deref(),
            Some("old")
        );
        store.upsert(&meta("plain", "/tmp/proj", 11)).unwrap();
        assert_eq!(store.get("plain").unwrap().unwrap().successor_of, None);
    }

    #[test]
    fn the_spawn_preset_and_pinned_model_survive_a_restart() {
        let store = SqliteStore::in_memory().unwrap();
        let mut m = meta("s1", "/tmp/proj", 10);
        m.preset = Some("review".into());
        m.pinned_model = Some("opus[1m]".into());
        store.upsert(&m).unwrap();
        let back = store.get("s1").unwrap().unwrap();
        assert_eq!(back.preset.as_deref(), Some("review"));
        assert_eq!(back.pinned_model.as_deref(), Some("opus[1m]"));

        // A session created with neither reads back as neither.
        store.upsert(&meta("s2", "/tmp/proj", 11)).unwrap();
        let bare = store.get("s2").unwrap().unwrap();
        assert_eq!((bare.preset, bare.pinned_model), (None, None));
    }

    #[test]
    fn a_parked_branch_survives_a_restart() {
        let store = SqliteStore::in_memory().unwrap();
        let mut m = meta("s1", "/tmp/proj", 10);
        m.parked_branch = Some("juancode/s1".into());
        store.upsert(&m).unwrap();
        let back = store.get("s1").unwrap().unwrap();
        assert_eq!(back.parked_branch.as_deref(), Some("juancode/s1"));
    }

    #[test]
    fn scrollback_is_stored_with_the_grid_it_was_parsed_at() {
        let store = SqliteStore::in_memory().unwrap();
        store.upsert(&meta("s1", "/tmp", 1)).unwrap();
        store
            .save_scrollback("s1", 43, 11, b"wrapped\x1b[Hbytes")
            .unwrap();
        let back = store.scrollback("s1").unwrap().unwrap();
        assert_eq!((back.cols, back.rows), (43, 11));
        assert_eq!(back.bytes, b"wrapped\x1b[Hbytes");
        // Overwriting at a new grid replaces both halves together; there is no way
        // to end up with bytes from one width and a number from another.
        store.save_scrollback("s1", 100, 30, b"later").unwrap();
        let back = store.scrollback("s1").unwrap().unwrap();
        assert_eq!(
            (back.cols, back.rows, back.bytes),
            (100, 30, b"later".to_vec())
        );
    }

    fn row(seq: u64) -> TranscriptRow {
        TranscriptRow {
            seq,
            json: format!("{{\"seq\":{seq}}}"),
        }
    }

    #[test]
    fn a_transcript_is_replayed_oldest_first_and_kept_to_its_bound() {
        let store = SqliteStore::in_memory().unwrap();
        store.upsert(&meta("s1", "/tmp", 1)).unwrap();
        let rows: Vec<TranscriptRow> = (0..10).map(row).collect();
        store.append_transcript("s1", &rows, 0).unwrap();
        let back = store.transcript("s1", 0).unwrap();
        assert_eq!(back.len(), 10);
        assert_eq!(back.first().unwrap().seq, 0, "history replays forwards");
        assert_eq!(back.last().unwrap().seq, 9);

        // A limit is a tail, not a head: the recent end of a long session is the half
        // worth drawing.
        let tail = store.transcript("s1", 3).unwrap();
        assert_eq!(
            tail.iter().map(|r| r.seq).collect::<Vec<_>>(),
            vec![7, 8, 9]
        );

        // Writing with a bound trims what fell out of it, and does so by sequence, so
        // the surviving window is always the newest.
        store.append_transcript("s1", &[row(10)], 4).unwrap();
        assert_eq!(
            store
                .transcript("s1", 0)
                .unwrap()
                .iter()
                .map(|r| r.seq)
                .collect::<Vec<_>>(),
            vec![7, 8, 9, 10]
        );
    }

    #[test]
    fn re_appending_a_record_already_stored_is_not_a_second_copy() {
        let store = SqliteStore::in_memory().unwrap();
        store.upsert(&meta("s1", "/tmp", 1)).unwrap();
        store.append_transcript("s1", &[row(0), row(1)], 0).unwrap();
        // A poll that re-read its own tail — the (session, seq) identity is what makes
        // that harmless rather than a duplicate on somebody's screen.
        store.append_transcript("s1", &[row(1), row(2)], 0).unwrap();
        assert_eq!(
            store
                .transcript("s1", 0)
                .unwrap()
                .iter()
                .map(|r| r.seq)
                .collect::<Vec<_>>(),
            vec![0, 1, 2]
        );
    }

    #[test]
    fn a_transcript_survives_reopening_the_same_file() {
        let dir = std::env::temp_dir().join(format!("juancoded-transcript-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("store.db");
        {
            let store = SqliteStore::open(&path).unwrap();
            store.upsert(&meta("s1", "/tmp", 1)).unwrap();
            store.append_transcript("s1", &[row(0), row(1)], 0).unwrap();
        }
        // The whole point of the table: a second daemon over the same file can draw a
        // history the first one read.
        let store = SqliteStore::open(&path).unwrap();
        assert_eq!(store.transcript("s1", 0).unwrap().len(), 2);
        std::fs::remove_dir_all(&dir).ok();
    }

    fn said(seq: u64, kind: &str, text: &str) -> TranscriptRow {
        let field = if kind == "turnStart" {
            "prompt"
        } else {
            "text"
        };
        TranscriptRow {
            seq,
            json: format!(
                r#"{{"session":"s1","source":"claude-jsonl","seq":{seq},"kind":"{kind}","{field}":{}}}"#,
                serde_json::to_string(text).unwrap()
            ),
        }
    }

    #[test]
    fn a_session_this_desktop_never_opened_is_still_found_by_what_was_said_in_it() {
        // The whole of juancode-rz4c: a dispatched session has a row and a transcript
        // here and no scrollback anywhere, and searching it used to answer on its
        // title alone.
        let store = SqliteStore::in_memory().unwrap();
        store.upsert(&meta("s1", "/tmp", 1)).unwrap();
        store
            .append_transcript(
                "s1",
                &[
                    said(0, "turnStart", "fix the reaper window"),
                    said(1, "assistant", "the idle sweep runs in the daemon"),
                ],
                0,
            )
            .unwrap();
        assert!(store.scrollback("s1").unwrap().is_none());

        let hits = store.search("idle sweep", 10).unwrap();
        assert_eq!(hits.len(), 1, "{hits:?}");
        assert_eq!(hits[0].session_id, "s1");
        assert!(
            hits[0].snippet.contains("[idle sweep]"),
            "the match is bracketed: {:?}",
            hits[0].snippet
        );
    }

    #[test]
    fn a_word_only_a_tool_call_used_is_not_a_hit() {
        // Tool calls and their results are 80% of the bytes and almost none of the
        // meaning: matching in them answers "which session ran grep".
        let store = SqliteStore::in_memory().unwrap();
        store.upsert(&meta("s1", "/tmp", 1)).unwrap();
        store
            .append_transcript("s1", &[said(0, "toolResult", "ripgrep found nothing")], 0)
            .unwrap();
        assert!(store.search("ripgrep", 10).unwrap().is_empty());
    }

    #[test]
    fn the_envelope_every_record_carries_is_not_searchable_text() {
        // Every record says `"source":"claude-jsonl"`. Matching the raw JSON made a
        // search for "claude" return 764 of 857 sessions on the real store where the
        // text itself was in 377.
        let store = SqliteStore::in_memory().unwrap();
        store.upsert(&meta("s1", "/tmp", 1)).unwrap();
        store
            .append_transcript("s1", &[said(0, "assistant", "nothing to see")], 0)
            .unwrap();
        assert!(store.search("claude-jsonl", 10).unwrap().is_empty());
    }

    #[test]
    fn scrollback_is_searched_too_for_a_session_with_no_transcript() {
        let store = SqliteStore::in_memory().unwrap();
        store.upsert(&meta("s1", "/tmp", 1)).unwrap();
        store
            .save_scrollback("s1", 80, 24, b"\x1b[32mcompiling juancoded-vt\x1b[0m")
            .unwrap();
        let hits = store.search("juancoded-vt", 10).unwrap();
        assert_eq!(hits.len(), 1, "{hits:?}");
        assert!(hits[0].snippet.contains("[juancoded-vt]"), "{hits:?}");
    }

    #[test]
    fn hits_come_back_newest_first_and_no_more_than_asked_for() {
        let store = SqliteStore::in_memory().unwrap();
        for (i, id) in ["old", "middle", "newest"].iter().enumerate() {
            let mut m = meta(id, "/tmp", i as i64);
            m.updated_at = i as i64;
            store.upsert(&m).unwrap();
            store
                .append_transcript(id, &[said(0, "assistant", "the shared word")], 0)
                .unwrap();
        }
        let hits = store.search("shared word", 10).unwrap();
        assert_eq!(
            hits.iter()
                .map(|h| h.session_id.as_str())
                .collect::<Vec<_>>(),
            vec!["newest", "middle", "old"]
        );
        assert_eq!(store.search("shared word", 2).unwrap().len(), 2);
        assert!(store.search("shared word", 0).unwrap().is_empty());
    }

    #[test]
    fn a_query_that_is_all_wildcard_matches_nothing_rather_than_everything() {
        let store = SqliteStore::in_memory().unwrap();
        store.upsert(&meta("s1", "/tmp", 1)).unwrap();
        store
            .append_transcript("s1", &[said(0, "assistant", "plain text")], 0)
            .unwrap();
        assert!(store.search("%", 10).unwrap().is_empty());
        assert!(store.search("  ", 10).unwrap().is_empty());
    }

    #[test]
    fn deleting_a_session_takes_its_scrollback_and_queue_with_it() {
        let store = SqliteStore::in_memory().unwrap();
        store.upsert(&meta("s1", "/tmp", 1)).unwrap();
        store.save_scrollback("s1", 80, 24, b"bytes").unwrap();
        store
            .enqueue(&QueuedMessage {
                id: "q1".into(),
                session_id: "s1".into(),
                text: "hello".into(),
                created_at: 1,
            })
            .unwrap();
        store.append_transcript("s1", &[row(0)], 0).unwrap();
        store.delete("s1").unwrap();
        assert!(store.scrollback("s1").unwrap().is_none());
        assert!(store.queue("s1").unwrap().is_empty());
        // The per-project bound is this cascade: pruning a project drops sessions, and
        // dropping a session drops its transcript. There is no second retention knob.
        assert!(store.transcript("s1", 0).unwrap().is_empty());
    }

    #[test]
    fn the_queue_keeps_insertion_order_across_a_reopen() {
        let dir = std::env::temp_dir().join(format!("juancoded-store-{}", std::process::id()));
        let path = dir.join("q.db");
        std::fs::remove_dir_all(&dir).ok();
        {
            let store = SqliteStore::open(&path).unwrap();
            store.upsert(&meta("s1", "/tmp", 1)).unwrap();
            for (i, text) in ["first", "second", "third"].iter().enumerate() {
                store
                    .enqueue(&QueuedMessage {
                        id: format!("q{i}"),
                        session_id: "s1".into(),
                        text: (*text).into(),
                        created_at: i as i64,
                    })
                    .unwrap();
            }
            assert!(store.dequeue("s1", "q1").unwrap());
            // Neither an id from another session nor one already gone is a deletion.
            assert!(!store.dequeue("s2", "q0").unwrap());
            assert!(!store.dequeue("s1", "q1").unwrap());
        }
        let store = SqliteStore::open(&path).unwrap();
        let texts: Vec<String> = store
            .queue("s1")
            .unwrap()
            .into_iter()
            .map(|q| q.text)
            .collect();
        assert_eq!(texts, ["first", "third"]);
        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn a_forgotten_conversation_stays_forgotten_after_its_row_is_gone() {
        let store = SqliteStore::in_memory().unwrap();
        let mut m = meta("s1", "/tmp/a", 1);
        m.cli_session_id = Some("conv-1".into());
        store.upsert(&m).unwrap();
        assert_eq!(store.used_cli_session_ids().unwrap(), vec!["conv-1"]);

        store.forget_cli_session("conv-1", "s1").unwrap();
        store.delete("s1").unwrap();

        // The row is gone, so the id is "unused" again — which is precisely why the
        // tombstone has to be somewhere else.
        assert!(store.used_cli_session_ids().unwrap().is_empty());
        assert_eq!(store.forgotten_cli_session_ids().unwrap(), vec!["conv-1"]);
    }

    #[test]
    fn forgetting_the_same_conversation_twice_is_one_tombstone() {
        let store = SqliteStore::in_memory().unwrap();
        store.forget_cli_session("conv-1", "s1").unwrap();
        store.forget_cli_session("conv-1", "s2").unwrap();
        assert_eq!(store.forgotten_cli_session_ids().unwrap(), vec!["conv-1"]);
    }

    /// The distinction the whole table rests on: a project trimmed for space has not
    /// been forgotten, and its conversations must stay adoptable.
    #[test]
    fn the_retention_sweep_leaves_no_tombstones() {
        let store = SqliteStore::in_memory().unwrap();
        for (i, id) in ["p1", "p2", "p3"].iter().enumerate() {
            let mut m = exited(id, "/tmp/proj", i as i64 + 1);
            m.cli_session_id = Some(format!("conv-{id}"));
            store.upsert(&m).unwrap();
        }
        let pruned = store.prune_project("/tmp/proj", 1).unwrap();
        assert_eq!(pruned.len(), 2, "{pruned:?}");
        assert!(store.forgotten_cli_session_ids().unwrap().is_empty());
    }

    #[test]
    fn a_dispatch_id_can_only_be_claimed_once() {
        let store = SqliteStore::in_memory().unwrap();
        assert!(store.claim_dispatch("d-1", Some("s1")).unwrap());
        assert!(!store.claim_dispatch("d-1", Some("s2")).unwrap());
        assert!(store.claim_dispatch("d-2", None).unwrap());
    }

    #[test]
    fn the_retention_cap_is_per_project_and_spares_the_living() {
        let store = SqliteStore::in_memory().unwrap();
        for i in 0..5 {
            store
                .upsert(&exited(&format!("a{i}"), "/proj/a", i))
                .unwrap();
        }
        for i in 0..3 {
            store
                .upsert(&exited(&format!("b{i}"), "/proj/b", i))
                .unwrap();
        }
        // Still running, and the oldest row in its project.
        store.upsert(&meta("a-live", "/proj/a", -1)).unwrap();

        let pruned = store.prune_project("/proj/a", 2).unwrap();
        assert_eq!(pruned.len(), 3, "{pruned:?}");
        assert!(store.get("a4").unwrap().is_some());
        assert!(store.get("a3").unwrap().is_some());
        assert!(
            store.get("a-live").unwrap().is_some(),
            "a live session was pruned"
        );
        // The other project is untouched, which is what "per project" means.
        assert_eq!(store.prune_project("/proj/b", 5).unwrap().len(), 0);
        assert_eq!(store.all().unwrap().len(), 3 + 3);
    }

    /// Archiving is the one way to keep a session past the cap — the promise the
    /// Swift core makes for this same setting, and one the Rust core did not keep.
    #[test]
    fn an_archived_session_is_neither_pruned_nor_counted() {
        let store = SqliteStore::in_memory().unwrap();
        for i in 0..4 {
            let mut m = exited(&format!("a{i}"), "/proj/a", i);
            // The two oldest are archived, so a cap of 2 has to look past them to
            // find its candidates instead of spending both slots on them.
            m.archived = i < 2;
            store.upsert(&m).unwrap();
        }

        assert!(store.prune_project("/proj/a", 2).unwrap().is_empty());
        assert_eq!(store.all().unwrap().len(), 4);

        // One more unarchived session, and it is the oldest unarchived one that goes
        // — never one of the archived pair, however old they are.
        store.upsert(&exited("a4", "/proj/a", 4)).unwrap();
        assert_eq!(store.prune_project("/proj/a", 2).unwrap(), vec!["a2"]);
        assert!(store.get("a0").unwrap().is_some());
        assert!(store.get("a1").unwrap().is_some());
    }

    /// A sweep with no session in hand has to find the projects for itself.
    #[test]
    fn the_store_lists_its_projects_once_each() {
        let store = SqliteStore::in_memory().unwrap();
        store.upsert(&exited("a0", "/proj/a", 0)).unwrap();
        store.upsert(&exited("a1", "/proj/a", 1)).unwrap();
        store.upsert(&exited("b0", "/proj/b", 0)).unwrap();
        let mut cwds = store.project_cwds().unwrap();
        cwds.sort();
        assert_eq!(cwds, vec!["/proj/a".to_string(), "/proj/b".to_string()]);
    }

    /// The regression the default itself is: nobody asked for a cap, so nothing is
    /// deleted. A default of 40 here made `JUANCODE_CORE=rust` a destructive switch
    /// on its own, against history the Swift core had deliberately kept.
    #[test]
    fn the_default_cap_is_off_and_keeps_every_session() {
        static ENV: Mutex<()> = Mutex::new(());
        let _serialise = ENV.lock().unwrap_or_else(|e| e.into_inner());
        let restore = std::env::var("JUANCODE_SESSIONS_PER_PROJECT").ok();
        std::env::remove_var("JUANCODE_SESSIONS_PER_PROJECT");
        let default_cap = sessions_per_project();
        // An explicit cap is still honoured — the fix is the default, not the knob.
        std::env::set_var("JUANCODE_SESSIONS_PER_PROJECT", "5");
        let asked_for = sessions_per_project();
        match restore {
            Some(v) => std::env::set_var("JUANCODE_SESSIONS_PER_PROJECT", v),
            None => std::env::remove_var("JUANCODE_SESSIONS_PER_PROJECT"),
        }
        assert_eq!(default_cap, 0, "an unasked-for cap is a silent hard delete");
        assert_eq!(asked_for, 5);

        let store = SqliteStore::in_memory().unwrap();
        for i in 0..50 {
            store.upsert(&exited(&format!("s{i}"), "/proj", i)).unwrap();
        }
        assert!(store
            .prune_project("/proj", default_cap)
            .unwrap()
            .is_empty());
        assert_eq!(store.all().unwrap().len(), 50);
    }

    #[test]
    fn a_cap_of_zero_keeps_everything() {
        let store = SqliteStore::in_memory().unwrap();
        for i in 0..10 {
            store.upsert(&exited(&format!("s{i}"), "/proj", i)).unwrap();
        }
        assert!(store.prune_project("/proj", 0).unwrap().is_empty());
        assert_eq!(store.all().unwrap().len(), 10);
    }

    #[test]
    fn adopted_conversation_ids_are_readable_back_so_an_adopt_cannot_duplicate() {
        let store = SqliteStore::in_memory().unwrap();
        let mut m = meta("s1", "/tmp", 1);
        m.cli_session_id = Some("external-0001".into());
        store.upsert(&m).unwrap();
        store.upsert(&meta("s2", "/tmp", 2)).unwrap();
        assert_eq!(store.used_cli_session_ids().unwrap(), ["external-0001"]);
    }

    #[test]
    fn tracked_prs_survive_and_untrack_cleanly() {
        let store = SqliteStore::in_memory().unwrap();
        let mut pr = TrackedPr {
            id: "t1".into(),
            number: 4242,
            title: "fixture".into(),
            url: "https://example.invalid/pr/4242".into(),
            branch: "main".into(),
            cwd: "/repo".into(),
            session_id: Some("s1".into()),
            repo_nwo: None,
            baseline: Default::default(),
            notifications: Vec::new(),
            last_polled_at: None,
            created_at: 5,
        };
        store.upsert_tracked_pr(&pr).unwrap();
        assert_eq!(store.tracked_prs().unwrap(), vec![pr.clone()]);

        // The two things a restart must not lose: an open decision nobody has dealt
        // with, and the baseline that stops the next poll replaying old activity as new.
        pr.notifications
            .push(juancoded_core::pr::TrackNotification {
                id: "n1".into(),
                pr_number: 4242,
                message: "@somebody requested changes".into(),
                created_at: 6,
            });
        pr.baseline.baselined = true;
        pr.baseline.checks = juancoded_core::pr::PrChecks::Failing;
        pr.baseline.seen_comment_ids.insert("c1".into());
        pr.repo_nwo = Some("owner/repo".into());
        pr.last_polled_at = Some(7);
        store.upsert_tracked_pr(&pr).unwrap();
        let back = store.tracked_prs().unwrap();
        assert_eq!(back, vec![pr.clone()]);
        assert_eq!(
            back[0].state(),
            juancoded_core::pr::TrackState::NeedsDecision,
            "the badge is derived, so it comes back from the decision rather than a column"
        );
        let stored_state: String = store
            .conn()
            .query_row("SELECT state FROM tracked_prs WHERE id = 't1'", [], |r| {
                r.get(0)
            })
            .unwrap();
        assert_eq!(
            stored_state, "needs_decision",
            "the column is still written, for whoever opens the file with sqlite3"
        );

        store.untrack_pr("t1").unwrap();
        assert!(store.tracked_prs().unwrap().is_empty());
    }
}
