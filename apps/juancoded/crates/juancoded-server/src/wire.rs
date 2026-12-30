//! Client → server and server → client frames, mirroring `WireProtocol.swift`.
//!
//! Two rules are load-bearing:
//!   1. An unrecognised `type` degrades to `Unknown` instead of failing the decode
//!      (juancode-tgc) — a newer client must not be able to kill the connection.
//!   2. `serverInfo` goes out first on every connection, and its capability list is
//!      honest about what this core implements. A narrower core is a supported
//!      configuration precisely because clients feature-detect off this.

use std::sync::Arc;

use serde::Deserialize;
use serde_json::{json, Value};

use juancoded_cordis::contribution::{ActivationOutcome, Snapshot as ContributionSnapshot};
use juancoded_cordis::services::queue::{Content, ItemState, Occurrence, QueueSnapshot};
use juancoded_core::chain::{Chain, ChainMemberKind, Handoff};
use juancoded_core::changes::ChangeStat;
use juancoded_core::heavy::HeavyQueueSnapshot;
use juancoded_core::model::{SessionActivity, SessionMeta};
use juancoded_core::note::{valid_date, Note, NoteFields, NoteState};
use juancoded_core::pr::{TrackNotification, TrackedPr};
use juancoded_core::review::{DiffComment, ReviewResult};
use juancoded_persistence::note_store::NoteSearch;
use juancoded_persistence::SearchHit;
use juancoded_state::{ClientId, StuckAlert};
use juancoded_vt::wire::RowUpdate;

use crate::identity::DaemonIdentity;

pub const PROTOCOL_VERSION: u32 = 1;

/// What the Rust core implements today, and nothing more. Deliberately shorter than
/// the Swift core's list only in that it is longer: `trackedPrs` was the last name the
/// Swift core had and this one did not, so what remains withheld is `contributions`,
/// which no core advertises. Clients feature-detect off this, so a name here that the
/// core does not answer is worse than an omission — it turns a hidden button into a
/// broken one.
///
/// `queue` is advertised now on exactly the terms it was withheld on. It was absent
/// while every frame decoded and every snapshot went out but nothing typed a queued
/// message into a pty, because a client switching its send button on off the capability
/// would have watched messages pile up forever. Delivery landed with the claim
/// boundary, so the button now does what it says.
///
/// `queueEdit` is separate from `queue` rather than folded into it, because the two are
/// not the same promise. `queue` says messages can be queued and will be typed, which
/// the Swift core also does; `queueEdit` says every occurrence has an id that survives
/// being rewritten, which needs the addressable queue and which the Swift core has no
/// frame for. Folding it in would make an otherwise conformant core a liar.
///
/// `contributions` is still withheld, and for its own reason rather than by
/// association. The daemon side is complete: descriptors register, snapshots go out on
/// subscribe and on every revision, and activations round-trip to the owning plugin.
/// What does not exist yet is a client that renders a descriptor, and advertising the
/// capability before one does would promise chrome nothing draws.
///
/// `reaper` says this core puts idle sessions to sleep on its own and will honour a
/// client's idle window and never-sleep set. It is advertised because both halves are
/// real: the sweep runs in the daemon, and the two frames its gate names change what
/// the sweep does. A client that does not know them still gets a reaper — at the
/// daemon's own boot defaults — which is the honest shape: the capability is about the
/// frames, not about whether anything sleeps.
///
/// `sessionList` and `sessionDelete` are the pair protocol v1 went without, and they
/// are two capabilities rather than one because they are two promises. `sessionList`
/// says a client can ask what this core holds and be told all of it, which is what
/// turns the desktop's `juancode-rust.db` from a running tally of what happened to
/// arrive over the wire into a cache of the daemon's own store: without it a fresh
/// client is never told about the 379 sessions the daemon has, so the sidebar starts
/// empty and fills in only as sessions are touched (juancode-75c5). `sessionDelete`
/// says a client can make a session stop existing — the pty, the row, the
/// conversation's adoptability and the worktree — which `kill` never did and could
/// not, because a killed session is still a row to attach to (juancode-lxe3).
///
/// Both are advertised on the same terms every other name here is: the frames answer,
/// and the delete really does all four things. `sessionDelete` in particular is the
/// kind of capability that must not be advertised early — a client that switches its
/// delete button on and gets a row dropped locally while the daemon keeps its own is
/// worse off than one whose button was greyed out.
///
/// `sessionSleep` says a client can put a session to sleep on purpose and have the
/// daemon's own row say so. It is the frame the desktop's global pause was missing: with
/// no way to ask, pause degraded to a plain `kill` plus a `dormant` flag written onto
/// the DESKTOP's mirror row, so this core could not tell five agents somebody paused
/// from five somebody ended. Every consumer of that row read a kill — the reaper, the
/// rehydrate this daemon does at boot, and any liveness accounting after it — which is
/// how "pause everything and walk away" came back as five dead sessions (juancode-nizo).
/// Advertised because the frame does the whole thing: the row goes dormant BEFORE the
/// pty dies, it is persisted, and `reactivate` clears it.
///
/// `restartFresh` says a client can restart an exited session as a brand-new CLI
/// conversation without losing the pane it is bound to. It is not `reactivate` with a
/// flag: a revive hands the CLI `--resume <id>` and refuses a session that never wrote
/// one, and the case this serves IS that refusal — a codex or opencode session that
/// ended before its id landed had nothing but a dead replay-only pane. Advertised
/// because the frame does the whole thing: a pinned-id provider gets a fresh pin, the
/// juancode id and its row do not move, the abandoned conversation's scrollback goes
/// with it, and a session whose pty is still up is refused rather than restarted.
///
/// `editor` and `terminal` say a client can open a non-agent pty beside its sessions
/// and drive it over the frames it already speaks. Two capabilities rather than one
/// because they are two frames and a core may honestly have either: `editor` is the
/// nvim pane and terminal click-to-open, `terminal` is the shell pane, and only the
/// latter carries a `requestId` for the client to correlate on. Both were withheld
/// while the frames did not exist, which is why the panes simply vanished under
/// `JUANCODE_CORE=rust` instead of failing — the desktop had feature-detected them
/// away, which is the system working (juancode-gwxh).
///
/// They are advertised on the same terms as everything else here: the pty is real, it
/// is addressable by id over `input` / `resize` / `kill`, its bytes come back as
/// `output` under that id, and killing it produces an `exit`. What an ephemeral pty
/// deliberately is NOT is a session — no row, no store, no `listSessions`, no reaper —
/// and no capability here claims otherwise.
///
/// `trackedPrs` says a client can hand this core a pull request to watch and get the
/// whole watch list back, replaced wholesale, whenever it moves. It is the surface that
/// simply disappeared under `JUANCODE_CORE=rust`: no shepherd session, no watch list,
/// and the Oracle relay's tracked-PR path talking to nothing (juancode-4lnv). Advertised
/// because the frames do the whole job rather than the list half of it — tracking spawns
/// the agent that works the PR and seeds it with the fix-or-escalate contract, a poll
/// loop diffs the PR's `gh` activity and types the fixes into that session, and the
/// changes it will not make on its own come back as `trackNotification`. A core that
/// advertised this with only the list behind it would give a client a Track button that
/// files a row and watches nothing.
///
/// `globalPause` says a client that is not the desktop can sleep every live agent at
/// once and bring back exactly that set. It is the half of juancode-nizo that only the
/// Swift endpoint could serve: the frames existed, but a `JUANCODE_CORE=rust` client
/// reached them through `CoreProxyServer`, so a phone talking to a headless juancoded —
/// which is the whole reason to pause everything, since you are walking away from the
/// Mac — had no pause at all (juancode-uchf).
///
/// Advertised because the set is real and so is what it leaves out: `pauseAll` records
/// the sessions it slept BEFORE a single pty dies and each one then actually exits, so
/// the RAM comes back; a session that ended on its own is not in the set and a play
/// never resurrects it; and `resumeAll` clears the set before it revives anything, so a
/// revival that fails leaves a clickable sleeping row rather than a pause that never
/// lifts. A core that advertised this over a flag flip would give a client a pause
/// button that frees nothing.
///
/// `sessionEdit` says a client can write the two fields of a session row that belong
/// to the person using it — its name and whether it is archived — and have this
/// daemon's own row say so. Without it a rename under `JUANCODE_CORE=rust` went no
/// further than the desktop's mirror, and the desktop's mirror is a cache: the next
/// `sessionMeta` this core broadcast replaced the row, and the boot backfill replaced
/// the whole list, so a new name held for as long as it took the CLI to repaint its
/// window title and an archived session came back unarchived on the next launch
/// (juancode-0yao). Advertised because the frame does the whole thing: the row is
/// written here, persisted, pinned against `adopt_osc_title`, and broadcast.
///
/// `sessionSearch` says a client can ask this core what its own history mentions and
/// be answered from every session it holds. It is the half of search that only the
/// daemon can serve: the desktop's mirror learns a session's bytes by attaching to it,
/// so a search there answers for the sessions that Mac happens to have clicked and
/// title-only for every other one — every dispatched session, and everything older
/// than the switch to this core (juancode-rz4c). Measured on the real store the day it
/// landed: 857 sessions, of which the desktop's mirror held text for 508 and this one
/// answers for 765.
///
/// Advertised because the frame answers over the whole store rather than the part of
/// it the asking client has seen, and a client that does not know the frame keeps
/// exactly the search it already had.
///
/// `transcript` is advertised on the same terms `queue` finally was: the promise is
/// about what this core answers, and it answers all of it. A session's transcript is
/// bound to its CLI's own store, read forward as the session works, kept across a
/// restart, and replayed from the beginning of what is kept on `subscribeTranscript`.
/// It is not the `contributions` case — there is no button to draw here and no chrome
/// to promise, only records a client either asks for or does not. A client that does
/// not know the frame never sends the subscribe and never sees one.
/// How many hits a `searchSessions` with no `limit` comes back with. A screenful of
/// the search sheet, and the same number the desktop's own mirror search asks for.
pub const DEFAULT_SEARCH_LIMIT: usize = 50;

pub const CAPABILITIES: &[&str] = &[
    "programStatus",
    "inputAck",
    "resizeAck",
    "screen",
    "adoptExternal",
    "sessionMeta",
    "gridOwner",
    "queue",
    "isolateWorktree",
    "queueEdit",
    "transcript",
    "reaper",
    "sessionSleep",
    "sessionEdit",
    "globalPause",
    "reopenResult",
    "restartFresh",
    "editor",
    "terminal",
    "trackedPrs",
    // Both only ever advertised once the flag actually reaches the CLI's argv: a
    // capability a client trusts and the core drops is worse than one it never had.
    "spawnModel",
    "spawnPreset",
    "stuck",
    // Server-to-client only, like `stuck`: the map's live cues follow it instead of
    // polling `/messages` (juancode-m3mt.21).
    "toolRecords",
    "sessionList",
    "sessionDelete",
    "sessionSearch",
    // The remote surface's keystrokes (juancode-uigs): advertised because the frame
    // resolves the whole vocabulary and writes it raw, so a client that switches its
    // Esc button on gets an Esc and not the word.
    "namedKeys",
    // Advertised separately from `trackedPrs` because a core can watch PRs perfectly
    // well and still have no way to put the watch into a session that already exists,
    // and a client that could not tell the two apart offered the track-in-this-session
    // menu item on every core advertising `trackedPrs` and failed on the click
    // (juancode-jlhz). No quoted strings in here: the drift test reads this array's
    // capability names with a regex over its string literals.
    "trackPrInSession",
    // The webhook fast path (juancode-rnx6). Advertised because the frame is what the
    // desktop relay needs to see before it will serve `/api/pr-webhook` at all: without
    // it the relay answers 501 and the poll stays this core's only update path.
    "prWebhook",
    // The global `heavy` slot queue (juancode-52e8.14.3). Advertised because the whole
    // of it answers here: the line is read from the shared registry, pushed on every
    // change rather than polled, reorderable by a priority rewrite the waiting wrapper
    // picks up on its own, and widenable by a config write that preserves every rule
    // beside it. It moved out of the desktop for the reason every port in this epic
    // has: the queue is machine state that outlives an app launch, and a Mac you have
    // walked away from is exactly when you want to know what is holding the slot.
    "heavyQueue",
    // The git working tree (juancode-52e8.14.5). Advertised because the whole surface
    // answers here: the diff, the branch state, the worktree listing and a file's
    // contents over HTTP, and the four writes — commit, push, discard, draft a message
    // — as frames, so a refusal names a reason and a discard is ordered against the
    // session's other traffic rather than racing it. The Swift core kept this for
    // itself, which meant the answer only existed on the Mac the app was running on.
    "changes",
    // The GitHub data layer and the review surface (juancode-52e8.14.6). Advertised
    // because all of it answers here now — the PR list with its triage and order, the
    // conversation, the merged timeline, the parsed Actions log, and a review pass over
    // a session's working tree with the staged comments it was steered by. A core
    // without it is a core whose GitHub panel would have to shell out to `gh` from
    // whichever machine the app happens to be on, which is exactly what the phone
    // console cannot do.
    "github",
    // Chains (juancode-dbo.1): named groups of sessions, tracked PRs and tickets.
    // Advertised because the whole book answers here: kept across a restart, one chain
    // per item enforced by the store, and every change pushed to every subscriber.
    "chains",
    // Shared, persisted session attention inbox (juancode-01n).
    "attention",
    // Chain auto-join: `create.fromSessionId` and `trackPr.fromSessionId` are read, and
    // the new session or watch joins that session's chain. Separate from `chains`
    // because a core can keep the book and still drop the hint, and a dispatcher has
    // to know whether to tag the session itself.
    "chainInherit",
    // Chain auto-close (juancode-dbo.9). Advertised because `setChainMember.done` is
    // honoured: a ticket reported done counts as finished, and a chain closes itself
    // when its last unfinished member finishes. A core without it drops `done`, and the
    // ticket then reads as live forever, which keeps the chain open rather than closing
    // it on a guess.
    "chainAutoClose",
    "chainHandoffs",
    // `subscribeHandoffs.preview` and `fetchHandoffs` (juancode-vyae.1): a preview
    // snapshot holds only open chains' handoffs with summaries cut to
    // HANDOFF_PREVIEW_CHARS; the rest is fetched on demand.
    "handoffPreview",
    // Nested chains (juancode-8oa5.9): `setChainParent` is honoured, a chain carries
    // `parent`, and a sub-orchestrator dispatch gets a chain nested under its source's.
    "chainParent",
    // A chain carries `epic`, and `create.epic` with role `orchestrator` sets it on the
    // chain that dispatch starts (juancode-gxoe.1).
    "chainEpic",
    // Chains as a workspace (juancode-lrb3.1): a chain carries `pinnedAt` and `brief`,
    // and `setChainPinned`, `setChainBrief` and `renameChain` are honoured.
    "chainWorkspace",
    // `setChainEpic` (juancode-hd99.8): an orchestrator links the epic it created to
    // its own chain after a goal-based start.
    "chainEpicSet",
    "workspaceCheckout",
    // `hostInfo` (juancode-5gf0.6): which provider CLIs resolve on this Mac and its home,
    // so a client driving it from another Mac offers this Mac's choices, not its own.
    "hostInfo",
    // The standalone note store: `subscribeNotes`, `getNote`, `searchNotes`, `createNote`,
    // `updateNote`, chain members of kind `note`, and `subscribeChains.noteMembers`.
    // Not a chain's notes log, which the sidecar keeps.
    "notes",
];

/// One queued occurrence on the wire.
///
/// `content` is flattened rather than nested, so a client reads `kind` and then `text`
/// or `label` without walking into a sub-object; the Swift core's `QueuedMessage` was
/// exactly `{ id, text, createdAt }` and a text occurrence is still a superset of it.
///
/// `state` is here because it is the difference between a row a client may still offer
/// an edit on and one whose text is already in the agent's box. A client that drew both
/// the same way would show an edit button that can only answer `queue-item-not-found`.
fn queue_item(item: &Occurrence) -> Value {
    let mut v = json!({
        "id": item.id,
        "source": item.source,
        "createdAt": item.created_at,
        "state": match item.state {
            ItemState::Pending => "pending",
            ItemState::InFlight => "inFlight",
        },
    });
    match &item.content {
        Content::Text { text } => {
            v["kind"] = json!("text");
            v["text"] = json!(text);
        }
        Content::Keys { label, bytes } => {
            v["kind"] = json!("keys");
            v["label"] = json!(label);
            // The bytes themselves stay off the wire. A client renders the label and
            // addresses the id; nothing it can do with a control sequence is a thing it
            // should be doing, and an edit of one is refused as `queue-item-not-text`.
            v["bytes"] = json!(bytes.len());
        }
    }
    v
}

/// How a connection's arbitration id is spelled on the wire. A client only ever
/// compares it: to the `clientId` its own handshake gave it, so it can tell "somebody
/// drives this grid" from "I do". The number behind it is the registry's own token,
/// and it means nothing outside one daemon's lifetime.
pub fn client_token(client: ClientId) -> String {
    format!("client-{client}")
}

