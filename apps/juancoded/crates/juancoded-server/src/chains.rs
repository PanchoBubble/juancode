//! Chains: the daemon's one book of named groups, and who it tells when one moves.
//!
//! One engine per daemon, never per connection, for the reason the paused set and the
//! tracked-PR list are one each: a chain the phone tags a session into is the chain the
//! desktop's badge draws, so every connection reads and writes this object.
//!
//! ## The change stream
//!
//! A subscriber gets the whole book once (`chains`) and then one frame per chain that
//! moved: `chain` carrying that chain whole, members and all, or `chainRemoved` when it
//! was deleted. A change is never a patch on a member list. Moving an item from `a` to
//! `b` is therefore two `chain` frames, each the complete chain, and applying a frame a
//! client has already seen is harmless — which is what lets the snapshot and the stream
//! overlap without a sequence number: whatever order they arrive in, the last frame for
//! a slug is the truth about it.
//!
//! ## Where the rules live
//!
//! The schema keeps one-chain-per-item (`UNIQUE(kind, ref)`) and the untag-on-delete
//! cascade. This module keeps the rest: a valid slug, a session member that exists, and
//! the order a mutation and its broadcast happen in — the store is written before
//! anybody is told, so a client is never shown a chain the next restart would not have.
//!
//! ## Auto-close
//!
//! A chain closes itself when its last unfinished member finishes: a session exits
//! (not one the reaper put to sleep, which is waiting to be woken) or is archived or
//! deleted, a tracked PR leaves the watch list (which is what a merge or a close does
//! to it), or a client reports a beads or Linear ticket done. The daemon can see the
//! first two for itself. It cannot see tickets — a beads id names no repo, and Linear
//! needs credentials the daemon does not hold — so their state is the client's report
//! on `setChainMember.done`, stored with the member, and a ticket nobody reported reads
//! as live.
//!
//! It is edge-triggered on purpose. Only a member FINISHING asks the question, never a
//! join, an untag, a reopen or a restart, so a chain that was just created (empty), a
//! chain somebody tags already-finished work into, and a chain somebody reopened by
//! hand all stay open until something in them actually finishes. Nothing reopens a
//! chain closed that way on its own: a ticket reopened or a session revived is a
//! person's cue to reopen the chain, not the daemon's.
//!
//! ## Idle close (juancode-o3vs)
//!
//! Separately, an active chain closes once nothing in it has happened for
//! [`IDLE_CLOSE_MS`] — no member session turned busy or asked for input, nobody joined
//! or reopened it — and no member session is busy or waiting for input right now. That
//! closure is marked idle, and a member session turning busy again reopens it: the
//! close only tidied the list, so the chain's own activity undoes it.

use std::collections::BTreeSet;
use std::sync::{Arc, Mutex};

use tokio::sync::broadcast;
use tokio::sync::broadcast::error::RecvError;
use tracing::{debug, info, warn};

use juancoded_core::chain::{
    validate_slug, Chain, ChainMember, ChainMemberKind, ChainState, Handoff, HandoffDelivery,
    HandoffOwner, HandoffState, MemberStatus, IDLE_CLOSE_MS,
};
use juancoded_core::model::{now_ms, SessionActivity, SessionMeta, SessionStatus};
use juancoded_persistence::chain_store::ChainStore;
use juancoded_state::registry::SessionEvent;
use juancoded_state::SessionsApi;

use crate::tracked_prs::{TrackedPrChange, TrackedPrs};

/// How far a slow subscriber may fall behind before it loses changes. A loss is
/// recoverable — the next `subscribeChains` on a reconnect is the whole book — but a
/// connection that lagged is not resynced on its own, so this is generous.
const CHANGE_BUFFER: usize = 256;

/// How often the idle rule is checked.
const IDLE_SWEEP_EVERY: std::time::Duration = std::time::Duration::from_secs(10 * 60);
/// Activity closer than this to the last recorded one is not written again.
const TOUCH_EVERY_MS: i64 = 60_000;

/// One chain moved.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ChainChange {
    /// The chain as it now is, whole. Created, closed, reopened, or a member joined or left.
    Upsert(Chain),
    /// The chain is gone and its members are untagged.
    Removed(String),
    Handoff(Handoff),
}

/// Why a mutation was refused. The string is the code that goes on the wire.
pub type ChainRefusal = &'static str;

pub struct Chains {
    sessions: Arc<dyn SessionsApi>,
    store: Arc<dyn ChainStore>,
    changes: broadcast::Sender<ChainChange>,
    /// The book as the store last returned it. Held across a mutation AND its re-read,
    /// so two mutations cannot interleave and publish in an order the store did not
    /// apply them in.
    book: Mutex<Vec<Chain>>,
    /// The keys of the PRs under watch, as the watch list last published them. `None`
    /// until a watch list is attached — and for good on a daemon without one — and a
    /// tracked-PR member then reads as live, because "not watched" would be a guess.
    watched_prs: Mutex<Option<BTreeSet<String>>>,
}

impl Chains {
    pub fn new(sessions: Arc<dyn SessionsApi>, store: Arc<dyn ChainStore>) -> Arc<Self> {
        let book = store.chains().unwrap_or_else(|e| {
            // Not a reason to refuse to serve: the frames still answer, from an empty
            // book, and every write still goes to the file.
            warn!("could not load the chains: {e:#}");
            Vec::new()
        });
        Arc::new(Self {
            sessions,
            store,
            changes: broadcast::channel(CHANGE_BUFFER).0,
            book: Mutex::new(book),
            watched_prs: Mutex::new(None),
        })
    }

    pub fn subscribe(&self) -> broadcast::Receiver<ChainChange> {
        self.changes.subscribe()
    }

    /// Every chain, oldest first, members in the order they joined.
    pub fn list(&self) -> Vec<Chain> {
        self.lock().clone()
    }

    /// The chain an item is in, if any.
    pub fn chain_of(&self, kind: ChainMemberKind, ref_id: &str) -> Option<String> {
        self.lock()
            .iter()
            .find(|c| {
                c.members
                    .iter()
                    .any(|m| m.kind == kind && m.ref_id == ref_id)
            })
            .map(|c| c.slug.clone())
    }

    /// Re-read the book after a note's membership was written beside the note, and
    /// publish the chain it left and the one it joined.
    pub fn refresh_membership(&self, previous: Option<&str>, current: Option<&str>) {
        let affected: BTreeSet<String> = [previous, current]
            .into_iter()
            .flatten()
            .map(str::to_string)
            .collect();
        let mut book = self.lock();
        match self.store.chains() {
            Ok(fresh) => {
                *book = fresh;
                for chain in book.iter().filter(|chain| affected.contains(&chain.slug)) {
                    let _ = self.changes.send(ChainChange::Upsert(chain.clone()));
                }
            }
            Err(error) => warn!("could not refresh note chain membership: {error:#}"),
        }
    }

    pub fn handoffs(&self) -> Result<Vec<Handoff>, ChainRefusal> {
        self.store.handoffs().map_err(store_failed)
    }

    pub fn create_handoff(&self, mut handoff: Handoff) -> Result<(), ChainRefusal> {
        self.validate_handoff(&handoff)?;
        handoff.created_at = now_ms();
        handoff.updated_at = handoff.created_at;
        handoff.state = HandoffState::Pending;
        handoff.closure_reason = None;
        handoff.predecessor_id = None;
        handoff.successor_id = None;
        handoff.delivery = HandoffDelivery::NotSent;
        let _book = self.lock();
        match self.store.create_handoff(&handoff) {
            Ok(true) => {
                let _ = self.changes.send(ChainChange::Handoff(handoff));
                Ok(())
            }
            Ok(false) => match self
                .store
                .handoffs()
                .map_err(store_failed)?
                .into_iter()
                .find(|h| h.id == handoff.id)
            {
                Some(existing) if same_handoff_request(&existing, &handoff) => Ok(()),
                _ => Err("handoff-id-conflict"),
            },
            Err(e) => Err(store_failed(e)),
        }
    }

    pub fn advance_handoff(
        &self,
        predecessor: &str,
        mut successor: Handoff,
    ) -> Result<(), ChainRefusal> {
        successor.predecessor_id = Some(predecessor.to_string());
        successor.created_at = now_ms();
        successor.updated_at = successor.created_at;
        successor.state = HandoffState::Pending;
        successor.closure_reason = None;
        successor.successor_id = None;
        successor.delivery = HandoffDelivery::NotSent;
        self.validate_handoff(&successor)?;
        if successor.predecessor_id.as_deref() != Some(predecessor) {
            return Err("handoff-predecessor-invalid");
        }
        let _book = self.lock();
        match self
            .store
            .advance_handoff(predecessor, &successor, now_ms())
        {
            Ok(false) => Ok(()),
            Ok(true) => {
                if let Some(previous) = self
                    .store
                    .handoffs()
                    .map_err(store_failed)?
                    .into_iter()
                    .find(|h| h.id == predecessor)
                {
                    let _ = self.changes.send(ChainChange::Handoff(previous));
                }
                if let Some(next) = self
                    .store
                    .handoffs()
                    .map_err(store_failed)?
                    .into_iter()
                    .find(|h| h.id == successor.id)
                {
                    let _ = self.changes.send(ChainChange::Handoff(next));
                }
                Ok(())
            }
            Err(e) => match e.to_string().as_str() {
                "handoff-not-found" => Err("handoff-not-found"),
                "handoff-conflict" => Err("handoff-conflict"),
                "handoff-id-conflict" => Err("handoff-id-conflict"),
                _ => Err(store_failed(e)),
            },
        }
    }

    pub fn acknowledge_handoff(&self, id: &str) -> Result<(), ChainRefusal> {
        if let Some(h) = self
            .store
            .handoffs()
            .map_err(store_failed)?
            .into_iter()
            .find(|h| h.id == id)
        {
            if h.state == HandoffState::Closed {
                return Err("handoff-closed");
            }
            if h.state == HandoffState::Acknowledged {
                return Ok(());
            }
        } else {
            return Err("handoff-not-found");
        }
        self.update_handoff(id, Some(HandoffState::Acknowledged), None, None)
            .map(|_| ())
    }
    /// The closed record when this call is the one that closed it; `None` for a repeat
    /// of the same close, so a caller acting on the close acts exactly once.
    pub fn close_handoff(&self, id: &str, reason: &str) -> Result<Option<Handoff>, ChainRefusal> {
        if reason.trim().is_empty() {
            return Err("handoff-closure-reason-required");
        }
        self.update_handoff(id, Some(HandoffState::Closed), Some(reason), None)
    }
    pub fn mark_handoff_delivered(&self, id: &str) -> Result<(), ChainRefusal> {
        self.update_handoff(id, None, None, Some(HandoffDelivery::Sent))
            .map(|_| ())
    }

