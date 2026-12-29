//! Provider parity: what differs per CLI, and what must not.
//!
//! The four providers differ in exactly three ways, and each one is asserted here:
//! how their conversation id becomes known, how a permission mode is expressed, and
//! whether that mode touches the environment at all. Everything else about a spawn is
//! the same for all four, which is the property the whole daemon exists to keep.
//!
//! These build a registry by hand rather than booting the tree, because the seam being
//! tested is the one the tree fills in: the id scanner. A fake scanner answers at once
//! and records what it was asked, so "the registry goes looking, for the right thing,
//! only when there is something to look for" is checkable without a real CLI writing a
//! real rollout file.

use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use juancoded_cordis::services::pty::PtyHost;
use juancoded_cordis::services::terminal::VtTerminals;
use juancoded_cordis::Bus;
use juancoded_core::model::{ProviderId, SessionStatus};
use juancoded_core::provider::IdSource;
use juancoded_persistence::{SessionStore, SqliteStore};
use juancoded_state::registry::{
    AdoptRequest, CreateRequest, IdScanner, RegistryConfig, SessionEvent,
};
use juancoded_state::SessionRegistry;

/// What the fake scanner was asked for: the source, and the directory.
type Asked = Arc<Mutex<Vec<(IdSource, String)>>>;

struct Rig {
    registry: SessionRegistry,
    store: Arc<dyn SessionStore>,
    asked: Asked,
}

/// A registry over a real pty, a real grid and a throwaway store, with `program`
/// standing in for every CLI and a scanner that answers `answer` immediately.
fn rig(program: &str, args: &[&str], answer: Option<&'static str>) -> Rig {
    let store: Arc<dyn SessionStore> = Arc::new(SqliteStore::in_memory().expect("store"));
    let asked: Asked = Arc::new(Mutex::new(Vec::new()));
    let recorder = Arc::clone(&asked);
    let scanner: IdScanner = Arc::new(move |source, cwd, _since_ms, _excluded| {
        recorder
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .push((source, cwd.to_string()));
        answer.map(str::to_string)
    });
    let config = RegistryConfig {
        program_override: Some((
            program.to_string(),
            args.iter().map(|a| a.to_string()).collect(),
        )),
        discover_id: Some(scanner),
        // Tight enough that a test does not wait on a production window.
        discovery_window: |_| (Duration::from_secs(5), Duration::from_millis(20)),
        ..Default::default()
    };
    let registry = SessionRegistry::new(
        Arc::new(PtyHost::new(1_024)),
        Arc::new(VtTerminals::new(200)),
        Arc::clone(&store),
        Bus::new(),
        config,
    );
    Rig {
        registry,
        store,
        asked,
    }
}

/// The CLI stand-in for the tests that only care about lifecycle: reads a line,
/// prints it back.
const ECHO_LOOP: &str =
    "stty -echo 2>/dev/null; while IFS= read -r line; do printf '%s\r\n' \"$line\"; done";

/// The stand-in for the tests that assert on the child's own environment: dump it,
/// mark the dump's end, then stay alive, because a permission flip can only restart
/// a live session. The marker is what makes "the dump is complete" knowable without
/// waiting for an exit that does not come.
const ENV_THEN_WAIT: &str = "/usr/bin/env; echo DUMP_END; read ignored";

fn request(provider: ProviderId, cwd: &str) -> CreateRequest {
    CreateRequest {
        provider,
        cwd: cwd.into(),
        cols: 120,
        rows: 40,
        skip_permissions: false,
        model: None,
        preset: None,
        isolate_worktree: false,
        worktree_name: None,
        checkout_branch: None,
        workspace_checkout: None,
        dispatch_id: None,
        owner: 1,
    }
}

