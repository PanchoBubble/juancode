//! A stopped session's scrollback lives in the store, not in RAM (juancode-3rvh.1).
//!
//! Thousands of archived rows used to be hydrated whole at boot. These tests swap the
//! stored bytes behind the daemon's back: a registry holding its own copy would keep
//! answering with the old one.

mod harness;

use harness::{wait_for_screen, Harness};
use juancoded_persistence::{SessionStore, SqliteStore};

#[tokio::test]
async fn a_hydrated_session_reads_its_scrollback_from_the_store_on_demand() {
    let harness = Harness::new("lazy-scrollback");
    let id = harness.create("/tmp", 80, 24, 1).await;
    harness
        .sessions
        .input(&id, b"printed-before-restart\r\n")
        .expect("input");
    wait_for_screen(&harness.sessions, &id, "printed-before-restart", 20).await;
    harness.sessions.flush_all();

    let harness = harness.restart();
    assert!(
        !harness.sessions.is_running(&id),
        "its pty died with the old daemon"
    );
    assert_eq!(
        harness.sessions.flush_all(),
        0,
        "nothing hydrated at boot holds a ring that needs writing"
    );

    let store = SqliteStore::open(&harness.store).expect("store");
    store
        .save_scrollback(&id, 80, 24, b"rewritten-after-boot\r\n")
        .expect("save");
    let attached = harness.sessions.attach(&id, 1, 80, 24).expect("attach");
    assert!(
        attached.scrollback.contains("rewritten-after-boot"),
        "boot did not keep its own copy of the bytes: {:?}",
        attached.scrollback
    );
    assert!(
        attached.replay_exit.is_some(),
        "the exit is still re-stated"
    );

    store
        .save_scrollback(&id, 80, 24, b"rewritten-after-attach\r\n")
        .expect("save");
    let read = harness.sessions.scrollback(&id).expect("a session");
    assert!(
        read.contains("rewritten-after-attach"),
        "an attach does not pin a stopped session's bytes in RAM: {read:?}"
    );
}