    fn update_handoff(
        &self,
        id: &str,
        state: Option<HandoffState>,
        reason: Option<&str>,
        delivery: Option<HandoffDelivery>,
    ) -> Result<Option<Handoff>, ChainRefusal> {
        let _book = self.lock();
        let current = self
            .store
            .handoffs()
            .map_err(store_failed)?
            .into_iter()
            .find(|h| h.id == id)
            .ok_or("handoff-not-found")?;
        if state == Some(HandoffState::Closed) && current.state == HandoffState::Closed {
            if reason == current.closure_reason.as_deref() {
                return Ok(None);
            }
            return Err("handoff-closed");
        }
        if delivery == Some(HandoffDelivery::Sent) && current.delivery == HandoffDelivery::Sent {
            return Ok(None);
        }
        if state.is_some() && current.state == HandoffState::Closed {
            return Err("handoff-closed");
        }
        // Persist the delivery reservation atomically with the answer, before a
        // closed handoff can be broadcast to recovery workers. A crash after this
        // point is uncertain submission, never permission to type the answer again.
        let delivery = if state == Some(HandoffState::Closed)
            && current.delivery == HandoffDelivery::NotSent
            && current
                .answer_recipient()
                .is_some_and(|id| self.sessions.is_running(id))
        {
            Some(HandoffDelivery::Submitting)
        } else {
            delivery
        };
        match self
            .store
            .update_handoff(id, state, reason, delivery, now_ms())
        {
            Ok(true) => {
                let h = self
                    .store
                    .handoffs()
                    .map_err(store_failed)?
                    .into_iter()
                    .find(|h| h.id == id)
                    .ok_or("handoff-not-found")?;
                let _ = self.changes.send(ChainChange::Handoff(h.clone()));
                Ok(Some(h))
            }
            Ok(false) => Err("handoff-not-found"),
            Err(e) => Err(store_failed(e)),
        }
    }

    fn validate_handoff(&self, h: &Handoff) -> Result<(), ChainRefusal> {
        if h.id.trim().is_empty()
            || h.id.trim() != h.id
            || h.summary.trim().is_empty()
            || h.beads_issue
                .as_ref()
                .is_some_and(|issue| issue.trim().is_empty())
        {
            return Err("handoff-invalid");
        }
        if !self.lock().iter().any(|c| c.slug == h.chain_slug) {
            return Err("chain-not-found");
        }
        for owner in [&h.source, &h.target] {
            if let HandoffOwner::Session(id) = owner {
                if self.sessions.meta(id).is_none() {
                    return Err("handoff-session-not-found");
                }
            }
        }
        Ok(())
    }

    pub fn create(&self, slug: &str) -> Result<(), ChainRefusal> {
        validate_slug(slug).map_err(|e| e.0)?;
        self.mutate(|store| match store.create_chain(slug, now_ms()) {
            Ok(true) => Ok(vec![slug.to_string()]),
            Ok(false) => Err("chain-exists"),
            Err(e) => Err(store_failed(e)),
        })
    }

    pub fn create_named(&self, slug: &str, name: &str) -> Result<(), ChainRefusal> {
        if uuid::Uuid::parse_str(slug).is_err() {
            return Err("chain-id-invalid");
        }
        let name = name.trim();
        if name.is_empty() || name.chars().count() > 200 {
            return Err("chain-name-invalid");
        }
        self.mutate(
            |store| match store.create_named_chain(slug, name, now_ms()) {
                Ok(true) => Ok(vec![slug.to_string()]),
                Ok(false) => Err("chain-exists"),
                Err(e) => Err(store_failed(e)),
            },
        )
    }

    /// Mark a chain inactive. Closing a closed chain is a no-op and publishes nothing.
    pub fn close(&self, slug: &str) -> Result<(), ChainRefusal> {
        self.set_state(slug, ChainState::Inactive)
    }

    /// Mark a chain active again. Reopening an active chain is a no-op.
    pub fn reopen(&self, slug: &str) -> Result<(), ChainRefusal> {
        self.set_state(slug, ChainState::Active)
    }

    /// Delete a chain. Its members are untagged, not deleted: a chain is a label on
    /// work, and removing the label must not reach the work.
    pub fn delete(&self, slug: &str) -> Result<(), ChainRefusal> {
        let mut book = self.lock();
        if self
            .store
            .handoffs()
            .map_err(store_failed)?
            .iter()
            .any(|h| h.chain_slug == slug)
        {
            return Err("chain-has-handoffs");
        }
        match self.store.delete_chain(slug) {
            Ok(true) => {}
            Ok(false) => return Err("chain-not-found"),
            Err(e) => return Err(store_failed(e)),
        }
        // Its child chains are lifted to the top by the store (`ON DELETE SET NULL`), so
        // they move too and are published whole after the removal.
        let children: Vec<String> = book
            .iter()
            .filter(|c| c.parent.as_deref() == Some(slug))
            .map(|c| c.slug.clone())
            .collect();
        match self.store.chains() {
            Ok(fresh) => *book = fresh,
            Err(e) => {
                warn!("could not reload the chains after a delete: {e:#}");
                book.retain(|c| c.slug != slug);
            }
        }
        let _ = self.changes.send(ChainChange::Removed(slug.to_string()));
        for chain in book.iter().filter(|c| children.contains(&c.slug)) {
            let _ = self.changes.send(ChainChange::Upsert(chain.clone()));
        }
        Ok(())
    }

    /// Nest `slug` under chain `parent`, or lift it to the top with `None`. A chain
    /// cannot be its own ancestor: a parent that is `slug` or sits under it is refused
    /// (`chain-parent-cycle`). Setting the parent it already has publishes nothing.
    pub fn set_parent(&self, slug: &str, parent: Option<&str>) -> Result<(), ChainRefusal> {
        self.mutate(|store| {
            let book = store.chains().map_err(store_failed)?;
            let find = |s: &str| book.iter().find(|c| c.slug == s);
            if find(slug).ok_or("chain-not-found")?.parent.as_deref() == parent {
                return Ok(Vec::new());
            }
            if let Some(parent) = parent {
                find(parent).ok_or("chain-parent-not-found")?;
                // Walk up from the new parent; meeting `slug` would close a loop. Bounded
                // by the book's size so a loop already in the file cannot hang the walk.
                let mut at = Some(parent);
                for _ in 0..=book.len() {
                    let Some(here) = at else { break };
                    if here == slug {
                        return Err("chain-parent-cycle");
                    }
                    at = find(here).and_then(|c| c.parent.as_deref());
                }
            }
            match store.set_chain_parent(slug, parent) {
                Ok(true) => Ok(vec![slug.to_string()]),
                Ok(false) => Err("chain-not-found"),
                Err(e) => Err(store_failed(e)),
            }
        })
    }

    /// Pin a chain at `pinned_at` (epoch ms; the value orders the Pinned section, so a
    /// drag reorders by sending a new one), or unpin it with `None`.
    pub fn set_pinned(&self, slug: &str, pinned_at: Option<i64>) -> Result<(), ChainRefusal> {
        self.update(
            slug,
            |c| c.pinned_at == pinned_at,
            |store| store.set_chain_pinned(slug, pinned_at),
        )
    }

    /// Set the brief every member starts from; blank clears it. Capped at 1200 chars
    /// because it goes into every member's first prompt (`chain-brief-invalid`).
    pub fn set_brief(&self, slug: &str, brief: Option<&str>) -> Result<(), ChainRefusal> {
        let brief = brief.map(str::trim).filter(|b| !b.is_empty());
        if brief.is_some_and(|b| b.chars().count() > 1200) {
            return Err("chain-brief-invalid");
        }
        self.update(
            slug,
            |c| c.brief.as_deref() == brief,
            |store| store.set_chain_brief(slug, brief),
        )
    }

    /// Associate the epic an orchestrator created after a goal-based start with its own
    /// chain (juancode-hd99.8). Only the chain's orchestrator may, and only its own
    /// chain: `session_id` names the caller, never the chain. Retrying with the same
    /// epic is a no-op; a different epic never overwrites one already set
    /// (`chain-epic-conflict`). Returns the chain's slug.
    pub fn set_epic_for_session(
        &self,
        session_id: &str,
        epic: &str,
    ) -> Result<String, ChainRefusal> {
        let epic = epic.trim();
        if epic.is_empty() || epic.chars().count() > 200 || epic.chars().any(char::is_whitespace) {
            return Err("chain-epic-invalid");
        }
        let mut slug_out = String::new();
        self.mutate(|store| {
            let book = store.chains().map_err(store_failed)?;
            let (chain, member) = book
                .iter()
                .find_map(|c| {
                    c.members
                        .iter()
                        .find(|m| m.kind == ChainMemberKind::Session && m.ref_id == session_id)
                        .map(|m| (c, m))
                })
                .ok_or("chain-not-found")?;
            if member.role.as_deref() != Some("orchestrator") {
                return Err("chain-epic-not-orchestrator");
            }
            slug_out = chain.slug.clone();
            match chain.epic.as_deref() {
                Some(current) if current == epic => return Ok(Vec::new()),
                Some(_) => return Err("chain-epic-conflict"),
                None => {}
            }
            match store.set_chain_epic(&chain.slug, Some(epic)) {
                Ok(true) => Ok(vec![chain.slug.clone()]),
                Ok(false) => Err("chain-not-found"),
                Err(e) => Err(store_failed(e)),
            }
        })?;
        Ok(slug_out)
    }

    /// Rename a chain; its slug, the identity, stays. Same rule as a named create.
    pub fn rename(&self, slug: &str, name: &str) -> Result<(), ChainRefusal> {
        let name = name.trim();
        if name.is_empty() || name.chars().count() > 200 {
            return Err("chain-name-invalid");
        }
        self.update(
            slug,
            |c| c.name == name,
            |store| store.rename_chain(slug, name),
        )
    }

    /// One field of one chain: nothing published when `unchanged` already holds.
    fn update(
        &self,
        slug: &str,
        unchanged: impl FnOnce(&Chain) -> bool,
        write: impl FnOnce(&dyn ChainStore) -> anyhow::Result<bool>,
    ) -> Result<(), ChainRefusal> {
        self.mutate(|store| {
            let book = store.chains().map_err(store_failed)?;
            if unchanged(
                book.iter()
                    .find(|c| c.slug == slug)
                    .ok_or("chain-not-found")?,
            ) {
                return Ok(Vec::new());
            }
            match write(store) {
                Ok(true) => Ok(vec![slug.to_string()]),
                Ok(false) => Err("chain-not-found"),
                Err(e) => Err(store_failed(e)),
            }
        })
    }

    /// Put an item in `slug`, or take it out of whatever chain holds it when `slug` is
    /// `None`. An item already in another chain is moved, which publishes both chains.
    ///
    /// A session member must be a session this daemon holds: a tab for a session that
    /// does not exist is a tab nothing can draw. The other kinds are not checked — two
    /// of them live outside this daemon entirely, and a tracked PR is a watch that may
    /// legitimately have ended while its place in the chain is still history worth
    /// keeping. `title` and `url` are the caller's snapshot for those kinds.
    pub fn set_member(
        &self,
        kind: ChainMemberKind,
        ref_id: &str,
        slug: Option<&str>,
        title: Option<String>,
        url: Option<String>,
    ) -> Result<(), ChainRefusal> {
        self.set_member_reporting(kind, ref_id, slug, title, url, None, None)
    }