#[derive(Debug, Clone, PartialEq)]
pub enum ClientMessage {
    Create {
        provider: String,
        cwd: String,
        cols: Option<u16>,
        rows: Option<u16>,
        initial_input: Option<String>,
        skip_permissions: Option<bool>,
        /// Pin the CLI to one model for this spawn. Absent and empty are the same
        /// thing — the CLI's own default — so a client that always sends the key does
        /// not get a bare `--model` with nothing behind it.
        model: Option<String>,
        /// Name a per-spawn instruction set the core resolves against its own preset
        /// directory. Absent and empty are the same thing; a name the core cannot
        /// resolve is answered with `error` rather than dropped.
        preset: Option<String>,
        /// Spawn in a fresh git worktree off `cwd` rather than in `cwd`. Absent and
        /// `false` are the same thing; `true` is a promise, so a core that cannot
        /// keep it answers `error` rather than starting in the shared tree.
        isolate_worktree: Option<bool>,
        /// What to call the tree `isolate_worktree` asks for: `<repo>-worktrees/<name>`
        /// on branch `juancode/<name>`. Absent means the core names it after the
        /// session, which is what a client that has no opinion gets. A client has one
        /// when the name carries meaning — the desktop's fan-out cuts `<stem>-a`,
        /// `<stem>-b`, … so one question's parallel answers are one family on disk and
        /// in `git branch`. Ignored without `isolate_worktree`.
        worktree_name: Option<String>,
        workspace_checkout: Option<juancoded_core::worktree::WorkspaceCheckout>,
        /// Yes to `worktreeReclaimConfirm`: take the repo's oldest slot even though
        /// its session was updated today, deleting that session.
        reclaim_slot: Option<bool>,
        dispatch_id: Option<String>,
        /// The session that asked for this one — the Oracle a dispatch came from.
        /// Read once, at creation: the new session joins whatever chain that session
        /// is in, and is an ordinary member from then on. Absent, unknown, or in no
        /// chain all leave it untagged, which is also what a core without
        /// `chainInherit` does with it.
        from_session_id: Option<String>,
        /// The new session's role label in the chain it joins (juancode-8oa5.7), e.g.
        /// `implementer`. Only read with a dispatch or `fromSessionId`; a blank or
        /// over-long label reads as none.
        role: Option<String>,
        /// The beads epic a Start-loop orchestrator drives (juancode-gxoe.1): set on
        /// the chain its dispatch starts or nests. Ignored for any other role.
        epic: Option<String>,
        /// The ticket id this session works (e.g. `p-1.2`), recorded on its
        /// session chain member so the Tickets tab links directly to it. Ignored for
        /// `orchestrator` (whose ticket is the chain's `epic`).
        ticket: Option<String>,
        /// The session this one takes over from (a context-rollover handoff): the
        /// new session inherits its dispatcher, its chain role and the worktree it
        /// is continuing in, so deleting the predecessor neither orphans the new one
        /// in its chain nor gives away the checkout it is working in.
        successor_of: Option<String>,
    },
    /// Join a session's byte stream and fetch its replay seed. Passing `cols == 0`
    /// or `rows == 0` (typically `0x0`) attaches without resizing the pty or claiming
    /// grid ownership.
    Attach {
        session_id: String,
        cols: u16,
        rows: u16,
    },
    /// Explicitly reclaim a conversation retained after closing its session.
    ReopenResult {
        session_id: String,
        cols: u16,
        rows: u16,
    },
    /// Revive a session whose pty is gone. Distinct from `attach`, which only ever
    /// reads: only a reactivate can answer `unresumable`.
    Reactivate {
        session_id: String,
        cols: u16,
        rows: u16,
    },
    /// Restart an exited session as a brand-new CLI conversation under the same
    /// juancode id, answering `attached` for the id the client already knows.
    ///
    /// Not a flag on `reactivate`, and not only because of ADDITIVE_FIELDS: the two
    /// answer differently. A revive needs a conversation to resume and says
    /// `unresumable` when there is none; this needs nothing and has no such leg,
    /// which is the entire reason it exists — the session a revive gives up on is the
    /// one worth restarting. A live session is answered `error` rather than
    /// restarted, because a restart throws a conversation away.
    RestartFresh {
        session_id: String,
        cols: u16,
        rows: u16,
    },
    /// Take over a conversation started outside juancode, by its own CLI id.
    AdoptExternal {
        provider: String,
        cli_session_id: String,
        cwd: String,
        start_ms: i64,
        cols: u16,
        rows: u16,
    },
    /// Change a live session's permission mode, restarting the CLI in place.
    SetSkipPermissions {
        session_id: String,
        skip_permissions: bool,
        cols: u16,
        rows: u16,
    },
    Input {
        session_id: String,
        data: String,
        seq: Option<i64>,
    },
    /// Named control keys for a pty — Esc, Ctrl-C, an arrow (juancode-uigs). The
    /// names are resolved to bytes by [`crate::named_key`] and written to the pty RAW,
    /// never through bracketed paste: that wrapper is what makes `input` literal, and
    /// is exactly why a remote client could not send a keystroke before this.
    ///
    /// Its own frame rather than a flag on `input`, because a core that ignored such a
    /// flag would TYPE "Escape" into the agent's prompt box while answering exactly as
    /// it would have for a real keystroke. `seq` acks like `input`'s does.
    Key {
        session_id: String,
        keys: Vec<String>,
        seq: Option<i64>,
    },
    Resize {
        session_id: String,
        cols: u16,
        rows: u16,
        seq: Option<i64>,
        /// Take the grid from whoever holds it rather than be denied: the client the
        /// user is driving right now (the phone on open, foreground or a keystroke;
        /// the Mac on its own layout or input) sizes the pty. Absent is the old
        /// first-claim rule, so a client that never sends it behaves as before.
        take: bool,
    },
    /// Give up this connection's claim on one session's grid (the phone going to the
    /// background or leaving the session), so the client it took it from can claim it
    /// back without waiting for this socket to close. A no-op when not the owner.
    ReleaseGrid {
        session_id: String,
    },
    Kill {
        session_id: String,
    },
    /// Open the user's editor on one file, as a pty of its own.
    ///
    /// `cwd` is a confinement, not a hint: the file is resolved against it and refused
    /// if it lands outside, because the path comes from a client and the editor runs
    /// as whoever runs the daemon.
    ///
    /// Answered with `editorReady { editorId }`, and that id is the handle for
    /// everything after: `input`, `resize`, `kill`, and the `output` / `exit` frames
    /// that come back under it. No `requestId`, unlike `openTerminal` — the desktop
    /// opens one editor pane at a time and the Swift core never carried one, so adding
    /// it here would be this core inventing a field the spec does not have.
    OpenEditor {
        cwd: String,
        file: String,
        /// 1-based; the editor opens with its cursor there (`+N`) when it takes one.
        line: Option<u32>,
        cols: u16,
        rows: u16,
    },
    /// Open an interactive shell in `cwd`, as a pty of its own.
    ///
    /// `requestId` is required and echoed back verbatim in `terminalReady`. It is the
    /// whole reason that frame is shaped differently from `editorReady`: a client can
    /// have several opens in flight — a tab strip opening three shells, a phone and a
    /// desktop on one daemon — and `terminalReady { terminalId }` alone gives it no way
    /// to say which of its pending panes the id belongs to.
    OpenTerminal {
        cwd: String,
        cols: u16,
        rows: u16,
        request_id: String,
    },
    /// Put a session to sleep: flag its row dormant, then kill the CLI tree. The
    /// pty's ~300MB comes back and the row stays a conversation to return to.
    ///
    /// Not a flag on `kill`, and the ADDITIVE_FIELDS rule is why: a core that did not
    /// know the flag would answer the frame by killing the session and leaving a row
    /// that reads as a crash — the exact failure this frame exists to end. A type of
    /// its own is ignored whole, and a client that feature-detects `sessionSleep` can
    /// see the silence and fall back to a kill it knows is one.
    ///
    /// No reply, for the same reason `setReaperPolicy` has none: the effect IS the
    /// `sessionMeta` carrying `dormant: true` and the `exit` that follows it, in that
    /// order. Waking it up is `reactivate`, which every path that respawns a pty
    /// already clears the flag through; a `wakeSession` beside it would be a second
    /// spelling of one operation.
    SleepSession {
        session_id: String,
    },
    /// Sleep every live agent session at once and record the set, so a later
    /// [`Self::ResumeAll`] revives exactly it.
    ///
    /// No reply of its own, for the reason `sleepSession` has none: the effect IS the
    /// [`ServerMessage::PauseState`] carrying the new set, followed by each slept
    /// session's `sessionMeta` (`dormant: true`) and `exit`, in that order. The set
    /// lands before a single pty dies, so a client is never told about a kill it has no
    /// record of a pause for.
    ///
    /// Two rows are deliberately left out: one already asleep, which is the user's own
    /// sleep and not this pause's to wake, and one that exited on its own, which a play
    /// must never resurrect. Editor and shell panes are left running — they hold no
    /// conversation to resume, so sleeping one loses the buffer.
    PauseAll,
    /// Revive exactly the set the last [`Self::PauseAll`] recorded, then clear it.
    ///
    /// Read-and-clear in one step, and the clear is published first: a pause landing
    /// mid-play cannot have its set half-consumed, and a revival that fails leaves a
    /// sleeping row somebody can click rather than a pause that never lifts. A session
    /// in the set that came back on its own meanwhile is skipped, and one that is not in
    /// the set is never woken.
    ///
    /// Not spelled `wakeAll` beside a `sleepAll`, because the per-session halves are
    /// already `sleepSession` and `reactivate`.
    ResumeAll,
    /// Write the two fields of a session's row that belong to the person using it:
    /// its name and whether it is archived. A patch, not a replacement — an absent
    /// field is left alone, so a rename sheet does not have to send back an archive
    /// flag it never asked about, and a blank title is not a rename and is ignored.
    ///
    /// One frame for both, and not two, because they are the same statement: this row
    /// is mine to arrange. They are also the two fields with no other writer — every
    /// other field on the row is derived by this core, and the derivations are what
    /// this frame has to win against.
    ///
    /// Setting the title PINS it. That is the load-bearing half, not the write: the
    /// desktop already wrote the new name into its own mirror and it still lost,
    /// because a CLI repaints its OSC 0/2 window title several times a turn and this
    /// core adopted every one of them and broadcast the row (juancode-0yao). A frame
    /// that only set the title would be walked over by the same escape a second later.
    ///
    /// No reply, for the same reason `sleepSession` has none: the effect IS the
    /// `sessionMeta` carrying the new row, which every connection hears including this
    /// one. A session this core does not hold is answered with `error` — a rename that
    /// went nowhere must not look like one that landed.
    ///
    /// `parentSessionId` re-points the session waiting on this one: the sidecar sends
    /// it when a session subscribes to another, so the sidebar nests a delegate under
    /// whoever follows it rather than a dispatcher that handed it on (juancode-1fgy).
    /// A parent that would close a loop, or that this core does not hold, is refused.
    SetMeta {
        session_id: String,
        title: Option<String>,
        archived: Option<bool>,
        parent_session_id: Option<String>,
    },
    /// What this core holds, all of it, once. Not a subscription: `created`,
    /// `sessionMeta`, `exit` and `sessionDeleted` are the deltas, so a client asks
    /// this on the handshake and keeps up from the broadcasts afterwards.
    ListSessions,
    /// Forget a session: kill its pty, drop its row, keep its conversation from
    /// being adopted back, and reap the worktree it owned.
    ///
    /// Not a flag on `kill`, and the ADDITIVE_FIELDS rule is why: a core that did not
    /// know the flag would answer the frame by killing the session and keeping the
    /// row, which is a different operation from the one the client asked for. A type
    /// of its own is ignored whole, and the client can see the silence.
    DeleteSession {
        session_id: String,
    },
    SubscribeScreen {
        session_id: String,
    },
    UnsubscribeScreen {
        session_id: String,
    },
    /// Watch a session's steering queue: the complete ordered list now, and again
    /// after every change, until `unsubscribeQueue` or the socket closes.
    SubscribeQueue {
        session_id: String,
    },
    UnsubscribeQueue {
        session_id: String,
    },
    QueueMessage {
        session_id: String,
        text: String,
    },
    /// Replace a still-pending message's text in place, addressed by the id its
    /// snapshot gave it. Not a cancel-and-requeue: the occurrence keeps its id, its
    /// position in delivery order and the surface it arrived from, so editing the third
    /// message in a queue does not send it to the back of one nobody asked to reorder.
    EditQueued {
        session_id: String,
        message_id: String,
        text: String,
    },
    /// Watch a session's structured transcript: the history that is kept now, and
    /// every record the seam reads afterwards, until `unsubscribeTranscript` or the
    /// socket closes.
    ///
    /// The second data plane, beside the pty bytes. `attached.scrollback` is unchanged
    /// and stays the thing a pane repaints from; this is the typed record of what the
    /// agent did — turn boundaries, reasoning, tool calls and what each step cost —
    /// which is a shape no amount of scraping the grid recovers.
    SubscribeTranscript {
        session_id: String,
    },
    UnsubscribeTranscript {
        session_id: String,
    },
    /// Watch the tracked-PR list: the whole watch list now, and the whole list again
    /// whenever it changes, until the socket closes.
    ///
    /// One subscribe per connection, and no `unsubscribeTrackedPrs` in protocol v1 — the
    /// list is one small snapshot per change for the whole daemon, not a per-session
    /// stream, so there is nothing a client would need to turn off short of closing.
    SubscribeTrackedPrs,
    /// Start watching a pull request: spawn the agent that will work it, seed it with
    /// the PR context and the fix-or-escalate contract, and start polling.
    ///
    /// `cwd` is the REPO, not a worktree: it is half the identity of a watch (with the
    /// PR number), and the agent's own tree is this core's business rather than the
    /// client's. `pr` is the PR row the client is already holding; only the four fields
    /// a watch is made of are read off it, so a client sending the whole `gh` row is
    /// neither wrong nor charged for it.
    ///
    /// Answered by the new `trackedPrs` list rather than by a reply of its own, and
    /// answered on the bus so every subscriber hears it: two clients looking at one
    /// daemon must not disagree about what is being watched. A PR already tracked is a
    /// no-op — the watch that exists is the one that was asked for — and a no-op
    /// publishes nothing, so the client's list is already right.
    TrackPr {
        cwd: String,
        pr: TrackPrInput,
        /// The session the PR was tracked from, whose chain the watch joins. Not the
        /// tracker: this frame still spawns one. An optional field rather than a frame
        /// of its own because dropping it is a defensible default — the PR is tracked
        /// exactly as asked, just untagged — and `chainInherit` says whether it is read.
        from_session_id: Option<String>,
    },
    /// Track `pr` in a session that already exists, instead of spawning one for it.
    /// The session the user is sitting in is typically the one whose branch opened the
    /// PR, so it holds the context a spawned tracker would have to rebuild, and it is
    /// the one a second tracker would be racing to the same branch.
    ///
    /// A frame of its own rather than an optional `sessionId` on `trackPr`, and for the
    /// reason ADDITIVE_FIELDS gives: a core that dropped the field would not do nothing,
    /// it would spawn a SECOND agent on its own worktree for a PR the user asked one
    /// conversation to watch, and two agents committing to one branch is worse than no
    /// watch at all. An unknown TYPE is ignored whole, so an old core answers this with
    /// the silence the client can see (juancode-jlhz). Same choice, same reason, as
    /// `restartFresh` over a `fresh` flag on `reactivate`.
    ///
    /// The PR joins the chain that session is in, if it is in one (`chainInherit`): the
    /// session it is tracked in is, by construction, the session it was tracked from.
    ///
    /// Answered by the list, like `trackPr`. A session this core does not hold, one that
    /// cannot be brought back up, and one that already drives another tracked PR are all
    /// refusals, and a refusal publishes nothing: the client's track times out rather
    /// than being answered by a watch it did not ask for.
    TrackPrInSession {
        cwd: String,
        pr: TrackPrInput,
        session_id: String,
    },
    /// A GitHub webhook said something happened to PR `number` in repo `repo`
    /// (`owner/name`): refresh every watch it matches, sooner than the poll would.
    ///
    /// A TRIGGER, not a payload. The event body never crosses this wire and nothing in
    /// it is stored: the core re-reads the PR through `gh` on its ordinary
    /// classify-inject-notify path, so the most a frame can do is ask for a fetch. The
    /// HMAC that says GitHub really sent it is checked in the sidecar, before anything
    /// reaches a socket, and the desktop's relay is what turns its
    /// `POST /api/pr-webhook` into this frame — this core serves no HTTP of its own.
    ///
    /// Answered by the `trackedPrs` list if the refresh moves it, and by nothing at all
    /// if it does not: a repo and number no watch matches is an ordinary no-op, because
    /// a webhook fires for every PR in a repo and a core watches a handful.
    PrWebhook {
        repo: String,
        number: i64,
    },
    /// Stop watching the PR whose `TrackedPr::key` is `tracked_id`. The agent's session
    /// is left alone: the watch is over, the conversation is not.
    UntrackPr {
        tracked_id: String,
    },
    /// Dismiss a surfaced decision once the human has dealt with it. Addressed by the
    /// notification's own id, because a PR can have several open at once and "the
    /// latest" is not something two clients would agree on.
    ResolveTrackNotification {
        tracked_id: String,
        notification_id: String,
    },
    /// Full replacement inbox snapshots; acknowledgement never sends provider input.
    SubscribeAttention,
    AcknowledgeAttention {
        id: String,
        request_id: Option<String>,
    },
    /// Watch the chains: the whole book now (`chains`), then each chain whole again
    /// (`chain`) or its slug (`chainRemoved`) whenever it moves, until the socket
    /// closes. One subscribe per connection, like `subscribeTrackedPrs`.
    /// `note_members`: this client can read a chain member of kind `note`.
    SubscribeChains {
        note_members: bool,
    },
    /// The standalone notes (capability `notes`), not a chain's notes log: every note
    /// now (`notes`), then each one whole (`note`) as it changes.
    SubscribeNotes,
    GetNote {
        id: String,
        request_id: Option<String>,
    },
    SearchNotes {
        search: NoteSearch,
        request_id: Option<String>,
    },
    CreateNote {
        fields: NoteFields,
        request_id: Option<String>,
    },
    /// Full replacement of the mutable fields at base `revision`.
    UpdateNote {
        id: String,
        revision: i64,
        fields: NoteFields,
        request_id: Option<String>,
    },
    /// A note frame with a bad or missing `field`. Kept rather than failed, so the
    /// refusal reaches the asker as its own `noteResult`.
    InvalidNote {
        op: &'static str,
        field: &'static str,
        request_id: Option<String>,
    },
    /// Create an empty active chain. Every chain mutation is answered by a
    /// `chainResult` to the asker (with `requestId` echoed when one was sent), and by
    /// the `chain` frames on the change stream to every subscriber.
    CreateChain {
        slug: String,
        name: Option<String>,
        request_id: Option<String>,
    },
    /// Mark a chain inactive. Its members stay; a no-op on a closed chain.
    CloseChain {
        slug: String,
        request_id: Option<String>,
    },
    /// Mark a chain active again. A no-op on an active chain.
    ReopenChain {
        slug: String,
        request_id: Option<String>,
    },
    /// Delete a chain, untagging its members.
    DeleteChain {
        slug: String,
        request_id: Option<String>,
    },
    /// Nest chain `slug` under chain `parent`, or lift it to the top when `parent` is
    /// absent or null. A cycle is refused (`chain-parent-cycle`).
    SetChainParent {
        slug: String,
        parent: Option<String>,
        request_id: Option<String>,
    },
    /// Pin chain `slug` at `pinnedAt` (epoch ms, which orders the Pinned section), or
    /// unpin it when `pinnedAt` is absent or null (juancode-lrb3.1).
    SetChainPinned {
        slug: String,
        pinned_at: Option<i64>,
        request_id: Option<String>,
    },
    /// Set chain `slug`'s brief; absent, null or blank clears it. Over 1200 chars is
    /// refused (`chain-brief-invalid`).
    SetChainBrief {
        slug: String,
        brief: Option<String>,
        request_id: Option<String>,
    },
    /// The orchestrator `sessionId` associates `epic` with its own chain
    /// (juancode-hd99.8): same epic again is a no-op, a different one is refused
    /// (`chain-epic-conflict`), a non-orchestrator caller is refused
    /// (`chain-epic-not-orchestrator`). Answered with a `chainResult` for that chain.
    SetChainEpic {
        session_id: String,
        epic: String,
        request_id: Option<String>,
    },
    /// Rename chain `slug`; the slug stays. A blank or over-200-char name is refused
    /// (`chain-name-invalid`).
    RenameChain {
        slug: String,
        name: String,
        request_id: Option<String>,
    },
    /// Put one item in chain `slug`, moving it out of any chain that held it, or take
    /// it out of its chain when `slug` is absent or null. `title`/`url` snapshot an item
    /// this core cannot look up (a beads or Linear ticket), and `done` is that ticket's
    /// state as the client last saw it: absent leaves the stored one alone, and it is
    /// ignored for the kinds this core reads for itself.
    ///
    /// An unknown `kind` is a decode error rather than `Unknown`: a client that sent a
    /// kind this core does not know asked for something specific, and silence would
    /// read as a tag that landed.
    SetChainMember {
        kind: ChainMemberKind,
        ref_id: String,
        slug: Option<String>,
        title: Option<String>,
        url: Option<String>,
        done: Option<bool>,
        ticket: Option<String>,
        request_id: Option<String>,
    },
    /// `preview`: the snapshot holds only open chains' handoffs, summaries cut to
    /// HANDOFF_PREVIEW_CHARS (juancode-vyae.1). Without it, every handoff whole.
    SubscribeHandoffs {
        preview: bool,
    },
    /// Answered with one `handoff` frame per match: every handoff of chain `slug`
    /// (summaries previewed if this connection subscribed with `preview`), or the one
    /// `handoffId`, always whole.
    FetchHandoffs {
        slug: Option<String>,
        handoff_id: Option<String>,
    },
    CreateHandoff {
        handoff: Handoff,
        request_id: Option<String>,
    },
    AdvanceHandoff {
        predecessor_id: String,
        handoff: Handoff,
        request_id: Option<String>,
    },
    AcknowledgeHandoff {
        handoff_id: String,
        request_id: Option<String>,
    },
    CloseHandoff {
        handoff_id: String,
        reason: String,
        request_id: Option<String>,
    },
    MarkHandoffDelivered {
        handoff_id: String,
        request_id: Option<String>,
    },
    /// Watch the contribution list: the complete set now, and again on every change,
    /// until `unsubscribeContributions` or the socket closes.
    SubscribeContributions,
    UnsubscribeContributions,
    /// Run a contribution's action. The daemon hands it to the plugin that registered
    /// the descriptor; the client never executes plugin logic of its own.
    ActivateContribution {
        contribution: String,
        target: Option<String>,
        payload: Value,
    },
    /// The Settings → Sessions knobs for the idle reaper. Every field is optional and
    /// only the ones present are applied, so a client that only has an idle-window
    /// stepper does not have to invent a ceiling.
    ///
    /// `windowMs` exists beside `minutes` because the daemon is a separate process and
    /// this frame is the only channel to it: the Settings stepper speaks minutes, and
    /// anything that needs to be exact — a conformance run, a shorter window than the
    /// stepper can express — needs the precise unit. `windowMs` wins when both are
    /// sent. `0` in either spelling disables idle reaping; the ceiling is separate and
    /// keeps applying.
    SetReaperPolicy {
        minutes: Option<i64>,
        window_ms: Option<i64>,
        max_live: Option<usize>,
    },
    /// The sessions this client says must never be slept: the pane it has open and the
    /// active Oracle. Replaces this client's whole set — it is never a patch — and an
    /// empty list clears it.
    ///
    /// Per connection, unlike the in-process Swift core's single set, because a daemon
    /// outlives its clients: a protection that survived the connection that declared it
    /// would be a session nobody is looking at that can never be reaped again.
    SetReaperProtectedIds {
        session_ids: Vec<String>,
    },
    /// Cancel a still-pending message by the id its snapshot gave it.
    DequeueMessage {
        session_id: String,
        message_id: String,
    },
    /// Watch the global `heavy` slot queue: the whole queue now, and the whole queue
    /// again whenever it changes, until `heavyQueueUnsubscribe` or the socket closes.
    ///
    /// Per connection, and lazily: nothing reads the registry while nobody is
    /// subscribed, so a daemon nobody has asked does no filesystem work for this at
    /// all. The frame is one small snapshot for the whole machine rather than a
    /// per-session stream, so there is no id to address and nothing to page.
    HeavyQueueSubscribe,
    HeavyQueueUnsubscribe,
    /// Move a job in line by rewriting its registry entry's priority. Higher runs
    /// sooner; ties break on how long the job has been queued.
    ///
    /// Not a move-up/move-down pair, because the queue is not this daemon's to order:
    /// the waiting wrapper re-reads its own priority every poll and admits itself, so
    /// the only thing anybody can do to the line is change a number in it. A client
    /// that wants "run this next" computes the number off the snapshot it is already
    /// holding.
    ///
    /// Answered by the queue, like every other mutation here, and by an `error` when
    /// there is no entry for `pid` — a job that finished between a client's snapshot
    /// and its click.
    HeavySetPriority {
        pid: i32,
        prio: i64,
    },
    /// How many heavy jobs may run at once. Written into the wrapper's own config,
    /// preserving every other key in it — the rules in particular, which belong to
    /// the wrapper and are read by other tooling on the machine.
    ///
    /// Raising it lets jobs already in line through, because the waiting wrappers
    /// re-read the capacity on every poll; it is not a knob that only applies to new
    /// jobs. Anything below one slot is refused: a queue that admits nothing forever
    /// is not a narrower queue, it is a broken one.
    HeavySetSlots {
        slots: i64,
    },
    /// SIGTERM a job's wrapper, which takes the command down with it and frees its
    /// slot.
    ///
    /// Refused for a pid this queue does not hold, and that refusal is load-bearing
    /// rather than tidy: without it the frame is an arbitrary-signal gadget aimed at
    /// any process on the machine by anything that can reach this socket.
    HeavyCancel {
        pid: i32,
    },
    /// A session's review: the cached one, or a fresh pass when `refresh` is set.
    ///
    /// A frame rather than only the HTTP route because a refresh is a whole model turn:
    /// held open as a request it would be a socket blocked for minutes, and answered
    /// here it is a frame that arrives when the pass is done, off this connection's own
    /// task, with the pty bytes on the same socket still flowing the whole time.
    ///
    /// `refresh: false` (or absent) is a read and costs nothing. `refresh: true` spends
    /// a model turn, which is why it is a flag on this frame and not a separate one: a
    /// client that means "show me the review" and a client that means "review it again"
    /// are asking about the same thing and must not be able to confuse the two.
    SessionReview {
        session_id: String,
        refresh: bool,
    },
    /// Stage an inline comment against a session's diff.
    ///
    /// `side` is required rather than defaulted: a comment on the wrong side of a hunk
    /// hangs off a line the author never wrote. A backwards range is normalised rather
    /// than refused — a selection dragged upwards is a selection, not a mistake.
    ///
    /// Answered by the whole comment list, like every mutation in this protocol that
    /// changes a set: a client that patched its own copy of a set two surfaces write to
    /// would drift from it.
    DiffCommentAdd {
        session_id: String,
        file: String,
        side: String,
        line: i64,
        end_line: Option<i64>,
        body: String,
        quote: Option<String>,
        commit_sha: Option<String>,
        commit_subject: Option<String>,
    },
    /// Drop one staged comment, or — with no `commentId` — all of a session's.
    ///
    /// One frame and not two, because "unstage this" and "discard the review I was
    /// composing" are the same operation at two scopes, and a separate clear frame is a
    /// second way to get the set wrong.
    DiffCommentDelete {
        session_id: String,
        comment_id: Option<String>,
    },
    /// What of this core's history mentions `query`.
    ///
    /// `requestId` is required and echoed back in `searchResults`, for the reason
    /// `openTerminal` carries one: a search box sends a frame per keystroke, so a
    /// client with three in flight needs to know which answer is the one it is still
    /// waiting for and which two are stale.
    ///
    /// Answered off the connection's own task, so a scan of the whole store does not
    /// hold up the pty bytes on the same socket.
    SearchSessions {
        query: String,
        limit: usize,
        request_id: String,
    },
    /// What this Mac can launch: answered `hostInfo` with the same `requestId`, off
    /// the connection's task because resolving a CLI can run the user's login shell.
    HostInfo {
        request_id: String,
    },
    /// Stage everything in the session's tree and commit it.
    ///
    /// A frame rather than an HTTP POST, and that is the whole reason the four writes
    /// below are here at all: a commit is ordered against the session's other traffic
    /// on the same socket, and a refusal ("Nothing to commit.", a hook's own words)
    /// comes back naming itself instead of as a status code somebody has to map.
    ///
    /// `cwd` names another worktree of the same repo, validated against that repo's
    /// own listing; absent means the session's own tree.
    SessionCommit {
        session_id: String,
        message: String,
        cwd: Option<String>,
        request_id: String,
    },
    /// Push the session's current branch, setting the upstream on the first push.
    SessionPush {
        session_id: String,
        cwd: Option<String>,
        request_id: String,
    },
    /// Discard uncommitted work: one file, or one hunk of one file when `hunkIndex`
    /// is present.
    ///
    /// The destructive one. `path` is validated inside the target worktree before
    /// anything runs — see `juancoded_core::git::scoped_relative_path`, which is what
    /// stops this frame being a write primitive aimed at the whole filesystem.
    SessionRevert {
        session_id: String,
        path: String,
        hunk_index: Option<usize>,
        cwd: Option<String>,
        request_id: String,
    },
    /// Draft a commit message for what is currently uncommitted, by asking the genuine
    /// `claude` CLI in headless print mode. Slow by nature — seconds, not
    /// milliseconds — which is why it is correlated and answered out of band.
    SessionCommitMessage {
        session_id: String,
        cwd: Option<String>,
        request_id: String,
    },
    /// A well-formed frame this core doesn't implement. Ignored, not fatal.
    Unknown {
        r#type: String,
    },
}

