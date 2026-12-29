//! Fixtures shared by the tests in this crate.
//!
//! Two of them, and they answer different questions. [`handles`] is the real state
//! layer over an in-memory store with `/bin/cat` in place of a provider CLI, for
//! anything about the tree or the wire. [`FakeChild`] is a session whose whole
//! observable behaviour is scripted, for anything about delivery: both the seed engine
//! and the queue's claim boundary need to assert which bytes a child received in which
//! order, and that answer must not depend on when a real process happened to be
//! scheduled.

use std::sync::atomic::{AtomicBool, AtomicI64, Ordering};
use std::sync::{Arc, Mutex};

use juancoded_core::model::{ProviderId, SessionActivity, SessionMeta, SessionStatus};
use juancoded_state::registry::{AdoptRequest, Attached, CreateRequest, SessionEvent, StateError};
use juancoded_state::{ClientId, QueuedMessage, ReapProbe, ResizeOutcome, SessionsApi};
use juancoded_vt::{Snapshot, TerminalModel};
use tokio::sync::broadcast;

use crate::serve::CoreHandles;

pub fn handles() -> CoreHandles {
    let (loader, _, sessions) =
        juancoded_state::boot_with(&juancoded_state::test_entries("/bin/cat", &[]))
            .expect("the test tree mounts");
    let handles = CoreHandles::from_loader(&loader, sessions);
    // The loader owns every mounted plugin's effects, so it has to outlive the handles
    // it vended; leaking it for the length of a test is cheaper than threading it
    // through every call site.
    std::mem::forget(loader);
    handles
}

pub fn sessions() -> Arc<dyn SessionsApi> {
    handles().sessions
}

/// A session whose whole observable behaviour is scripted: what it echoes, when
/// it exits, and every byte it was written.
///
/// A real pty is in the end-to-end case below and in the conformance suite. It is
/// the wrong instrument for "exactly once", where the question is which bytes the
/// child received in which order, and the answer must not depend on when a child
/// process happened to be scheduled.
pub struct FakeChild {
    pub provider: ProviderId,
    /// Startup can repaint an empty input after Enter without starting a turn.
    pub enter_repaint: Option<&'static [u8]>,
    pub busy_on_enter: AtomicBool,
    writes: Mutex<Vec<Vec<u8>>>,
    model: Mutex<TerminalModel>,
    /// Whether the child paints what it is sent, the way a TUI's input box does.
    echoes: bool,
    /// Codex replaces a large paste with a chip rather than literal prompt text.
    pub collapses_paste: AtomicBool,
    /// The chip a collapsed paste shows; cursor-agent turns an image path into `[Image #1]`.
    pub paste_chip: &'static [u8],
    /// cursor-agent's composer: a viewport this many rows tall, scrolled to the end of
    /// the paste, so the start of a taller one never reaches the grid.
    pub composer_rows: Option<usize>,
    /// A child that takes the paste and does nothing at all with the Enter, which
    /// is the shape of the bug this engine exists for: the prompt sits typed and
    /// unsent, and the delivery has to say so rather than report a submission.
    pub swallows_enter: AtomicBool,
    pub running: AtomicBool,
    pub busy: AtomicBool,
    /// A picker or approval prompt is open (activity `WaitingInput`).
    pub waiting: AtomicBool,
    pub dormant: AtomicBool,
    /// When a person last typed into an unsubmitted draft; 0 for none.
    pub draft_ms: AtomicI64,
    pub submit_ms: AtomicI64,
    /// A person starts typing the moment the core's paste arrives.
    pub human_types_after_paste: AtomicBool,
    /// Draw the input box claude and codex do: this glyph between two rules, with a
    /// submitted prompt echoed above it.
    pub box_glyph: Option<&'static str>,
    /// What the box shows under a submitted prompt, e.g. claude's `⎿  Queued` line.
    pub under_echo: &'static str,
    /// The CLI's event loop is stuck: input waits unread until [`FakeChild::resume`].
    pub stalled: AtomicBool,
    unread: Mutex<Vec<Vec<u8>>>,
    boxed: Mutex<String>,
    /// Prompts the CLI took, i.e. how many turns or queued inputs it was really given.
    pub submitted: Mutex<Vec<String>>,
    /// Report `submitted` as the CLI's transcript.
    pub writes_transcript: AtomicBool,
    /// Every advisory published about this child, in order.
    pub stuck: Mutex<Vec<juancoded_state::StuckAlert>>,
    events: broadcast::Sender<SessionEvent>,
}