    /// [`Self::set_member`], carrying a ticket's done-state as the client sees it and,
    /// for a session member, the ticket it works.
    ///
    /// `done` is the report for a beads issue or a Linear ticket, the two kinds this
    /// daemon cannot look up: `None` keeps whatever was reported before (so a re-tag
    /// that only refreshes a title does not reopen the ticket), and it is ignored for a
    /// session or a tracked PR, whose state is read live. A ticket reported done while
    /// it was in this chain unfinished is a member finishing, which may close the chain.
    ///
    /// `ticket` is the ticket id a session member works: `None` keeps what was recorded
    /// before (so a re-tag or move never erases it), and it is ignored for non-session
    /// kinds.
    #[allow(clippy::too_many_arguments)]
    pub fn set_member_reporting(
        &self,
        kind: ChainMemberKind,
        ref_id: &str,
        slug: Option<&str>,
        title: Option<String>,
        url: Option<String>,
        done: Option<bool>,
        ticket: Option<String>,
    ) -> Result<(), ChainRefusal> {
        if ref_id.trim().is_empty() {
            return Err("chain-member-invalid");
        }
        let Some(slug) = slug else {
            return self.mutate(|store| match store.clear_member(kind, ref_id) {
                Ok(left) => Ok(left.into_iter().collect()),
                Err(e) => Err(store_failed(e)),
            });
        };
        if kind == ChainMemberKind::Session && self.sessions.meta(ref_id).is_none() {
            return Err("chain-member-not-found");
        }
        let previous = self.member(kind, ref_id);
        let stays = previous
            .as_ref()
            .filter(|(at, _)| at.as_str() == slug)
            .map(|(_, m)| m);
        let was_done = previous.as_ref().is_some_and(|(_, m)| m.done);
        let done = ChainMember::is_reported(kind) && done.unwrap_or(was_done);
        let ticket = if kind == ChainMemberKind::Session {
            ticket
                .map(|t| t.trim().to_string())
                .filter(|t| !t.is_empty())
                .or_else(|| previous.as_ref().and_then(|(_, m)| m.ticket.clone()))
        } else {
            None
        };
        let member = ChainMember {
            kind,
            ref_id: ref_id.to_string(),
            title,
            url,
            // Only a move restamps it: a report or a title refresh is not the item
            // joining again, and must not send it to the end of the chain.
            added_at: stays.map_or_else(now_ms, |m| m.added_at),
            done,
            // Set by the dispatch that made it; a retag or a move keeps it.
            role: previous.as_ref().and_then(|(_, m)| m.role.clone()),
            ticket,
        };
        let finished_here = done && stays.is_some_and(|m| !m.done);
        self.mutate(|store| {
            // Checked against the book rather than left to the foreign key, so the
            // refusal says which thing was missing.
            if !store_has(store, slug)? {
                return Err("chain-not-found");
            }
            match store.set_member(slug, &member) {
                Ok(previous) => {
                    let mut moved = vec![slug.to_string()];
                    moved.extend(previous.filter(|p| p != slug));
                    Ok(moved)
                }
                Err(e) => Err(store_failed(e)),
            }
        })?;
        if finished_here {
            self.close_if_finished(slug);
        }
        Ok(())
    }

    /// Give a dispatch a chain even when its source is absent or no longer known.
    /// Prefer inheritance, and never move a session that already belongs to a chain.
    /// `role` is the dispatch's label for the new member (juancode-8oa5.7).
    ///
    /// An `orchestrator` dispatched from a chained session is a sub-orchestrator: it gets
    /// a chain of its own nested under that session's chain (juancode-8oa5.9), so the
    /// work it dispatches groups under it rather than flattening into the parent.
    ///
    /// `epic` is the beads epic a Start-loop orchestrator drives (juancode-gxoe.1): the
    /// chain this starts or nests for an `orchestrator` carries it. A chain the session
    /// joins rather than starts keeps its own.
    pub fn chain_dispatch(
        &self,
        session_id: &str,
        from_session: Option<&str>,
        role: Option<&str>,
        epic: Option<&str>,
        ticket: Option<&str>,
    ) {
        let epic = epic
            .map(str::trim)
            .filter(|e| !e.is_empty() && role == Some("orchestrator"));
        let ticket = ticket
            .map(str::trim)
            .filter(|t| !t.is_empty() && role != Some("orchestrator"));
        if let Some(from) = from_session {
            if role == Some("orchestrator") && self.nest(session_id, from, epic) {
                return;
            }
            self.inherit_as(
                from,
                ChainMemberKind::Session,
                session_id,
                None,
                None,
                role,
                ticket,
                true,
            );
        }
        let Some(session) = self.sessions.meta(session_id) else {
            return;
        };
        let outcome = self.mutate(|store| {
            let book = store.chains().map_err(store_failed)?;
            if book.iter().any(|chain| {
                chain.members.iter().any(|member| {
                    member.kind == ChainMemberKind::Session && member.ref_id == session_id
                })
            }) {
                return Ok(Vec::new());
            }
            let slug = start_chain_for(store, &session)?;
            if epic.is_some() {
                store.set_chain_epic(&slug, epic).map_err(store_failed)?;
            }
            store
                .set_member(
                    &slug,
                    &ChainMember {
                        kind: ChainMemberKind::Session,
                        ref_id: session_id.to_string(),
                        title: None,
                        url: None,
                        added_at: now_ms(),
                        done: false,
                        role: role.map(str::to_string),
                        ticket: ticket.map(str::to_string),
                    },
                )
                .map_err(store_failed)?;
            Ok(vec![slug])
        });
        if let Err(code) = outcome {
            warn!(session = %session_id, code, "could not create a dispatch chain");
        }
    }

    /// Start a chain for the just-dispatched `session_id`, nested under the chain
    /// `from_session` is in, holding only that session as `orchestrator`. `false` (and
    /// nothing written) when the source is in no chain or the session is already in one.
    fn nest(&self, session_id: &str, from_session: &str, epic: Option<&str>) -> bool {
        let Some(session) = self.sessions.meta(session_id) else {
            return false;
        };
        let mut started = None;
        let outcome = self.mutate(|store| {
            let book = store.chains().map_err(store_failed)?;
            let holds = |c: &Chain, id: &str| {
                c.members
                    .iter()
                    .any(|m| m.kind == ChainMemberKind::Session && m.ref_id == id)
            };
            if book.iter().any(|c| holds(c, session_id)) {
                return Ok(Vec::new());
            }
            let Some(parent) = book.iter().find(|c| holds(c, from_session)) else {
                return Ok(Vec::new());
            };
            let slug = start_chain_for(store, &session)?;
            store
                .set_chain_parent(&slug, Some(&parent.slug))
                .map_err(store_failed)?;
            if epic.is_some() {
                store.set_chain_epic(&slug, epic).map_err(store_failed)?;
            }
            store
                .set_member(
                    &slug,
                    &ChainMember {
                        kind: ChainMemberKind::Session,
                        ref_id: session_id.to_string(),
                        title: None,
                        url: None,
                        added_at: now_ms(),
                        done: false,
                        role: Some("orchestrator".into()),
                        ticket: None,
                    },
                )
                .map_err(store_failed)?;
            started = Some(slug.clone());
            Ok(vec![slug])
        });
        if let Err(code) = outcome {
            warn!(session = %session_id, code, "could not start a nested chain");
        }
        if let Some(slug) = &started {
            info!(from = %from_session, session = %session_id, chain = %slug, "started a nested chain for a sub-orchestrator");
        }
        started.is_some()
    }

    /// Put a just-created item in whatever chain `from_session` is in: the session an
    /// Oracle dispatched joins the Oracle's chain, and a PR tracked from a chained
    /// session joins that session's chain. Returns the slug it joined.
    ///
    /// Once, at creation, and never a move. An item that is already in a chain stays
    /// where it is — a PR that was untracked and tracked again keeps the chain a person
    /// may have moved it to — and after this it is an ordinary member that
    /// `set_member` retags or untags like any other. A `from_session` this daemon does
    /// not know is not a refusal: the item is simply untagged, which is what it would
    /// have been without the hint.
    ///
    /// A session dispatched from a session in no chain starts one: every dispatched
    /// agent belongs to a chain, so the work it was handed off from and the work it is
    /// doing are grouped from the first moment. The chain is named after the source
    /// session's title (`-2`, `-3`… when taken) and holds the source, then the new
    /// session. Only a session does this; a PR tracked from an unchained session stays
    /// untagged, because a lone PR is not a dispatch.
    ///
    /// The chain's state is not consulted. An Oracle in a closed chain that dispatches
    /// more work is doing that chain's work, and the badge saying so is truer than no
    /// badge; whether that reopens the chain is the chain's business, not this one's.
    pub fn inherit(
        &self,
        from_session: &str,
        kind: ChainMemberKind,
        ref_id: &str,
        title: Option<String>,
        url: Option<String>,
    ) -> Option<String> {
        self.inherit_as(from_session, kind, ref_id, title, url, None, None, false)
    }

    /// Put a rollover successor in its predecessor's chain with the predecessor's
    /// role and ticket, so an implementer's successor is still the implementer on that ticket.
    pub fn succeed(&self, session_id: &str, predecessor: &str) {
        let prev = self
            .member(ChainMemberKind::Session, predecessor)
            .map(|(_, m)| m);
        let role = prev.as_ref().and_then(|m| m.role.clone());
        let ticket = prev.as_ref().and_then(|m| m.ticket.clone());
        self.inherit_as(
            predecessor,
            ChainMemberKind::Session,
            session_id,
            None,
            None,
            role.as_deref(),
            ticket.as_deref(),
            false,
        );
    }