#[derive(Deserialize)]
struct RawClient {
    #[serde(default)]
    id: Option<String>,
    r#type: String,
    #[serde(default)]
    provider: Option<String>,
    #[serde(default)]
    cwd: Option<String>,
    #[serde(default)]
    cols: Option<u16>,
    #[serde(default)]
    rows: Option<u16>,
    #[serde(default)]
    initial_input_camel: Option<String>,
    #[serde(rename = "initialInput", default)]
    initial_input: Option<String>,
    #[serde(rename = "skipPermissions", default)]
    skip_permissions: Option<bool>,
    #[serde(default)]
    model: Option<String>,
    #[serde(default)]
    preset: Option<String>,
    #[serde(rename = "isolateWorktree", default)]
    isolate_worktree: Option<bool>,
    #[serde(rename = "worktreeName", default)]
    worktree_name: Option<String>,
    #[serde(rename = "workspaceCheckout", default)]
    workspace_checkout: Option<juancoded_core::worktree::WorkspaceCheckout>,
    name: Option<String>,
    #[serde(rename = "reclaimSlot", default)]
    reclaim_slot: Option<bool>,
    #[serde(rename = "cliSessionId", default)]
    cli_session_id: Option<String>,
    #[serde(rename = "startMs", default)]
    start_ms: Option<i64>,
    #[serde(rename = "dispatchId", default)]
    dispatch_id: Option<String>,
    #[serde(rename = "fromSessionId", default)]
    from_session_id: Option<String>,
    #[serde(rename = "parentSessionId", default)]
    parent_session_id: Option<String>,
    #[serde(default)]
    role: Option<String>,
    #[serde(default)]
    epic: Option<String>,
    #[serde(default)]
    ticket: Option<String>,
    #[serde(rename = "successorOf", default)]
    successor_of: Option<String>,
    #[serde(rename = "sessionId", default)]
    session_id: Option<String>,
    #[serde(default)]
    data: Option<String>,
    #[serde(default)]
    seq: Option<i64>,
    #[serde(default)]
    take: Option<bool>,
    #[serde(default)]
    text: Option<String>,
    #[serde(rename = "messageId", default)]
    message_id: Option<String>,
    #[serde(default)]
    contribution: Option<String>,
    #[serde(default)]
    target: Option<String>,
    #[serde(default)]
    payload: Option<Value>,
    #[serde(default)]
    minutes: Option<i64>,
    #[serde(rename = "windowMs", default)]
    window_ms: Option<i64>,
    #[serde(rename = "maxLive", default)]
    max_live: Option<usize>,
    #[serde(rename = "sessionIds", default)]
    session_ids: Option<Vec<String>>,
    #[serde(default)]
    file: Option<String>,
    #[serde(rename = "requestId", default)]
    request_id: Option<String>,
    #[serde(default)]
    pr: Option<TrackPrInput>,
    #[serde(default)]
    repo: Option<String>,
    #[serde(default)]
    number: Option<i64>,
    #[serde(rename = "trackedId", default)]
    tracked_id: Option<String>,
    #[serde(rename = "notificationId", default)]
    notification_id: Option<String>,
    #[serde(default)]
    title: Option<String>,
    #[serde(default)]
    archived: Option<bool>,
    #[serde(default)]
    query: Option<String>,
    #[serde(default)]
    limit: Option<usize>,
    /// Named control keys (juancode-uigs).
    #[serde(default)]
    keys: Option<Vec<String>>,
    #[serde(default)]
    message: Option<String>,
    /// The path a `sessionRevert` names. `file` is accepted as the same thing, because
    /// that is what the Swift core's `POST /revert` body called it and a client moved
    /// across must not have its discard silently widened into a missing-path refusal.
    #[serde(default)]
    path: Option<String>,
    #[serde(rename = "hunkIndex", default)]
    hunk_index: Option<usize>,
    #[serde(default)]
    pid: Option<i32>,
    /// Chains (juancode-dbo.1).
    #[serde(default)]
    slug: Option<String>,
    /// `setChainParent` (juancode-8oa5.9).
    #[serde(default)]
    parent: Option<String>,
    /// `setChainPinned` / `setChainBrief` (juancode-lrb3.1).
    #[serde(rename = "pinnedAt", default)]
    pinned_at: Option<i64>,
    #[serde(default)]
    brief: Option<String>,
    /// Notes (capability `notes`), and `subscribeChains.noteMembers`.
    #[serde(rename = "noteMembers", default)]
    note_members: bool,
    #[serde(rename = "targetDate", default)]
    target_date: Option<String>,
    #[serde(rename = "projectCwd", default)]
    project_cwd: Option<String>,
    #[serde(rename = "beadsIssueId", default)]
    beads_issue_id: Option<String>,
    #[serde(rename = "chainId", default)]
    chain_id: Option<String>,
    #[serde(default)]
    state: Option<String>,
    #[serde(default)]
    revision: Option<i64>,
    #[serde(default)]
    offset: Option<usize>,
    #[serde(rename = "targetDateFrom", default)]
    target_date_from: Option<String>,
    #[serde(rename = "targetDateTo", default)]
    target_date_to: Option<String>,
    #[serde(default)]
    kind: Option<String>,
    #[serde(rename = "ref", default)]
    r#ref: Option<String>,
    #[serde(default)]
    url: Option<String>,
    /// A ticket member's reported done-state (juancode-dbo.9, `chainAutoClose`).
    #[serde(default)]
    done: Option<bool>,
    #[serde(default)]
    prio: Option<i64>,
    #[serde(default)]
    slots: Option<i64>,
    /// The review surface (juancode-52e8.14.6).
    #[serde(default)]
    refresh: Option<bool>,
    #[serde(default)]
    side: Option<String>,
    #[serde(default)]
    line: Option<i64>,
    #[serde(rename = "endLine", default)]
    end_line: Option<i64>,
    #[serde(default)]
    body: Option<String>,
    #[serde(default)]
    quote: Option<String>,
    #[serde(rename = "commitSha", default)]
    commit_sha: Option<String>,
    #[serde(rename = "commitSubject", default)]
    commit_subject: Option<String>,
    #[serde(rename = "commentId", default)]
    comment_id: Option<String>,
    #[serde(default)]
    handoff: Option<Handoff>,
    #[serde(rename = "predecessorId", default)]
    predecessor_id: Option<String>,
    #[serde(rename = "handoffId", default)]
    handoff_id: Option<String>,
    #[serde(rename = "closureReason", default)]
    closure_reason: Option<String>,
    #[serde(default)]
    preview: bool,
}

/// The mutable fields of a `createNote` / `updateNote`, or the field that is missing or
/// unreadable. The limits are `validate_note`'s, checked where the note is written.
fn note_fields(raw: RawClient, state_required: bool) -> Result<NoteFields, &'static str> {
    let state = match raw.state.as_deref() {
        None if state_required => return Err("state"),
        None => NoteState::Active,
        Some(value) => NoteState::parse(value).ok_or("state")?,
    };
    Ok(NoteFields {
        title: raw.title.ok_or("title")?,
        body: raw.body.ok_or("body")?,
        target_date: raw.target_date,
        project_cwd: raw.project_cwd,
        beads_issue_id: raw.beads_issue_id,
        chain_id: raw.chain_id,
        state,
    })
}

/// How much of a summary a preview handoff snapshot carries, in chars (juancode-vyae.1).
pub const HANDOFF_PREVIEW_CHARS: usize = 200;

/// The PR a `trackPr` names, reduced to what a watch is made of.
///
/// The client sends its whole `gh` row — draft, check counts, assignees, review
/// requests — and every field not here is ignored on purpose rather than stored: the
/// poll re-reads all of it from `gh` within the minute, so keeping a client's copy
/// would only create a second answer to "what is the CI saying" that nothing refreshes.
/// `deny_unknown_fields` is deliberately NOT set, which is what makes that safe: a
/// client that grows a field must not have its track refused.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct TrackPrInput {
    pub number: i64,
    #[serde(default)]
    pub title: String,
    #[serde(default)]
    pub url: String,
    #[serde(default)]
    pub branch: String,
}

