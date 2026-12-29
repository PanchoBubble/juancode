//! Verified delivery of a create's `initialInput` — the paste, then the Enter.
//!
//! A dispatch arrives as one `create` frame carrying the prompt, and the session it
//! creates is spawned before its CLI has painted anything. Writing the prompt into
//! that pty is not delivering it: without a submitting Enter the agent sits with the
//! prompt typed and unsent, so nothing runs, no activity edge fires, and a mirror
//! that only learns of a session on its first activity never learns of it at all.
//!
//! Appending a newline is the tempting fix and it is the wrong one. A CR that arrives
//! inside a still-open bracketed paste is read as a literal newline rather than
//! submit, and a CR that arrives before the input box is interactive is read by
//! nobody. So this is the same three-step engine `Session.autoSubmit` runs on the
//! Swift side: wait for the screen to settle, paste (bracketed, when the CLI reads
//! those markers), confirm the paste is actually on screen, and only then send a lone
//! Enter and confirm the submission.
//!
//! It differs from the Swift engine in one place, and deliberately. Swift's land
//! check is "the prompt is visible in the grid", which is true of every real TUI and
//! false of a child that does not echo — a line-oriented stand-in, `cat`, anything
//! not painting an input box. Swift gives up there and never sends the Enter. Here a
//! screen that has not moved at all since the paste is read as "this child echoes
//! nothing", and the Enter goes anyway with the submission confirmed against the
//! child's own output instead. Claude, Codex and Cursor are stricter: their idle redraws
//! can look like that output, so an unverified paste needs a turn, the CLI's own
//! `working` report, or its transcript.
//! What is never done is the thing the Swift bugs
//! (juancode-8sta, juancode-g4id) were about: a re-paste. A written paste may have
//! reached the CLI whatever the screen does next, so it goes out exactly once.

use std::sync::Arc;
use std::time::Duration;

use juancoded_core::model::{
    now_ms, PromptDelivery, PromptDeliveryState, ProviderId, SessionActivity,
};
use juancoded_state::SessionsApi;
use tracing::{debug, warn};

/// Where a delivery ended up. `verified_land` is whether the prompt was actually
/// *seen* in the grid before the Enter, so a caller can tell a fully verified
/// delivery from one that trusted the child's output instead.
///
/// The two failures are separate because one caller cannot treat them alike. A queued
/// message is returned to its queue only when the engine can prove it typed nothing,
/// and re-queueing a payload that may already be sitting in the agent's box is how
/// this area has shipped duplicate pastes before. So the split is by evidence, not by
/// severity: [`Self::Refused`] is exactly the case where no write ever succeeded.
/// Why a [`Precondition::LiveIdle`] delivery is refused when the agent is working. A
/// caller that can wait for the turn to end tells this refusal apart from the rest.
pub const MID_TURN: &str = "the session is in the middle of a turn";

/// Why a delivery is refused while a person has an unsubmitted draft in the composer.
pub const HUMAN_DRAFT: &str = "a person has an unsubmitted draft in the input box";

/// How long a person's unsubmitted draft holds back a queued message after their
/// last keystroke. Long enough to finish a thought; finite so a draft abandoned
/// mid-word does not hold the queue forever.
pub const DRAFT_HOLD_MS: i64 = 5 * 60_000;

/// How long a fresh human Enter submission holds back a queued message while the CLI
/// parses the prompt and flips Idle → Busy. Cleared immediately once the session enters
/// Busy, so turns that start quickly pay zero extra latency.
pub const SUBMIT_HOLD_MS: i64 = 2_000;

/// Whether a person is drafting in `id`'s composer — either holding an unsubmitted
/// draft within [`DRAFT_HOLD_MS`] of their last keystroke, or within [`SUBMIT_HOLD_MS`]
/// of pressing Enter before the CLI has entered Busy.
pub fn human_drafting(sessions: &Arc<dyn SessionsApi>, id: &str) -> bool {
    let now = now_ms();
    sessions
        .human_draft(id)
        .is_some_and(|at| now.saturating_sub(at) < DRAFT_HOLD_MS)
        || sessions
            .human_submit(id)
            .is_some_and(|at| now.saturating_sub(at) < SUBMIT_HOLD_MS)
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SeedOutcome {
    Submitted {
        verified_land: bool,
    },
    /// Stopped before any byte reached the pty, or before the first Enter in a CLI that
    /// then died with its input box. Nothing of it is left anywhere, so a caller may
    /// safely act as though the delivery never started.
    Refused {
        reason: String,
    },
    /// Bytes went out and the delivery still did not finish. Whatever they put on
    /// screen is still there, so a caller must not assume a clean slate.
    Failed {
        reason: String,
    },
}

impl SeedOutcome {
    /// The row's record of this outcome.
    pub fn delivery(&self) -> PromptDelivery {
        let (state, verified) = match self {
            Self::Submitted { verified_land } => {
                (PromptDeliveryState::Submitted, Some(*verified_land))
            }
            Self::Refused { .. } => (PromptDeliveryState::Refused, None),
            Self::Failed { .. } => (PromptDeliveryState::Failed, None),
        };
        PromptDelivery {
            state,
            verified,
            reason: self.reason().map(str::to_string),
            at: juancoded_core::model::now_ms(),
        }
    }

    pub fn is_submitted(&self) -> bool {
        matches!(self, Self::Submitted { .. })
    }

    /// The reason a delivery did not submit, whichever way it failed.
    pub fn reason(&self) -> Option<&str> {
        match self {
            Self::Submitted { .. } => None,
            Self::Refused { reason } | Self::Failed { reason } => Some(reason),
        }
    }

    /// Refused only because the agent was mid-turn: nothing was typed, and the same
    /// text will go in cleanly once the turn ends.
    pub fn is_mid_turn(&self) -> bool {
        matches!(self, Self::Refused { reason } if reason == MID_TURN)
    }

    /// Classify a stop by the one thing that decides it: whether a write has already
    /// succeeded for this delivery.
    fn stopped(wrote: bool, reason: impl Into<String>) -> Self {
        let reason = reason.into();
        if wrote {
            Self::Failed { reason }
        } else {
            Self::Refused { reason }
        }
    }
}

/// What the engine may assume about the session before it pastes.
///
/// Booting waits for the first painted screen; a live idle session may be blank.
/// Neither precondition treats a busy session as proof that this text was submitted.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Precondition {
    /// A session that was just spawned. Wait out the CLI's boot window; refuse an
    /// already-busy session without assuming this prompt reached it.
    Booting,
    /// A session that has been up for a while and is between turns. It settled long
    /// ago, so a busy session here is not evidence of a delivery that already
    /// happened, it is a turn in progress: pasting into it would interleave this text
    /// with whatever the agent is doing, so the delivery is refused instead.
    LiveIdle,
}