    /// [`Self::inherit`], giving the joining item a role label and optional ticket.
    /// When `promote_source_orchestrator` is true (a real dispatch, not a context
    /// rollover or PR tag), a dispatching root session with no role yet becomes the
    /// chain's `orchestrator` so child decisions/prose route to it rather than the human.
    #[allow(clippy::too_many_arguments)]
    fn inherit_as(
        &self,
        from_session: &str,
        kind: ChainMemberKind,
        ref_id: &str,
        title: Option<String>,
        url: Option<String>,
        role: Option<&str>,
        ticket: Option<&str>,
        promote_source_orchestrator: bool,
    ) -> Option<String> {
        if ref_id.trim().is_empty() || from_session == ref_id {
            return None;
        }
        if kind == ChainMemberKind::Session && self.sessions.meta(ref_id).is_none() {
            return None;
        }
        // Only needed to start a chain; a source this daemon does not know starts none.
        let source = (kind == ChainMemberKind::Session)
            .then(|| self.sessions.meta(from_session))
            .flatten();
        let mut joined = None;
        let mut started = false;
        // One mutation, read off the store inside it, so a retag that lands between
        // looking up the parent's chain and joining it cannot be overwritten.
        let outcome = self.mutate(|store| {
            let book = store.chains().map_err(store_failed)?;
            let holds = |c: &Chain, kind: ChainMemberKind, id: &str| {
                c.members.iter().any(|m| m.kind == kind && m.ref_id == id)
            };
            if book.iter().any(|c| holds(c, kind, ref_id)) {
                return Ok(Vec::new());
            }
            let found = book
                .iter()
                .find(|c| holds(c, ChainMemberKind::Session, from_session))
                .map(|c| c.slug.clone());
            let slug = match (found, &source) {
                (Some(slug), Some(src))
                    if promote_source_orchestrator
                        && kind == ChainMemberKind::Session
                        && src.parent_session_id.is_none() =>
                {
                    // If the dispatching root session is already in a chain without an
                    // orchestrator (e.g. a user-started /o session tagged into a chain),
                    // promote it to `orchestrator` on its first child dispatch.
                    let has_orchestrator = {
                        let mut cur = book.iter().find(|c| c.slug == slug);
                        let mut seen = std::collections::HashSet::new();
                        let mut any = false;
                        while let Some(c) = cur {
                            if !seen.insert(c.slug.as_str()) {
                                break;
                            }
                            if c.members.iter().any(|m| {
                                m.kind == ChainMemberKind::Session
                                    && m.role.as_deref() == Some("orchestrator")
                            }) {
                                any = true;
                                break;
                            }
                            cur = c
                                .parent
                                .as_deref()
                                .and_then(|p| book.iter().find(|x| x.slug == p));
                        }
                        any
                    };
                    if !has_orchestrator {
                        if let Some(existing) = book.iter().find(|c| c.slug == slug).and_then(|c| {
                            c.members.iter().find(|m| {
                                m.kind == ChainMemberKind::Session
                                    && m.ref_id == from_session
                                    && m.role.is_none()
                            })
                        }) {
                            let mut promoted = existing.clone();
                            promoted.role = Some("orchestrator".into());
                            store.set_member(&slug, &promoted).map_err(store_failed)?;
                        }
                    }
                    slug
                }
                (Some(slug), _) => slug,
                (None, Some(source)) if kind == ChainMemberKind::Session => {
                    let slug = start_chain_for(store, source)?;
                    let parent = ChainMember {
                        kind: ChainMemberKind::Session,
                        ref_id: from_session.to_string(),
                        title: None,
                        url: None,
                        added_at: now_ms(),
                        done: false,
                        role: promote_source_orchestrator.then(|| "orchestrator".to_string()),
                        ticket: None,
                    };
                    store.set_member(&slug, &parent).map_err(store_failed)?;
                    started = true;
                    slug
                }
                _ => return Ok(Vec::new()),
            };
            let member = ChainMember {
                kind,
                ref_id: ref_id.to_string(),
                title,
                url,
                added_at: now_ms(),
                // Only an item in no chain inherits one, so there is no earlier report
                // to keep.
                done: false,
                role: role.map(str::to_string),
                ticket: (kind == ChainMemberKind::Session)
                    .then(|| ticket.map(str::to_string))
                    .flatten(),
            };
            store.set_member(&slug, &member).map_err(store_failed)?;
            joined = Some(slug.clone());
            Ok(vec![slug])
        });
        if let Err(code) = outcome {
            warn!(from = %from_session, item = %ref_id, code, "could not inherit a chain");
            return None;
        }
        if let Some(slug) = &joined {
            if started {
                info!(from = %from_session, item = %ref_id, chain = %slug, "started a chain for a dispatch");
            } else {
                debug!(from = %from_session, item = %ref_id, chain = %slug, "inherited a chain");
            }
        }
        joined
    }

    /// Untag a session that no longer exists. A deleted or pruned session would
    /// otherwise stay a member forever, as a tab nothing can draw.
    ///
    /// A deleted session is also a finished one, so the chain it left is asked whether
    /// that was the last unfinished member.
    pub fn forget_session(&self, session_id: &str) {
        let Some(slug) = self.chain_of(ChainMemberKind::Session, session_id) else {
            return;
        };
        if let Err(code) = self.set_member(ChainMemberKind::Session, session_id, None, None, None) {
            warn!(session = %session_id, code, "could not untag a deleted session");
            return;
        }
        self.close_if_finished(&slug);
    }

    /// A member finished: close its chain if that was the last unfinished one.
    pub fn member_finished(&self, kind: ChainMemberKind, ref_id: &str) {
        if let Some(slug) = self.chain_of(kind, ref_id) {
            self.close_if_finished(&slug);
        }
    }

    /// Take in the watch list as it now is. A PR that was watched and no longer is
    /// merged, closed or was untracked, which finishes it as a member. The first list
    /// only sets the baseline: a PR missing from it may have left long ago, and that is
    /// not news.
    pub fn prs_changed(&self, watched: BTreeSet<String>) {
        let left: Vec<String> = {
            let mut held = self.watched_prs.lock().unwrap_or_else(|e| e.into_inner());
            let left = held
                .as_ref()
                .map(|before| before.difference(&watched).cloned().collect())
                .unwrap_or_default();
            *held = Some(watched);
            left
        };
        for key in left {
            self.member_finished(ChainMemberKind::TrackedPr, &key);
        }
    }

    /// Follow the watch list for as long as it publishes. One task per daemon.
    pub fn spawn_pr_watch(
        self: &Arc<Self>,
        tracked: Arc<TrackedPrs>,
    ) -> tokio::task::JoinHandle<()> {
        // Subscribed before the baseline is read, so a change in between is not lost:
        // at worst it is applied twice, and a list is whole, so twice is once.
        let mut changes = tracked.subscribe();
        self.prs_changed(watch_keys(&tracked.list()));
        let chains = Arc::clone(self);
        tokio::spawn(async move {
            loop {
                match changes.recv().await {
                    Ok(TrackedPrChange::List(list)) => chains.prs_changed(watch_keys(&list)),
                    Ok(TrackedPrChange::Notification { .. }) => {}
                    // The next list is whole, and the diff is against the last one this
                    // saw, so a lag delays a PR finishing without losing it.
                    Err(RecvError::Lagged(n)) => {
                        debug!(dropped = n, "chain PR watch lagged behind the watch list")
                    }
                    Err(RecvError::Closed) => return,
                }
            }
        })
    }

    /// Whether a member is finished, as far as this daemon can tell.
    fn status(&self, member: &ChainMember) -> MemberStatus {
        let finished = match member.kind {
            ChainMemberKind::Session => match self.sessions.meta(&member.ref_id) {
                None => true,
                // A dormant session exited because the reaper put it to sleep, and it
                // is one click from running again.
                Some(meta) => {
                    meta.archived || (meta.status == SessionStatus::Exited && !meta.dormant)
                }
            },
            ChainMemberKind::TrackedPr => self
                .watched_prs
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .as_ref()
                .is_some_and(|watched| !watched.contains(&member.ref_id)),
            ChainMemberKind::Beads | ChainMemberKind::Linear => member.done,
            ChainMemberKind::Note => false,
        };
        if finished {
            MemberStatus::Finished
        } else {
            MemberStatus::Live
        }
    }

    /// Close `slug` if it is active, not empty, and every member in it is finished.
    /// Decided against the store under the book's lock, so a member that joined a
    /// moment ago is part of the answer.
    fn close_if_finished(&self, slug: &str) {
        let mut closed = false;
        let outcome = self.mutate(|store| {
            let Some(chain) = store
                .chains()
                .map_err(store_failed)?
                .into_iter()
                .find(|c| c.slug == slug)
            else {
                return Ok(Vec::new());
            };
            if store
                .handoffs()
                .map_err(store_failed)?
                .iter()
                .any(|h| h.chain_slug == slug && h.state != HandoffState::Closed)
            {
                return Ok(Vec::new());
            }
            if !chain.all_finished(|m| self.status(m)) {
                return Ok(Vec::new());
            }
            match store.set_chain_state(slug, ChainState::Inactive, Some(now_ms())) {
                Ok(true) => {
                    closed = true;
                    Ok(vec![slug.to_string()])
                }
                Ok(false) => Ok(Vec::new()),
                Err(e) => Err(store_failed(e)),
            }
        });
        match outcome {
            Ok(()) if closed => info!(chain = slug, "every member is finished; chain closed"),
            Ok(()) => {}
            Err(code) => warn!(chain = slug, code, "could not auto-close a chain"),
        }
    }

    /// Watch the session bus: untag each session it reports deleted, and ask a
    /// session's chain whether it is done when the session exits or is archived. One
    /// task per daemon, ended with the handle.
    pub fn spawn_session_sweep(self: &Arc<Self>) -> tokio::task::JoinHandle<()> {
        let mut events = self.sessions.subscribe();
        let chains = Arc::clone(self);
        tokio::spawn(async move {
            // Sessions seen archived, so a later rename of an archived session is not
            // the session finishing again — which would re-close a chain somebody
            // reopened by hand.
            let mut archived = BTreeSet::new();
            let mut idle_sweep = tokio::time::interval(IDLE_SWEEP_EVERY);
            loop {
                let event = tokio::select! {
                    event = events.recv() => event,
                    _ = idle_sweep.tick() => {
                        chains.close_idle(now_ms());
                        continue;
                    }
                };
                match event {
                    Ok(SessionEvent::Activity {
                        session_id, state, ..
                    }) if state != SessionActivity::Idle => {
                        chains.session_active(&session_id, now_ms())
                    }
                    Ok(SessionEvent::Deleted { session_id, .. }) => {
                        archived.remove(&session_id);
                        chains.forget_session(&session_id)
                    }
                    Ok(SessionEvent::Exit { session_id, .. }) => {
                        chains.member_finished(ChainMemberKind::Session, &session_id)
                    }
                    Ok(SessionEvent::Meta { session_id, meta }) => {
                        if !meta.archived {
                            archived.remove(&session_id);
                        } else if archived.insert(session_id.clone()) {
                            chains.member_finished(ChainMemberKind::Session, &session_id)
                        }
                    }
                    Ok(_) => {}
                    Err(RecvError::Lagged(n)) => {
                        // A delete this missed is caught by nothing until that id is
                        // re-tagged or the chain is; say so rather than pretend.
                        debug!(dropped = n, "chain sweep lagged behind the session bus");
                    }
                    Err(RecvError::Closed) => return,
                }
            }
        })
    }

    /// A member session turned busy or asked for input at `now`: reopen its chain if
    /// the idle rule closed it, else record the activity.
    pub fn session_active(&self, session_id: &str, now: i64) {
        let Some(chain) = self
            .lock()
            .iter()
            .find(|c| {
                c.members
                    .iter()
                    .any(|m| m.kind == ChainMemberKind::Session && m.ref_id == session_id)
            })
            .cloned()
        else {
            return;
        };
        if chain.state == ChainState::Inactive {
            if chain.idle_closed {
                match self.set_state(&chain.slug, ChainState::Active) {
                    Ok(()) => info!(
                        chain = chain.slug,
                        "activity in an idle-closed chain; reopened"
                    ),
                    Err(code) => warn!(chain = chain.slug, code, "could not reopen an idle chain"),
                }
            }
            return;
        }
        if now - chain.active_at < TOUCH_EVERY_MS {
            return;
        }
        let mut book = self.lock();
        if let Err(e) = self.store.touch_chain(&chain.slug, now) {
            warn!(chain = chain.slug, "could not record chain activity: {e:#}");
            return;
        }
        // Daemon-only and not on the wire, so patched in place without a broadcast.
        if let Some(held) = book.iter_mut().find(|c| c.slug == chain.slug) {
            held.active_at = held.active_at.max(now);
        }
    }

