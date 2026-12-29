//! Shared scaffolding for the state-layer regression tests.
//!
//! Every test here drives the real tree — real cordis services, a real pty, a real
//! `alacritty_terminal` grid, a real SQLite file — with a two-line shell loop
//! standing in for a provider CLI. It reads a line and prints it back, so a test can
//! paint any screen it needs, escape sequences included.
//!
//! It turns the tty's own echo off first, and it says so before a test may write, and
//! both halves matter. With echo on, every write reaches the grid twice, once from
//! the line discipline and once from the child, and the two copies can interleave with
//! a later write or land either side of a screen assertion. Turning echo off is not
//! enough on its own, because the child needs a moment to do it: `create` waits for the
//! stand-in's ready marker, so a test asserting on screen state is never asserting on a
//! race it created itself.
#![allow(dead_code)]

use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use juancoded_cordis::services::queue::{QueueApi, QueueService};
use juancoded_cordis::Loader;
use juancoded_core::model::ProviderId;
use juancoded_state::registry::{CreateRequest, SessionEvent};
use juancoded_state::SessionsApi;
use tokio::sync::broadcast::Receiver;

/// The stand-in CLI: echo off, say so, then one line in, one line out.
const ECHO_LOOP: &str = "stty -echo 2>/dev/null; printf '\\033]777;juancoded-ready\\007'; \
                         while IFS= read -r line; do printf '%s\r\n' \"$line\"; done";

/// How the stand-in says echo is off. An OSC number nobody implements, so it reaches
/// the scrollback and leaves the grid untouched: a test asserting on a screen must not
/// have to account for the handshake that got it there.
const READY: &str = "juancoded-ready";

/// A booted tree plus the store file it is using, so a test can drop it and boot a
/// second tree over the same file.
pub struct Harness {
    pub sessions: Arc<dyn SessionsApi>,
    loader: Option<Loader>,
    pub store: PathBuf,
    pub dir: PathBuf,
    /// Sessions kept per project, carried across a restart so a second tree enforces
    /// the same cap the first one did. 0 — the default everywhere but the retention
    /// tests — keeps everything.
    retention: usize,
    /// A restart hands the store file to the next tree, so its own drop must leave
    /// the directory alone.
    keep_dir: bool,
}

impl Harness {
    /// A fresh tree over a fresh store directory named after `label`.
    pub fn new(label: &str) -> Self {
        Self::keeping(label, 0)
    }

    /// A fresh tree that enforces a per-project cap of `retention`.
    pub fn keeping(label: &str, retention: usize) -> Self {
        let dir = std::env::temp_dir().join(format!(
            "juancoded-state-{label}-{}-{:?}",
            std::process::id(),
            std::thread::current().id()
        ));
        std::fs::remove_dir_all(&dir).ok();
        std::fs::create_dir_all(&dir).expect("scratch dir");
        let store = dir.join("state.db");
        Self::reopen_keeping(dir, store, retention)
    }

    /// A tree over an existing store: the "daemon restarted" case.
    pub fn reopen(dir: PathBuf, store: PathBuf) -> Self {
        Self::reopen_keeping(dir, store, 0)
    }

    pub fn reopen_keeping(dir: PathBuf, store: PathBuf, retention: usize) -> Self {
        let mut entries = juancoded_state::test_entries_at(
            store.to_str().expect("utf8 store path"),
            "/bin/sh",
            &["-c", ECHO_LOOP],
        );
        if retention > 0 {
            entries.set_config(
                "sessions",
                serde_json::json!({
                    "program": "/bin/sh",
                    "args": ["-c", ECHO_LOOP],
                    "retention": retention,
                }),
            );
        }
        let (loader, report, sessions) =
            juancoded_state::boot_with(&entries).expect("the tree mounts");
        // Every row in the daemon's tree has its providers now that `transcripts` is
        // mounted, so anything pending here is a mounting bug rather than the standing
        // example it used to be.
        assert!(report.pending.is_empty(), "{:?}", report.diagnostics());
        Self {
            sessions,
            loader: Some(loader),
            store,
            dir,
            retention,
            keep_dir: false,
        }
    }

    /// The queue the delivery pump drains, as the daemon mounts it.
    pub fn queue(&self) -> Arc<dyn QueueApi> {
        let loader = self.loader.as_ref().expect("a booted tree");
        loader.services().resolve::<QueueService>().expect("queue")
    }

    /// Drop the whole tree and boot a new one over the same store file.
    pub fn restart(self) -> Self {
        let retention = self.retention;
        self.restart_keeping(retention)
    }

