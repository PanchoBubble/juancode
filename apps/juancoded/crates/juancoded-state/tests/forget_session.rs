//! Forgetting a session: the row, the conversation, and the worktree.
//!
//! `kill` and `delete` are two operations and the difference is the whole point of
//! this file. A killed session is still a row in the store to attach to and replay; a
//! deleted one is gone, its conversation is not adoptable again, and the worktree it
//! owned has been reaped. juancoded had only the first (juancode-lxe3, juancode-oe30).

mod harness;

use std::path::Path;
use std::process::Command;

use harness::{wait_for, Harness};
use juancoded_core::model::ProviderId;
use juancoded_state::registry::{AdoptRequest, CreateRequest, SessionEvent, StateError};

fn request(cwd: &str) -> CreateRequest {
    CreateRequest {
        provider: ProviderId::Claude,
        cwd: cwd.into(),
        cols: 80,
        rows: 24,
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

fn git(cwd: &Path, args: &[&str]) {
    let status = Command::new("git")
        // Hermetic fixtures: a global `commit.gpgsign` would sign these test
        // commits with a key this process does not have (juancode gate fix).
        .arg("-c")
        .arg("commit.gpgsign=false")
        .args(args)
        .current_dir(cwd)
        .env("GIT_AUTHOR_NAME", "test")
        .env("GIT_AUTHOR_EMAIL", "test@localhost")
        .env("GIT_COMMITTER_NAME", "test")
        .env("GIT_COMMITTER_EMAIL", "test@localhost")
        .status()
        .expect("git");
    assert!(status.success(), "git {args:?}");
}

/// A repo with one commit inside the harness's own scratch directory, so the
/// `<repo>-worktrees` sibling this makes cannot collide with another test's.
fn repo(dir: &Path) -> String {
    let root = dir.join("repo");
    std::fs::create_dir_all(&root).unwrap();
    git(&root, &["init", "--quiet", "--initial-branch=main"]);
    std::fs::write(root.join("committed.txt"), "base\n").unwrap();
    git(&root, &["add", "committed.txt"]);
    git(&root, &["commit", "--quiet", "-m", "base"]);
    root.to_string_lossy().to_string()
}

#[tokio::test]
async fn deleting_a_session_takes_the_row_the_pty_and_the_handle() {
    let harness = Harness::new("forget-row");
    let mut events = harness.sessions.subscribe();
    let meta = harness.sessions.create(request("/tmp")).expect("create");
    let id = meta.id.clone();
    assert!(harness.sessions.is_running(&id));

    let deleted = harness.sessions.delete(&id).expect("delete");
    assert_eq!(deleted.session_id, id);
    assert_eq!(deleted.worktree_path, None);
    assert_eq!(deleted.worktree_removed, None, "there was no tree to reap");

    // Every consumer hears it, which is what stops another client's sidebar showing
    // a row this daemon no longer has.
    let event = wait_for(
        &mut events,
        10,
        |e| matches!(e, SessionEvent::Deleted { session_id, .. } if session_id == &id),
    )
    .await;
    assert!(
        matches!(
            &event,
            SessionEvent::Deleted {
                worktree_path: None,
                ..
            }
        ),
        "{event:?}"
    );

    assert!(harness.sessions.meta(&id).is_none());
    assert!(!harness.sessions.ids().contains(&id));
    assert_eq!(
        harness.sessions.attach(&id, 1, 80, 24).unwrap_err(),
        StateError::NotFound,
        "nothing left to attach to"
    );
}

/// The difference from `kill`, stated as a test: a restart is exactly where the two
/// diverge, because a killed session's row is what the next daemon hydrates.
#[tokio::test]
async fn a_deleted_session_does_not_come_back_on_the_next_boot() {
    let harness = Harness::new("forget-restart");
    let kept = harness.sessions.create(request("/tmp")).expect("create");
    let gone = harness.sessions.create(request("/tmp")).expect("create");
    harness.sessions.kill(&kept.id).expect("kill");
    harness.sessions.delete(&gone.id).expect("delete");

    let harness = harness.restart();
    let ids = harness.sessions.ids();
    assert!(ids.contains(&kept.id), "a killed session is still history");
    assert!(!ids.contains(&gone.id), "a deleted one is not");
}

/// juancode-j06t: a delete stops the pty and drops the row, and the pty's exit lands
/// after that and used to `upsert` the row straight back as an exited ghost, stripped
/// of its chain. Waiting for the exit before the restart is what the test above skips.
#[tokio::test]
async fn the_exit_that_follows_a_delete_does_not_resurrect_the_row() {
    let harness = Harness::new("forget-late-exit");
    let mut events = harness.sessions.subscribe();
    let gone = harness.sessions.create(request("/tmp")).expect("create");
    harness.sessions.delete(&gone.id).expect("delete");
    wait_for(
        &mut events,
        10,
        |e| matches!(e, SessionEvent::Exit { session_id, .. } if session_id == &gone.id),
    )
    .await;

    let harness = harness.restart();
    assert!(
        !harness.sessions.ids().contains(&gone.id),
        "the late exit wrote the deleted row back"
    );
}

/// The resurrection path the tombstone closes. Dropping the row makes the
/// conversation id unused again, and unused is exactly what `adopt_external` picks up.
#[tokio::test]
async fn a_forgotten_conversation_is_not_adopted_back() {
    let harness = Harness::new("forget-adopt");
    let adopt = AdoptRequest {
        provider: ProviderId::Claude,
        cli_session_id: "conv-forget-me".into(),
        cwd: "/tmp".into(),
        start_ms: 1,
        cols: 80,
        rows: 24,
        owner: 1,
    };
    let adopted = harness
        .sessions
        .adopt_external(adopt.clone())
        .expect("adopt")
        .expect("a fresh conversation is adoptable");
    assert_eq!(adopted.cli_session_id.as_deref(), Some("conv-forget-me"));

    harness.sessions.delete(&adopted.id).expect("delete");

    assert!(
        harness
            .sessions
            .adopt_external(adopt)
            .expect("the refusal is not an error")
            .is_none(),
        "a conversation somebody deleted is not one waiting to be picked up"
    );
    assert!(harness.sessions.ids().is_empty());
}

/// juancode-oe30: the tree an isolated create made, released by the delete and by
/// nothing else. An exit must not take it — the work in a worktree routinely outlives
/// the agent that did it.
#[tokio::test]
async fn deleting_an_isolated_session_releases_its_worktree() {
    let harness = Harness::new("forget-worktree");
    let root = repo(&harness.dir);
    let mut req = request(&root);
    req.isolate_worktree = true;
    let meta = harness.sessions.create(req).expect("an isolated create");
    let tree = meta.worktree_path.clone().expect("a worktree path");
    assert!(Path::new(&tree).is_dir(), "{tree}");

    // The exit on its own leaves it: this is the assertion that says the reap is on
    // the delete path and not on the pty's death.
    harness.sessions.kill(&meta.id).expect("kill");
    let mut events = harness.sessions.subscribe();
    harness.sessions.delete(&meta.id).expect("delete");
    let event = wait_for(
        &mut events,
        10,
        |e| matches!(e, SessionEvent::Deleted { session_id, .. } if session_id == &meta.id),
    )
    .await;
    assert!(
        matches!(
            &event,
            SessionEvent::Deleted { worktree_path: Some(p), worktree_removed: Some(true), .. }
                if p == &tree
        ),
        "{event:?}"
    );
    // Clean, so it is parked for the next session rather than removed: still on
    // disk, but no longer on the session's branch.
    assert!(Path::new(&tree).is_dir(), "{tree}");
    let head = std::process::Command::new("git")
        .args(["rev-parse", "--abbrev-ref", "HEAD"])
        .current_dir(&tree)
        .output()
        .expect("git");
    assert_eq!(
        String::from_utf8_lossy(&head.stdout).trim(),
        "HEAD",
        "detached"
    );

    // And the next isolated session gets that same tree.
    let mut req = request(&root);
    req.isolate_worktree = true;
    let next = harness
        .sessions
        .create(req)
        .expect("a second isolated create");
    assert_eq!(next.worktree_path.as_deref(), Some(tree.as_str()));
}

/// Uncommitted work is never carried into another agent's checkout: a dirty tree is
/// removed on delete, exactly as it was before there was a pool.
#[tokio::test]
async fn deleting_a_session_with_a_dirty_worktree_removes_it() {
    let harness = Harness::new("forget-dirty-worktree");
    let root = repo(&harness.dir);
    let mut req = request(&root);
    req.isolate_worktree = true;
    let meta = harness.sessions.create(req).expect("an isolated create");
    let tree = meta.worktree_path.clone().expect("a worktree path");
    std::fs::write(Path::new(&tree).join("half-done.txt"), "wip\n").unwrap();

    harness.sessions.kill(&meta.id).expect("kill");
    let mut events = harness.sessions.subscribe();
    harness.sessions.delete(&meta.id).expect("delete");
    let event = wait_for(
        &mut events,
        10,
        |e| matches!(e, SessionEvent::Deleted { session_id, .. } if session_id == &meta.id),
    )
    .await;
    assert!(
        matches!(
            &event,
            SessionEvent::Deleted {
                worktree_removed: Some(true),
                ..
            }
        ),
        "{event:?}"
    );
    assert!(
        !Path::new(&tree).exists(),
        "the tree is what `pnpm loose` finds: {tree}"
    );
}

/// The other half of the same rule, so the reap cannot quietly migrate onto the exit
/// edge without a test noticing.
#[tokio::test]
async fn an_exit_leaves_the_worktree_alone() {
    let harness = Harness::new("keep-worktree");
    let root = repo(&harness.dir);
    let mut req = request(&root);
    req.isolate_worktree = true;
    let meta = harness.sessions.create(req).expect("an isolated create");
    let tree = meta.worktree_path.clone().expect("a worktree path");

    let mut events = harness.sessions.subscribe();
    harness.sessions.kill(&meta.id).expect("kill");
    harness::wait_for_exit(&mut events, &meta.id).await;
    assert!(
        Path::new(&tree).is_dir(),
        "a session ending is not a reason to throw its work away: {tree}"
    );
}

#[tokio::test]
async fn deleting_a_session_this_core_never_had_is_not_found() {
    let harness = Harness::new("forget-missing");
    assert_eq!(
        harness.sessions.delete("no-such-session").unwrap_err(),
        StateError::NotFound
    );
}

/// Sessions usually exit without being deleted, so a full repo frees a slot by
/// parking the least recently updated session in one, without asking: the session
/// keeps its row and its branch, and reactivating it checks the branch out into a
/// slot again. Turning reclaiming off grows the pool instead.
#[tokio::test]
async fn a_full_repo_parks_the_oldest_slot_and_it_comes_back() {
    let harness = Harness::new("reclaim-slot");
    let root = repo(&harness.dir);
    let config = harness.dir.join("worktree-pool.json");
    std::fs::write(&config, r#"{"maxIdlePerRepo":1}"#).unwrap();
    let isolated = || {
        let mut req = request(&root);
        req.isolate_worktree = true;
        req
    };
    let first = harness
        .sessions
        .create(isolated())
        .expect("an isolated create");
    let slot = first.worktree_path.clone().expect("a slot");
    let mut events = harness.sessions.subscribe();
    harness.sessions.kill(&first.id).expect("kill");
    harness::wait_for_exit(&mut events, &first.id).await;

    let second = harness
        .sessions
        .create(isolated())
        .expect("a reclaiming create, no question asked");
    assert_eq!(second.worktree_path.as_deref(), Some(slot.as_str()));
    let parked = harness
        .sessions
        .meta(&first.id)
        .expect("the old session is kept");
    assert_eq!(parked.worktree_path, None);
    assert_eq!(
        std::fs::canonicalize(&parked.cwd).unwrap(),
        std::fs::canonicalize(&root).unwrap(),
        "a parked session waits at the main checkout, not in another session's slot"
    );
    let branch = parked
        .parked_branch
        .clone()
        .expect("its branch is remembered");

    harness.sessions.kill(&second.id).expect("kill");
    harness::wait_for_exit(&mut events, &second.id).await;
    harness
        .sessions
        .reactivate(&first.id, 1, 80, 24)
        .expect("a parked session comes back");
    let back = harness.sessions.meta(&first.id).expect("a row");
    let tree = back.worktree_path.clone().expect("a slot again");
    assert_eq!(back.cwd, tree);
    assert_eq!(back.parked_branch, None);
    let head = std::process::Command::new("git")
        .args(["rev-parse", "--abbrev-ref", "HEAD"])
        .current_dir(&tree)
        .output()
        .unwrap();
    assert_eq!(String::from_utf8_lossy(&head.stdout).trim(), branch);

    std::fs::write(&config, r#"{"maxIdlePerRepo":1,"reclaimOldest":false}"#).unwrap();
    harness.sessions.kill(&first.id).expect("kill");
    harness::wait_for_exit(&mut events, &first.id).await;
    let third = harness
        .sessions
        .create(isolated())
        .expect("a create past the cap");
    assert_ne!(third.worktree_path, back.worktree_path);
    assert!(
        harness
            .sessions
            .meta(&first.id)
            .unwrap()
            .worktree_path
            .is_some(),
        "reclaiming off parks nothing"
    );
}

/// Two creates racing into a full repo must not both reclaim the one stopped slot:
/// each read its owners before either took it, so both parked the same old session
/// and two live agents shared one checkout (juancode-s8ht).
#[tokio::test(flavor = "multi_thread")]
async fn concurrent_creates_in_a_full_repo_never_share_a_slot() {
    let harness = Harness::new("reclaim-race");
    let root = repo(&harness.dir);
    std::fs::write(
        harness.dir.join("worktree-pool.json"),
        r#"{"maxIdlePerRepo":1}"#,
    )
    .unwrap();
    let isolated = || {
        let mut req = request(&root);
        req.isolate_worktree = true;
        req
    };
    let old = harness
        .sessions
        .create(isolated())
        .expect("an isolated create");
    let mut events = harness.sessions.subscribe();
    harness.sessions.kill(&old.id).expect("kill");
    harness::wait_for_exit(&mut events, &old.id).await;

    let gate = std::sync::Arc::new(std::sync::Barrier::new(2));
    let racers: Vec<_> = (0..2)
        .map(|_| {
            let (sessions, gate, req) = (harness.sessions.clone(), gate.clone(), isolated());
            tokio::task::spawn_blocking(move || {
                gate.wait();
                sessions.create(req).expect("a create")
            })
        })
        .collect();
    let mut paths = Vec::new();
    for racer in racers {
        paths.push(racer.await.unwrap().worktree_path.expect("a slot"));
    }
    assert_ne!(paths[0], paths[1], "two live sessions in one worktree");
}

/// A context-rollover successor runs in its predecessor's tree. Taking over moves the
/// tree and the dispatcher to it, so deleting the predecessor (as an orchestrator does
/// once its worker has slept) leaves the successor's uncommitted work where it is.
#[tokio::test]
async fn deleting_a_rolled_over_session_keeps_its_successors_worktree() {
    let harness = Harness::new("forget-rollover-worktree");
    let root = repo(&harness.dir);
    let dispatcher = harness
        .sessions
        .create(request(&root))
        .expect("dispatcher")
        .id;
    let mut req = request(&root);
    req.isolate_worktree = true;
    let old = harness.sessions.create(req).expect("an isolated create");
    assert!(harness.sessions.set_parent_session(&old.id, &dispatcher));
    let tree = old.worktree_path.clone().expect("a worktree path");

    let new = harness
        .sessions
        .create(request(&tree))
        .expect("successor")
        .id;
    assert!(harness.sessions.take_over(&new, &old.id));
    let meta = harness.sessions.meta(&new).expect("successor meta");
    assert_eq!(meta.worktree_path.as_deref(), Some(tree.as_str()));
    assert_eq!(meta.parent_session_id.as_deref(), Some(dispatcher.as_str()));
    assert_eq!(meta.successor_of.as_deref(), Some(old.id.as_str()));
    assert_eq!(
        harness.sessions.meta(&old.id).and_then(|m| m.worktree_path),
        None
    );

    std::fs::write(Path::new(&tree).join("half-done.txt"), "wip\n").unwrap();
    harness.sessions.kill(&old.id).expect("kill");
    harness.sessions.delete(&old.id).expect("delete");
    assert!(
        Path::new(&tree).join("half-done.txt").exists(),
        "the successor's work survives its predecessor's delete"
    );
}

/// Sessions that came back after being deleted (juancode-j06t) still named slots that
/// had been parked, which kept those slots from ever being reused. The slot goes to
/// the next session, and the dead row lets go of it, so deleting that row later does
/// not touch the new session's files.
#[tokio::test]
async fn a_dead_row_neither_holds_a_parked_slot_nor_harms_its_next_session() {
    let harness = Harness::new("ghost-slot");
    let root = repo(&harness.dir);
    let isolated = || {
        let mut req = request(&root);
        req.isolate_worktree = true;
        req
    };
    let ghost = harness.sessions.create(isolated()).expect("a create");
    let slot = ghost.worktree_path.clone().expect("a slot");
    let mut events = harness.sessions.subscribe();
    harness.sessions.kill(&ghost.id).expect("kill");
    harness::wait_for_exit(&mut events, &ghost.id).await;
    // Parked under a row that still names it.
    juancoded_core::worktree::pool::release(&slot, 20).expect("parked");

    let next = harness.sessions.create(isolated()).expect("a create");
    assert_eq!(next.worktree_path.as_deref(), Some(slot.as_str()));
    let row = harness.sessions.meta(&ghost.id).expect("the row is kept");
    assert_eq!(row.worktree_path, None);
    assert!(row.parked_branch.is_some(), "it can still be reopened");

    std::fs::write(Path::new(&slot).join("half-done.txt"), "wip\n").unwrap();
    harness.sessions.delete(&ghost.id).expect("delete");
    assert!(Path::new(&slot).join("half-done.txt").exists());
}

/// Deleting one of two sessions that record the same tree must not detach or remove
/// it: the other may be working there.
#[tokio::test]
async fn deleting_a_session_leaves_a_tree_another_session_still_records() {
    let harness = Harness::new("shared-tree");
    let root = repo(&harness.dir);
    let mut req = request(&root);
    req.isolate_worktree = true;
    let live = harness.sessions.create(req).expect("a create");
    let tree = live.worktree_path.clone().expect("a slot");
    let other = harness.sessions.create(request(&root)).expect("a create");
    // No client path makes two rows share a tree; old data does.
    let harness = harness.restart_after(|store| {
        rusqlite::Connection::open(store)
            .unwrap()
            .execute(
                "UPDATE sessions SET worktree_path = ?1 WHERE id = ?2",
                [&tree, &other.id],
            )
            .unwrap();
    });

    std::fs::write(Path::new(&tree).join("half-done.txt"), "wip\n").unwrap();
    let deleted = harness.sessions.delete(&other.id).expect("delete");
    assert_eq!(deleted.worktree_removed, None);
    assert!(Path::new(&tree).join("half-done.txt").exists());
}
