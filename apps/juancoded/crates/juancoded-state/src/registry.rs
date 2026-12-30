//! The session registry: the one owner of every session's lifecycle, and the one
//! authority over its grid.
//!
//! Everything structural about this file exists to make a class of bug unwritable
//! rather than fixed:
//!
//! * **One grid, one feeder.** The pty pump publishes bytes on the bus; the
//!   `pty-to-grid` plugin is the only listener that feeds a grid, and the grid lives
//!   behind the `terminal` service's single lock. There is no second parser to race
//!   on the same stream (juancode-9goj), because there is no second parser.
//! * **One resize authority.** [`GridState`] arbitrates, the registry writes the pty
//!   and the grid from the same call, and clients are told which of the three
//!   outcomes happened. A viewer cannot disagree with the pty about cols/rows
//!   (juancode-1th, juancode-8llo).
//! * **Scrollback is never replayed at a guessed width.** Bytes are persisted with
//!   the grid they were written at, and the replay grid is rebuilt at that grid —
//!   the same code path after an exit and after a daemon restart (juancode-grnu).
//! * **The daemon never waits on a client.** Output goes out over a broadcast that
//!   drops a slow receiver's backlog instead of blocking the producer, so a wedged
//!   surface stalls itself and nothing else (juancode-d89, o9h2, jpvj).
//!
//! Pty feeds are deliberately *not* coalesced. Measured parse cost is 0.0769 ms per
//! 16 KB here and parse was never the lag source, so batching would trade a real
//! latency floor for an imaginary saving.

use std::collections::{HashMap, HashSet, VecDeque};
use std::sync::atomic::{AtomicI64, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use tokio::sync::broadcast;
use tracing::{debug, info, warn};

use juancoded_cordis::events::{ExitInfo, OutputFrame, SessionExit, SessionOutput};
use juancoded_cordis::services::pty::PtySpawnApi;
use juancoded_cordis::services::terminal::TerminalApi;
use juancoded_cordis::Bus;
use juancoded_core::activity::{
    ActivityDetector, ActivityEvidence, ScreenText, PROMPT_REGION_ROWS, SETTLE_MS, WATCHDOG_MS,
};
use juancoded_core::changes::{self, ChangeStat};
use juancoded_core::model::{
    now_ms, PromptDelivery, PromptDeliveryState, ProviderId, SessionActivity, SessionMeta,
    SessionStatus,
};
use juancoded_core::preset::PresetStore;
use juancoded_core::pricing;
use juancoded_core::provider::{resolve_provider_bin, IdSource, Providers, SpawnOptions};
use juancoded_core::pty::{AdoptSpec, PtyEvent, PtyHandle, SpawnSpec};
use juancoded_core::usage::UsageFold;
use juancoded_core::worktree;
use juancoded_persistence::{discovery, QueuedMessage, Scrollback, SearchHit, SessionStore};
use juancoded_transcripts::{TranscriptEvent, TranscriptRecord};
use juancoded_vt::{ScreenPeek, Snapshot};

use crate::grid::{ClientId, GridState, ResizeOutcome};
use crate::reaper::ReapProbe;
use crate::stuck::StuckAlert;

/// How long between scrollback flushes for a session that keeps producing output. A
/// hard-killed daemon loses at most this much history; a write per chunk would put a
/// SQLite blob on the hot path for nothing.
const FLUSH_EVERY: Duration = Duration::from_secs(2);

/// What the registry publishes. One bus for every consumer: WebSocket connections,
/// the sidecar, a future TUI.
#[derive(Debug, Clone)]
pub enum SessionEvent {
    ProgramStatusChanged {
        session_id: String,
        records: Vec<juancoded_vt::program_status::ProgramStatusRecord>,
    },
    Output {
        session_id: String,
        bytes: Arc<Vec<u8>>,
    },
    Activity {
        session_id: String,
        state: SessionActivity,
        notify: bool,
        changes: Option<ChangeStat>,
        dispatch_id: Option<String>,
    },
    Exit {
        session_id: String,
        exit_code: Option<i32>,
    },
    /// A session's persisted row changed out of band: a title the CLI set for
    /// itself, a discovered conversation id, a permission-mode flip. Carries the
    /// whole row, so a consumer replaces it wholesale instead of patching fields.
    Meta {
        session_id: String,
        meta: SessionMeta,
    },
    /// A session's steering queue moved: something was queued or cancelled.
    ///
    /// It deliberately carries no items. A consumer reads the ordered list at the
    /// moment it sends it, so a notification that arrives late cannot put a stale
    /// snapshot on the wire behind a fresher one, and a consumer that dropped
    /// notifications while lagging still converges on the truth.
    QueueChanged { session_id: String },
    /// The arbitrated grid changed hands: a request was granted, or an owner let go.
    /// `owner` is `None` for a release. Every consumer hears it, unlike a resize
    /// outcome, which only ever reaches the client that asked.
    GridChange {
        session_id: String,
        owner: Option<ClientId>,
        cols: u16,
        rows: u16,
    },
    /// A session was forgotten: its pty is dead, its row is out of the store, and
    /// whatever worktree it owned has been reaped. Every consumer hears it, because a
    /// row a client keeps showing after the daemon has dropped it is the mirror rot
    /// juancode-75c5 is about.
    ///
    /// Distinct from `Exit`, and never a substitute for it. An exit says the process
    /// is gone and the row is still there to attach to and replay; this says there is
    /// nothing left to come back for.
    Deleted {
        session_id: String,
        /// The tree that was removed, when there was one. `None` covers both a
        /// session that never had one and a removal that failed — `worktree_removed`
        /// is what tells those apart.
        worktree_path: Option<String>,
        /// Whether the reap succeeded, for a session that had a tree. `None` when
        /// there was no tree to reap.
        worktree_removed: Option<bool>,
    },
    /// A session looks like it is going nowhere: the same tool call over and over, or
    /// a claim to be working with nothing behind it. See [`crate::stuck`].
    ///
    /// Purely advisory. Nothing in the daemon acts on it — no kill, no sleep, no input
    /// — and a consumer that ignores it loses nothing but a Telegram message. It is on
    /// this bus rather than a channel of its own because the sidecar already holds one
    /// socket for exactly this class of thing, and a second one would be a second
    /// reconnect story for a heuristic.
    Stuck {
        session_id: String,
        alert: StuckAlert,
        dispatch_id: Option<String>,
    },
    /// A transcript batch moved a session's recent rows (juancode-m3mt.21): the tail a
    /// `/messages` read would answer, chat-shaped, so the map's live cues follow a push
    /// instead of polling that read. Tool inputs arrive already cut to their target keys.
    ToolRecords {
        session_id: String,
        records: Vec<serde_json::Value>,
    },
}

#[derive(Debug, Clone)]
pub struct CreateRequest {
    pub provider: ProviderId,
    pub cwd: String,
    pub cols: u16,
    pub rows: u16,
    pub skip_permissions: bool,
    pub model: Option<String>,
    /// The name of a per-spawn instruction set, resolved against juancode's own
    /// preset directory before anything is spawned. `None` = none, and a name that
    /// resolves to nothing is an error rather than a session started without it.
    pub preset: Option<String>,
    /// Run in a fresh git worktree off `cwd` instead of in `cwd` itself. Several
    /// agents are routinely dispatched into one checkout at once, and this is the
    /// only thing keeping them off each other's files, so it is never best-effort:
    /// a create that asks for it and cannot have it is an error, not a session in
    /// the shared tree (juancode-yiho).
    pub isolate_worktree: bool,
    /// What to call that tree: `<repo>-worktrees/<name>`, branch `juancode/<name>`.
    /// `None` names it after the session, which is what the id prefix below is. A
    /// caller has a name of its own when it carries meaning — the desktop's fan-out
    /// numbers a family of trees off one question — and an unusable one is refused
    /// rather than silently replaced, same as any other part of the isolation promise.
    pub worktree_name: Option<String>,
    /// With `isolate_worktree`: check this EXISTING branch out into a pool slot
    /// instead of cutting `juancode/<name>` (a tracked PR's head branch). The slot is
    /// recorded like any other, so deleting the session gives it back.
    pub checkout_branch: Option<String>,
    pub workspace_checkout: Option<worktree::WorkspaceCheckout>,
    pub dispatch_id: Option<String>,
    /// The connection that will drive this session's grid. It claims ownership up
    /// front: the client that spawned a session at a size owns that size.
    pub owner: ClientId,
}

/// Adopting a conversation that was started outside juancode, by its own CLI id.
#[derive(Debug, Clone)]
pub struct AdoptRequest {
    pub provider: ProviderId,
    pub cli_session_id: String,
    pub cwd: String,
    /// When the conversation really began, not when we noticed it.
    pub start_ms: i64,
    pub cols: u16,
    pub rows: u16,
    pub owner: ClientId,
}

/// What a delete did, for the frame that reports it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Deleted {
    pub session_id: String,
    /// The tree the row named, when it had one. Reported even on a failed reap, so
    /// the path a human has to remove by hand reaches the client.
    pub worktree_path: Option<String>,
    /// Whether the reap succeeded. `None` when there was no tree, or another session
    /// still records it.
    pub worktree_removed: Option<bool>,
}

/// The payload of an `attached` frame, plus the exit a client that missed it is owed.
#[derive(Debug, Clone)]
pub struct Attached {
    pub meta: SessionMeta,
    pub scrollback: String,
    /// `Some` when the session is already over: the client is re-told the exit rather
    /// than left waiting for one that already happened.
    pub replay_exit: Option<Option<i32>>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum StateError {
    /// No such session, live or remembered.
    NotFound,
    /// The session exists but has no live pty.
    NotRunning,
    NotADirectory(String),
    /// Isolation was asked for and could not be given. Carries git's own reason.
    Worktree(String),
    /// A `create.preset` name the core could not turn into an instruction set.
    /// Carries the store's own reason.
    Preset(String),
    DispatchAlreadyProcessed(String),
    /// A dead session with no CLI conversation id to resume from.
    Unresumable(String),
    /// A restart-as-fresh asked of a session whose pty is still up. Refused rather
    /// than honoured: the restart throws the running conversation away, and a client
    /// that believes the session is dead should be told it is not.
    StillRunning,
    Spawn(String),
    Store(String),
}

impl std::fmt::Display for StateError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::NotFound => write!(f, "Session not found"),
            Self::NotRunning => write!(f, "Session is not running"),
            Self::NotADirectory(cwd) => write!(f, "\"{cwd}\" is not an existing directory"),
            Self::Worktree(why) => write!(f, "{why}"),
            Self::Preset(why) => write!(f, "Preset rejected: {why}"),
            Self::DispatchAlreadyProcessed(id) => {
                write!(f, "Dispatch {id} was already processed")
            }
            Self::Unresumable(reason) => write!(f, "{reason}"),
            Self::StillRunning => write!(
                f,
                "Session is still running; kill it before restarting fresh"
            ),
            Self::Spawn(why) => write!(f, "{why}"),
            Self::Store(why) => write!(f, "{why}"),
        }
    }
}

impl std::error::Error for StateError {}

/// The reason a dead session cannot be revived, worded for a human.
pub const UNRESUMABLE_REASON: &str =
    "No prior CLI conversation could be found to resume this session.";

/// One pass of post-spawn conversation-id discovery: `(source, cwd, since_ms, excluded)`.
///
/// `excluded` is every conversation id already claimed by another session or forgotten
/// by the user, so two concurrent spawns in one folder never adopt the same chat.
/// A function rather than a service key because it is a pure lookup into somebody
/// else's files, with no state and nothing to unmount.
pub type IdScanner =
    Arc<dyn Fn(IdSource, &str, i64, &HashSet<String>) -> Option<String> + Send + Sync>;

/// Knobs the daemon sets once at boot.
pub struct RegistryConfig {
    /// Bytes of scrollback kept per session, in memory and in the DB.
    pub scrollback_cap: usize,
    /// Sessions kept per project. 0 = unlimited.
    pub retention: usize,
    /// Grid a client with no viewport of its own gets. The spawn width is permanent
    /// for whatever the CLI prints in its first turn, so this is deliberately roomy.
    pub default_grid: (u16, u16),
    /// Stand in a program for every provider. Tests point this at `/bin/cat` so they
    /// need no CLI installed; production leaves it `None` and resolves from PATH.
    pub program_override: Option<(String, Vec<String>)>,
    /// How the registry learns the conversation id of a CLI that mints its own.
    /// `None` means it does not go looking, which is what a tree with a stand-in
    /// program wants: there is no real CLI writing a rollout file or a session row.
    pub discover_id: Option<IdScanner>,
    /// How long to keep asking, and how often, per source.
    pub discovery_window: fn(IdSource) -> (Duration, Duration),
    /// `worktree-pool.json`, read on every create and delete so Settings can change
    /// the cap without a restart.
    pub worktree_pool_config: std::path::PathBuf,
}

impl Default for RegistryConfig {
    fn default() -> Self {
        Self {
            scrollback_cap: std::env::var("JUANCODE_SCROLLBACK")
                .ok()
                .and_then(|v| v.parse().ok())
                .unwrap_or(256 * 1024),
            retention: juancoded_persistence::sessions_per_project(),
            default_grid: (120, 40),
            program_override: None,
            discover_id: Some(Arc::new(discovery::scan_once_excluding)),
            discovery_window: discovery::window,
            worktree_pool_config: worktree::pool::config_path(),
        }
    }
}

/// Everything one pty launch needs. A struct rather than six positional arguments,
/// because a resize path that swaps cols and rows is exactly the bug this file exists
/// to make unwritable.
struct SpawnPlan {
    program: String,
    args: Vec<String>,
    cwd: String,
    cols: u16,
    rows: u16,
}

/// What reviving a session needs to know: which CLI, where, and whether there is a
/// conversation to resume.
struct Revival {
    provider: ProviderId,
    cwd: String,
    resume: Option<String>,
    /// The id handed to `start_args` when there is nothing to resume. Ordinarily the
    /// juancode id, which is what a pinned-id provider takes as its conversation id;
    /// a fresh restart passes a new pin instead, so the session keeps the id its
    /// client knows while the conversation behind it does not.
    start_id: String,
    cols: u16,
    rows: u16,
}

/// The liveness counters the idle reaper samples, and nothing else reads.
///
/// Atomics rather than another field in the meta lock: they are written on the pty
/// pump's hot path (once per output chunk) and read from a sweep on another task, and
/// neither should ever wait on the other.
///
/// Input is here but is deliberately NOT the liveness signal. A dispatched agent is
/// typed at exactly once and then works for hours, so keying dormancy on keystrokes
/// reads "idle" at its busiest; `last_input_ms` exists to protect a half-typed,
/// unsubmitted prompt that no other signal can see. What the pty *says*
/// (`output_bytes`, read as a rate) and what the detector *remembers* (`last_busy_ms`)
/// are the liveness pair. See `crate::reaper`.
/// Human composer draft tracking, updated only from `human_input` (and reset on
/// respawn / busy transition). Kept in a small mutex because only human keystrokes,
/// turn starts, and the 250ms queue pump touch it — never the hot pty output byte path.
#[derive(Default)]
struct DraftState {
    /// ms-since-epoch of the last human typing/editing keystroke while the composer
    /// holds an unsubmitted draft; 0 when it holds none.
    draft_ms: i64,
    /// True while a bracketed paste (`\x1b[200~` .. `\x1b[201~`) spans frames.
    in_paste: bool,
    /// True when the last non-control byte was `\`, so a following `\r` (Shift+Enter
    /// line continuation, sent either as `\\\r` or across two frames) keeps the draft.
    trailing_backslash: bool,
    /// ms-since-epoch when a human submitted a draft with Enter (`\r`), holding the
    /// queue briefly while the CLI transitions Idle → Busy; cleared on Busy.
    submit_ms: i64,
}

#[derive(Default)]
struct LiveSignals {
    /// ms-since-epoch of the last byte written INTO the pty.
    last_input_ms: AtomicI64,
    /// Human composer draft / post-submit state. Only `human_input` writes drafts, so
    /// the core's own pastes never read as somebody typing.
    draft: Mutex<DraftState>,
    /// ms-since-epoch of the last byte the pty produced.
    last_output_ms: AtomicI64,
    /// Total bytes this session has produced, monotonic across a respawn.
    output_bytes: AtomicU64,
    /// ms-since-epoch of the last moment the detector classified this session
    /// non-idle. `activity` is a snapshot; a whole turn can begin and end between two
    /// sweeps and leave it reading idle.
    last_busy_ms: AtomicI64,
    /// The newest prompts the CLI wrote to its own transcript, and when: proof that a
    /// delivery was taken, whatever the screen shows.
    prompts: Mutex<VecDeque<(i64, String)>>,
}

