//! Regression: one resize authority (juancode-1th, juancode-8llo), and the live
//! matrix juancode-po1 asked for, run against the Rust core instead of by hand.
//!
//! The old shape was last-write-wins: every attach resized the shared pty and every
//! client re-asserted its own size, so two differently-sized viewers made the CLI's
//! TUI flap and layout transitions left stale rows behind. The invariant these tests
//! hold is narrow and total: after any resize path, the pty's grid and the rendered
//! grid are the same numbers, and only one client can move them.

mod harness;

use harness::{wait_for_exit, wait_for_screen, Harness};
use juancoded_state::SessionsApi;

const DESKTOP: u64 = 1;
const PHONE: u64 = 2;

/// The property the whole ticket turns on: the grid a client renders and the grid the
/// pty believes it has are one number, read from one place.
fn assert_one_grid(sessions: &std::sync::Arc<dyn SessionsApi>, id: &str, at: &str) {
    let grid = sessions.grid(id).expect("a session has a grid");
    let snapshot = sessions
        .snapshot(id)
        .expect("a session has a rendered grid");
    assert_eq!(
        (grid.0 as usize, grid.1 as usize),
        (snapshot.cols, snapshot.rows),
        "after {at}: the authority and the rendered grid disagree"
    );
}

#[tokio::test]
async fn a_second_viewer_is_denied_rather_than_flapping_the_grid() {
    let harness = Harness::new("arbitrate");
    let id = harness.create("/tmp", 80, 24, DESKTOP).await;

    // The creating client owns the grid it spawned the session at.
    let owned = harness.sessions.resize(&id, DESKTOP, 100, 30);
    assert!(owned.applied && !owned.denied);
    assert_eq!(harness.sessions.grid(&id), Some((100, 30)));

    let denied = harness.sessions.resize(&id, PHONE, 70, 20);
    assert_eq!(
        (denied.applied, denied.denied),
        (false, true),
        "a non-owner must be told retrying is futile"
    );
    assert_eq!(
        harness.sessions.grid(&id),
        Some((100, 30)),
        "the denied resize must not have moved anything"
    );
    assert_one_grid(&harness.sessions, &id, "a denied resize");

    // A bare attach from the secondary viewer is arbitrated the same way: it reads,
    // it does not write.
    harness
        .sessions
        .attach(&id, PHONE, 70, 20)
        .expect("a secondary viewer may still attach");
    assert_eq!(harness.sessions.grid(&id), Some((100, 30)));
    assert_one_grid(&harness.sessions, &id, "a secondary attach");
}

#[tokio::test]
async fn the_grid_passes_to_the_next_client_when_its_owner_disconnects() {
    let harness = Harness::new("handover");
    let id = harness.create("/tmp", 80, 24, DESKTOP).await;
    assert!(harness.sessions.resize(&id, DESKTOP, 90, 26).applied);
    assert!(harness.sessions.resize(&id, PHONE, 70, 20).denied);

    harness.sessions.release_client(DESKTOP);

    let taken = harness.sessions.resize(&id, PHONE, 70, 20);
    assert!(taken.applied && !taken.denied, "{taken:?}");
    assert_eq!(harness.sessions.grid(&id), Some((70, 20)));
    assert_one_grid(&harness.sessions, &id, "a handover");
}

/// juancode-3aq8.26: the client the user is driving takes the grid, and a release
/// hands it back, so the phone reflows the pty to its own size and the Mac can
/// reclaim it without either one disconnecting.
#[tokio::test]
async fn the_driving_client_takes_the_grid_and_a_release_hands_it_back() {
    let harness = Harness::new("take");
    let id = harness.create("/tmp", 80, 24, DESKTOP).await;
    assert!(harness.sessions.resize(&id, DESKTOP, 200, 50).applied);

    let taken = harness.sessions.take_grid(&id, PHONE, 58, 40);
    assert!(taken.applied && !taken.denied, "{taken:?}");
    assert_eq!(taken.owner, Some(PHONE));
    assert_eq!(harness.sessions.grid(&id), Some((58, 40)));
    assert_one_grid(&harness.sessions, &id, "a take");
    assert!(
        harness.sessions.resize(&id, DESKTOP, 200, 50).denied,
        "a plain resize still loses to the taker"
    );

    // Only the owner can release; then the plain first-claim rule applies again.
    harness.sessions.release_grid(&id, DESKTOP);
    assert_eq!(harness.sessions.grid_owner(&id), Some(PHONE));
    harness.sessions.release_grid(&id, PHONE);
    assert_eq!(harness.sessions.grid_owner(&id), None);
    assert!(harness.sessions.resize(&id, DESKTOP, 200, 50).applied);
    assert_eq!(harness.sessions.grid(&id), Some((200, 50)));
    assert_one_grid(&harness.sessions, &id, "a take-back");
}

