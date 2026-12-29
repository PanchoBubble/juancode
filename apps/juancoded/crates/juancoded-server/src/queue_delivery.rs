//! Typing a queued steering message into a live session, and settling the claim that
//! says what became of it.
//!
//! This is the other side of [`crate::seed`]. The engine is the same one, and
//! deliberately so: a queued message and a create's `initialInput` both have to survive
//! a CLI that collapses a paste into a chip, a CLI that echoes nothing at all, and a CR
//! that arrives inside a still-open bracketed paste. What is different is not the typing
//! but the two things around it.
//!
//! **The precondition.** A seed goes into a session that is booting; a queued message
//! goes into one that has been up for a while and is between turns. Their readiness
//! waits differ, but neither may treat an already-busy session as evidence of delivery:
//! no bytes have been written by this attempt.
//!
//! **The claim.** Before a byte is written the occurrence is claimed, which is what
//! makes `editQueued` and `dequeueMessage` answer `queue-item-not-found` for text that
//! is already in the agent's box. The claim is settled exactly once, and which of the
//! three outcomes it gets is decided by evidence and not by how the failure felt:
//!
//! - `Delivered` when the bytes reached the agent and the turn started.
//! - `Abandoned` only for [`SeedOutcome::Refused`], which the engine returns when no
//!   write ever succeeded, or when the CLI died holding the text before any Enter. The occurrence goes back to pending at its own
//!   position with its own id, editable again.
//! - `Discarded` for [`SeedOutcome::Failed`], where bytes went out and the delivery
//!   still did not finish. Re-queueing that is how this area has previously shipped a
//!   duplicate paste, so it retires unsent with the reason instead, and an
//!   `undelivered` advisory goes out on the session bus so a human hears about it
//!   (the sidecar relays it to Telegram) instead of the text sitting unsent in silence.
//!
//! A daemon that dies between the claim and the settle leaves the row in flight in the
//! store. The next one never types it: [`Interrupted`] tells whoever connects instead.
//!
//! A claim outstanding is also the anti-duplicate-paste guard across retries:
//! `claim_next` refuses a second claim while one is held, so a payload that landed in
//! the box but has not been submitted keeps its row rather than being pasted again.

use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use juancoded_cordis::services::queue::{ClaimRefused, Content, Delivery, QueueApi};
use juancoded_core::model::SessionActivity;
use juancoded_state::stuck::head;
use juancoded_state::{SessionsApi, StuckAlert, StuckKind};
use tracing::{debug, warn};

use crate::seed::{deliver_text, human_drafting, Precondition, SeedOutcome, SeedTiming};

/// How often the pump looks for a session that can take a delivery.
///
/// A tick rather than an event edge, because the two events that would drive it are
/// exactly the two this loop causes: settling a claim publishes a snapshot, and a
/// delivered message makes the session busy. Waking on those is how a refusal that
/// recurs becomes a spin. One cheap read per session with a queue, four times a second,
/// is the whole cost, and it touches registry state rather than a pty so it cannot wake
/// a sleeping session.
pub const PUMP_TICK: Duration = Duration::from_millis(250);

/// First wait after a refusal, doubling to [`MAX_BACKOFF`].
const BASE_BACKOFF: Duration = Duration::from_secs(2);
/// Ceiling on the wait, so a session that cannot be written to is retried forever but
/// cheaply rather than either abandoned or hammered.
const MAX_BACKOFF: Duration = Duration::from_secs(30);

/// Whether `session` could take a delivery right now.
///
/// Checked before the claim, not after: claiming takes the head row out of the client's
/// hands, and doing that for the length of someone else's turn would make an editable
/// message un-editable for no delivery at all.
pub fn deliverable(
    sessions: &Arc<dyn SessionsApi>,
    queue: &Arc<dyn QueueApi>,
    session: &str,
) -> bool {
    if queue.claimed(session).is_some() {
        return false;
    }
    let snapshot = queue.snapshot(session);
    let Some(head) = snapshot.items.iter().find(|i| i.is_pending()) else {
        return false;
    };
    match sessions.activity(session) {
        Some(SessionActivity::Busy) => false,
        // A picker or approval prompt is open: text would land in its answer field
        // (a subscription result typed into AskUserQuestion's "Other"). Keys are how
        // such a prompt is answered, so they still go.
        Some(SessionActivity::WaitingInput) if matches!(head.content, Content::Text { .. }) => {
            false
        }
        // A person is typing: text pasted now would land in the middle of their draft
        // and the Enter would submit both. It goes once they submit or clear it.
        _ if matches!(head.content, Content::Text { .. }) && human_drafting(sessions, session) => {
            false
        }
        _ => sessions.is_running(session),
    }
}