/// How many recent prompts a session remembers for [`SessionRegistry::prompt_taken`].
const RECENT_PROMPTS: usize = 8;
#[derive(Debug, Clone, serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ActivityExplanation {
    pub session_id: String,
    pub activity: SessionActivity,
    pub evidence: ActivityEvidence,
    pub snapshot_at_ms: i64,
    pub age_ms: i64,
    /// OSC program metadata is informational and never contributes to `activity`.
    pub program_status: ProgramStatusMetadata,
}

#[derive(Debug, Clone, serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ProgramStatusMetadata {
    pub records: Vec<juancoded_vt::program_status::ProgramStatusRecord>,
}

struct LiveSession {
    meta: Mutex<SessionMeta>,
    /// What the transcript seam's `Usage` events are folded through. The running
    /// totals live on `meta.usage` (a durable cursor means a restart resumes rather
    /// than re-reads), so this holds only what the row cannot: the model of the
    /// newest request, and whether every request so far had a price.
    usage: Mutex<UsageFold>,
    /// `None` once the child is gone. The session row outlives its pty.
    pty: Mutex<Option<PtyHandle>>,
    scrollback: Mutex<Ring>,
    grid: Mutex<GridState>,
    activity: Mutex<ActivityDetector>,
    program_status: Mutex<Vec<juancoded_vt::program_status::ProgramStatusRecord>>,
    // Serialize stream updates with input acknowledgements before publishing snapshots.
    program_status_gate: Mutex<()>,
    opts: Mutex<SpawnOptions>,
    signals: LiveSignals,
    /// Bumped on every spawn. A pump whose epoch is stale lost its pty to a respawn
    /// and must not report that pty's exit as the session's.
    epoch: AtomicU64,
}

struct Ring {
    bytes: Vec<u8>,
    /// `false` while the bytes live only in the store: a hydrated row, or a stopped
    /// session whose clean ring was evicted. [`SessionRegistry::ring`] reads them back.
    loaded: bool,
    cap: usize,
    dirty: bool,
    last_flush: Instant,
    /// The grid the stored copy of these bytes was written at. The pair is the unit:
    /// changing the width without rewriting the row would leave the store holding
    /// bytes and a number that never described each other.
    saved_grid: Option<(u16, u16)>,
}

impl Ring {
    fn new(cap: usize) -> Self {
        Self {
            bytes: Vec::new(),
            loaded: true,
            cap,
            dirty: false,
            last_flush: Instant::now(),
            saved_grid: None,
        }
    }

    /// A ring whose bytes stay in the store until something reads them.
    fn stored(cap: usize, saved_grid: Option<(u16, u16)>) -> Self {
        Self {
            loaded: false,
            saved_grid,
            ..Self::new(cap)
        }
    }

    /// Throw the history away. Only a restart that abandons the conversation calls
    /// this: every other path keeps the ring, because every other path is still the
    /// same conversation. Dirty with no saved grid, so the next flush rewrites the
    /// stored row rather than deciding nothing changed and leaving the old bytes
    /// behind for the next `attach` to replay.
    fn reset(&mut self) {
        self.bytes.clear();
        self.loaded = true;
        self.dirty = true;
        self.saved_grid = None;
    }

    fn push(&mut self, bytes: &[u8]) {
        self.bytes.extend_from_slice(bytes);
        if self.bytes.len() > self.cap {
            let drop_to = self.bytes.len() - self.cap;
            self.bytes.drain(..drop_to);
        }
        self.dirty = true;
    }

    fn due(&self) -> bool {
        self.dirty && self.last_flush.elapsed() >= FLUSH_EVERY
    }
}

struct Inner {
    sessions: Mutex<HashMap<String, Arc<LiveSession>>>,
    events: broadcast::Sender<SessionEvent>,
    pty: Arc<dyn PtySpawnApi>,
    terminal: Arc<dyn TerminalApi>,
    store: Arc<dyn SessionStore>,
    bus: Bus,
    config: RegistryConfig,
}

/// The state layer, as one value. Clone-cheap; every clone is the same registry.
#[derive(Clone)]
pub struct SessionRegistry {
    inner: Arc<Inner>,
}

impl SessionRegistry {
    /// The per-project cap this registry prunes to, as configured at construction.
    /// `0` is unlimited. Reported on the wire so an app whose own environment says
    /// something else can say so instead of quietly losing rows to a cap the daemon
    /// was started with and never told anyone about.
    pub fn retention(&self) -> usize {
        self.inner.config.retention
    }

    fn max_idle_worktrees(&self) -> usize {
        self.pool_settings().max_slots
    }

    fn pool_settings(&self) -> worktree::pool::PoolSettings {
        worktree::pool::settings_at(&self.inner.config.worktree_pool_config)
    }

    /// Run a pooled worktree take with this daemon's settings: who owns which slot,
    /// and parking the owner of the one a full repo reclaims.
    fn with_pool(
        &self,
        take: impl FnOnce(
            &worktree::pool::Pool<'_>,
        ) -> Result<
            (worktree::CreatedWorktree, worktree::CreateStages),
            worktree::WorktreeError,
        >,
    ) -> Result<worktree::CreatedWorktree, StateError> {
        let settings = self.pool_settings();
        let owners = if settings.max_slots == 0 {
            Default::default()
        } else {
            self.slot_owners()?
        };
        // Reclaiming reads owners afresh on its first lookup, which runs under the pool
        // lock: the snapshot above predates a concurrent create's take, and reclaiming
        // from it handed one slot to two live sessions (juancode-s8ht).
        let fresh: std::sync::OnceLock<HashMap<String, Vec<worktree::pool::SlotOwner>>> =
            std::sync::OnceLock::new();
        let fresh_owners =
            || fresh.get_or_init(|| self.slot_owners().unwrap_or_else(|_| owners.clone()));
        // Several rows can name one slot. It is as busy as the busiest of them.
        let owner_of = |path: &str| {
            fresh_owners()
                .get(path)?
                .iter()
                .max_by_key(|o| (o.running, o.updated_at_ms))
                .cloned()
        };
        let park_all = |slot: &str, rows: &[worktree::pool::SlotOwner]| {
            rows.iter()
                .all(|o| !o.running && self.park_off_slot(&o.session_id, slot))
        };
        let evict = |owner: &worktree::pool::SlotOwner| {
            fresh_owners()
                .iter()
                .find(|(_, rows)| rows.iter().any(|o| o.session_id == owner.session_id))
                .is_some_and(|(slot, rows)| park_all(slot, rows))
        };
        // A row that outlived the park may have been reopened there and left edits.
        let vacate = |path: &str| {
            owners.get(path).is_none_or(|rows| {
                worktree::pool::is_clean(std::path::Path::new(path)) && park_all(path, rows)
            })
        };
        let pool = worktree::pool::Pool {
            max_idle: settings.max_slots,
            vacate: &vacate,
            reclaim: settings.reclaim_oldest.then_some(worktree::pool::Reclaim {
                owner: &owner_of,
                evict: &evict,
            }),
        };
        take(&pool)
            .map(|(made, stages)| {
                info!(tree = %made.path, ?stages, "took a worktree");
                made
            })
            .map_err(|e| StateError::Worktree(e.0))
    }

    /// Take a session off the slot a full pool is reclaiming, keeping everything else
    /// about it: the row, the conversation, and the branch, which a reactivate checks
    /// out into a slot again. `updated_at` is left alone, so a reclaim does not float
    /// an old session to the top of anybody's list.
    fn park_off_slot(&self, id: &str, slot: &str) -> bool {
        let Some((main, branch)) = worktree::pool::parked_spot(slot) else {
            warn!(
                session = id,
                slot, "could not read the slot's branch, so it was not reclaimed"
            );
            return false;
        };
        let park = |meta: &mut SessionMeta| {
            meta.cwd = main.clone();
            meta.worktree_path = None;
            meta.parked_branch = Some(branch.clone());
        };
        let meta = match self.get(id) {
            Some(live) => {
                let mut meta = live.meta.lock().unwrap_or_else(|e| e.into_inner());
                park(&mut meta);
                meta.clone()
            }
            None => match self.inner.store.get(id) {
                Ok(Some(mut meta)) => {
                    park(&mut meta);
                    meta
                }
                _ => return false,
            },
        };
        match self.inner.store.update(&meta) {
            Ok(true) => {}
            Ok(false) => return false,
            Err(e) => {
                warn!(session = id, error = %e, "could not persist a parked session");
                return false;
            }
        }
        info!(session = id, slot, branch = %branch, "parked to reclaim its worktree slot");
        let _ = self.inner.events.send(SessionEvent::Meta {
            session_id: id.to_string(),
            meta,
        });
        true
    }

    /// Who holds each pooled slot, for choosing which one a full repo gives up.
    fn slot_owners(&self) -> Result<HashMap<String, Vec<worktree::pool::SlotOwner>>, StateError> {
        let rows = self
            .inner
            .store
            .all()
            .map_err(|e| StateError::Store(e.to_string()))?;
        let mut owners: HashMap<String, Vec<worktree::pool::SlotOwner>> = HashMap::new();
        for m in rows {
            let Some(path) = m.worktree_path.clone() else {
                continue;
            };
            // A create's row is written before its pty spawns; it is already running.
            let running = self.get(&m.id).is_some_and(|live| {
                live.pty.lock().unwrap_or_else(|e| e.into_inner()).is_some()
                    || live.meta.lock().unwrap_or_else(|e| e.into_inner()).status
                        == SessionStatus::Running
            });
            owners
                .entry(path)
                .or_default()
                .push(worktree::pool::SlotOwner {
                    session_id: m.id,
                    title: m.title,
                    updated_at_ms: m.updated_at,
                    running,
                });
        }
        Ok(owners)
    }

    /// Build the registry over the services it composes with, rehydrate whatever the
    /// store remembers, and apply the retention cap to all of it. Spawns nothing and
    /// binds nothing.
    pub fn new(
        pty: Arc<dyn PtySpawnApi>,
        terminal: Arc<dyn TerminalApi>,
        store: Arc<dyn SessionStore>,
        bus: Bus,
        config: RegistryConfig,
    ) -> Self {
        let (events, _) = broadcast::channel(4096);
        let inner = Arc::new(Inner {
            sessions: Mutex::new(HashMap::new()),
            events,
            pty,
            terminal,
            store,
            bus,
            config,
        });
        let registry = Self { inner };
        registry.hydrate();
        registry.sweep_retention();
        registry
    }

    /// Read the store back into the session map.
    ///
    /// Every row comes back **exited**: its pty died with the previous daemon, and a
    /// row that claimed to be running would be a session no client could ever get
    /// bytes out of. The scrollback comes back with the grid it was written at, which
    /// is the whole point of storing the two together.
    ///
    /// One kind of row has no grid to come back with: scrollback imported from the
    /// Swift store, which never recorded a width. `Scrollback::grid` reports that as
    /// `None`, so those bytes are replayed at this daemon's default grid — the same
    /// fallback a session with no stored scrollback at all gets, and the same thing
    /// the Swift core's own clients did with this data, which parsed it at whatever
    /// width the window happened to be. The stored pair is kept verbatim in the ring
    /// so nothing downstream mistakes "unknown" for "out of date" and stamps this
    /// process's default over it.
    ///
    /// The one exception is a boot that followed a re-exec of this same process
    /// (juancode-hz7n.2). `execv` keeps the pid, the fd table and the children, so
    /// for a session named in the handoff file the pty is still there — and the only
    /// thing that could not be rebuilt from the store, the live fd/pid wiring, came
    /// across with it. Those rows stay **running**. A named session whose fd turns out
    /// to be dead, or to name a different tty, degrades to the ordinary exited row: a
    /// row that looks alive and is not is worse than one that admits it.
    fn hydrate(&self) {
        let rows = match self.inner.store.all() {
            Ok(rows) => rows,
            Err(e) => {
                warn!(error = %e, "could not read the session store");
                return;
            }
        };
        // Taken, not read: the file names fds in exactly one fd table, so a leftover
        // read by a later boot would adopt numbers that mean something else.
        let mut carried: HashMap<String, AdoptSpec> = juancoded_core::reexec::take()
            .map(|h| {
                h.sessions
                    .into_iter()
                    .map(|s| (s.session, s.spec))
                    .collect()
            })
            .unwrap_or_default();
        let mut adopted: Vec<(String, Arc<LiveSession>)> = Vec::new();
        // Grids only: the bytes stay in the store until a client reads them
        // (juancode-3rvh.1), since thousands of archived rows add up to hundreds of MB.
        let grids = self.inner.store.scrollback_grids().unwrap_or_else(|e| {
            warn!(error = %e, "could not read the stored scrollback grids");
            HashMap::new()
        });
        let mut sessions = self.lock_sessions();
        for mut meta in rows {
            // The pair exactly as stored, unknown included: it is what the row says,
            // and `flush_scrollback` compares against it to decide the row is stale.
            let saved_grid = grids.get(&meta.id).copied();
            let (mut cols, mut rows_) = saved_grid
                .filter(|g| *g != Scrollback::UNKNOWN_GRID)
                .unwrap_or(self.inner.config.default_grid);
            // A pty carried across the exec is the authority on its own grid: it is
            // the size the CLI is still printing at, which the stored pair only
            // remembers as of the last flush.
            let handle = carried.remove(&meta.id).and_then(|spec| {
                let (spec_cols, spec_rows) = (spec.cols, spec.rows);
                match self.inner.pty.adopt(&meta.id, spec) {
                    Ok(handle) => {
                        cols = spec_cols;
                        rows_ = spec_rows;
                        Some(handle)
                    }
                    Err(e) => {
                        warn!(
                            session = meta.id,
                            error = %e,
                            "a pty named in the handoff could not be adopted; this session \
                             comes back exited"
                        );
                        None
                    }
                }
            });
            // The task delivering it died with the old process, and whether it had
            // typed anything is unknown: failed, never retried.
            if meta
                .prompt_delivery
                .as_ref()
                .is_some_and(|d| d.state == PromptDeliveryState::Pending)
            {
                meta.prompt_delivery = Some(PromptDelivery {
                    state: PromptDeliveryState::Failed,
                    verified: None,
                    reason: Some(
                        "the daemon restarted while the prompt was being delivered".into(),
                    ),
                    at: now_ms(),
                });
                let _ = self.inner.store.update(&meta);
            }
            if handle.is_some() {
                if meta.status != SessionStatus::Running {
                    meta.status = SessionStatus::Running;
                    meta.exit_code = None;
                    meta.updated_at = now_ms();
                    let _ = self.inner.store.update(&meta);
                }
            } else if meta.status == SessionStatus::Running {
                meta.status = SessionStatus::Exited;
                meta.updated_at = now_ms();
                let _ = self.inner.store.update(&meta);
            }
            let ring = Ring::stored(self.inner.config.scrollback_cap, saved_grid);
            // A revive does not re-apply the model or the preset, which is what the
            // Swift core's revive does too: both are per-spawn knobs, and a resume
            // carries the conversation's own model. The row still records what the
            // session was created with (`meta.preset` / `meta.pinned_model`). The one
            // exception is an Assistant chat's model: see `wake_model`.
            let opts = SpawnOptions {
                skip_permissions: meta.skip_permissions,
                model: None,
                preset: None,
            };
            let id = meta.id.clone();
            let provider = meta.provider;
            let live = Arc::new(LiveSession {
                usage: Mutex::new(UsageFold::resuming(meta.usage.as_ref())),
                meta: Mutex::new(meta),
                pty: Mutex::new(handle.clone()),
                scrollback: Mutex::new(ring),
                grid: Mutex::new(GridState::new(cols, rows_)),
                activity: Mutex::new(ActivityDetector::for_provider(provider)),
                program_status: Mutex::new(Vec::new()),
                program_status_gate: Mutex::new(()),
                opts: Mutex::new(opts),
                signals: LiveSignals::default(),
                // An adopted session is already on its first pty as far as every pump
                // epoch check is concerned; a respawn from here bumps to 2 the way a
                // respawn of a freshly spawned session bumps to 2.
                epoch: AtomicU64::new(u64::from(handle.is_some())),
            });
            if handle.is_some() {
                adopted.push((id.clone(), Arc::clone(&live)));
            }
            sessions.insert(id, live);
        }
        drop(sessions);
        // After the map lock, because starting a pump publishes and a pump that
        // published into a half-built registry would be reading a map its own caller
        // still holds.
        for (id, live) in adopted {
            let Some(handle) = live.pty.lock().unwrap_or_else(|e| e.into_inner()).clone() else {
                continue;
            };
            let (cols, rows) = {
                let grid = live.grid.lock().unwrap_or_else(|e| e.into_inner());
                (grid.cols, grid.rows)
            };
            // Give the adopted session the grid a spawned one has from its first byte:
            // the stored scrollback replayed at the width it was written at, so the
            // screen is continuous across the swap instead of blank until the CLI
            // happens to repaint.
            self.rebuild_replay_grid(&id, &live, cols, rows);
            let epoch = live.epoch.load(Ordering::SeqCst);
            self.start_pump(id.clone(), live, epoch, handle);
            info!(session = id, "adopted a live pty across a re-exec");
        }
        // Retry missing discovered identities after restart or upgrade. Even an
        // exited session can now have the state a previous discovery window missed.
        let missing: Vec<_> = self
            .lock_sessions()
            .iter()
            .filter_map(|(id, live)| {
                let meta = live.meta.lock().unwrap_or_else(|e| e.into_inner());
                if Providers::spec(meta.provider).id_source == IdSource::Pinned
                    || meta.cli_session_id.is_some()
                {
                    return None;
                }
                Some((id.clone(), Arc::clone(live), meta.provider, meta.created_at))
            })
            .collect();
        for (id, live, provider, since_ms) in missing {
            self.start_id_discovery(&id, &live, provider, since_ms);
        }
        debug!(
            sessions = self.lock_sessions().len(),
            "rehydrated from the store"
        );
        for (orphan, spec) in carried {
            // Closing it is the point, not the warning: the fd came across the exec
            // with FD_CLOEXEC cleared, so an entry nobody adopted would stay open for
            // the life of the daemon and be inherited by every CLI it spawns.
            juancoded_core::reexec::discard(&spec);
            warn!(
                session = orphan,
                "the handoff named a session this store has no row for; its pty is closed"
            );
        }
    }

