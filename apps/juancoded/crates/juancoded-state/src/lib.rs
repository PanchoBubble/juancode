//! The state layer: the session registry, its store, and the one grid owner.
//!
//! It **mounts into** the cordis tree rather than sitting beside it. `sessions` and
//! `store` are keyed services; the registry resolves `pty`, `terminal` and `store`
//! by key; input travels the `session.input` around chain, output the
//! `session.output` observe chain, and an exit the `session.exit` fan-out. There is
//! one composition mechanism in this daemon and this crate is a consumer of it.
//!
//! Nothing here starts on its own. [`boot`] mounts plugins; it binds no socket and
//! spawns no child until a client asks for a session.

pub mod grid;
pub mod plugins;
pub mod reaper;
pub mod registry;
pub mod service;
pub mod stuck;

pub use grid::{ClientId, ResizeOutcome};
pub use reaper::{ReapProbe, ReaperConfig, ReaperProbes, SessionReaper, SleepReason};
pub use registry::{
    ActivityExplanation, AdoptRequest, Attached, CreateRequest, Deleted, RegistryConfig,
    SessionEvent, SessionRegistry, StateError, UNRESUMABLE_REASON,
};
pub use service::{
    AnalyticsStoreService, ChainStoreService, NoteStoreService, ReviewStoreService, SessionsApi,
    SessionsService, StoreService,
};
pub use stuck::{StallPolicy, StuckAlert, StuckKind, StuckWatch};

/// Re-exported so the wire layer can speak about queued messages without taking a
/// dependency on the store crate that happens to define them.
pub use juancoded_persistence::QueuedMessage;

use std::sync::Arc;

use anyhow::{Context, Result};
use juancoded_cordis::{EntryList, LoadReport, Loader};

/// Boot the daemon's tree and hand back the loader plus the `sessions` handle.
///
/// The loader is returned because it owns every mounted plugin's effects: dropping it
/// unmounts the tree in reverse, which is what makes shutdown a value going out of
/// scope rather than a checklist.
pub fn boot() -> Result<(Loader, LoadReport, Arc<dyn SessionsApi>)> {
    boot_with(&plugins::default_entries())
}

pub fn boot_with(entries: &EntryList) -> Result<(Loader, LoadReport, Arc<dyn SessionsApi>)> {
    let mut loader = Loader::new();
    juancoded_cordis::plugins::register_builtins(&mut loader);
    plugins::register(&mut loader);
    let report = loader.apply(entries)?;
    let sessions = loader
        .services()
        .resolve::<SessionsService>()
        .context("the `sessions` service did not mount")?;
    Ok((loader, report, sessions))
}

/// The same tree, against a throwaway in-memory store and one stand-in program for
/// every provider. Tests use it; the daemon never does.
pub fn test_entries(program: &str, args: &[&str]) -> EntryList {
    test_entries_at(":memory:", program, args)
}

/// The test tree against a store on disk, so a test can drop the whole tree and boot
/// a second one over the same file — which is what "survives a daemon restart" means.
pub fn test_entries_at(store: &str, program: &str, args: &[&str]) -> EntryList {
    // Over `store`, not over the default and then patched: the goal journal and the
    // transcript cursors are pointed at the store's file by the tree itself, so a test
    // that only overrode the `store` row would leave those two writing to the real one.
    let mut entries = plugins::entries_over_store(store);
    entries.set_config(
        "sessions",
        serde_json::json!({
            "program": program,
            "args": args,
            "retention": 0,
            // Never the real one in `~/.juancode`: a cap set in Settings must not
            // change what the tests see. Missing, so the default cap applies.
            "worktreePoolConfig": worktree_pool_config_beside(store),
        }),
    );
    entries
}

fn worktree_pool_config_beside(store: &str) -> String {
    let dir = std::path::Path::new(store)
        .parent()
        .filter(|d| !d.as_os_str().is_empty())
        .map(|d| d.to_path_buf())
        .unwrap_or_else(|| std::env::temp_dir().join("juancoded-no-pool-config"));
    dir.join("worktree-pool.json").to_string_lossy().to_string()
}