async fn wait_until<T>(secs: u64, mut probe: impl FnMut() -> Option<T>) -> T {
    let deadline = Instant::now() + Duration::from_secs(secs);
    loop {
        if let Some(value) = probe() {
            return value;
        }
        assert!(Instant::now() < deadline, "the condition never came true");
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_codex_session_starts_unresumable_and_becomes_resumable_when_its_id_lands() {
    let rig = rig("/bin/sh", &["-c", ECHO_LOOP], Some("codex-conversation-1"));
    let meta = rig
        .registry
        .create(request(ProviderId::Codex, "/tmp"))
        .expect("create");
    assert!(
        meta.cli_session_id.is_none(),
        "codex has no flag to pin an id, so at spawn there is nothing to resume"
    );

    let learned = wait_until(5, || {
        rig.registry
            .meta(&meta.id)
            .and_then(|m| m.cli_session_id.clone())
    })
    .await;
    assert_eq!(learned, "codex-conversation-1");

    // It was asked about codex's rollouts, for this session's directory.
    let asked = rig.asked.lock().unwrap_or_else(|e| e.into_inner()).clone();
    assert!(
        asked
            .iter()
            .any(|(source, cwd)| *source == IdSource::CodexRollout && cwd == "/tmp"),
        "asked the wrong thing: {asked:?}"
    );

    // And it survives a restart of the daemon, which is what makes it a resumable
    // session rather than a fact in memory.
    let stored = rig
        .store
        .all()
        .expect("store")
        .into_iter()
        .find(|m| m.id == meta.id)
        .expect("the session row");
    assert_eq!(
        stored.cli_session_id.as_deref(),
        Some("codex-conversation-1")
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn an_opencode_session_is_asked_about_opencodes_own_database() {
    let rig = rig("/bin/sh", &["-c", ECHO_LOOP], Some("ses_abc123"));
    let meta = rig
        .registry
        .create(request(ProviderId::Opencode, "/tmp"))
        .expect("create");
    let learned = wait_until(5, || {
        rig.registry
            .meta(&meta.id)
            .and_then(|m| m.cli_session_id.clone())
    })
    .await;
    assert_eq!(learned, "ses_abc123");
    let asked = rig.asked.lock().unwrap_or_else(|e| e.into_inner()).clone();
    assert!(
        asked
            .iter()
            .all(|(source, _)| *source == IdSource::OpencodeDb),
        "opencode's id is in its database, nowhere else: {asked:?}"
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_claude_session_is_never_asked_because_we_named_its_conversation() {
    let rig = rig("/bin/sh", &["-c", ECHO_LOOP], Some("should-never-be-used"));
    let meta = rig
        .registry
        .create(request(ProviderId::Claude, "/tmp"))
        .expect("create");
    assert_eq!(
        meta.cli_session_id.as_deref(),
        Some(meta.id.as_str()),
        "claude takes our id, so it is resumable at once"
    );
    tokio::time::sleep(Duration::from_millis(200)).await;
    assert!(
        rig.asked
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .is_empty(),
        "nothing to discover, so nothing was read off the disk"
    );
    // And the id we pinned is still the id.
    assert_eq!(
        rig.registry
            .meta(&meta.id)
            .and_then(|m| m.cli_session_id.clone())
            .as_deref(),
        Some(meta.id.as_str())
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn an_adopted_conversation_is_not_gone_looking_for() {
    let rig = rig(
        "/bin/sh",
        &["-c", ECHO_LOOP],
        Some("some-other-conversation"),
    );
    let meta = rig
        .registry
        .adopt_external(AdoptRequest {
            provider: ProviderId::Codex,
            cli_session_id: "adopted-conversation".into(),
            cwd: "/tmp".into(),
            start_ms: 1_700_000_000_000,
            cols: 120,
            rows: 40,
            owner: 1,
        })
        .expect("adopt")
        .expect("a conversation we did not already own");

    tokio::time::sleep(Duration::from_millis(200)).await;
    assert!(
        rig.asked
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .is_empty(),
        "we were told the id; looking for another one could only get it wrong"
    );
    assert_eq!(
        rig.registry
            .meta(&meta.id)
            .and_then(|m| m.cli_session_id.clone())
            .as_deref(),
        Some("adopted-conversation")
    );
}

/// The id a CLI mints for itself lands after the spawn, so a client already holding
/// the session's row has to be told: that row says the session cannot be resumed, and
/// that stops being true without the client asking for anything.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_conversation_id_discovered_after_the_spawn_is_broadcast_not_only_stored() {
    let rig = rig(
        "/bin/sh",
        &["-c", ECHO_LOOP],
        Some("codex-conversation-late"),
    );
    // Subscribed before the spawn, or the discovery can beat the subscription.
    let mut events = rig.registry.subscribe();
    let meta = rig
        .registry
        .create(request(ProviderId::Codex, "/tmp"))
        .expect("create");
    assert!(meta.cli_session_id.is_none());

    let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
    loop {
        let event = tokio::time::timeout_at(deadline, events.recv())
            .await
            .expect("the discovered id never reached the bus")
            .expect("the session bus closed");
        if let SessionEvent::Meta {
            session_id,
            meta: row,
        } = event
        {
            assert_eq!(session_id, meta.id);
            if row.cli_session_id.is_none() {
                continue; // The initial spawn announcement precedes discovery.
            }
            assert_eq!(
                row.cli_session_id.as_deref(),
                Some("codex-conversation-late"),
                "the broadcast carries the whole row, not a patch"
            );
            return;
        }
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_kimi_session_is_asked_about_kimis_own_session_index() {
    let rig = rig("/bin/sh", &["-c", ECHO_LOOP], Some("kses_abc123"));
    let meta = rig
        .registry
        .create(request(ProviderId::Kimi, "/tmp"))
        .expect("create");
    assert!(
        meta.cli_session_id.is_none(),
        "kimi has no flag to pin an id, so at spawn there is nothing to resume"
    );
    let learned = wait_until(5, || {
        rig.registry
            .meta(&meta.id)
            .and_then(|m| m.cli_session_id.clone())
    })
    .await;
    assert_eq!(learned, "kses_abc123");
    let asked = rig.asked.lock().unwrap_or_else(|e| e.into_inner()).clone();
    assert!(
        asked
            .iter()
            .all(|(source, _)| *source == IdSource::KimiIndex),
        "kimi's id is in its own session store, nowhere else: {asked:?}"
    );
}

#[tokio::test]
async fn a_restart_retries_a_missing_kimi_conversation_id() {
    use juancoded_core::SessionMeta;
    let store: Arc<dyn SessionStore> = Arc::new(SqliteStore::in_memory().unwrap());
    let mut meta = SessionMeta::new(
        "missed-kimi".into(),
        ProviderId::Kimi,
        "/tmp/missed".into(),
        "History".into(),
        1_000,
        false,
    );
    meta.status = SessionStatus::Exited;
    store.upsert(&meta).unwrap();
    let config = RegistryConfig {
        discover_id: Some(Arc::new(|source, cwd, since_ms, _excluded| {
            assert_eq!(source, IdSource::KimiIndex);
            assert_eq!(cwd, "/tmp/missed");
            assert_eq!(since_ms, 1_000);
            Some("kses_found_after_restart".into())
        })),
        ..Default::default()
    };
    let registry = SessionRegistry::new(
        Arc::new(PtyHost::new(1_024)),
        Arc::new(VtTerminals::new(200)),
        Arc::clone(&store),
        Bus::new(),
        config,
    );
    let learned = wait_until(5, || {
        registry.meta("missed-kimi").and_then(|m| m.cli_session_id)
    })
    .await;
    assert_eq!(learned, "kses_found_after_restart");
    assert_eq!(
        store.all().unwrap()[0].cli_session_id.as_deref(),
        Some("kses_found_after_restart")
    );
}

/// Every provider's child gets OUR environment, entry for entry, and every
/// permission mode rides on a CLI flag the child's argv already carries — no env
/// entry is ever added for a mode, so with or without the opt-in the diff is empty.
///
/// `/usr/bin/env` stands in for the CLI, so what lands in the session's scrollback is
/// the child's own environment and the diff is against what the child really saw. This
/// is the ticket's "identical env to a plain terminal", measured through the registry
/// rather than argued from the spawn code.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn every_provider_inherits_our_environment_untouched_by_the_permission_mode() {
    for provider in [
        ProviderId::Opencode,
        ProviderId::Claude,
        ProviderId::Codex,
        ProviderId::Kimi,
    ] {
        for skip in [true, false] {
            let rig = rig("/usr/bin/env", &[], None);
            let mut req = request(provider, "/tmp");
            req.skip_permissions = skip;
            let meta = rig.registry.create(req).expect("create");
            // The dump is complete when the child is gone, not when `PATH=` shows up.
            // `/usr/bin/env` prints its environment and exits, and the pty reader
            // publishes every byte it read before it publishes the exit, so an exited
            // session's scrollback holds the whole environment. Waiting for a substring
            // waits for something that appears mid-write, and on a loaded machine the
            // rest of the dump is still in flight when it lands.
            let dump = wait_until(10, || {
                let exited = rig
                    .registry
                    .meta(&meta.id)
                    .is_some_and(|m| m.status == SessionStatus::Exited);
                exited.then(|| rig.registry.scrollback(&meta.id)).flatten()
            })
            .await;
            let child = parse_env(&dump);
            let case = format!("{provider:?} with skip_permissions={skip}");
            assert!(
                child.contains_key("PATH"),
                "{case}: the child never dumped its environment at all"
            );
            let added: Vec<&String> = child
                .iter()
                .filter(|(k, v)| std::env::var(k).is_err() && !undiffable(k, v))
                .map(|(k, _)| k)
                .collect();
            assert!(
                added.is_empty(),
                "{case}: the child was given entries we never had: {added:?}"
            );
            for (key, value) in std::env::vars() {
                if undiffable(&key, &value) {
                    continue;
                }
                assert_eq!(
                    child.get(&key),
                    Some(&value),
                    "{case}: {key} did not survive the spawn intact"
                );
            }
        }
    }
}

/// Parse an `env` dump read back off a pty, where line endings are `\r\n`.
fn parse_env(dump: &str) -> std::collections::HashMap<String, String> {
    dump.lines()
        .filter_map(|line| line.trim_end_matches('\r').split_once('='))
        .map(|(k, v)| (k.to_string(), v.to_string()))
        .collect()
}

/// A key that cannot be compared this way. `DYLD_*` is stripped by macOS when
/// exec'ing a system binary, so `/usr/bin/env` never sees the one `cargo` puts in a
/// test binary's environment; a multi-line value cannot be read back out of a
/// line-oriented dump at all.
fn undiffable(key: &str, value: &str) -> bool {
    key.starts_with("DYLD_") || key.contains('\n') || value.contains('\n')
}

/// Flipping the mode restarts the CLI, and the restart is what carries the new
/// mode: the second spawn sees the mode through its argv (`--auto` for opencode),
/// never through the environment. The two dumps' environments are diffed against
/// each other rather than checked for one key's absence, because an `OPENCODE_
/// PERMISSION` left over in the ambient environment is the child's birthright and
/// a diff leaves it alone.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn flipping_bypass_on_opencode_re_spawns_the_cli_in_its_own_new_mode() {
    let rig = rig("/bin/sh", &["-c", ENV_THEN_WAIT], None);
    let meta = rig
        .registry
        .create(request(ProviderId::Opencode, "/tmp"))
        .expect("create");
    let before = wait_until(10, || {
        rig.registry
            .scrollback(&meta.id)
            .filter(|s| s.contains("DUMP_END"))
    })
    .await;
    assert_eq!(
        before
            .lines()
            .map(|l| l.trim_end_matches('\r'))
            .filter(|l| l.starts_with("PATH="))
            .count(),
        1,
        "exactly one spawn so far"
    );

    let attached = rig
        .registry
        .set_skip_permissions(&meta.id, true, 1, 120, 40)
        .expect("flip");
    assert!(attached.meta.skip_permissions);
    assert_eq!(attached.meta.status, SessionStatus::Running);

    let after = wait_until(10, || {
        rig.registry
            .scrollback(&meta.id)
            .filter(|s| s.matches("DUMP_END").count() >= 2)
    })
    .await;
    assert!(
        after.len() > before.len(),
        "the second spawn's dump should be added to the history, not replace it"
    );
    // Scrollback only ever grows, so the second dump is the tail past the first.
    let first = parse_env(&before);
    let second = parse_env(&after[before.len()..]);
    let changed: Vec<&String> = second
        .iter()
        .filter(|(k, v)| first.get(*k) != Some(v))
        .map(|(k, _)| k)
        .collect();
    assert!(
        changed.is_empty(),
        "the permission flip must reach the CLI as a flag, not as environment: {changed:?}"
    );
}

#[tokio::test]
async fn a_restart_recovers_a_codex_identity_missed_before_exit() {
    use juancoded_core::SessionMeta;
    let store: Arc<dyn SessionStore> = Arc::new(SqliteStore::in_memory().unwrap());
    let mut meta = SessionMeta::new(
        "missed".into(),
        ProviderId::Codex,
        "/tmp/missed".into(),
        "History".into(),
        1_000,
        false,
    );
    meta.status = SessionStatus::Exited;
    store.upsert(&meta).unwrap();
    let config = RegistryConfig {
        discover_id: Some(Arc::new(|source, cwd, since_ms, _excluded| {
            assert_eq!(source, IdSource::CodexRollout);
            assert_eq!(cwd, "/tmp/missed");
            assert_eq!(since_ms, 1_000, "recovery must use original creation time");
            Some("recovered-conversation".into())
        })),
        ..Default::default()
    };
    let registry = SessionRegistry::new(
        Arc::new(PtyHost::new(1_024)),
        Arc::new(VtTerminals::new(200)),
        Arc::clone(&store),
        Bus::new(),
        config,
    );
    let learned = wait_until(5, || registry.meta("missed").and_then(|m| m.cli_session_id)).await;
    assert_eq!(learned, "recovered-conversation");
    assert_eq!(
        registry.meta("missed").unwrap().status,
        SessionStatus::Exited
    );
    assert_eq!(
        store.all().unwrap()[0].cli_session_id.as_deref(),
        Some("recovered-conversation")
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_cursor_session_discovers_its_chat_id_and_excludes_claimed_ids() {
    let store: Arc<dyn SessionStore> = Arc::new(SqliteStore::in_memory().expect("store"));
    let scanner: IdScanner = Arc::new(|source, _cwd, _since_ms, excluded| {
        assert_eq!(source, IdSource::CursorStore);
        ["chat-1", "chat-2"]
            .into_iter()
            .find(|id| !excluded.contains(*id))
            .map(str::to_string)
    });
    let registry = SessionRegistry::new(
        Arc::new(PtyHost::new(1_024)),
        Arc::new(VtTerminals::new(200)),
        Arc::clone(&store),
        Bus::new(),
        RegistryConfig {
            program_override: Some((
                "/bin/sh".to_string(),
                vec!["-c".to_string(), ECHO_LOOP.to_string()],
            )),
            discover_id: Some(scanner),
            discovery_window: |_| (Duration::from_secs(5), Duration::from_millis(20)),
            ..Default::default()
        },
    );

    let first = registry
        .create(request(ProviderId::Cursor, "/tmp"))
        .expect("create first");
    assert!(first.cli_session_id.is_none());
    let first_id = wait_until(5, || {
        registry.meta(&first.id).and_then(|m| m.cli_session_id)
    })
    .await;
    assert_eq!(first_id, "chat-1");

    let second = registry
        .create(request(ProviderId::Cursor, "/tmp"))
        .expect("create second");
    let second_id = wait_until(5, || {
        registry.meta(&second.id).and_then(|m| m.cli_session_id)
    })
    .await;
    assert_eq!(second_id, "chat-2");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn reactivate_recovers_a_missing_cursor_id_on_demand() {
    use juancoded_core::SessionMeta;
    let store: Arc<dyn SessionStore> = Arc::new(SqliteStore::in_memory().expect("store"));
    let mut meta = SessionMeta::new(
        "cursor-exited".into(),
        ProviderId::Cursor,
        "/tmp".into(),
        "Cursor".into(),
        1_000,
        false,
    );
    meta.status = SessionStatus::Exited;
    store.upsert(&meta).unwrap();

    // Use a scanner that only yields on the reactivate call (simulating a client
    // calling reactivate before background hydration has finished).
    let calls = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let c = Arc::clone(&calls);
    let registry = SessionRegistry::new(
        Arc::new(PtyHost::new(1_024)),
        Arc::new(VtTerminals::new(200)),
        Arc::clone(&store),
        Bus::new(),
        RegistryConfig {
            program_override: Some((
                "/bin/sh".to_string(),
                vec!["-c".to_string(), ECHO_LOOP.to_string()],
            )),
            discover_id: Some(Arc::new(move |source, cwd, since_ms, _excluded| {
                assert_eq!(source, IdSource::CursorStore);
                assert_eq!(cwd, "/tmp");
                assert_eq!(since_ms, 1_000);
                // First pass (hydrate) returns None; reactivate recovers it.
                if c.fetch_add(1, std::sync::atomic::Ordering::SeqCst) == 0 {
                    None
                } else {
                    Some("cursor-recovered".into())
                }
            })),
            discovery_window: |_| (Duration::ZERO, Duration::from_millis(20)),
            ..Default::default()
        },
    );

    // Wait for hydrate's single pass to finish with None.
    wait_until(5, || {
        (calls.load(std::sync::atomic::Ordering::SeqCst) >= 1).then_some(())
    })
    .await;
    assert!(registry
        .meta("cursor-exited")
        .unwrap()
        .cli_session_id
        .is_none());

    let attached = registry
        .reactivate("cursor-exited", 1, 80, 24)
        .expect("reactivate should recover and resume")
        .expect("was exited");
    assert_eq!(
        attached.meta.cli_session_id.as_deref(),
        Some("cursor-recovered")
    );
}