    pub fn subscribe(&self) -> broadcast::Receiver<SessionEvent> {
        self.inner.events.subscribe()
    }

    pub fn ids(&self) -> Vec<String> {
        self.lock_sessions().keys().cloned().collect()
    }

    /// Every session this daemon holds, oldest first.
    ///
    /// Read out of the live map rather than the store, so it is the same rows every
    /// other frame carries: hydration already put the store's whole history in there,
    /// and a reader that went back to SQLite would answer with a row whose status the
    /// map has since moved on from.
    pub fn sessions(&self) -> Vec<SessionMeta> {
        let mut rows: Vec<SessionMeta> = self
            .lock_sessions()
            .values()
            .map(|live| live.meta.lock().unwrap_or_else(|e| e.into_inner()).clone())
            .collect();
        rows.sort_by_key(|m| (m.created_at, m.id.clone()));
        rows
    }

    pub fn meta(&self, id: &str) -> Option<SessionMeta> {
        let live = self.get(id)?;
        let meta = live.meta.lock().unwrap_or_else(|e| e.into_inner()).clone();
        Some(meta)
    }

    pub fn is_running(&self, id: &str) -> bool {
        self.get(id)
            .is_some_and(|l| l.pty.lock().unwrap_or_else(|e| e.into_inner()).is_some())
    }

    pub fn program_status(
        &self,
        id: &str,
    ) -> Vec<juancoded_vt::program_status::ProgramStatusRecord> {
        self.get(id)
            .map(|live| {
                live.program_status
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .clone()
            })
            .unwrap_or_default()
    }

    fn publish_program_status(
        &self,
        id: &str,
        live: &LiveSession,
        records: Vec<juancoded_vt::program_status::ProgramStatusRecord>,
    ) {
        let mut current = live
            .program_status
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        if *current == records {
            return;
        }
        *current = records.clone();
        let _ = self.inner.events.send(SessionEvent::ProgramStatusChanged {
            session_id: id.into(),
            records,
        });
    }

    pub fn activity(&self, id: &str) -> Option<SessionActivity> {
        let live = self.get(id)?;
        let state = live
            .activity
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .state();
        Some(state)
    }

    pub fn activity_explanation(&self, id: &str) -> Option<ActivityExplanation> {
        let live = self.get(id)?;
        let detector = live.activity.lock().unwrap_or_else(|e| e.into_inner());
        let snapshot_at_ms = now_ms();
        let evidence = detector.evidence().clone();
        let activity = detector.state();
        drop(detector);
        let records = live
            .program_status
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone();
        Some(ActivityExplanation {
            session_id: id.into(),
            activity,
            age_ms: snapshot_at_ms
                .saturating_sub(evidence.observed_at_ms)
                .max(0),
            evidence,
            snapshot_at_ms,
            program_status: ProgramStatusMetadata { records },
        })
    }

    /// The session's rendered screen. A dead session's grid is rebuilt on demand from
    /// its persisted bytes at the grid they were written at, so this never returns a
    /// picture laid out at a width the CLI never used.
    pub fn snapshot(&self, id: &str) -> Option<Snapshot> {
        let live = self.get(id)?;
        self.ensure_replay_grid(id, &live);
        self.inner.terminal.snapshot(id)
    }

    /// The session's rendered screen plus `scrollback_rows` of the history above it
    /// and the window title the CLI set — the one-shot read behind
    /// `GET /api/sessions/:id/screen`.
    ///
    /// Same replay guarantee as [`Self::snapshot`]: a dead session's grid is rebuilt
    /// from its persisted bytes at the grid they were WRITTEN at, so the history rows
    /// are laid out at the width the CLI used rather than at whatever a reader guessed.
    pub fn peek(&self, id: &str, scrollback_rows: usize) -> Option<ScreenPeek> {
        let live = self.get(id)?;
        self.ensure_replay_grid(id, &live);
        self.inner.terminal.peek(id, scrollback_rows)
    }

    /// Sessions whose history mentions `query`, newest first — the answer to a
    /// client's `searchSessions`.
    ///
    /// Straight to the store rather than through the live map, unlike `sessions`
    /// above, because the thing being searched is history and the map holds none of
    /// it. A running session's newest bytes may be a flush behind (`persist` writes
    /// on a timer), which costs at most the last few seconds of the one session the
    /// person is already looking at.
    pub fn search(&self, query: &str, limit: usize) -> Vec<SearchHit> {
        match self.inner.store.search(query, limit) {
            Ok(hits) => hits,
            Err(e) => {
                warn!(error = %e, "could not search the session store");
                Vec::new()
            }
        }
    }

    pub fn scrollback(&self, id: &str) -> Option<String> {
        let live = self.get(id)?;
        let text = String::from_utf8_lossy(&self.ring(id, &live).bytes).to_string();
        self.evict_if_stopped(&live);
        Some(text)
    }

    /// The grid this session's authority currently holds.
    pub fn grid(&self, id: &str) -> Option<(u16, u16)> {
        let live = self.get(id)?;
        let grid = live.grid.lock().unwrap_or_else(|e| e.into_inner());
        Some((grid.cols, grid.rows))
    }

    pub fn grid_owner(&self, id: &str) -> Option<ClientId> {
        let live = self.get(id)?;
        let owner = live.grid.lock().unwrap_or_else(|e| e.into_inner()).owner();
        owner
    }

    // MARK: - lifecycle

    pub fn create(&self, req: CreateRequest) -> Result<SessionMeta, StateError> {
        self.create_as(uuid::Uuid::new_v4().to_string(), req)
    }

    /// [`Self::create`] under an id the caller picked, so it can tell this session's
    /// events apart before the create returns (a connection running it off-task).
    pub fn create_as(&self, id: String, req: CreateRequest) -> Result<SessionMeta, StateError> {
        // The dispatch claim comes first, before any check that could fail for its
        // own reasons: a dispatch delivered twice must start one session, and the
        // second delivery has to be told which outcome it is looking at.
        if let Some(dispatch_id) = &req.dispatch_id {
            let claimed = self
                .inner
                .store
                .claim_dispatch(dispatch_id, None)
                .map_err(|e| StateError::Store(e.to_string()))?;
            if !claimed {
                return Err(StateError::DispatchAlreadyProcessed(dispatch_id.clone()));
            }
        }
        if !std::path::Path::new(&req.cwd).is_dir() {
            return Err(StateError::NotADirectory(req.cwd.clone()));
        }

        // Resolved BEFORE the worktree below, so a preset the core cannot make sense
        // of costs an error frame and not an orphaned worktree.
        // Refused rather than dropped: a session that silently started without the
        // instruction set it was asked for looks exactly like one that has it.
        let preset = match req.preset.as_deref().filter(|p| !p.is_empty()) {
            Some(name) => Some(
                PresetStore::resolve(name, req.provider)
                    .map_err(|e| StateError::Preset(e.to_string()))?,
            ),
            None => None,
        };

        // Isolation, if it was asked for, before anything is inserted anywhere: a
        // refusal here costs nothing but the dispatch claim above, and the caller is
        // told why. The alternative the Swift core also rejects is spawning in the
        // shared checkout and reporting success, which is the same frame a real
        // isolated start sends (juancode-yiho).
        let selected_cwd = req
            .workspace_checkout
            .as_ref()
            .map(|s| s.directory(&req.cwd))
            .transpose()
            .map_err(|e| StateError::Worktree(e.0))?;
        if selected_cwd.as_deref().is_some_and(worktree::pool::is_slot)
            && !matches!(
                req.workspace_checkout,
                Some(worktree::WorkspaceCheckout::New { .. })
            )
        {
            return Err(StateError::Worktree(
                "Checkout is a managed pool slot; resume its owning session or choose another existing checkout".into(),
            ));
        }
        let isolate = match &req.workspace_checkout {
            Some(worktree::WorkspaceCheckout::New { .. }) => true,
            Some(_) => false,
            None => req.isolate_worktree,
        };
        let worktree = if isolate {
            // Named after the session unless the client named it, so a stray tree in
            // `<repo>-worktrees` can be traced back to the row that made it.
            let name = req
                .worktree_name
                .clone()
                .unwrap_or_else(|| id.chars().take(8).collect::<String>());
            let made = self.with_pool(|pool| match &req.workspace_checkout {
                Some(worktree::WorkspaceCheckout::New { branch, base }) => {
                    worktree::pool::create_selected_timed(
                        &req.cwd,
                        &name,
                        branch.as_deref(),
                        base.as_deref(),
                        pool,
                    )
                }
                _ => match &req.checkout_branch {
                    Some(branch) => worktree::pool::checkout_timed(&req.cwd, branch, pool),
                    None => worktree::pool::create_timed(&req.cwd, &name, pool),
                },
            })?;
            Some((made, name))
        } else {
            None
        };
        // The session's real cwd. Both cores put the worktree path in `cwd` AND in
        // `worktreePath`: `cwd` is where the agent is, `worktreePath` is the record
        // of what has to be removed when the session is deleted.
        let cwd = worktree
            .as_ref()
            .map(|(w, _)| w.path.clone())
            .unwrap_or_else(|| selected_cwd.unwrap_or_else(|| req.cwd.clone()));
        let spec = Providers::spec(req.provider);
        let opts = SpawnOptions {
            skip_permissions: req.skip_permissions,
            model: req.model.clone(),
            preset,
        };
        let (program, args) = self.program_for(req.provider, &cwd, &id, &opts, None)?;

        // The tree's name, not its directory: a pooled tree is `slot-NN`.
        let title = match &worktree {
            Some((_, name)) => name.clone(),
            None => std::path::Path::new(&cwd)
                .file_name()
                .map(|s| s.to_string_lossy().to_string())
                .unwrap_or_else(|| cwd.clone()),
        };
        let mut meta = SessionMeta::new(
            id.clone(),
            req.provider,
            cwd.clone(),
            title,
            now_ms(),
            req.skip_permissions,
        );
        meta.worktree_path = worktree.as_ref().map(|(w, _)| w.path.clone());
        // Claude pins its conversation id to ours, so the session is resumable at
        // once; the others have to be discovered from their own state later.
        if spec.pins_session_id() {
            meta.cli_session_id = Some(id.clone());
        }
        meta.dispatch_id = req.dispatch_id.clone();
        // The names, as the client sent them (an empty string already reads as none
        // above), so a handoff successor can be started the same way.
        meta.preset = req.preset.clone().filter(|p| !p.is_empty());
        meta.pinned_model = req.model.clone().filter(|m| !m.is_empty());

        let live = Arc::new(LiveSession {
            usage: Mutex::new(UsageFold::resuming(meta.usage.as_ref())),
            meta: Mutex::new(meta.clone()),
            pty: Mutex::new(None),
            scrollback: Mutex::new(Ring::new(self.inner.config.scrollback_cap)),
            grid: Mutex::new(GridState::new(req.cols, req.rows)),
            activity: Mutex::new(ActivityDetector::for_provider(meta.provider)),
            program_status: Mutex::new(Vec::new()),
            program_status_gate: Mutex::new(()),
            opts: Mutex::new(opts),
            signals: LiveSignals::default(),
            epoch: AtomicU64::new(0),
        });
        // The creating client owns the grid it spawned the session at.
        live.grid
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .request(req.owner);

        self.lock_sessions().insert(id.clone(), Arc::clone(&live));
        self.inner
            .store
            .upsert(&meta)
            .map_err(|e| StateError::Store(e.to_string()))?;

        // The grid exists before the first byte can arrive, so the output path never
        // gets to invent a geometry of its own.
        self.inner
            .terminal
            .open(&id, req.cols as usize, req.rows as usize);

        let plan = SpawnPlan {
            program,
            args,
            cwd: cwd.clone(),
            cols: req.cols,
            rows: req.rows,
        };
        match self.spawn_into(&id, &live, plan) {
            Ok(()) => {
                // `created` is a private reply to the spawning socket. Existing
                // desktop/sidecar connections also need the row, even if the
                // requester disconnects before the CLI produces any activity.
                let _ = self.inner.events.send(SessionEvent::Meta {
                    session_id: id.clone(),
                    meta: self.meta(&id).unwrap_or_else(|| meta.clone()),
                });
                self.start_id_discovery(&id, &live, req.provider, meta.created_at);
                // The claim the spawn was made under is public from the start, so a
                // second viewer never has to infer who is driving.
                self.broadcast_grid(&id, Some(req.owner), req.cols, req.rows);
                Ok(meta)
            }
            Err(e) => {
                self.lock_sessions().remove(&id);
                self.inner.terminal.close(&id);
                let _ = self.inner.store.delete(&id);
                Err(e)
            }
        }
    }

    /// Adopt a conversation started outside juancode. `Ok(None)` means we already own
    /// it, which is a no-op rather than a duplicate.
    pub fn adopt_external(&self, req: AdoptRequest) -> Result<Option<SessionMeta>, StateError> {
        let used = self
            .inner
            .store
            .used_cli_session_ids()
            .map_err(|e| StateError::Store(e.to_string()))?;
        if used.iter().any(|u| u == &req.cli_session_id) {
            return Ok(None);
        }
        // A conversation somebody deleted is not an un-owned conversation waiting to
        // be picked up. Its row is gone, so `used_cli_session_ids` no longer covers
        // it, and without this the next adopt — or the discovery pass that feeds one
        // — hands the deleted session straight back (juancode-lxe3).
        let forgotten = self
            .inner
            .store
            .forgotten_cli_session_ids()
            .map_err(|e| StateError::Store(e.to_string()))?;
        if forgotten.iter().any(|f| f == &req.cli_session_id) {
            debug!(
                conversation = %req.cli_session_id,
                "refusing to adopt a conversation a client forgot"
            );
            return Ok(None);
        }
        if !std::path::Path::new(&req.cwd).is_dir() {
            return Err(StateError::NotADirectory(req.cwd.clone()));
        }

        let id = uuid::Uuid::new_v4().to_string();
        let title = std::path::Path::new(&req.cwd)
            .file_name()
            .map(|s| s.to_string_lossy().to_string())
            .unwrap_or_else(|| req.cwd.clone());
        let mut meta = SessionMeta::new(
            id.clone(),
            req.provider,
            req.cwd.clone(),
            title,
            req.start_ms,
            false,
        );
        // The age that matters is the conversation's, not the adoption's.
        meta.created_at = req.start_ms;
        meta.cli_session_id = Some(req.cli_session_id.clone());

        self.resume_conversation(meta, req.owner, req.cols, req.rows)
            .map(Some)
    }