/// Timing budgets for one delivery. Mirrors the `Seed` block in
/// `apps/native/Sources/JuancodeCore/Session.swift`; a test overrides them so a case
/// about the state machine does not cost the CLI boot window.
#[derive(Debug, Clone, Copy)]
pub struct SeedTiming {
    /// Cap on waiting for the TUI to settle before pasting (MCP startup can be slow);
    /// we paste anyway once it elapses.
    pub ready_max_ms: u64,
    /// The same wait for a session that is already up, and much shorter because it is
    /// waiting for something else. There is no boot to sit through: the only thing that
    /// could still be moving is the tail of the last turn.
    pub live_settle_ms: u64,
    pub ready_poll_ms: u64,
    /// Per-round budget for the paste to show up on screen.
    pub land_ms: u64,
    /// Total budget for a paste that moved the screen without visibly landing to show
    /// up late. There is only ever one paste.
    pub land_deadline_ms: u64,
    /// Gap between the paste's end marker and the submitting Enter, so the CR is not
    /// swallowed as a literal newline by a still-open paste.
    pub submit_settle_ms: u64,
    /// The gap before another Enter when the prompt is visibly still in the box.
    pub submit_ms: u64,
    /// The gap before another Enter when the CLI has painted nothing since the last one.
    pub quiet_enter_ms: u64,
    /// Total budget for the submission to be confirmed. Long, because a CLI on a loaded
    /// machine has been seen to stall for over two minutes and then take the prompt.
    pub confirm_ms: u64,
    pub poll_ms: u64,
    /// Most Enters one delivery may press.
    pub max_enter_attempts: usize,
    /// Rows of the bottom of the screen treated as the input box.
    pub input_rows: usize,
}

impl Default for SeedTiming {
    fn default() -> Self {
        Self {
            ready_max_ms: 45_000,
            live_settle_ms: 2_000,
            ready_poll_ms: 200,
            land_ms: 2_000,
            land_deadline_ms: 60_000,
            submit_settle_ms: 200,
            submit_ms: 4_000,
            quiet_enter_ms: 30_000,
            confirm_ms: 180_000,
            poll_ms: 150,
            max_enter_attempts: 6,
            input_rows: 16,
        }
    }
}

/// Deliver `text` into a freshly created session and confirm it was submitted.
///
/// Runs as its own task: the create reply must not wait on a CLI's boot window.
pub async fn deliver_seed(
    sessions: Arc<dyn SessionsApi>,
    id: &str,
    text: &str,
    timing: SeedTiming,
) -> SeedOutcome {
    deliver_text(sessions, id, text, timing, Precondition::Booting).await
}

