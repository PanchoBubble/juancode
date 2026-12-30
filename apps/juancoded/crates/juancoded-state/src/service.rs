//! The two keys the state layer claims, and the contracts behind them.
//!
//! The state layer **mounts into** cordis rather than sitting beside it: `sessions`
//! and `store` are ordinary keyed services, the registry resolves `pty`, `terminal`
//! and `store` by key like any other consumer, and the wire layer holds an
//! `Arc<dyn SessionsApi>` without knowing that a registry, a SQLite file or an
//! `alacritty_terminal` grid exist. There is exactly one composition mechanism in
//! this daemon, and it is the one juancode-52e8.4 built.

use std::sync::Arc;

use juancoded_cordis::Service;
use juancoded_persistence::analytics_store::AnalyticsStore;
use juancoded_persistence::chain_store::ChainStore;
use juancoded_persistence::note_store::NoteStore;
use juancoded_persistence::review_store::ReviewStore;
use juancoded_persistence::{QueuedMessage, SearchHit, SessionStore};
use juancoded_transcripts::TranscriptRecord;
use juancoded_vt::{ScreenPeek, Snapshot};

use juancoded_core::model::{PromptDelivery, SessionActivity, SessionMeta};
use tokio::sync::broadcast;

use crate::grid::{ClientId, ResizeOutcome};
use crate::reaper::ReapProbe;
use crate::registry::{
    ActivityExplanation, AdoptRequest, Attached, CreateRequest, Deleted, SessionEvent,
    SessionRegistry, StateError,
};
use crate::stuck::StuckAlert;

/// What consumers of the `sessions` key may do. Everything the wire protocol needs
/// and nothing more: no pty handle, no grid, no store.
pub trait SessionsApi: Send + Sync {
    fn subscribe(&self) -> broadcast::Receiver<SessionEvent>;
    fn ids(&self) -> Vec<String>;
    /// Every session this core holds, oldest first — the answer to `listSessions`.
    ///
    /// Beside `ids` rather than replacing it: the callers that walk sessions to find
    /// the ones with a claimed grid or a transcript to poll want ids and nothing
    /// else, and building a `SessionMeta` per session on every tick to throw the
    /// rest away would be a lock per row for a field.
    fn sessions(&self) -> Vec<SessionMeta>;
    fn meta(&self, id: &str) -> Option<SessionMeta>;
    fn is_running(&self, id: &str) -> bool;
    fn program_status(&self, _id: &str) -> Vec<juancoded_vt::program_status::ProgramStatusRecord> {
        Vec::new()
    }
    fn activity(&self, id: &str) -> Option<SessionActivity>;
    fn activity_explanation(&self, _id: &str) -> Option<ActivityExplanation> {
        None
    }
    fn snapshot(&self, id: &str) -> Option<Snapshot>;
    /// The rendered screen plus `scrollback_rows` of history above it and the window
    /// title, as one read — what `GET /api/sessions/:id/screen` answers with.
    ///
    /// Defaulted for the same reason `search` is: the stand-ins the reaper's and the
    /// stuck detector's tests hold have no VT behind them at all, and "this core keeps
    /// no rendered history" is the honest answer for one of those rather than a hole a
    /// `todo!()` falls into. The default still carries the visible grid, so a caller
    /// never has to special-case it. The real registry overrides it.
    fn screen_peek(&self, id: &str, _scrollback_rows: usize) -> Option<ScreenPeek> {
        Some(ScreenPeek {
            snapshot: self.snapshot(id)?,
            history: Vec::new(),
            title: None,
        })
    }
    /// Sessions whose history mentions `query`, newest first, at most `limit`.
    ///
    /// Defaulted to nothing rather than required, unlike everything else here: the
    /// stand-ins in the reaper's and the stuck detector's tests hold sessions in a
    /// map with no store behind them, and "this core keeps no history" is the honest
    /// answer for one of those, not a hole a `todo!()` should fall into. The real
    /// registry overrides it.
    fn search(&self, _query: &str, _limit: usize) -> Vec<SearchHit> {
        Vec::new()
    }
    fn grid(&self, id: &str) -> Option<(u16, u16)>;
    /// The session's retained pty bytes, as the `attached` frame carries them.
    ///
    /// Read-only, unlike `attach`: an attach resizes the session to the caller's grid
    /// before it hands the bytes over, and a remote client that only wants to READ a
    /// session must never move the desktop's terminal to do it. Always paired with
    /// [`SessionsApi::grid`] by its callers — bytes with no width can only be replayed
    /// by guessing, and a wrong guess lands hard wraps in the wrong cells.
    fn scrollback(&self, id: &str) -> Option<String>;
    /// Which client drives the session's grid, or `None` when it is unclaimed. The
    /// wire layer needs it to tell an arriving connection what it missed.
    fn grid_owner(&self, id: &str) -> Option<ClientId>;
    /// The per-project session cap this registry enforces. On the trait rather than
    /// read back out of the environment by whoever wants it, because the two answers
    /// diverge for any tree built with a config of its own — and the number is only
    /// worth reporting if it is the one that actually prunes.
    fn retention(&self) -> usize;