    /// Close every active chain idle for [`IDLE_CLOSE_MS`] at `now`, unless one of its
    /// member sessions is busy or waiting for input.
    pub fn close_idle(&self, now: i64) {
        let idle: Vec<String> = self
            .lock()
            .iter()
            .filter(|c| c.state == ChainState::Active && now - c.last_active() >= IDLE_CLOSE_MS)
            .filter(|c| {
                !c.members.iter().any(|m| {
                    m.kind == ChainMemberKind::Session
                        && matches!(
                            self.sessions.activity(&m.ref_id),
                            Some(SessionActivity::Busy | SessionActivity::WaitingInput)
                        )
                })
            })
            .map(|c| c.slug.clone())
            .collect();
        for slug in idle {
            let outcome = self.mutate(|store| match store.close_idle_chain(&slug, now) {
                Ok(true) => Ok(vec![slug.clone()]),
                Ok(false) => Ok(Vec::new()),
                Err(e) => Err(store_failed(e)),
            });
            match outcome {
                Ok(()) => info!(chain = slug, "idle for 12h; chain closed"),
                Err(code) => warn!(chain = slug, code, "could not idle-close a chain"),
            }
        }
    }

    fn set_state(&self, slug: &str, state: ChainState) -> Result<(), ChainRefusal> {
        self.mutate(|store| {
            let current = store
                .chains()
                .map_err(store_failed)?
                .into_iter()
                .find(|c| c.slug == slug)
                .ok_or("chain-not-found")?;
            if current.state == state {
                return Ok(Vec::new());
            }
            let closed_at = (state == ChainState::Inactive).then(now_ms);
            match store.set_chain_state(slug, state, closed_at) {
                Ok(true) => {
                    // A reopen is activity, or the idle rule would close it again.
                    if state == ChainState::Active {
                        store.touch_chain(slug, now_ms()).map_err(store_failed)?;
                    }
                    Ok(vec![slug.to_string()])
                }
                Ok(false) => Err("chain-not-found"),
                Err(e) => Err(store_failed(e)),
            }
        })
    }

    /// Run one write against the store, re-read the book, and publish every chain the
    /// write says it touched. The write returns those slugs; an empty list is a no-op
    /// and publishes nothing.
    fn mutate(
        &self,
        write: impl FnOnce(&dyn ChainStore) -> Result<Vec<String>, ChainRefusal>,
    ) -> Result<(), ChainRefusal> {
        let mut book = self.lock();
        let touched = write(self.store.as_ref())?;
        if touched.is_empty() {
            return Ok(());
        }
        *book = self.store.chains().map_err(store_failed)?;
        for slug in touched {
            if let Some(chain) = book.iter().find(|c| c.slug == slug) {
                let _ = self.changes.send(ChainChange::Upsert(chain.clone()));
            }
        }
        Ok(())
    }

    /// The chain an item is in and the item as that chain holds it.
    fn member(&self, kind: ChainMemberKind, ref_id: &str) -> Option<(String, ChainMember)> {
        self.lock().iter().find_map(|c| {
            c.members
                .iter()
                .find(|m| m.kind == kind && m.ref_id == ref_id)
                .map(|m| (c.slug.clone(), m.clone()))
        })
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, Vec<Chain>> {
        self.book.lock().unwrap_or_else(|e| e.into_inner())
    }
}

fn same_handoff_request(existing: &Handoff, requested: &Handoff) -> bool {
    existing.id == requested.id
        && existing.chain_slug == requested.chain_slug
        && existing.source == requested.source
        && existing.target == requested.target
        && existing.beads_issue == requested.beads_issue
        && existing.summary == requested.summary
        && existing.evidence_ref == requested.evidence_ref
        && existing.predecessor_id == requested.predecessor_id
}

fn watch_keys(list: &[juancoded_core::pr::TrackedPr]) -> BTreeSet<String> {
    list.iter().map(|pr| pr.id.clone()).collect()
}

/// Create a chain with a UUID and the source session’s display title.
fn start_chain_for(store: &dyn ChainStore, source: &SessionMeta) -> Result<String, ChainRefusal> {
    let slug = uuid::Uuid::new_v4().to_string();
    let name = if source.title.trim().is_empty() {
        "New chain"
    } else {
        &source.title
    };
    if store
        .create_named_chain(&slug, name, now_ms())
        .map_err(store_failed)?
    {
        Ok(slug)
    } else {
        Err("chain-exists")
    }
}

fn store_has(store: &dyn ChainStore, slug: &str) -> Result<bool, ChainRefusal> {
    Ok(store
        .chains()
        .map_err(store_failed)?
        .iter()
        .any(|c| c.slug == slug))
}

fn store_failed(e: anyhow::Error) -> ChainRefusal {
    warn!("chain store write failed: {e:#}");
    "chain-store-failed"
}

#[cfg(test)]
mod tests {
    use super::*;
    use juancoded_core::model::ProviderId;
    use juancoded_persistence::SqliteStore;
    use juancoded_state::registry::CreateRequest;

    fn engine() -> (crate::serve::CoreHandles, Arc<Chains>) {
        let handles = crate::testing::handles();
        let store: Arc<dyn ChainStore> = Arc::new(SqliteStore::in_memory().unwrap());
        let chains = Chains::new(Arc::clone(&handles.sessions), store);
        (handles, chains)
    }