/// Claim the head of `session`'s queue, type it, and settle.
///
/// `None` means no claim was taken at all, so nothing was settled and nothing moved.
pub async fn deliver_next(
    sessions: &Arc<dyn SessionsApi>,
    queue: &Arc<dyn QueueApi>,
    session: &str,
    timing: SeedTiming,
) -> Option<Delivery> {
    let claim = match queue.claim_next(session) {
        Ok(claim) => claim,
        // Neither is an error. Empty is the ordinary answer, and a claim already
        // outstanding is the guard doing its job: some other pass owns that row and may
        // already have put its bytes on screen.
        Err(ClaimRefused::Empty) => return None,
        Err(ClaimRefused::AlreadyClaimed { id }) => {
            debug!(session, item = %id, "queue: a claim is already outstanding");
            return None;
        }
        // Nothing was typed and the row is still pending, so the pump backs off.
        Err(ClaimRefused::Unrecorded) => return Some(Delivery::Abandoned),
    };

    let outcome = match &claim.content {
        Content::Text { text } => {
            deliver_text(
                Arc::clone(sessions),
                session,
                text,
                timing,
                Precondition::LiveIdle,
            )
            .await
        }
        // A keypress is its own submission: the bytes are the action, there is no text
        // to find on screen and no Enter to add. So it is one write, and the write
        // succeeding is the whole of the evidence there is to have.
        Content::Keys { label, bytes } => match sessions.input(session, bytes) {
            Ok(()) => {
                debug!(session, keys = %label, "queue: keys written");
                SeedOutcome::Submitted {
                    verified_land: false,
                }
            }
            Err(e) => SeedOutcome::Refused {
                reason: format!("the pty refused the keys: {e}"),
            },
        },
    };

    let delivery = match outcome {
        SeedOutcome::Submitted { .. } => Delivery::Delivered,
        SeedOutcome::Refused { reason } => {
            debug!(session, item = %claim.id, reason = %reason, "queue: nothing typed, back to pending");
            Delivery::Abandoned
        }
        SeedOutcome::Failed { reason } => {
            warn!(session, item = %claim.id, reason = %reason, "queue: typed and not submitted, discarding");
            let what = format!(
                "A queued message was not submitted ({reason}). It may still be in the input box"
            );
            sessions.publish_stuck(session, undelivered_alert(&claim.content, &what));
            Delivery::Discarded { reason }
        }
    };
    claim.settle(delivery.clone());
    Some(delivery)
}

/// The advisory for a message that was typed and never submitted. It names the
/// message by its first line, because the text may still be sitting in the box and the
/// human is the one who decides whether to press Enter, edit it, or clear it.
fn undelivered_alert(content: &Content, what: &str) -> StuckAlert {
    let first = content
        .as_text()
        .and_then(|t| t.lines().find(|l| !l.trim().is_empty()))
        .unwrap_or("a queued keypress");
    StuckAlert {
        kind: StuckKind::Undelivered,
        tool: None,
        run: 0,
        quiet_ms: 0,
        advice: format!(
            "{what}, and it will not be retried: \"{}\"",
            head(first.trim(), 120)
        ),
    }
}

/// How long after the first client a later one is still told. The app connects before
/// the sidecar that relays to Telegram, so telling only the first would tell nobody.
/// shortcut: a client reconnecting inside this is told twice; key it on the client once
/// the wire names one.
const REPORT_FOR: Duration = Duration::from_secs(600);

/// When the first client was told, and what.
type Told = (Instant, Vec<(String, StuckAlert)>);

/// The messages the last daemon died typing, reported to each client as it connects.
/// Not published at boot: nobody is connected then, and a daemon that lost the race for
/// its socket must not report (and drop) the rows of the one that won it.
pub struct Interrupted {
    sessions: Arc<dyn SessionsApi>,
    queue: Arc<dyn QueueApi>,
    told: Mutex<Option<Told>>,
}

impl Interrupted {
    pub fn new(sessions: Arc<dyn SessionsApi>, queue: Arc<dyn QueueApi>) -> Self {
        Self {
            sessions,
            queue,
            told: Mutex::new(None),
        }
    }