#[tokio::test]
async fn resizing_a_session_that_does_not_exist_is_not_a_denial() {
    let harness = Harness::new("missing");
    let outcome = harness.sessions.resize("no-such-session", DESKTOP, 80, 24);
    assert_eq!(
        (outcome.applied, outcome.denied),
        (false, false),
        "denied would tell the client to give up; it should re-assert instead"
    );
}

#[tokio::test]
async fn the_po1_matrix_ends_at_the_right_grid_with_no_step_out_of_step() {
    let harness = Harness::new("matrix");
    let mut events = harness.sessions.subscribe();
    // Spawn small and resize immediately: the spawn-race leg of the matrix, where a
    // CLI that installs its SIGWINCH handler late can miss the first resize.
    let id = harness.create("/tmp", 80, 24, DESKTOP).await;
    assert!(harness.sessions.resize(&id, DESKTOP, 132, 43).applied);
    assert_one_grid(&harness.sessions, &id, "an immediate post-spawn resize");

    // The layout legs, as the sizes they actually produce: a panel opening, a divider
    // dragged through intermediate widths, a fullscreen toggle, and back.
    let legs: &[(&str, u16, u16)] = &[
        ("panel open", 96, 43),
        ("divider drag", 95, 43),
        ("divider drag", 88, 43),
        ("divider drag", 74, 43),
        ("panel close", 132, 43),
        ("fullscreen", 213, 56),
        ("fullscreen off", 132, 43),
    ];
    for (leg, cols, rows) in legs {
        let outcome = harness.sessions.resize(&id, DESKTOP, *cols, *rows);
        assert!(!outcome.denied, "{leg}: the owner was denied its own grid");
        assert_eq!(
            harness.sessions.grid(&id),
            Some((*cols, *rows)),
            "{leg}: the authority did not take"
        );
        assert_one_grid(&harness.sessions, &id, leg);
    }
    // Re-asserting the settled grid is a no-op rather than a fresh SIGWINCH: every
    // forced repaint is a chance for a streaming TUI to garble for nothing.
    let again = harness.sessions.resize(&id, DESKTOP, 132, 43);
    assert!(
        !again.applied && !again.denied,
        "an unchanged grid must not be re-written to the pty: {again:?}"
    );
    assert_one_grid(&harness.sessions, &id, "a redundant re-assert");

    // The reactivate leg: a dead session revived at a new grid comes back at that
    // grid, and the two halves still agree.
    harness.sessions.kill(&id).expect("kill");
    wait_for_exit(&mut events, &id).await;
    let revived = harness
        .sessions
        .reactivate(&id, DESKTOP, 100, 30)
        .expect("claude pins its conversation id, so this is resumable")
        .expect("it was not already live");
    assert_eq!(
        revived.meta.status,
        juancoded_core::model::SessionStatus::Running
    );
    assert_eq!(harness.sessions.grid(&id), Some((100, 30)));
    assert_one_grid(&harness.sessions, &id, "a reactivate at a new grid");

    // The reconnect leg: a client that comes back and re-asserts the grid it left at
    // is applied, not denied, once the old connection is gone.
    harness.sessions.release_client(DESKTOP);
    let reconnected = harness.sessions.resize(&id, 99, 100, 30);
    assert!(!reconnected.denied);
    assert_one_grid(&harness.sessions, &id, "a reconnect replay");
}

#[tokio::test]
async fn a_resize_that_raced_the_spawn_is_re_asserted_once_the_screen_settles() {
    let harness = Harness::new("reapply");
    let id = harness.create("/tmp", 80, 24, DESKTOP).await;
    harness.sessions.kill(&id).expect("kill");
    let mut events = harness.sessions.subscribe();
    let _ = harness::wait_for(&mut events, 20, |e| {
        matches!(e, juancoded_state::SessionEvent::Exit { session_id, .. } if session_id == &id)
    })
    .await;

    // A resize with no pty behind it: not denied, not applied, and remembered — this
    // is the case the client used to paper over with a stack of retry timers.
    let outcome = harness.sessions.resize(&id, DESKTOP, 150, 45);
    assert_eq!((outcome.applied, outcome.denied), (false, false));
    assert_eq!(harness.sessions.grid(&id), Some((150, 45)));

    // Revived at the remembered grid, the pty gets it for real.
    harness
        .sessions
        .reactivate(&id, DESKTOP, 150, 45)
        .expect("resumable")
        .expect("not already live");
    wait_for_screen(&harness.sessions, &id, "", 5).await;
    assert_eq!(harness.sessions.grid(&id), Some((150, 45)));
    assert_one_grid(&harness.sessions, &id, "a revive at the remembered grid");
}