impl FakeChild {
    pub fn new(echoes: bool) -> Arc<Self> {
        // A settled banner, so the readiness wait has something stable to see.
        Self::painting(echoes, b"fake-agent ready\r\n")
    }

    /// A child showing nothing at all: on the way up that is a CLI that has not painted
    /// yet, and on a live session it is one that just cleared for the next turn.
    pub fn blank(echoes: bool) -> Arc<Self> {
        Self::painting(echoes, b"")
    }

    fn painting(echoes: bool, banner: &[u8]) -> Arc<Self> {
        let mut model = TerminalModel::new(80, 24, 100);
        model.feed(banner);
        let (events, _) = broadcast::channel(16);
        Arc::new(Self {
            provider: ProviderId::Claude,
            enter_repaint: None,
            busy_on_enter: AtomicBool::new(false),
            writes: Mutex::new(Vec::new()),
            model: Mutex::new(model),
            echoes,
            collapses_paste: AtomicBool::new(false),
            paste_chip: b"[Pasted Content 1452 chars]",
            composer_rows: None,
            swallows_enter: AtomicBool::new(false),
            running: AtomicBool::new(true),
            busy: AtomicBool::new(false),
            waiting: AtomicBool::new(false),
            dormant: AtomicBool::new(false),
            draft_ms: AtomicI64::new(0),
            submit_ms: AtomicI64::new(0),
            human_types_after_paste: AtomicBool::new(false),
            box_glyph: None,
            under_echo: "",
            stalled: AtomicBool::new(false),
            unread: Mutex::new(Vec::new()),
            boxed: Mutex::new(String::new()),
            submitted: Mutex::new(Vec::new()),
            writes_transcript: AtomicBool::new(false),
            stuck: Mutex::new(Vec::new()),
            events,
        })
    }

    pub fn paint(&self, bytes: &[u8]) {
        self.model.lock().unwrap().feed(bytes);
    }

    /// Read everything that arrived during a stall in one go. A run of Enters read
    /// together is text to claude 2.1, not a submission, which is what left prompts
    /// sitting in the box.
    pub fn resume(&self) {
        self.stalled.store(false, Ordering::Relaxed);
        let unread = std::mem::take(&mut *self.unread.lock().unwrap());
        let enters = unread.iter().filter(|w| w.as_slice() == b"\r").count();
        for data in unread.iter().filter(|w| w.as_slice() != b"\r") {
            self.take_boxed(data);
        }
        if enters == 1 {
            self.take_boxed(b"\r");
        }
    }

    /// One write, as a CLI that draws its own input box takes it.
    fn take_boxed(&self, data: &[u8]) {
        let glyph = self.box_glyph.expect("only a boxed child gets here");
        let mut text = self.boxed.lock().unwrap();
        let mut echo = String::new();
        if data == b"\r" {
            if self.swallows_enter.load(Ordering::Relaxed) || text.is_empty() {
                return;
            }
            let taken = std::mem::take(&mut *text);
            echo = format!(
                "{glyph} {}\n{}",
                taken.replace('\n', "\n  "),
                self.under_echo
            );
            self.submitted.lock().unwrap().push(taken);
            if self.busy_on_enter.load(Ordering::Relaxed) {
                self.busy.store(true, Ordering::Relaxed);
            }
        } else {
            let pasted = String::from_utf8_lossy(data);
            text.push_str(
                pasted
                    .trim_start_matches("\x1b[200~")
                    .trim_end_matches("\x1b[201~"),
            );
        }
        let rule = "─".repeat(80);
        let shown = text.replace('\n', "\n  ");
        let frame = format!("{echo}\n{rule}\n{glyph} {shown}\n{rule}\n  ? for shortcuts");
        let mut model = self.model.lock().unwrap();
        // Anchored at the bottom, where both CLIs keep their box.
        model.feed(b"\x1b[2J\x1b[24;1H");
        model.feed(frame.replace('\n', "\r\n").as_bytes());
    }

    pub fn written(&self) -> Vec<Vec<u8>> {
        self.writes.lock().unwrap().clone()
    }

    /// Every byte the child was sent, in order, as one string.
    pub fn stream(&self) -> String {
        String::from_utf8_lossy(&self.written().concat()).into_owned()
    }

    pub fn api(self: &Arc<Self>) -> Arc<dyn SessionsApi> {
        self.clone()
    }

    /// Put an event on this fake's bus, for the watchers that key on one rather than
    /// on bytes. Ignores "nobody is listening", like every publisher in the registry.
    pub fn publish(&self, event: SessionEvent) {
        let _ = self.events.send(event);
    }
}