    fn create(&self, req: CreateRequest) -> Result<SessionMeta, StateError>;
    /// A create under an id the caller chose. Test doubles that ignore the id fall back
    /// to [`Self::create`]; callers must use the returned meta's id.
    fn create_as(&self, _id: String, req: CreateRequest) -> Result<SessionMeta, StateError> {
        self.create(req)
    }
    fn adopt_external(&self, req: AdoptRequest) -> Result<Option<SessionMeta>, StateError>;
    fn attach(
        &self,
        id: &str,
        owner: ClientId,
        cols: u16,
        rows: u16,
    ) -> Result<Attached, StateError>;
    fn reopen_result(
        &self,
        _meta: SessionMeta,
        _owner: ClientId,
        _cols: u16,
        _rows: u16,
    ) -> Result<Attached, StateError> {
        Err(StateError::NotFound)
    }

    fn reactivate(
        &self,
        id: &str,
        owner: ClientId,
        cols: u16,
        rows: u16,
    ) -> Result<Option<Attached>, StateError>;
    /// Restart an exited session as a brand-new CLI conversation under the same
    /// juancode id. Separate from `reactivate` because it needs no resumable id and
    /// has no `Unresumable` leg: it starts the CLI instead of resuming it. Refuses a
    /// session whose pty is still up.
    fn restart_fresh(
        &self,
        id: &str,
        owner: ClientId,
        cols: u16,
        rows: u16,
    ) -> Result<Attached, StateError>;
    fn set_skip_permissions(
        &self,
        id: &str,
        skip: bool,
        owner: ClientId,
        cols: u16,
        rows: u16,
    ) -> Result<Attached, StateError>;
    /// Write the row's human-owned fields: the session's name and whether it is
    /// archived. Both optional and absent means unchanged. A title pins itself
    /// against the CLI's own OSC window title, which is the reason the call exists.
    fn set_meta(
        &self,
        id: &str,
        title: Option<&str>,
        archived: Option<bool>,
    ) -> Result<(), StateError>;
    fn input(&self, id: &str, data: &[u8]) -> Result<(), StateError>;
    /// `input` for bytes a person typed, as opposed to a write the core makes itself
    /// (a seed, a queued delivery). Tracks whether they left an unsubmitted draft.
    fn human_input(&self, id: &str, data: &[u8]) -> Result<(), StateError> {
        self.input(id, data)
    }
    /// ms-since-epoch of the last human keystroke into a draft they have not yet
    /// submitted or cleared; `None` when the composer holds no human draft.
    fn human_draft(&self, _id: &str) -> Option<i64> {
        None
    }
    /// ms-since-epoch when the human most recently submitted a draft with Enter, while
    /// waiting for the CLI to transition Idle → Busy; `None` once busy or cleared.
    fn human_submit(&self, _id: &str) -> Option<i64> {
        None
    }
    /// Whether the CLI's own transcript shows it took `text` as a prompt since `since_ms`.
    fn prompt_taken(&self, _id: &str, _text: &str, _since_ms: i64) -> bool {
        false
    }
    /// A session's pending steering messages, in delivery order. The whole list, so
    /// a consumer replaces what it holds instead of patching it.
    fn queue(&self, id: &str) -> Vec<QueuedMessage>;
    /// Queue one message. `Ok(None)` is the whitespace-only text that was not a
    /// message at all.
    fn queue_message(&self, id: &str, text: &str) -> Result<Option<QueuedMessage>, StateError>;
    /// Cancel a still-pending message; `false` when it was not in that queue.
    fn dequeue_message(&self, id: &str, message_id: &str) -> Result<bool, StateError>;
    fn resize(&self, id: &str, owner: ClientId, cols: u16, rows: u16) -> ResizeOutcome;
    /// `resize`, but taking the grid from whoever holds it instead of being denied.
    fn take_grid(&self, id: &str, owner: ClientId, cols: u16, rows: u16) -> ResizeOutcome;
    /// Drop `owner`'s claim on one session's grid; a no-op for a non-owner.
    fn release_grid(&self, id: &str, owner: ClientId);
    fn release_client(&self, owner: ClientId);
    fn kill(&self, id: &str) -> Result<(), StateError>;
    /// Forget a session: kill it, drop its row, keep its conversation from being
    /// adopted back, and reap the worktree it owned. The counterpart of `create`,
    /// and the only path that removes a worktree.
    fn delete(&self, id: &str) -> Result<Deleted, StateError>;