    /// What a client connecting now has to hear: session, advisory, dispatch id.
    pub fn alerts(&self) -> Vec<(String, StuckAlert, Option<String>)> {
        let mut told = lock(&self.told);
        let (at, alerts) = told.get_or_insert_with(|| {
            let what = "The daemon restarted while typing a queued message. It may or may not have been sent";
            let alerts = self
                .queue
                .take_interrupted()
                .into_iter()
                .map(|(session, item)| {
                    warn!(session = %session, item = %item.id, "queue: in flight when the last daemon died, reporting it undelivered");
                    (session, undelivered_alert(&item.content, what))
                })
                .collect();
            (Instant::now(), alerts)
        });
        if at.elapsed() > REPORT_FOR {
            return Vec::new();
        }
        alerts
            .iter()
            .filter_map(|(session, alert)| {
                let meta = self.sessions.meta(session)?;
                Some((session.clone(), alert.clone(), meta.dispatch_id))
            })
            .collect()
    }
}

/// Run deliveries for every session that can take one, until the task is dropped.
///
/// Deliveries run as their own tasks so one CLI's boot window cannot hold up another
/// session's queue, and an in-flight set keeps a tick from starting a second delivery
/// for a session that is already mid-paste.
pub fn spawn_pump(
    sessions: Arc<dyn SessionsApi>,
    queue: Arc<dyn QueueApi>,
    timing: SeedTiming,
    tick: Duration,
) -> tokio::task::JoinHandle<()> {
    tokio::spawn(async move {
        let in_flight: Arc<Mutex<HashSet<String>>> = Arc::new(Mutex::new(HashSet::new()));
        // A refusal is about the session rather than the message, so retrying it at the
        // tick rate would be a spin over a condition that is not changing. Backoff is
        // per session and cleared the moment a delivery gets through.
        let backoff: Arc<Mutex<HashMap<String, (u32, Instant)>>> =
            Arc::new(Mutex::new(HashMap::new()));
        let mut ticker = tokio::time::interval(tick);
        ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        loop {
            ticker.tick().await;
            for session in queue.sessions() {
                // Deleted or pruned: the stored rows went with the session's own.
                if sessions.meta(&session).is_none() {
                    queue.clear(&session);
                    continue;
                }
                if !deliverable(&sessions, &queue, &session) {
                    continue;
                }
                if let Some((_, until)) = lock(&backoff).get(&session) {
                    if Instant::now() < *until {
                        continue;
                    }
                }
                if !lock(&in_flight).insert(session.clone()) {
                    continue;
                }
                let sessions = Arc::clone(&sessions);
                let queue = Arc::clone(&queue);
                let live = Arc::clone(&in_flight);
                let waits = Arc::clone(&backoff);
                tokio::spawn(async move {
                    let outcome = deliver_next(&sessions, &queue, &session, timing).await;
                    match outcome {
                        Some(Delivery::Abandoned) => {
                            let mut waits = lock(&waits);
                            let entry = waits.entry(session.clone()).or_insert((0, Instant::now()));
                            entry.0 = entry.0.saturating_add(1);
                            entry.1 = Instant::now() + wait_for(entry.0);
                        }
                        // Delivered, discarded, or never claimed: whatever was wrong
                        // with this session is not still wrong.
                        _ => {
                            lock(&waits).remove(&session);
                        }
                    }
                    lock(&live).remove(&session);
                });
            }
        }
    })
}

fn wait_for(strikes: u32) -> Duration {
    BASE_BACKOFF
        .saturating_mul(1u32 << strikes.min(4))
        .min(MAX_BACKOFF)
}