    /// Restart with the store edited while no daemon holds it.
    pub fn restart_after(mut self, edit: impl FnOnce(&std::path::Path)) -> Self {
        let (dir, store, retention) = (self.dir.clone(), self.store.clone(), self.retention);
        self.keep_dir = true;
        drop(self);
        edit(&store);
        Self::reopen_keeping(dir, store, retention)
    }

    /// Restart under a different cap: the daemon that comes back up having been told
    /// to keep fewer sessions than the one that wrote the store.
    pub fn restart_keeping(mut self, retention: usize) -> Self {
        let (dir, store) = (self.dir.clone(), self.store.clone());
        self.keep_dir = true;
        drop(self);
        Self::reopen_keeping(dir, store, retention)
    }

    /// Create a session and wait until its stand-in has turned echo off.
    ///
    /// The wait is the point. With echo on, a write is reflected by the line
    /// discipline *and* printed by the child, and the second copy can land after a
    /// screen assertion has already read the first, which shows up much later as a
    /// replay that holds everything twice.
    pub async fn create(&self, cwd: &str, cols: u16, rows: u16, owner: u64) -> String {
        self.create_as(ProviderId::Claude, cwd, cols, rows, owner)
            .await
    }

    /// [`Harness::create`] for a session of a given provider: the stand-in is the same
    /// shell loop either way, so this is how a test drives one provider's detector.
    pub async fn create_as(
        &self,
        provider: ProviderId,
        cwd: &str,
        cols: u16,
        rows: u16,
        owner: u64,
    ) -> String {
        // Subscribed before the spawn, or the marker can be gone before we listen.
        let mut rx = self.sessions.subscribe();
        let id = self
            .sessions
            .create(CreateRequest {
                provider,
                cwd: cwd.into(),
                cols,
                rows,
                skip_permissions: false,
                model: None,
                preset: None,
                isolate_worktree: false,
                worktree_name: None,
                checkout_branch: None,
                workspace_checkout: None,
                dispatch_id: None,
                owner,
            })
            .expect("create")
            .id;
        // Read the marker off the raw stream rather than the grid: it is an OSC the
        // grid deliberately does not render, and a chunk boundary can fall inside it.
        let deadline = tokio::time::Instant::now() + Duration::from_secs(20);
        let mut seen = String::new();
        loop {
            let event = tokio::time::timeout_at(deadline, rx.recv())
                .await
                .expect("the stand-in CLI never signalled that echo was off")
                .expect("the session bus closed");
            if let SessionEvent::Output { session_id, bytes } = event {
                if session_id == id {
                    seen.push_str(&String::from_utf8_lossy(&bytes));
                    if seen.contains(READY) {
                        return id;
                    }
                }
            }
        }
    }
}

impl Drop for Harness {
    fn drop(&mut self) {
        // Unmounting the tree unwinds every plugin's effects, which is what kills the
        // ptys this test spawned. `sessions` is a clone-cheap handle and its Arc may
        // still be alive in the test's own local, so the loader is the thing that has
        // to go.
        drop(self.loader.take());
        if !self.keep_dir {
            std::fs::remove_dir_all(&self.dir).ok();
        }
    }
}

/// Wait for an event matching `pred`, or fail. `secs` is generous on purpose: these
/// tests spawn real processes on a machine that may be busy building.
pub async fn wait_for(
    rx: &mut Receiver<SessionEvent>,
    secs: u64,
    mut pred: impl FnMut(&SessionEvent) -> bool,
) -> SessionEvent {
    let deadline = tokio::time::Instant::now() + Duration::from_secs(secs);
    loop {
        let event = tokio::time::timeout_at(deadline, rx.recv())
            .await
            .expect("timed out waiting for a session event")
            .expect("the session bus closed");
        if pred(&event) {
            return event;
        }
    }
}

/// Wait until the session's rendered screen contains `needle`.
pub async fn wait_for_screen(sessions: &Arc<dyn SessionsApi>, id: &str, needle: &str, secs: u64) {
    let deadline = tokio::time::Instant::now() + Duration::from_secs(secs);
    loop {
        if sessions
            .snapshot(id)
            .is_some_and(|s| s.text().contains(needle))
        {
            return;
        }
        assert!(
            tokio::time::Instant::now() < deadline,
            "the grid never showed {needle:?}; it shows {:?}",
            sessions.snapshot(id).map(|s| s.text())
        );
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
}

pub async fn wait_for_exit(rx: &mut Receiver<SessionEvent>, id: &str) -> Option<i32> {
    match wait_for(
        rx,
        20,
        |e| matches!(e, SessionEvent::Exit { session_id, .. } if session_id == id),
    )
    .await
    {
        SessionEvent::Exit { exit_code, .. } => exit_code,
        _ => unreachable!("the predicate only matches an exit"),
    }
}