    /// Records one session's CLI has newly appended to its own transcript.
    ///
    /// On the trait for the same reason `flush_all` is: the only thing that polls a
    /// transcript holds an `Arc<dyn SessionsApi>` and nothing else, and a signal it
    /// cannot reach is a signal that does not arrive. It is the preferred half of
    /// activity detection — wording independent, and the only way a session whose tool
    /// call has gone quiet for minutes stays visibly busy.
    ///
    /// The caller owns the decision of what is newly appended: a backlog read out of a
    /// file written before anyone was watching is history, and must not be passed here.
    fn on_transcript(&self, id: &str, records: &[TranscriptRecord]);

    /// Fold the same batch's token usage onto `SessionMeta.usage`.
    ///
    /// Beside `on_transcript` rather than inside it, because the two disagree about the
    /// one batch that matters: history must not pulse a session busy, but it is still
    /// tokens the session spent, so the caller passes EVERY batch here and only the live
    /// ones there.
    fn fold_usage(&self, id: &str, records: &[TranscriptRecord]);

    /// Record that the CLI said something at `at_ms`. A fake with no rows ignores it.
    fn note_activity(&self, _id: &str, _at_ms: i64) {}

    /// Persist every live session's newest bytes before the process goes away.
    ///
    /// On the trait because the daemon's shutdown path only ever holds a
    /// `dyn SessionsApi`, and a flush it cannot reach is a flush that does not
    /// happen. Scrollback is written on a throttle while a session runs, so without
    /// this the last couple of seconds of every live session is lost on every exit —
    /// which stopped being acceptable the moment quitting the app started ending the
    /// daemon.
    fn flush_all(&self) -> usize;

    /// Everything the idle reaper reads about one session, in one call.
    ///
    /// On the trait for the same reason `on_transcript` and `flush_all` are: the sweep
    /// holds an `Arc<dyn SessionsApi>` and nothing else, and a signal it cannot reach
    /// is a signal that does not arrive. One call rather than a getter per signal
    /// because the reaper asks twice — once to decide, once immediately before the
    /// kill — and two assemblies that could drift apart is the bug the second ask
    /// exists to catch.
    fn reap_probe(&self, id: &str) -> Option<ReapProbe>;

    /// Flag a session dormant and broadcast the row. `false` when it already was.
    /// Called before `kill`, so the exited row carries the flag and a client can tell
    /// "slept, wake me on demand" from a crash.
    fn mark_dormant(&self, id: &str) -> bool;

