//! Shared attention state. Only lifecycle evidence creates items; terminal text is
//! never interpreted as an approval contract. Full snapshots are replacement values.
use juancoded_core::chain::{ChainMember, ChainMemberKind};
use juancoded_core::model::{now_ms, SessionActivity, SessionMeta};
use juancoded_persistence::chain_store::ChainStore;
use juancoded_persistence::SessionStore;
use juancoded_state::{registry::SessionEvent, SessionsApi};
use juancoded_vt::program_status::ProgramStatusRecord;
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use tokio::sync::broadcast::{error::TryRecvError, Receiver};

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct SavedSessionResult {
    pub session: SessionMeta,
    pub chain_id: Option<String>,
    pub chain_name: Option<String>,
    pub role: Option<String>,
    /// Association snapshot at completion; never reconstructed from a later chain.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ticket: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub epic: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub chain_parent: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub chain_members: Option<Vec<ChainMember>>,
    pub messages: Vec<serde_json::Value>,
    pub output: String,
    pub closed_at: Option<i64>,
}

/// Only orchestrators leave the owner an unread result (juancode-6onq): a session
/// dispatched with role orchestrator, or an unroled, parentless chain root that dispatched
/// children. Children report to their orchestrator; solo sessions are left out too.
/// Raw pty bytes rendered through a VT grid: escapes, redraws and spinners resolve to
/// the text they left on screen.
fn render_plain(raw: &str) -> String {
    let mut model =
        juancoded_vt::TerminalModel::new(200, 50, crate::reads::DEFAULT_SCREEN_SCROLLBACK_ROWS);
    model.feed(raw.as_bytes());
    model
        .peek(crate::reads::DEFAULT_SCREEN_SCROLLBACK_ROWS)
        .text()
}

/// The user and assistant messages recorded for a session, oldest first.
fn transcript_messages(
    store: &dyn SessionStore,
    id: &str,
) -> anyhow::Result<Vec<crate::reads::ChatMessage>> {
    let records = store
        .transcript(id, 0)?
        .into_iter()
        .filter_map(|r| serde_json::from_str(&r.json).ok())
        .collect::<Vec<_>>();
    Ok(crate::reads::chat(&records)
        .into_iter()
        .filter(|m| matches!(m.role, "user" | "assistant"))
        .collect())
}

/// A result saved before its transcript existed: fill it from the records now there,
/// else render the raw pty bytes older builds stored as its output (juancode-7ihx.1).
fn heal(result: &mut SavedSessionResult, store: &dyn SessionStore) -> anyhow::Result<()> {
    if !result.messages.is_empty() {
        return Ok(());
    }
    let messages = transcript_messages(store, &result.session.id)?;
    if let Some(reply) = messages.iter().rev().find(|m| m.role == "assistant") {
        result.output = reply.text.clone();
        result.messages = messages
            .iter()
            .map(serde_json::to_value)
            .collect::<Result<_, _>>()?;
    } else if result.output.contains('\x1b') {
        result.output = render_plain(&result.output);
    }
    Ok(())
}

// Every live snapshot carries the whole book, so saved results are bounded (juancode-c2a7.1).
const UNREAD_OUTPUT_BYTES: usize = 32 * 1024;
const UNREAD_MESSAGE_BYTES: usize = 8 * 1024;
const UNREAD_MESSAGES_BYTES: usize = 64 * 1024;
const READ_OUTPUT_BYTES: usize = 1024;
const READ_RESULTS_KEPT: usize = 100;

/// Keeps the tail within `max` bytes, marker included, so a second pass is a no-op.
fn keep_tail(text: &mut String, max: usize) {
    const MARK: &str = "…";
    if text.len() <= max {
        return;
    }
    let mut start = text.len() - (max - MARK.len());
    while !text.is_char_boundary(start) {
        start += 1;
    }
    *text = format!("{MARK}{}", &text[start..]);
}

/// A session's newest unread result keeps a bounded tail of its transcript, its older ones
/// only their own reply: every turn saves a result, and 68 MB of overlapping tails broke the
/// client's socket. Read ones keep a short preview, and only the newest READ_RESULTS_KEPT
/// of them survive. Idempotent.
fn bound(items: &mut Vec<AttentionItem>) {
    let mut read: Vec<(i64, String)> = Vec::new();
    let mut newest_seen: HashSet<String> = HashSet::new();
    // Items are appended as they open, so the reverse is newest first.
    for item in items.iter_mut().rev() {
        let Some(result) = &mut item.result else {
            continue;
        };
        if item.acknowledged {
            result.messages.clear();
            keep_tail(&mut result.output, READ_OUTPUT_BYTES);
            read.push((item.created_at, item.id.clone()));
            continue;
        }
        keep_tail(&mut result.output, UNREAD_OUTPUT_BYTES);
        if !newest_seen.insert(item.session_id.clone()) && result.messages.len() > 1 {
            // Never emptied: `heal` would refill it with the session's latest reply.
            let reply = result
                .messages
                .iter()
                .rposition(|m| m["role"] == "assistant")
                .unwrap_or(result.messages.len() - 1);
            result.messages = vec![result.messages.swap_remove(reply)];
        }
        let mut total = 0;
        let mut kept = 0;
        for message in result.messages.iter_mut().rev() {
            if let Some(serde_json::Value::String(text)) = message.get_mut("text") {
                keep_tail(text, UNREAD_MESSAGE_BYTES);
                total += text.len();
            }
            if kept > 0 && total > UNREAD_MESSAGES_BYTES {
                break;
            }
            kept += 1;
        }
        let drop = result.messages.len() - kept;
        result.messages.drain(..drop);
    }
    if read.len() > READ_RESULTS_KEPT {
        read.sort_unstable_by(|a, b| b.cmp(a));
        let gone: HashSet<String> = read.drain(READ_RESULTS_KEPT..).map(|(_, id)| id).collect();
        items.retain(|i| !gone.contains(&i.id));
    }
}