    /// Only an explicit open of a daemon-owned result can reclaim its deleted id.
    /// Keep the tombstone so discovery never adopts it automatically.
    pub fn reopen_result(
        &self,
        mut meta: SessionMeta,
        owner: ClientId,
        cols: u16,
        rows: u16,
    ) -> Result<Attached, StateError> {
        let cli_id = meta
            .cli_session_id
            .as_deref()
            .filter(|id| !id.is_empty())
            .ok_or_else(|| StateError::Unresumable(UNRESUMABLE_REASON.into()))?;
        if self
            .inner
            .store
            .used_cli_session_ids()
            .map_err(|e| StateError::Store(e.to_string()))?
            .iter()
            .any(|used| used == cli_id)
        {
            return Err(StateError::StillRunning);
        }
        // A deleted worktree's slot may now belong to a different branch.
        if meta.worktree_path.is_some() || meta.parked_branch.is_some() {
            return Err(StateError::Unresumable(
                "The original worktree was released".into(),
            ));
        }
        if !std::path::Path::new(&meta.cwd).is_dir() {
            return Err(StateError::NotADirectory(meta.cwd));
        }
        meta.status = SessionStatus::Running;
        meta.exit_code = None;
        meta.archived = false;
        meta.dormant = false;
        meta.updated_at = now_ms();
        let restored = self.resume_conversation(meta, owner, cols, rows)?;
        self.attach(&restored.id, owner, cols, rows)
    }

    fn resume_conversation(
        &self,
        meta: SessionMeta,
        owner: ClientId,
        cols: u16,
        rows: u16,
    ) -> Result<SessionMeta, StateError> {
        let id = meta.id.clone();
        let opts = SpawnOptions {
            skip_permissions: meta.skip_permissions,
            model: wake_model(&meta),
            preset: None,
        };
        let (program, args) = self.program_for(
            meta.provider,
            &meta.cwd,
            &id,
            &opts,
            meta.cli_session_id.as_deref(),
        )?;
        let live = Arc::new(LiveSession {
            usage: Mutex::new(UsageFold::resuming(meta.usage.as_ref())),
            meta: Mutex::new(meta.clone()),
            pty: Mutex::new(None),
            scrollback: Mutex::new(Ring::new(self.inner.config.scrollback_cap)),
            grid: Mutex::new(GridState::new(cols, rows)),
            activity: Mutex::new(ActivityDetector::for_provider(meta.provider)),
            program_status: Mutex::new(Vec::new()),
            program_status_gate: Mutex::new(()),
            opts: Mutex::new(opts),
            signals: LiveSignals::default(),
            epoch: AtomicU64::new(0),
        });
        live.grid
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .request(owner);
        {
            let mut sessions = self.lock_sessions();
            if sessions.contains_key(&id) {
                return Err(StateError::StillRunning);
            }
            self.inner
                .store
                .upsert(&meta)
                .map_err(|e| StateError::Store(e.to_string()))?;
            sessions.insert(id.clone(), Arc::clone(&live));
        }
        self.inner.terminal.open(&id, cols as usize, rows as usize);

        let plan = SpawnPlan {
            program,
            args,
            cwd: meta.cwd.clone(),
            cols,
            rows,
        };
        match self.spawn_into(&id, &live, plan) {
            Ok(()) => {
                self.broadcast_grid(&id, Some(owner), cols, rows);
                Ok(meta)
            }
            Err(e) => {
                self.lock_sessions().remove(&id);
                self.inner.terminal.close(&id);
                let _ = self.inner.store.delete(&id);
                Err(e)
            }
        }
    }

    /// Attach a client. A live session hands back its scrollback; a dead one hands
    /// back its scrollback *and* re-states the exit, so a client is never left
    /// waiting for an event that already happened. Passing `cols == 0` or `rows == 0`
    /// attaches without resizing the pty or claiming grid ownership.
    pub fn attach(
        &self,
        id: &str,
        owner: ClientId,
        cols: u16,
        rows: u16,
    ) -> Result<Attached, StateError> {
        let live = self.get(id).ok_or(StateError::NotFound)?;
        let grid_changed = if cols > 0 && rows > 0 {
            let before = {
                let grid = live.grid.lock().unwrap_or_else(|e| e.into_inner());
                (grid.cols, grid.rows)
            };
            // Arbitrated: a bare attach from a secondary viewer must not move the grid.
            self.resize(id, owner, cols, rows);
            let after = {
                let grid = live.grid.lock().unwrap_or_else(|e| e.into_inner());
                (grid.cols, grid.rows)
            };
            after != before
        } else {
            false
        };
        // A running session's attach seed comes from the live VT, not the store, so
        // skip the synchronous SQLite upsert when the grid did not change.
        let running = live.pty.lock().unwrap_or_else(|e| e.into_inner()).is_some();
        if !running || grid_changed {
            self.flush_scrollback(id, &live, true);
        }
        let meta = live.meta.lock().unwrap_or_else(|e| e.into_inner()).clone();
        self.ensure_replay_grid(id, &live);
        let scrollback = self.inner.terminal.seed(id).unwrap_or_default();
        self.evict_if_stopped(&live);
        let replay_exit = if meta.status == SessionStatus::Exited {
            Some(meta.exit_code)
        } else {
            None
        };
        Ok(Attached {
            meta,
            scrollback,
            replay_exit,
        })
    }

    /// Revive a dead session in place. `Ok(None)` means it was already live.
    pub fn reactivate(
        &self,
        id: &str,
        owner: ClientId,
        cols: u16,
        rows: u16,
    ) -> Result<Option<Attached>, StateError> {
        let live = self.get(id).ok_or(StateError::NotFound)?;
        if live.pty.lock().unwrap_or_else(|e| e.into_inner()).is_some() {
            return Ok(None);
        }
        let (provider, cwd, created_at, mut cli_session_id, parked_branch) = {
            let meta = live.meta.lock().unwrap_or_else(|e| e.into_inner());
            (
                meta.provider,
                meta.cwd.clone(),
                meta.created_at,
                meta.cli_session_id.clone(),
                meta.parked_branch.clone(),
            )
        };
        // On-demand recovery when a client reactivates a session before background
        // hydration/discovery has landed its id (e.g. right after a daemon restart).
        if cli_session_id.is_none() {
            let source = Providers::spec(provider).id_source;
            if source != IdSource::Pinned {
                if let Some(scan) = &self.inner.config.discover_id {
                    let excluded = self.excluded_cli_session_ids();
                    if let Some(found) = scan(source, &cwd, created_at, &excluded) {
                        if self.adopt_discovered_id(id, &live, found.clone()) {
                            cli_session_id = Some(found);
                        }
                    }
                }
            }
        }
        let Some(cli_session_id) = cli_session_id else {
            return Err(StateError::Unresumable(UNRESUMABLE_REASON.to_string()));
        };
        let cwd = self.unpark(id, &live, cwd, parked_branch)?;
        self.respawn(
            id,
            &live,
            Revival {
                provider,
                cwd,
                resume: Some(cli_session_id),
                start_id: id.to_string(),
                cols,
                rows,
            },
        )?;
        self.attach(id, owner, cols, rows).map(Some)
    }

    /// The cwd a dead session respawns in. A full pool took its slot while it slept:
    /// its branch goes into a fresh one, and the CLI resumes there (claude finds a
    /// conversation by id from any cwd).
    fn unpark(
        &self,
        id: &str,
        live: &Arc<LiveSession>,
        cwd: String,
        parked_branch: Option<String>,
    ) -> Result<String, StateError> {
        let Some(branch) = parked_branch else {
            return Ok(cwd);
        };
        let made = self.with_pool(|pool| worktree::pool::checkout_timed(&cwd, &branch, pool))?;
        self.edit_meta(id, live, |meta| {
            meta.cwd = made.path.clone();
            meta.worktree_path = Some(made.path.clone());
            meta.parked_branch = None;
            true
        });
        Ok(made.path)
    }

    /// Restart an exited session as a brand-new CLI conversation in place: same
    /// juancode id, same row, same pane, a different conversation behind it.
    ///
    /// The difference from `reactivate` is the whole point of it being its own call.
    /// A revive hands the CLI `--resume <id>` and needs one to exist; this starts the
    /// CLI, so it needs nothing, and it serves exactly the session `reactivate`
    /// refuses as unresumable — a codex or opencode session that ended before it ever
    /// wrote an id down. There is no `Unresumable` leg here for that reason.
    ///
    /// A pinned-id provider is given a FRESH pin rather than the juancode id it was
    /// created with: claude refuses `--session-id` for a conversation it has already
    /// written, so reusing it would turn every second restart into a spawn failure.
    /// The juancode id does not move, which is what keeps the client's pane bound.
    ///
    /// The prior scrollback goes with the conversation, in memory and in the store.
    pub fn restart_fresh(
        &self,
        id: &str,
        owner: ClientId,
        cols: u16,
        rows: u16,
    ) -> Result<Attached, StateError> {
        let live = self.get(id).ok_or(StateError::NotFound)?;
        if live.pty.lock().unwrap_or_else(|e| e.into_inner()).is_some() {
            return Err(StateError::StillRunning);
        }
        let (provider, cwd, parked_branch) = {
            let meta = live.meta.lock().unwrap_or_else(|e| e.into_inner());
            (meta.provider, meta.cwd.clone(), meta.parked_branch.clone())
        };
        let cwd = self.unpark(id, &live, cwd, parked_branch)?;
        let pins = Providers::spec(provider).pins_session_id();
        let fresh_pin = uuid::Uuid::new_v4().to_string();
        // Written before the spawn, not after it: `respawn` runs id discovery for a
        // provider that has none, and discovery is a no-op for a row that still
        // carries the id of the conversation being thrown away.
        self.edit_meta(id, &live, |meta| {
            meta.cli_session_id = pins.then(|| fresh_pin.clone());
            true
        });
        // The byte history goes with the conversation: carrying it would leave the
        // pane replaying a transcript the CLI on the other end has never heard of.
        live.scrollback
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .reset();
        self.respawn(
            id,
            &live,
            Revival {
                provider,
                cwd,
                resume: None,
                start_id: if pins { fresh_pin } else { id.to_string() },
                cols,
                rows,
            },
        )?;
        let attached = self.attach(id, owner, cols, rows)?;
        // Persist the cleared scrollback row immediately even when the grid did not change.
        self.flush_scrollback(id, &live, true);
        Ok(attached)
    }

    /// Flip a live session's permission mode by restarting the CLI in place: same
    /// session id, same scrollback, new argv. The client stays attached to the id it
    /// already knows.
    pub fn set_skip_permissions(
        &self,
        id: &str,
        skip: bool,
        owner: ClientId,
        cols: u16,
        rows: u16,
    ) -> Result<Attached, StateError> {
        let live = self.get(id).ok_or(StateError::NotRunning)?;
        if live.pty.lock().unwrap_or_else(|e| e.into_inner()).is_none() {
            return Err(StateError::NotRunning);
        }
        let (provider, cwd, cli_session_id) = {
            let meta = live.meta.lock().unwrap_or_else(|e| e.into_inner());
            (meta.provider, meta.cwd.clone(), meta.cli_session_id.clone())
        };
        {
            let mut opts = live.opts.lock().unwrap_or_else(|e| e.into_inner());
            opts.skip_permissions = skip;
        }
        self.edit_meta(id, &live, |meta| {
            if meta.skip_permissions == skip {
                return false;
            }
            meta.skip_permissions = skip;
            true
        });
        // `respawn` retires the old pty, and retiring is what stops its exit from
        // being reported as the session's.
        self.respawn(
            id,
            &live,
            Revival {
                provider,
                cwd,
                resume: cli_session_id,
                start_id: id.to_string(),
                cols,
                rows,
            },
        )?;
        self.attach(id, owner, cols, rows)
    }

    pub fn input(&self, id: &str, data: &[u8]) -> Result<(), StateError> {
        use juancoded_cordis::events::{InputDecision, InputRequest, SessionInput};
        let Some(live) = self.get(id) else {
            return Err(StateError::NotFound);
        };
        // Input goes through the around chain, so policy (a live-pty guard today, a
        // steering queue's claim boundary later) can refuse it without the registry
        // knowing that any policy exists.
        let _status_guard = live
            .program_status_gate
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let mut request = InputRequest::new(id, data.to_vec());
        let decision = self.inner.bus.waterfall::<SessionInput>(&mut request, |_| {
            InputDecision::Refused("no writer is mounted for `session.input`".into())
        });
        match decision {
            InputDecision::Delivered(_) => {
                if !data.is_empty() {
                    self.inner.terminal.program_status_input(id);
                    self.publish_program_status(id, &live, self.inner.terminal.program_status(id));
                }
                // A keystroke that reached the pty. Not liveness — see `LiveSignals` —
                // but the one thing that protects a prompt typed and not yet sent.
                live.signals
                    .last_input_ms
                    .store(now_ms(), Ordering::Relaxed);
                Ok(())
            }
            InputDecision::Refused(why) => Err(StateError::Spawn(why)),
        }
    }

    /// `input` for bytes a person typed (a client's `input` or `key` frame), which
    /// also keeps track of whether they left an unsubmitted draft in the composer.
    pub fn human_input(&self, id: &str, data: &[u8]) -> Result<(), StateError> {
        self.input(id, data)?;
        if let Some(live) = self.get(id) {
            let mut state = live.signals.draft.lock().unwrap_or_else(|e| e.into_inner());
            advance_draft(&mut state, data, now_ms());
        }
        Ok(())
    }

    /// When the human last typed into a draft they have not submitted, if they hold one.
    pub fn human_draft(&self, id: &str) -> Option<i64> {
        let ms = self
            .get(id)?
            .signals
            .draft
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .draft_ms;
        (ms != 0).then_some(ms)
    }

    /// When the human most recently submitted a draft with Enter, while waiting for
    /// the CLI to enter Busy; cleared as soon as the session goes Busy.
    pub fn human_submit(&self, id: &str) -> Option<i64> {
        let ms = self
            .get(id)?
            .signals
            .draft
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .submit_ms;
        (ms != 0).then_some(ms)
    }

    /// Whether the CLI's own transcript shows it took `text` as a prompt at or after
    /// `since_ms`. Contained rather than equal: claude wraps a paste in its own tag.
    pub fn prompt_taken(&self, id: &str, text: &str, since_ms: i64) -> bool {
        // Whitespace is reflowed by the CLIs, and a long prompt is clamped on the way in.
        let squash = |s: &str| s.split_whitespace().collect::<Vec<_>>().join(" ");
        let wanted: String = squash(text).chars().take(2_000).collect();
        !wanted.is_empty()
            && self.get(id).is_some_and(|live| {
                live.signals
                    .prompts
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .iter()
                    .any(|(at, prompt)| *at >= since_ms && squash(prompt).contains(&wanted))
            })
    }

    /// The one resize path. Arbitrates, writes the pty and the grid together, and
    /// reports which of the three outcomes happened.
    pub fn resize(&self, id: &str, owner: ClientId, cols: u16, rows: u16) -> ResizeOutcome {
        self.resize_as(id, owner, cols, rows, false)
    }

    /// `resize` for the client the user is driving now: it takes the grid from
    /// whoever holds it, under the same lock as the resize, so nobody slips in between.
    pub fn take_grid(&self, id: &str, owner: ClientId, cols: u16, rows: u16) -> ResizeOutcome {
        self.resize_as(id, owner, cols, rows, true)
    }

    fn resize_as(
        &self,
        id: &str,
        owner: ClientId,
        cols: u16,
        rows: u16,
        take: bool,
    ) -> ResizeOutcome {
        let Some(live) = self.get(id) else {
            // Nothing to resize, and not denied: the client should re-assert once the
            // session exists rather than give up on it.
            return ResizeOutcome::NOTHING;
        };
        let pty = live.pty.lock().unwrap_or_else(|e| e.into_inner()).clone();
        let mut grid = live.grid.lock().unwrap_or_else(|e| e.into_inner());
        if take {
            grid.take(owner);
        }
        let holder = grid.owner();
        if !grid.request(owner) {
            return ResizeOutcome::denied(holder);
        }
        let applied = match &pty {
            Some(handle) => handle.resize(cols, rows).unwrap_or(false),
            None => false,
        };
        let changed = (grid.cols, grid.rows) != (cols, rows);
        grid.set(cols, rows, pty.is_some());
        let (held_cols, held_rows) = (grid.cols, grid.rows);
        drop(grid);

        if pty.is_some() {
            // The grid follows the pty in the same call, from the same numbers. This
            // is what makes "the client cannot disagree about cols/rows" structural
            // rather than a thing we remember to do.
            self.inner.terminal.resize(id, cols as usize, rows as usize);
        } else if changed {
            // A dead session's grid is a replay surface: re-lay the persisted bytes
            // out at the new width instead of reflowing a picture that was never
            // drawn at it.
            self.rebuild_replay_grid(id, &live, cols, rows);
        }
        // A granted request is the arbitrated state changing, even when the geometry
        // is what it already was: the client that now holds the grid is news to
        // everyone else. A zero dimension was ignored, so report what the grid holds.
        self.broadcast_grid(id, Some(owner), held_cols, held_rows);
        ResizeOutcome::granted(owner, applied)
    }