#[tokio::test]
async fn attaching_with_zero_grid_does_not_resize_the_pty_or_claim_ownership() {
    let harness = Harness::new("attach-zero-grid");
    let id = harness.create("/tmp", 80, 24, DESKTOP).await;
    // Free the grid so a non-zero attach would normally claim it and resize the pty.
    harness.sessions.release_client(DESKTOP);
    assert_eq!(harness.sessions.grid_owner(&id), None);

    let mut events = harness.sessions.subscribe();
    let attached = harness
        .sessions
        .attach(&id, PHONE, 0, 0)
        .expect("0x0 attach succeeds");
    assert_eq!(attached.meta.id, id);
    assert_eq!(
        harness.sessions.grid(&id),
        Some((80, 24)),
        "0x0 attach must leave the grid untouched"
    );
    assert_eq!(
        harness.sessions.grid_owner(&id),
        None,
        "0x0 attach must not claim grid ownership"
    );
    assert_one_grid(&harness.sessions, &id, "a 0x0 attach");

    // No GridChange broadcast was emitted for the 0x0 attach.
    while let Ok(ev) = events.try_recv() {
        assert!(
            !matches!(ev, juancoded_state::SessionEvent::GridChange { .. }),
            "0x0 attach must not emit GridChange: {ev:?}"
        );
    }

    // Confirm the pty itself is still 80x24: resizing to 80x24 is a no-op (`applied: false`),
    // while resizing to 92x38 actually moves it once (`applied: true`).
    let same = harness.sessions.resize(&id, PHONE, 80, 24);
    assert!(
        !same.applied && !same.denied,
        "pty was still 80x24: {same:?}"
    );
    let panel = harness.sessions.resize(&id, PHONE, 92, 38);
    assert!(
        panel.applied && !panel.denied,
        "panel resize applied once: {panel:?}"
    );
    assert_one_grid(&harness.sessions, &id, "panel resize after 0x0 attach");
}

#[tokio::test]
async fn attaching_a_running_session_with_unchanged_grid_skips_scrollback_upsert() {
    use juancoded_persistence::{SessionStore, SqliteStore};

    let harness = Harness::new("attach-no-flush");
    let id = harness.create("/tmp", 80, 24, DESKTOP).await;
    harness
        .sessions
        .input(&id, b"initial-line\r\n")
        .expect("input");
    wait_for_screen(&harness.sessions, &id, "initial-line", 20).await;
    // Establish saved_grid = (80, 24) and reset the output flush throttle clock.
    harness.sessions.flush_all();

    // Dirty the in-memory ring within the throttle window so a forced flush would write.
    harness
        .sessions
        .input(&id, b"dirty-ring-line\r\n")
        .expect("input");
    wait_for_screen(&harness.sessions, &id, "dirty-ring-line", 20).await;

    let store = SqliteStore::open(&harness.store).expect("store");
    store
        .save_scrollback(&id, 80, 24, b"store-sentinel")
        .expect("save sentinel");

    // Same-grid attach and 0x0 attach on a running session must not upsert scrollback;
    // both still return the live VT seed containing the latest output.
    let same_grid = harness
        .sessions
        .attach(&id, DESKTOP, 80, 24)
        .expect("same-grid attach");
    assert!(
        same_grid.scrollback.contains("dirty-ring-line"),
        "seed comes from the live VT: {:?}",
        same_grid.scrollback
    );
    let after_same = store.scrollback(&id).expect("read").expect("row");
    assert_eq!(
        after_same.bytes, b"store-sentinel",
        "same-grid attach on a running session must not upsert scrollback"
    );

    let zero_grid = harness
        .sessions
        .attach(&id, PHONE, 0, 0)
        .expect("0x0 attach");
    assert!(
        zero_grid.scrollback.contains("dirty-ring-line"),
        "seed comes from the live VT: {:?}",
        zero_grid.scrollback
    );
    let after_zero = store.scrollback(&id).expect("read").expect("row");
    assert_eq!(
        after_zero.bytes, b"store-sentinel",
        "0x0 attach on a running session must not upsert scrollback"
    );

    // Control: an attach that actually changes the grid still flushes the new grid+bytes.
    harness
        .sessions
        .attach(&id, DESKTOP, 100, 30)
        .expect("regrid attach");
    let after_regrid = store.scrollback(&id).expect("read").expect("row");
    assert_eq!((after_regrid.cols, after_regrid.rows), (100, 30));
    assert!(
        String::from_utf8_lossy(&after_regrid.bytes).contains("dirty-ring-line"),
        "regrid attach flushes the ring at the new grid"
    );
}