/// The engine itself: one paste, one verified Enter, into a session in the state
/// `precondition` describes.
pub async fn deliver_text(
    sessions: Arc<dyn SessionsApi>,
    id: &str,
    text: &str,
    timing: SeedTiming,
    precondition: Precondition,
) -> SeedOutcome {
    // Nothing has been written yet, and every stop from here reads this to say whether
    // it may be treated as "the delivery never started".
    let mut wrote = false;
    let trimmed = text.trim();
    if trimmed.is_empty() {
        return SeedOutcome::Submitted {
            verified_land: true,
        };
    }
    let provider = sessions.meta(id).map(|m| m.provider);
    let bracketed = provider
        .map(|p| juancoded_core::provider::Providers::spec(p).bracketed_paste)
        .unwrap_or(true);
    let signature = signature(trimmed);
    // cursor-agent's composer is a short viewport scrolled to the cursor, so a tall
    // prompt shows only its end: the first line never reaches the grid.
    let signatures = [signature.clone(), tail_signature(trimmed)];
    let payload = paste_bytes(trimmed, bracketed);

    // 1) Wait for the screen to stop changing, so the input box exists before we
    // paste. Trusting the first output byte instead is what the Swift engine used to
    // do: that byte is the startup banner, seconds before the box is interactive.
    let settled = wait_for_stable_screen(&sessions, id, timing, precondition).await;
    debug!(session = id, settled, "seed: screen settle");
    if !sessions.is_running(id) {
        return SeedOutcome::stopped(wrote, "the session exited during startup");
    }
    // Checked once and only here: our own paste can flip the detector to busy, and
    // treating that as submitted is what used to skip the Enter.
    match (precondition, sessions.activity(id)) {
        // Busy is not evidence that this prompt was delivered; we wrote nothing.
        (Precondition::Booting, Some(SessionActivity::Busy)) => {
            return SeedOutcome::stopped(
                wrote,
                "the session was already busy before the initial prompt was typed",
            );
        }
        // A session that has been up and is now busy is mid-turn. Refusing hands
        // the text back to whoever queued it, which is the only answer that does
        // not either interleave it or lose it.
        (Precondition::LiveIdle, Some(SessionActivity::Busy)) => {
            return SeedOutcome::stopped(wrote, MID_TURN);
        }
        // A picker or approval prompt opened while settling: text would land in its
        // answer field rather than the composer.
        (Precondition::LiveIdle, Some(SessionActivity::WaitingInput)) => {
            return SeedOutcome::stopped(wrote, "the session is waiting on a terminal prompt");
        }
        _ => {}
    }

    // Never paste into the middle of what a person is typing. Only a live session can
    // hold a person's draft: a booting one's input so far is its pane's automatic
    // replies (focus, device and mouse reports), which refused every new session's
    // opening prompt as a "draft".
    let guards_draft = matches!(precondition, Precondition::LiveIdle);
    if guards_draft && human_drafting(&sessions, id) {
        return SeedOutcome::stopped(wrote, HUMAN_DRAFT);
    }
    let paste_at = now_ms();
    // What already looked like this prompt before anything was typed: an earlier
    // paste's chip or a same-prefix message in the transcript is not this landing.
    let baseline = Evidence::read(&sessions, id, &signatures, timing.input_rows);
    let seed_landed =
        || Evidence::read(&sessions, id, &signatures, timing.input_rows).exceeds(&baseline);
    let footer_chips = || occurrences(&bottom(&sessions, id, timing.input_rows), &[]);
    let chips_before = footer_chips();
    let working_before = says_working(&sessions, id);

    // 2) Paste exactly once, then confirm it landed. Nothing on screen proves a
    // written paste was lost, so it is never written again. A screen exactly as it
    // was is a child that echoes nothing; one that moved without showing the prompt
    // (an unrecognized render, a repaint, a resize) may already hold it, so it is only
    // watched for a late landing and otherwise reported as unverified.
    if !sessions.is_running(id) {
        return SeedOutcome::stopped(wrote, "the session exited before the prompt was typed");
    }
    let verified_land = if seed_landed() {
        true
    } else {
        let before = screen(&sessions, id);
        let started = std::time::Instant::now();
        debug!(session = id, "seed: paste");
        if let Err(e) = sessions.input(id, &payload) {
            return SeedOutcome::stopped(wrote, format!("the pty refused the paste: {e}"));
        }
        wrote = true;
        if wait_until(timing.land_ms, timing.poll_ms, seed_landed).await {
            true
        } else if screen(&sessions, id) == before {
            debug!(session = id, "seed: nothing echoes, submitting unverified");
            false
        } else {
            let rest = timing.land_deadline_ms.saturating_sub(timing.land_ms);
            if !wait_until(rest, timing.poll_ms, seed_landed).await {
                return SeedOutcome::stopped(
                    wrote,
                    format!(
                        "the prompt was pasted once and the screen changed, but the prompt \
                         was not recognized on it after {:.1}s; it may be in the input box \
                         unsubmitted",
                        started.elapsed().as_secs_f64()
                    ),
                );
            }
            true
        }
    };

    // 3) Submit, separately and only now, then confirm it went through. The settle
    // gap is what keeps the CR out of the paste it would otherwise be part of.
    sleep_ms(timing.submit_settle_ms).await;
    // Chips are counted, not just looked for: an earlier turn's `[Image #1]` in the
    // transcript must neither block this submission nor stand in for it.
    let chips_at_land = footer_chips();
    let repaint_is_not_a_turn = matches!(
        provider,
        Some(ProviderId::Claude | ProviderId::Codex | ProviderId::Cursor)
    );
    let box_holds = |shown: &str| occurrences(shown, &signatures) > 0;
    // Whether the box has been read holding the prompt, and for how many polls in a row
    // the prompt has been gone: one poll can catch a repaint half way.
    let mut gone = 0;
    let taken = |at_enter: &str, in_box: &mut bool, gone: &mut u32| {
        if sessions.activity(id) == Some(SessionActivity::Busy)
            || (!working_before && says_working(&sessions, id))
            || sessions.prompt_taken(id, trimmed, paste_at)
        {
            return true;
        }
        let shown = screen(&sessions, id);
        let left = match composer(&shown) {
            Some(text) if box_holds(&text) => {
                *in_box = true;
                false
            }
            // Submitted text stays on screen above the box, echoed or listed as queued
            // input, so once the box itself can be read only the box counts.
            Some(_) if *in_box => true,
            _ if verified_land => {
                // A tall prompt in cursor-agent's composer shows only its tail.
                let footer = bottom(&sessions, id, timing.input_rows);
                !signatures.iter().any(|sig| region_contains(&footer, sig))
                    && (chips_at_land <= chips_before || footer_chips() < chips_at_land)
            }
            // A real TUI redraws its status line, its composer or a startup paint
            // without taking a turn; only a bare child's repaint is its answer.
            _ => !repaint_is_not_a_turn && shown != at_enter,
        };
        *gone = if left { *gone + 1 } else { 0 };
        *gone >= GONE_POLLS
    };

    let mut at_enter = screen(&sessions, id);
    let mut in_box = composer(&at_enter).is_some_and(|text| box_holds(&text));
    let mut enters = 0;
    let mut since_enter = 0;
    let mut waited = 0;
    loop {
        if !sessions.is_running(id) {
            // Before the first Enter the prompt only ever existed in the box that died
            // with the CLI, so a queue may type it into the next one.
            return SeedOutcome::stopped(
                enters > 0 || !(guards_draft && bracketed),
                "the session exited before the prompt was submitted",
            );
        }
        let typing = guards_draft && sessions.human_draft(id).is_some_and(|at| at >= paste_at);
        // A person who started typing after our paste owns the box now: an Enter
        // would submit their half-typed text along with ours.
        if typing && enters == 0 {
            return SeedOutcome::stopped(
                wrote,
                "a person started typing during the delivery; Enter was not pressed on their draft",
            );
        }
        let shown = screen(&sessions, id);
        let boxed = composer(&shown).is_some_and(|text| box_holds(&text));
        // An unanswered Enter is not a lost one. A CLI that has painted nothing since is
        // stalled with it still unread, and claude reads a pile of them as one chunk of
        // text that submits nothing, so it gets a much longer gap. One that repainted
        // gets another only while the prompt is visibly still unsent.
        let due = if enters == 0 {
            true
        } else if shown == at_enter {
            since_enter >= timing.quiet_enter_ms
        } else {
            since_enter >= timing.submit_ms
                && (boxed || (!in_box && verified_land && composer(&shown).is_none()))
        };
        // An open dialog would take the Enter as its answer.
        let dialog = !boxed && sessions.activity(id) == Some(SessionActivity::WaitingInput);
        if due && !typing && !dialog && enters < timing.max_enter_attempts {
            enters += 1;
            since_enter = 0;
            debug!(session = id, attempt = enters, "seed: enter");
            at_enter = shown;
            if let Err(e) = sessions.input(id, b"\r") {
                return SeedOutcome::stopped(
                    enters > 1 || !(guards_draft && bracketed),
                    format!("the pty refused the Enter: {e}"),
                );
            }
        }
        if waited >= timing.confirm_ms {
            break;
        }
        sleep_ms(timing.poll_ms).await;
        waited += timing.poll_ms;
        since_enter += timing.poll_ms;
        if enters > 0 && taken(&at_enter, &mut in_box, &mut gone) {
            return SeedOutcome::Submitted { verified_land };
        }
    }
    let boxed = composer(&screen(&sessions, id)).is_some_and(|text| box_holds(&text));
    SeedOutcome::stopped(
        wrote,
        if boxed || verified_land {
            "the prompt stayed in the input box; it was never submitted"
        } else {
            "the prompt did not echo and its submission was not confirmed"
        },
    )
}

/// Polls in a row the prompt must be gone from the box before that counts as submitted.
const GONE_POLLS: u32 = 3;

/// Whether the CLI itself reports (OSC 7501) that its main turn is running. Only the
/// record with no id: claude keeps child records working for background tasks.
fn says_working(sessions: &Arc<dyn SessionsApi>, id: &str) -> bool {
    sessions
        .program_status(id)
        .iter()
        .any(|r| r.id.is_empty() && r.state == "working")
}

/// The text in the CLI's input box: what claude and codex draw between the last two
/// horizontal rules, opened by their prompt glyph. `None` when the screen shows no such
/// box, because a dialog replaced it or this CLI draws another kind.
fn composer(screen: &str) -> Option<String> {
    let lines: Vec<&str> = screen.lines().collect();
    let rule = |line: &&str| {
        let line = line.trim();
        // A session label can sit inside claude's top rule.
        line.starts_with('─') && line.matches('─').count() * 2 >= line.chars().count()
    };
    let bottom = lines.iter().rposition(rule)?;
    let top = lines[..bottom].iter().rposition(rule)?;
    let text = lines[top + 1..bottom].join("\n");
    text.trim_start().starts_with(['❯', '›']).then_some(text)
}