    /// Re-assert the owner's grid once the TUI is up. A CLI that installs its SIGWINCH
    /// handler late can miss a resize that landed during boot, and one genuine
    /// re-assert on a settled screen is enough to make it re-read the size.
    pub fn reapply_grid(&self, id: &str) -> bool {
        let Some(live) = self.get(id) else {
            return false;
        };
        let (cols, rows, needed) = {
            let grid = live.grid.lock().unwrap_or_else(|e| e.into_inner());
            (grid.cols, grid.rows, grid.needs_reapply())
        };
        if !needed {
            return false;
        }
        let pty = live.pty.lock().unwrap_or_else(|e| e.into_inner()).clone();
        let Some(handle) = pty else { return false };
        let applied = handle.resize(cols, rows).unwrap_or(false);
        self.inner.terminal.resize(id, cols as usize, rows as usize);
        live.grid
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .settled();
        applied
    }

    /// Drop `owner`'s claim on one session's grid, and tell everyone it is free.
    pub fn release_grid(&self, id: &str, owner: ClientId) {
        let Some(live) = self.get(id) else { return };
        let released = {
            let mut grid = live.grid.lock().unwrap_or_else(|e| e.into_inner());
            grid.release(owner).then(|| (grid.cols, grid.rows))
        };
        if let Some((cols, rows)) = released {
            self.broadcast_grid(id, None, cols, rows);
        }
    }

    /// A connection went away: drop its grid claims so the next client can take over.
    pub fn release_client(&self, owner: ClientId) {
        let released: Vec<(String, u16, u16)> = self
            .lock_sessions()
            .iter()
            .filter_map(|(id, live)| {
                let mut grid = live.grid.lock().unwrap_or_else(|e| e.into_inner());
                grid.release(owner)
                    .then(|| (id.clone(), grid.cols, grid.rows))
            })
            .collect();
        // Announced outside the sessions lock: a broadcast wakes whoever is reading
        // it, and holding the registry's map across that is how an inversion starts.
        for (id, cols, rows) in released {
            self.broadcast_grid(&id, None, cols, rows);
        }
    }

    /// Announce who drives a session's grid now. A resize outcome only ever reaches
    /// the client that asked, so without this fan-out a second viewer cannot tell
    /// that someone else is driving, nor that the grid was let go.
    fn broadcast_grid(&self, id: &str, owner: Option<ClientId>, cols: u16, rows: u16) {
        let _ = self.inner.events.send(SessionEvent::GridChange {
            session_id: id.to_string(),
            owner,
            cols,
            rows,
        });
    }

    /// The one edge a meta edit crosses. `edit` moves the row under its own lock and
    /// answers whether anything actually moved; a move is persisted and broadcast, so
    /// no call site can change a session's row without a client hearing about it.
    /// This is the Swift core's `persistMeta` and its `onMetaChange` listener in one
    /// place, and the reason a new meta field needs no new emit.
    ///
    /// Snapshot replies do not edit metadata. A successful create separately
    /// broadcasts its initial row so clients other than the requester discover it.
    fn edit_meta(
        &self,
        id: &str,
        live: &Arc<LiveSession>,
        edit: impl FnOnce(&mut SessionMeta) -> bool,
    ) -> bool {
        let meta = {
            let mut meta = live.meta.lock().unwrap_or_else(|e| e.into_inner());
            if !edit(&mut meta) {
                return false;
            }
            meta.updated_at = now_ms();
            meta.clone()
        };
        match self.inner.store.update(&meta) {
            // Deleted under a handle someone still held: no row, so nothing to tell.
            Ok(false) => return false,
            Ok(true) => {}
            Err(e) => warn!(session = id, error = %e, "could not persist a meta edit"),
        }
        let _ = self.inner.events.send(SessionEvent::Meta {
            session_id: id.to_string(),
            meta,
        });
        true
    }

    // MARK: - steering queue

    /// A session's pending steering messages, in delivery order.
    ///
    /// Insertion order *is* delivery order, and the whole list is the unit: a
    /// consumer replaces what it holds rather than patching it, so a dropped
    /// notification costs a repaint and not a phantom row.
    pub fn queue(&self, id: &str) -> Vec<QueuedMessage> {
        match self.inner.store.queue(id) {
            Ok(items) => items,
            Err(e) => {
                warn!(session = id, error = %e, "could not read the steering queue");
                Vec::new()
            }
        }
    }

    /// Queue one message for delivery on the session's next idle.
    ///
    /// Whitespace is not a message: an all-blank text is dropped and nothing is
    /// broadcast for it, so a stray newline from a phone keyboard cannot become a
    /// pending row nobody can explain. The stored text is the trimmed text, which is
    /// what would be typed in.
    ///
    /// Nothing here delivers. The messages sit in the queue until the paste-then-
    /// verified-Enter engine exists, and until it does this core does not advertise
    /// the `queue` capability.
    pub fn queue_message(&self, id: &str, text: &str) -> Result<Option<QueuedMessage>, StateError> {
        let text = text.trim();
        if text.is_empty() {
            return Ok(None);
        }
        // A queue row hangs off its session, so a message for a session we never
        // heard of is refused here rather than as a foreign-key failure two layers
        // down.
        if self.get(id).is_none() {
            return Err(StateError::NotFound);
        }
        let item = QueuedMessage {
            id: uuid::Uuid::new_v4().to_string(),
            session_id: id.to_string(),
            text: text.to_string(),
            created_at: now_ms(),
        };
        self.inner
            .store
            .enqueue(&item)
            .map_err(|e| StateError::Store(e.to_string()))?;
        self.broadcast_queue(id);
        Ok(Some(item))
    }

    /// Cancel a still-pending message. `false` when it was not in that session's
    /// queue: already cancelled, or a message id that was never ours. Nothing is
    /// broadcast for a change that did not happen.
    pub fn dequeue_message(&self, id: &str, message_id: &str) -> Result<bool, StateError> {
        let removed = self
            .inner
            .store
            .dequeue(id, message_id)
            .map_err(|e| StateError::Store(e.to_string()))?;
        if removed {
            self.broadcast_queue(id);
        }
        Ok(removed)
    }

    fn broadcast_queue(&self, id: &str) {
        let _ = self.inner.events.send(SessionEvent::QueueChanged {
            session_id: id.to_string(),
        });
    }

    pub fn kill(&self, id: &str) -> Result<(), StateError> {
        let live = self.get(id).ok_or(StateError::NotFound)?;
        if live.pty.lock().unwrap_or_else(|e| e.into_inner()).is_none() {
            return Err(StateError::NotRunning);
        }
        self.inner
            .pty
            .stop(id)
            .map_err(|e| StateError::Spawn(e.to_string()))
    }

    /// Forget a session for good: kill its pty, drop its row and its scrollback, keep
    /// its conversation from being adopted back, and reap the worktree it owned.
    ///
    /// The counterpart of `create`, and the one place a worktree is removed. A tree
    /// outlives its session on purpose — the work in it usually outlives the agent —
    /// so nothing on a timer may reap one, and an exit must not either. Deleting the
    /// session is the only statement that means "nobody is coming back for this"
    /// (juancode-oe30), which is also why it is here rather than in the reaper.
    ///
    /// Ordering is load-bearing. The pty dies first, because `git worktree remove`
    /// on a tree an agent is still writing to would race it. The row goes next, so a
    /// daemon killed between the two comes back with no session pointing at a tree
    /// that is half gone. The reap is last and its failure is reported rather than
    /// thrown: a tree that could not be removed is a directory to clean up by hand,
    /// not a reason to keep a session the client has already dropped.
    pub fn delete(&self, id: &str) -> Result<Deleted, StateError> {
        self.forget(id, true)
    }

    /// [`Self::delete`]; `release_tree: false` leaves the worktree exactly where it
    /// is, for a slot that is being handed straight to a new session.
    fn forget(&self, id: &str, release_tree: bool) -> Result<Deleted, StateError> {
        // The store, not the map, is the authority on existence: a row hydration
        // could not build is still a row a client is entitled to delete.
        let meta = match self.meta(id) {
            Some(meta) => Some(meta),
            None => self
                .inner
                .store
                .get(id)
                .map_err(|e| StateError::Store(e.to_string()))?,
        };
        let Some(meta) = meta else {
            return Err(StateError::NotFound);
        };

        // Best effort: a session whose pty is already dead is the normal case.
        if let Some(live) = self.get(id) {
            let running = live.pty.lock().unwrap_or_else(|e| e.into_inner()).is_some();
            if running {
                if let Err(e) = self.inner.pty.stop(id) {
                    warn!(session = id, error = %e, "could not stop the pty before deleting");
                }
            }
        }
        self.lock_sessions().remove(id);
        self.inner.terminal.close(id);
        self.inner
            .store
            .delete(id)
            .map_err(|e| StateError::Store(e.to_string()))?;
        if let Some(conversation) = &meta.cli_session_id {
            if let Err(e) = self.inner.store.forget_cli_session(conversation, id) {
                warn!(session = id, error = %e, "could not tombstone the conversation");
            }
        }

        // Another row still naming the tree may be an agent working in it: releasing
        // would detach its branch, or force-remove its uncommitted files.
        let shared = meta.worktree_path.as_ref().is_some_and(|path| {
            self.slot_owners()
                .map_or(true, |owners| owners.contains_key(path))
        });
        let release_tree = release_tree && !shared;
        let worktree_removed = meta.worktree_path.as_ref().filter(|_| release_tree).map(
            |path| match worktree::pool::release(path, self.max_idle_worktrees()) {
                Ok(released) => {
                    info!(session = id, tree = %path, ?released, "released the worktree");
                    true
                }
                Err(e) => {
                    warn!(session = id, tree = %path, error = %e.0, "could not reap the worktree");
                    false
                }
            },
        );
        let deleted = Deleted {
            session_id: id.to_string(),
            worktree_path: meta.worktree_path.clone(),
            worktree_removed,
        };
        let _ = self.inner.events.send(SessionEvent::Deleted {
            session_id: deleted.session_id.clone(),
            worktree_path: deleted.worktree_path.clone(),
            worktree_removed,
        });
        debug!(
            session = id,
            worktree = ?deleted.worktree_path,
            reaped = ?worktree_removed,
            "forgot a session"
        );
        Ok(deleted)
    }

    // MARK: - dormancy

    /// Everything the idle reaper reads about one session, gathered under this
    /// session's own locks in a single call.
    ///
    /// One call rather than a getter per signal, because the reaper asks the same
    /// question twice — once to decide and once immediately before the kill — and two
    /// assemblies that could drift apart is exactly the bug the second ask exists to
    /// catch. See `crate::reaper`.
    pub fn reap_probe(&self, id: &str) -> Option<ReapProbe> {
        let live = self.get(id)?;
        let child_pid = live
            .pty
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .as_ref()
            .and_then(|pty| pty.pid());
        let running = {
            let slot = live.pty.lock().unwrap_or_else(|e| e.into_inner());
            slot.is_some()
        };
        let (activity, open_tool_call) = {
            let det = live.activity.lock().unwrap_or_else(|e| e.into_inner());
            (det.state(), det.has_open_tool_call())
        };
        let meta = live.meta.lock().unwrap_or_else(|e| e.into_inner()).clone();
        Some(ReapProbe {
            id: meta.id,
            cwd: meta.cwd,
            cli_session_id: meta.cli_session_id,
            running,
            child_pid,
            activity,
            open_tool_call,
            last_input_ms: live.signals.last_input_ms.load(Ordering::Relaxed),
            last_output_ms: live.signals.last_output_ms.load(Ordering::Relaxed),
            output_bytes: live.signals.output_bytes.load(Ordering::Relaxed),
            last_busy_ms: live.signals.last_busy_ms.load(Ordering::Relaxed),
            updated_at: meta.updated_at,
        })
    }

    /// Flag a session dormant and tell everyone. `false` when it already was.
    ///
    /// The reaper calls this *before* `kill`, so the exited row the pty's death
    /// finalises already carries `dormant = true` and a client can tell "slept, wake me
    /// on demand" from a crash. The flag is cleared by the respawn behind `reactivate`.
    pub fn mark_dormant(&self, id: &str) -> bool {
        let Some(live) = self.get(id) else {
            return false;
        };
        self.edit_meta(id, &live, |meta| {
            if meta.dormant {
                return false;
            }
            meta.dormant = true;
            true
        })
    }

    /// Record how a seeded create's initial prompt fared, persist it and broadcast the
    /// row. `false` for a session this core does not hold.
    pub fn set_prompt_delivery(&self, id: &str, delivery: PromptDelivery) -> bool {
        let Some(live) = self.get(id) else {
            return false;
        };
        self.edit_meta(id, &live, |meta| {
            meta.prompt_delivery = Some(delivery);
            true
        })
    }

    /// Record the session that dispatched this one, so a result its subscriber can no
    /// longer receive can be walked up to the nearest running ancestor (juancode-25kc).
    /// Only a session this registry holds is recorded: an unknown id is no parent.
    pub fn set_parent_session(&self, id: &str, parent: &str) -> bool {
        if id == parent || self.get(parent).is_none() {
            return false;
        }
        let Some(live) = self.get(id) else {
            return false;
        };
        self.edit_meta(id, &live, |meta| {
            if meta.parent_session_id.as_deref() == Some(parent) {
                return false;
            }
            meta.parent_session_id = Some(parent.to_string());
            true
        })
    }

    /// Make `id` the successor of `predecessor` (a context-rollover handoff): it
    /// takes the predecessor's dispatcher, and the worktree when it runs in it. The
    /// tree moves rather than being shared, so deleting the predecessor no longer
    /// releases (pools, or force-removes) the checkout its successor is working in,
    /// and the pool counts the slot as taken.
    pub fn take_over(&self, id: &str, predecessor: &str) -> bool {
        if id == predecessor {
            return false;
        }
        let (Some(live), Some(old)) = (self.get(id), self.get(predecessor)) else {
            return false;
        };
        let prev = old.meta.lock().unwrap_or_else(|e| e.into_inner()).clone();
        let tree = prev.worktree_path.clone();
        let moved = self.edit_meta(id, &live, |meta| {
            // The lineage itself (juancode-hd99.9), set once: a retry never re-points it.
            let mut changed = false;
            if meta.successor_of.is_none() {
                meta.successor_of = Some(predecessor.to_string());
                changed = true;
            }
            if let Some(parent) = prev.parent_session_id.as_deref().filter(|p| *p != meta.id) {
                if meta.parent_session_id.is_none() {
                    meta.parent_session_id = Some(parent.to_string());
                    changed = true;
                }
            }
            if let Some(tree) = &tree {
                if meta.worktree_path.is_none() && &meta.cwd == tree {
                    meta.worktree_path = Some(tree.clone());
                    changed = true;
                }
            }
            changed
        });
        let owns = tree.is_some() && self.meta(id).and_then(|m| m.worktree_path) == tree;
        if owns {
            // Successor first, then the predecessor: a crash between the two leaves
            // the tree owned twice (kept), never by nobody (poolable).
            self.edit_meta(predecessor, &old, |meta| {
                meta.worktree_path.take().is_some()
            });
        }
        moved
    }

    /// Write the parts of a session's row that belong to the person using it: its
    /// name and whether it is archived. Both optional, and an absent field is left
    /// alone — this is a patch, not a replacement, so a client that only has a rename
    /// sheet does not have to send back an archive flag it never asked about.
    ///
    /// A title also PINS itself (`title_is_manual`), which is the whole point of the
    /// call: without it the next OSC 0/2 escape the CLI paints walks straight over the
    /// name (see [`Self::adopt_osc_title`]). The pin is one-way on purpose. Nothing
    /// clears it, because everything that would — a resumed CLI's window title, a
    /// title derived from the transcript — is exactly what it exists to refuse; a
    /// person who wants the derived name back renames the session to it.
    ///
    /// A blank title is not a rename and is ignored, the same answer
    /// [`Self::adopt_osc_title`] gives an empty escape: an unnamed row in a sidebar is
    /// not something anybody asked for. `NotFound` is the only error — archiving and
    /// renaming are facts about a row, not about a pty, so an exited session answers
    /// them exactly as a live one does.
    pub fn set_meta(
        &self,
        id: &str,
        title: Option<&str>,
        archived: Option<bool>,
    ) -> Result<(), StateError> {
        let Some(live) = self.get(id) else {
            return Err(StateError::NotFound);
        };
        let title = title.map(str::trim).filter(|t| !t.is_empty());
        self.edit_meta(id, &live, |meta| {
            let mut changed = false;
            if let Some(title) = title {
                // The pin lands even when the name did not move: renaming a session to
                // the name the CLI happened to give it is still a person saying "this
                // one, keep it", and a pass that only pinned on a diff would leave that
                // rename open to the next repaint.
                changed |= !meta.title_is_manual;
                meta.title_is_manual = true;
                if meta.title != title {
                    meta.title = title.to_string();
                    changed = true;
                }
            }
            if let Some(archived) = archived {
                if meta.archived != archived {
                    meta.archived = archived;
                    changed = true;
                }
            }
            changed
        });
        Ok(())
    }

