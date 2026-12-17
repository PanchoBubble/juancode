//! The plugins the daemon boots. Providers first, glue second.
//!
//! Every one of these is a value implementing [`crate::plugin::Plugin`]; none of them
//! is referenced by name from anywhere but an entry list, which is what makes the
//! composition a config question rather than a code question.

mod activity_log;
mod core_pty;
mod goal;
mod input_guard;
mod pr_notify_filter;
mod pty_to_grid;
// Public because the client-discipline half of the queue contract lives under it.
pub mod queue;
mod session_chrome;
mod transcript_claude;
mod transcript_codex;
mod transcript_cursor;
mod transcript_opencode;
mod vt_terminal;

pub use activity_log::ActivityLog;
pub use core_pty::CorePty;
pub use goal::{SessionGoal, SqliteGoalJournal};
pub use input_guard::InputGuard;
pub use pr_notify_filter::PrNotifyFilter;
pub use pty_to_grid::PtyToGrid;
pub use queue::{
    QueueChanged, SteeringQueue, EDIT_ID as QUEUE_EDIT_ID, REMOVE_ID as QUEUE_REMOVE_ID,
};
pub use session_chrome::{SessionChrome, INTERRUPT_ID};
pub use transcript_claude::TranscriptClaude;
pub use transcript_codex::TranscriptCodex;
pub use transcript_cursor::TranscriptCursor;
pub use transcript_opencode::TranscriptOpencode;
pub use vt_terminal::VtTerminal;

use std::sync::Arc;

use crate::entry::{Entry, EntryList};
use crate::loader::Loader;

/// Register every built-in plugin with a loader. Registering does not mount: the entry
/// list decides what runs.
pub fn register_builtins(loader: &mut Loader) {
    loader
        .register(Arc::new(VtTerminal))
        .register(Arc::new(CorePty))
        .register(Arc::new(InputGuard))
        .register(Arc::new(PtyToGrid))
        .register(Arc::new(PrNotifyFilter))
        .register(Arc::new(ActivityLog))
        .register(Arc::new(SessionChrome))
        .register(Arc::new(SteeringQueue))
        .register(Arc::new(SessionGoal))
        .register(Arc::new(crate::services::transcripts::Transcripts))
        .register(Arc::new(TranscriptClaude))
        .register(Arc::new(TranscriptCodex))
        .register(Arc::new(TranscriptCursor))
        .register(Arc::new(TranscriptOpencode));
}

/// The tree the daemon boots by default. `activity-log` is in it and stays PENDING
/// until a transcripts service exists, which is the state `dump-config` has to make
/// visible rather than swallow. `session-chrome` is in it because the session row's
/// own decorations go through the contribution contract like anyone else's.
pub fn default_entries() -> EntryList {
    EntryList::new()
        .push(Entry::new("terminal", "vt-terminal"))
        .push(Entry::new("pty", "core-pty"))
        .push(Entry::new("input-guard", "input-guard"))
        .push(Entry::new("pty-to-grid", "pty-to-grid"))
        .push(Entry::new("activity-log", "activity-log"))
        .push(Entry::new("session-chrome", "session-chrome"))
        // The tracked-PR notification rules (juancode-2vlz). In the default tree
        // because a poller that pings on raw activity is the noisy default, and an
        // entry because whose PRs are worth a ping is one person's opinion: `disabled
        // = true` here restores the unfiltered poller with nothing left behind.
        .push(Entry::new("pr-notify-filter", "pr-notify-filter"))
}