    /// Persist and broadcast how a seeded create's initial prompt fared. Defaulted to
    /// a no-op for the map-backed stand-ins in tests; the registry overrides it.
    fn set_prompt_delivery(&self, _id: &str, _delivery: PromptDelivery) -> bool {
        false
    }

    /// Record the session that dispatched this one. Defaulted like the one above.
    fn set_parent_session(&self, _id: &str, _parent: &str) -> bool {
        false
    }

    /// Make `id` the successor of `predecessor`: its dispatcher and worktree move
    /// over. Defaulted like the one above.
    fn take_over(&self, _id: &str, _predecessor: &str) -> bool {
        false
    }

    /// Put a session to sleep: flag the row dormant, then kill the CLI tree.
    ///
    /// A method rather than two calls at each site, because the ORDER is the contract.
    /// Flagging after the kill leaves the exited row the pty's death finalises looking
    /// like a crash, which is the whole difference `dormant` exists to carry. Both the
    /// idle reaper and the client's own `sleepSession` frame come through here, so a
    /// session the user paused and a session the sweep judged idle leave the same row
    /// behind and neither can drift from the other.
    ///
    /// `NotRunning` for a session whose pty is already gone, rather than a flag on a
    /// dead row: dormancy promises there is a conversation to come back to, and
    /// relabelling a crashed session as asleep is a worse answer than refusing.
    fn sleep(&self, id: &str) -> Result<(), StateError> {
        if !self.is_running(id) {
            return Err(StateError::NotRunning);
        }
        self.mark_dormant(id);
        self.kill(id)
    }

    /// Broadcast a stuck-session advisory (see [`crate::stuck`]).
    ///
    /// On the trait for the same reason `reap_probe` is: the watch holds an
    /// `Arc<dyn SessionsApi>` and nothing else, and the registry owns the only bus a
    /// client is listening to. It is a *write* on a read-shaped trait and that is
    /// deliberate — it is the one thing the detector does, and everything it does is
    /// advisory: no implementation of this may kill, sleep, resize or type.
    fn publish_stuck(&self, id: &str, alert: StuckAlert);

    /// Broadcast a session's recent transcript rows for the map's live cues
    /// (juancode-m3mt.21). A no-op by default: only the registry has a bus.
    fn publish_tool_records(&self, _id: &str, _records: Vec<serde_json::Value>) {}
}

/// `ctx.resolve::<SessionsService>()` yields `Arc<dyn SessionsApi>`.
pub struct SessionsService;

impl Service for SessionsService {
    const KEY: &'static str = "sessions";
    type Api = dyn SessionsApi;
}

/// `ctx.resolve::<StoreService>()` yields `Arc<dyn SessionStore>`. The key is what
/// the registry declares in `inject`, so swapping SQLite for anything else is a
/// change at one mount site.
pub struct StoreService;

impl Service for StoreService {
    const KEY: &'static str = "store";
    type Api = dyn SessionStore;
}

/// `ctx.resolve::<ReviewStoreService>()` yields `Arc<dyn ReviewStore>` — a session's
/// staged diff comments and its last review pass.
///
/// A key of its own rather than a widening of `SessionStore`, because they are two
/// different promises. Everything behind `store` is what a session *is*, and this is
/// what somebody wrote about one. A tree can mount a registry without a review surface
/// and the frames will say so, which is the whole reason the services are keyed.
pub struct ReviewStoreService;

impl Service for ReviewStoreService {
    const KEY: &'static str = "review-store";
    type Api = dyn ReviewStore;
}

/// `ctx.resolve::<ChainStoreService>()` yields `Arc<dyn ChainStore>` — the chains and
/// their members. A key of its own for the reason `review-store` has one: it is not
/// what a session is, and a tree can mount sessions without it.
pub struct ChainStoreService;

impl Service for ChainStoreService {
    const KEY: &'static str = "chain-store";
    type Api = dyn ChainStore;
}

/// `ctx.resolve::<AnalyticsStoreService>()` yields `Arc<dyn AnalyticsStore>` — the local
/// usage events and their summaries. Keyed apart from `store` for the same reason
/// `chain-store` is: it is not what a session is.
pub struct AnalyticsStoreService;