impl SessionsApi for FakeChild {
    /// Unlimited: a fixture that pruned would delete the session a scenario is
    /// halfway through addressing.
    fn retention(&self) -> usize {
        0
    }

    /// Nothing to persist: this fake holds no scrollback.
    fn flush_all(&self) -> usize {
        0
    }

    /// This fake has no activity detector, and the queue engine it stands in for
    /// classifies busy off `busy` below rather than off any transcript.
    fn on_transcript(&self, _id: &str, _records: &[juancoded_transcripts::TranscriptRecord]) {}
    fn fold_usage(&self, _id: &str, _records: &[juancoded_transcripts::TranscriptRecord]) {}
    fn publish_stuck(&self, _id: &str, alert: juancoded_state::StuckAlert) {
        self.stuck.lock().unwrap().push(alert);
    }

    fn set_meta(
        &self,
        _id: &str,
        _title: Option<&str>,
        _archived: Option<bool>,
    ) -> Result<(), StateError> {
        unimplemented!()
    }

    fn human_draft(&self, _id: &str) -> Option<i64> {
        let ms = self.draft_ms.load(Ordering::Relaxed);
        (ms != 0).then_some(ms)
    }

    fn human_submit(&self, _id: &str) -> Option<i64> {
        let ms = self.submit_ms.load(Ordering::Relaxed);
        (ms != 0).then_some(ms)
    }

    fn prompt_taken(&self, _id: &str, text: &str, _since_ms: i64) -> bool {
        self.writes_transcript.load(Ordering::Relaxed)
            && self.submitted.lock().unwrap().iter().any(|p| p == text)
    }

    fn input(&self, _id: &str, data: &[u8]) -> Result<(), StateError> {
        self.writes.lock().unwrap().push(data.to_vec());
        if data != b"\r" && self.human_types_after_paste.load(Ordering::Relaxed) {
            let at = juancoded_core::model::now_ms();
            self.draft_ms.store(at, Ordering::Relaxed);
        }
        if self.stalled.load(Ordering::Relaxed) {
            self.unread.lock().unwrap().push(data.to_vec());
            return Ok(());
        }
        if self.box_glyph.is_some() {
            self.take_boxed(data);
            return Ok(());
        }
        let mut model = self.model.lock().unwrap();
        if data == b"\r" && self.swallows_enter.load(Ordering::Relaxed) {
            // Nothing moves: the box keeps the text and the child never answers.
        } else if data == b"\r" {
            // A scripted startup repaint need not mean the child took a turn.
            model.feed(
                self.enter_repaint
                    .unwrap_or(b"\x1b[2J\x1b[Hthe child ran its turn\r\n"),
            );
            if self.busy_on_enter.load(Ordering::Relaxed) {
                self.busy.store(true, Ordering::Relaxed);
            }
        } else if self.echoes {
            // Painted at the bottom of the grid, because that is where a TUI's
            // input box is and the submission check only looks there. Echoing at
            // the top would make every delivery read as submitted the instant it
            // was pasted, which is the bug being tested for rather than a fixture
            // detail.
            model.feed(b"\x1b[24;1H");
            if self.collapses_paste.load(Ordering::Relaxed) {
                model.feed(self.paste_chip);
            } else if let Some(rows) = self.composer_rows {
                let text = String::from_utf8_lossy(data);
                let text = text
                    .trim_start_matches("\x1b[200~")
                    .trim_end_matches("\x1b[201~");
                let wrapped = word_wrap(text, 76);
                for row in &wrapped[wrapped.len().saturating_sub(rows)..] {
                    model.feed(row.as_bytes());
                    model.feed(b"\r\n");
                }
            } else {
                model.feed(data);
            }
            model.feed(b"\r\n");
        }
        Ok(())
    }

    fn snapshot(&self, _id: &str) -> Option<Snapshot> {
        Some(self.model.lock().unwrap().snapshot())
    }

    fn is_running(&self, _id: &str) -> bool {
        self.running.load(Ordering::Relaxed)
    }

    fn activity(&self, _id: &str) -> Option<SessionActivity> {
        Some(if self.busy.load(Ordering::Relaxed) {
            SessionActivity::Busy
        } else if self.waiting.load(Ordering::Relaxed) {
            SessionActivity::WaitingInput
        } else {
            SessionActivity::Idle
        })
    }

    fn meta(&self, id: &str) -> Option<SessionMeta> {
        let mut meta = SessionMeta::new(
            id.into(),
            self.provider,
            "/tmp".into(),
            "fake".into(),
            0,
            false,
        );
        meta.status = if self.running.load(Ordering::Relaxed) {
            SessionStatus::Running
        } else {
            SessionStatus::Exited
        };
        meta.dormant = self.dormant.load(Ordering::Relaxed);
        Some(meta)
    }