impl ClientMessage {
    /// Decode a frame. `Err` is reserved for genuinely malformed JSON or a frame
    /// missing a field its own type requires; an unknown `type` is `Unknown`.
    pub fn decode(text: &str) -> Result<Self, String> {
        let raw: RawClient = serde_json::from_str(text).map_err(|e| e.to_string())?;
        let _ = raw.initial_input_camel;
        let need_session = || {
            raw.session_id
                .clone()
                .ok_or_else(|| "missing sessionId".to_string())
        };
        match raw.r#type.as_str() {
            "create" => Ok(Self::Create {
                provider: raw.provider.ok_or("missing provider")?,
                cwd: raw.cwd.ok_or("missing cwd")?,
                cols: raw.cols,
                rows: raw.rows,
                initial_input: raw.initial_input,
                skip_permissions: raw.skip_permissions,
                model: raw.model,
                preset: raw.preset,
                isolate_worktree: raw.isolate_worktree,
                worktree_name: raw.worktree_name,
                workspace_checkout: raw.workspace_checkout,
                reclaim_slot: raw.reclaim_slot,
                dispatch_id: raw.dispatch_id,
                from_session_id: raw.from_session_id.filter(|s| !s.is_empty()),
                role: raw
                    .role
                    .map(|r| r.trim().to_string())
                    .filter(|r| !r.is_empty() && r.len() <= 32),
                epic: raw.epic.filter(|e| !e.trim().is_empty()),
                ticket: raw
                    .ticket
                    .map(|t| t.trim().to_string())
                    .filter(|t| !t.is_empty() && t.len() <= 200),
                successor_of: raw.successor_of.filter(|s| !s.is_empty()),
            }),
            "attach" => Ok(Self::Attach {
                session_id: need_session()?,
                cols: raw.cols.ok_or("missing cols")?,
                rows: raw.rows.ok_or("missing rows")?,
            }),
            "reopenResult" => Ok(Self::ReopenResult {
                session_id: need_session()?,
                cols: raw.cols.ok_or("missing cols")?,
                rows: raw.rows.ok_or("missing rows")?,
            }),
            "reactivate" => Ok(Self::Reactivate {
                session_id: need_session()?,
                cols: raw.cols.ok_or("missing cols")?,
                rows: raw.rows.ok_or("missing rows")?,
            }),
            "restartFresh" => Ok(Self::RestartFresh {
                session_id: need_session()?,
                cols: raw.cols.ok_or("missing cols")?,
                rows: raw.rows.ok_or("missing rows")?,
            }),
            "adoptExternal" => Ok(Self::AdoptExternal {
                provider: raw.provider.ok_or("missing provider")?,
                cli_session_id: raw.cli_session_id.ok_or("missing cliSessionId")?,
                cwd: raw.cwd.ok_or("missing cwd")?,
                start_ms: raw.start_ms.ok_or("missing startMs")?,
                cols: raw.cols.unwrap_or(0),
                rows: raw.rows.unwrap_or(0),
            }),
            "setSkipPermissions" => Ok(Self::SetSkipPermissions {
                session_id: need_session()?,
                skip_permissions: raw.skip_permissions.unwrap_or(false),
                cols: raw.cols.unwrap_or(0),
                rows: raw.rows.unwrap_or(0),
            }),
            "input" => Ok(Self::Input {
                session_id: need_session()?,
                data: raw.data.ok_or("missing data")?,
                seq: raw.seq,
            }),
            "key" => Ok(Self::Key {
                session_id: need_session()?,
                keys: raw.keys.ok_or("missing keys")?,
                seq: raw.seq,
            }),
            "resize" => Ok(Self::Resize {
                session_id: need_session()?,
                cols: raw.cols.ok_or("missing cols")?,
                rows: raw.rows.ok_or("missing rows")?,
                seq: raw.seq,
                take: raw.take.unwrap_or(false),
            }),
            "releaseGrid" => Ok(Self::ReleaseGrid {
                session_id: need_session()?,
            }),
            "kill" => Ok(Self::Kill {
                session_id: need_session()?,
            }),
            "sleepSession" => Ok(Self::SleepSession {
                session_id: need_session()?,
            }),
            "pauseAll" => Ok(Self::PauseAll),
            "resumeAll" => Ok(Self::ResumeAll),
            "openEditor" => Ok(Self::OpenEditor {
                cwd: raw.cwd.ok_or("missing cwd")?,
                file: raw.file.ok_or("missing file")?,
                // A line that is not a positive u32 is a hint the editor cannot use,
                // not a reason to refuse the pane.
                line: raw
                    .line
                    .and_then(|n| u32::try_from(n).ok())
                    .filter(|&n| n > 0),
                cols: raw.cols.ok_or("missing cols")?,
                rows: raw.rows.ok_or("missing rows")?,
            }),
            "openTerminal" => Ok(Self::OpenTerminal {
                cwd: raw.cwd.ok_or("missing cwd")?,
                cols: raw.cols.ok_or("missing cols")?,
                rows: raw.rows.ok_or("missing rows")?,
                request_id: raw.request_id.ok_or("missing requestId")?,
            }),
            "setMeta" => Ok(Self::SetMeta {
                session_id: need_session()?,
                title: raw.title,
                archived: raw.archived,
                parent_session_id: raw.parent_session_id.filter(|s| !s.is_empty()),
            }),
            "listSessions" => Ok(Self::ListSessions),
            "heavyQueueSubscribe" => Ok(Self::HeavyQueueSubscribe),
            "heavyQueueUnsubscribe" => Ok(Self::HeavyQueueUnsubscribe),
            "heavySetPriority" => Ok(Self::HeavySetPriority {
                pid: raw.pid.ok_or("missing pid")?,
                prio: raw.prio.ok_or("missing prio")?,
            }),
            "heavySetSlots" => Ok(Self::HeavySetSlots {
                slots: raw.slots.ok_or("missing slots")?,
            }),
            "heavyCancel" => Ok(Self::HeavyCancel {
                pid: raw.pid.ok_or("missing pid")?,
            }),
            "sessionReview" => Ok(Self::SessionReview {
                session_id: need_session()?,
                refresh: raw.refresh.unwrap_or(false),
            }),
            "diffCommentAdd" => Ok(Self::DiffCommentAdd {
                session_id: need_session()?,
                file: raw.file.ok_or("missing file")?,
                side: raw.side.ok_or("missing side")?,
                line: raw.line.ok_or("missing line")?,
                end_line: raw.end_line,
                body: raw.body.ok_or("missing body")?,
                quote: raw.quote,
                commit_sha: raw.commit_sha,
                commit_subject: raw.commit_subject,
            }),
            // No `commentId` is the whole set, deliberately: see the frame.
            "diffCommentDelete" => Ok(Self::DiffCommentDelete {
                session_id: need_session()?,
                comment_id: raw.comment_id,
            }),
            // `limit` defaults rather than being required: a client that asks a
            // question without saying how many answers it wants gets a screenful,
            // and a client that asks for none is taken at its word.
            "searchSessions" => Ok(Self::SearchSessions {
                query: raw.query.ok_or("missing query")?,
                limit: raw.limit.unwrap_or(DEFAULT_SEARCH_LIMIT),
                request_id: raw.request_id.ok_or("missing requestId")?,
            }),
            "hostInfo" => Ok(Self::HostInfo {
                request_id: raw.request_id.ok_or("missing requestId")?,
            }),
            "deleteSession" => Ok(Self::DeleteSession {
                session_id: need_session()?,
            }),
            // All four carry a `requestId`: a panel can have a commit and a message
            // draft in flight at once, and a draft takes seconds, so an answer with no
            // way to say which question it belongs to is not an answer.
            "sessionCommit" => Ok(Self::SessionCommit {
                session_id: need_session()?,
                // Refused rather than defaulted to something: a commit with no message
                // is a commit nobody can read back, and inventing one here would put
                // this core's words in somebody's history.
                message: raw
                    .message
                    .map(|m| m.trim().to_string())
                    .filter(|m| !m.is_empty())
                    .ok_or("missing message")?,
                cwd: raw.cwd,
                request_id: raw.request_id.ok_or("missing requestId")?,
            }),
            "sessionPush" => Ok(Self::SessionPush {
                session_id: need_session()?,
                cwd: raw.cwd,
                request_id: raw.request_id.ok_or("missing requestId")?,
            }),
            "sessionRevert" => Ok(Self::SessionRevert {
                session_id: need_session()?,
                // A revert with no path is refused and never widened into "the tree":
                // the one thing this frame must never mean is `git checkout .`.
                path: raw
                    .file
                    .or(raw.path)
                    .map(|p| p.trim().to_string())
                    .filter(|p| !p.is_empty())
                    .ok_or("missing path")?,
                hunk_index: raw.hunk_index,
                cwd: raw.cwd,
                request_id: raw.request_id.ok_or("missing requestId")?,
            }),
            "sessionCommitMessage" => Ok(Self::SessionCommitMessage {
                session_id: need_session()?,
                cwd: raw.cwd,
                request_id: raw.request_id.ok_or("missing requestId")?,
            }),
            "subscribeScreen" => Ok(Self::SubscribeScreen {
                session_id: need_session()?,
            }),
            "unsubscribeScreen" => Ok(Self::UnsubscribeScreen {
                session_id: need_session()?,
            }),
            "subscribeQueue" => Ok(Self::SubscribeQueue {
                session_id: need_session()?,
            }),
            "unsubscribeQueue" => Ok(Self::UnsubscribeQueue {
                session_id: need_session()?,
            }),
            "queueMessage" => Ok(Self::QueueMessage {
                session_id: need_session()?,
                text: raw.text.ok_or("missing text")?,
            }),
            "editQueued" => Ok(Self::EditQueued {
                session_id: need_session()?,
                message_id: raw.message_id.ok_or("missing messageId")?,
                text: raw.text.ok_or("missing text")?,
            }),
            "dequeueMessage" => Ok(Self::DequeueMessage {
                session_id: need_session()?,
                message_id: raw.message_id.ok_or("missing messageId")?,
            }),
            "subscribeTranscript" => Ok(Self::SubscribeTranscript {
                session_id: need_session()?,
            }),
            "unsubscribeTranscript" => Ok(Self::UnsubscribeTranscript {
                session_id: need_session()?,
            }),
            "setReaperPolicy" => Ok(Self::SetReaperPolicy {
                minutes: raw.minutes,
                window_ms: raw.window_ms,
                max_live: raw.max_live,
            }),
            "setReaperProtectedIds" => Ok(Self::SetReaperProtectedIds {
                // An absent list is an empty one: "protect nothing" and "I sent no
                // list" mean the same thing to a set that is replaced wholesale.
                session_ids: raw.session_ids.unwrap_or_default(),
            }),
            "subscribeTrackedPrs" => Ok(Self::SubscribeTrackedPrs),
            "trackPr" => Ok(Self::TrackPr {
                cwd: raw.cwd.ok_or("missing cwd")?,
                pr: raw.pr.ok_or("missing pr")?,
                from_session_id: raw.from_session_id.filter(|s| !s.is_empty()),
            }),
            "trackPrInSession" => Ok(Self::TrackPrInSession {
                cwd: raw.cwd.ok_or("missing cwd")?,
                pr: raw.pr.ok_or("missing pr")?,
                session_id: need_session()?,
            }),
            "prWebhook" => Ok(Self::PrWebhook {
                repo: raw.repo.ok_or("missing repo")?,
                number: raw.number.ok_or("missing number")?,
            }),
            "untrackPr" => Ok(Self::UntrackPr {
                tracked_id: raw.tracked_id.ok_or("missing trackedId")?,
            }),
            "resolveTrackNotification" => Ok(Self::ResolveTrackNotification {
                tracked_id: raw.tracked_id.ok_or("missing trackedId")?,
                notification_id: raw.notification_id.ok_or("missing notificationId")?,
            }),
            "subscribeAttention" => Ok(Self::SubscribeAttention),
            "acknowledgeAttention" => Ok(Self::AcknowledgeAttention {
                id: raw.id.ok_or("missing id")?,
                request_id: raw.request_id,
            }),
            "subscribeChains" => Ok(Self::SubscribeChains {
                note_members: raw.note_members,
            }),
            "subscribeNotes" => Ok(Self::SubscribeNotes),
            "getNote" => Ok(Self::GetNote {
                id: raw.id.ok_or("missing id")?,
                request_id: raw.request_id,
            }),
            "searchNotes" => {
                let bad = |field| {
                    Ok(Self::InvalidNote {
                        op: "search",
                        field,
                        request_id: raw.request_id.clone(),
                    })
                };
                let state = match raw.state.as_deref() {
                    None => Some(NoteState::Active),
                    Some("all") => None,
                    Some(value) => match NoteState::parse(value) {
                        Some(state) => Some(state),
                        None => return bad("state"),
                    },
                };
                let limit = raw.limit.unwrap_or(50);
                if !(1..=100).contains(&limit) {
                    return bad("limit");
                }
                let dated = |d: &Option<String>| d.as_deref().is_none_or(valid_date);
                if !dated(&raw.target_date_from) {
                    return bad("targetDateFrom");
                }
                if !dated(&raw.target_date_to) {
                    return bad("targetDateTo");
                }
                Ok(Self::SearchNotes {
                    search: NoteSearch {
                        query: raw.query,
                        state,
                        chain_id: raw.chain_id,
                        target_date_from: raw.target_date_from,
                        target_date_to: raw.target_date_to,
                        limit,
                        offset: raw.offset.unwrap_or(0),
                    },
                    request_id: raw.request_id,
                })
            }
            "createNote" => {
                let request_id = raw.request_id.clone();
                Ok(match note_fields(raw, false) {
                    Ok(fields) => Self::CreateNote { fields, request_id },
                    Err(field) => Self::InvalidNote {
                        op: "create",
                        field,
                        request_id,
                    },
                })
            }
            "updateNote" => {
                let request_id = raw.request_id.clone();
                let id = raw.id.clone().ok_or("missing id")?;
                let revision = raw.revision;
                // A full replacement, so a nullable field has to be written out: an
                // absent one is a client that forgot it, not one clearing it.
                let sent: Value = serde_json::from_str(text).map_err(|e| e.to_string())?;
                let absent = ["targetDate", "projectCwd", "beadsIssueId", "chainId"]
                    .into_iter()
                    .find(|field| sent.get(field).is_none());
                let checked = match (revision, absent) {
                    (None, _) => Err("revision"),
                    (_, Some(field)) => Err(field),
                    (Some(revision), None) => note_fields(raw, true).map(|f| (revision, f)),
                };
                Ok(match checked {
                    Ok((revision, fields)) => Self::UpdateNote {
                        id,
                        revision,
                        fields,
                        request_id,
                    },
                    Err(field) => Self::InvalidNote {
                        op: "update",
                        field,
                        request_id,
                    },
                })
            }
            "createChain" => Ok(Self::CreateChain {
                name: raw.name,
                slug: raw.slug.ok_or("missing slug")?,
                request_id: raw.request_id,
            }),
            "closeChain" => Ok(Self::CloseChain {
                slug: raw.slug.ok_or("missing slug")?,
                request_id: raw.request_id,
            }),
            "reopenChain" => Ok(Self::ReopenChain {
                slug: raw.slug.ok_or("missing slug")?,
                request_id: raw.request_id,
            }),
            "deleteChain" => Ok(Self::DeleteChain {
                slug: raw.slug.ok_or("missing slug")?,
                request_id: raw.request_id,
            }),
            "setChainParent" => Ok(Self::SetChainParent {
                slug: raw.slug.ok_or("missing slug")?,
                parent: raw.parent.filter(|p| !p.is_empty()),
                request_id: raw.request_id,
            }),
            "setChainPinned" => Ok(Self::SetChainPinned {
                slug: raw.slug.ok_or("missing slug")?,
                pinned_at: raw.pinned_at,
                request_id: raw.request_id,
            }),
            "setChainBrief" => Ok(Self::SetChainBrief {
                slug: raw.slug.ok_or("missing slug")?,
                brief: raw.brief,
                request_id: raw.request_id,
            }),
            "setChainEpic" => Ok(Self::SetChainEpic {
                session_id: raw.session_id.ok_or("missing sessionId")?,
                epic: raw.epic.ok_or("missing epic")?,
                request_id: raw.request_id,
            }),
            "renameChain" => Ok(Self::RenameChain {
                slug: raw.slug.ok_or("missing slug")?,
                name: raw.name.ok_or("missing name")?,
                request_id: raw.request_id,
            }),
            "setChainMember" => Ok(Self::SetChainMember {
                kind: raw
                    .kind
                    .as_deref()
                    .and_then(ChainMemberKind::parse)
                    .ok_or("missing or unknown kind")?,
                ref_id: raw.r#ref.ok_or("missing ref")?,
                slug: raw.slug,
                title: raw.title,
                url: raw.url,
                done: raw.done,
                ticket: raw
                    .ticket
                    .map(|t| t.trim().to_string())
                    .filter(|t| !t.is_empty() && t.len() <= 200),
                request_id: raw.request_id,
            }),
            "subscribeHandoffs" => Ok(Self::SubscribeHandoffs {
                preview: raw.preview,
            }),
            "fetchHandoffs" => Ok(Self::FetchHandoffs {
                slug: raw.slug,
                handoff_id: raw.handoff_id,
            }),
            "createHandoff" => Ok(Self::CreateHandoff {
                handoff: raw.handoff.ok_or("missing handoff")?,
                request_id: raw.request_id,
            }),
            "advanceHandoff" => Ok(Self::AdvanceHandoff {
                predecessor_id: raw.predecessor_id.ok_or("missing predecessorId")?,
                handoff: raw.handoff.ok_or("missing handoff")?,
                request_id: raw.request_id,
            }),
            "acknowledgeHandoff" => Ok(Self::AcknowledgeHandoff {
                handoff_id: raw.handoff_id.ok_or("missing handoffId")?,
                request_id: raw.request_id,
            }),
            "closeHandoff" => Ok(Self::CloseHandoff {
                handoff_id: raw.handoff_id.ok_or("missing handoffId")?,
                reason: raw.closure_reason.ok_or("missing closureReason")?,
                request_id: raw.request_id,
            }),
            "markHandoffDelivered" => Ok(Self::MarkHandoffDelivered {
                handoff_id: raw.handoff_id.ok_or("missing handoffId")?,
                request_id: raw.request_id,
            }),
            "subscribeContributions" => Ok(Self::SubscribeContributions),
            "unsubscribeContributions" => Ok(Self::UnsubscribeContributions),
            "activateContribution" => Ok(Self::ActivateContribution {
                contribution: raw.contribution.ok_or("missing contribution")?,
                target: raw.target,
                payload: raw.payload.unwrap_or(Value::Null),
            }),
            other => Ok(Self::Unknown {
                r#type: other.to_string(),
            }),
        }
    }
}

impl From<&str> for ClientMessage {
    fn from(s: &str) -> Self {
        Self::decode(s).unwrap_or_else(|_| Self::Unknown {
            r#type: "malformed".into(),
        })
    }
}