impl Service for AnalyticsStoreService {
    const KEY: &'static str = "analytics-store";
    type Api = dyn AnalyticsStore;
}

pub struct NoteStoreService;

impl Service for NoteStoreService {
    const KEY: &'static str = "note-store";
    type Api = dyn NoteStore;
}

impl SessionsApi for SessionRegistry {
    fn subscribe(&self) -> broadcast::Receiver<SessionEvent> {
        SessionRegistry::subscribe(self)
    }

    fn ids(&self) -> Vec<String> {
        SessionRegistry::ids(self)
    }

    fn sessions(&self) -> Vec<SessionMeta> {
        SessionRegistry::sessions(self)
    }

    fn meta(&self, id: &str) -> Option<SessionMeta> {
        SessionRegistry::meta(self, id)
    }

    fn is_running(&self, id: &str) -> bool {
        SessionRegistry::is_running(self, id)
    }

    fn program_status(&self, id: &str) -> Vec<juancoded_vt::program_status::ProgramStatusRecord> {
        SessionRegistry::program_status(self, id)
    }
    fn activity(&self, id: &str) -> Option<SessionActivity> {
        SessionRegistry::activity(self, id)
    }

    fn activity_explanation(&self, id: &str) -> Option<ActivityExplanation> {
        SessionRegistry::activity_explanation(self, id)
    }

    fn snapshot(&self, id: &str) -> Option<Snapshot> {
        SessionRegistry::snapshot(self, id)
    }

    fn screen_peek(&self, id: &str, scrollback_rows: usize) -> Option<ScreenPeek> {
        SessionRegistry::peek(self, id, scrollback_rows)
    }

    fn search(&self, query: &str, limit: usize) -> Vec<SearchHit> {
        SessionRegistry::search(self, query, limit)
    }

    fn grid(&self, id: &str) -> Option<(u16, u16)> {
        SessionRegistry::grid(self, id)
    }

    fn scrollback(&self, id: &str) -> Option<String> {
        SessionRegistry::scrollback(self, id)
    }

    fn grid_owner(&self, id: &str) -> Option<ClientId> {
        SessionRegistry::grid_owner(self, id)
    }

    fn retention(&self) -> usize {
        SessionRegistry::retention(self)
    }

    fn create(&self, req: CreateRequest) -> Result<SessionMeta, StateError> {
        SessionRegistry::create(self, req)
    }

    fn create_as(&self, id: String, req: CreateRequest) -> Result<SessionMeta, StateError> {
        SessionRegistry::create_as(self, id, req)
    }

    fn adopt_external(&self, req: AdoptRequest) -> Result<Option<SessionMeta>, StateError> {
        SessionRegistry::adopt_external(self, req)
    }

    fn attach(
        &self,
        id: &str,
        owner: ClientId,
        cols: u16,
        rows: u16,
    ) -> Result<Attached, StateError> {
        SessionRegistry::attach(self, id, owner, cols, rows)
    }

    fn reopen_result(
        &self,
        meta: SessionMeta,
        owner: ClientId,
        cols: u16,
        rows: u16,
    ) -> Result<Attached, StateError> {
        SessionRegistry::reopen_result(self, meta, owner, cols, rows)
    }

    fn reactivate(
        &self,
        id: &str,
        owner: ClientId,
        cols: u16,
        rows: u16,
    ) -> Result<Option<Attached>, StateError> {
        SessionRegistry::reactivate(self, id, owner, cols, rows)
    }

    fn restart_fresh(
        &self,
        id: &str,
        owner: ClientId,
        cols: u16,
        rows: u16,
    ) -> Result<Attached, StateError> {
        SessionRegistry::restart_fresh(self, id, owner, cols, rows)
    }

    fn set_skip_permissions(
        &self,
        id: &str,
        skip: bool,
        owner: ClientId,
        cols: u16,
        rows: u16,
    ) -> Result<Attached, StateError> {
        SessionRegistry::set_skip_permissions(self, id, skip, owner, cols, rows)
    }