    // MARK: - internals

    fn get(&self, id: &str) -> Option<Arc<LiveSession>> {
        self.lock_sessions().get(id).cloned()
    }

    fn lock_sessions(&self) -> std::sync::MutexGuard<'_, HashMap<String, Arc<LiveSession>>> {
        self.inner
            .sessions
            .lock()
            .unwrap_or_else(|e| e.into_inner())
    }

    fn program_for(
        &self,
        provider: ProviderId,
        cwd: &str,
        id: &str,
        opts: &SpawnOptions,
        resume: Option<&str>,
    ) -> Result<(String, Vec<String>), StateError> {
        // Every start and wake comes through here, whichever client asked (juancode-y7is).
        if !has_send_check(provider) && in_assistant_folder(cwd) {
            return Err(StateError::Spawn(format!(
                "{} has no check that asks you before it sends, so it can't run in the \
                 Assistant folder. Use Claude Code, Codex or OpenCode.",
                Providers::spec(provider).label
            )));
        }
        let spec = Providers::spec(provider);
        let args = match resume {
            Some(cli_id) => (spec.resume_args)(cli_id, opts),
            None => (spec.start_args)(id, opts),
        };
        if let Some((program, override_args)) = &self.inner.config.program_override {
            return Ok((program.clone(), override_args.clone()));
        }
        let program = resolve_provider_bin(provider.as_str()).ok_or_else(|| {
            StateError::Spawn(format!(
                "Failed to start {}: not on PATH",
                provider.as_str()
            ))
        })?;
        Ok((program, args))
    }

    /// Learn a CLI's own conversation id once it writes one down.
    ///
    /// Claude took our id at spawn, so there is nothing to look for. Codex, opencode
    /// and kimi can write their state only when the first turn starts, so those
    /// sessions start unresumable and become resumable later, which is why this is a
    /// task and not a step.
    ///
    /// A client hears about the id as it lands, over the meta edge, rather than only
    /// on its next `attach`: for these providers a session's resumability is a
    /// fact that appears after the row a client already has.
    fn start_id_discovery(
        &self,
        id: &str,
        live: &Arc<LiveSession>,
        provider: ProviderId,
        since_ms: i64,
    ) {
        let source = Providers::spec(provider).id_source;
        if source == IdSource::Pinned {
            return;
        }
        let Some(scan) = self.inner.config.discover_id.clone() else {
            return;
        };
        let (timeout, interval) = (self.inner.config.discovery_window)(source);
        let cwd = live
            .meta
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .effective_cwd()
            .to_string();
        let epoch = live.epoch.load(Ordering::SeqCst);
        let (registry, live, id) = (self.clone(), Arc::clone(live), id.to_string());
        tokio::spawn(async move {
            let deadline = tokio::time::Instant::now() + timeout;
            loop {
                {
                    let meta = live.meta.lock().unwrap_or_else(|e| e.into_inner());
                    if meta.cli_session_id.is_some() || live.epoch.load(Ordering::SeqCst) != epoch {
                        return;
                    }
                }
                let excluded = registry.excluded_cli_session_ids();
                let pass = {
                    let (scan, cwd) = (Arc::clone(&scan), cwd.clone());
                    // A directory walk and a SQLite read are blocking work; keeping
                    // them off the runtime's worker threads is the difference between
                    // a slow scan and a stalled pty pump.
                    tokio::task::spawn_blocking(move || scan(source, &cwd, since_ms, &excluded))
                        .await
                        .unwrap_or(None)
                };
                if live.epoch.load(Ordering::SeqCst) != epoch {
                    return;
                }
                if let Some(cli_session_id) = pass {
                    if registry.adopt_discovered_id(&id, &live, cli_session_id) {
                        return;
                    }
                }
                if live.meta.lock().unwrap_or_else(|e| e.into_inner()).status
                    != SessionStatus::Running
                    || tokio::time::Instant::now() >= deadline
                {
                    debug!(session = id, ?source, "no conversation id ever appeared");
                    return;
                }
                tokio::time::sleep(interval).await;
            }
        });
    }

    /// Conversation ids already owned by another session or forgotten by the user.
    fn excluded_cli_session_ids(&self) -> HashSet<String> {
        let mut excluded: HashSet<String> = self
            .lock_sessions()
            .values()
            .filter_map(|live| {
                live.meta
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .cli_session_id
                    .clone()
            })
            .collect();
        if let Ok(forgotten) = self.inner.store.forgotten_cli_session_ids() {
            excluded.extend(forgotten);
        }
        excluded
    }

    /// Record a discovered conversation id. Only ever fills a blank, and refuses any
    /// id already owned by another session or forgotten so concurrent spawns in one
    /// directory never alias onto the same CLI chat.
    fn adopt_discovered_id(
        &self,
        id: &str,
        live: &Arc<LiveSession>,
        cli_session_id: String,
    ) -> bool {
        if self
            .inner
            .store
            .forgotten_cli_session_ids()
            .is_ok_and(|f| f.iter().any(|x| x == &cli_session_id))
        {
            return false;
        }
        let updated = {
            let sessions = self.lock_sessions();
            let claimed = sessions.iter().any(|(other_id, other)| {
                other_id != id
                    && other
                        .meta
                        .lock()
                        .unwrap_or_else(|e| e.into_inner())
                        .cli_session_id
                        .as_deref()
                        == Some(cli_session_id.as_str())
            });
            if claimed {
                return false;
            }
            let mut meta = live.meta.lock().unwrap_or_else(|e| e.into_inner());
            if meta.cli_session_id.is_some() {
                return false;
            }
            meta.cli_session_id = Some(cli_session_id);
            meta.updated_at = now_ms();
            meta.clone()
        };
        match self.inner.store.update(&updated) {
            Ok(false) => return false,
            Ok(true) => {}
            Err(e) => warn!(session = id, error = %e, "could not persist a discovered id"),
        }
        let _ = self.inner.events.send(SessionEvent::Meta {
            session_id: id.to_string(),
            meta: updated,
        });
        true
    }

    /// Adopt the OSC 0/2 window title a CLI set for itself. A CLI that names its own
    /// session names it better than the directory basename the row started with, and
    /// the model parses the escape for free either way.
    ///
    /// Unless somebody renamed the session, in which case the escape is dropped on the
    /// floor. This is the half that made a rename look like it never happened under
    /// `JUANCODE_CORE=rust`: a CLI repaints its window title several times a turn, so
    /// a name a person typed survived until the next repaint and then flipped back —
    /// 29 sessions created on 2026-08-24 carried 27 distinct titles, so this fires
    /// routinely rather than rarely (juancode-0yao). The title is still TAKEN either
    /// way: leaving it in the terminal's slot would only hand it to the next caller.
    fn adopt_osc_title(&self, id: &str, live: &Arc<LiveSession>) {
        let Some(raw) = self.inner.terminal.take_title(id) else {
            return;
        };
        let title = strip_status_glyph(raw.trim()).to_string();
        if title.is_empty() {
            return;
        }
        self.edit_meta(id, live, |meta| {
            if meta.title_is_manual || meta.title == title {
                return false;
            }
            meta.title = title;
            true
        });
    }

    /// Give up the pty a session is holding, ahead of the one that replaces it.
    ///
    /// The epoch moves *before* the kill, and it moves under the meta lock — the same
    /// lock [`Self::on_exit`] re-reads it under. Both halves are load bearing. Killing
    /// first leaves a window in which the dying child's exit still matches its pump's
    /// epoch, and that exit would mark a live session dead, drop the replacement's
    /// handle and reap the replacement itself. Bumping without the lock only narrows
    /// the window: a pump that read the epoch a moment earlier is already past the
    /// check. Under the lock the two orders are the only two, and both end with the
    /// session running.
    fn retire_pty(&self, id: &str, live: &Arc<LiveSession>) {
        {
            let _serialised = live.meta.lock().unwrap_or_else(|e| e.into_inner());
            live.epoch.fetch_add(1, Ordering::SeqCst);
        }
        let _ = self.inner.pty.stop(id);
        let mut slot = live.pty.lock().unwrap_or_else(|e| e.into_inner());
        *slot = None;
    }

    /// Spawn a pty for a session that has none, and start its pump.
    fn spawn_into(
        &self,
        id: &str,
        live: &Arc<LiveSession>,
        plan: SpawnPlan,
    ) -> Result<(), StateError> {
        let provider = live.meta.lock().unwrap_or_else(|e| e.into_inner()).provider;
        let opts = live.opts.lock().unwrap_or_else(|e| e.into_inner()).clone();
        let env_overlay = (Providers::spec(provider).spawn_env)(&opts);
        let handle = self
            .inner
            .pty
            .spawn(
                id,
                SpawnSpec {
                    program: plan.program,
                    args: plan.args,
                    cwd: plan.cwd,
                    cols: plan.cols,
                    rows: plan.rows,
                    env_overlay,
                },
            )
            .map_err(|e| StateError::Spawn(format!("Failed to start {provider:?}: {e}")))?;
        let epoch = live.epoch.fetch_add(1, Ordering::SeqCst) + 1;
        {
            let mut slot = live.pty.lock().unwrap_or_else(|e| e.into_inner());
            *slot = Some(handle.clone());
        }
        {
            let mut grid = live.grid.lock().unwrap_or_else(|e| e.into_inner());
            grid.set(plan.cols, plan.rows, true);
        }
        self.start_pump(id.to_string(), Arc::clone(live), epoch, handle);
        Ok(())
    }

    /// Restart a session's CLI in place, keeping its id, scrollback and grid.
    fn respawn(
        &self,
        id: &str,
        live: &Arc<LiveSession>,
        revival: Revival,
    ) -> Result<(), StateError> {
        let Revival {
            provider,
            cwd,
            resume,
            start_id,
            cols,
            rows,
        } = revival;
        let since_ms = now_ms();
        let model = wake_model(&live.meta.lock().unwrap_or_else(|e| e.into_inner()));
        let opts = {
            let mut opts = live.opts.lock().unwrap_or_else(|e| e.into_inner());
            if model.is_some() {
                opts.model = model;
            }
            opts.clone()
        };
        let (program, args) =
            self.program_for(provider, &cwd, &start_id, &opts, resume.as_deref())?;
        // Retire whatever pty the session is still holding, or the spawn below
        // refuses the session key as already taken.
        self.retire_pty(id, live);
        // The old grid held a dead session's replay; the CLI is about to repaint from
        // scratch, so start it clean at the grid the reviving client asked for.
        self.publish_program_status(id, live, Vec::new());
        self.inner.terminal.close(id);
        self.inner.terminal.open(id, cols as usize, rows as usize);
        {
            let mut meta = live.meta.lock().unwrap_or_else(|e| e.into_inner());
            meta.status = SessionStatus::Running;
            meta.exit_code = None;
            // Waking a slept session: the moon clears the moment the CLI is back, and
            // it clears here rather than in `reactivate` so every path that respawns a
            // pty (a revive, a permission-mode flip) agrees about it.
            meta.dormant = false;
            meta.updated_at = now_ms();
        }
        {
            let mut det = live.activity.lock().unwrap_or_else(|e| e.into_inner());
            det.reset();
        }
        // A new CLI starts with an empty composer.
        *live.signals.draft.lock().unwrap_or_else(|e| e.into_inner()) = DraftState::default();
        self.spawn_into(
            id,
            live,
            SpawnPlan {
                program,
                args,
                cwd,
                cols,
                rows,
            },
        )?;
        // Nothing to resume from means the CLI just started a NEW conversation, so its
        // id is once again something to go and find. This is the permission-mode flip
        // on a codex/opencode session whose id had not landed yet.
        if resume.is_none() {
            self.start_id_discovery(id, live, provider, since_ms);
        }
        let meta = live.meta.lock().unwrap_or_else(|e| e.into_inner()).clone();
        if !self
            .inner
            .store
            .update(&meta)
            .map_err(|e| StateError::Store(e.to_string()))?
        {
            return Err(StateError::NotFound);
        }
        // The reviving client learns the row from its own `attached`; every other
        // client learns it here, which is what clears a moon glyph on a second surface.
        let _ = self.inner.events.send(SessionEvent::Meta {
            session_id: id.to_string(),
            meta,
        });
        Ok(())
    }

    /// The one writer of a session's byte history, and the only place output enters
    /// the system. It publishes; it never waits on anyone who reads.
    fn start_pump(&self, id: String, live: Arc<LiveSession>, epoch: u64, pty: PtyHandle) {
        let registry = self.clone();
        let mut rx = pty.stream();
        tokio::spawn(async move {
            loop {
                match rx.recv().await {
                    Ok(PtyEvent::Output(bytes)) => {
                        if live.epoch.load(Ordering::SeqCst) != epoch {
                            break;
                        }
                        registry.on_output(&id, &live, bytes);
                    }
                    Ok(PtyEvent::Exit(code)) => {
                        // A respawn replaced this pty; its death is not the session's,
                        // and reporting it would exit a live session. `on_exit` reads
                        // the epoch again under the meta lock, which is what makes the
                        // decision a decision rather than a guess.
                        registry.on_exit(&id, &live, code, epoch).await;
                        break;
                    }
                    // Lagged means *our* backlog was dropped, not the grid's: the
                    // grid is fed from this task and nowhere else.
                    Err(broadcast::error::RecvError::Lagged(n)) => {
                        debug!(session = id, dropped = n, "pty pump lagged");
                    }
                    Err(broadcast::error::RecvError::Closed) => break,
                }
            }
        });
    }

    fn on_output(&self, id: &str, live: &Arc<LiveSession>, bytes: Arc<Vec<u8>>) {
        let status_guard = live
            .program_status_gate
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let chunk = Arc::clone(&bytes);
        // What the pty says, as a running total. The reaper reads it as a rate, so a
        // TUI redrawing its status line cannot hold a session alive while a tool
        // streaming its log can.
        live.signals
            .output_bytes
            .fetch_add(bytes.len() as u64, Ordering::Relaxed);
        live.signals
            .last_output_ms
            .store(now_ms(), Ordering::Relaxed);
        // The bus feeds the grid: one listener, one grid, one lock. Emitting first
        // means the screen the activity classifier re-reads already includes this
        // chunk, which is the only ordering that makes settle correct.
        self.inner.bus.emit::<SessionOutput>(&OutputFrame {
            session: id.to_string(),
            bytes: Arc::clone(&bytes),
        });
        // The grid has parsed this chunk, so any window title in it is readable now.
        self.adopt_osc_title(id, live);
        if let Some(reply) = self.inner.terminal.program_status_reply(id) {
            // Protocol reply, not user input: bypass queue/readiness and completion acknowledgement.
            let _ = self.inner.pty.write(id, &reply);
        }
        self.publish_program_status(id, live, self.inner.terminal.program_status(id));
        drop(status_guard);
        {
            let mut ring = self.ring(id, live);
            // An unreadable stored history is kept rather than overwritten by a ring
            // that would start from this chunk.
            if ring.loaded {
                ring.push(&bytes);
            }
        }
        self.flush_scrollback(id, live, false);
        let _ = self.inner.events.send(SessionEvent::Output {
            session_id: id.to_string(),
            bytes,
        });

        let (transition, armed, prev) = {
            let mut det = live.activity.lock().unwrap_or_else(|e| e.into_inner());
            let prev = det.state();
            let step = det.on_output(&chunk, || self.screen_text(id));
            (step.transition, step.armed, prev)
        };
        if let Some(t) = transition {
            self.broadcast_activity(id, live, prev, t);
        }
        if let Some(armed) = armed {
            self.arm_settle(id, live, armed);
        }
    }

    fn arm_settle(&self, id: &str, live: &Arc<LiveSession>, armed: juancoded_core::Armed) {
        let settle = (self.clone(), Arc::clone(live), id.to_string());
        tokio::spawn(async move {
            tokio::time::sleep(Duration::from_millis(SETTLE_MS)).await;
            settle
                .0
                .settle(&settle.2, &settle.1, armed.generation, false);
        });
        if armed.watchdog {
            let watchdog = (self.clone(), Arc::clone(live), id.to_string());
            tokio::spawn(async move {
                tokio::time::sleep(Duration::from_millis(WATCHDOG_MS)).await;
                watchdog
                    .0
                    .settle(&watchdog.2, &watchdog.1, armed.generation, true);
            });
        }
    }

    fn settle(
        &self,
        id: &str,
        live: &Arc<LiveSession>,
        generation: u64,
        demote_stale_footer: bool,
    ) {
        let screen = self.screen_text(id);
        let (step, prev) = {
            let mut det = live.activity.lock().unwrap_or_else(|e| e.into_inner());
            let prev = det.state();
            (det.settle(generation, demote_stale_footer, &screen), prev)
        };
        if let Some(t) = step.transition {
            self.broadcast_activity(id, live, prev, t);
            // A settled screen is a fully initialised TUI, which is the one moment a
            // missed spawn-time resize is safe to re-assert.
            self.reapply_grid(id);
        }
        // A turn held busy by an unresolved tool call asks to be looked at again: the
        // hold has to be re-checked, and on a session gone quiet nothing else will
        // make anyone look.
        if let Some(armed) = step.armed {
            self.arm_settle(id, live, armed);
        }
    }

    /// Records one session's CLI has newly appended to its own transcript.
    ///
    /// The second way a turn opens, beside the working footer, and the only one that
    /// survives a CLI renaming its footer copy. Everything downstream of the detector
    /// is the byte path's: one state machine, one broadcast, one settle.
    ///
    /// The caller owns the decision of what counts as newly appended — a session's
    /// backlog must never reach here — and this refuses a session that is no longer
    /// running, because the pump's last poll after an exit reads records that are
    /// history by the time we see them.
    pub fn on_transcript(&self, id: &str, records: &[TranscriptRecord]) {
        if records.is_empty() {
            return;
        }
        let Some(live) = self.get(id) else {
            return;
        };
        {
            let meta = live.meta.lock().unwrap_or_else(|e| e.into_inner());
            if meta.status != SessionStatus::Running {
                return;
            }
        }
        {
            let mut prompts = live
                .signals
                .prompts
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            for record in records {
                if let TranscriptEvent::TurnStart { prompt } = &record.event {
                    prompts.push_back((record.at_ms.unwrap_or_else(now_ms), prompt.clone()));
                }
            }
            let excess = prompts.len().saturating_sub(RECENT_PROMPTS);
            prompts.drain(..excess);
        }
        let (step, prev) = {
            let mut det = live.activity.lock().unwrap_or_else(|e| e.into_inner());
            let prev = det.state();
            (det.on_transcript(records.iter().map(|r| &r.event)), prev)
        };
        if let Some(t) = step.transition {
            self.broadcast_activity(id, &live, prev, t);
        }
        if let Some(armed) = step.armed {
            self.arm_settle(id, &live, armed);
        }
    }

    /// Fold a transcript batch's token usage onto the session row.
    ///
    /// Every batch, including the backlog the first bind reads: a resumed conversation's
    /// earlier turns are part of what it has spent, and the activity detector's reason
    /// for skipping that first batch — history must not pulse a session busy — says
    /// nothing about arithmetic.
    ///
    /// An exited session is still folded. Its last turn's records usually arrive on the
    /// final poll the exit itself triggers, and dropping them would lose the tokens of
    /// exactly the turn a person is most likely to be looking at.
    pub fn fold_usage(&self, id: &str, records: &[TranscriptRecord]) {
        if records.is_empty() {
            return;
        }
        let Some(live) = self.get(id) else {
            return;
        };
        let mut fold = live.usage.lock().unwrap_or_else(|e| e.into_inner());
        let next = {
            let meta = live.meta.lock().unwrap_or_else(|e| e.into_inner());
            fold.apply(meta.usage.as_ref(), records)
        };
        let Some(next) = next else {
            return;
        };
        drop(fold);
        // Through `edit_meta` like every other row change, so the persist and the
        // `sessionMeta` broadcast a client's badge redraws from are the same two lines
        // a rename goes through. It returns false when the row did not actually move,
        // which is what keeps a poll that read nothing new off the bus.
        self.edit_meta(id, &live, |meta| {
            if meta.usage.as_ref() == Some(&next) {
                return false;
            }
            meta.usage = Some(next);
            true
        });
    }

    /// Move the row's `last_activity_at` forward. A backlog read passes the file's own
    /// old timestamps, so it never makes a resumed session look busy today.
    pub fn note_activity(&self, id: &str, at_ms: i64) {
        let Some(live) = self.get(id) else {
            return;
        };
        self.edit_meta(id, &live, |meta| {
            let newer = at_ms > meta.last_activity_at;
            meta.last_activity_at = meta.last_activity_at.max(at_ms);
            newer
        });
    }

    /// Announce a stuck-session advisory for `id`.
    ///
    /// It reads the session's row only to carry its `dispatch_id`, so an advisory
    /// about a dispatched agent routes back to the chat that dispatched it the same
    /// way its activity does. A session that has gone away is dropped: there is nobody
    /// left to advise.
    pub fn publish_stuck(&self, id: &str, alert: StuckAlert) {
        let Some(live) = self.get(id) else {
            return;
        };
        let dispatch_id = {
            let meta = live.meta.lock().unwrap_or_else(|e| e.into_inner());
            meta.dispatch_id.clone()
        };
        let _ = self.inner.events.send(SessionEvent::Stuck {
            session_id: id.to_string(),
            alert,
            dispatch_id,
        });
    }

    /// Announce a session's recent transcript rows (see [`SessionEvent::ToolRecords`]).
    /// A session that has gone away is dropped.
    pub fn publish_tool_records(&self, id: &str, records: Vec<serde_json::Value>) {
        if self.get(id).is_none() {
            return;
        }
        let _ = self.inner.events.send(SessionEvent::ToolRecords {
            session_id: id.to_string(),
            records,
        });
    }

    fn broadcast_activity(
        &self,
        id: &str,
        live: &Arc<LiveSession>,
        prev: SessionActivity,
        transition: juancoded_core::Transition,
    ) {
        // Latch the moment the detector left idle. The reaper samples on a cadence, so
        // a whole turn can begin and end between two sweeps and leave `activity`
        // reading idle at both of them; this is the same detector's memory of that
        // turn, not a second notion of busy.
        if transition.state != SessionActivity::Idle {
            live.signals.last_busy_ms.store(now_ms(), Ordering::Relaxed);
        }
        if transition.state == SessionActivity::Busy {
            live.signals
                .draft
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .submit_ms = 0;
        }
        let (cwd, dispatch_id) = {
            let meta = live.meta.lock().unwrap_or_else(|e| e.into_inner());
            (meta.effective_cwd().to_string(), meta.dispatch_id.clone())
        };
        // Only a notifying turn boundary is worth two `git` invocations.
        let changes = if changes::should_compute(prev, transition.state, transition.notify) {
            changes::rollup(&cwd).filter(|c| !c.is_empty())
        } else {
            None
        };
        let _ = self.inner.events.send(SessionEvent::Activity {
            session_id: id.to_string(),
            state: transition.state,
            notify: transition.notify,
            changes,
            dispatch_id,
        });
    }

    /// Record a pty's death as the session's, unless that pty has been retired.
    ///
    /// `epoch` is the pump's. It is compared under the meta lock because that is the
    /// lock [`Self::retire_pty`] moves the epoch under: a stale exit must not reach
    /// any of what follows, least of all the `pty.kill` that would reap the
    /// replacement child.
    async fn on_exit(&self, id: &str, live: &Arc<LiveSession>, code: Option<i32>, epoch: u64) {
        // The check and the write are one critical section: splitting them would put
        // the window straight back.
        let Some(cwd) = ({
            let mut meta = live.meta.lock().unwrap_or_else(|e| e.into_inner());
            if live.epoch.load(Ordering::SeqCst) != epoch {
                None
            } else {
                meta.status = SessionStatus::Exited;
                meta.exit_code = code;
                meta.updated_at = now_ms();
                Some(meta.cwd.clone())
            }
        }) else {
            return;
        };
        {
            let mut slot = live.pty.lock().unwrap_or_else(|e| e.into_inner());
            *slot = None;
        }
        // Reap the pty service's entry for a child that ended on its own, so the
        // input guard starts refusing writes and a later revive can reuse the key.
        let _ = self.inner.pty.stop(id);
        {
            let _status_guard = live
                .program_status_gate
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            let records = self
                .program_status(id)
                .into_iter()
                .filter(|r| r.completed())
                .collect();
            self.publish_program_status(id, live, records);
        }
        // Persist before the grid goes: the bytes and the grid they were written at
        // have to land together or the replay has to guess.
        self.flush_scrollback(id, live, true);
        self.evict_if_stopped(live);
        let meta = live.meta.lock().unwrap_or_else(|e| e.into_inner()).clone();
        // `update`, not `upsert`: a delete stops the pty and drops the row before the
        // exit lands here, and an insert would bring the row back (juancode-j06t).
        if let Err(e) = self.inner.store.update(&meta) {
            warn!(session = id, error = %e, "could not persist the exit");
        }
        {
            let mut det = live.activity.lock().unwrap_or_else(|e| e.into_inner());
            det.reset();
        }
        self.inner
            .bus
            .parallel::<SessionExit>(ExitInfo {
                session: id.to_string(),
                code,
            })
            .await;
        let _ = self.inner.events.send(SessionEvent::Exit {
            session_id: id.to_string(),
            exit_code: code,
        });
        self.prune_project(&cwd);
    }

    /// Trim every project in the store to the cap, once, at boot.
    ///
    /// The exit path can only ever reach the project a session just finished in, so
    /// without this a cap applies to whatever happened to run since the daemon came
    /// up and to nothing else: raise `JUANCODE_SESSIONS_PER_PROJECT` from 0 on a
    /// store with a year of history and the history stays, project by project, until
    /// something exits there. Boot is the one moment that sees all of them.
    ///
    /// After `hydrate`, deliberately. Only an exited session is a candidate, and a
    /// row left saying `running` by a daemon that was killed is not corrected until
    /// hydration rewrites it — so a sweep that ran first would give every session the
    /// last daemon died holding a free pass. Nothing is connected yet either way, so
    /// the `Deleted` events this sends at boot reach no one and cost nothing. A cap
    /// of 0 — the default — does not read the store at all.
    fn sweep_retention(&self) {
        if self.inner.config.retention == 0 {
            return;
        }
        let cwds = match self.inner.store.project_cwds() {
            Ok(cwds) => cwds,
            Err(e) => {
                warn!(error = %e, "could not list the projects to sweep");
                return;
            }
        };
        for cwd in cwds {
            self.prune_project(&cwd);
        }
    }

    /// Trim this project's history to the cap. Only exited sessions are candidates:
    /// the cap is about how much we remember, never about killing live work.
    fn prune_project(&self, cwd: &str) {
        let pruned = match self
            .inner
            .store
            .prune_project(cwd, self.inner.config.retention)
        {
            Ok(pruned) => pruned,
            Err(e) => {
                warn!(error = %e, "retention pass failed");
                return;
            }
        };
        if pruned.is_empty() {
            return;
        }
        let doomed: HashSet<String> = pruned.into_iter().collect();
        {
            let mut sessions = self.lock_sessions();
            for id in &doomed {
                sessions.remove(id);
                self.inner.terminal.close(id);
            }
        }
        // Said out loud, or the row lives on in every client until something makes
        // it list the daemon again — which is the mirror rot `Deleted` exists for,
        // and the half of juancode-0rbi a client cannot fix for itself. The lock is
        // released first: a subscriber is entitled to call straight back in.
        //
        // No worktree in the frame, because none was reaped. A tree outlives its
        // session on purpose and nothing on a timer may remove one (see `delete`),
        // so the cap forgets the row and leaves the directory exactly where it is.
        for id in &doomed {
            let _ = self.inner.events.send(SessionEvent::Deleted {
                session_id: id.clone(),
                worktree_path: None,
                worktree_removed: None,
            });
        }
        debug!(
            project = cwd,
            dropped = doomed.len(),
            "retention cap applied"
        );
    }

    /// Persist every live session's newest bytes, ignoring the throttle. Called on
    /// the way out of the process — once, from the one shutdown path.
    ///
    /// Without this, a shutdown loses up to `FLUSH_EVERY` of the newest scrollback
    /// for EVERY live session: `flush_scrollback` is throttled on the output path,
    /// nothing forces it at exit, and no plugin unmount does it either (there is no
    /// unmount hook — teardown is effects going away). That was survivable while the
    /// daemon outlived the app; now that quitting the app ends the daemon it is a
    /// truncated transcript on every single quit, which is why it is here.
    ///
    /// Returns how many sessions it wrote, for the log line that proves it ran.
    pub fn flush_all(&self) -> usize {
        // The map is cloned out before any store write so the lock is not held across
        // SQLite: an output chunk arriving mid-flush must be able to take it.
        // A ring still in the store is clean by definition, so only loaded ones count.
        let live: Vec<(String, Arc<LiveSession>)> = self
            .lock_sessions()
            .iter()
            .filter(|(_, live)| {
                live.scrollback
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .loaded
            })
            .map(|(id, live)| (id.clone(), Arc::clone(live)))
            .collect();
        let n = live.len();
        for (id, session) in &live {
            self.flush_scrollback(id, session, true);
        }
        n
    }

    /// Write the byte ring and the grid it was written at. `force` skips the
    /// time-based throttle (an exit or an attach must not read a stale row).
    fn flush_scrollback(&self, id: &str, live: &Arc<LiveSession>, force: bool) {
        let (cols, rows) = {
            let grid = live.grid.lock().unwrap_or_else(|e| e.into_inner());
            (grid.cols, grid.rows)
        };
        let bytes = {
            let mut ring = live.scrollback.lock().unwrap_or_else(|e| e.into_inner());
            // A width change is as much a reason to rewrite as a byte change: the
            // stored row is the pair, and a stale half of it is the whole bug.
            // Imported bytes were never parsed at any grid this daemon knows, and the
            // grid it holds for them is only its own default. Rewriting the row on a
            // shutdown sweep would replace an honest "no width recorded" with an
            // invented one — the exact garble the stored pair exists to prevent. A
            // replay that really does feed these bytes into a terminal clears the
            // marker itself, so the only write skipped here is one with no new fact
            // behind it.
            if !ring.dirty && ring.saved_grid == Some(Scrollback::UNKNOWN_GRID) {
                return;
            }
            let regridded = ring.saved_grid != Some((cols, rows));
            if !ring.dirty && !regridded {
                return;
            }
            if !force && !regridded && !ring.due() {
                return;
            }
            // A regrid of bytes still in the store rewrites the stored bytes, not an
            // empty ring.
            if !ring.loaded {
                drop(ring);
                ring = self.ring(id, live);
                if !ring.loaded {
                    return;
                }
            }
            ring.dirty = false;
            ring.last_flush = Instant::now();
            ring.saved_grid = Some((cols, rows));
            ring.bytes.clone()
        };
        if let Err(e) = self.inner.store.save_scrollback(id, cols, rows, &bytes) {
            warn!(session = id, error = %e, "could not persist scrollback");
        }
    }

    /// Make sure a non-running session has a grid to be read from, rebuilt at the
    /// grid its bytes were written at. A running session always has one already.
    fn ensure_replay_grid(&self, id: &str, live: &Arc<LiveSession>) {
        if self.inner.terminal.snapshot(id).is_some() {
            return;
        }
        let (cols, rows) = {
            let grid = live.grid.lock().unwrap_or_else(|e| e.into_inner());
            (grid.cols, grid.rows)
        };
        self.rebuild_replay_grid(id, live, cols, rows);
    }

    fn rebuild_replay_grid(&self, id: &str, live: &Arc<LiveSession>, cols: u16, rows: u16) {
        let bytes = {
            let mut ring = self.ring(id, live);
            // About to actually parse them at this grid, which is the one thing that
            // turns an imported ring's "no width recorded" into a width. Dropping the
            // marker lets the flush below write the pair it just made true.
            if ring.saved_grid == Some(Scrollback::UNKNOWN_GRID) {
                ring.saved_grid = None;
            }
            ring.bytes.clone()
        };
        self.inner.terminal.close(id);
        self.inner.terminal.open(id, cols as usize, rows as usize);
        if !bytes.is_empty() {
            self.inner.terminal.feed(id, &bytes);
        }
        self.inner.terminal.reset_program_status(id);
        // The bytes are now the picture at this grid, so the store has to say so
        // before anything else reads it back.
        self.flush_scrollback(id, live, true);
        self.evict_if_stopped(live);
    }

    /// The session's ring with its bytes in memory, read back from the store if they
    /// were left there. A failed read leaves it unloaded, so nothing writes a ring
    /// that never held the stored history over that history.
    fn ring<'a>(&self, id: &str, live: &'a LiveSession) -> std::sync::MutexGuard<'a, Ring> {
        let mut ring = live.scrollback.lock().unwrap_or_else(|e| e.into_inner());
        if !ring.loaded {
            match self.inner.store.scrollback(id) {
                Ok(row) => {
                    if let Some(row) = row {
                        ring.saved_grid = Some((row.cols, row.rows));
                        ring.bytes = row.bytes;
                    }
                    ring.loaded = true;
                }
                Err(e) => warn!(session = id, error = %e, "could not read stored scrollback"),
            }
        }
        ring
    }

    /// Drop a stopped session's bytes once the store holds exactly them, so only
    /// running sessions keep scrollback in RAM; the next reader loads it back.
    fn evict_if_stopped(&self, live: &LiveSession) {
        if live.pty.lock().unwrap_or_else(|e| e.into_inner()).is_some() {
            return;
        }
        let mut ring = live.scrollback.lock().unwrap_or_else(|e| e.into_inner());
        if ring.loaded && !ring.dirty {
            ring.bytes = Vec::new();
            ring.loaded = false;
        }
    }

    fn screen_text(&self, id: &str) -> ScreenText {
        match self.inner.terminal.snapshot(id) {
            Some(snapshot) => ScreenText {
                full: snapshot.text(),
                bottom: snapshot.bottom_text(PROMPT_REGION_ROWS),
            },
            None => ScreenText::default(),
        }
    }
}