    fn spawn(h: &crate::serve::CoreHandles) -> String {
        h.sessions
            .create(CreateRequest {
                provider: ProviderId::Claude,
                cwd: "/tmp".into(),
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
            .expect("create")
            .id
    }

    fn state(chains: &Chains, slug: &str) -> ChainState {
        chains.list().iter().find(|c| c.slug == slug).unwrap().state
    }

    #[tokio::test]
    async fn closing_a_live_question_reserves_submission_before_publication() {
        let (handles, chains) = engine();
        let owner = spawn(&handles);
        chains.create("answer").unwrap();
        let h = Handoff {
            id: "question".into(),
            chain_slug: "answer".into(),
            source: HandoffOwner::Session(owner.clone()),
            target: HandoffOwner::Human,
            beads_issue: None,
            summary: "Keep partial lines?".into(),
            created_at: 0,
            updated_at: 0,
            state: HandoffState::Pending,
            closure_reason: None,
            predecessor_id: None,
            successor_id: None,
            evidence_ref: None,
            delivery: HandoffDelivery::NotSent,
        };
        chains.create_handoff(h).unwrap();
        let closed = chains.close_handoff("question", "Keep").unwrap().unwrap();
        assert_eq!(closed.delivery, HandoffDelivery::Submitting);
        let recovered = Chains::new(Arc::clone(&handles.sessions), Arc::clone(&chains.store));
        assert_eq!(
            recovered.handoffs().unwrap()[0].delivery,
            HandoffDelivery::Submitting
        );
        assert!(recovered
            .close_handoff("question", "Keep")
            .unwrap()
            .is_none());
        recovered.mark_handoff_delivered("question").unwrap();
        assert_eq!(
            recovered.handoffs().unwrap()[0].delivery,
            HandoffDelivery::Sent
        );
        handles.sessions.kill(&owner).unwrap();
    }

    #[tokio::test]
    async fn open_handoffs_block_auto_close_and_deleted_owners_remain_historical() {
        let (handles, chains) = engine();
        let owner = spawn(&handles);
        chains.create("handoff-test").unwrap();
        let unknown_owner = Handoff {
            id: "unknown".into(),
            chain_slug: "handoff-test".into(),
            source: HandoffOwner::Session("missing-session".into()),
            target: HandoffOwner::Human,
            beads_issue: None,
            summary: "Must be refused".into(),
            created_at: 0,
            updated_at: 0,
            state: HandoffState::Pending,
            closure_reason: None,
            predecessor_id: None,
            successor_id: None,
            evidence_ref: None,
            delivery: HandoffDelivery::NotSent,
        };
        assert_eq!(
            chains.create_handoff(unknown_owner),
            Err("handoff-session-not-found")
        );
        chains
            .set_member_reporting(
                ChainMemberKind::Beads,
                "juancode-043.1",
                Some("handoff-test"),
                None,
                None,
                Some(false),
                None,
            )
            .unwrap();
        let handoff = Handoff {
            id: "stable-1".into(),
            chain_slug: "handoff-test".into(),
            source: HandoffOwner::Session(owner.clone()),
            target: HandoffOwner::Human,
            beads_issue: Some("juancode-043.1".into()),
            summary: "Continue the slice".into(),
            created_at: 1,
            updated_at: 1,
            state: HandoffState::Pending,
            closure_reason: None,
            predecessor_id: None,
            successor_id: None,
            evidence_ref: None,
            delivery: HandoffDelivery::NotSent,
        };
        chains.create_handoff(handoff.clone()).unwrap();
        chains.create_handoff(handoff.clone()).unwrap();
        let mut conflicting = handoff.clone();
        conflicting.summary = "a different request under the same id".into();
        assert_eq!(
            chains.create_handoff(conflicting),
            Err("handoff-id-conflict")
        );
        assert_eq!(chains.delete("handoff-test"), Err("chain-has-handoffs"));
        chains.mark_handoff_delivered("stable-1").unwrap();
        assert_eq!(
            chains.handoffs().unwrap()[0].state,
            HandoffState::Pending,
            "delivery is not acknowledgement"
        );
        chains
            .set_member_reporting(
                ChainMemberKind::Beads,
                "juancode-043.1",
                Some("handoff-test"),
                None,
                None,
                Some(true),
                None,
            )
            .unwrap();
        assert_eq!(state(&chains, "handoff-test"), ChainState::Active);
        handles.sessions.delete(&owner).unwrap();
        let historical = chains.handoffs().unwrap();
        assert_eq!(historical[0].source, HandoffOwner::Session(owner));
        chains.close_handoff("stable-1", "no-follow-on").unwrap();
        chains
            .set_member_reporting(
                ChainMemberKind::Beads,
                "juancode-043.1",
                Some("handoff-test"),
                None,
                None,
                Some(false),
                None,
            )
            .unwrap();
        chains
            .set_member_reporting(
                ChainMemberKind::Beads,
                "juancode-043.1",
                Some("handoff-test"),
                None,
                None,
                Some(true),
                None,
            )
            .unwrap();
        assert_eq!(state(&chains, "handoff-test"), ChainState::Inactive);
    }

    /// Wait for the sweep task to act on an event, which it does on its own schedule.
    async fn settles_to(chains: &Chains, slug: &str, want: ChainState) {
        let deadline = tokio::time::Instant::now() + std::time::Duration::from_secs(10);
        while state(chains, slug) != want {
            assert!(
                tokio::time::Instant::now() < deadline,
                "{slug} never went {want:?}"
            );
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
    }

    fn report(chains: &Chains, ref_id: &str, slug: &str, done: Option<bool>) {
        chains
            .set_member_reporting(
                ChainMemberKind::Beads,
                ref_id,
                Some(slug),
                None,
                None,
                done,
                None,
            )
            .unwrap();
    }

    fn drain(rx: &mut broadcast::Receiver<ChainChange>) -> Vec<ChainChange> {
        std::iter::from_fn(|| rx.try_recv().ok()).collect()
    }

    fn slugs_of(changes: &[ChainChange]) -> Vec<String> {
        changes
            .iter()
            .map(|c| match c {
                ChainChange::Upsert(chain) => chain.slug.clone(),
                ChainChange::Removed(slug) => format!("-{slug}"),
                ChainChange::Handoff(handoff) => format!("handoff:{}", handoff.id),
            })
            .collect()
    }

    #[tokio::test]
    async fn named_chains_keep_uuid_identity_and_allow_duplicate_display_names() {
        let (h, _) = engine();
        let store = Arc::new(SqliteStore::in_memory().unwrap());
        let chains = Chains::new(Arc::clone(&h.sessions), store.clone());
        let a = uuid::Uuid::new_v4().to_string();
        let b = uuid::Uuid::new_v4().to_string();
        chains.create_named(&a, "  Fix café login  ").unwrap();
        chains.create_named(&b, "Fix café login").unwrap();
        assert_eq!(chains.create_named(&a, "Other"), Err("chain-exists"));
        assert_eq!(chains.create_named("bad", "Name"), Err("chain-id-invalid"));
        assert_eq!(
            chains.create_named(&uuid::Uuid::new_v4().to_string(), "  "),
            Err("chain-name-invalid")
        );
        let restarted = Chains::new(Arc::clone(&h.sessions), store);
        assert_eq!(restarted.list(), chains.list());
        assert!(chains.list().iter().any(|c| c.id == a));
        assert!(chains.list().iter().all(|c| c.name == "Fix café login"));
    }

    #[tokio::test]
    async fn a_create_is_validated_unique_and_published_whole() {
        let (_h, chains) = engine();
        let mut rx = chains.subscribe();
        assert_eq!(chains.create("Auth Rewrite"), Err("chain-slug-invalid"));
        assert_eq!(chains.create("auth-rewrite"), Ok(()));
        assert_eq!(chains.create("auth-rewrite"), Err("chain-exists"));
        let changes = drain(&mut rx);
        assert_eq!(changes.len(), 1, "a refusal publishes nothing");
        let ChainChange::Upsert(chain) = &changes[0] else {
            panic!("{changes:?}")
        };
        assert_eq!(chain.state, ChainState::Active);
        assert!(chain.members.is_empty());
    }

    #[tokio::test]
    async fn retagging_moves_the_item_and_publishes_both_chains() {
        let (_h, chains) = engine();
        chains.create("a").unwrap();
        chains.create("b").unwrap();
        let mut rx = chains.subscribe();
        chains
            .set_member(
                ChainMemberKind::Linear,
                "ENG-1",
                Some("a"),
                Some("Rotate".into()),
                None,
            )
            .unwrap();
        assert_eq!(slugs_of(&drain(&mut rx)), ["a"]);
        chains
            .set_member(ChainMemberKind::Linear, "ENG-1", Some("b"), None, None)
            .unwrap();
        let changes = drain(&mut rx);
        assert_eq!(slugs_of(&changes), ["b", "a"]);
        assert_eq!(
            chains.chain_of(ChainMemberKind::Linear, "ENG-1").as_deref(),
            Some("b")
        );
        let ChainChange::Upsert(left) = &changes[1] else {
            panic!()
        };
        assert!(
            left.members.is_empty(),
            "the old chain is published without it"
        );

        chains
            .set_member(ChainMemberKind::Linear, "ENG-1", None, None, None)
            .unwrap();
        assert_eq!(slugs_of(&drain(&mut rx)), ["b"]);
        assert_eq!(chains.chain_of(ChainMemberKind::Linear, "ENG-1"), None);
        // Clearing an item in no chain is a no-op, not an error.
        chains
            .set_member(ChainMemberKind::Linear, "ENG-1", None, None, None)
            .unwrap();
        assert!(drain(&mut rx).is_empty());
    }

    #[tokio::test]
    async fn a_session_member_must_exist_and_leaves_when_it_is_deleted() {
        let (h, chains) = engine();
        chains.create("a").unwrap();
        assert_eq!(
            chains.set_member(ChainMemberKind::Session, "nope", Some("a"), None, None),
            Err("chain-member-not-found")
        );
        assert_eq!(
            chains.set_member(ChainMemberKind::Beads, "x-1", Some("missing"), None, None),
            Err("chain-not-found")
        );
        let id = spawn(&h);
        chains
            .set_member(ChainMemberKind::Session, &id, Some("a"), None, None)
            .unwrap();
        let mut rx = chains.subscribe();
        chains.forget_session(&id);
        assert_eq!(slugs_of(&drain(&mut rx)), ["a"]);
        assert!(chains.list()[0].members.is_empty());
        let _ = h.sessions.kill(&id);
    }

    fn session(h: &crate::serve::CoreHandles) -> String {
        h.sessions
            .create(CreateRequest {
                provider: ProviderId::Claude,
                cwd: "/tmp".into(),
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
            .expect("create")
            .id
    }

    #[tokio::test]
    async fn a_new_item_inherits_its_parents_chain_once_and_never_moves() {
        let (h, chains) = engine();
        chains.create("a").unwrap();
        chains.create("b").unwrap();
        let oracle = session(&h);
        let child = session(&h);
        let loner = session(&h);
        chains
            .set_member(ChainMemberKind::Session, &oracle, Some("a"), None, None)
            .unwrap();
        let mut rx = chains.subscribe();

        assert_eq!(
            chains.inherit(&oracle, ChainMemberKind::Session, &child, None, None),
            Some("a".into())
        );
        assert_eq!(slugs_of(&drain(&mut rx)), ["a"]);
        assert_eq!(
            chains.chain_of(ChainMemberKind::Session, &child).as_deref(),
            Some("a")
        );

        // A PR tracked from a chained session joins with the caller's snapshot.
        assert_eq!(
            chains.inherit(
                &child,
                ChainMemberKind::TrackedPr,
                "/r#1",
                Some("Fix it".into()),
                Some("https://example.invalid/1".into()),
            ),
            Some("a".into())
        );
        let pr = chains.list()[0]
            .members
            .iter()
            .find(|m| m.kind == ChainMemberKind::TrackedPr)
            .cloned()
            .expect("the PR is a member");
        assert_eq!(pr.title.as_deref(), Some("Fix it"));
        drain(&mut rx);

        // Overridden afterwards, and a second inherit does not drag it back.
        chains
            .set_member(ChainMemberKind::TrackedPr, "/r#1", Some("b"), None, None)
            .unwrap();
        drain(&mut rx);
        assert_eq!(
            chains.inherit(&oracle, ChainMemberKind::TrackedPr, "/r#1", None, None),
            None
        );
        assert!(drain(&mut rx).is_empty(), "a no-op publishes nothing");
        assert_eq!(
            chains
                .chain_of(ChainMemberKind::TrackedPr, "/r#1")
                .as_deref(),
            Some("b")
        );

        // A parent in no chain, or one this daemon never heard of, tags nothing.
        assert_eq!(
            chains.inherit(&loner, ChainMemberKind::TrackedPr, "/r#2", None, None),
            None
        );
        assert_eq!(
            chains.inherit("nope", ChainMemberKind::TrackedPr, "/r#2", None, None),
            None
        );
        // Nor does a session member that does not exist.
        assert_eq!(
            chains.inherit(&oracle, ChainMemberKind::Session, "ghost", None, None),
            None
        );
        assert!(drain(&mut rx).is_empty());
        for id in [oracle, child, loner] {
            let _ = h.sessions.kill(&id);
        }
    }

    #[tokio::test]
    async fn a_session_dispatched_from_an_unchained_session_starts_a_chain() {
        let (h, chains) = engine();
        let oracle = session(&h);
        let title = h.sessions.meta(&oracle).unwrap().title;
        let base = "existing-chain".to_string();
        // An unrelated existing chain cannot collide with the generated identity.
        chains.create(&base).unwrap();
        let first = session(&h);
        let second = session(&h);
        let mut rx = chains.subscribe();

        let slug = chains
            .inherit(&oracle, ChainMemberKind::Session, &first, None, None)
            .expect("a chain is started");
        assert!(uuid::Uuid::parse_str(&slug).is_ok());
        assert_eq!(slugs_of(&drain(&mut rx)), [slug.clone()]);
        let chain = chains.list().into_iter().find(|c| c.slug == slug).unwrap();
        assert_eq!(chain.state, ChainState::Active);
        assert_eq!(chain.name, title);
        assert_eq!(chain.id, slug);
        let ids: Vec<_> = chain.members.iter().map(|m| m.ref_id.as_str()).collect();
        assert_eq!(
            ids,
            [oracle.as_str(), first.as_str()],
            "the source, then the dispatch"
        );

        // The next dispatch from it joins that chain rather than starting another.
        assert_eq!(
            chains.inherit(&oracle, ChainMemberKind::Session, &second, None, None),
            Some(slug.clone())
        );
        assert_eq!(chains.list().len(), 2);

        // A source this daemon does not know starts nothing, and a PR never does.
        let loner = session(&h);
        let orphan = session(&h);
        assert_eq!(
            chains.inherit("nope", ChainMemberKind::Session, &orphan, None, None),
            None
        );
        assert_eq!(
            chains.inherit(&loner, ChainMemberKind::TrackedPr, "/r#9", None, None),
            None
        );
        assert_eq!(chains.list().len(), 2);
        for id in [oracle, first, second, loner, orphan] {
            let _ = h.sessions.kill(&id);
        }
    }

    #[tokio::test]
    async fn a_goal_orchestrator_links_the_epic_it_created_once() {
        // juancode-hd99.8: only the orchestrator, only its own chain, retries are
        // no-ops and a different epic never overwrites the first.
        let (h, chains) = engine();
        let orch = session(&h);
        let worker = session(&h);
        let seeded = session(&h);
        chains.chain_dispatch(&orch, None, Some("orchestrator"), None, None);
        chains.chain_dispatch(&worker, Some(&orch), Some("implementer"), None, None);
        chains.chain_dispatch(
            &seeded,
            None,
            Some("orchestrator"),
            Some("juancode-gxoe"),
            None,
        );
        let slug = chains.chain_of(ChainMemberKind::Session, &orch).unwrap();
        let epic_of = |slug: &str| {
            chains
                .list()
                .into_iter()
                .find(|c| c.slug == slug)
                .unwrap()
                .epic
        };

        assert_eq!(
            chains.set_epic_for_session(&worker, "juancode-new"),
            Err("chain-epic-not-orchestrator")
        );
        assert_eq!(
            chains.set_epic_for_session(&orch, "bad id"),
            Err("chain-epic-invalid")
        );
        assert_eq!(
            chains.set_epic_for_session("nobody", "juancode-new"),
            Err("chain-not-found")
        );
        assert_eq!(epic_of(&slug), None);

        assert_eq!(
            chains
                .set_epic_for_session(&orch, "juancode-new")
                .as_deref(),
            Ok(slug.as_str())
        );
        assert_eq!(
            chains
                .set_epic_for_session(&orch, " juancode-new ")
                .as_deref(),
            Ok(slug.as_str())
        );
        assert_eq!(
            chains.set_epic_for_session(&orch, "juancode-other"),
            Err("chain-epic-conflict")
        );
        assert_eq!(epic_of(&slug).as_deref(), Some("juancode-new"));

        let seeded_slug = chains.chain_of(ChainMemberKind::Session, &seeded).unwrap();
        assert_eq!(
            chains.set_epic_for_session(&seeded, "juancode-new"),
            Err("chain-epic-conflict")
        );
        assert_eq!(epic_of(&seeded_slug).as_deref(), Some("juancode-gxoe"));
        for id in [orch, worker, seeded] {
            let _ = h.sessions.kill(&id);
        }
    }

    #[tokio::test]
    async fn a_start_loop_orchestrator_chain_carries_its_epic() {
        let (h, chains) = engine();
        let looped = session(&h);
        let plain = session(&h);
        chains.chain_dispatch(
            &looped,
            None,
            Some("orchestrator"),
            Some("juancode-gxoe"),
            None,
        );
        chains.chain_dispatch(&plain, None, Some("orchestrator"), None, None);
        let epic_of = |id: &str| {
            let slug = chains.chain_of(ChainMemberKind::Session, id).unwrap();
            chains
                .list()
                .into_iter()
                .find(|c| c.slug == slug)
                .unwrap()
                .epic
        };
        assert_eq!(epic_of(&looped).as_deref(), Some("juancode-gxoe"));
        assert_eq!(epic_of(&plain), None);
        let frame = serde_json::to_value(chains.list()).unwrap();
        assert!(frame
            .as_array()
            .unwrap()
            .iter()
            .any(|c| c["epic"] == "juancode-gxoe"));
        assert!(frame
            .as_array()
            .unwrap()
            .iter()
            .any(|c| c.get("epic").is_none()));
        for id in [looped, plain] {
            let _ = h.sessions.kill(&id);
        }
    }

    #[tokio::test]
    async fn session_members_keep_their_dispatch_ticket_across_rollover_and_retags() {
        let (h, chains) = engine();
        let orch = session(&h);
        let impl_one = session(&h);
        let successor = session(&h);
        let manual = session(&h);
        chains.chain_dispatch(
            &orch,
            None,
            Some("orchestrator"),
            Some("juancode-gxoe"),
            Some("juancode-gxoe"),
        );
        chains.chain_dispatch(
            &impl_one,
            Some(&orch),
            Some("implementer"),
            None,
            Some("juancode-gxoe.1"),
        );
        chains.succeed(&successor, &impl_one);
        let slug = chains.chain_of(ChainMemberKind::Session, &orch).unwrap();
        let member_ticket = |id: &str| {
            chains
                .list()
                .into_iter()
                .flat_map(|c| c.members)
                .find(|m| m.kind == ChainMemberKind::Session && m.ref_id == id)
                .and_then(|m| m.ticket)
        };
        assert_eq!(
            member_ticket(&orch),
            None,
            "orchestrator carries epic, not a child ticket"
        );
        assert_eq!(member_ticket(&impl_one).as_deref(), Some("juancode-gxoe.1"));
        assert_eq!(
            member_ticket(&successor).as_deref(),
            Some("juancode-gxoe.1"),
            "rollover successor inherits the predecessor's ticket"
        );

        chains
            .set_member_reporting(
                ChainMemberKind::Session,
                &manual,
                Some(&slug),
                None,
                None,
                None,
                Some("juancode-gxoe.2".into()),
            )
            .unwrap();
        assert_eq!(member_ticket(&manual).as_deref(), Some("juancode-gxoe.2"));
        // Re-tagging into another chain without naming ticket keeps the recorded ticket.
        chains.create("other").unwrap();
        chains
            .set_member(ChainMemberKind::Session, &manual, Some("other"), None, None)
            .unwrap();
        assert_eq!(member_ticket(&manual).as_deref(), Some("juancode-gxoe.2"));
        // Non-session members ignore ticket.
        chains
            .set_member_reporting(
                ChainMemberKind::Beads,
                "juancode-gxoe.2",
                Some("other"),
                None,
                None,
                None,
                Some("ignored".into()),
            )
            .unwrap();
        let beads_ticket = chains
            .list()
            .into_iter()
            .flat_map(|c| c.members)
            .find(|m| m.kind == ChainMemberKind::Beads && m.ref_id == "juancode-gxoe.2")
            .and_then(|m| m.ticket);
        assert_eq!(beads_ticket, None);
        for id in [orch, impl_one, successor, manual] {
            let _ = h.sessions.kill(&id);
        }
    }

    #[tokio::test]
    async fn dispatching_promotes_an_unroled_root_session_to_orchestrator_but_rollover_does_not() {
        let (h, chains) = engine();
        // Case 1: unchained /o session dispatches a child → starts chain with parent as orchestrator.
        let unchained = session(&h);
        let child1 = session(&h);
        chains.chain_dispatch(&child1, Some(&unchained), Some("implementer"), None, None);
        let role_of = |id: &str| {
            chains
                .list()
                .into_iter()
                .flat_map(|c| c.members)
                .find(|m| m.kind == ChainMemberKind::Session && m.ref_id == id)
                .and_then(|m| m.role)
        };
        assert_eq!(role_of(&unchained).as_deref(), Some("orchestrator"));
        assert_eq!(role_of(&child1).as_deref(), Some("implementer"));

        // Case 2: unroled root session already tagged into an empty chain dispatches a child → promoted.
        chains.create("manual-chain").unwrap();
        let prechained = session(&h);
        let child2 = session(&h);
        chains
            .set_member(
                ChainMemberKind::Session,
                &prechained,
                Some("manual-chain"),
                None,
                None,
            )
            .unwrap();
        assert_eq!(role_of(&prechained), None);
        chains.chain_dispatch(&child2, Some(&prechained), Some("planner"), None, None);
        assert_eq!(role_of(&prechained).as_deref(), Some("orchestrator"));
        assert_eq!(role_of(&child2).as_deref(), Some("planner"));

        // Case 3: context rollover of a solo session must not promote it to orchestrator.
        let solo = session(&h);
        let successor = session(&h);
        chains.succeed(&successor, &solo);
        assert_eq!(role_of(&solo), None);
        assert_eq!(role_of(&successor), None);

        for id in [unchained, child1, prechained, child2, solo, successor] {
            let _ = h.sessions.kill(&id);
        }
    }

    #[tokio::test]
    async fn a_sub_orchestrator_gets_a_nested_chain_and_a_parent_never_cycles() {
        let (h, chains) = engine();
        let top = session(&h);
        let worker = session(&h);
        let sub = session(&h);
        let sub_worker = session(&h);
        chains.chain_dispatch(
            &worker,
            Some(&top),
            Some("implementer"),
            Some("ignored"),
            None,
        );
        let parent = chains.chain_of(ChainMemberKind::Session, &top).unwrap();
        let mut rx = chains.subscribe();

        chains.chain_dispatch(
            &sub,
            Some(&top),
            Some("orchestrator"),
            Some("juancode-gxoe"),
            None,
        );
        let child = chains.chain_of(ChainMemberKind::Session, &sub).unwrap();
        assert_ne!(child, parent, "an item is still in one chain: its own");
        assert_eq!(slugs_of(&drain(&mut rx)), std::slice::from_ref(&child));
        let find = |slug: &str| chains.list().into_iter().find(|c| c.slug == slug).unwrap();
        assert_eq!(find(&child).parent.as_deref(), Some(parent.as_str()));
        assert_eq!(find(&child).epic.as_deref(), Some("juancode-gxoe"));
        assert_eq!(
            find(&parent).epic,
            None,
            "only an orchestrator's chain takes an epic"
        );
        assert_eq!(
            find(&child).members[0].role.as_deref(),
            Some("orchestrator")
        );
        // What the sub-orchestrator dispatches joins its chain, not the parent's.
        chains.chain_dispatch(&sub_worker, Some(&sub), Some("tester"), None, None);
        assert_eq!(
            chains.chain_of(ChainMemberKind::Session, &sub_worker),
            Some(child.clone())
        );

        // Cycles are refused, whether direct or through a grandchild.
        assert_eq!(
            chains.set_parent(&parent, Some(&child)),
            Err("chain-parent-cycle")
        );
        assert_eq!(
            chains.set_parent(&child, Some(&child)),
            Err("chain-parent-cycle")
        );
        chains.create("grandchild").unwrap();
        chains.set_parent("grandchild", Some(&child)).unwrap();
        assert_eq!(
            chains.set_parent(&parent, Some("grandchild")),
            Err("chain-parent-cycle")
        );
        assert_eq!(
            chains.set_parent("grandchild", Some("nope")),
            Err("chain-parent-not-found")
        );
        drain(&mut rx);
        chains.set_parent("grandchild", Some(&child)).unwrap();
        assert!(drain(&mut rx).is_empty(), "the parent it has is a no-op");

        // Deleting a parent lifts its children to the top and publishes them.
        chains.delete(&child).unwrap();
        assert_eq!(
            slugs_of(&drain(&mut rx)),
            [format!("-{child}"), "grandchild".to_string()]
        );
        assert_eq!(find("grandchild").parent, None);
        for id in [top, worker, sub, sub_worker] {
            let _ = h.sessions.kill(&id);
        }
    }

    #[tokio::test]
    async fn close_reopen_and_delete_publish_only_what_moved() {
        let (_h, chains) = engine();
        chains.create("a").unwrap();
        chains
            .set_member(ChainMemberKind::Beads, "x-1", Some("a"), None, None)
            .unwrap();
        let mut rx = chains.subscribe();
        chains.close("a").unwrap();
        chains.close("a").unwrap();
        let changes = drain(&mut rx);
        assert_eq!(changes.len(), 1, "closing a closed chain is silent");
        let ChainChange::Upsert(closed) = &changes[0] else {
            panic!()
        };
        assert_eq!(closed.state, ChainState::Inactive);
        assert!(closed.closed_at.is_some());
        assert_eq!(closed.members.len(), 1, "closing keeps the members");

        chains.reopen("a").unwrap();
        let ChainChange::Upsert(open) = &drain(&mut rx)[0] else {
            panic!()
        };
        assert_eq!((open.state, open.closed_at), (ChainState::Active, None));

        assert_eq!(chains.close("missing"), Err("chain-not-found"));
        chains.delete("a").unwrap();
        assert_eq!(slugs_of(&drain(&mut rx)), ["-a"]);
        assert_eq!(chains.delete("a"), Err("chain-not-found"));
        assert_eq!(chains.chain_of(ChainMemberKind::Beads, "x-1"), None);
        // The slug is free again once the chain is gone.
        chains.create("a").unwrap();
    }

    #[tokio::test]
    async fn the_book_is_reloaded_from_the_store_on_restart() {
        let (h, _) = engine();
        let store = Arc::new(SqliteStore::in_memory().unwrap());
        let first = Chains::new(Arc::clone(&h.sessions), store.clone());
        first.create("a").unwrap();
        first
            .set_member(ChainMemberKind::TrackedPr, "/r#1", Some("a"), None, None)
            .unwrap();
        let second = Chains::new(Arc::clone(&h.sessions), store);
        assert_eq!(second.list(), first.list());
    }

    #[tokio::test]
    async fn a_rename_outlives_a_restart_and_keeps_the_slug() {
        let (h, _) = engine();
        let store = Arc::new(SqliteStore::in_memory().unwrap());
        let first = Chains::new(Arc::clone(&h.sessions), store.clone());
        first
            .create_named("0b8f6c1e-5d1a-4c3e-9b7a-2f4e6d8c0a11", "Old name")
            .unwrap();
        first
            .rename("0b8f6c1e-5d1a-4c3e-9b7a-2f4e6d8c0a11", "  Auth rewrite  ")
            .unwrap();
        assert_eq!(
            first.rename("0b8f6c1e-5d1a-4c3e-9b7a-2f4e6d8c0a11", "   "),
            Err("chain-name-invalid")
        );
        assert_eq!(
            first.rename("0b8f6c1e-5d1a-4c3e-9b7a-2f4e6d8c0a11", &"x".repeat(201)),
            Err("chain-name-invalid")
        );
        assert_eq!(first.rename("nope", "x"), Err("chain-not-found"));
        let second = Chains::new(Arc::clone(&h.sessions), store);
        let chain = second
            .list()
            .into_iter()
            .find(|c| c.slug == "0b8f6c1e-5d1a-4c3e-9b7a-2f4e6d8c0a11")
            .unwrap();
        assert_eq!(chain.name, "Auth rewrite");
    }

    #[tokio::test]
    async fn a_ticket_reported_done_closes_the_chain_when_it_was_the_last_one_open() {
        let (_h, chains) = engine();
        chains.create("a").unwrap();
        report(&chains, "x-1", "a", None);
        report(&chains, "x-2", "a", None);
        let added = chains.list()[0].members[0].added_at;

        report(&chains, "x-1", "a", Some(true));
        assert_eq!(state(&chains, "a"), ChainState::Active, "x-2 is still open");
        let member = &chains.list()[0].members[0];
        assert!(member.done);
        assert_eq!(
            (member.ref_id.as_str(), member.added_at),
            ("x-1", added),
            "a report is not a re-join"
        );

        // A re-tag that says nothing about done keeps the report it already has.
        report(&chains, "x-1", "a", None);
        assert!(chains.list()[0].members[0].done);

        let mut rx = chains.subscribe();
        report(&chains, "x-2", "a", Some(true));
        let closed = chains.list()[0].clone();
        assert_eq!(closed.state, ChainState::Inactive);
        assert!(closed.closed_at.is_some());
        assert_eq!(closed.members.len(), 2, "closing keeps the members");
        let changes = drain(&mut rx);
        assert_eq!(
            changes.last(),
            Some(&ChainChange::Upsert(closed)),
            "the close is published like a manual one"
        );
    }

    #[tokio::test]
    async fn only_a_member_finishing_closes_a_chain_never_a_join_or_a_reopen() {
        let (_h, chains) = engine();
        chains.create("a").unwrap();
        chains.member_finished(ChainMemberKind::Beads, "nothing");
        assert_eq!(
            state(&chains, "a"),
            ChainState::Active,
            "an empty chain stays open"
        );

        // Tagging work that is already finished is not that work finishing.
        report(&chains, "x-1", "a", Some(true));
        assert_eq!(state(&chains, "a"), ChainState::Active);

        report(&chains, "x-2", "a", None);
        report(&chains, "x-2", "a", Some(true));
        assert_eq!(state(&chains, "a"), ChainState::Inactive);

        // Reopened by hand, it stays open while nothing in it finishes again — even a
        // report that repeats what is already known is not a member finishing.
        chains.reopen("a").unwrap();
        report(&chains, "x-2", "a", Some(true));
        assert_eq!(state(&chains, "a"), ChainState::Active);

        // A member going live again does not reopen a closed chain, either.
        chains.close("a").unwrap();
        report(&chains, "x-2", "a", Some(false));
        assert_eq!(state(&chains, "a"), ChainState::Inactive);
        assert!(!chains.list()[0].members[1].done);
    }

    #[tokio::test]
    async fn done_is_only_kept_for_the_kinds_a_client_reports() {
        let (_h, chains) = engine();
        chains.create("a").unwrap();
        chains
            .set_member_reporting(
                ChainMemberKind::TrackedPr,
                "/r#1",
                Some("a"),
                None,
                None,
                Some(true),
                None,
            )
            .unwrap();
        assert!(!chains.list()[0].members[0].done);
        assert_eq!(state(&chains, "a"), ChainState::Active);
    }

    #[tokio::test]
    async fn a_pr_leaving_the_watch_list_finishes_it() {
        let (_h, chains) = engine();
        chains.create("a").unwrap();
        chains
            .set_member(ChainMemberKind::TrackedPr, "/r#1", Some("a"), None, None)
            .unwrap();
        chains
            .set_member(ChainMemberKind::TrackedPr, "/r#2", Some("a"), None, None)
            .unwrap();
        let watched = |keys: &[&str]| keys.iter().map(|k| k.to_string()).collect();

        // Without a watch list, a PR's state is unknown and so not finished.
        chains.member_finished(ChainMemberKind::TrackedPr, "/r#1");
        assert_eq!(state(&chains, "a"), ChainState::Active);

        // The first list is a baseline: /r#2 is missing from it, but that is old news.
        chains.prs_changed(watched(&["/r#1", "/other#9"]));
        assert_eq!(state(&chains, "a"), ChainState::Active);
        chains.prs_changed(watched(&["/other#9"]));
        assert_eq!(state(&chains, "a"), ChainState::Inactive);
    }

    #[tokio::test]
    async fn a_session_exiting_or_being_archived_finishes_it_but_sleeping_does_not() {
        let (h, chains) = engine();
        let _sweep = chains.spawn_session_sweep();
        chains.create("exits").unwrap();
        chains.create("archived").unwrap();
        chains.create("sleeps").unwrap();
        let (exits, archived, sleeps) = (spawn(&h), spawn(&h), spawn(&h));
        for (id, slug) in [
            (&exits, "exits"),
            (&archived, "archived"),
            (&sleeps, "sleeps"),
        ] {
            chains
                .set_member(ChainMemberKind::Session, id, Some(slug), None, None)
                .unwrap();
        }

        h.sessions.kill(&exits).unwrap();
        settles_to(&chains, "exits", ChainState::Inactive).await;

        h.sessions.set_meta(&archived, None, Some(true)).unwrap();
        settles_to(&chains, "archived", ChainState::Inactive).await;

        // Put to sleep by the reaper: exited, but waiting to be woken.
        h.sessions.sleep(&sleeps).unwrap();
        let deadline = tokio::time::Instant::now() + std::time::Duration::from_secs(10);
        while h.sessions.is_running(&sleeps) {
            assert!(tokio::time::Instant::now() < deadline, "never slept");
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        tokio::time::sleep(std::time::Duration::from_millis(200)).await;
        assert_eq!(state(&chains, "sleeps"), ChainState::Active);

        let _ = h.sessions.kill(&archived);
        let _ = h.sessions.kill(&sleeps);
    }

    #[tokio::test]
    async fn a_deleted_session_that_was_the_last_one_open_closes_its_chain() {
        let (h, chains) = engine();
        chains.create("a").unwrap();
        report(&chains, "x-1", "a", None);
        let id = spawn(&h);
        chains
            .set_member(ChainMemberKind::Session, &id, Some("a"), None, None)
            .unwrap();
        report(&chains, "x-1", "a", Some(true));
        assert_eq!(
            state(&chains, "a"),
            ChainState::Active,
            "the session is running"
        );
        chains.forget_session(&id);
        let chain = chains.list()[0].clone();
        assert_eq!(chain.state, ChainState::Inactive);
        assert_eq!(chain.members.len(), 1);
        let _ = h.sessions.kill(&id);
    }

    #[tokio::test]
    async fn an_idle_chain_closes_after_the_threshold_and_its_activity_reopens_it() {
        let (h, chains) = engine();
        chains.create("a").unwrap();
        chains.create("b").unwrap();
        let id = spawn(&h);
        chains
            .set_member(ChainMemberKind::Session, &id, Some("a"), None, None)
            .unwrap();
        let start = now_ms();
        // A just-spawned session may still be busy; the rule must not care about "b".
        chains.close_idle(start + IDLE_CLOSE_MS - 60_000);
        assert_eq!(
            state(&chains, "a"),
            ChainState::Active,
            "not idle long enough"
        );

        chains.session_active(&id, start + 60_000);
        chains.close_idle(start + IDLE_CLOSE_MS + 30_000);
        assert_eq!(state(&chains, "b"), ChainState::Inactive, "b was idle");
        assert_eq!(
            state(&chains, "a"),
            ChainState::Active,
            "a's activity moved its clock"
        );

        // Session activity is the one read live: wait for the spawn to settle to idle.
        let deadline = tokio::time::Instant::now() + std::time::Duration::from_secs(10);
        while h.sessions.activity(&id) != Some(SessionActivity::Idle)
            && tokio::time::Instant::now() < deadline
        {
            tokio::time::sleep(std::time::Duration::from_millis(50)).await;
        }
        assert_eq!(h.sessions.activity(&id), Some(SessionActivity::Idle));
        chains.close_idle(start + 2 * IDLE_CLOSE_MS);
        assert_eq!(state(&chains, "a"), ChainState::Inactive);
        chains.session_active(&id, start + 2 * IDLE_CLOSE_MS + 1);
        assert_eq!(
            state(&chains, "a"),
            ChainState::Active,
            "activity reopens it"
        );

        // A chain closed by hand is not reopened by activity.
        chains.close("a").unwrap();
        chains.session_active(&id, start + 3 * IDLE_CLOSE_MS);
        assert_eq!(state(&chains, "a"), ChainState::Inactive);
        // And a manual reopen counts as activity.
        chains.reopen("b").unwrap();
        chains.close_idle(now_ms() + IDLE_CLOSE_MS - 60_000);
        assert_eq!(state(&chains, "b"), ChainState::Active);
        let _ = h.sessions.kill(&id);
    }
}