/// Server → client frames. Built as `serde_json::Value` rather than a derive so
/// the omit-when-nil / always-emit-null distinctions the Swift encoder makes stay
/// visible at the call site instead of hiding in attributes.
#[derive(Debug, Clone)]
pub enum ServerMessage {
    Attention {
        items: Vec<crate::attention::AttentionItem>,
    },
    AttentionResult {
        ok: bool,
        error: Option<String>,
        request_id: Option<String>,
    },
    ProgramStatus {
        session_id: String,
        records: Vec<juancoded_vt::program_status::ProgramStatusRecord>,
    },
    ServerInfo {
        client_id: ClientId,
        /// Who this daemon is: build, boot time and effective retention. The one
        /// frame a client can use to notice it reconnected to a core older than its
        /// own launch — see `crate::identity`.
        identity: Arc<DaemonIdentity>,
    },
    Created {
        session: SessionMeta,
    },
    Attached {
        session_id: String,
        scrollback: String,
        grid: Option<(u16, u16)>,
        session: SessionMeta,
    },
    Output {
        session_id: String,
        data: String,
    },
    Screen {
        session_id: String,
        reset: bool,
        cols: usize,
        rows: usize,
        cursor_x: usize,
        cursor_y: usize,
        cursor_visible: bool,
        alt: bool,
        lines: Vec<RowUpdate>,
    },
    InputAck {
        session_id: String,
        seq: i64,
    },
    ResizeAck {
        session_id: String,
        seq: i64,
        cols: u16,
        rows: u16,
        applied: bool,
        denied: bool,
        /// Who holds the grid after the arbitration, so a denied client learns who to
        /// wait for rather than only that it lost. `None` is an unclaimed grid.
        owner: Option<ClientId>,
    },
    Exit {
        session_id: String,
        exit_code: Option<i32>,
    },
    /// The editor pty is up. `editorId` is a session id everywhere it matters: the
    /// client addresses it with `input`, `resize` and `kill`, and its bytes come back
    /// as `output` under that id.
    EditorReady {
        editor_id: String,
    },
    /// What the store matched, in the order a client should draw it: newest session
    /// first. `requestId` is the asking client's own, echoed back unchanged.
    ///
    /// Ids and snippets, and no session rows: the client that asked already holds
    /// every row this core has (it backfilled them with `listSessions`), so sending
    /// metadata back would be a second copy of what it is about to look up anyway.
    HostInfo {
        request_id: String,
        /// This Mac's home directory, the one folder a session can always start in.
        home: String,
        /// Provider ids whose CLI resolves here.
        providers: Vec<String>,
    },
    SearchResults {
        request_id: String,
        hits: Vec<SearchHit>,
    },
    /// The answer to one of the four `session*` git writes.
    ///
    /// One frame for all four rather than four, because a client does exactly the same
    /// thing with each: match the `requestId`, and then either draw the result or show
    /// the reason. `op` says which write it answers so a late reply cannot be read as
    /// the wrong one, and `error` is present exactly when the write did not happen —
    /// a refusal that arrived as a success is the failure mode this shape exists to
    /// make impossible.
    ChangesResult {
        request_id: String,
        session_id: String,
        /// `commit`, `push`, `revert` or `commitMessage`.
        op: &'static str,
        /// The write's own payload, absent on a refusal.
        result: Option<Value>,
        /// Git's first useful line, or this core's, present only on a refusal.
        error: Option<String>,
    },
    /// The shell pty is up, and `requestId` is the client's own, echoed back
    /// unchanged. Without it a client with two opens in flight has two `terminalReady`
    /// frames and no way to say which pane either belongs to.
    TerminalReady {
        terminal_id: String,
        request_id: String,
    },
    Activity {
        session_id: String,
        state: SessionActivity,
        notify: bool,
        /// Rides along only on the settle edge that computed it, so a client can
        /// badge "finished, N files changed" without git access of its own.
        changes: Option<ChangeStat>,
        dispatch_id: Option<String>,
    },
    /// A session's steering queue, complete, sent on `subscribeQueue` and again after
    /// every change. Replace wholesale: it is never a patch, and the items carry the
    /// ids `editQueued` and `dequeueMessage` address.
    ///
    /// `revision` is per session and strictly increasing, so a client that somehow sees
    /// two snapshots out of order drops the older one. It is not a cursor; there is
    /// nothing to fetch between revisions because there are no deltas to fetch.
    Queue {
        snapshot: QueueSnapshot,
    },
    /// Every session this core holds, oldest first — the answer to `listSessions`.
    ///
    /// Replace wholesale. It is a snapshot and not a patch, so a client's list after
    /// applying it is exactly this list: a row it holds that is not in here is a row
    /// this core does not have, which is the deletion half of the reconciliation and
    /// the reason the frame carries everything rather than a page.
    ///
    /// Metas only, deliberately: no scrollback. `attached.scrollback` is per session
    /// and routinely tens of kilobytes, and 379 of them in one frame would be a
    /// multi-megabyte handshake for bytes a sidebar never draws.
    Sessions {
        sessions: Vec<SessionMeta>,
    },
    /// The whole `heavy` slot queue: its capacity and the two ordered lists, running
    /// first by slot and waiting in the order the wrappers will admit themselves.
    ///
    /// Sent once in answer to `heavyQueueSubscribe`, and after that only when the
    /// registry actually moved — the poll runs on a timer, so "nothing changed" is the
    /// common case and an identical snapshot carries no information. Always complete;
    /// replace wholesale. Empty lists mean nothing is queued, which is a queue and not
    /// a missing one.
    ///
    /// `slots` is how many may run at once and `workerCap` how many test-runner
    /// workers each admitted job may fan out to; both are the wrapper's own config,
    /// reported rather than invented, so a client never disagrees with the shell
    /// script about what the capacity is.
    HeavyQueue {
        snapshot: Arc<HeavyQueueSnapshot>,
    },
    /// A session's review — the cached one, or the pass that has just finished.
    ///
    /// Answered out of band on the connection that asked, because a refresh takes as
    /// long as a model turn and the socket it arrived on is the one carrying every
    /// attached session's bytes. `result` is absent for a session nothing has reviewed:
    /// a client draws "not reviewed yet" from that, which is a different thing from a
    /// pass that found nothing.
    Review {
        session_id: String,
        result: Option<Arc<ReviewResult>>,
    },
    /// A session's staged diff comments, complete.
    ///
    /// Always the whole list and never a delta, for the reason every set in this
    /// protocol is: two surfaces stage comments against the same session, so a client
    /// applying a patch to its own copy would drift from the set the composer reads.
    DiffComments {
        session_id: String,
        comments: Arc<Vec<DiffComment>>,
    },
    /// The set a global pause is holding asleep, sorted.
    ///
    /// Sent once right after `serverInfo` to a connection that arrives while a pause is
    /// IN EFFECT, so a client joining mid-pause starts from the truth rather than
    /// assuming nothing is paused — and not at all when the set is empty, the same rule
    /// `gridChange` follows for an unclaimed grid: to a client whose button starts out
    /// reading "pause", no frame and the empty set say the same thing. Broadcast to
    /// every connection whenever the set changes, whichever surface changed it, which is
    /// the point.
    ///
    /// Always complete; replace wholesale. Empty means no pause is in effect. It is NOT
    /// the set of `dormant` rows: dormancy has four other producers here (the idle
    /// reaper, the live-session cap, a shutdown, a per-session `sleepSession`), so a
    /// play driven off it would wake sessions somebody slept themselves weeks ago.
    PauseState {
        paused: Vec<String>,
    },
    /// A session was forgotten. Broadcast to every connection, not just the one that
    /// asked, because a row another client is still showing is the same rot from the
    /// other side.
    ///
    /// Never a substitute for `exit`: an exit says the process is gone and the row is
    /// still there to attach to and replay, this says there is nothing to come back
    /// for. A client drops the row.
    SessionDeleted {
        session_id: String,
        /// The tree the row named, when it had one, and whether it was reaped.
        /// Reported even on a failure, so the path a human has to remove by hand
        /// reaches somewhere a human will see it.
        worktree_path: Option<String>,
        worktree_removed: Option<bool>,
    },
    /// A session's persisted row changed out of band: a title the CLI set for itself,
    /// a conversation id discovered after the spawn, a permission-mode flip. Carries
    /// the whole row — replace wholesale rather than patching fields. `created` and
    /// `attached` stay the snapshot; this is the delta, so a client's session row is
    /// not frozen at whatever meta it arrived with.
    SessionMeta {
        session_id: String,
        session: SessionMeta,
    },
    /// The arbitrated grid changed hands: a request was granted, or an owner let go
    /// (its connection closed). Broadcast to every connection, unlike `resizeAck`,
    /// which only ever reaches the client that sent the seq — so a viewer can render
    /// "someone else is driving" and take the pane read-only, and can tell when the
    /// grid is free again. `owner` is null for a release. Also sent once per
    /// already-claimed session when a connection opens, so a client that arrives
    /// mid-flight starts from the truth instead of assuming the grid is unclaimed.
    GridChange {
        session_id: String,
        owner: Option<ClientId>,
        cols: u16,
        rows: u16,
    },
    /// Structured transcript records for one session, oldest first.
    ///
    /// Two kinds of frame, one shape. `replay: true` is the history a `subscribe`
    /// answers with — what the daemon kept, bounded, ready to draw. `replay: false` is
    /// a batch the seam has just read.
    ///
    /// Append by `seq`, never replace: `seq` is promised append-only per session and
    /// never repeats, across restarts included, so a client's whole job is to ignore a
    /// `seq` it already holds. That is also why a record can legitimately arrive twice
    /// — a subscribe that lands in the middle of a poll gets it in the history and
    /// again live — and why doing so costs a client nothing.
    Transcript {
        session_id: String,
        replay: bool,
        records: Vec<Value>,
    },
    /// Everything the mounted tree contributes to the built-in surfaces, with the
    /// revision it is a snapshot of. Replace wholesale — never a patch — and skip any
    /// row whose `surface` this client does not render, which is what lets a new
    /// plugin reach an old client without breaking it.
    Contributions {
        snapshot: ContributionSnapshot,
    },
    /// What the owning plugin answered for one activation.
    ContributionResult {
        contribution: String,
        outcome: ActivationOutcome,
    },
    /// A session looks like it is going nowhere: the same tool call repeated, or a
    /// claim to be working with no transcript record and no output behind it.
    ///
    /// Advisory, and unsolicited — there is no `subscribeStuck`, for the same reason
    /// there is no `subscribeActivity`: whoever is connected is who needs telling. A
    /// client that does not render it drops it, and nothing changes: the daemon has
    /// already decided to do nothing about it.
    Stuck {
        session_id: String,
        alert: StuckAlert,
        dispatch_id: Option<String>,
    },
    /// A session's recent transcript rows, pushed when a batch moves them
    /// (juancode-m3mt.21): the same tail `GET /api/sessions/{id}/messages` answers, in
    /// its row shape, except that a `toolCall`'s `text` is its input cut to the keys a
    /// target is read from and other rows carry no text. Unsolicited, like `stuck`.
    ToolRecords {
        session_id: String,
        records: Vec<Value>,
    },
    /// The whole tracked-PR watch list, replaced wholesale. Sent once in answer to
    /// `subscribeTrackedPrs`, and after that only when the list this connection would
    /// send differs from the one it was last sent.
    ///
    /// That last clause is the contract and not an optimisation. The poll runs whether
    /// or not GitHub moved, so "nothing changed" is the common case rather than the rare
    /// one; an identical list carries no information, and a redundant one races whatever
    /// the client asked for next — which is how a client that untracks a PR gets
    /// answered by a snapshot that still lists it as watched. See
    /// TRACKED_PRS_ARE_CHANGES in the spec.
    TrackedPrs {
        tracked: Vec<TrackedPrWire>,
    },
    /// One escalation on a tracked PR: a change the agent was told not to apply on its
    /// own. A ping a client can alert on without diffing the list, unsolicited like
    /// `activity` — the list frame carries the same notification, so a client that does
    /// not render this loses nothing but the alert.
    TrackNotification {
        tracked_id: String,
        pr_number: i64,
        notification: TrackNotification,
    },
    /// Every chain, in answer to `subscribeChains`. Replace wholesale.
    Chains {
        chains: Vec<Chain>,
    },
    Notes {
        notes: Vec<Note>,
    },
    Note {
        note: Note,
    },
    NoteResult {
        request_id: Option<String>,
        op: &'static str,
        note: Option<Note>,
        notes: Option<Vec<Note>>,
        total: Option<usize>,
        error: Option<String>,
        field: Option<String>,
        current_note: Option<Box<Note>>,
    },
    /// One chain, whole, after it moved: created, closed, reopened, or a member joined
    /// or left. Replace that slug's entry; never a patch on its members.
    Chain {
        chain: Chain,
    },
    /// A chain was deleted and its members untagged.
    ChainRemoved {
        slug: String,
    },
    /// The answer to one chain mutation, to the client that asked. `error` is present
    /// exactly when the mutation did not happen, carrying a code (`chain-exists`,
    /// `chain-not-found`, `chain-slug-invalid`, …). A frame of its own rather than
    /// `error`, because a sessionless `error` is read by clients as the answer to
    /// whatever lifecycle request is in flight.
    ChainResult {
        request_id: Option<String>,
        /// `create`, `close`, `reopen`, `delete` or `setMember`.
        op: &'static str,
        slug: Option<String>,
        error: Option<String>,
    },
    /// `preview`: the snapshot `subscribeHandoffs.preview` asked for.
    Handoffs {
        handoffs: Vec<Handoff>,
        preview: bool,
    },
    Handoff {
        handoff: Handoff,
    },
    HandoffResult {
        request_id: Option<String>,
        op: &'static str,
        id: Option<String>,
        error: Option<String>,
    },
    Unresumable {
        session_id: String,
        reason: String,
    },
    Error {
        session_id: Option<String>,
        message: String,
    },
    /// A `create` refused because the repo's slots are full and the oldest belongs
    /// to a session updated today. An `error` frame with a `code`, so a client that
    /// does not know the code still sees the create fail; one that does asks the user
    /// and resends the create with `reclaimSlot`.
    ReclaimConfirm {
        slot: String,
        session_id: String,
        title: String,
        updated_at_ms: i64,
    },
}

/// One tracked PR on the wire: a hand-built mirror of [`TrackedPr`] reduced to what a
/// client renders.
///
/// `PartialEq` is load-bearing rather than a convenience: this is the shape a connection
/// compares to decide whether the list moved, and it has to be the WIRE shape. The
/// engine's row carries `repoNwo` and a diff baseline that no client can see, so
/// comparing rows instead would push a frame every time the repo identity was
/// backfilled and every time a poll advanced a baseline without changing a single thing
/// on screen.
///
/// `state` is spelled the Swift core's way — `needs_decision`, snake-cased on the wire
/// where the enum is not — because a client written against that core reads that and
/// nothing else.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TrackedPrWire {
    pub id: String,
    pub number: i64,
    pub title: String,
    pub branch: String,
    pub url: String,
    pub cwd: String,
    pub session_id: Option<String>,
    pub state: &'static str,
    pub checks: &'static str,
    pub notifications: Vec<TrackNotification>,
    pub last_polled_at: Option<i64>,
}

impl From<&TrackedPr> for TrackedPrWire {
    fn from(pr: &TrackedPr) -> Self {
        Self {
            id: pr.id.clone(),
            number: pr.number,
            title: pr.title.clone(),
            branch: pr.branch.clone(),
            url: pr.url.clone(),
            cwd: pr.cwd.clone(),
            session_id: pr.session_id.clone(),
            state: pr.state().as_str(),
            checks: pr.baseline.checks.as_str(),
            notifications: pr.notifications.clone(),
            last_polled_at: pr.last_polled_at,
        }
    }
}

fn tracked_pr(pr: &TrackedPrWire) -> Value {
    json!({
        "id": pr.id,
        "number": pr.number,
        "title": pr.title,
        "branch": pr.branch,
        "url": pr.url,
        "cwd": pr.cwd,
        "sessionId": pr.session_id,
        "state": pr.state,
        "checks": pr.checks,
        "notifications": pr.notifications,
        "lastPolledAt": pr.last_polled_at,
    })
}

impl ServerMessage {
    pub fn to_value(&self) -> Value {
        match self {
            Self::Attention { items } => json!({"type":"attention", "items":items}),
            Self::AttentionResult {
                ok,
                error,
                request_id,
            } => json!({"type":"attentionResult", "ok":ok, "error":error, "requestId":request_id}),
            Self::ProgramStatus {
                session_id,
                records,
            } => json!({ "type": "programStatus", "sessionId": session_id, "records": records }),
            Self::ServerInfo {
                client_id,
                identity,
            } => json!({
                "type": "serverInfo",
                "protocolVersion": PROTOCOL_VERSION,
                "capabilities": CAPABILITIES,
                // Without it the `owner` fields are unreadable: a client could see
                // that somebody drives a grid but not whether that somebody is
                // itself, since the token is minted server-side per connection.
                "clientId": client_token(*client_id),
                // Present because this core is a separate process. An in-process
                // core cannot be stale relative to its app, and sends nothing here.
                "daemon": identity.to_value(),
            }),
            Self::Transcript {
                session_id,
                replay,
                records,
            } => json!({
                "type": "transcript",
                "sessionId": session_id,
                "replay": replay,
                "records": records,
            }),
            Self::Created { session } => json!({ "type": "created", "session": session }),
            Self::Attached {
                session_id,
                scrollback,
                grid,
                session,
            } => json!({
                "type": "attached",
                "sessionId": session_id,
                "scrollback": scrollback,
                "grid": grid,
                "session": session,
            }),
            Self::Output { session_id, data } => json!({
                "type": "output", "sessionId": session_id, "data": data,
            }),
            Self::Screen {
                session_id,
                reset,
                cols,
                rows,
                cursor_x,
                cursor_y,
                cursor_visible,
                alt,
                lines,
            } => json!({
                "type": "screen",
                "sessionId": session_id,
                "reset": reset,
                "cols": cols,
                "rows": rows,
                "cursorX": cursor_x,
                "cursorY": cursor_y,
                "cursorVisible": cursor_visible,
                "alt": alt,
                "lines": lines,
            }),
            Self::InputAck { session_id, seq } => json!({
                "type": "inputAck", "sessionId": session_id, "seq": seq,
            }),
            Self::ResizeAck {
                session_id,
                seq,
                cols,
                rows,
                applied,
                denied,
                owner,
            } => json!({
                "type": "resizeAck",
                "sessionId": session_id,
                "seq": seq,
                "cols": cols,
                "rows": rows,
                "applied": applied,
                "denied": denied,
                // `owner: string | null` is always present, like `exit.exitCode`: an
                // omitted key and an unclaimed grid must not read the same.
                "owner": owner.map(client_token),
            }),
            // `exitCode: number | null` is always present in the TS — emit null
            // rather than omitting the key.
            Self::Exit {
                session_id,
                exit_code,
            } => json!({
                "type": "exit", "sessionId": session_id, "exitCode": exit_code,
            }),
            Self::EditorReady { editor_id } => json!({
                "type": "editorReady", "editorId": editor_id,
            }),
            Self::TerminalReady {
                terminal_id,
                request_id,
            } => json!({
                "type": "terminalReady", "terminalId": terminal_id, "requestId": request_id,
            }),
            Self::ChangesResult {
                request_id,
                session_id,
                op,
                result,
                error,
            } => {
                let mut v = json!({
                    "type": "changesResult",
                    "requestId": request_id,
                    "sessionId": session_id,
                    "op": op,
                    "ok": error.is_none(),
                });
                if let Some(result) = result {
                    v["result"] = result.clone();
                }
                if let Some(error) = error {
                    v["error"] = json!(error);
                }
                v
            }
            Self::HostInfo {
                request_id,
                home,
                providers,
            } => json!({
                "type": "hostInfo", "requestId": request_id, "home": home, "providers": providers,
            }),
            Self::SearchResults { request_id, hits } => json!({
                "type": "searchResults",
                "requestId": request_id,
                "hits": hits.iter().map(|h| json!({
                    "sessionId": h.session_id, "snippet": h.snippet,
                })).collect::<Vec<_>>(),
            }),
            Self::Activity {
                session_id,
                state,
                notify,
                changes,
                dispatch_id,
            } => {
                let mut v = json!({
                    "type": "activity",
                    "sessionId": session_id,
                    "state": state,
                    "notify": notify,
                });
                if let Some(c) = changes {
                    v["changes"] = json!({
                        "files": c.files,
                        "additions": c.additions,
                        "deletions": c.deletions,
                    });
                }
                if let Some(d) = dispatch_id {
                    v["dispatchId"] = json!(d);
                }
                v
            }
            Self::Stuck {
                session_id,
                alert,
                dispatch_id,
            } => {
                let mut v = json!({
                    "type": "stuck",
                    "sessionId": session_id,
                    "kind": alert.kind.as_str(),
                    "run": alert.run,
                    "quietMs": alert.quiet_ms,
                    "advice": alert.advice,
                });
                if let Some(tool) = &alert.tool {
                    v["tool"] = json!(tool);
                }
                if let Some(d) = dispatch_id {
                    v["dispatchId"] = json!(d);
                }
                v
            }
            Self::ToolRecords {
                session_id,
                records,
            } => json!({
                "type": "toolRecords",
                "sessionId": session_id,
                "records": records,
            }),
            Self::Queue { snapshot } => json!({
                "type": "queue",
                // The item's own session id stays out of the items: the frame already
                // says which session this is.
                "sessionId": snapshot.session,
                "revision": snapshot.revision,
                "items": snapshot.items.iter().map(queue_item).collect::<Vec<_>>(),
            }),
            Self::SessionMeta {
                session_id,
                session,
            } => json!({
                "type": "sessionMeta", "sessionId": session_id, "session": session,
            }),
            Self::Sessions { sessions } => json!({
                "type": "sessions", "sessions": sessions,
            }),
            Self::PauseState { paused } => json!({
                "type": "pauseState", "paused": paused,
            }),
            Self::Review { session_id, result } => json!({
                "type": "review", "sessionId": session_id, "result": result,
            }),
            Self::DiffComments {
                session_id,
                comments,
            } => json!({
                "type": "diffComments", "sessionId": session_id, "comments": comments,
            }),
            Self::HeavyQueue { snapshot } => json!({
                "type": "heavyQueue",
                "slots": snapshot.slots,
                "workerCap": snapshot.worker_cap,
                "running": snapshot.running,
                "waiting": snapshot.waiting,
            }),
            Self::SessionDeleted {
                session_id,
                worktree_path,
                worktree_removed,
            } => {
                let mut v = json!({ "type": "sessionDeleted", "sessionId": session_id });
                // Omitted rather than null for a session that never had a tree: the
                // two keys travel together, and "there was nothing to reap" must not
                // read like "the reap is still pending".
                if let Some(path) = worktree_path {
                    v["worktreePath"] = json!(path);
                }
                if let Some(removed) = worktree_removed {
                    v["worktreeRemoved"] = json!(removed);
                }
                v
            }
            Self::GridChange {
                session_id,
                owner,
                cols,
                rows,
            } => json!({
                "type": "gridChange",
                "sessionId": session_id,
                "owner": owner.map(client_token),
                "cols": cols,
                "rows": rows,
            }),
            Self::Contributions { snapshot } => json!({
                "type": "contributions",
                "schemaVersion": snapshot.schema_version,
                "revision": snapshot.revision,
                "items": snapshot.items,
            }),
            Self::ContributionResult {
                contribution,
                outcome,
            } => {
                // The outcome tag is flattened in, so a client reads `outcome` off the
                // frame rather than off a nested object it has to know about.
                let mut v = json!({ "type": "contributionResult", "contribution": contribution });
                if let (Some(map), Some(fields)) = (
                    v.as_object_mut(),
                    serde_json::to_value(outcome).ok().and_then(|o| match o {
                        Value::Object(m) => Some(m),
                        _ => None,
                    }),
                ) {
                    map.extend(fields);
                }
                v
            }
            Self::Unresumable { session_id, reason } => json!({
                "type": "unresumable", "sessionId": session_id, "reason": reason,
            }),
            Self::Notes { notes } => json!({ "type": "notes", "notes": notes }),
            Self::Note { note } => json!({ "type": "note", "note": note }),
            Self::NoteResult {
                request_id,
                op,
                note,
                notes,
                total,
                error,
                field,
                current_note,
            } => {
                let mut v = json!({ "type": "noteResult", "op": op, "ok": error.is_none() });
                if let Some(request_id) = request_id {
                    v["requestId"] = json!(request_id);
                }
                if let Some(note) = note {
                    v["note"] = json!(note);
                }
                if let Some(notes) = notes {
                    v["notes"] = json!(notes);
                }
                if let Some(total) = total {
                    v["total"] = json!(total);
                }
                if let Some(error) = error {
                    v["error"] = json!(error);
                }
                if let Some(field) = field {
                    v["field"] = json!(field);
                }
                if let Some(current_note) = current_note {
                    v["currentNote"] = json!(current_note);
                }
                v
            }
            Self::Chains { chains } => json!({
                "type": "chains", "chains": chains,
            }),
            Self::Chain { chain } => json!({
                "type": "chain", "chain": chain,
            }),
            Self::ChainRemoved { slug } => json!({
                "type": "chainRemoved", "slug": slug,
            }),
            Self::ChainResult {
                request_id,
                op,
                slug,
                error,
            } => {
                let mut v = json!({ "type": "chainResult", "op": op, "ok": error.is_none() });
                if let Some(id) = request_id {
                    v["requestId"] = json!(id);
                }
                if let Some(slug) = slug {
                    v["slug"] = json!(slug);
                }
                if let Some(error) = error {
                    v["error"] = json!(error);
                }
                v
            }
            Self::Handoffs { handoffs, preview } => {
                let mut v = json!({ "type": "handoffs", "handoffs": handoffs });
                if *preview {
                    v["preview"] = json!(true);
                }
                v
            }
            Self::Handoff { handoff } => json!({ "type": "handoff", "handoff": handoff }),
            Self::HandoffResult {
                request_id,
                op,
                id,
                error,
            } => {
                let mut v = json!({ "type": "handoffResult", "op": op, "ok": error.is_none() });
                if let Some(request_id) = request_id {
                    v["requestId"] = json!(request_id);
                }
                if let Some(id) = id {
                    v["id"] = json!(id);
                }
                if let Some(error) = error {
                    v["error"] = json!(error);
                }
                v
            }
            Self::TrackedPrs { tracked } => json!({
                "type": "trackedPrs",
                "tracked": tracked.iter().map(tracked_pr).collect::<Vec<_>>(),
            }),
            Self::TrackNotification {
                tracked_id,
                pr_number,
                notification,
            } => json!({
                "type": "trackNotification",
                "trackedId": tracked_id,
                "prNumber": pr_number,
                "notification": notification,
            }),
            Self::Error {
                session_id,
                message,
            } => {
                let mut v = json!({ "type": "error", "message": message });
                if let Some(id) = session_id {
                    v["sessionId"] = json!(id);
                }
                v
            }
            Self::ReclaimConfirm {
                slot,
                session_id,
                title,
                updated_at_ms,
            } => json!({
                "type": "error",
                "code": "worktreeReclaimConfirm",
                "message": format!(
                    "Every worktree slot in this repo is taken. The oldest, {slot}, belongs to \"{title}\", updated today; reclaiming it deletes that session."
                ),
                "reclaim": {
                    "slot": slot,
                    "sessionId": session_id,
                    "title": title,
                    "updatedAt": updated_at_ms,
                },
            }),
        }
    }