fn owner_reads(role: Option<&str>, session: &SessionMeta, dispatched_children: bool) -> bool {
    match role {
        Some(role) => role == "orchestrator",
        None => session.parent_session_id.is_none() && dispatched_children,
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct AttentionItem {
    pub id: String,
    pub session_id: String,
    pub kind: AttentionKind,
    pub created_at: i64,
    pub updated_at: i64,
    pub acknowledged: bool,
    pub resolved: bool,
    /// Absent for agent lifecycle evidence; program text never supplies this field.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub result: Option<SavedSessionResult>,
}
#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq, Hash)]
#[serde(rename_all = "lowercase")]
pub enum AttentionKind {
    Waiting,
    Error,
    Completion,
}

fn is_active_meta(meta: &SessionMeta) -> bool {
    meta.status == juancoded_core::model::SessionStatus::Running && !meta.dormant && !meta.archived
}

struct Book {
    dirty: bool,
    items: Vec<AttentionItem>,
    states: HashMap<String, SessionActivity>,
    active: HashSet<String>,
    program: HashMap<String, HashSet<AttentionKind>>,
    events: Receiver<SessionEvent>,
}
pub struct Attention {
    sessions: Arc<dyn SessionsApi>,
    store: Arc<dyn SessionStore>,
    book: Mutex<Book>,
    chains: Option<Arc<dyn ChainStore>>,
    /// Bumped on every saved change, so subscribers skip unchanged snapshots cheaply.
    revision: AtomicU64,
}
impl Attention {
    pub fn new(
        sessions: Arc<dyn SessionsApi>,
        store: Arc<dyn SessionStore>,
    ) -> anyhow::Result<Arc<Self>> {
        Self::with_results(sessions, store, None)
    }
    pub fn with_results(
        sessions: Arc<dyn SessionsApi>,
        store: Arc<dyn SessionStore>,
        chains: Option<Arc<dyn ChainStore>>,
    ) -> anyhow::Result<Arc<Self>> {
        let events = sessions.subscribe();
        let mut items: Vec<AttentionItem> = serde_json::from_str(&store.attention()?)?;
        // Results saved before juancode-6onq (only orchestrators keep unread results).
        for item in &mut items {
            if item.result.as_ref().is_some_and(|r| {
                !owner_reads(
                    r.role.as_deref(),
                    &r.session,
                    r.chain_id.is_some() && r.role.is_none(),
                )
            }) {
                item.result = None;
            }
            // A read result keeps only its preview; healing would refill the transcript.
            if let Some(result) = item.result.as_mut().filter(|_| !item.acknowledged) {
                heal(result, store.as_ref())?;
            }
        }
        bound(&mut items);
        let mut book = Book {
            dirty: false,
            items,
            states: HashMap::new(),
            active: HashSet::new(),
            program: HashMap::new(),
            events,
        };
        book.reconcile(sessions.as_ref(), true);
        store.save_attention(&serde_json::to_string(&book.items)?)?;
        Ok(Arc::new(Self {
            sessions,
            store,
            book: Mutex::new(book),
            chains,
            revision: AtomicU64::new(0),
        }))
    }
    // Drain while holding the same lock as acknowledgements. A delayed activity
    // cannot restore an item behind a successful acknowledgement.
    fn refresh(&self, book: &mut Book) -> anyhow::Result<()> {
        // Taken only once an event can change the book: pty output and grid moves cannot.
        let mut before: Option<Vec<AttentionItem>> = None;
        loop {
            let event = book.events.try_recv();
            if !matches!(
                event,
                Ok(SessionEvent::Output { .. }
                    | SessionEvent::GridChange { .. }
                    | SessionEvent::QueueChanged { .. })
                    | Err(TryRecvError::Empty | TryRecvError::Closed)
            ) && before.is_none()
            {
                before = Some(book.items.clone());
            }
            match event {
                Ok(SessionEvent::ProgramStatusChanged { session_id, .. })
                    if self
                        .sessions
                        .meta(&session_id)
                        .is_none_or(|m| m.archived || m.dormant) =>
                {
                    book.program_status(&session_id, &[], false);
                }
                Ok(event) => {
                    let refresh = match &event {
                        SessionEvent::Activity {
                            session_id,
                            state: SessionActivity::Idle,
                            notify: true,
                            ..
                        }
                        | SessionEvent::ToolRecords { session_id, .. } => Some(session_id.clone()),
                        _ => None,
                    };
                    book.apply(event);
                    if let Some(id) = &refresh {
                        for item in book.items.iter_mut().filter(|i| !i.acknowledged) {
                            if let Some(result) =
                                item.result.as_mut().filter(|r| r.session.id == *id)
                            {
                                heal(result, self.store.as_ref())?;
                            }
                        }
                    }
                    if let Some(id) = refresh {
                        self.capture_result(book, &id)?;
                    }
                }
                Err(TryRecvError::Lagged(_)) => book.reconcile(self.sessions.as_ref(), false),
                Err(_) => break,
            }
        }
        if let Some(before) = before {
            bound(&mut book.items);
            book.dirty |= book.items != before;
        }
        if book.dirty {
            self.save(book)?;
        }
        book.dirty = false;
        Ok(())
    }
    fn save(&self, book: &Book) -> anyhow::Result<()> {
        self.store
            .save_attention(&serde_json::to_string(&book.items)?)?;
        self.revision.fetch_add(1, Ordering::Release);
        Ok(())
    }
    /// Changes whenever the book does; read it before `list` so no change is missed.
    pub fn revision(&self) -> u64 {
        self.revision.load(Ordering::Acquire)
    }
    /// Drain pending events without copying the book.
    pub fn poll(&self) -> anyhow::Result<()> {
        let mut book = self.book.lock().unwrap_or_else(|e| e.into_inner());
        self.refresh(&mut book)
    }
    // Transcript polling can follow the idle edge; ToolRecords refreshes that same result.
    fn capture_result(&self, book: &mut Book, id: &str) -> anyhow::Result<()> {
        if book.states.get(id) != Some(&SessionActivity::Idle) {
            return Ok(());
        }
        let Some(item) = book.items.iter_mut().rev().find(|i| {
            i.session_id == id
                && i.kind == AttentionKind::Completion
                && !i.resolved
                && i.source.is_none()
        }) else {
            return Ok(());
        };
        let Some(session) = self.sessions.meta(id) else {
            return Ok(());
        };
        if session.kind == juancoded_core::model::SessionKind::Editor {
            return Ok(());
        }
        let messages = transcript_messages(self.store.as_ref(), id)?;
        // No reply recorded yet: the rendered screen, never the raw pty byte ring.
        let output = messages
            .iter()
            .rev()
            .find(|m| m.role == "assistant")
            .map(|m| m.text.clone())
            .or_else(|| {
                self.sessions
                    .screen_peek(id, crate::reads::DEFAULT_SCREEN_SCROLLBACK_ROWS)
                    .map(|p| p.text())
            })
            .or_else(|| self.sessions.scrollback(id).map(|raw| render_plain(&raw)))
            .unwrap_or_default();
        if let Some(result) = &mut item.result {
            if !messages.is_empty() {
                result.messages = messages
                    .iter()
                    .map(serde_json::to_value)
                    .collect::<Result<_, _>>()?;
                result.output = output;
            }
        } else {
            let chain = self
                .chains
                .as_ref()
                .map(|s| s.chains())
                .transpose()?
                .unwrap_or_default()
                .into_iter()
                .find(|c| {
                    c.members
                        .iter()
                        .any(|m| m.kind == ChainMemberKind::Session && m.ref_id == id)
                });
            let role = chain
                .as_ref()
                .and_then(|c| {
                    c.members
                        .iter()
                        .find(|m| m.kind == ChainMemberKind::Session && m.ref_id == id)
                })
                .and_then(|m| m.role.clone());
            let dispatched = chain.as_ref().is_some_and(|c| {
                c.members.iter().any(|m| {
                    m.kind == ChainMemberKind::Session
                        && m.ref_id != id
                        && self
                            .sessions
                            .meta(&m.ref_id)
                            .is_some_and(|meta| meta.parent_session_id.as_deref() == Some(id))
                })
            });
            if !owner_reads(role.as_deref(), &session, dispatched) {
                return Ok(());
            }
            item.result = Some(SavedSessionResult {
                session,
                chain_id: chain.as_ref().map(|c| c.id.clone()),
                chain_name: chain.as_ref().map(|c| c.name.clone()),
                ticket: chain.as_ref().and_then(|c| {
                    c.members
                        .iter()
                        .find(|m| m.kind == ChainMemberKind::Session && m.ref_id == id)
                        .and_then(|m| m.ticket.clone())
                }),
                epic: chain.as_ref().and_then(|c| c.epic.clone()),
                chain_parent: chain.as_ref().and_then(|c| c.parent.clone()),
                // Clients older than notes cannot read a member of kind `note`.
                chain_members: chain.as_ref().map(|c| c.without_notes().members),
                role,
                messages: messages
                    .iter()
                    .map(serde_json::to_value)
                    .collect::<Result<_, _>>()?,
                output,
                closed_at: None,
            });
        }
        Ok(())
    }
    /// A delete must not outrun the periodic inbox drain or the final transcript flush.
    pub fn retain_before_close(&self, id: &str) -> anyhow::Result<()> {
        let mut book = self.book.lock().unwrap_or_else(|e| e.into_inner());
        self.refresh(&mut book)?;
        self.capture_result(&mut book, id)?;
        // The CLI id and permissions may have changed since completion.
        if let Some(session) = self.sessions.meta(id) {
            if let Some(result) = book
                .items
                .iter_mut()
                .rev()
                .filter_map(|item| item.result.as_mut())
                .find(|result| result.session.id == id)
            {
                result.session = session;
            }
        }
        bound(&mut book.items);
        self.save(&book)
    }
    pub fn closed_session(&self, id: &str) -> anyhow::Result<Option<SessionMeta>> {
        let mut book = self.book.lock().unwrap_or_else(|e| e.into_inner());
        self.refresh(&mut book)?;
        Ok(book
            .items
            .iter()
            .rev()
            .filter_map(|item| item.result.as_ref())
            .find(|result| result.session.id == id && result.closed_at.is_some())
            .map(|result| result.session.clone()))
    }

    pub fn list(&self) -> anyhow::Result<Vec<AttentionItem>> {
        let mut book = self.book.lock().unwrap_or_else(|e| e.into_inner());
        self.refresh(&mut book)?;
        let mut items = book.items.clone();
        items.sort_by(|a, b| (a.created_at, &a.id).cmp(&(b.created_at, &b.id)));
        Ok(items)
    }
    pub fn acknowledge(&self, id: &str) -> anyhow::Result<()> {
        let mut book = self.book.lock().unwrap_or_else(|e| e.into_inner());
        self.refresh(&mut book)?;
        let mut next = book.items.clone();
        let item = next
            .iter_mut()
            .find(|i| i.id == id)
            .ok_or_else(|| anyhow::anyhow!("attention-not-found"))?;
        if item.acknowledged {
            return Ok(());
        }
        item.acknowledged = true;
        item.updated_at = now_ms();
        bound(&mut next);
        self.store.save_attention(&serde_json::to_string(&next)?)?;
        book.items = next;
        self.revision.fetch_add(1, Ordering::Release);
        Ok(())
    }
    pub fn spawn(self: &Arc<Self>) -> AttentionTask {
        let weak = Arc::downgrade(self);
        // Only a wake-up: the book drains its own receiver. Idle means no ticks (juancode-3rvh.5).
        let mut wake = self.sessions.subscribe();
        AttentionTask(tokio::spawn(async move {
            use tokio::sync::broadcast::error::RecvError;
            loop {
                if let Err(RecvError::Closed) = wake.recv().await {
                    break;
                }
                // Coalesce a burst; the book's own receiver holds every event meanwhile.
                tokio::time::sleep(std::time::Duration::from_millis(40)).await;
                while !matches!(
                    wake.try_recv(),
                    Err(TryRecvError::Empty | TryRecvError::Closed)
                ) {}
                let Some(engine) = weak.upgrade() else { break };
                if let Err(e) = engine.poll() {
                    tracing::warn!("attention update failed: {e:#}");
                }
            }
        }))
    }
}
pub struct AttentionTask(tokio::task::JoinHandle<()>);
impl Drop for AttentionTask {
    fn drop(&mut self) {
        self.0.abort();
    }
}
impl Book {
    fn close_results(&mut self, id: &str) {
        for item in &mut self.items {
            if item.session_id == id {
                if let Some(result) = &mut item.result {
                    result.closed_at.get_or_insert_with(now_ms);
                }
            }
        }
    }

    fn open(&mut self, session: &str, kind: AttentionKind) {
        self.open_source(session, kind, None);
    }
    fn open_source(&mut self, session: &str, kind: AttentionKind, source: Option<&str>) {
        if let Some(item) = self
            .items
            .iter_mut()
            .find(|i| i.session_id == session && i.kind == kind && !i.resolved)
        {
            // Both sources corroborate one item. Agent evidence has presentation
            // precedence, but a later program clear cannot erase that evidence.
            if source.is_none() && item.source.is_some() {
                item.source = None;
                item.updated_at = now_ms();
            }
            return;
        }
        // Transient attention keeps only its latest occurrence; saved output survives new turns.
        self.items
            .retain(|i| i.result.is_some() || i.session_id != session || i.kind != kind);
        let now = now_ms();
        self.items.push(AttentionItem {
            id: uuid::Uuid::new_v4().to_string(),
            session_id: session.into(),
            kind,
            created_at: now,
            updated_at: now,
            acknowledged: false,
            resolved: false,
            source: source.map(str::to_string),
            result: None,
        });
    }
    fn resolve(&mut self, session: &str, kind: AttentionKind) {
        let program_holds = self
            .program
            .get(session)
            .is_some_and(|kinds| kinds.contains(&kind));
        for item in &mut self.items {
            if item.session_id == session && item.kind == kind && !item.resolved {
                if program_holds {
                    if item.source.as_deref() != Some("program") {
                        item.source = Some("program".into());
                        item.updated_at = now_ms();
                    }
                } else {
                    item.resolved = true;
                    item.updated_at = now_ms();
                }
            }
        }
    }
    fn program_status(&mut self, session: &str, records: &[ProgramStatusRecord], fresh: bool) {
        let previous = self.program.get(session).cloned().unwrap_or_default();
        let kinds: HashSet<_> = records
            .iter()
            .filter_map(|r| match r.state.as_str() {
                "blocked" => Some(AttentionKind::Waiting),
                "error" => Some(AttentionKind::Error),
                "done" => Some(AttentionKind::Completion),
                _ => None,
            })
            .collect();
        if kinds.is_empty() {
            self.program.remove(session);
        } else {
            self.program.insert(session.into(), kinds.clone());
        }
        for kind in [
            AttentionKind::Waiting,
            AttentionKind::Error,
            AttentionKind::Completion,
        ] {
            if kinds.contains(&kind) {
                // A genuinely new program result must not disappear behind an older
                // acknowledged agent result. Reconciliation and repeated reports
                // preserve read state; waiting remains actionable regardless of ack.
                if fresh && !previous.contains(&kind) && kind != AttentionKind::Waiting {
                    for item in &mut self.items {
                        if item.session_id == session && item.kind == kind && item.acknowledged {
                            item.resolved = true;
                        }
                    }
                }
                self.open_source(session, kind, Some("program"));
            } else {
                // Clear only evidence owned by the program. Agent completions and
                // waiting states keep their existing lifecycle and acknowledgement.
                for item in &mut self.items {
                    if item.session_id == session
                        && item.kind == kind
                        && !item.resolved
                        && item.source.as_deref() == Some("program")
                    {
                        item.resolved = true;
                        item.updated_at = now_ms();
                    }
                }
            }
        }
    }
    fn reconcile(&mut self, sessions: &dyn SessionsApi, initial: bool) {
        for item in &mut self.items {
            if let Some(result) = &mut item.result {
                if sessions.meta(&item.session_id).is_none_or(|m| {
                    m.status == juancoded_core::model::SessionStatus::Exited
                        || m.dormant
                        || m.archived
                }) {
                    result.closed_at.get_or_insert_with(now_ms);
                }
            }
        }
        self.items.retain(|i| {
            i.result.is_some() || sessions.meta(&i.session_id).is_some_and(|m| !m.archived)
        });
        self.program.clear();
        let was_active = std::mem::take(&mut self.active);
        for id in sessions.ids() {
            let meta = sessions.meta(&id);
            if meta.as_ref().is_some_and(|m| m.archived || m.dormant) {
                self.program_status(&id, &[], false);
                self.resolve(&id, AttentionKind::Waiting);
                continue;
            }
            self.program_status(&id, &sessions.program_status(&id), false);
            let state = sessions.activity(&id).unwrap_or(SessionActivity::Idle);
            self.states.insert(id.clone(), state);
            let active = sessions.is_running(&id) && meta.as_ref().is_some_and(is_active_meta);
            if active {
                self.active.insert(id.clone());
                if state == SessionActivity::Busy {
                    self.resolve(&id, AttentionKind::Error);
                    self.resolve(&id, AttentionKind::Completion);
                } else if !initial && !was_active.contains(&id) {
                    self.resolve(&id, AttentionKind::Completion);
                }
            }
            if sessions.is_running(&id) && state == SessionActivity::WaitingInput {
                self.open(&id, AttentionKind::Waiting);
            } else {
                self.resolve(&id, AttentionKind::Waiting);
            }
        }
    }
    fn apply(&mut self, event: SessionEvent) {
        match event {
            SessionEvent::ProgramStatusChanged {
                session_id,
                records,
            } => {
                self.program_status(&session_id, &records, true);
            }
            SessionEvent::Activity {
                session_id,
                state,
                notify,
                ..
            } => {
                self.active.insert(session_id.clone());
                let previous = self.states.insert(session_id.clone(), state);
                if state == SessionActivity::WaitingInput {
                    self.open(&session_id, AttentionKind::Waiting);
                } else {
                    self.resolve(&session_id, AttentionKind::Waiting);
                }
                if state == SessionActivity::Busy {
                    self.resolve(&session_id, AttentionKind::Error);
                    self.resolve(&session_id, AttentionKind::Completion);
                }
                if state == SessionActivity::Idle
                    && notify
                    && previous != Some(SessionActivity::Idle)
                {
                    self.resolve(&session_id, AttentionKind::Completion);
                    self.open(&session_id, AttentionKind::Completion);
                }
            }
            SessionEvent::Exit {
                session_id,
                exit_code,
            } => {
                self.active.remove(&session_id);
                if let Some(kinds) = self.program.get_mut(&session_id) {
                    kinds.remove(&AttentionKind::Waiting);
                }
                self.resolve(&session_id, AttentionKind::Waiting);
                self.states
                    .insert(session_id.clone(), SessionActivity::Idle);
                self.close_results(&session_id);
                if exit_code.is_some_and(|c| c != 0) {
                    self.open(&session_id, AttentionKind::Error);
                }
            }
            SessionEvent::Deleted { session_id, .. } => {
                self.close_results(&session_id);
                self.items
                    .retain(|i| i.result.is_some() || i.session_id != session_id);
                self.states.remove(&session_id);
                self.active.remove(&session_id);
                self.program.remove(&session_id);
            }
            SessionEvent::Meta { session_id, meta } => {
                if meta.archived || meta.dormant {
                    self.active.remove(&session_id);
                    self.program_status(&session_id, &[], false);
                    if meta.archived {
                        self.close_results(&session_id);
                        self.items
                            .retain(|i| i.result.is_some() || i.session_id != session_id);
                    } else {
                        self.resolve(&session_id, AttentionKind::Waiting);
                    }
                } else if is_active_meta(&meta) {
                    // Only an inactive -> active transition is a reactivation; routine
                    // metadata updates on a running idle session must keep its completion.
                    if self.active.insert(session_id.clone()) {
                        self.resolve(&session_id, AttentionKind::Completion);
                    }
                } else {
                    self.active.remove(&session_id);
                }
            }
            _ => {}
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::testing::FakeChild;
    use juancoded_persistence::SqliteStore;
    fn activity(child: &FakeChild, state: SessionActivity, notify: bool) {
        child.publish(SessionEvent::Activity {
            session_id: "fake".into(),
            state,
            notify,
            changes: None,
            dispatch_id: None,
        });
    }
    fn program(child: &FakeChild, states: &[&str]) {
        child.publish(SessionEvent::ProgramStatusChanged {
            session_id: "fake".into(),
            records: states
                .iter()
                .enumerate()
                .map(|(i, state)| ProgramStatusRecord {
                    id: i.to_string(),
                    state: (*state).into(),
                    kind: None,
                    app: None,
                    title: None,
                    msg: None,
                    progress: None,
                })
                .collect(),
        });
    }
    #[test]
    fn saved_results_are_bounded_and_bounding_is_stable() {
        let session = FakeChild::new(false).meta("fake").unwrap();
        let item = |n: usize, acknowledged: bool| {
            AttentionItem {
            id: format!("r{n}"),
            session_id: "fake".into(),
            kind: AttentionKind::Completion,
            created_at: n as i64,
            updated_at: n as i64,
            acknowledged,
            resolved: true,
            source: None,
            result: Some(SavedSessionResult {
                session: session.clone(),
                chain_id: None,
                chain_name: None,
                role: Some("orchestrator".into()),
                ticket: None,
                epic: None,
                chain_parent: None,
                chain_members: None,
                messages: (0..100)
                    .map(|i| serde_json::json!({"role": "assistant", "text": format!("{i}é").repeat(5000)}))
                    .collect(),
                output: "é".repeat(200_000) + "RESULT",
                closed_at: None,
            }),
        }
        };
        let mut items: Vec<_> = (0..READ_RESULTS_KEPT + 50).map(|n| item(n, true)).collect();
        items.push(item(10_000, false));
        bound(&mut items);
        let bounded = items.clone();
        bound(&mut items);
        assert_eq!(items, bounded, "a second pass must not change anything");
        assert_eq!(items.len(), READ_RESULTS_KEPT + 1);
        assert!(
            !items.iter().any(|i| i.id == "r0"),
            "oldest read results go first"
        );
        let unread = items
            .iter()
            .find(|i| !i.acknowledged)
            .unwrap()
            .result
            .as_ref()
            .unwrap();
        assert!(unread.output.ends_with("RESULT") && unread.output.len() <= UNREAD_OUTPUT_BYTES);
        assert!(!unread.messages.is_empty());
        assert!(unread.messages.last().unwrap()["text"]
            .as_str()
            .unwrap()
            .ends_with("99é"));
        for item in items.iter().filter(|i| i.acknowledged) {
            let result = item.result.as_ref().unwrap();
            assert!(result.messages.is_empty() && result.output.ends_with("RESULT"));
        }
        assert!(serde_json::to_string(&items).unwrap().len() < 1024 * 1024);

        // Many unread turns of one session: only the newest keeps its transcript.
        let mut items: Vec<_> = (0..50).map(|n| item(n, false)).collect();
        bound(&mut items);
        let bounded = items.clone();
        bound(&mut items);
        assert_eq!(items, bounded, "a second pass must not change anything");
        let (newest, older) = items.split_last().unwrap();
        assert!(newest.result.as_ref().unwrap().messages.len() > 1);
        for item in older {
            let result = item.result.as_ref().unwrap();
            assert_eq!(result.messages.len(), 1);
            assert!(result.messages[0]["text"]
                .as_str()
                .unwrap()
                .ends_with("99é"));
            assert!(result.output.ends_with("RESULT"));
        }
    }
    #[tokio::test]
    async fn background_task_drains_on_events_and_sleeps_when_idle() {
        let child = FakeChild::new(false);
        let path = std::env::temp_dir().join(format!("attention-{}.sqlite", uuid::Uuid::new_v4()));
        let store = Arc::new(SqliteStore::open(&path).unwrap());
        let engine = Attention::new(child.api(), store).unwrap();
        let _task = engine.spawn();
        let idle = engine.revision();
        tokio::time::sleep(std::time::Duration::from_millis(200)).await;
        assert_eq!(engine.revision(), idle, "no event, no work");
        activity(&child, SessionActivity::WaitingInput, false);
        for _ in 0..100 {
            if engine.revision() != idle {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(10)).await;
        }
        assert_ne!(
            engine.revision(),
            idle,
            "an event alone must reach the book"
        );
    }
    #[test]
    fn only_orchestrator_results_survive_deletion_restart_and_individual_ack() {
        use juancoded_core::chain::ChainMember;
        use juancoded_persistence::TranscriptRow;
        let path =
            std::env::temp_dir().join(format!("saved-results-{}.sqlite", uuid::Uuid::new_v4()));
        let child = FakeChild::new(false);
        let store = Arc::new(SqliteStore::open(&path).unwrap());
        store.upsert(&child.meta("fake").unwrap()).unwrap();
        let row = |seq, text| TranscriptRow {
            seq,
            json: serde_json::json!({
                "session": "fake", "source": "claude-jsonl", "seq": seq,
                "kind": "assistant", "text": text
            })
            .to_string(),
        };
        store
            .append_transcript("fake", &[row(1, "Solo final")], 0)
            .unwrap();
        let engine =
            Attention::with_results(child.api(), store.clone(), Some(store.clone())).unwrap();
        let member = |role: &str| -> ChainMember {
            serde_json::from_value(serde_json::json!({
                "kind": "session", "ref": "fake", "addedAt": 1, "role": role
            }))
            .unwrap()
        };
        // A solo session and a dispatched child leave no unread result (juancode-6onq).
        activity(&child, SessionActivity::Busy, false);
        activity(&child, SessionActivity::Idle, true);
        engine.retain_before_close("fake").unwrap();
        assert!(engine.list().unwrap().iter().all(|i| i.result.is_none()));
        store
            .create_named_chain("work", "Approved workspace", 1)
            .unwrap();
        store.set_member("work", &member("implementer")).unwrap();
        activity(&child, SessionActivity::Busy, false);
        activity(&child, SessionActivity::Idle, true);
        engine.retain_before_close("fake").unwrap();
        assert!(engine.list().unwrap().iter().all(|i| i.result.is_none()));
        let mut orchestrator = member("orchestrator");
        orchestrator.ticket = Some("p-1.2".into());
        store.set_member("work", &orchestrator).unwrap();
        store.set_chain_epic("work", Some("p-1")).unwrap();
        store.create_chain("parent", 0).unwrap();
        store.set_chain_parent("work", Some("parent")).unwrap();
        let change: ChainMember = serde_json::from_value(serde_json::json!({
            "kind": "tracked_pr", "ref": "/project#7", "addedAt": 2
        }))
        .unwrap();
        store.set_member("work", &change).unwrap();
        activity(&child, SessionActivity::Busy, false);
        store
            .append_transcript("fake", &[row(2, "Orchestrator final")], 0)
            .unwrap();
        activity(&child, SessionActivity::Idle, true);
        let items = engine.list().unwrap();
        let orchestrator = items.iter().find(|i| i.result.is_some()).unwrap();
        let result = orchestrator.result.as_ref().unwrap();
        assert_eq!(result.output, "Orchestrator final");
        assert_eq!(result.role.as_deref(), Some("orchestrator"));
        assert_eq!(result.chain_name.as_deref(), Some("Approved workspace"));
        // Additive fields must not prevent loading snapshots saved before this version.
        let mut legacy = serde_json::to_value(result).unwrap();
        for field in ["ticket", "epic", "chainParent", "chainMembers"] {
            legacy.as_object_mut().unwrap().remove(field);
        }
        let legacy: SavedSessionResult = serde_json::from_value(legacy).unwrap();
        assert!(legacy.ticket.is_none());
        assert!(legacy.chain_members.is_none());
        assert_eq!(legacy.output, "Orchestrator final");
        let second_id = orchestrator.id.clone();
        // A late transcript flush must update output without minting another result.
        store
            .append_transcript("fake", &[row(3, "Flushed final output")], 0)
            .unwrap();
        child.publish(SessionEvent::ToolRecords {
            session_id: "fake".into(),
            records: vec![],
        });
        assert_eq!(
            engine
                .list()
                .unwrap()
                .iter()
                .filter(|i| i.result.is_some())
                .count(),
            1
        );
        // Removing the chain must not erase the original output's links.
        store.delete_chain("work").unwrap();
        store.delete("fake").unwrap();
        child.publish(SessionEvent::Deleted {
            session_id: "fake".into(),
            worktree_path: None,
            worktree_removed: None,
        });
        let closed = engine.list().unwrap();
        assert_eq!(closed.len(), 1);
        assert!(closed[0].result.as_ref().unwrap().closed_at.is_some());
        assert!(!closed[0].acknowledged);
        drop(engine);
        // A child result persisted before the filter is dropped on load.
        let mut stale = closed[0].clone();
        stale.id = "stale-child".into();
        stale.result.as_mut().unwrap().role = Some("tester".into());
        store
            .save_attention(&serde_json::to_string(&vec![closed[0].clone(), stale]).unwrap())
            .unwrap();
        drop(store);
        let store = Arc::new(SqliteStore::open(&path).unwrap());
        let engine = Attention::new(child.api(), store.clone()).unwrap();
        let recovered = engine.list().unwrap();
        assert!(recovered
            .iter()
            .all(|i| i.id == second_id || i.result.is_none()));
        let unread = recovered.iter().find(|i| i.id == second_id).unwrap();
        assert!(!unread.acknowledged);
        let links = unread.result.as_ref().unwrap();
        assert_eq!(links.ticket.as_deref(), Some("p-1.2"));
        assert_eq!(links.epic.as_deref(), Some("p-1"));
        assert_eq!(links.chain_parent.as_deref(), Some("parent"));
        let members = links.chain_members.as_ref().unwrap();
        assert_eq!(members.len(), 2);
        assert_eq!(members[0].ticket.as_deref(), Some("p-1.2"));
        assert_eq!(members[1].ref_id, "/project#7");
        assert_eq!(
            unread.result.as_ref().unwrap().output,
            "Flushed final output"
        );
        assert_eq!(
            unread.result.as_ref().unwrap().session.provider,
            child.provider
        );
        assert!(store.get("fake").unwrap().is_none());
        engine.acknowledge(&second_id).unwrap();
        assert!(engine
            .list()
            .unwrap()
            .iter()
            .all(|i| i.acknowledged || i.result.is_none()));
        assert!(child.written().is_empty());
        drop(engine);
        drop(store);
        std::fs::remove_file(path).unwrap();
    }

    #[test]
    fn results_without_a_transcript_are_rendered_text_and_heal_from_records() {
        use juancoded_persistence::TranscriptRow;
        let path =
            std::env::temp_dir().join(format!("rendered-results-{}.sqlite", uuid::Uuid::new_v4()));
        let child = FakeChild::new(false);
        let store = Arc::new(SqliteStore::open(&path).unwrap());
        store.upsert(&child.meta("fake").unwrap()).unwrap();
        store.create_named_chain("work", "Work", 1).unwrap();
        let member: ChainMember = serde_json::from_value(serde_json::json!({
            "kind": "session", "ref": "fake", "addedAt": 1, "role": "orchestrator"
        }))
        .unwrap();
        store.set_member("work", &member).unwrap();
        let engine =
            Attention::with_results(child.api(), store.clone(), Some(store.clone())).unwrap();
        // No transcript: the result is the screen as rendered, not the pty bytes.
        child
            .paint(b"\x1b[48;2;21;21;21m\xe2\xa0\x8b working\r\x1b[2K\x1b]0;title\x07All done\r\n");
        activity(&child, SessionActivity::Busy, false);
        activity(&child, SessionActivity::Idle, true);
        let items = engine.list().unwrap();
        let result = items.iter().find_map(|i| i.result.as_ref()).unwrap();
        assert!(result.messages.is_empty());
        assert!(result.output.ends_with("All done"), "{:?}", result.output);
        assert!(!result.output.contains('\x1b') && !result.output.contains("working"));
        drop(engine);

        // A result an older build saved with raw bytes is rendered on load.
        let mut saved = items.clone();
        let raw = "\x1b[2K\x1b[1A\x1b[38;5;2mFinal answer\x1b[0m\r\n";
        saved
            .iter_mut()
            .find_map(|i| i.result.as_mut())
            .unwrap()
            .output = raw.into();
        store
            .save_attention(&serde_json::to_string(&saved).unwrap())
            .unwrap();
        let engine =
            Attention::with_results(child.api(), store.clone(), Some(store.clone())).unwrap();
        let items = engine.list().unwrap();
        let result = items.iter().find_map(|i| i.result.as_ref()).unwrap();
        assert_eq!(result.output, "Final answer");

        // Records a backfill lands later fill the same result with the real reply.
        let row = |seq: u64, kind: &str, field: &str, text: &str| TranscriptRow {
            seq,
            json: serde_json::json!({
                "session": "fake", "source": "cursor-jsonl", "seq": seq, "kind": kind, field: text
            })
            .to_string(),
        };
        store
            .append_transcript(
                "fake",
                &[
                    row(1, "turnStart", "prompt", "go"),
                    row(2, "assistant", "text", "**Shipped.**"),
                ],
                0,
            )
            .unwrap();
        child.publish(SessionEvent::ToolRecords {
            session_id: "fake".into(),
            records: vec![],
        });
        let items = engine.list().unwrap();
        let result = items.iter().find_map(|i| i.result.as_ref()).unwrap();
        assert_eq!(result.output, "**Shipped.**");
        assert_eq!(result.messages.len(), 2);
        drop(engine);
        drop(store);
        std::fs::remove_file(path).unwrap();
    }

    #[test]
    fn program_and_agent_evidence_share_items_without_erasing_each_other() {
        let child = FakeChild::new(false);
        let engine = Attention::new(
            child.api(),
            Arc::new(SqliteStore::open(":memory:").unwrap()),
        )
        .unwrap();
        activity(&child, SessionActivity::WaitingInput, true);
        let original = engine.list().unwrap()[0].clone();
        program(&child, &["blocked", "blocked"]);
        assert_eq!(engine.list().unwrap(), vec![original.clone()]);
        program(&child, &[]);
        assert_eq!(
            engine.list().unwrap(),
            vec![original.clone()],
            "program clear cannot resolve agent waiting"
        );
        program(&child, &["blocked"]);
        activity(&child, SessionActivity::Busy, false);
        let held = engine.list().unwrap();
        assert_eq!(held[0].id, original.id);
        assert!(!held[0].resolved);
        assert_eq!(held[0].source.as_deref(), Some("program"));
        program(&child, &[]);
        assert!(engine.list().unwrap()[0].resolved);
        assert!(child.written().is_empty());
    }
    #[test]
    fn program_completion_dedupes_acknowledges_and_expires_without_replaying() {
        let child = FakeChild::new(false);
        let store = Arc::new(SqliteStore::open(":memory:").unwrap());
        let engine = Attention::new(child.api(), store.clone()).unwrap();
        program(&child, &["done"]);
        let done = engine.list().unwrap()[0].clone();
        assert_eq!(done.source.as_deref(), Some("program"));
        engine.acknowledge(&done.id).unwrap();
        program(&child, &["done", "done"]);
        assert_eq!(engine.list().unwrap().len(), 1);
        assert!(engine.list().unwrap()[0].acknowledged);
        child.publish(SessionEvent::Exit {
            session_id: "fake".into(),
            exit_code: Some(0),
        });
        assert!(!engine.list().unwrap()[0].resolved);
        drop(engine);
        // A new daemon has no OSC records; persisted program-only evidence expires.
        let engine = Attention::new(child.api(), store).unwrap();
        assert!(engine.list().unwrap()[0].resolved);
        program(&child, &["working"]);
        program(&child, &["done"]);
        let next = engine.list().unwrap()[0].clone();
        assert_ne!(next.id, done.id);
        assert!(!next.acknowledged);
        program(&child, &[]);
        assert!(engine.list().unwrap()[0].resolved);
        assert!(child.written().is_empty());
    }
    #[test]
    fn new_program_result_does_not_hide_behind_an_old_read_agent_result() {
        let child = FakeChild::new(false);
        let engine = Attention::new(
            child.api(),
            Arc::new(SqliteStore::open(":memory:").unwrap()),
        )
        .unwrap();
        activity(&child, SessionActivity::Busy, false);
        activity(&child, SessionActivity::Idle, true);
        let old = engine.list().unwrap()[0].id.clone();
        engine.acknowledge(&old).unwrap();
        program(&child, &["done"]);
        let new = engine
            .list()
            .unwrap()
            .into_iter()
            .find(|i| !i.resolved)
            .unwrap();
        assert_ne!(new.id, old);
        assert!(!new.acknowledged);
        engine.acknowledge(&new.id).unwrap();
        program(&child, &["done"]);
        assert!(engine.list().unwrap()[0].acknowledged);
    }
    #[test]
    fn program_error_and_blocking_do_not_duplicate_agent_errors_and_expire_on_exit() {
        let child = FakeChild::new(false);
        let engine = Attention::new(
            child.api(),
            Arc::new(SqliteStore::open(":memory:").unwrap()),
        )
        .unwrap();
        program(&child, &["error", "blocked"]);
        let first = engine.list().unwrap();
        assert_eq!(first.iter().filter(|i| !i.resolved).count(), 2);
        child.publish(SessionEvent::Exit {
            session_id: "fake".into(),
            exit_code: Some(1),
        });
        let items = engine.list().unwrap();
        assert_eq!(items.len(), 2);
        assert!(
            items
                .iter()
                .find(|i| i.kind == AttentionKind::Waiting)
                .unwrap()
                .resolved
        );
        assert!(items
            .iter()
            .find(|i| i.kind == AttentionKind::Error)
            .unwrap()
            .source
            .is_none());
        program(&child, &[]);
        assert!(
            !engine
                .list()
                .unwrap()
                .iter()
                .find(|i| i.kind == AttentionKind::Error)
                .unwrap()
                .resolved
        );
    }
    #[test]
    fn lifecycle_dedupes_and_preserves_acknowledged_completion() {
        let child = FakeChild::new(false);
        let store = Arc::new(SqliteStore::open(":memory:").unwrap());
        let engine = Attention::new(child.api(), store.clone()).unwrap();
        activity(&child, SessionActivity::WaitingInput, true);
        let waiting = engine.list().unwrap()[0].clone();
        activity(&child, SessionActivity::WaitingInput, true);
        assert_eq!(engine.list().unwrap(), vec![waiting.clone()]);
        engine.acknowledge(&waiting.id).unwrap();
        activity(&child, SessionActivity::Busy, false);
        activity(&child, SessionActivity::Idle, true);
        let items = engine.list().unwrap();
        assert!(
            items
                .iter()
                .find(|i| i.kind == AttentionKind::Waiting)
                .unwrap()
                .resolved
        );
        let completion = items
            .iter()
            .find(|i| i.kind == AttentionKind::Completion)
            .unwrap();
        let id = completion.id.clone();
        engine.acknowledge(&id).unwrap();
        activity(&child, SessionActivity::Idle, true);
        assert!(
            engine
                .list()
                .unwrap()
                .iter()
                .find(|i| i.id == id)
                .unwrap()
                .acknowledged
        );
        drop(engine);
        let engine = Attention::new(child.api(), store).unwrap();
        assert!(
            engine
                .list()
                .unwrap()
                .iter()
                .find(|i| i.id == id)
                .unwrap()
                .acknowledged
        );
        activity(&child, SessionActivity::Busy, false);
        activity(&child, SessionActivity::Idle, true);
        let items = engine.list().unwrap();
        let next = items
            .iter()
            .find(|i| i.kind == AttentionKind::Completion && !i.resolved)
            .unwrap();
        assert_ne!(next.id, id);
        assert!(!next.acknowledged);
        assert!(engine.acknowledge("unknown").is_err());
        assert!(
            child.written().is_empty(),
            "acknowledgement must never type into the PTY"
        );
    }
    #[test]
    fn exit_error_resume_delete_and_restart_waiting() {
        let child = FakeChild::new(false);
        let store = Arc::new(SqliteStore::open(":memory:").unwrap());
        let engine = Attention::new(child.api(), store.clone()).unwrap();
        activity(&child, SessionActivity::WaitingInput, true);
        engine.list().unwrap();
        child.publish(SessionEvent::Exit {
            session_id: "fake".into(),
            exit_code: Some(1),
        });
        let items = engine.list().unwrap();
        assert!(
            items
                .iter()
                .find(|i| i.kind == AttentionKind::Waiting)
                .unwrap()
                .resolved
        );
        assert_eq!(items.iter().filter(|i| !i.resolved).count(), 1);
        child.publish(SessionEvent::Exit {
            session_id: "fake".into(),
            exit_code: Some(1),
        });
        assert_eq!(engine.list().unwrap(), items);
        activity(&child, SessionActivity::Busy, false);
        assert!(engine.list().unwrap().iter().all(|i| i.resolved));
        activity(&child, SessionActivity::WaitingInput, true);
        engine.list().unwrap();
        drop(engine);
        let engine = Attention::new(child.api(), store).unwrap();
        assert!(
            engine.list().unwrap().iter().all(|i| i.resolved),
            "restart cannot preserve stale waiting"
        );
        child.publish(SessionEvent::Deleted {
            session_id: "fake".into(),
            worktree_path: None,
            worktree_removed: None,
        });
        assert!(engine.list().unwrap().is_empty());
    }
    #[test]
    fn snapshot_order_and_disk_reopen() {
        let path = std::env::temp_dir().join(format!("attention-{}.db", uuid::Uuid::new_v4()));
        let child = FakeChild::new(false);
        let id;
        {
            let store = Arc::new(SqliteStore::open(&path).unwrap());
            let engine = Attention::new(child.api(), store).unwrap();
            activity(&child, SessionActivity::Busy, false);
            activity(&child, SessionActivity::Idle, true);
            id = engine.list().unwrap()[0].id.clone();
            engine.acknowledge(&id).unwrap();
        }
        {
            let store = Arc::new(SqliteStore::open(&path).unwrap());
            let engine = Attention::new(child.api(), store).unwrap();
            let snapshot = engine.list().unwrap();
            assert_eq!(snapshot[0].id, id);
            assert!(snapshot[0].acknowledged);
            assert_eq!(
                engine.list().unwrap(),
                snapshot,
                "reconnect is a replacement snapshot"
            );
            activity(&child, SessionActivity::WaitingInput, true);
            let snapshot = engine.list().unwrap();
            assert!(snapshot
                .windows(2)
                .all(|w| (w[0].created_at, &w[0].id) <= (w[1].created_at, &w[1].id)));
        }
        std::fs::remove_file(path).unwrap();
    }

    fn orchestrator_store(child: &FakeChild, reply: &str) -> Arc<SqliteStore> {
        use juancoded_persistence::TranscriptRow;
        let store = Arc::new(SqliteStore::open(":memory:").unwrap());
        store.upsert(&child.meta("fake").unwrap()).unwrap();
        store.create_named_chain("work", "Work", 1).unwrap();
        let member: ChainMember = serde_json::from_value(serde_json::json!({
            "kind": "session", "ref": "fake", "addedAt": 1, "role": "orchestrator"
        }))
        .unwrap();
        store.set_member("work", &member).unwrap();
        store
            .append_transcript(
                "fake",
                &[TranscriptRow {
                    seq: 1,
                    json: serde_json::json!({
                        "session": "fake", "source": "claude-jsonl", "seq": 1,
                        "kind": "assistant", "text": reply
                    })
                    .to_string(),
                }],
                0,
            )
            .unwrap();
        store
    }

    #[test]
    fn busy_resolves_agent_completion_keeping_unread_result_and_respecting_program_hold() {
        let child = FakeChild::new(false);
        let store = orchestrator_store(&child, "Turn 1 answer");
        let engine =
            Attention::with_results(child.api(), store.clone(), Some(store.clone())).unwrap();

        activity(&child, SessionActivity::Busy, false);
        activity(&child, SessionActivity::Idle, true);
        let items = engine.list().unwrap();
        let first = items
            .iter()
            .find(|i| i.kind == AttentionKind::Completion && !i.resolved)
            .unwrap();
        assert!(!first.acknowledged);
        assert_eq!(first.result.as_ref().unwrap().output, "Turn 1 answer");
        let first_id = first.id.clone();

        // Resuming work resolves the open agent completion without touching its unread result.
        activity(&child, SessionActivity::Busy, false);
        let items = engine.list().unwrap();
        let after_busy = items.iter().find(|i| i.id == first_id).unwrap();
        assert!(after_busy.resolved);
        assert!(!after_busy.acknowledged);
        assert_eq!(after_busy.result.as_ref().unwrap().output, "Turn 1 answer");

        // Program-held "done" survives Busy as program-owned until the program clears it.
        activity(&child, SessionActivity::Idle, true);
        program(&child, &["done"]);
        activity(&child, SessionActivity::Busy, false);
        let held = engine
            .list()
            .unwrap()
            .into_iter()
            .find(|i| i.kind == AttentionKind::Completion && !i.resolved)
            .unwrap();
        assert_eq!(held.source.as_deref(), Some("program"));
        program(&child, &[]);
        assert!(engine
            .list()
            .unwrap()
            .iter()
            .all(|i| i.kind != AttentionKind::Completion || i.resolved));
    }

    #[test]
    fn reactivating_dormant_or_exited_session_resolves_stale_completion_and_keeps_unread_result() {
        let child = FakeChild::new(false);
        let store = orchestrator_store(&child, "Saved before sleep");
        let engine =
            Attention::with_results(child.api(), store.clone(), Some(store.clone())).unwrap();

        activity(&child, SessionActivity::Busy, false);
        activity(&child, SessionActivity::Idle, true);
        let first_id = engine
            .list()
            .unwrap()
            .into_iter()
            .find(|i| i.kind == AttentionKind::Completion && !i.resolved)
            .unwrap()
            .id;

        // Routine metadata updates on an already-running idle session keep its completion open.
        let mut running_meta = child.meta("fake").unwrap();
        running_meta.title = "Renamed while idle".into();
        child.publish(SessionEvent::Meta {
            session_id: "fake".into(),
            meta: running_meta.clone(),
        });
        assert!(
            !engine
                .list()
                .unwrap()
                .iter()
                .find(|i| i.id == first_id)
                .unwrap()
                .resolved
        );

        // Going dormant and exiting keeps the completion unresolved until reactivation.
        let mut dormant_meta = running_meta.clone();
        dormant_meta.dormant = true;
        child.publish(SessionEvent::Meta {
            session_id: "fake".into(),
            meta: dormant_meta,
        });
        child.publish(SessionEvent::Exit {
            session_id: "fake".into(),
            exit_code: Some(0),
        });
        assert!(
            !engine
                .list()
                .unwrap()
                .iter()
                .find(|i| i.id == first_id)
                .unwrap()
                .resolved
        );

        // Reactivating resolves the stale completion while leaving unread SavedSessionResult intact.
        child.publish(SessionEvent::Meta {
            session_id: "fake".into(),
            meta: running_meta.clone(),
        });
        let items = engine.list().unwrap();
        let after_wake = items.iter().find(|i| i.id == first_id).unwrap();
        assert!(after_wake.resolved);
        assert!(!after_wake.acknowledged);
        assert_eq!(
            after_wake.result.as_ref().unwrap().output,
            "Saved before sleep"
        );

        // Non-dormant exit followed by reactivation also resolves the stale completion.
        activity(&child, SessionActivity::Busy, false);
        activity(&child, SessionActivity::Idle, true);
        let second_id = engine
            .list()
            .unwrap()
            .into_iter()
            .find(|i| i.kind == AttentionKind::Completion && !i.resolved)
            .unwrap()
            .id;
        child.publish(SessionEvent::Exit {
            session_id: "fake".into(),
            exit_code: Some(0),
        });
        child.publish(SessionEvent::Meta {
            session_id: "fake".into(),
            meta: running_meta,
        });
        assert!(
            engine
                .list()
                .unwrap()
                .iter()
                .find(|i| i.id == second_id)
                .unwrap()
                .resolved
        );
        drop(engine);

        // Reconcile on broadcast lag resolves stale completion when a dormant/exited session wakes.
        child.running.store(false, Ordering::Relaxed);
        child.dormant.store(true, Ordering::Relaxed);
        let mut persisted =
            serde_json::from_str::<Vec<AttentionItem>>(&store.attention().unwrap()).unwrap();
        persisted
            .iter_mut()
            .find(|i| i.id == first_id)
            .unwrap()
            .resolved = false;
        store
            .save_attention(&serde_json::to_string(&persisted).unwrap())
            .unwrap();
        let engine =
            Attention::with_results(child.api(), store.clone(), Some(store.clone())).unwrap();
        assert!(
            !engine
                .list()
                .unwrap()
                .iter()
                .find(|i| i.id == first_id)
                .unwrap()
                .resolved
        );

        child.running.store(true, Ordering::Relaxed);
        child.dormant.store(false, Ordering::Relaxed);
        // Overflow the 16-slot broadcast channel so refresh triggers reconcile(Lagged).
        for _ in 0..32 {
            child.publish(SessionEvent::Output {
                session_id: "fake".into(),
                bytes: Arc::new(Vec::new()),
            });
        }
        let items = engine.list().unwrap();
        let reconciled = items.iter().find(|i| i.id == first_id).unwrap();
        assert!(reconciled.resolved);
        assert!(!reconciled.acknowledged);
        assert_eq!(
            reconciled.result.as_ref().unwrap().output,
            "Saved before sleep"
        );
        drop(engine);

        // Initial reconcile resolves stale completion if the session is already Busy.
        child.busy.store(true, Ordering::Relaxed);
        store
            .save_attention(&serde_json::to_string(&persisted).unwrap())
            .unwrap();
        let engine = Attention::with_results(child.api(), store.clone(), Some(store)).unwrap();
        let on_boot = engine
            .list()
            .unwrap()
            .into_iter()
            .find(|i| i.id == first_id)
            .unwrap();
        assert!(on_boot.resolved);
        assert!(!on_boot.acknowledged);
    }
}