    fn set_meta(
        &self,
        id: &str,
        title: Option<&str>,
        archived: Option<bool>,
    ) -> Result<(), StateError> {
        SessionRegistry::set_meta(self, id, title, archived)
    }

    fn input(&self, id: &str, data: &[u8]) -> Result<(), StateError> {
        SessionRegistry::input(self, id, data)
    }

    fn human_input(&self, id: &str, data: &[u8]) -> Result<(), StateError> {
        SessionRegistry::human_input(self, id, data)
    }

    fn human_draft(&self, id: &str) -> Option<i64> {
        SessionRegistry::human_draft(self, id)
    }

    fn human_submit(&self, id: &str) -> Option<i64> {
        SessionRegistry::human_submit(self, id)
    }

    fn prompt_taken(&self, id: &str, text: &str, since_ms: i64) -> bool {
        SessionRegistry::prompt_taken(self, id, text, since_ms)
    }

    fn queue(&self, id: &str) -> Vec<QueuedMessage> {
        SessionRegistry::queue(self, id)
    }

    fn queue_message(&self, id: &str, text: &str) -> Result<Option<QueuedMessage>, StateError> {
        SessionRegistry::queue_message(self, id, text)
    }

    fn dequeue_message(&self, id: &str, message_id: &str) -> Result<bool, StateError> {
        SessionRegistry::dequeue_message(self, id, message_id)
    }

    fn resize(&self, id: &str, owner: ClientId, cols: u16, rows: u16) -> ResizeOutcome {
        SessionRegistry::resize(self, id, owner, cols, rows)
    }

    fn take_grid(&self, id: &str, owner: ClientId, cols: u16, rows: u16) -> ResizeOutcome {
        SessionRegistry::take_grid(self, id, owner, cols, rows)
    }

    fn release_grid(&self, id: &str, owner: ClientId) {
        SessionRegistry::release_grid(self, id, owner)
    }

    fn release_client(&self, owner: ClientId) {
        SessionRegistry::release_client(self, owner)
    }

    fn on_transcript(&self, id: &str, records: &[TranscriptRecord]) {
        SessionRegistry::on_transcript(self, id, records)
    }

    fn fold_usage(&self, id: &str, records: &[TranscriptRecord]) {
        SessionRegistry::fold_usage(self, id, records)
    }

    fn note_activity(&self, id: &str, at_ms: i64) {
        SessionRegistry::note_activity(self, id, at_ms)
    }

    fn flush_all(&self) -> usize {
        SessionRegistry::flush_all(self)
    }

    fn kill(&self, id: &str) -> Result<(), StateError> {
        SessionRegistry::kill(self, id)
    }

    fn delete(&self, id: &str) -> Result<Deleted, StateError> {
        SessionRegistry::delete(self, id)
    }

    fn reap_probe(&self, id: &str) -> Option<ReapProbe> {
        SessionRegistry::reap_probe(self, id)
    }

    fn mark_dormant(&self, id: &str) -> bool {
        SessionRegistry::mark_dormant(self, id)
    }

    fn set_prompt_delivery(&self, id: &str, delivery: PromptDelivery) -> bool {
        SessionRegistry::set_prompt_delivery(self, id, delivery)
    }

    fn set_parent_session(&self, id: &str, parent: &str) -> bool {
        SessionRegistry::set_parent_session(self, id, parent)
    }

    fn take_over(&self, id: &str, predecessor: &str) -> bool {
        SessionRegistry::take_over(self, id, predecessor)
    }

    fn publish_stuck(&self, id: &str, alert: StuckAlert) {
        SessionRegistry::publish_stuck(self, id, alert)
    }

    fn publish_tool_records(&self, id: &str, records: Vec<serde_json::Value>) {
        SessionRegistry::publish_tool_records(self, id, records)
    }
}

/// Hand a store to the registry as an `Arc<dyn SessionStore>` without the mount site
/// naming the concrete type.
pub fn as_store(store: Arc<dyn SessionStore>) -> Arc<dyn SessionStore> {
    store
}