    pub fn to_json(&self) -> String {
        serde_json::to_string(&self.to_value()).unwrap_or_else(|_| "{}".to_string())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use juancoded_core::model::{now_ms, ProviderId};

    fn meta() -> SessionMeta {
        SessionMeta::new(
            "s1".into(),
            ProviderId::Claude,
            "/tmp".into(),
            "tmp".into(),
            now_ms(),
            false,
        )
    }

    #[test]
    fn an_unknown_type_decodes_instead_of_failing() {
        let msg = ClientMessage::decode(r#"{"type":"steerMessage","sessionId":"x"}"#).unwrap();
        assert_eq!(
            msg,
            ClientMessage::Unknown {
                r#type: "steerMessage".into()
            }
        );
    }

    /// `line` is optional and advisory: absent, zero or negative, the editor still
    /// opens, just without a cursor position.
    #[test]
    fn an_open_editor_carries_its_line_when_it_has_a_usable_one() {
        let line = |frame: &str| match ClientMessage::decode(frame).unwrap() {
            ClientMessage::OpenEditor { line, .. } => line,
            other => panic!("expected openEditor, got {other:?}"),
        };
        let base = r#""type":"openEditor","cwd":"/tmp","file":"a.txt","cols":80,"rows":24"#;
        assert_eq!(line(&format!("{{{base},\"line\":42}}")), Some(42));
        assert_eq!(line(&format!("{{{base}}}")), None);
        assert_eq!(line(&format!("{{{base},\"line\":0}}")), None);
        assert_eq!(line(&format!("{{{base},\"line\":-3}}")), None);
    }

    #[test]
    fn malformed_json_is_still_an_error() {
        assert!(ClientMessage::decode("{not json").is_err());
    }

    #[test]
    fn create_takes_an_optional_grid_so_a_headless_client_can_omit_it() {
        let msg =
            ClientMessage::decode(r#"{"type":"create","provider":"claude","cwd":"/tmp"}"#).unwrap();
        assert_eq!(
            msg,
            ClientMessage::Create {
                provider: "claude".into(),
                cwd: "/tmp".into(),
                cols: None,
                rows: None,
                initial_input: None,
                skip_permissions: None,
                model: None,
                preset: None,
                isolate_worktree: None,
                worktree_name: None,
                workspace_checkout: None,
                reclaim_slot: None,
                dispatch_id: None,
                from_session_id: None,
                role: None,
                epic: None,
                ticket: None,
                successor_of: None,
            }
        );
    }

    #[test]
    fn create_and_track_pr_carry_the_session_they_came_from() {
        let create = ClientMessage::decode(
            r#"{"type":"create","provider":"claude","cwd":"/tmp","fromSessionId":"oracle-1","role":" tester ","ticket":" juancode-irrp "}"#,
        )
        .unwrap();
        assert!(
            matches!(&create, ClientMessage::Create { from_session_id: Some(s), role: Some(r), ticket: Some(t), .. } if s == "oracle-1" && r == "tester" && t == "juancode-irrp"),
            "{create:?}"
        );
        let rollover = ClientMessage::decode(
            r#"{"type":"create","provider":"claude","cwd":"/tmp","successorOf":"old-1"}"#,
        )
        .unwrap();
        assert!(
            matches!(&rollover, ClientMessage::Create { successor_of: Some(s), .. } if s == "old-1"),
            "{rollover:?}"
        );
        let track = ClientMessage::decode(
            r#"{"type":"trackPr","cwd":"/r","pr":{"number":7},"fromSessionId":"s-1"}"#,
        )
        .unwrap();
        assert!(
            matches!(&track, ClientMessage::TrackPr { from_session_id: Some(s), .. } if s == "s-1"),
            "{track:?}"
        );
        // Empty reads as absent, like `model`: a client that always sends the key is
        // not naming a session.
        let empty = ClientMessage::decode(
            r#"{"type":"trackPr","cwd":"/r","pr":{"number":7},"fromSessionId":""}"#,
        )
        .unwrap();
        assert!(matches!(
            empty,
            ClientMessage::TrackPr {
                from_session_id: None,
                ..
            }
        ));
    }

    #[test]
    fn create_decodes_the_model_pin_and_the_preset_name() {
        let msg = ClientMessage::decode(
            r#"{"type":"create","provider":"claude","cwd":"/tmp","model":"opus","preset":"review"}"#,
        )
        .unwrap();
        assert!(
            matches!(
                &msg,
                ClientMessage::Create { model: Some(m), preset: Some(p), .. }
                    if m == "opus" && p == "review"
            ),
            "{msg:?}"
        );
        // Both are advertised, so a client that sends them is entitled to have them
        // reach the CLI rather than be accepted and dropped.
        assert!(CAPABILITIES.contains(&"spawnModel"));
        assert!(CAPABILITIES.contains(&"spawnPreset"));
    }

    /// The name rides on the same frame as the flag, because the tree is cut here:
    /// a client that cuts its own and sends it as `cwd` leaves this core's row
    /// without a `worktree_path`, and its delete-reap reads nothing else
    /// (juancode-asnn).
    #[test]
    fn create_decodes_explicit_checkout_and_rejects_inapplicable_fields() {
        let msg = ClientMessage::decode(r#"{"type":"create","provider":"codex","cwd":"/original","workspaceCheckout":{"mode":"new","branch":"feature/exact","base":"release"}}"#).unwrap();
        assert!(matches!(msg, ClientMessage::Create {
            workspace_checkout: Some(juancoded_core::worktree::WorkspaceCheckout::New { branch: Some(branch), base: Some(base) }), ..
        } if branch == "feature/exact" && base == "release"));
        assert!(ClientMessage::decode(r#"{"type":"create","provider":"codex","cwd":"/original","workspaceCheckout":{"mode":"current","base":"ignored"}}"#).is_err());
    }

    #[test]
    fn create_decodes_the_worktree_name() {
        let msg = ClientMessage::decode(
            r#"{"type":"create","provider":"claude","cwd":"/tmp","isolateWorktree":true,"worktreeName":"a1b2c3-a"}"#,
        )
        .unwrap();
        assert!(
            matches!(
                &msg,
                ClientMessage::Create { isolate_worktree: Some(true), worktree_name: Some(n), .. }
                    if n == "a1b2c3-a"
            ),
            "{msg:?}"
        );
    }

    #[test]
    fn the_list_and_delete_frames_decode_and_are_advertised() {
        assert_eq!(
            ClientMessage::decode(r#"{"type":"listSessions"}"#).unwrap(),
            ClientMessage::ListSessions
        );
        assert_eq!(
            ClientMessage::decode(r#"{"type":"deleteSession","sessionId":"s1"}"#).unwrap(),
            ClientMessage::DeleteSession {
                session_id: "s1".into()
            }
        );
        // A delete without a session is a frame that would forget nothing, and it is
        // refused rather than answered.
        assert!(ClientMessage::decode(r#"{"type":"deleteSession"}"#).is_err());
        assert!(CAPABILITIES.contains(&"sessionList"));
        assert!(CAPABILITIES.contains(&"sessionDelete"));
    }

    #[test]
    fn the_sessions_frame_carries_whole_rows_and_no_scrollback() {
        let frame = ServerMessage::Sessions {
            sessions: vec![meta()],
        }
        .to_value();
        assert_eq!(frame["type"], "sessions");
        assert_eq!(frame["sessions"][0]["id"], "s1");
        assert_eq!(frame["sessions"][0]["cwd"], "/tmp");
        assert!(
            frame["sessions"][0].get("scrollback").is_none(),
            "the sidebar draws rows, not bytes: {frame}"
        );
    }

    /// A session that never had a worktree and one whose reap failed must not read
    /// the same: the first has nothing to clean up, the second names a directory.
    #[test]
    fn a_delete_reports_the_tree_it_reaped_and_omits_the_keys_when_there_was_none() {
        let plain = ServerMessage::SessionDeleted {
            session_id: "s1".into(),
            worktree_path: None,
            worktree_removed: None,
        }
        .to_value();
        assert_eq!(plain["type"], "sessionDeleted");
        assert_eq!(plain["sessionId"], "s1");
        assert!(plain.get("worktreePath").is_none(), "{plain}");
        assert!(plain.get("worktreeRemoved").is_none(), "{plain}");

        let failed = ServerMessage::SessionDeleted {
            session_id: "s2".into(),
            worktree_path: Some("/repo-worktrees/abc12345".into()),
            worktree_removed: Some(false),
        }
        .to_value();
        assert_eq!(failed["worktreePath"], "/repo-worktrees/abc12345");
        assert_eq!(failed["worktreeRemoved"], false);
    }

    #[test]
    fn input_and_resize_carry_an_optional_seq() {
        let with_seq =
            ClientMessage::decode(r#"{"type":"input","sessionId":"s","data":"x","seq":7}"#)
                .unwrap();
        assert_eq!(
            with_seq,
            ClientMessage::Input {
                session_id: "s".into(),
                data: "x".into(),
                seq: Some(7)
            }
        );
        let without =
            ClientMessage::decode(r#"{"type":"input","sessionId":"s","data":"x"}"#).unwrap();
        assert!(matches!(without, ClientMessage::Input { seq: None, .. }));
    }

    #[test]
    fn a_key_frame_carries_a_batch_of_names_and_an_optional_seq() {
        // Names on the wire, bytes nowhere near it (juancode-uigs): the resolution is
        // this core's, so a client cannot spell an escape sequence of its own.
        let with_seq = ClientMessage::decode(
            r#"{"type":"key","sessionId":"s","keys":["Up","Enter"],"seq":4}"#,
        )
        .unwrap();
        assert_eq!(
            with_seq,
            ClientMessage::Key {
                session_id: "s".into(),
                keys: vec!["Up".into(), "Enter".into()],
                seq: Some(4)
            }
        );
        let without =
            ClientMessage::decode(r#"{"type":"key","sessionId":"s","keys":["C-c"]}"#).unwrap();
        assert!(matches!(without, ClientMessage::Key { seq: None, .. }));
        assert!(ClientMessage::decode(r#"{"type":"key","sessionId":"s"}"#).is_err());
    }

    #[test]
    fn reactivate_is_its_own_message_not_an_attach() {
        // Decoding it as `attach` made `unresumable` unreachable: attach only reads,
        // and only a reactivate can be told there is nothing left to resume.
        let msg =
            ClientMessage::decode(r#"{"type":"reactivate","sessionId":"s","cols":80,"rows":24}"#)
                .unwrap();
        assert_eq!(
            msg,
            ClientMessage::Reactivate {
                session_id: "s".into(),
                cols: 80,
                rows: 24
            }
        );
    }

    #[test]
    fn every_advertised_capability_has_a_message_that_decodes() {
        // The lie this guards against: advertising a capability whose frame falls
        // through to `Unknown` and is silently dropped.
        let adopt = ClientMessage::decode(
            r#"{"type":"adoptExternal","provider":"claude","cliSessionId":"c-1",
                "cwd":"/tmp","startMs":1700000000000,"cols":80,"rows":24}"#,
        )
        .unwrap();
        assert_eq!(
            adopt,
            ClientMessage::AdoptExternal {
                provider: "claude".into(),
                cli_session_id: "c-1".into(),
                cwd: "/tmp".into(),
                start_ms: 1_700_000_000_000,
                cols: 80,
                rows: 24,
            }
        );
        assert!(CAPABILITIES.contains(&"adoptExternal"));
        // `queue` covers four frames, and the send button a client draws off the
        // capability is worth nothing if any one of them falls through to `Unknown`.
        for frame in [
            r#"{"type":"subscribeQueue","sessionId":"s"}"#,
            r#"{"type":"unsubscribeQueue","sessionId":"s"}"#,
            r#"{"type":"queueMessage","sessionId":"s","text":"x"}"#,
            r#"{"type":"editQueued","sessionId":"s","messageId":"q-1","text":"x"}"#,
            r#"{"type":"dequeueMessage","sessionId":"s","messageId":"q-1"}"#,
            // Same rule for `transcript`: a client feature-detecting off it must find
            // both halves of the subscription, not one.
            r#"{"type":"subscribeTranscript","sessionId":"s"}"#,
            r#"{"type":"unsubscribeTranscript","sessionId":"s"}"#,
            // And for `reaper`: a Settings stepper that reached `Unknown` would be the
            // exact failure this capability was added to end.
            r#"{"type":"setReaperPolicy","minutes":30}"#,
            r#"{"type":"setReaperProtectedIds","sessionIds":["s"]}"#,
            // And for the pair protocol v1 went without.
            r#"{"type":"listSessions"}"#,
            r#"{"type":"deleteSession","sessionId":"s"}"#,
            // And for `sessionSleep`: a pause that fell through to `Unknown` would
            // kill nothing and say nothing, which is worse than the kill it replaced.
            r#"{"type":"sleepSession","sessionId":"s"}"#,
            // And for `sessionEdit`: a rename that fell through to `Unknown` is the
            // bug this frame exists to end, silently, one layer further out.
            r#"{"type":"setMeta","sessionId":"s","title":"named"}"#,
            // And for `restartFresh`: falling through to `Unknown` would leave a
            // client that asked for a fresh conversation staring at a dead pane.
            r#"{"type":"reopenResult","sessionId":"s","cols":80,"rows":24}"#,
            r#"{"type":"restartFresh","sessionId":"s","cols":80,"rows":24}"#,
            // And for the two ephemeral panes. An `openTerminal` without its
            // `requestId` is rejected rather than answered with a made-up one: the id
            // is the client's, and inventing one is exactly the ambiguity it exists to
            // remove.
            r#"{"type":"openEditor","cwd":"/tmp","file":"a.txt","cols":80,"rows":24}"#,
            r#"{"type":"openTerminal","cwd":"/tmp","cols":80,"rows":24,"requestId":"r"}"#,
            // And for `trackedPrs`, all four of them: a client feature-detecting off
            // the capability draws a Track button, a watch list and a Dismiss on a
            // decision, and any one of them reaching `Unknown` is a control that does
            // nothing and says nothing.
            r#"{"type":"subscribeTrackedPrs"}"#,
            r#"{"type":"trackPr","cwd":"/tmp","pr":{"number":7,"title":"t","url":"u","branch":"b"}}"#,
            r#"{"type":"trackPrInSession","cwd":"/tmp","sessionId":"s","pr":{"number":7,"title":"t","url":"u","branch":"b"}}"#,
            r#"{"type":"prWebhook","repo":"owner/name","number":7}"#,
            r#"{"type":"untrackPr","trackedId":"/tmp#7"}"#,
            r#"{"type":"resolveTrackNotification","trackedId":"/tmp#7","notificationId":"n-1"}"#,
            // And for `sessionSearch`: falling through to `Unknown` would leave a
            // search box waiting forever on an answer nothing is coming for.
            r#"{"type":"searchSessions","query":"the reaper","requestId":"r"}"#,
            // And for `namedKeys`: a phone Esc button that fell through to `Unknown`
            // is a tap that does nothing, on the one surface where the alternative was
            // typing the word "Escape" into the agent's prompt box.
            r#"{"type":"key","sessionId":"s","keys":["Escape"]}"#,
            // And for `heavyQueue`, all five: a client feature-detecting off the
            // capability draws a queue, a reorder, a slot stepper and a cancel, and any
            // one of them reaching `Unknown` is a control that does nothing and says
            // nothing.
            r#"{"type":"heavyQueueSubscribe"}"#,
            r#"{"type":"heavyQueueUnsubscribe"}"#,
            r#"{"type":"heavySetPriority","pid":4242,"prio":5}"#,
            r#"{"type":"heavySetSlots","slots":2}"#,
            r#"{"type":"heavyCancel","pid":4242}"#,
            // And for `changes`, all four writes: a client feature-detecting off the
            // capability draws Commit, Push, Discard and "draft me a message", and any
            // one of them reaching `Unknown` is a button that does nothing and says
            // nothing on the one panel where doing nothing quietly is indistinguishable
            // from having discarded the file.
            r#"{"type":"sessionCommit","sessionId":"s","message":"feat: x","requestId":"r"}"#,
            r#"{"type":"sessionPush","sessionId":"s","requestId":"r"}"#,
            r#"{"type":"sessionRevert","sessionId":"s","path":"a.txt","requestId":"r"}"#,
            r#"{"type":"sessionRevert","sessionId":"s","file":"a.txt","hunkIndex":1,"requestId":"r"}"#,
            r#"{"type":"sessionCommitMessage","sessionId":"s","requestId":"r"}"#,
            // And for `github`, all three: a client feature-detecting off the
            // capability draws a review button, a comment composer and an unstage, and
            // any one of them reaching `Unknown` is a control that does nothing and
            // says nothing.
            r#"{"type":"sessionReview","sessionId":"s"}"#,
            r#"{"type":"diffCommentAdd","sessionId":"s","file":"a.rs","side":"new","line":3,"body":"why"}"#,
            r#"{"type":"diffCommentDelete","sessionId":"s"}"#,
            // And for `chains`, every frame: a badge, a rail and a context menu draw
            // off the capability, and a mutation reaching `Unknown` would be a tag that
            // silently never landed.
            r#"{"type":"subscribeChains"}"#,
            r#"{"type":"createChain","slug":"auth-rewrite","requestId":"r"}"#,
            r#"{"type":"closeChain","slug":"auth-rewrite"}"#,
            r#"{"type":"reopenChain","slug":"auth-rewrite"}"#,
            r#"{"type":"deleteChain","slug":"auth-rewrite"}"#,
            r#"{"type":"setChainParent","slug":"auth-rewrite","parent":"epic"}"#,
            r#"{"type":"setChainParent","slug":"auth-rewrite","parent":null}"#,
            r#"{"type":"setChainPinned","slug":"auth-rewrite","pinnedAt":42}"#,
            r#"{"type":"setChainPinned","slug":"auth-rewrite","pinnedAt":null}"#,
            r#"{"type":"setChainBrief","slug":"auth-rewrite","brief":"b"}"#,
            r#"{"type":"setChainBrief","slug":"auth-rewrite"}"#,
            r#"{"type":"renameChain","slug":"auth-rewrite","name":"Auth"}"#,
            r#"{"type":"setChainEpic","sessionId":"s","epic":"juancode-hd99","requestId":"r"}"#,
            r#"{"type":"setChainMember","kind":"beads","ref":"juancode-dbo.1","slug":"auth-rewrite","title":"t","url":"u"}"#,
            r#"{"type":"setChainMember","kind":"session","ref":"s","slug":null}"#,
        ] {
            assert!(
                !matches!(
                    ClientMessage::decode(frame).unwrap(),
                    ClientMessage::Unknown { .. }
                ),
                "{frame}"
            );
        }
        // And the session it names is not optional: a `trackPrInSession` that lost its
        // id would be an ordinary spawning track, which is the operation this frame
        // exists to be distinguishable from.
        assert!(ClientMessage::decode(
            r#"{"type":"trackPrInSession","cwd":"/tmp","pr":{"number":7,"title":"t","url":"u","branch":"b"}}"#
        )
        .is_err());

        // A comment with nothing to hang off is rejected rather than defaulted. Every
        // one of these fields decides where the note lands, and a default for any of
        // them is a note on a line nobody wrote.
        for frame in [
            r#"{"type":"diffCommentAdd","sessionId":"s","side":"new","line":3,"body":"why"}"#,
            r#"{"type":"diffCommentAdd","sessionId":"s","file":"a.rs","line":3,"body":"why"}"#,
            r#"{"type":"diffCommentAdd","sessionId":"s","file":"a.rs","side":"new","body":"why"}"#,
            r#"{"type":"diffCommentAdd","sessionId":"s","file":"a.rs","side":"new","line":3}"#,
            r#"{"type":"sessionReview"}"#,
        ] {
            assert!(ClientMessage::decode(frame).is_err(), "{frame}");
        }

        // A heavy mutation with nothing to act on is rejected rather than defaulted:
        // a `heavyCancel` that lost its pid must not become a cancel of pid 0, and a
        // `heavySetSlots` with no number must not become a capacity somebody invented.
        for frame in [
            r#"{"type":"heavyCancel"}"#,
            r#"{"type":"heavySetPriority","pid":4242}"#,
            r#"{"type":"heavySetSlots"}"#,
            // And a chain frame with nothing to act on: a mutation without its slug,
            // and a member whose kind this core does not know.
            r#"{"type":"createChain"}"#,
            r#"{"type":"deleteChain"}"#,
            r#"{"type":"setChainPinned","pinnedAt":1}"#,
            r#"{"type":"renameChain","slug":"a"}"#,
            r#"{"type":"setChainMember","ref":"x","slug":"a"}"#,
            r#"{"type":"setChainMember","kind":"pr","ref":"x","slug":"a"}"#,
            r#"{"type":"setChainMember","kind":"beads","slug":"a"}"#,
            // And a git write with nothing to act on. A `sessionRevert` that lost its
            // path must NOT become a discard of the tree, and a `sessionCommit` with a
            // blank message must not put words this core invented into a history.
            r#"{"type":"sessionRevert","sessionId":"s","requestId":"r"}"#,
            r#"{"type":"sessionRevert","sessionId":"s","path":"  ","requestId":"r"}"#,
            r#"{"type":"sessionCommit","sessionId":"s","message":"   ","requestId":"r"}"#,
            r#"{"type":"sessionCommit","sessionId":"s","requestId":"r"}"#,
            // And one with nowhere to send the answer.
            r#"{"type":"sessionPush","sessionId":"s"}"#,
        ] {
            assert!(ClientMessage::decode(frame).is_err(), "{frame}");
        }

        // `isolateWorktree` gates a FIELD, not a frame, so the lie it could tell is
        // one level down: the create still decodes, minus the flag, and the session
        // starts in the shared checkout under a `created` that says otherwise.
        let isolated = ClientMessage::decode(
            r#"{"type":"create","provider":"claude","cwd":"/tmp","isolateWorktree":true}"#,
        )
        .unwrap();
        assert!(
            matches!(
                isolated,
                ClientMessage::Create {
                    isolate_worktree: Some(true),
                    ..
                }
            ),
            "{isolated:?}"
        );
        for advertised in CAPABILITIES {
            assert!(
                [
                    "programStatus",
                    "inputAck",
                    "resizeAck",
                    "screen",
                    "adoptExternal",
                    "sessionMeta",
                    "gridOwner",
                    "queue",
                    "isolateWorktree",
                    "queueEdit",
                    "transcript",
                    "reaper",
                    "spawnModel",
                    "spawnPreset",
                    "sessionList",
                    "sessionDelete",
                    "sessionSleep",
                    "sessionEdit",
                    "globalPause",
                    "reopenResult",
                    "restartFresh",
                    "editor",
                    "terminal",
                    "trackedPrs",
                    // Server-to-client only: `stuck` gates a frame this core SENDS,
                    // unsolicited, so there is no client message to decode. The lie it
                    // could tell instead is advertising it and never broadcasting,
                    // which is what the conformance scenario catches.
                    "stuck",
                    "toolRecords",
                    "sessionSearch",
                    "trackPrInSession",
                    "prWebhook",
                    "namedKeys",
                    "heavyQueue",
                    "changes",
                    "github",
                    "chains",
                    "attention",
                    "chainInherit",
                    "chainAutoClose",
                    "chainHandoffs",
                    "handoffPreview",
                    "chainParent",
                    "chainEpic",
                    "chainWorkspace",
                    "chainEpicSet",
                    "workspaceCheckout",
                    "hostInfo",
                    "notes",
                ]
                .contains(advertised),
                "unimplemented capability advertised: {advertised}"
            );
        }
    }

    #[test]
    fn host_info_is_asked_with_a_request_id_and_answered_with_it() {
        assert_eq!(
            ClientMessage::decode(r#"{"type":"hostInfo","requestId":"h-1"}"#).unwrap(),
            ClientMessage::HostInfo {
                request_id: "h-1".into()
            }
        );
        assert!(ClientMessage::decode(r#"{"type":"hostInfo"}"#).is_err());
        let v = ServerMessage::HostInfo {
            request_id: "h-1".into(),
            home: "/Users/b".into(),
            providers: vec!["codex".into()],
        }
        .to_value();
        assert_eq!(v["type"], "hostInfo");
        assert_eq!(v["requestId"], "h-1");
        assert_eq!(v["home"], "/Users/b");
        assert_eq!(v["providers"], json!(["codex"]));
    }

    #[test]
    fn chain_frames_carry_the_chain_whole_and_a_result_says_whether_it_happened() {
        use juancoded_core::chain::{ChainMember, ChainState};
        let chain = Chain {
            id: "test-id".into(),
            name: "auth-rewrite".into(),
            slug: "auth-rewrite".into(),
            state: ChainState::Inactive,
            created_at: 1,
            closed_at: Some(2),
            parent: None,
            epic: None,
            pinned_at: None,
            brief: None,
            active_at: 0,
            idle_closed: false,
            members: vec![ChainMember {
                kind: ChainMemberKind::TrackedPr,
                ref_id: "/repo#7".into(),
                title: None,
                url: None,
                added_at: 3,
                done: false,
                role: None,
                ticket: None,
            }],
        };
        // Pin and brief ride on the chain only when set, so an old client's frame is
        // unchanged and a new one reads them (juancode-lrb3.1).
        let mut pinned = chain.clone();
        pinned.pinned_at = Some(42);
        pinned.brief = Some("Rotate keys".into());
        let value = ServerMessage::Chain { chain: pinned }.to_value();
        assert_eq!(value["chain"]["pinnedAt"], json!(42));
        assert_eq!(value["chain"]["brief"], json!("Rotate keys"));
        assert_eq!(
            ServerMessage::Chain { chain }.to_value(),
            json!({
                "type": "chain",
                "chain": {
                    "id": "test-id", "name": "auth-rewrite",
                    "slug": "auth-rewrite", "state": "inactive", "createdAt": 1, "closedAt": 2,
                    "members": [{ "kind": "tracked_pr", "ref": "/repo#7", "addedAt": 3 }],
                },
            })
        );
        assert_eq!(
            ServerMessage::ChainResult {
                request_id: Some("r".into()),
                op: "create",
                slug: Some("a".into()),
                error: Some("chain-exists".into()),
            }
            .to_value(),
            json!({
                "type": "chainResult", "requestId": "r", "op": "create", "slug": "a",
                "ok": false, "error": "chain-exists",
            })
        );
        assert_eq!(
            ServerMessage::ChainResult {
                request_id: None,
                op: "delete",
                slug: None,
                error: None,
            }
            .to_value(),
            json!({ "type": "chainResult", "op": "delete", "ok": true })
        );
        assert_eq!(
            ClientMessage::decode(
                r#"{"type":"setChainMember","kind":"linear","ref":"ENG-1","title":"t"}"#
            )
            .unwrap(),
            ClientMessage::SetChainMember {
                kind: ChainMemberKind::Linear,
                ref_id: "ENG-1".into(),
                slug: None,
                title: Some("t".into()),
                url: None,
                done: None,
                ticket: None,
                request_id: None,
            }
        );
        let ClientMessage::SetChainMember { done, ticket, .. } = ClientMessage::decode(
            r#"{"type":"setChainMember","kind":"beads","ref":"x-1","slug":"a","done":true,"ticket":"juancode-irrp"}"#,
        )
        .unwrap() else {
            panic!()
        };
        assert_eq!(done, Some(true));
        assert_eq!(ticket.as_deref(), Some("juancode-irrp"));
    }

    #[test]
    fn notes_decode_validate_and_encode_the_revision_contract() {
        assert!(CAPABILITIES.contains(&"notes"));
        let created = ClientMessage::decode(r#"{"type":"createNote","requestId":"c1","title":"Title","body":"Body","targetDate":"2024-02-29","projectCwd":"/gone","beadsIssueId":null,"chainId":null}"#).unwrap();
        assert!(matches!(
            created,
            ClientMessage::CreateNote {
                fields: NoteFields {
                    state: NoteState::Active,
                    ..
                },
                ..
            }
        ));
        let searched = ClientMessage::decode(r#"{"type":"searchNotes","query":" title ","state":"all","targetDateFrom":"2024-01-01","targetDateTo":"2024-12-31","limit":100,"offset":2}"#).unwrap();
        assert!(
            matches!(searched, ClientMessage::SearchNotes { search, .. } if search.state.is_none() && search.limit == 100 && search.offset == 2)
        );
        for (frame, bad) in [
            (
                r#"{"type":"searchNotes","targetDateFrom":"2023-02-29"}"#,
                "targetDateFrom",
            ),
            (r#"{"type":"searchNotes","limit":0}"#, "limit"),
            (r#"{"type":"searchNotes","state":"gone"}"#, "state"),
            (r#"{"type":"createNote","title":"t"}"#, "body"),
            (
                r#"{"type":"updateNote","id":"n1","title":"t","body":"b","state":"active"}"#,
                "revision",
            ),
            (
                r#"{"type":"updateNote","id":"n1","revision":1,"title":"t","body":"b","state":"active","targetDate":null,"projectCwd":null,"beadsIssueId":null}"#,
                "chainId",
            ),
        ] {
            assert!(
                matches!(ClientMessage::decode(frame).unwrap(), ClientMessage::InvalidNote { field, .. } if field == bad),
                "{frame}"
            );
        }
        let cleared = ClientMessage::decode(r#"{"type":"updateNote","id":"n1","revision":1,"title":"t","body":"b","state":"archived","targetDate":null,"projectCwd":null,"beadsIssueId":null,"chainId":null}"#).unwrap();
        assert!(matches!(
            cleared,
            ClientMessage::UpdateNote {
                revision: 1,
                fields: NoteFields {
                    state: NoteState::Archived,
                    chain_id: None,
                    ..
                },
                ..
            }
        ));
        let note = Note {
            id: "n1".into(),
            title: "User".into(),
            body: "current".into(),
            target_date: None,
            project_cwd: None,
            beads_issue_id: None,
            chain_id: None,
            state: NoteState::Active,
            created_at: 1,
            updated_at: 2,
            revision: 2,
        };
        assert_eq!(
            ServerMessage::NoteResult {
                request_id: Some("u1".into()),
                op: "update",
                note: None,
                notes: None,
                total: None,
                error: Some("note-conflict".into()),
                field: None,
                current_note: Some(Box::new(note.clone())),
            }
            .to_value(),
            json!({
                "type":"noteResult", "requestId":"u1", "op":"update", "ok":false,
                "error":"note-conflict", "currentNote":note,
            })
        );
    }

    #[test]
    fn handoff_wire_contract_keeps_delivery_separate_from_acknowledgement() {
        let message = ClientMessage::decode(r#"{"type":"createHandoff","requestId":"r1","handoff":{"id":"h1","chainSlug":"chain-a","source":{"kind":"human"},"target":{"kind":"session","sessionId":"s1"},"beadsIssue":"juancode-043.1","summary":"Continue","createdAt":1,"updatedAt":1,"state":"pending","delivery":"not_sent"}}"#).unwrap();
        assert!(matches!(message, ClientMessage::CreateHandoff { .. }));
        assert!(CAPABILITIES.contains(&"chainHandoffs"));
        assert_eq!(
            ServerMessage::HandoffResult {
                request_id: Some("r1".into()),
                op: "markDelivered",
                id: Some("h1".into()),
                error: None
            }
            .to_value(),
            json!({"type":"handoffResult","requestId":"r1","op":"markDelivered","id":"h1","ok":true})
        );
    }

    #[test]
    fn a_search_defaults_its_limit_and_insists_on_an_id_to_answer_under() {
        assert_eq!(
            ClientMessage::decode(r#"{"type":"searchSessions","query":"reaper","requestId":"r"}"#)
                .unwrap(),
            ClientMessage::SearchSessions {
                query: "reaper".into(),
                limit: DEFAULT_SEARCH_LIMIT,
                request_id: "r".into(),
            }
        );
        // No `requestId` is refused rather than answered under an invented one, the
        // same rule `openTerminal` follows: the id is how a client tells this answer
        // from the two stale ones behind it.
        assert!(ClientMessage::decode(r#"{"type":"searchSessions","query":"reaper"}"#).is_err());
        assert!(ClientMessage::decode(r#"{"type":"searchSessions","requestId":"r"}"#).is_err());
    }

    #[test]
    fn search_results_go_out_as_ids_and_snippets() {
        let frame = ServerMessage::SearchResults {
            request_id: "r-1".into(),
            hits: vec![SearchHit {
                session_id: "s-1".into(),
                snippet: "the [reaper] window".into(),
            }],
        }
        .to_json();
        let v: Value = serde_json::from_str(&frame).unwrap();
        assert_eq!(v["type"], "searchResults");
        assert_eq!(v["requestId"], "r-1");
        assert_eq!(v["hits"][0]["sessionId"], "s-1");
        assert_eq!(v["hits"][0]["snippet"], "the [reaper] window");
        // No session row rides along: the client that asked already holds every one.
        assert!(v["hits"][0].get("title").is_none(), "{v}");
    }

    #[test]
    fn the_reaper_policy_frame_carries_both_spellings_of_the_window() {
        // The Settings stepper speaks minutes; anything that needs to be exact — a
        // conformance run, a window shorter than a minute — needs the precise unit.
        assert_eq!(
            ClientMessage::decode(r#"{"type":"setReaperPolicy","minutes":30}"#).unwrap(),
            ClientMessage::SetReaperPolicy {
                minutes: Some(30),
                window_ms: None,
                max_live: None,
            }
        );
        assert_eq!(
            ClientMessage::decode(r#"{"type":"setReaperPolicy","windowMs":1500,"maxLive":4}"#)
                .unwrap(),
            ClientMessage::SetReaperPolicy {
                minutes: None,
                window_ms: Some(1_500),
                max_live: Some(4),
            }
        );
        // Every field optional: a client with only a stepper does not have to invent a
        // ceiling, and one with only a ceiling does not have to resend a window.
        assert_eq!(
            ClientMessage::decode(r#"{"type":"setReaperPolicy"}"#).unwrap(),
            ClientMessage::SetReaperPolicy {
                minutes: None,
                window_ms: None,
                max_live: None,
            }
        );
    }

    #[test]
    fn an_absent_protected_list_is_an_empty_one() {
        // "Protect nothing" and "I sent no list" mean the same thing to a set that is
        // replaced wholesale, and a client clearing its selection sends exactly this.
        assert_eq!(
            ClientMessage::decode(r#"{"type":"setReaperProtectedIds"}"#).unwrap(),
            ClientMessage::SetReaperProtectedIds {
                session_ids: Vec::new(),
            }
        );
        assert_eq!(
            ClientMessage::decode(r#"{"type":"setReaperProtectedIds","sessionIds":["a","b"]}"#)
                .unwrap(),
            ClientMessage::SetReaperProtectedIds {
                session_ids: vec!["a".into(), "b".into()],
            }
        );
    }

    #[test]
    fn the_contribution_frames_decode_even_though_the_capability_is_withheld() {
        // Same shape as `queue`: the daemon half is complete and nothing renders a
        // descriptor yet, so the capability stays off while the frames work for
        // anything that asks for them by name.
        assert!(!CAPABILITIES.contains(&"contributions"));
        assert_eq!(
            ClientMessage::decode(r#"{"type":"subscribeContributions"}"#).unwrap(),
            ClientMessage::SubscribeContributions
        );
        assert_eq!(
            ClientMessage::decode(r#"{"type":"unsubscribeContributions"}"#).unwrap(),
            ClientMessage::UnsubscribeContributions
        );
        assert_eq!(
            ClientMessage::decode(
                r#"{"type":"activateContribution","contribution":"session.menu.interrupt",
                    "target":"s-1","payload":{"why":"stuck"}}"#
            )
            .unwrap(),
            ClientMessage::ActivateContribution {
                contribution: "session.menu.interrupt".into(),
                target: Some("s-1".into()),
                payload: json!({ "why": "stuck" }),
            }
        );
        // A target and a payload are both optional: a command has neither.
        assert_eq!(
            ClientMessage::decode(r#"{"type":"activateContribution","contribution":"c"}"#).unwrap(),
            ClientMessage::ActivateContribution {
                contribution: "c".into(),
                target: None,
                payload: Value::Null,
            }
        );
    }

    #[test]
    fn an_activation_with_no_contribution_named_is_an_error_not_a_silent_drop() {
        assert!(ClientMessage::decode(r#"{"type":"activateContribution"}"#).is_err());
    }

    #[test]
    fn a_contributions_frame_carries_the_schema_version_and_the_revision() {
        let snapshot = juancoded_cordis::ContributionSnapshot {
            schema_version: 1,
            revision: 4,
            items: vec![juancoded_cordis::Contribution::new(
                "goals.section",
                juancoded_cordis::Placement::SidebarSection {
                    title: "Goals".into(),
                    icon: None,
                    collapsible: true,
                },
            )],
        };
        let v = ServerMessage::Contributions { snapshot }.to_value();
        assert_eq!(v["type"], "contributions");
        assert_eq!(v["schemaVersion"], 1);
        assert_eq!(v["revision"], 4);
        assert_eq!(v["items"][0]["id"], "goals.section");
        assert_eq!(v["items"][0]["surface"], "sidebarSection");
    }

    #[test]
    fn a_contribution_result_reads_its_outcome_off_the_frame() {
        let v = ServerMessage::ContributionResult {
            contribution: "c".into(),
            outcome: ActivationOutcome::refused("no session named"),
        }
        .to_value();
        assert_eq!(v["type"], "contributionResult");
        assert_eq!(v["contribution"], "c");
        assert_eq!(v["outcome"], "refused");
        assert_eq!(v["reason"], "no session named");

        let handled = ServerMessage::ContributionResult {
            contribution: "c".into(),
            outcome: ActivationOutcome::Unhandled,
        }
        .to_value();
        assert_eq!(handled["outcome"], "unhandled");
    }

    #[test]
    fn the_queue_frames_decode_and_the_capability_says_they_are_answered() {
        // Advertised now that delivery landed: a client may switch its send button on
        // off this name and expect the message to be typed.
        assert!(CAPABILITIES.contains(&"queue"));
        assert_eq!(
            ClientMessage::decode(r#"{"type":"subscribeQueue","sessionId":"s"}"#).unwrap(),
            ClientMessage::SubscribeQueue {
                session_id: "s".into()
            }
        );
        assert_eq!(
            ClientMessage::decode(r#"{"type":"unsubscribeQueue","sessionId":"s"}"#).unwrap(),
            ClientMessage::UnsubscribeQueue {
                session_id: "s".into()
            }
        );
        assert_eq!(
            ClientMessage::decode(r#"{"type":"queueMessage","sessionId":"s","text":"ship it"}"#)
                .unwrap(),
            ClientMessage::QueueMessage {
                session_id: "s".into(),
                text: "ship it".into()
            }
        );
        assert_eq!(
            ClientMessage::decode(
                r#"{"type":"editQueued","sessionId":"s","messageId":"q-1","text":"revised"}"#
            )
            .unwrap(),
            ClientMessage::EditQueued {
                session_id: "s".into(),
                message_id: "q-1".into(),
                text: "revised".into()
            }
        );
        assert_eq!(
            ClientMessage::decode(r#"{"type":"dequeueMessage","sessionId":"s","messageId":"q-1"}"#)
                .unwrap(),
            ClientMessage::DequeueMessage {
                session_id: "s".into(),
                message_id: "q-1".into()
            }
        );
    }

    #[test]
    fn a_queue_frame_missing_its_own_required_field_is_an_error_not_a_silent_drop() {
        assert!(ClientMessage::decode(r#"{"type":"queueMessage","sessionId":"s"}"#).is_err());
        assert!(ClientMessage::decode(r#"{"type":"dequeueMessage","sessionId":"s"}"#).is_err());
        assert!(ClientMessage::decode(r#"{"type":"subscribeQueue"}"#).is_err());
        // An edit needs both halves of its address and the replacement, and a missing
        // one must not decode to an edit of something else with an empty string.
        assert!(ClientMessage::decode(
            r#"{"type":"editQueued","sessionId":"s","messageId":"q-1"}"#
        )
        .is_err());
        assert!(
            ClientMessage::decode(r#"{"type":"editQueued","sessionId":"s","text":"x"}"#).is_err()
        );
    }

    #[test]
    fn a_queue_snapshot_carries_the_ordered_list_the_revision_and_each_items_state() {
        use juancoded_cordis::services::queue::{QueueApi, SessionQueues};
        // A pinned epoch, so the ids in this test cannot collide with another run's.
        let queue = SessionQueues::with_epoch("test");
        let first = queue.enqueue("s1", Content::text("first"), "telegram");
        queue.enqueue("s1", Content::keys("esc", vec![0x1b]), "native");

        let v = ServerMessage::Queue {
            snapshot: queue.snapshot("s1"),
        }
        .to_value();
        assert_eq!(v["type"], "queue");
        assert_eq!(v["sessionId"], "s1");
        // Two mutations, so the revision a client compares against is 2.
        assert_eq!(v["revision"], 2);

        let items = v["items"].as_array().unwrap();
        assert_eq!(items.len(), 2);
        // Insertion order is delivery order, and the frame is the whole list.
        assert_eq!(items[0]["id"], first.id.as_str());
        assert_eq!(items[0]["kind"], "text");
        assert_eq!(items[0]["text"], "first");
        // The source survives onto the wire: an edited message is still the message
        // that arrived from that surface, and a client renders where it came from.
        assert_eq!(items[0]["source"], "telegram");
        assert_eq!(items[0]["state"], "pending");
        assert!(items[0]["createdAt"].is_i64());
        // The session is named once, on the frame; the item's own copy is ours.
        assert!(items[0].get("sessionId").is_none());

        // A keypress has a label and a count, never the bytes: nothing a client can do
        // with a control sequence is a thing it should be doing.
        assert_eq!(items[1]["kind"], "keys");
        assert_eq!(items[1]["label"], "esc");
        assert_eq!(items[1]["bytes"], 1);
        assert!(items[1].get("text").is_none());

        // A claim is visible, because it is the difference between a row a client may
        // still offer an edit on and one whose text is already in the agent's box.
        let claim = queue.claim_next("s1").expect("the head is claimable");
        let v = ServerMessage::Queue {
            snapshot: queue.snapshot("s1"),
        }
        .to_value();
        assert_eq!(v["items"][0]["state"], "inFlight");
        drop(claim);

        let v = ServerMessage::Queue {
            snapshot: SessionQueues::with_epoch("test").snapshot("never-queued-to"),
        }
        .to_value();
        assert!(
            v["items"].as_array().unwrap().is_empty(),
            "an empty queue is an empty list, not a missing key"
        );
        assert_eq!(v["revision"], 0, "a queue nobody has touched is at zero");
    }

    #[test]
    fn set_skip_permissions_decodes_with_the_grid_to_restart_at() {
        let msg = ClientMessage::decode(
            r#"{"type":"setSkipPermissions","sessionId":"s","skipPermissions":true,
                "cols":80,"rows":24}"#,
        )
        .unwrap();
        assert_eq!(
            msg,
            ClientMessage::SetSkipPermissions {
                session_id: "s".into(),
                skip_permissions: true,
                cols: 80,
                rows: 24
            }
        );
    }

    #[test]
    fn server_info_leads_with_the_version_and_an_honest_capability_list() {
        let v = ServerMessage::ServerInfo {
            client_id: 7,
            identity: Arc::new(DaemonIdentity::capture(40)),
        }
        .to_value();
        assert_eq!(v["type"], "serverInfo");
        assert_eq!(v["protocolVersion"], 1);
        // The token a client recognises itself by in an `owner` field.
        assert_eq!(v["clientId"], client_token(7));
        let caps: Vec<String> = v["capabilities"]
            .as_array()
            .unwrap()
            .iter()
            .map(|c| c.as_str().unwrap().into())
            .collect();
        assert!(caps.contains(&"screen".to_string()));
        assert!(caps.contains(&"queue".to_string()));
        assert!(caps.contains(&"trackedPrs".to_string()));
        // Not implemented yet — and the list must not claim otherwise. The daemon side
        // of `contributions` is complete, but nothing renders a descriptor, so the
        // capability stays withheld until something draws the chrome it promises.
        assert!(!caps.contains(&"contributions".to_string()));
        // Staleness is decidable from frame 0 or not at all: by the time a client
        // has drawn a session list it has already believed the daemon.
        assert_eq!(v["daemon"]["pid"], std::process::id());
        assert_eq!(v["daemon"]["sessionsPerProject"], 40);
        assert!(v["daemon"]["startedAt"].is_i64());
    }

    #[test]
    fn exit_emits_a_null_code_rather_than_omitting_the_key() {
        let v = ServerMessage::Exit {
            session_id: "s".into(),
            exit_code: None,
        }
        .to_value();
        assert!(v.get("exitCode").is_some());
        assert!(v["exitCode"].is_null());
    }

    #[test]
    fn error_omits_the_session_id_when_there_is_none() {
        let v = ServerMessage::Error {
            session_id: None,
            message: "boom".into(),
        }
        .to_value();
        assert!(v.get("sessionId").is_none());
        let v = ServerMessage::Error {
            session_id: Some("s".into()),
            message: "boom".into(),
        }
        .to_value();
        assert_eq!(v["sessionId"], "s");
    }

    #[test]
    fn a_reclaim_question_is_an_error_a_client_can_recognise() {
        let v = ServerMessage::ReclaimConfirm {
            slot: "/r-worktrees/slot-03".into(),
            session_id: "abc".into(),
            title: "fix login".into(),
            updated_at_ms: 42,
        }
        .to_value();
        assert_eq!(v["type"], "error");
        assert_eq!(v["code"], "worktreeReclaimConfirm");
        assert!(
            v.get("sessionId").is_none(),
            "it answers the create, not a session"
        );
        assert_eq!(v["reclaim"]["sessionId"], "abc");
        assert_eq!(v["reclaim"]["updatedAt"], 42);
        let create = ClientMessage::decode(
            r#"{"type":"create","provider":"claude","cwd":"/tmp","isolateWorktree":true,"reclaimSlot":true}"#,
        )
        .unwrap();
        assert!(matches!(
            create,
            ClientMessage::Create {
                reclaim_slot: Some(true),
                ..
            }
        ));
    }

    #[test]
    fn tool_records_is_flat_and_carries_the_rows_as_given() {
        // The Swift decoder (`MapCurrentAction.records(frame:)`) reads exactly these
        // keys; its test decodes this same literal.
        let row = json!({ "seq": 7, "role": "toolCall", "tool": "Edit", "atMs": 1000,
                          "text": "{\"file_path\":\"/a/b.swift\"}" });
        let v = ServerMessage::ToolRecords {
            session_id: "s-1".into(),
            records: vec![row.clone()],
        }
        .to_value();
        assert_eq!(
            v,
            json!({ "type": "toolRecords", "sessionId": "s-1", "records": [row] })
        );
        assert!(CAPABILITIES.contains(&"toolRecords"));
    }

    #[test]
    fn activity_snake_cases_waiting_input_and_omits_an_absent_dispatch() {
        let v = ServerMessage::Activity {
            session_id: "s".into(),
            state: SessionActivity::WaitingInput,
            notify: true,
            changes: None,
            dispatch_id: None,
        }
        .to_value();
        assert_eq!(v["state"], "waiting_input");
        assert!(v.get("dispatchId").is_none());
        assert!(v.get("changes").is_none(), "no rollup means no key");
    }

    #[test]
    fn activity_carries_the_change_rollup_when_one_was_computed() {
        let v = ServerMessage::Activity {
            session_id: "s".into(),
            state: SessionActivity::Idle,
            notify: true,
            changes: Some(ChangeStat {
                files: 3,
                additions: 120,
                deletions: 44,
                signature: "ignored on the wire".into(),
            }),
            dispatch_id: Some("d-1".into()),
        }
        .to_value();
        assert_eq!(v["changes"]["files"], 3);
        assert_eq!(v["changes"]["additions"], 120);
        assert_eq!(v["changes"]["deletions"], 44);
        assert_eq!(v["dispatchId"], "d-1");
        // The debounce signature is ours, not the client's.
        assert!(v["changes"].get("signature").is_none());
    }

    #[test]
    fn a_transcript_frame_says_whether_it_is_a_replay_and_carries_records_verbatim() {
        let records = vec![
            json!({"session":"s1","source":"claude-jsonl","seq":0,"kind":"turnStart","prompt":"go"}),
            json!({"session":"s1","source":"claude-jsonl","seq":1,"kind":"assistant","text":"ok"}),
        ];
        let v = ServerMessage::Transcript {
            session_id: "s1".into(),
            replay: true,
            records: records.clone(),
        }
        .to_value();
        assert_eq!(v["type"], "transcript");
        assert_eq!(v["sessionId"], "s1");
        assert_eq!(v["replay"], true);
        // Verbatim: the eight typed events are the transcripts crate's contract, and
        // the wire re-shaping them would give a client a third spelling to learn.
        assert_eq!(v["records"], json!(records));
        // `seq` is what a client orders and de-duplicates by, so it has to survive.
        assert_eq!(v["records"][1]["seq"], 1);

        let live = ServerMessage::Transcript {
            session_id: "s1".into(),
            replay: false,
            records: Vec::new(),
        }
        .to_value();
        assert_eq!(live["replay"], false);
        assert_eq!(live["records"], json!([]));
    }

    #[test]
    fn attached_carries_the_scrollback_and_the_session_row() {
        let v = ServerMessage::Attached {
            session_id: "s1".into(),
            scrollback: "prior output".into(),
            session: meta(),
            grid: Some((80, 24)),
        }
        .to_value();
        assert_eq!(v["scrollback"], "prior output");
        assert_eq!(v["grid"], json!([80, 24]));
        assert_eq!(v["session"]["provider"], "claude");
    }

    #[test]
    fn resize_ack_reports_applied_and_denied_separately() {
        let v = ServerMessage::ResizeAck {
            session_id: "s".into(),
            seq: 3,
            cols: 100,
            rows: 30,
            applied: false,
            denied: true,
            owner: Some(4),
        }
        .to_value();
        assert_eq!(v["applied"], false);
        assert_eq!(v["denied"], true);
        assert_eq!(v["cols"], 100);
        // A denied client is told who to wait for, not only that it lost.
        assert_eq!(v["owner"], client_token(4));
    }

    #[test]
    fn an_unclaimed_grid_emits_a_null_owner_rather_than_omitting_the_key() {
        let v = ServerMessage::ResizeAck {
            session_id: "s".into(),
            seq: 1,
            cols: 80,
            rows: 24,
            applied: false,
            denied: false,
            owner: None,
        }
        .to_value();
        assert!(v.get("owner").is_some());
        assert!(v["owner"].is_null());
        let v = ServerMessage::GridChange {
            session_id: "s".into(),
            owner: None,
            cols: 80,
            rows: 24,
        }
        .to_value();
        assert!(v.get("owner").is_some(), "a release is a null owner");
        assert!(v["owner"].is_null());
    }

    #[test]
    fn session_meta_carries_the_whole_row_so_a_client_replaces_it_wholesale() {
        let v = ServerMessage::SessionMeta {
            session_id: "s1".into(),
            session: meta(),
        }
        .to_value();
        assert_eq!(v["type"], "sessionMeta");
        assert_eq!(v["sessionId"], "s1");
        assert_eq!(v["session"]["id"], "s1");
        assert_eq!(v["session"]["cwd"], "/tmp");
    }

    #[test]
    fn resize_take_is_opt_in_and_release_grid_parses() {
        let plain =
            ClientMessage::decode(r#"{"type":"resize","sessionId":"s","cols":80,"rows":24}"#)
                .unwrap();
        assert!(matches!(plain, ClientMessage::Resize { take: false, .. }));
        let take = ClientMessage::decode(
            r#"{"type":"resize","sessionId":"s","cols":58,"rows":40,"take":true}"#,
        )
        .unwrap();
        assert!(matches!(
            take,
            ClientMessage::Resize {
                take: true,
                cols: 58,
                ..
            }
        ));
        let release = ClientMessage::decode(r#"{"type":"releaseGrid","sessionId":"s"}"#).unwrap();
        assert!(matches!(release, ClientMessage::ReleaseGrid { session_id } if session_id == "s"));
    }

    #[test]
    fn a_grid_change_names_the_owner_and_the_grid_it_holds() {
        let v = ServerMessage::GridChange {
            session_id: "s1".into(),
            owner: Some(2),
            cols: 100,
            rows: 30,
        }
        .to_value();
        assert_eq!(v["type"], "gridChange");
        assert_eq!(v["sessionId"], "s1");
        assert_eq!(v["owner"], client_token(2));
        assert_eq!(v["cols"], 100);
        assert_eq!(v["rows"], 30);
    }
}