fn lock<T>(m: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::testing::FakeChild;
    use juancoded_cordis::services::queue::{ItemState, QueueError, QueueJournal, SessionQueues};
    use juancoded_core::model::ProviderId;
    use juancoded_persistence::{SessionStore, SqliteStore};
    use std::sync::atomic::Ordering;

    fn fast() -> SeedTiming {
        SeedTiming {
            ready_max_ms: 1_000,
            ready_poll_ms: 20,
            land_ms: 300,
            land_deadline_ms: 900,
            submit_settle_ms: 10,
            submit_ms: 300,
            quiet_enter_ms: 300,
            confirm_ms: 1_200,
            max_enter_attempts: 3,
            poll_ms: 10,
            live_settle_ms: 300,
            ..SeedTiming::default()
        }
    }

    fn queue() -> Arc<dyn QueueApi> {
        SessionQueues::with_epoch("test")
    }

    /// A store file holding session `s`, removed when the test ends.
    struct Disk(std::path::PathBuf);

    impl Disk {
        fn new(label: &str) -> Self {
            let dir = std::env::temp_dir()
                .join(format!("juancoded-queue-{label}-{}", std::process::id()));
            std::fs::remove_dir_all(&dir).ok();
            let disk = Self(dir);
            let meta = FakeChild::new(true).api().meta("s").expect("a row");
            disk.store().upsert(&meta).expect("the session row");
            disk
        }

        fn path(&self) -> String {
            self.0.join("q.db").to_string_lossy().into_owned()
        }

        fn store(&self) -> SqliteStore {
            SqliteStore::open(self.path()).expect("the store")
        }

        /// The queue as a daemon booting over this file sees it.
        fn boot(&self) -> Arc<dyn QueueApi> {
            let journal = QueueJournal::open(&self.path()).expect("the journal");
            SessionQueues::restore(journal).expect("restore")
        }
    }

    impl Drop for Disk {
        fn drop(&mut self) {
            std::fs::remove_dir_all(&self.0).ok();
        }
    }

    #[tokio::test]
    async fn a_pending_message_survives_a_restart_as_last_edited_and_is_typed_once() {
        let disk = Disk::new("pending");
        let before = disk.boot();
        let first = before.enqueue("s", Content::text("frist"), "telegram");
        let gone = before.enqueue("s", Content::text("cancelled"), "telegram");
        before.enqueue("s", Content::text("second"), "handoff");
        before.edit("s", &first.id, "first").unwrap();
        before.remove("s", &gone.id).unwrap();
        // Refused before a byte went out (the CLI died first): pending on disk too.
        before.claim_next("s").unwrap().settle(Delivery::Abandoned);
        drop(before);

        let after = disk.boot();
        let items = after.snapshot("s").items;
        let rows: Vec<_> = items
            .iter()
            .map(|i| (i.content.as_text().unwrap(), i.source.as_str(), i.state))
            .collect();
        assert_eq!(
            rows,
            [
                ("first", "telegram", ItemState::Pending),
                ("second", "handoff", ItemState::Pending)
            ]
        );
        assert_eq!(items[0].id, first.id, "a client's row still names it");
        assert!(after.take_interrupted().is_empty());

        let child = FakeChild::new(true);
        let sessions = child.api();
        assert_eq!(
            deliver_next(&sessions, &after, "s", fast()).await,
            Some(Delivery::Delivered)
        );
        assert_eq!(
            child.written(),
            [crate::seed::paste_bytes("first", true), b"\r".to_vec()]
        );
        drop(after);
        let left = disk.boot().snapshot("s").items;
        assert_eq!(left.len(), 1, "a delivered message does not come back");
        assert_eq!(left[0].content.as_text(), Some("second"));
    }

    #[tokio::test]
    async fn a_message_in_flight_at_a_crash_is_reported_and_never_typed_again() {
        let disk = Disk::new("in-flight");
        let before = disk.boot();
        before.enqueue("s", Content::text("maybe sent"), "telegram");
        // Forgotten, not dropped: a killed process runs no destructor.
        std::mem::forget(before.claim_next("s").unwrap());
        drop(before);

        // The same row when the daemon is stopped rather than killed: the CLI dies under
        // the delivery, which fails with nobody left to tell.
        let stopped = disk.boot();
        stopped.enqueue("s", Content::text("cut short"), "telegram");
        let claim = stopped.claim_next("s").unwrap();
        stopped.stopping();
        claim.settle(Delivery::Discarded {
            reason: "the session exited".into(),
        });
        drop(stopped);

        // A daemon that boots and loses the race for the socket takes nothing.
        drop(disk.boot());

        let after = disk.boot();
        let child = FakeChild::new(true);
        let sessions = child.api();
        assert!(after.snapshot("s").is_empty(), "it is not pending");
        assert!(deliver_next(&sessions, &after, "s", fast()).await.is_none());
        assert!(child.written().is_empty());

        let interrupted = Interrupted::new(sessions, after);
        for client in ["the app", "the sidecar"] {
            let alerts = interrupted.alerts();
            assert_eq!(alerts.len(), 2, "{client}");
            assert!(alerts[1].1.advice.contains("cut short"));
            assert_eq!(alerts[0].0, "s");
            assert_eq!(alerts[0].1.kind, StuckKind::Undelivered);
            assert!(alerts[0].1.advice.contains("maybe sent"));
        }
        assert!(
            disk.boot().take_interrupted().is_empty(),
            "reported once, not after every restart"
        );
    }

    #[tokio::test]
    async fn a_claim_that_cannot_be_stored_is_not_typed() {
        let disk = Disk::new("unrecorded");
        let queue = disk.boot();
        let item = queue.enqueue("s", Content::text("hello"), "telegram");
        let raw = rusqlite::Connection::open(disk.path()).unwrap();
        raw.execute_batch("ALTER TABLE queue RENAME TO queue_away")
            .unwrap();
        let child = FakeChild::new(true);
        let sessions = child.api();
        assert_eq!(
            deliver_next(&sessions, &queue, "s", fast()).await,
            Some(Delivery::Abandoned)
        );
        assert!(child.written().is_empty());
        assert_eq!(
            queue.remove("s", &item.id),
            Err(QueueError::Unavailable),
            "a removal that would not survive a restart is refused, not faked"
        );
        raw.execute_batch("ALTER TABLE queue_away RENAME TO queue")
            .unwrap();
        assert_eq!(
            deliver_next(&sessions, &queue, "s", fast()).await,
            Some(Delivery::Delivered)
        );
    }

    #[test]
    fn deleting_a_session_removes_its_stored_messages() {
        let disk = Disk::new("deleted");
        let queue = disk.boot();
        queue.enqueue("s", Content::text("waiting"), "telegram");
        queue.enqueue("s", Content::text("typing"), "telegram");
        std::mem::forget(queue.claim_next("s").unwrap());
        disk.store().delete("s").unwrap();
        let after = disk.boot();
        assert!(after.sessions().is_empty());
        assert!(after.take_interrupted().is_empty());
    }

    #[tokio::test]
    async fn a_delivered_message_retires_and_the_next_one_becomes_the_head() {
        let child = FakeChild::new(true);
        let sessions = child.api();
        let queue = queue();
        queue.enqueue("s", Content::text("first"), "telegram");
        queue.enqueue("s", Content::text("second"), "telegram");

        assert_eq!(
            deliver_next(&sessions, &queue, "s", fast()).await,
            Some(Delivery::Delivered)
        );
        // The row retires rather than lingering as delivered: what is left is what is
        // still steerable, which is the only list a client is asked to render.
        let items = queue.snapshot("s").items;
        assert_eq!(items.len(), 1);
        assert_eq!(items[0].content.as_text(), Some("second"));
        assert_eq!(
            queue.claimed("s"),
            None,
            "a settled claim is not outstanding"
        );

        // One paste and one Enter, and the paste carries no CR of its own.
        let writes = child.written();
        assert_eq!(writes.len(), 2, "{:?}", child.stream());
        assert_eq!(writes[1], b"\r".to_vec());
    }

    /// The distinction the whole boundary turns on. Nothing was typed, so the
    /// occurrence goes back to pending with its own id at its own position, and stays
    /// editable.
    #[tokio::test]
    async fn a_message_the_engine_could_not_type_comes_back_pending_with_its_own_id() {
        let child = FakeChild::new(true);
        child.busy.store(true, Ordering::Relaxed);
        let sessions = child.api();
        let queue = queue();
        let head = queue.enqueue("s", Content::text("first"), "telegram");
        queue.enqueue("s", Content::text("second"), "telegram");

        assert_eq!(
            deliver_next(&sessions, &queue, "s", fast()).await,
            Some(Delivery::Abandoned)
        );
        assert!(child.written().is_empty(), "nothing was typed");

        let items = queue.snapshot("s").items;
        assert_eq!(items.len(), 2, "an abandoned occurrence is not consumed");
        assert_eq!(items[0].id, head.id, "and it keeps its id");
        assert_eq!(
            items[0].state,
            ItemState::Pending,
            "and becomes editable again"
        );
        assert_eq!(
            items[0].content.as_text(),
            Some("first"),
            "and its position: it was the head and it still is"
        );
        // Editable again is the point, so prove it rather than infer it from the state.
        assert!(queue.edit("s", &head.id, "revised").is_ok());
    }

    /// The other direction, and the one that has shipped a duplicate paste before. The
    /// bytes are in the box, so the occurrence retires with a reason instead of going
    /// back to a queue that would type it a second time.
    #[tokio::test]
    async fn a_message_that_was_typed_and_not_submitted_is_discarded_not_requeued() {
        let child = FakeChild::new(true);
        child.swallows_enter.store(true, Ordering::Relaxed);
        let sessions = child.api();
        let queue = queue();
        queue.enqueue("s", Content::text("ship it"), "telegram");

        let outcome = deliver_next(&sessions, &queue, "s", fast()).await;
        match outcome {
            Some(Delivery::Discarded { reason }) => {
                assert!(reason.contains("never submitted"), "{reason}")
            }
            other => panic!("typed bytes may not be re-queued: {other:?}"),
        }
        assert!(
            queue.snapshot("s").items.is_empty(),
            "it retires unsent rather than waiting to be typed again"
        );
        let pastes = child
            .written()
            .iter()
            .filter(|w| w.as_slice() != b"\r")
            .count();
        assert_eq!(pastes, 1, "pasted exactly once");
        let alerts = child.stuck.lock().unwrap().clone();
        assert_eq!(alerts.len(), 1, "surfaced exactly once: {alerts:?}");
        assert_eq!(alerts[0].kind, StuckKind::Undelivered);
        assert!(alerts[0].advice.contains("ship it"), "{}", alerts[0].advice);

        // Nothing is left to take, so a later pass neither pastes nor surfaces again.
        assert!(deliver_next(&sessions, &queue, "s", fast()).await.is_none());
        assert_eq!(child.stuck.lock().unwrap().len(), 1);
    }

    #[tokio::test]
    async fn an_unconfirmed_codex_repaint_is_not_delivered_or_requeued() {
        let mut child = FakeChild::new(false);
        let script = Arc::get_mut(&mut child).unwrap();
        script.provider = juancoded_core::model::ProviderId::Codex;
        script.enter_repaint = Some(b"\x1b[2J\x1b[H> Ask Codex to do anything");
        let sessions = child.api();
        let queue = queue();
        queue.enqueue("s", Content::text("fixed synthetic marker"), "test");
        let outcome = deliver_next(&sessions, &queue, "s", fast()).await;
        assert!(
            matches!(outcome, Some(Delivery::Discarded { .. })),
            "{outcome:?}"
        );
        assert!(queue.snapshot("s").items.is_empty());
        let expected = vec![
            crate::seed::paste_bytes("fixed synthetic marker", true),
            b"\r".to_vec(),
        ];
        assert_eq!(child.written(), expected);
        assert!(deliver_next(&sessions, &queue, "s", fast()).await.is_none());
        assert_eq!(
            child.written(),
            expected,
            "a later queue pass must not resend it"
        );
        assert_eq!(child.stuck.lock().unwrap().len(), 1);
    }

    const NOTE: &str = "[Session notification 3a816e7b]\n{\"state\":\"idle\"}\nall done";

    /// A child drawing the box claude (`❯`) or codex (`›`) draws.
    fn boxed(
        provider: ProviderId,
        glyph: &'static str,
        under_echo: &'static str,
    ) -> Arc<FakeChild> {
        let mut child = FakeChild::new(true);
        let script = Arc::get_mut(&mut child).unwrap();
        script.provider = provider;
        script.box_glyph = Some(glyph);
        script.under_echo = under_echo;
        child
    }

    /// juancode-q7ji: both CLIs keep a submitted prompt on screen right above the box,
    /// echoed or listed as queued input. That used to read as text still in the box, so
    /// a message the agent had taken was reported as never submitted.
    #[tokio::test]
    async fn a_prompt_shown_above_an_empty_box_was_submitted() {
        for (provider, glyph, under) in [
            (ProviderId::Codex, "›", ""),
            (
                ProviderId::Claude,
                "❯",
                "  ⎿  Queued · ctrl+x ctrl+s to send now",
            ),
        ] {
            let child = boxed(provider, glyph, under);
            let sessions = child.api();
            let queue = queue();
            queue.enqueue("s", Content::text(NOTE), "wire");
            assert_eq!(
                deliver_next(&sessions, &queue, "s", fast()).await,
                Some(Delivery::Delivered),
                "{provider:?}"
            );
            assert_eq!(*child.submitted.lock().unwrap(), vec![NOTE.to_string()]);
            assert_eq!(child.written().len(), 2, "one paste, one Enter");
        }
    }

    /// juancode-q7ji: a CLI on a loaded machine reads nothing for a while. Its Enter is
    /// unread, not lost, and claude takes a run of them read together as text, which left
    /// the message sitting in the box until somebody opened the pane.
    #[tokio::test]
    async fn a_stalled_cli_gets_one_enter_and_submits_once_when_it_wakes() {
        // The second stall outlasts the quiet gap, so Enters do pile up and are
        // swallowed: the prompt is then visibly in the box, and one more submits it.
        for (stall_ms, quiet_enter_ms) in [(700, 5_000), (700, 300)] {
            let child = boxed(ProviderId::Claude, "❯", "");
            child.stalled.store(true, Ordering::Relaxed);
            child.busy_on_enter.store(true, Ordering::Relaxed);
            let sessions = child.api();
            let queue = queue();
            queue.enqueue("s", Content::text(NOTE), "wire");
            let waker = child.clone();
            let wake = tokio::spawn(async move {
                tokio::time::sleep(Duration::from_millis(stall_ms)).await;
                waker.resume();
            });
            let timing = SeedTiming {
                land_ms: 50,
                quiet_enter_ms,
                submit_ms: 200,
                confirm_ms: 4_000,
                max_enter_attempts: 6,
                ..fast()
            };
            let outcome = deliver_next(&sessions, &queue, "s", timing).await;
            wake.await.unwrap();
            assert_eq!(outcome, Some(Delivery::Delivered));
            assert_eq!(*child.submitted.lock().unwrap(), vec![NOTE.to_string()]);
            let enters = child.written().iter().filter(|w| *w == b"\r").count();
            assert_eq!(child.written().len() - enters, 1, "pasted once");
            if quiet_enter_ms > stall_ms {
                assert_eq!(enters, 1, "an unanswered Enter is not repeated");
            } else {
                assert!(enters > 1);
            }
        }
    }

    /// The transcript settles it when the screen cannot: this box has a glyph the engine
    /// does not know, and the submitted text is still in the bottom rows.
    #[tokio::test]
    async fn the_transcript_proves_a_submission_the_screen_does_not() {
        for proven in [true, false] {
            let child = boxed(ProviderId::Claude, "?", "");
            child.writes_transcript.store(proven, Ordering::Relaxed);
            let sessions = child.api();
            let queue = queue();
            queue.enqueue("s", Content::text(NOTE), "wire");
            let outcome = deliver_next(&sessions, &queue, "s", fast()).await;
            assert_eq!(outcome == Some(Delivery::Delivered), proven, "{outcome:?}");
            assert_eq!(child.submitted.lock().unwrap().len(), 1);
        }
    }

    /// What happens to the session between the paste and the Enter decides the message:
    /// a CLI that died took the box with it, so the message is still ours to deliver, and
    /// a dialog that opened must not be answered by our Enter.
    #[tokio::test]
    async fn no_enter_goes_to_a_dead_cli_or_an_open_dialog() {
        for dies in [true, false] {
            let child = FakeChild::new(true);
            let sessions = child.api();
            let queue = queue();
            queue.enqueue("s", Content::text(NOTE), "wire");
            let after = child.clone();
            let change = tokio::spawn(async move {
                while after.written().is_empty() {
                    tokio::time::sleep(Duration::from_millis(5)).await;
                }
                if dies {
                    after.running.store(false, Ordering::Relaxed);
                } else {
                    after.waiting.store(true, Ordering::Relaxed);
                }
            });
            let timing = SeedTiming {
                submit_settle_ms: 200,
                ..fast()
            };
            let outcome = deliver_next(&sessions, &queue, "s", timing).await;
            change.await.unwrap();
            assert_eq!(child.written().len(), 1, "no Enter");
            if dies {
                assert_eq!(outcome, Some(Delivery::Abandoned));
                assert_eq!(queue.snapshot("s").items.len(), 1);
            } else {
                assert!(matches!(outcome, Some(Delivery::Discarded { .. })));
            }
        }
    }

    /// The anti-duplicate-paste guard. A payload that landed in the box but has not
    /// been submitted keeps its claim, so a second pass finds nothing to take rather
    /// than pasting a second copy.
    #[tokio::test]
    async fn a_claim_already_outstanding_stops_a_second_pass_from_pasting_again() {
        let child = FakeChild::new(true);
        let sessions = child.api();
        let queue = queue();
        queue.enqueue("s", Content::text("ship it"), "telegram");

        let held = queue.claim_next("s").expect("the head is claimable");
        assert!(
            deliver_next(&sessions, &queue, "s", fast()).await.is_none(),
            "no claim was taken, so nothing was settled and nothing was typed"
        );
        assert!(child.written().is_empty());
        // And the pre-check agrees, so the pump does not spend a tick finding out.
        assert!(!deliverable(&sessions, &queue, "s"));
        drop(held);
    }

    /// A dropped claim discards rather than re-queues, on purpose: a claim whose fate
    /// nobody recorded may already have put bytes on screen.
    #[tokio::test]
    async fn a_claim_dropped_without_settling_discards_the_occurrence() {
        let queue = queue();
        queue.enqueue("s", Content::text("ship it"), "telegram");
        drop(queue.claim_next("s").expect("the head is claimable"));
        assert!(queue.snapshot("s").items.is_empty());
        assert_eq!(queue.claimed("s"), None);
    }

    #[tokio::test]
    async fn an_empty_or_unwritable_session_is_never_claimed() {
        let child = FakeChild::new(true);
        let sessions = child.api();
        let queue = queue();
        // Nothing queued: the ordinary answer, and not an error.
        assert!(deliver_next(&sessions, &queue, "s", fast()).await.is_none());
        assert!(!deliverable(&sessions, &queue, "s"));

        queue.enqueue("s", Content::text("ship it"), "telegram");
        assert!(deliverable(&sessions, &queue, "s"));
        child.running.store(false, Ordering::Relaxed);
        assert!(
            !deliverable(&sessions, &queue, "s"),
            "an exited session keeps its queue but cannot be typed into"
        );
    }

    #[tokio::test]
    async fn text_waits_while_a_prompt_is_open_but_keys_answer_it() {
        let child = FakeChild::new(true);
        let sessions = child.api();
        let queue = queue();
        child.waiting.store(true, Ordering::Relaxed);
        queue.enqueue("s", Content::text("subscription result"), "wire");
        assert!(
            !deliverable(&sessions, &queue, "s"),
            "text must not land in a picker"
        );

        let q2 = self::queue();
        q2.enqueue("s", Content::keys("1", vec![b'1']), "native");
        assert!(
            deliverable(&sessions, &q2, "s"),
            "a keypress answers the picker"
        );

        child.waiting.store(false, Ordering::Relaxed);
        assert!(
            deliverable(&sessions, &queue, "s"),
            "idle again: the text goes"
        );
    }

    /// juancode-hosg: a person half-way through typing never has a queued message
    /// pasted into their draft. Keys still go (they answer prompts, not compose), and
    /// once the draft is submitted, cleared or left quiet past the hold, the text goes.
    #[tokio::test]
    async fn text_waits_while_a_person_has_an_unsubmitted_draft() {
        let child = FakeChild::new(true);
        let sessions = child.api();
        let queue = queue();
        queue.enqueue("s", Content::text("[Session notification] done"), "wire");
        child
            .draft_ms
            .store(juancoded_core::model::now_ms(), Ordering::Relaxed);
        assert!(!deliverable(&sessions, &queue, "s"), "not into a draft");
        // Even a pass that skips the pre-check writes nothing.
        assert_eq!(
            deliver_next(&sessions, &queue, "s", fast()).await,
            Some(Delivery::Abandoned)
        );
        assert!(child.written().is_empty());

        let keys = self::queue();
        keys.enqueue("s", Content::keys("esc", vec![0x1b]), "native");
        assert!(deliverable(&sessions, &keys, "s"), "keys are not text");

        child.draft_ms.store(
            juancoded_core::model::now_ms() - crate::seed::DRAFT_HOLD_MS,
            Ordering::Relaxed,
        );
        assert!(
            deliverable(&sessions, &queue, "s"),
            "a stale draft stops holding"
        );
        child.draft_ms.store(0, Ordering::Relaxed);
        assert!(
            deliverable(&sessions, &queue, "s"),
            "submitted: the text goes"
        );

        // Immediately after a human Enter submit (before the CLI flips Busy), the
        // short submit hold prevents a queued notification from racing the turn start.
        child
            .submit_ms
            .store(juancoded_core::model::now_ms(), Ordering::Relaxed);
        assert!(
            !deliverable(&sessions, &queue, "s"),
            "fresh human submit holds delivery briefly until Busy or settle"
        );
        child.submit_ms.store(
            juancoded_core::model::now_ms() - crate::seed::SUBMIT_HOLD_MS,
            Ordering::Relaxed,
        );
        assert!(
            deliverable(&sessions, &queue, "s"),
            "expired submit hold releases delivery"
        );
    }

    /// juancode-0sn: someone types between our paste and our Enter. Pressing Enter
    /// would submit their words with ours, so the delivery stops short and says so.
    #[tokio::test]
    async fn a_person_typing_between_paste_and_enter_gets_no_enter_pressed() {
        let child = FakeChild::new(true);
        child.human_types_after_paste.store(true, Ordering::Relaxed);
        let sessions = child.api();
        let queue = queue();
        queue.enqueue("s", Content::text("ship it"), "telegram");

        let outcome = deliver_next(&sessions, &queue, "s", fast()).await;
        assert!(
            matches!(&outcome, Some(Delivery::Discarded { reason }) if reason.contains("started typing")),
            "{outcome:?}"
        );
        assert!(
            !child.written().iter().any(|w| w.as_slice() == b"\r"),
            "no Enter on the human's draft: {:?}",
            child.stream()
        );
    }

    /// A keypress is its own submission: one write, no land check, no Enter added.
    #[tokio::test]
    async fn a_queued_keypress_is_written_once_and_nothing_is_appended() {
        let child = FakeChild::new(true);
        let sessions = child.api();
        let queue = queue();
        queue.enqueue("s", Content::keys("esc", vec![0x1b]), "native");

        assert_eq!(
            deliver_next(&sessions, &queue, "s", fast()).await,
            Some(Delivery::Delivered)
        );
        assert_eq!(child.written(), vec![vec![0x1b]]);
        assert!(queue.snapshot("s").items.is_empty());
    }
}