/// Advance human composer draft state across `data`.
///
/// - Printable text, pastes, and Shift+Enter / soft newlines (`\\\r`, `\` followed by
///   `\r` across frames, `\n` / Ctrl-J, `\x1b\r` / Option-Enter, CSI-u Shift+Enter)
///   keep the draft open so queued notifications never cut off a multiline message.
/// - Plain Enter (`\r` outside a paste and not preceded by `\`) submits the draft and
///   stamps `submit_ms` so the queue pump waits briefly for the CLI to go Busy instead
///   of racing the user's submit.
/// - Ctrl-C and Ctrl-U clear the draft immediately without setting `submit_ms`.
/// - Terminal replies (OSC/DCS/APC/PM, focus/mouse CSI) neither start nor extend a draft.
///
/// shortcut: reads keystrokes, not the screen, so a draft backspaced to empty still
/// counts until Enter/Ctrl-C/Ctrl-U or the queue's quiet hold expires; provider-aware
/// composer parsing is juancode-0sn.
fn advance_draft(state: &mut DraftState, data: &[u8], now: i64) {
    const PASTE_START: &[u8] = b"\x1b[200~";
    const PASTE_END: &[u8] = b"\x1b[201~";
    let mut draft = state.draft_ms != 0;
    let mut in_paste = state.in_paste;
    let mut trailing_backslash = state.trailing_backslash;
    let mut typed = false;
    let mut submitted = false;
    let mut i = 0;
    while i < data.len() {
        let rest = &data[i..];
        if rest.starts_with(PASTE_START) {
            in_paste = true;
            trailing_backslash = false;
            i += PASTE_START.len();
            continue;
        }
        if rest.starts_with(PASTE_END) {
            in_paste = false;
            trailing_backslash = false;
            i += PASTE_END.len();
            continue;
        }
        match data[i] {
            _ if in_paste => {
                draft = true;
                typed = true;
                trailing_backslash = false;
                submitted = false;
            }
            b'\\' => {
                draft = true;
                typed = true;
                trailing_backslash = true;
                submitted = false;
            }
            b'\r' => {
                if trailing_backslash {
                    // Shift+Enter (`\\\r`) or backslash line continuation: soft newline,
                    // not a submit.
                    draft = true;
                    typed = true;
                } else {
                    if draft {
                        submitted = true;
                    }
                    draft = false;
                }
                trailing_backslash = false;
            }
            // LF (Ctrl-J / soft newline in raw-mode agent TUIs) preserves an open draft
            // and leaves an already-submitted `\r\n` closed.
            b'\n' => {
                if draft {
                    typed = true;
                }
                trailing_backslash = false;
            }
            0x03 | 0x15 => {
                draft = false;
                submitted = false;
                in_paste = false;
                trailing_backslash = false;
            }
            // Escape sequences: Option+Enter (`\x1b\r`), CSI/SS3 keys, and terminal
            // queries/replies (colors, focus, mouse). None of these submit a draft.
            0x1b => {
                trailing_backslash = false;
                i += 1;
                if matches!(data.get(i), Some(b']' | b'P' | b'_' | b'^')) {
                    while i < data.len() && data[i] != 0x07 && !data[i..].starts_with(b"\x1b\\") {
                        i += 1;
                    }
                    if data.get(i) == Some(&0x1b) {
                        i += 1;
                    }
                } else if matches!(data.get(i), Some(b'[' | b'O')) {
                    i += 1;
                    while data.get(i).is_some_and(|b| !(0x40..=0x7e).contains(b)) {
                        i += 1;
                    }
                } else if matches!(data.get(i), Some(b'\r' | b'\n')) {
                    if draft {
                        typed = true;
                    }
                }
            }
            b'\t' | 0x20..=0x7e | 0x80.. => {
                draft = true;
                typed = true;
                trailing_backslash = false;
                submitted = false;
            }
            // Backspace and other control keys neither start nor end a draft, but
            // editing an active draft refreshes its timestamp and clears `\` state.
            _ => {
                trailing_backslash = false;
                if draft {
                    typed = true;
                }
            }
        }
        i += 1;
    }
    if draft {
        if typed || state.draft_ms == 0 {
            state.draft_ms = now;
        }
        state.submit_ms = 0;
    } else {
        state.draft_ms = 0;
        if submitted {
            state.submit_ms = now;
        }
    }
    state.in_paste = in_paste;
    state.trailing_backslash = trailing_backslash;
}