/// The bytes one paste is made of: bracketed for a CLI that reads the markers, plain
/// for one that does not. Never a trailing CR — the Enter is its own write, after the
/// landing is confirmed, which is the whole point of the engine.
pub fn paste_bytes(text: &str, bracketed: bool) -> Vec<u8> {
    let mut out = Vec::with_capacity(text.len() + 12);
    if bracketed {
        out.extend_from_slice(b"\x1b[200~");
    }
    out.extend_from_slice(text.as_bytes());
    if bracketed {
        out.extend_from_slice(b"\x1b[201~");
    }
    out
}

/// A distinctive, normalized token from the start of `prompt`, used to find it in —
/// or confirm it has left — the input box. Port of
/// `InitialPromptDelivery.signature`: the first non-empty line, because the box
/// reflows anything longer, and a short prefix so it stays inside one wrapped row.
pub fn signature(prompt: &str) -> String {
    signature_with_len(prompt, 24)
}

/// The other end of `prompt`: the closing words of its last line, for a composer that
/// shows only the bottom of a tall paste. A last line too short to be distinctive
/// gives way to the last one that is, and a prompt whose two ends read the same has
/// no separate tail. Cut at a word start, so a word-wrapping box cannot split it.
pub fn tail_signature(prompt: &str) -> String {
    const MAX: usize = 24;
    let lines: Vec<String> = prompt
        .split(['\n', '\r'])
        .map(normalize)
        .filter(|l| !l.is_empty())
        .collect();
    let Some(line) = lines
        .iter()
        .rev()
        .find(|l| l.chars().count() >= 8)
        .or(lines.last())
    else {
        return String::new();
    };
    let chars: Vec<char> = line.chars().collect();
    let mut tail: String = chars[chars.len().saturating_sub(MAX)..].iter().collect();
    if chars.len() > MAX {
        if let Some((_, rest)) = tail.split_once(' ') {
            if !rest.is_empty() {
                tail = rest.to_string();
            }
        }
    }
    if tail == signature(prompt) {
        String::new()
    } else {
        tail
    }
}

fn signature_with_len(prompt: &str, max_len: usize) -> String {
    let Some(line) = prompt.split(['\n', '\r']).find(|l| !l.trim().is_empty()) else {
        return String::new();
    };
    normalize(line).chars().take(max_len).collect()
}

/// True if `signature` appears in `region`. Both sides are whitespace-collapsed and
/// lowercased first, so box borders and padding do not defeat the match. An empty
/// signature never matches: there is nothing distinctive to look for.
pub fn region_contains(region: &str, signature: &str) -> bool {
    let sig = normalize(signature);
    if sig.is_empty() {
        return false;
    }
    normalize(region).contains(&sig)
}

/// Claude (`[Pasted text #1 +29 lines]`) and Codex (`[Pasted Content 1452 chars]`)
/// collapse large pastes into chips instead of echoing the prompt signature, and
/// cursor-agent a pasted image path into `[Image #1]`.
/// Both chips prove the paste landed; waiting for literal text would paste again
/// and then give up before ever sending Enter.
pub fn shows_collapsed_paste(region: &str) -> bool {
    let normalized = normalize(region);
    CHIPS.iter().any(|chip| normalized.contains(chip))
}

const CHIPS: [&str; 3] = ["pasted text", "[pasted content ", "[image #"];

/// Lowercase, collapse every run of whitespace to one space, trim the ends.
pub fn normalize(s: &str) -> String {
    s.to_lowercase()
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
}

/// How often the prompt shows on screen, as its signature or as a paste chip, across
/// the whole grid and in the input box. The grid is searched because a tall prompt's
/// first line scrolls above the box; the box separately because a new paste can push
/// an old copy off the top and leave the grid-wide count unchanged.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct Evidence {
    grid: usize,
    footer: usize,
    composer: usize,
}

impl Evidence {
    fn read(sessions: &Arc<dyn SessionsApi>, id: &str, signatures: &[String], rows: usize) -> Self {
        let shown = screen(sessions, id);
        Self {
            grid: occurrences(&shown, signatures),
            composer: composer(&shown).map_or(0, |text| occurrences(&text, signatures)),
            footer: occurrences(&bottom(sessions, id, rows), signatures),
        }
    }

    /// A landing is a copy that was not there before the paste. A live session's
    /// transcript keeps earlier pastes (cursor-agent shows them as chips) and earlier
    /// messages with the same prefix, and reading those as this one landing is how a
    /// delivery pressed Enter on an empty box and called it submitted.
    fn exceeds(&self, before: &Self) -> bool {
        self.grid > before.grid || self.footer > before.footer || self.composer > before.composer
    }
}

fn occurrences(region: &str, signatures: &[String]) -> usize {
    let region = normalize(region);
    signatures
        .iter()
        .map(|s| normalize(s))
        .filter(|s| !s.is_empty())
        .chain(CHIPS.iter().map(|c| c.to_string()))
        .map(|s| region.matches(&s).count())
        .sum()
}

fn screen(sessions: &Arc<dyn SessionsApi>, id: &str) -> String {
    sessions.snapshot(id).map(|s| s.text()).unwrap_or_default()
}

fn bottom(sessions: &Arc<dyn SessionsApi>, id: &str, rows: usize) -> String {
    sessions
        .snapshot(id)
        .map(|s| s.bottom_text(rows))
        .unwrap_or_default()
}

/// Poll until the rendered screen stops changing, or the budget elapses. The return
/// says whether it settled, so a caller can tell ready from still-streaming.
///
/// A blank screen counts as settled for a live session and does not for a booting one,
/// and that difference is the whole reason the precondition is a parameter here. On the
/// way up, blank means the CLI has not painted its banner yet, so waiting is right. On a
/// session that has been up for an hour, blank is an ordinary resting state — a CLI that
/// just cleared for the next turn — and treating it as "not ready yet" is how a queued
/// message came to sit unsent for the length of a boot window that had already happened.
async fn wait_for_stable_screen(
    sessions: &Arc<dyn SessionsApi>,
    id: &str,
    timing: SeedTiming,
    precondition: Precondition,
) -> bool {
    let (budget, needs_paint) = match precondition {
        Precondition::Booting => (timing.ready_max_ms, true),
        Precondition::LiveIdle => (timing.live_settle_ms, false),
    };
    let mut elapsed = 0;
    let mut prev = screen(sessions, id);
    while elapsed < budget {
        if matches!(precondition, Precondition::LiveIdle) && human_drafting(sessions, id) {
            return false;
        }
        sleep_ms(timing.ready_poll_ms).await;
        elapsed += timing.ready_poll_ms;
        // A session that died on the way up is not a slow one: waiting out the whole
        // window would delay the report of a failure that is already decided.
        if !sessions.is_running(id) {
            return false;
        }
        if matches!(precondition, Precondition::LiveIdle) && human_drafting(sessions, id) {
            return false;
        }
        let cur = screen(sessions, id);
        if (!needs_paint || !cur.trim().is_empty()) && cur == prev {
            return true;
        }
        prev = cur;
    }
    false
}

