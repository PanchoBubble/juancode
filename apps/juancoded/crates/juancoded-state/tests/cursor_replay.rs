//! A TUI hides the cursor once at startup (`ESC[?25l`), and the capped scrollback
//! ring trims that away in a long session. The attach replay must still land with the
//! cursor hidden, or a fresh view shows a stray block cursor below the TUI's footer.

mod harness;

use harness::{wait_for_screen, Harness};

#[tokio::test]
async fn an_attach_replay_keeps_a_hidden_cursor_the_ring_trimmed_away() {
    // Its own test binary, so this env var reaches only this harness.
    std::env::set_var("JUANCODE_SCROLLBACK", "256");
    let harness = Harness::new("cursor-replay");
    let id = harness.create("/tmp", 80, 24, 1).await;

    harness.sessions.input(&id, b"\x1b[?25l\n").expect("input");
    let filler = format!("{}done\n", "x".repeat(400));
    harness
        .sessions
        .input(&id, filler.as_bytes())
        .expect("input");
    wait_for_screen(&harness.sessions, &id, "done", 20).await;

    let attached = harness.sessions.attach(&id, 1, 80, 24).expect("attach");
    assert!(
        attached.scrollback.ends_with("\x1b[?25l"),
        "the replay re-states the hidden cursor: {:?}",
        attached.scrollback
    );
}