#[cfg(test)]
mod draft_tests {
    use super::{advance_draft, DraftState};

    fn leaves_draft(data: &[u8], had: bool) -> bool {
        let mut state = DraftState {
            draft_ms: if had { 100 } else { 0 },
            ..DraftState::default()
        };
        advance_draft(&mut state, data, 200);
        state.draft_ms != 0
    }

    #[test]
    fn typing_starts_a_draft_and_submitting_or_clearing_ends_it() {
        assert!(leaves_draft(b"fix the ty", false));
        assert!(!leaves_draft(b"po\r", true));
        assert!(!leaves_draft(b"po\r\n", true), "CRLF submits like CR");
        assert!(!leaves_draft(b"\x03", true), "Ctrl-C clears it");
        assert!(!leaves_draft(b"\x15", true), "Ctrl-U clears it");
        assert!(leaves_draft(b"\r\nnext", false), "typed after the Enter");
        assert!(
            leaves_draft(b"\x1b[200~line one\nline two\x1b[201~", false),
            "a newline inside a paste is not a submission"
        );
        assert!(!leaves_draft(b"", false));
        assert!(
            !leaves_draft(b"\x1b[A\x1b[B\x1bOA", false),
            "arrows type nothing"
        );
        assert!(leaves_draft(b"\x7f\x1b[D", true), "editing keeps the draft");
        assert!(
            !leaves_draft(
                b"\x1b]11;rgb:1e1e/1e1e/1e1e\x1b\\\x1b]10;rgb:ffff/ffff/ffff\x07",
                false
            ),
            "a terminal's color reply types nothing"
        );
    }

    #[test]
    fn shift_enter_and_soft_newlines_never_clear_an_active_draft() {
        // Native app's installShiftEnterNewline sends `\\\r`.
        let mut state = DraftState::default();
        advance_draft(&mut state, b"first line", 100);
        assert_eq!(state.draft_ms, 100);
        assert_eq!(state.submit_ms, 0);

        advance_draft(&mut state, b"\\\r", 200);
        assert_eq!(state.draft_ms, 200, "Shift+Enter keeps draft open");
        assert_eq!(state.submit_ms, 0, "Shift+Enter is not a submit");

        // Split across two frames: `\` then `\r`.
        advance_draft(&mut state, b"second line\\", 300);
        advance_draft(&mut state, b"\r", 400);
        assert_eq!(
            state.draft_ms, 400,
            "split backslash-Enter keeps draft open"
        );
        assert_eq!(state.submit_ms, 0);

        // Ctrl-J (LF), Option+Enter (ESC+CR), and CSI-u Shift+Enter keep draft open.
        advance_draft(&mut state, b"\n", 500);
        assert_eq!(state.draft_ms, 500, "LF soft newline keeps draft open");
        advance_draft(&mut state, b"\x1b\r", 600);
        assert_eq!(state.draft_ms, 600, "Option+Enter keeps draft open");
        advance_draft(&mut state, b"\x1b[13;2u", 700);
        assert_eq!(
            state.draft_ms, 600,
            "CSI-u keeps draft open without faking typing"
        );

        // Backspacing a trailing backslash means the next Enter really submits.
        advance_draft(&mut state, b"\\", 800);
        advance_draft(&mut state, b"\x7f", 900);
        advance_draft(&mut state, b"\r", 1000);
        assert_eq!(state.draft_ms, 0, "real Enter clears draft");
        assert_eq!(state.submit_ms, 1000, "real Enter stamps submit hold");
    }

    #[test]
    fn bracketed_paste_split_across_frames_keeps_draft_open_across_newlines() {
        let mut state = DraftState::default();
        advance_draft(&mut state, b"\x1b[200~line one\r", 100);
        assert_eq!(state.draft_ms, 100);
        assert!(state.in_paste);
        advance_draft(&mut state, b"line two\r\x1b[201~", 200);
        assert_eq!(state.draft_ms, 200);
        assert!(!state.in_paste);
        assert_eq!(state.submit_ms, 0);

        // Submitting after paste closes the draft and stamps submit_ms.
        advance_draft(&mut state, b"\r", 300);
        assert_eq!(state.draft_ms, 0);
        assert_eq!(state.submit_ms, 300);
    }

    #[test]
    fn focus_replies_do_not_extend_an_abandoned_draft() {
        let mut state = DraftState::default();
        advance_draft(&mut state, b"hi", 100);
        advance_draft(&mut state, b"\x1b[O", 500);
        assert_eq!(state.draft_ms, 100);
    }
}

/// Drop the status glyph a CLI animates at the front of its window title (`✳ name`
/// idle, `◐ name` / `◑ name` or a braille spinner while working). Adopted as is, the
/// row's title changes twice a second for as long as the agent works, and every
/// change is a broadcast, a store write and a window-title change in each client —
/// the last one closes any toolbar popover open in the app.
fn strip_status_glyph(title: &str) -> &str {
    let is_glyph = |c: char| matches!(c, '\u{00B7}' | '*' | '\u{2190}'..='\u{2BFF}');
    match title.split_once(char::is_whitespace) {
        Some((head, rest)) if !head.is_empty() && head.chars().all(is_glyph) => rest.trim_start(),
        _ => title,
    }
}

#[cfg(test)]
mod status_glyph_tests {
    use super::strip_status_glyph;

    #[test]
    fn an_animated_title_settles_on_one_name() {
        for raw in [
            "✳ Fanvue PRs",
            "◐ Fanvue PRs",
            "◑ Fanvue PRs",
            "⠂ Fanvue PRs",
            "· Fanvue PRs",
        ] {
            assert_eq!(strip_status_glyph(raw), "Fanvue PRs", "{raw}");
        }
    }

    #[test]
    fn a_title_without_a_glyph_is_left_alone() {
        for raw in ["claude in tmp", "PR #12 review", "→", "a → b"] {
            assert_eq!(strip_status_glyph(raw), raw);
        }
    }
}

/// The CLIs the Assistant's send check can hook (the sidecar's assistant-gate-status.ts).
fn has_send_check(provider: ProviderId) -> bool {
    matches!(
        provider,
        ProviderId::Claude | ProviderId::Codex | ProviderId::Opencode
    )
}

/// `~/.juancode/oracle`, or `JUANCODE_ORACLE_DIR` as the app and sidecar read it.
fn in_assistant_folder(cwd: &str) -> bool {
    let dir = std::env::var_os("JUANCODE_ORACLE_DIR")
        .filter(|d| !d.is_empty())
        .map(std::path::PathBuf::from)
        .or_else(|| {
            std::env::var_os("HOME").map(|h| std::path::PathBuf::from(h).join(".juancode/oracle"))
        });
    let real = |p: &std::path::Path| p.canonicalize().unwrap_or_else(|_| p.to_path_buf());
    dir.is_some_and(|d| real(std::path::Path::new(cwd)).starts_with(real(&d)))
}

/// The model an Assistant chat started with a picked model comes back on: the one it
/// last ran, so the pick survives a daemon restart and an in-chat `/model` switch is
/// not undone (juancode-epp0). `None` for every other session, whose CLI decides.
///
/// The transcript's name is not always one `--model` takes. OpenCode records the model
/// without its provider, so only the pick can be passed back; a chat with no billed
/// request has no name at all. Both fall back to the pick.
fn wake_model(meta: &SessionMeta) -> Option<String> {
    let picked = meta.pinned_model.as_deref()?;
    if !in_assistant_folder(&meta.cwd) {
        return None;
    }
    let usage = meta.usage.as_ref();
    let last = usage
        .and_then(|u| u.model.as_deref())
        .filter(|m| !m.is_empty() && (meta.provider != ProviderId::Opencode || m.contains('/')));
    let Some(last) = last else {
        info!(
            session = meta.id,
            picked, "last-run model not known; waking on the picked one"
        );
        return Some(picked.to_string());
    };
    // Claude never writes the `[1m]` that selects the long window, and a conversation
    // past the short one cannot be resumed without it.
    let long = meta.provider == ProviderId::Claude
        && !last.ends_with("[1m]")
        && (picked
            .strip_suffix("[1m]")
            .is_some_and(|base| last.contains(base))
            || usage
                .and_then(|u| u.context_tokens)
                .zip(pricing::context_window(last))
                .is_some_and(|(held, window)| held > window));
    Some(format!("{last}{}", if long { "[1m]" } else { "" }))
}

#[cfg(test)]
mod wake_model_tests {
    use super::*;
    use juancoded_core::model::SessionUsage;

    #[test]
    fn an_assistant_chat_wakes_on_the_model_it_last_ran() {
        let assistant = std::env::var("JUANCODE_ORACLE_DIR")
            .unwrap_or_else(|_| format!("{}/.juancode/oracle", std::env::var("HOME").unwrap()));
        let wake = |provider, cwd: &str, picked: Option<&str>, last: Option<&str>, held| {
            let mut meta = SessionMeta::new("s".into(), provider, cwd.into(), "t".into(), 0, false);
            meta.pinned_model = picked.map(Into::into);
            meta.usage = last.map(|model| SessionUsage {
                input_tokens: 0,
                output_tokens: 0,
                cache_read_tokens: 0,
                cache_write_tokens: 0,
                total_tokens: 0,
                cost_usd: None,
                context_tokens: Some(held),
                context_window: None,
                model: Some(model.into()),
            });
            wake_model(&meta)
        };
        let claude =
            |picked, last, held| wake(ProviderId::Claude, &assistant, Some(picked), last, held);
        let is = |m: &str| Some(m.to_string());

        assert_eq!(
            claude("sonnet", None, 0),
            is("sonnet"),
            "never ran: the pick"
        );
        assert_eq!(
            claude("opus", Some("claude-haiku-5-5"), 10),
            is("claude-haiku-5-5"),
            "an in-chat switch stands"
        );
        assert_eq!(
            claude("opus[1m]", Some("claude-opus-5-6"), 10),
            is("claude-opus-5-6[1m]"),
            "the transcript drops the long window; the wake must not"
        );
        assert_eq!(
            claude("opus[1m]", Some("claude-haiku-5-5"), 10),
            is("claude-haiku-5-5"),
            "nor carry it onto another model"
        );
        assert_eq!(
            claude("sonnet", Some("claude-opus-5-6"), 300_000),
            is("claude-opus-5-6[1m]"),
            "it holds more than the short window"
        );
        assert_eq!(
            wake(
                ProviderId::Opencode,
                &assistant,
                Some("anthropic/claude-opus-5-6"),
                Some("other-model"),
                10
            ),
            is("anthropic/claude-opus-5-6"),
            "a name with no provider cannot be passed back"
        );
        assert_eq!(
            wake(ProviderId::Codex, &assistant, Some("a"), Some("b"), 10),
            is("b")
        );

        assert_eq!(
            wake(
                ProviderId::Claude,
                &assistant,
                None,
                Some("claude-opus-5-6"),
                10
            ),
            None,
            "no pick: the CLI's own default"
        );
        assert_eq!(
            wake(
                ProviderId::Claude,
                "/tmp",
                Some("opus"),
                Some("claude-opus-5-6"),
                10
            ),
            None,
            "not an Assistant chat"
        );
    }
}