    // Nothing below is on the delivery path; a fake that pretended otherwise
    // would be lying about what this test covers.
    fn subscribe(&self) -> broadcast::Receiver<SessionEvent> {
        self.events.subscribe()
    }
    fn ids(&self) -> Vec<String> {
        vec!["fake".into()]
    }
    fn sessions(&self) -> Vec<SessionMeta> {
        vec![]
    }
    fn delete(&self, _id: &str) -> Result<juancoded_state::Deleted, StateError> {
        Err(StateError::NotFound)
    }
    fn grid(&self, _id: &str) -> Option<(u16, u16)> {
        Some((80, 24))
    }
    /// No ring behind this fixture: it models a child, not a store, and the reads
    /// that care about retained bytes are measured against the real registry.
    fn scrollback(&self, _id: &str) -> Option<String> {
        None
    }
    fn grid_owner(&self, _id: &str) -> Option<ClientId> {
        None
    }
    fn create(&self, _req: CreateRequest) -> Result<SessionMeta, StateError> {
        unimplemented!("the fake is handed an already-created session")
    }
    fn adopt_external(&self, _req: AdoptRequest) -> Result<Option<SessionMeta>, StateError> {
        unimplemented!()
    }
    fn attach(&self, _id: &str, _o: ClientId, _c: u16, _r: u16) -> Result<Attached, StateError> {
        unimplemented!()
    }
    fn reactivate(
        &self,
        _id: &str,
        _o: ClientId,
        _c: u16,
        _r: u16,
    ) -> Result<Option<Attached>, StateError> {
        unimplemented!()
    }
    fn restart_fresh(
        &self,
        _id: &str,
        _o: ClientId,
        _c: u16,
        _r: u16,
    ) -> Result<Attached, StateError> {
        unimplemented!()
    }
    fn set_skip_permissions(
        &self,
        _id: &str,
        _skip: bool,
        _o: ClientId,
        _c: u16,
        _r: u16,
    ) -> Result<Attached, StateError> {
        unimplemented!()
    }
    fn queue(&self, _id: &str) -> Vec<QueuedMessage> {
        Vec::new()
    }
    fn queue_message(&self, _id: &str, _text: &str) -> Result<Option<QueuedMessage>, StateError> {
        unimplemented!()
    }
    fn dequeue_message(&self, _id: &str, _message_id: &str) -> Result<bool, StateError> {
        unimplemented!()
    }
    fn resize(&self, _id: &str, _o: ClientId, _c: u16, _r: u16) -> ResizeOutcome {
        unimplemented!()
    }
    fn take_grid(&self, _i: &str, _o: ClientId, _c: u16, _r: u16) -> ResizeOutcome {
        unimplemented!()
    }
    fn release_grid(&self, _i: &str, _o: ClientId) {}
    fn release_client(&self, _owner: ClientId) {}
    fn kill(&self, _id: &str) -> Result<(), StateError> {
        self.running.store(false, Ordering::Relaxed);
        Ok(())
    }
    /// No pty, so no child pid — which is exactly what a reaper sweep over this fake
    /// should see. The reaper's own behaviour is measured against a fake that does
    /// have one, in `juancoded_state::reaper::tests`.
    fn reap_probe(&self, id: &str) -> Option<ReapProbe> {
        Some(ReapProbe {
            id: id.into(),
            cwd: "/tmp".into(),
            cli_session_id: Some("fake-cli-id".into()),
            running: self.running.load(Ordering::Relaxed),
            child_pid: None,
            activity: self.activity(id).unwrap_or(SessionActivity::Idle),
            open_tool_call: false,
            last_input_ms: 0,
            last_output_ms: 0,
            output_bytes: 0,
            last_busy_ms: 0,
            updated_at: 0,
        })
    }
    fn mark_dormant(&self, _id: &str) -> bool {
        !self.dormant.swap(true, Ordering::Relaxed)
    }
}

/// Greedy word wrap of each line of `text` to `width` columns, the way a composer
/// reflows a paste into visual rows.
fn word_wrap(text: &str, width: usize) -> Vec<String> {
    let mut rows = Vec::new();
    for line in text.split('\n') {
        let mut row = String::new();
        for word in line.split(' ') {
            if !row.is_empty() && row.len() + 1 + word.len() > width {
                rows.push(std::mem::take(&mut row));
            }
            if !row.is_empty() {
                row.push(' ');
            }
            row.push_str(word);
        }
        rows.push(row);
    }
    rows
}