async fn wait_until(max_ms: u64, poll_ms: u64, cond: impl Fn() -> bool) -> bool {
    if cond() {
        return true;
    }
    let mut elapsed = 0;
    while elapsed < max_ms {
        sleep_ms(poll_ms).await;
        elapsed += poll_ms;
        if cond() {
            return true;
        }
    }
    false
}

async fn sleep_ms(ms: u64) {
    if ms > 0 {
        tokio::time::sleep(Duration::from_millis(ms)).await;
    }
}

/// Log a finished delivery. A failure is never silent: it says which session, and
/// why, on the way to the client that asked for the create.
pub fn log_outcome(id: &str, outcome: &SeedOutcome) {
    match outcome {
        SeedOutcome::Submitted { verified_land } => {
            debug!(session = id, verified_land, "seed: submitted")
        }
        SeedOutcome::Refused { reason } => {
            warn!(session = id, reason = %reason, "seed: nothing typed")
        }
        SeedOutcome::Failed { reason } => {
            warn!(session = id, reason = %reason, "seed: submission unconfirmed")
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::testing::FakeChild;
    use juancoded_core::model::ProviderId;
    use juancoded_state::registry::CreateRequest;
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

    #[test]
    fn a_signature_is_the_first_non_empty_line_normalized() {
        assert_eq!(signature("  \n\n Fix The Bug \n more"), "fix the bug");
        assert_eq!(signature_with_len("abcdefghij", 4), "abcd");
        assert_eq!(signature("   \n  "), "");
        // An empty signature matches nothing, so a caller never reads it as landed.
        assert!(!region_contains("anything at all", ""));
    }

    #[test]
    fn a_landing_survives_the_box_reflowing_and_padding() {
        assert!(region_contains("│  fix   the\n bug  │", "fix the bug"));
        assert!(shows_collapsed_paste("> [Pasted text #1 +29 lines]"));
        assert!(!shows_collapsed_paste("> nothing pasted here"));
    }

    #[test]
    fn a_paste_carries_no_enter_of_its_own() {
        let bytes = paste_bytes("one\ntwo", true);
        assert_eq!(bytes, b"\x1b[200~one\ntwo\x1b[201~".to_vec());
        // The embedded newline stays inside the paste and no CR is appended, so a
        // multi-line prompt cannot submit itself line by line.
        assert!(!bytes.contains(&b'\r'));
        assert_eq!(paste_bytes("plain", false), b"plain".to_vec());
    }

    #[tokio::test]
    async fn a_new_sessions_prompt_is_not_held_back_by_its_panes_replies() {
        // The pane's boot-time replies (focus, device, mouse reports) arrive as client
        // input and can read as a draft; the opening prompt is still delivered.
        let child = FakeChild::new(true);
        child
            .draft_ms
            .store(juancoded_core::model::now_ms(), Ordering::Relaxed);
        child.human_types_after_paste.store(true, Ordering::Relaxed);
        let outcome = deliver_seed(child.api(), "fake", "fix the failing test", fast()).await;
        assert_eq!(
            outcome,
            SeedOutcome::Submitted {
                verified_land: true
            }
        );
    }

    #[tokio::test]
    async fn a_prompt_with_no_trailing_newline_is_pasted_then_submitted_once() {
        let child = FakeChild::new(true);
        let outcome = deliver_seed(child.api(), "fake", "fix the failing test", fast()).await;
        assert_eq!(
            outcome,
            SeedOutcome::Submitted {
                verified_land: true
            }
        );

        // The shape of the delivery is the guarantee: one paste, one Enter, in that
        // order, and the Enter is not part of the paste.
        let writes = child.written();
        assert_eq!(writes.len(), 2, "{:?}", child.stream());
        assert_eq!(writes[0], paste_bytes("fix the failing test", true));
        assert_eq!(writes[1], b"\r".to_vec());
        assert_eq!(child.stream().matches("fix the failing test").count(), 1);
    }

    #[tokio::test]
    async fn a_multi_line_prompt_goes_in_as_one_paste_with_the_enter_last() {
        let child = FakeChild::new(true);
        let prompt = "first line\nsecond line\nthird line";
        let outcome = deliver_seed(child.api(), "fake", prompt, fast()).await;
        assert!(outcome.is_submitted(), "{outcome:?}");

        let writes = child.written();
        assert_eq!(writes.len(), 2, "{:?}", child.stream());
        // One paste holding all three lines: nothing submitted line by line, because
        // the only CR in the stream is the last byte of the last write.
        assert_eq!(writes[0], paste_bytes(prompt, true));
        assert_eq!(writes[1], b"\r".to_vec());
        assert_eq!(child.stream().matches('\r').count(), 1);
    }

    #[tokio::test]
    async fn a_codex_collapsed_prompt_is_pasted_and_submitted_exactly_once() {
        let mut child = FakeChild::new(true);
        Arc::get_mut(&mut child).unwrap().provider = ProviderId::Codex;
        child.collapses_paste.store(true, Ordering::Relaxed);
        let prompt = "Implement the migration ticket\nPreserve existing user changes";
        let outcome = deliver_seed(child.api(), "fake", prompt, fast()).await;
        assert_eq!(
            outcome,
            SeedOutcome::Submitted {
                verified_land: true
            }
        );
        assert_eq!(
            child.written(),
            vec![paste_bytes(prompt, true), b"\r".to_vec()]
        );
    }

    #[tokio::test]
    async fn a_codex_chip_that_stays_in_the_box_is_not_a_successful_submission() {
        let mut child = FakeChild::new(true);
        Arc::get_mut(&mut child).unwrap().provider = ProviderId::Codex;
        child.collapses_paste.store(true, Ordering::Relaxed);
        child.swallows_enter.store(true, Ordering::Relaxed);
        let outcome = deliver_seed(child.api(), "fake", "Implement this ticket", fast()).await;
        assert!(matches!(outcome, SeedOutcome::Failed { .. }), "{outcome:?}");
        assert_eq!(
            child.written()[0],
            paste_bytes("Implement this ticket", true)
        );
        assert!(child.written()[1..].iter().all(|write| write == b"\r"));
    }

    #[tokio::test]
    async fn a_child_that_echoes_nothing_is_still_submitted_exactly_once() {
        // The dispatch case that used to stall: nothing paints the paste back, so a
        // land check alone would wait out its deadline and never send the Enter.
        let mut child = FakeChild::new(false);
        Arc::get_mut(&mut child).unwrap().provider = ProviderId::Opencode;
        let outcome = deliver_seed(child.api(), "fake", "run the suite", fast()).await;
        assert_eq!(
            outcome,
            SeedOutcome::Submitted {
                verified_land: false
            }
        );
        let writes = child.written();
        assert_eq!(writes.len(), 2, "{:?}", child.stream());
        // Still one paste: a silent screen is not evidence the paste was lost, so it
        // is never re-sent.
        assert_eq!(writes[0], paste_bytes("run the suite", true));
        assert_eq!(writes[1], b"\r".to_vec());
    }

    #[tokio::test]
    async fn a_codex_startup_repaint_cannot_confirm_an_unseen_prompt() {
        const EMPTY_INPUT: &[u8] =
            b"\x1b[2J\x1b[HOpenAI Codex\r\n\x1b[23;1H> Ask Codex to do anything";
        let mut child = FakeChild::new(false);
        let script = Arc::get_mut(&mut child).unwrap();
        script.provider = ProviderId::Codex;
        script.enter_repaint = Some(EMPTY_INPUT);
        child.paint(EMPTY_INPUT);
        assert!(screen(&child.api(), "fake").contains("Ask Codex"));
        child.paint(b"\x1b[2J\x1b[HOpenAI Codex startup logo");
        assert!(!screen(&child.api(), "fake").contains("Ask Codex"));

        let prompt = "fixed synthetic marker";
        let outcome = deliver_seed(child.api(), "fake", prompt, fast()).await;
        assert!(matches!(outcome, SeedOutcome::Failed { .. }), "{outcome:?}");
        assert_eq!(child.activity("fake"), Some(SessionActivity::Idle));
        assert!(screen(&child.api(), "fake").contains("Ask Codex"));
        assert!(!screen(&child.api(), "fake").contains(prompt));
        assert_eq!(
            child.written(),
            vec![paste_bytes(prompt, true), b"\r".to_vec()],
            "a repaint triggers neither a re-paste nor an Enter on an empty box"
        );
    }

    /// cursor-agent keeps a submitted long paste in its transcript as
    /// `[Pasted text #1 +3 lines]`, and every notification starts with the same
    /// `[Session notification <id>` prefix. Neither is this delivery's paste, so
    /// neither may stand in for it: the old check saw them before pasting, pressed
    /// Enter on an empty composer and reported a submission that never happened.
    #[tokio::test]
    async fn an_earlier_paste_still_in_the_transcript_is_not_this_one_landing() {
        let mut child = FakeChild::new(true);
        Arc::get_mut(&mut child).unwrap().provider = ProviderId::Cursor;
        child.collapses_paste.store(true, Ordering::Relaxed);
        child.paint(
            b"\x1b[2J\x1b[H  [Pasted text #1 +3 lines]\r\n  [Session notification 4f1d325c]\r\n  ok\r\n",
        );
        let prompt = "[Session notification 4f1d9999]\n{\"state\":\"idle\"}";
        let outcome =
            deliver_text(child.api(), "fake", prompt, fast(), Precondition::LiveIdle).await;
        assert_eq!(
            outcome,
            SeedOutcome::Submitted {
                verified_land: true
            }
        );
        assert_eq!(
            child.written(),
            vec![paste_bytes(prompt, true), b"\r".to_vec()],
            "the prompt must actually be pasted before the Enter"
        );
    }

    /// cursor-agent with its six-row composer, scrolled to the end of the paste.
    fn scrolled_cursor() -> Arc<FakeChild> {
        let mut child = FakeChild::new(true);
        let script = Arc::get_mut(&mut child).unwrap();
        script.provider = ProviderId::Cursor;
        script.composer_rows = Some(6);
        child
    }

    const ORCHESTRATOR: &str = "Use orchestrator mode\n\n/Users/juan/Desktop/Screenshot 2026-12-17 at 09.25.28.png\n/Users/juan/Desktop/Screenshot 2026-12-17 at 09.25.40.png\n\nThe sidebar crashes when a session is archived.\nIt happens on every archive from the context menu.\nThe stack trace points at the row diffing.\nPlease fix it and add a regression test.";

    #[test]
    fn a_tail_signature_is_the_closing_words_of_the_last_distinctive_line() {
        assert_eq!(tail_signature(ORCHESTRATOR), "add a regression test.");
        assert_eq!(
            tail_signature("fix the parser\nthe json one\nok"),
            "the json one"
        );
        // One short line has one end: no separate tail to look for.
        assert_eq!(tail_signature("fix the bug"), "");
        assert_eq!(tail_signature("   "), "");
    }

    #[tokio::test]
    async fn a_tall_prompt_whose_first_line_scrolled_off_lands_and_submits_once() {
        assert_eq!(ORCHESTRATOR.lines().count(), 9);
        let child = scrolled_cursor();
        let outcome = deliver_seed(child.api(), "fake", ORCHESTRATOR, fast()).await;
        assert_eq!(
            outcome,
            SeedOutcome::Submitted {
                verified_land: true
            }
        );
        assert_eq!(
            child.written(),
            vec![paste_bytes(ORCHESTRATOR, true), b"\r".to_vec()]
        );
    }

    #[tokio::test]
    async fn a_long_wrapped_paragraph_showing_only_its_last_rows_lands_and_submits_once() {
        let prompt = (1..=60)
            .map(|n| format!("step{n}"))
            .collect::<Vec<_>>()
            .join(" and ")
            + " then write down the fix plan";
        assert!(!prompt.contains('\n'));
        // Only the trailing rows painted: the opening words are nowhere on the grid.
        let probe = scrolled_cursor();
        probe.input("fake", &paste_bytes(&prompt, true)).unwrap();
        assert!(!region_contains(
            &screen(&probe.api(), "fake"),
            &signature(&prompt)
        ));

        let child = scrolled_cursor();
        let outcome = deliver_seed(child.api(), "fake", &prompt, fast()).await;
        assert_eq!(
            outcome,
            SeedOutcome::Submitted {
                verified_land: true
            }
        );
        assert_eq!(
            child.written(),
            vec![paste_bytes(&prompt, true), b"\r".to_vec()]
        );
    }

    #[tokio::test]
    async fn an_image_path_collapsed_to_a_chip_lands_and_an_earlier_chip_does_not() {
        let mut child = FakeChild::new(true);
        let script = Arc::get_mut(&mut child).unwrap();
        script.provider = ProviderId::Cursor;
        script.paste_chip = b"\xe2\x86\x92 [Image #1]";
        child.collapses_paste.store(true, Ordering::Relaxed);
        // An image from an earlier turn, still in the transcript.
        child.paint(b"\x1b[2J\x1b[H  [Image #1] what is in this screenshot?\r\n  a login form\r\n");
        let prompt = "/Users/juan/Desktop/Screenshot-2026-12-17.png";
        let outcome =
            deliver_text(child.api(), "fake", prompt, fast(), Precondition::LiveIdle).await;
        assert_eq!(
            outcome,
            SeedOutcome::Submitted {
                verified_land: true
            }
        );
        assert_eq!(
            child.written(),
            vec![paste_bytes(prompt, true), b"\r".to_vec()],
            "the earlier chip must not stand in for this paste"
        );
    }

    #[tokio::test]
    async fn a_swallowed_enter_under_a_scrolled_composer_fails_without_repasting() {
        let child = scrolled_cursor();
        child.swallows_enter.store(true, Ordering::Relaxed);
        let outcome = deliver_seed(child.api(), "fake", ORCHESTRATOR, fast()).await;
        assert!(matches!(outcome, SeedOutcome::Failed { .. }), "{outcome:?}");
        let grid = screen(&child.api(), "fake");
        assert!(!region_contains(&grid, &signature(ORCHESTRATOR)), "{grid}");
        assert!(
            region_contains(&grid, &tail_signature(ORCHESTRATOR)),
            "{grid}"
        );
        let mut expected = vec![paste_bytes(ORCHESTRATOR, true)];
        expected.extend((0..fast().max_enter_attempts).map(|_| b"\r".to_vec()));
        assert_eq!(child.written(), expected);
    }

    #[tokio::test]
    async fn a_cursor_composer_repaint_cannot_confirm_an_unseen_prompt() {
        let mut child = FakeChild::new(false);
        let script = Arc::get_mut(&mut child).unwrap();
        script.provider = ProviderId::Cursor;
        script.enter_repaint = Some(b"\x1b[23;1H  \xe2\x86\x92 Add a follow-up");
        let prompt = "fixed synthetic marker";
        let outcome =
            deliver_text(child.api(), "fake", prompt, fast(), Precondition::LiveIdle).await;
        assert!(matches!(outcome, SeedOutcome::Failed { .. }), "{outcome:?}");
        assert_eq!(child.written()[0], paste_bytes(prompt, true));
        assert!(child.written()[1..].iter().all(|w| w == b"\r"));
    }

    #[tokio::test]
    async fn a_silent_codex_turn_still_submits_one_paste_and_one_enter() {
        let mut child = FakeChild::new(false);
        Arc::get_mut(&mut child).unwrap().provider = ProviderId::Codex;
        child.busy_on_enter.store(true, Ordering::Relaxed);
        let prompt = "fixed synthetic marker";
        let outcome = deliver_seed(child.api(), "fake", prompt, fast()).await;
        assert_eq!(
            outcome,
            SeedOutcome::Submitted {
                verified_land: false
            }
        );
        assert_eq!(
            child.written(),
            vec![paste_bytes(prompt, true), b"\r".to_vec()]
        );
    }

    #[test]
    fn codex_startup_paint_is_not_classified_as_a_turn() {
        use juancoded_core::activity::{ActivityDetector, ScreenText};
        use juancoded_transcripts::TranscriptEvent;
        let mut detector = ActivityDetector::for_provider(ProviderId::Codex);
        for paint in [
            "OpenAI Codex\n> Ask Codex to do anything",
            "OpenAI Codex startup logo",
            "> Ask Codex to do anything",
        ] {
            detector.on_output(paint.as_bytes(), || ScreenText::new(paint, paint));
            assert_eq!(detector.state(), SessionActivity::Idle);
        }
        let reply = TranscriptEvent::Assistant {
            step: None,
            text: "fixed synthetic marker".into(),
        };
        detector.on_transcript([&reply]);
        assert_eq!(detector.state(), SessionActivity::Busy);
    }

    #[tokio::test]
    async fn a_silent_child_that_ignores_enter_fails_without_repasting() {
        let child = FakeChild::new(false);
        child.swallows_enter.store(true, Ordering::Relaxed);
        let prompt = "run the suite";
        let outcome = deliver_seed(child.api(), "fake", prompt, fast()).await;
        assert!(matches!(outcome, SeedOutcome::Failed { .. }), "{outcome:?}");
        assert_eq!(outcome.delivery().state, PromptDeliveryState::Failed);
        let mut expected = vec![paste_bytes(prompt, true)];
        expected.extend((0..fast().max_enter_attempts).map(|_| b"\r".to_vec()));
        assert_eq!(
            child.written(),
            expected,
            "uncertain input must not be pasted again"
        );
    }

    /// A child that takes the paste and paints something the engine does not read as
    /// it: cursor-agent's composer in a shape no signature matches, or a status repaint.
    fn unrecognized_render() -> Arc<FakeChild> {
        let mut child = FakeChild::new(true);
        Arc::get_mut(&mut child).unwrap().paste_chip = b"~ composing ~";
        child.collapses_paste.store(true, Ordering::Relaxed);
        child
    }

    #[tokio::test]
    async fn a_paste_that_moves_the_screen_unrecognized_is_written_once_and_fails() {
        let child = unrecognized_render();
        let prompt = "fixed synthetic marker";
        let outcome = deliver_seed(child.api(), "fake", prompt, fast()).await;
        assert_eq!(
            child.written(),
            vec![paste_bytes(prompt, true)],
            "neither a re-paste nor an Enter on an unverified box"
        );
        let SeedOutcome::Failed { reason } = outcome else {
            panic!("{outcome:?}")
        };
        assert!(reason.contains("pasted once"), "{reason}");
        // The real elapsed time, not the default deadline nor a fixed figure.
        let secs: f64 = reason
            .split(" after ")
            .nth(1)
            .and_then(|r| r.split('s').next())
            .and_then(|n| n.parse().ok())
            .unwrap_or_else(|| panic!("{reason}"));
        assert!((0.9..5.0).contains(&secs), "{reason}");
    }

    #[tokio::test]
    async fn a_late_landing_after_an_unrelated_repaint_still_submits_one_paste() {
        let child = unrecognized_render();
        let prompt = "fixed synthetic marker";
        let late = child.clone();
        // After the first land round (300ms) and before the deadline (900ms).
        let painter = tokio::spawn(async move {
            sleep_ms(500).await;
            late.paint(b"\x1b[23;1Hfixed synthetic marker");
        });
        let outcome = deliver_seed(child.api(), "fake", prompt, fast()).await;
        painter.await.unwrap();
        assert_eq!(
            outcome,
            SeedOutcome::Submitted {
                verified_land: true
            }
        );
        assert_eq!(
            child.written(),
            vec![paste_bytes(prompt, true), b"\r".to_vec()]
        );
    }

    #[tokio::test]
    async fn a_session_that_died_before_the_paste_is_refused_rather_than_failed() {
        let child = FakeChild::new(true);
        child.running.store(false, Ordering::Relaxed);
        let outcome = deliver_seed(child.api(), "fake", "never arrives", fast()).await;
        // Refused and not Failed, and the write log is why the distinction is provable
        // rather than a judgement: nothing was typed, so a caller holding a claim may
        // put the message back where it came from.
        match &outcome {
            SeedOutcome::Refused { reason } => assert!(reason.contains("exited"), "{reason}"),
            other => panic!("a dead session must not report a delivery: {other:?}"),
        }
        assert!(
            child.written().is_empty(),
            "nothing is written to a dead pty"
        );
    }

    #[tokio::test]
    async fn a_busy_session_refuses_the_seed_and_the_queued_message_without_writing() {
        let child = FakeChild::new(true);
        child.busy.store(true, Ordering::Relaxed);

        let seeded = deliver_text(
            child.api(),
            "fake",
            "run the suite",
            fast(),
            Precondition::Booting,
        )
        .await;
        assert!(matches!(seeded, SeedOutcome::Refused { .. }), "{seeded:?}");
        assert_eq!(seeded.delivery().state, PromptDeliveryState::Refused);
        assert_eq!(seeded.delivery().verified, None);
        assert!(seeded.reason().unwrap().contains("busy"));
        assert!(
            !seeded.is_mid_turn(),
            "a seed refusal must not become a queued retry"
        );
        assert!(child.written().is_empty());

        let queued = deliver_text(
            child.api(),
            "fake",
            "run the suite",
            fast(),
            Precondition::LiveIdle,
        )
        .await;
        assert!(queued.is_mid_turn(), "{queued:?}");
        assert!(
            child.written().is_empty(),
            "neither call may write to a busy session"
        );
    }

    /// A blank screen means opposite things in the two cases, and reading it the boot
    /// way on a live session is what left a queued message unsent for the length of a
    /// boot window that had already happened.
    #[tokio::test]
    async fn a_blank_screen_is_settled_for_a_live_session_and_not_for_a_booting_one() {
        let child = FakeChild::blank(true);
        let sessions = child.api();
        assert!(
            wait_for_stable_screen(&sessions, "fake", fast(), Precondition::LiveIdle).await,
            "an idle CLI that cleared its screen is resting, not still starting"
        );
        assert!(
            !wait_for_stable_screen(&sessions, "fake", fast(), Precondition::Booting).await,
            "a CLI that has painted nothing has not brought its input box up yet"
        );
    }

    /// Once a paste is out, a failure is no longer "nothing happened". The bytes are in
    /// the box, so a caller holding a claim must retire the occurrence rather than put
    /// it back: re-queueing it is how this area has shipped a duplicate paste.
    #[tokio::test]
    async fn a_paste_that_is_never_submitted_fails_rather_than_refusing() {
        let child = FakeChild::new(true);
        child.swallows_enter.store(true, Ordering::Relaxed);
        let outcome = deliver_text(
            child.api(),
            "fake",
            "ship it",
            fast(),
            Precondition::LiveIdle,
        )
        .await;
        match &outcome {
            SeedOutcome::Failed { reason } => {
                assert!(reason.contains("never submitted"), "{reason}")
            }
            other => panic!("a paste that went out cannot be refused: {other:?}"),
        }
        let writes = child.written();
        // One paste, then the Enter attempts. The paste is never repeated: the screen
        // moved when it landed, so there is no evidence it was lost.
        assert_eq!(writes[0], paste_bytes("ship it", true));
        assert!(
            writes[1..].iter().all(|w| w == b"\r"),
            "{:?}",
            child.stream()
        );
        assert_eq!(
            writes.len(),
            1 + fast().max_enter_attempts,
            "{:?}",
            child.stream()
        );
    }

    #[test]
    fn the_input_box_is_what_sits_between_the_last_two_rules() {
        let rule = "─".repeat(40);
        // Claude 2.1.358 with a message queued mid-turn, and codex 0.180.0 mid-turn.
        let claude = format!("❯ do it\n  ⎿  Queued · ctrl+x ctrl+s to send now\n\n── notes ──{rule}\n❯\u{a0}Press up to edit queued messages\n{rule}\n  esc to interrupt");
        assert_eq!(
            composer(&claude).as_deref(),
            Some("❯\u{a0}Press up to edit queued messages")
        );
        let codex = format!("{rule}\n› old\n{rule}\n› do it\n◦ Working (0s • esc to interrupt)\n{rule}\n› first\n  second\n{rule}\n  GPT");
        assert_eq!(composer(&codex).as_deref(), Some("› first\n  second"));
        // A dialog in the box's place, and a screen with no box at all.
        assert_eq!(composer(&format!("{rule}\n Trust?\n{rule}")), None);
        assert_eq!(composer("❯ do it\n  done"), None);
    }

    #[tokio::test]
    async fn whitespace_is_not_a_prompt_and_writes_nothing() {
        let child = FakeChild::new(true);
        let outcome = deliver_seed(child.api(), "fake", "   \n  ", fast()).await;
        assert_eq!(
            outcome,
            SeedOutcome::Submitted {
                verified_land: true
            }
        );
        assert!(child.written().is_empty());
    }

    #[tokio::test]
    async fn a_session_already_working_is_left_alone() {
        let child = FakeChild::new(true);
        child.busy.store(true, Ordering::Relaxed);
        let outcome = deliver_seed(child.api(), "fake", "would be a second turn", fast()).await;
        assert!(
            matches!(outcome, SeedOutcome::Refused { .. }),
            "{outcome:?}"
        );
        assert!(
            child.written().is_empty(),
            "a busy session is not pasted into"
        );
    }

    /// The same delivery against a real pty and a real state tree. `/bin/cat` stands
    /// in for the CLI: the line discipline echoes the paste, so the land check has
    /// something to see, and the CR makes `cat` answer.
    #[tokio::test]
    async fn a_real_pty_receives_the_prompt_and_the_enter() {
        let sessions = crate::testing::sessions();
        let id = sessions
            .create(CreateRequest {
                provider: ProviderId::Claude,
                cwd: std::env::temp_dir().to_string_lossy().into(),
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
            })
            .expect("the test tree spawns")
            .id;
        let timing = SeedTiming {
            ready_max_ms: 1_500,
            ready_poll_ms: 50,
            land_ms: 1_000,
            land_deadline_ms: 3_000,
            submit_settle_ms: 50,
            submit_ms: 2_000,
            confirm_ms: 6_000,
            poll_ms: 50,
            ..SeedTiming::default()
        };
        let outcome = deliver_seed(sessions.clone(), &id, "a seeded prompt", timing).await;
        assert!(outcome.is_submitted(), "{outcome:?}");
        // `cat` only writes a line back once it has been submitted, so its copy under
        // the echoed one is the Enter's receipt. It arrives after the delivery reports
        // done, hence the wait rather than a bare read.
        let echoed_back = wait_until(3_000, 50, || {
            screen(&sessions, &id).matches("a seeded prompt").count() >= 2
        })
        .await;
        assert!(
            echoed_back,
            "the Enter never reached cat: {:?}",
            screen(&sessions, &id)
        );
        let _ = sessions.kill(&id);
    }
}
