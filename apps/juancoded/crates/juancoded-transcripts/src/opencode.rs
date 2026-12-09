//! The opencode-sqlite source: opencode's own database, opened read-only.
//!
//! opencode stores a conversation as `message` rows (role, model, tokens) and `part`
//! rows (text, reasoning, tool, step-start, step-finish), and the parts are where
//! everything the seam wants lives. Correlation is the id the registry already
//! discovers: opencode has no flag to pin one, so `juancoded-persistence::discovery`
//! reads the newest top-level `session` row for the cwd and writes it to
//! `cli_session_id`. That id is this source's locator.
//!
//! Two properties of the store shape the cursor.
//!
//! Parts are inserted in time order and never renumbered, so `(time_created, id)` is
//! a stable resume point and a poll reads one indexed range.
//!
//! A tool part, though, is inserted when the call starts and updated when it finishes,
//! so reading strictly forward would show every call and no result. The cursor
//! therefore carries the calls still in flight: they are re-read by id each pass until
//! their status settles, at which point the result is emitted and the id is dropped.
//! The alternative, holding the cursor behind the oldest unfinished tool, would stall
//! a whole session behind one long `cargo test`.
//!
//! Not read, for the same reason as the claude source: `patch`, `file`, `compaction`
//! and `snapshot` parts, cost, and the todo/permission tables. None of them is one of
//! the eight events.
//!
//! opencode 2.x keeps a conversation in `session_message` instead (juancode-5zx2): one
//! row per message, ordered by `seq`, whose `data` carries the whole message, an
//! assistant row being one step with its `content` (text, reasoning, tool) and
//! `tokens`. That row is inserted when the step starts and rewritten as it streams,
//! so the cursor holds it open: `open_items` counts the content already emitted and
//! `pending` its tools still running, and `after_seq` moves past it only once it has
//! completed. Which reader runs is decided per conversation by where its rows are, so
//! an older install keeps the legacy one.

use std::path::{Path, PathBuf};
use std::time::Duration;

use anyhow::Result;
use rusqlite::{Connection, OpenFlags};
use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::{
    clamp, BindRequest, Binding, Cursor, Emitted, Source, TokenUsage, TranscriptEvent,
    TranscriptSource,
};

/// How many part rows one pass will take. A session resumed after a long gap catches
/// up over several polls instead of allocating its whole history at once.
const BATCH: usize = 2_000;

/// The durable resume point for one opencode conversation.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct OpencodeCursor {
    /// `time_created` of the last part consumed.
    #[serde(default)]
    pub after_time: i64,
    /// Its id, which breaks the tie when several parts share a millisecond.
    #[serde(default)]
    pub after_id: String,
    /// The message id of the open turn.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub turn: Option<String>,
    /// Tool parts seen but not yet finished, by part id (v2: by content item id).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub pending: Vec<String>,
    /// v2: `seq` of the last message fully consumed.
    #[serde(default, skip_serializing_if = "is_zero")]
    pub after_seq: i64,
    /// v2: the assistant message being streamed, whose step is already announced.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub open_seq: Option<i64>,
    /// v2: how many of its content items have been emitted.
    #[serde(default, skip_serializing_if = "is_zero_usize")]
    pub open_items: usize,
}

fn is_zero(n: &i64) -> bool {
    *n == 0
}

fn is_zero_usize(n: &usize) -> bool {
    *n == 0
}

/// The opening Claude Code gives a compaction summary, which the Assistant pane draws as
/// its "Context compacted" divider. opencode's summary is given the same opening.
const COMPACT_SUMMARY_PREFIX: &str = "This session is being continued from a previous conversation that ran out of context. The summary below covers the earlier portion of the conversation.\n\n";

/// Reads opencode's own SQLite. Never opens it for writing and never creates it.
#[derive(Debug, Clone, Default)]
pub struct OpencodeSqlite {
    db: Option<PathBuf>,
}

impl OpencodeSqlite {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn with_db(db: impl Into<PathBuf>) -> Self {
        Self {
            db: Some(db.into()),
        }
    }

    fn db_path(&self) -> PathBuf {
        self.db.clone().unwrap_or_else(default_db_path)
    }
}

/// opencode's database, resolved the way opencode resolves it.
///
/// Deliberately the same rules as `juancoded_persistence::discovery::opencode_db_path`
/// rather than a call into it: this crate reads other people's stores and does not
/// depend on our own.
pub fn default_db_path() -> PathBuf {
    if let Ok(ours) = std::env::var("JUANCODE_OPENCODE_DB") {
        if !ours.is_empty() {
            return PathBuf::from(ours);
        }
    }
    let dir = match std::env::var("XDG_DATA_HOME") {
        Ok(xdg) if !xdg.is_empty() => PathBuf::from(xdg).join("opencode"),
        _ => PathBuf::from(std::env::var("HOME").unwrap_or_default()).join(".local/share/opencode"),
    };
    if let Ok(theirs) = std::env::var("OPENCODE_DB") {
        if !theirs.is_empty() {
            return if theirs.starts_with('/') {
                PathBuf::from(theirs)
            } else {
                dir.join(theirs)
            };
        }
    }
    dir.join("opencode.db")
}

impl TranscriptSource for OpencodeSqlite {
    fn name(&self) -> &'static str {
        "opencode-sqlite"
    }

    fn source(&self) -> Source {
        Source::OpencodeSqlite
    }

    fn bind(&self, req: &BindRequest) -> Option<Binding> {
        if req.provider != "opencode" {
            return None;
        }
        // opencode writes its `session` row on the first message, so an id that is
        // not there yet is an ordinary state and the caller asks again.
        let conversation = req.cli_session_id.as_deref()?.to_string();
        let db = self.db_path();
        db.is_file()
            .then_some(Binding::OpencodeSqlite { db, conversation })
    }

    fn read(&self, binding: &Binding, cursor: &Cursor) -> Result<(Vec<Emitted>, Cursor)> {
        let Binding::OpencodeSqlite { db, conversation } = binding else {
            anyhow::bail!(
                "opencode-sqlite was handed a {} binding",
                binding.source().as_str()
            );
        };
        let mut state: OpencodeCursor = if cursor.is_empty() {
            OpencodeCursor::default()
        } else {
            serde_json::from_str(cursor).unwrap_or_default()
        };
        if !db.exists() {
            return Ok((Vec::new(), serde_json::to_string(&state)?));
        }

        let conn = open_read_only(db)?;
        let mut out = Vec::new();
        if is_v2(&conn, conversation) {
            read_v2(&conn, conversation, &mut state, &mut out)?;
        } else {
            settle_pending(&conn, &mut state, &mut out)?;
            read_forward(&conn, conversation, &mut state, &mut out)?;
        }
        Ok((out, serde_json::to_string(&state)?))
    }
}

/// Read-only, with a short busy timeout: a live opencode holding the WAL is somebody
/// else's write and we wait a moment rather than getting in its way.
fn open_read_only(db: &Path) -> Result<Connection> {
    let conn = Connection::open_with_flags(db, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
    conn.busy_handler(None).ok();
    conn.busy_timeout(Duration::from_millis(250))?;
    Ok(conn)
}

/// Tool calls we have already announced: emit a result for each one that has finished.
fn settle_pending(
    conn: &Connection,
    state: &mut OpencodeCursor,
    out: &mut Vec<Emitted>,
) -> Result<()> {
    if state.pending.is_empty() {
        return Ok(());
    }
    let mut still = Vec::new();
    let mut stmt = conn.prepare("SELECT time_created, data FROM part WHERE id = ?1")?;
    for id in std::mem::take(&mut state.pending) {
        let row = stmt
            .query_row([&id], |row| {
                Ok((row.get::<_, i64>(0)?, row.get::<_, String>(1)?))
            })
            .ok();
        let Some((at, data)) = row else {
            // The part is gone, so nothing will ever finish it.
            continue;
        };
        let Ok(part) = serde_json::from_str::<Value>(&data) else {
            continue;
        };
        match tool_result(&part) {
            Some(event) => out.push(Emitted::new(Some(at), state.turn.clone(), event)),
            None => still.push(id),
        }
    }
    state.pending = still;
    Ok(())
}

fn read_forward(
    conn: &Connection,
    conversation: &str,
    state: &mut OpencodeCursor,
    out: &mut Vec<Emitted>,
) -> Result<()> {
    let mut stmt = conn.prepare(
        "SELECT p.id, p.message_id, p.time_created, p.data, m.data \
         FROM part p JOIN message m ON m.id = p.message_id \
         WHERE p.session_id = ?1 \
           AND (p.time_created > ?2 OR (p.time_created = ?2 AND p.id > ?3)) \
         ORDER BY p.time_created, p.id LIMIT ?4",
    )?;
    let rows = stmt.query_map(
        rusqlite::params![conversation, state.after_time, state.after_id, BATCH as i64],
        |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, String>(1)?,
                row.get::<_, i64>(2)?,
                row.get::<_, String>(3)?,
                row.get::<_, String>(4)?,
            ))
        },
    )?;

    for row in rows {
        let (id, message_id, at, part_data, message_data) = row?;
        state.after_time = at;
        state.after_id = id.clone();
        let (Ok(part), Ok(message)) = (
            serde_json::from_str::<Value>(&part_data),
            serde_json::from_str::<Value>(&message_data),
        ) else {
            continue;
        };
        emit_part(&id, &message_id, at, &part, &message, state, out);
    }
    Ok(())
}

fn emit_part(
    id: &str,
    message_id: &str,
    at: i64,
    part: &Value,
    message: &Value,
    state: &mut OpencodeCursor,
    out: &mut Vec<Emitted>,
) {
    let at = Some(at);
    let user = message.get("role").and_then(Value::as_str) == Some("user");
    let kind = part.get("type").and_then(Value::as_str);

    match kind {
        Some("text") if user => {
            let text = part.get("text").and_then(Value::as_str).unwrap_or_default();
            // opencode has no prompt id: the user message this part belongs to is the
            // only thing that names the turn, and its row id is stable.
            start_turn(at, message_id, text, state, out);
        }
        Some("text") => {
            let text = part.get("text").and_then(Value::as_str).unwrap_or_default();
            if !text.trim().is_empty() {
                out.push(Emitted::new(
                    at,
                    state.turn.clone(),
                    TranscriptEvent::Assistant {
                        step: None,
                        text: clamp(text),
                    },
                ));
            }
        }
        Some("reasoning") => {
            let text = part.get("text").and_then(Value::as_str).unwrap_or_default();
            if !text.trim().is_empty() {
                out.push(Emitted::new(
                    at,
                    state.turn.clone(),
                    TranscriptEvent::Thinking {
                        step: None,
                        text: clamp(text),
                    },
                ));
            }
        }
        Some("step-start") => out.push(Emitted::new(
            at,
            state.turn.clone(),
            TranscriptEvent::Step {
                step: id.to_string(),
                model: message
                    .get("modelID")
                    .and_then(Value::as_str)
                    .map(str::to_string),
            },
        )),
        Some("step-finish") => {
            let usage = tokens_of(part.get("tokens"));
            if !usage.is_zero() {
                out.push(Emitted::new(
                    at,
                    state.turn.clone(),
                    TranscriptEvent::Usage { step: None, usage },
                ));
            }
            if part.get("reason").and_then(Value::as_str) == Some("stop") {
                if let Some(open) = state.turn.take() {
                    out.push(Emitted::new(
                        at,
                        Some(open),
                        TranscriptEvent::TurnEnd {
                            reason: Some("stop".into()),
                        },
                    ));
                }
            }
        }
        Some("tool") => {
            let Some(call) = part.get("callID").and_then(Value::as_str) else {
                return;
            };
            out.push(Emitted::new(
                at,
                state.turn.clone(),
                TranscriptEvent::ToolCall {
                    call: call.to_string(),
                    name: part
                        .get("tool")
                        .and_then(Value::as_str)
                        .unwrap_or("tool")
                        .to_string(),
                    input: clamp(
                        &part
                            .pointer("/state/input")
                            .map(Value::to_string)
                            .unwrap_or_else(|| "{}".into()),
                    ),
                },
            ));
            match tool_result(part) {
                Some(event) => out.push(Emitted::new(at, state.turn.clone(), event)),
                // Still running. The row is updated in place when it finishes, so the
                // id is kept and re-read rather than the cursor being held back.
                None => state.pending.push(id.to_string()),
            }
        }
        _ => {}
    }
}

/// Closes the open turn and opens one named `turn` with `prompt`; blank prompts are not turns.
fn start_turn(
    at: Option<i64>,
    turn: &str,
    prompt: &str,
    state: &mut OpencodeCursor,
    out: &mut Vec<Emitted>,
) {
    if prompt.trim().is_empty() {
        return;
    }
    if let Some(open) = state.turn.take() {
        out.push(Emitted::new(
            at,
            Some(open),
            TranscriptEvent::TurnEnd { reason: None },
        ));
    }
    state.turn = Some(turn.to_string());
    out.push(Emitted::new(
        at,
        Some(turn.to_string()),
        TranscriptEvent::TurnStart {
            prompt: clamp(prompt),
        },
    ));
}

/// Whether this conversation lives in opencode 2.x's `session_message`. A database
/// without the table is an older install, and an error reads as "no".
fn is_v2(conn: &Connection, conversation: &str) -> bool {
    conn.query_row(
        "SELECT 1 FROM session_message WHERE session_id = ?1 LIMIT 1",
        [conversation],
        |_| Ok(()),
    )
    .is_ok()
}

fn read_v2(
    conn: &Connection,
    conversation: &str,
    state: &mut OpencodeCursor,
    out: &mut Vec<Emitted>,
) -> Result<()> {
    let mut stmt = conn.prepare(
        "SELECT id, type, seq, time_created, data FROM session_message \
         WHERE session_id = ?1 AND seq > ?2 ORDER BY seq LIMIT ?3",
    )?;
    let rows = stmt.query_map(
        rusqlite::params![conversation, state.after_seq, BATCH as i64],
        |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, String>(1)?,
                row.get::<_, i64>(2)?,
                row.get::<_, i64>(3)?,
                row.get::<_, String>(4)?,
            ))
        },
    )?;
    for row in rows {
        let (id, kind, seq, at, data) = row?;
        let Ok(data) = serde_json::from_str::<Value>(&data) else {
            state.after_seq = seq;
            continue;
        };
        let at = Some(at);
        let text = |key: &str| data.get(key).and_then(Value::as_str).unwrap_or_default();
        match kind.as_str() {
            "user" => start_turn(at, &id, text("text"), state, out),
            // A failed compaction left the context as it was, so it is not drawn.
            "compaction" if text("status") == "completed" && !text("summary").trim().is_empty() => {
                let prompt = format!("{COMPACT_SUMMARY_PREFIX}{}", text("summary"));
                start_turn(at, &id, &prompt, state, out);
            }
            "assistant" => {
                if !emit_assistant_v2(&id, seq, at, &data, state, out) {
                    // Still streaming: everything after it waits, so order holds.
                    return Ok(());
                }
            }
            // The agent loop stopped; a turn a "stop" step did not close (an error) ends here.
            "idle" => {
                if let Some(open) = state.turn.take() {
                    out.push(Emitted::new(
                        at,
                        Some(open),
                        TranscriptEvent::TurnEnd {
                            reason: data
                                .get("outcome")
                                .and_then(Value::as_str)
                                .map(str::to_string),
                        },
                    ));
                }
            }
            _ => {}
        }
        state.after_seq = seq;
    }
    Ok(())
}

/// Emits what is new in one assistant row. Returns whether the row is finished with.
fn emit_assistant_v2(
    id: &str,
    seq: i64,
    at: Option<i64>,
    data: &Value,
    state: &mut OpencodeCursor,
    out: &mut Vec<Emitted>,
) -> bool {
    if state.open_seq != Some(seq) {
        state.open_seq = Some(seq);
        state.open_items = 0;
        state.pending.clear();
        out.push(Emitted::new(
            at,
            state.turn.clone(),
            TranscriptEvent::Step {
                step: id.to_string(),
                model: data
                    .pointer("/model/id")
                    .and_then(Value::as_str)
                    .map(str::to_string),
            },
        ));
    }
    let done = data
        .pointer("/time/completed")
        .is_some_and(|t| !t.is_null());
    let empty = Vec::new();
    let items = data
        .get("content")
        .and_then(Value::as_array)
        .unwrap_or(&empty);
    let item_id = |item: &Value| item.get("id").and_then(Value::as_str).map(str::to_string);

    for pending in std::mem::take(&mut state.pending) {
        let item = items
            .iter()
            .find(|i| item_id(i).as_deref() == Some(&pending));
        match item.and_then(tool_result_v2) {
            Some(event) => out.push(Emitted::new(at, state.turn.clone(), event)),
            // A finished step will never settle it.
            None if !done && item.is_some() => state.pending.push(pending),
            None => {}
        }
    }

    for (i, item) in items.iter().enumerate().skip(state.open_items) {
        // Text and reasoning grow in place until something follows them.
        let settled = done || i + 1 < items.len();
        let kind = item.get("type").and_then(Value::as_str);
        match kind {
            Some("text") | Some("reasoning") => {
                if !settled {
                    break;
                }
                let text = item.get("text").and_then(Value::as_str).unwrap_or_default();
                if !text.trim().is_empty() {
                    let event = if kind == Some("text") {
                        TranscriptEvent::Assistant {
                            step: None,
                            text: clamp(text),
                        }
                    } else {
                        TranscriptEvent::Thinking {
                            step: None,
                            text: clamp(text),
                        }
                    };
                    out.push(Emitted::new(at, state.turn.clone(), event));
                }
            }
            Some("tool") => {
                let status = item.pointer("/state/status").and_then(Value::as_str);
                // A pending tool's input is still streaming.
                if !done && matches!(status, None | Some("pending")) {
                    break;
                }
                let Some(call) = item_id(item) else {
                    state.open_items = i + 1;
                    continue;
                };
                out.push(Emitted::new(
                    at,
                    state.turn.clone(),
                    TranscriptEvent::ToolCall {
                        call: call.clone(),
                        name: item
                            .get("name")
                            .and_then(Value::as_str)
                            .unwrap_or("tool")
                            .to_string(),
                        input: clamp(
                            &item
                                .pointer("/state/input")
                                .map(Value::to_string)
                                .unwrap_or_else(|| "{}".into()),
                        ),
                    },
                ));
                match tool_result_v2(item) {
                    Some(event) => out.push(Emitted::new(at, state.turn.clone(), event)),
                    None if !done => state.pending.push(call),
                    None => {}
                }
            }
            _ if !settled => break,
            _ => {}
        }
        state.open_items = i + 1;
    }

    if !done {
        return false;
    }
    let usage = tokens_of(data.get("tokens"));
    if !usage.is_zero() {
        out.push(Emitted::new(
            at,
            state.turn.clone(),
            TranscriptEvent::Usage { step: None, usage },
        ));
    }
    if data.get("finish").and_then(Value::as_str) == Some("stop") {
        if let Some(open) = state.turn.take() {
            out.push(Emitted::new(
                at,
                Some(open),
                TranscriptEvent::TurnEnd {
                    reason: Some("stop".into()),
                },
            ));
        }
    }
    state.open_seq = None;
    state.open_items = 0;
    state.pending.clear();
    true
}

/// A finished v2 tool item as a result event, or `None` while it is still running.
fn tool_result_v2(item: &Value) -> Option<TranscriptEvent> {
    let call = item.get("id").and_then(Value::as_str)?;
    let ok = match item.pointer("/state/status").and_then(Value::as_str)? {
        "completed" => true,
        "error" => false,
        _ => return None,
    };
    let output = match item.pointer("/state/content").and_then(Value::as_array) {
        Some(parts) if !parts.is_empty() => parts
            .iter()
            .filter_map(|p| p.get("text").and_then(Value::as_str))
            .collect::<Vec<_>>()
            .join("\n"),
        _ => match item.pointer("/state/error") {
            Some(Value::String(text)) => text.clone(),
            Some(err) => err
                .get("message")
                .and_then(Value::as_str)
                .map(str::to_string)
                .unwrap_or_else(|| err.to_string()),
            None => String::new(),
        },
    };
    Some(TranscriptEvent::ToolResult {
        call: call.to_string(),
        ok,
        output: clamp(&output),
    })
}

/// A finished tool part as a result event, or `None` while it is still running.
fn tool_result(part: &Value) -> Option<TranscriptEvent> {
    let call = part.get("callID").and_then(Value::as_str)?;
    let status = part.pointer("/state/status").and_then(Value::as_str)?;
    let ok = match status {
        "completed" => true,
        "error" => false,
        _ => return None,
    };
    let output = part
        .pointer("/state/output")
        .or_else(|| part.pointer("/state/error"))
        .map(|v| match v {
            Value::String(text) => text.clone(),
            other => other.to_string(),
        })
        .unwrap_or_default();
    Some(TranscriptEvent::ToolResult {
        call: call.to_string(),
        ok,
        output: clamp(&output),
    })
}

fn tokens_of(tokens: Option<&Value>) -> TokenUsage {
    let Some(tokens) = tokens else {
        return TokenUsage::default();
    };
    let n = |key: &str| tokens.get(key).and_then(Value::as_u64).unwrap_or(0);
    TokenUsage {
        input: n("input"),
        output: n("output"),
        cache_read: tokens
            .pointer("/cache/read")
            .and_then(Value::as_u64)
            .unwrap_or(0),
        cache_write: tokens
            .pointer("/cache/write")
            .and_then(Value::as_u64)
            .unwrap_or(0),
        cache_write_1h: 0,
        reasoning: n("reasoning"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    struct Fixture {
        dir: PathBuf,
        db: PathBuf,
    }

    impl Fixture {
        fn new(label: &str) -> Self {
            let dir = std::env::temp_dir().join(format!(
                "juancoded-opencode-{label}-{}-{:?}",
                std::process::id(),
                std::thread::current().id()
            ));
            std::fs::remove_dir_all(&dir).ok();
            std::fs::create_dir_all(&dir).expect("scratch dir");
            let db = dir.join("opencode.db");
            let conn = Connection::open(&db).expect("fixture db");
            conn.execute_batch(
                "CREATE TABLE session (id TEXT PRIMARY KEY, directory TEXT, parent_id TEXT, time_created INTEGER);
                 CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, data TEXT);
                 CREATE TABLE part (id TEXT PRIMARY KEY, message_id TEXT, session_id TEXT, time_created INTEGER, data TEXT);",
            )
            .expect("fixture schema");
            Self { dir, db }
        }

        fn conn(&self) -> Connection {
            Connection::open(&self.db).expect("open fixture")
        }

        fn message(&self, id: &str, data: &str) {
            self.conn()
                .execute(
                    "INSERT INTO message (id, session_id, time_created, data) VALUES (?1, 'ses_1', 0, ?2)",
                    rusqlite::params![id, data],
                )
                .expect("insert message");
        }

        fn part(&self, id: &str, message: &str, at: i64, data: &str) {
            self.conn()
                .execute(
                    "INSERT INTO part (id, message_id, session_id, time_created, data) VALUES (?1, ?2, 'ses_1', ?3, ?4)",
                    rusqlite::params![id, message, at, data],
                )
                .expect("insert part");
        }

        fn update_part(&self, id: &str, data: &str) {
            self.conn()
                .execute(
                    "UPDATE part SET data = ?2 WHERE id = ?1",
                    rusqlite::params![id, data],
                )
                .expect("update part");
        }

        fn binding(&self) -> Binding {
            Binding::OpencodeSqlite {
                db: self.db.clone(),
                conversation: "ses_1".into(),
            }
        }
    }

    impl Drop for Fixture {
        fn drop(&mut self) {
            std::fs::remove_dir_all(&self.dir).ok();
        }
    }

    fn kinds(events: &[Emitted]) -> Vec<&'static str> {
        events.iter().map(|e| e.event.kind()).collect()
    }

    #[test]
    fn a_conversation_reads_as_a_turn_a_step_and_its_cost() {
        let fx = Fixture::new("turn");
        fx.message("msg_u", r#"{"role":"user"}"#);
        fx.message("msg_a", r#"{"role":"assistant","modelID":"qwen3:8b"}"#);
        fx.part("prt_1", "msg_u", 10, r#"{"type":"text","text":"test"}"#);
        fx.part(
            "prt_2",
            "msg_a",
            20,
            r#"{"type":"step-start","snapshot":"abc"}"#,
        );
        fx.part(
            "prt_3",
            "msg_a",
            30,
            r#"{"type":"reasoning","text":"deciding"}"#,
        );
        fx.part(
            "prt_4",
            "msg_a",
            40,
            r#"{"type":"text","text":"here you go"}"#,
        );
        fx.part(
            "prt_5",
            "msg_a",
            50,
            r#"{"type":"step-finish","reason":"stop","tokens":{"input":2050,"output":201,"reasoning":0,"cache":{"read":0,"write":24472}}}"#,
        );

        let source = OpencodeSqlite::new();
        let (events, cursor) = source.read(&fx.binding(), &String::new()).unwrap();
        assert_eq!(
            kinds(&events),
            [
                "turnStart",
                "step",
                "thinking",
                "assistant",
                "usage",
                "turnEnd"
            ]
        );
        assert_eq!(
            events[4].event,
            TranscriptEvent::Usage {
                step: None,
                usage: TokenUsage {
                    input: 2050,
                    output: 201,
                    cache_read: 0,
                    cache_write: 24472,
                    cache_write_1h: 0,
                    reasoning: 0,
                }
            }
        );
        assert!(events[1..5]
            .iter()
            .all(|e| e.turn.as_deref() == Some("msg_u")));

        // A second pass over an unchanged conversation reads nothing.
        let (again, _) = source.read(&fx.binding(), &cursor).unwrap();
        assert!(again.is_empty());
    }

    #[test]
    fn a_tool_still_running_is_announced_now_and_answered_when_it_finishes() {
        let fx = Fixture::new("pending");
        fx.message("msg_a", r#"{"role":"assistant"}"#);
        fx.part(
            "prt_t",
            "msg_a",
            10,
            r#"{"type":"tool","callID":"call_1","tool":"bash","state":{"status":"running","input":{"command":"cargo test"}}}"#,
        );

        let source = OpencodeSqlite::new();
        let (first, cursor) = source.read(&fx.binding(), &String::new()).unwrap();
        assert_eq!(kinds(&first), ["toolCall"]);
        assert!(
            cursor.contains("prt_t"),
            "the call must be remembered: {cursor}"
        );

        // Nothing new, and the call has not settled: still no result.
        let (idle, cursor) = source.read(&fx.binding(), &cursor).unwrap();
        assert!(idle.is_empty());

        fx.update_part(
            "prt_t",
            r#"{"type":"tool","callID":"call_1","tool":"bash","state":{"status":"completed","input":{"command":"cargo test"},"output":"ok"}}"#,
        );
        let (settled, cursor) = source.read(&fx.binding(), &cursor).unwrap();
        assert_eq!(
            settled.iter().map(|e| e.event.clone()).collect::<Vec<_>>(),
            [TranscriptEvent::ToolResult {
                call: "call_1".into(),
                ok: true,
                output: "ok".into()
            }]
        );
        // And it is not answered twice.
        let (after, _) = source.read(&fx.binding(), &cursor).unwrap();
        assert!(after.is_empty());
    }

    #[test]
    fn a_finished_tool_is_a_call_and_a_result_in_one_pass() {
        let fx = Fixture::new("settled");
        fx.message("msg_a", r#"{"role":"assistant"}"#);
        fx.part(
            "prt_ok",
            "msg_a",
            10,
            r#"{"type":"tool","callID":"c1","tool":"glob","state":{"status":"completed","input":{"pattern":"**/*"},"output":"one/two"}}"#,
        );
        fx.part(
            "prt_bad",
            "msg_a",
            20,
            r#"{"type":"tool","callID":"c2","tool":"read","state":{"status":"error","input":{},"error":"no such file"}}"#,
        );
        let (events, _) = OpencodeSqlite::new()
            .read(&fx.binding(), &String::new())
            .unwrap();
        assert_eq!(
            kinds(&events),
            ["toolCall", "toolResult", "toolCall", "toolResult"]
        );
        assert_eq!(
            events[1].event,
            TranscriptEvent::ToolResult {
                call: "c1".into(),
                ok: true,
                output: "one/two".into()
            }
        );
        assert_eq!(
            events[3].event,
            TranscriptEvent::ToolResult {
                call: "c2".into(),
                ok: false,
                output: "no such file".into()
            }
        );
    }

    #[test]
    fn parts_arriving_between_polls_are_read_once_and_in_order() {
        let fx = Fixture::new("incremental");
        fx.message("msg_u", r#"{"role":"user"}"#);
        fx.message("msg_a", r#"{"role":"assistant"}"#);
        fx.part("prt_1", "msg_u", 10, r#"{"type":"text","text":"first"}"#);
        let source = OpencodeSqlite::new();
        let (_, cursor) = source.read(&fx.binding(), &String::new()).unwrap();

        // Two parts in the same millisecond: the id breaks the tie, and neither is lost.
        fx.part("prt_2", "msg_a", 20, r#"{"type":"text","text":"a"}"#);
        fx.part("prt_3", "msg_a", 20, r#"{"type":"text","text":"b"}"#);
        let (events, cursor) = source.read(&fx.binding(), &cursor).unwrap();
        assert_eq!(kinds(&events), ["assistant", "assistant"]);
        let (again, _) = source.read(&fx.binding(), &cursor).unwrap();
        assert!(again.is_empty(), "a repeated read would duplicate a part");
    }

    #[test]
    fn a_part_shape_we_do_not_know_is_skipped_rather_than_failing_the_read() {
        let fx = Fixture::new("unknown");
        fx.message("msg_a", r#"{"role":"assistant"}"#);
        fx.part(
            "prt_1",
            "msg_a",
            10,
            r#"{"type":"patch","hash":"deadbeef","files":[]}"#,
        );
        fx.part("prt_2", "msg_a", 20, "this is not json");
        fx.part("prt_3", "msg_a", 30, r#"{"type":"somethingNew"}"#);
        fx.part(
            "prt_4",
            "msg_a",
            40,
            r#"{"type":"text","text":"still here"}"#,
        );
        let (events, _) = OpencodeSqlite::new()
            .read(&fx.binding(), &String::new())
            .unwrap();
        assert_eq!(kinds(&events), ["assistant"]);
    }

    #[test]
    fn another_conversation_in_the_same_database_is_not_ours() {
        let fx = Fixture::new("scoped");
        fx.message("msg_a", r#"{"role":"assistant"}"#);
        fx.part("prt_1", "msg_a", 10, r#"{"type":"text","text":"ours"}"#);
        fx.conn()
            .execute_batch(
                "INSERT INTO message VALUES ('msg_o','ses_other',0,'{\"role\":\"assistant\"}');
                 INSERT INTO part VALUES ('prt_o','msg_o','ses_other',20,'{\"type\":\"text\",\"text\":\"theirs\"}');",
            )
            .expect("other conversation");
        let (events, _) = OpencodeSqlite::new()
            .read(&fx.binding(), &String::new())
            .unwrap();
        assert_eq!(events.len(), 1);
        assert_eq!(
            events[0].event,
            TranscriptEvent::Assistant {
                step: None,
                text: "ours".into()
            }
        );
    }

    /// opencode 2.x: the legacy tables exist but are empty; messages are in `session_message`.
    fn v2_fixture(label: &str) -> Fixture {
        let fx = Fixture::new(label);
        fx.conn()
            .execute_batch(
                "CREATE TABLE session_message (id TEXT PRIMARY KEY, session_id TEXT, type TEXT, seq INTEGER, time_created INTEGER, time_updated INTEGER, data TEXT);",
            )
            .expect("v2 schema");
        fx
    }

    fn v2_row(fx: &Fixture, id: &str, kind: &str, seq: i64, data: &str) {
        fx.conn()
            .execute(
                "INSERT OR REPLACE INTO session_message VALUES (?1, 'ses_1', ?2, ?3, ?3, ?3, ?4)",
                rusqlite::params![id, kind, seq, data],
            )
            .expect("insert v2 row");
    }

    #[test]
    fn an_opencode_2_conversation_reads_turns_tools_usage_and_compaction() {
        let fx = v2_fixture("v2");
        v2_row(&fx, "msg_u", "user", 1, r#"{"text":"fix it","files":[]}"#);
        v2_row(
            &fx,
            "msg_sw",
            "model-switched",
            2,
            r#"{"model":{"id":"m2"}}"#,
        );
        v2_row(
            &fx,
            "msg_a1",
            "assistant",
            3,
            r#"{"time":{"created":3,"completed":4},"model":{"id":"k3"},"finish":"tool-calls",
               "content":[{"type":"reasoning","text":"look first"},
                          {"type":"tool","id":"tool_1","name":"bash","state":{"status":"completed","input":{"command":"ls"},"content":[{"type":"text","text":"a.rs"}]}},
                          {"type":"tool","id":"tool_2","name":"read","state":{"status":"error","input":{},"error":{"type":"tool.execution","message":"no such file"}}}],
               "tokens":{"input":100,"output":20,"reasoning":5,"cache":{"read":50,"write":0}}}"#,
        );
        v2_row(
            &fx,
            "msg_a2",
            "assistant",
            4,
            r#"{"time":{"created":5,"completed":6},"model":{"id":"k3"},"finish":"stop",
               "content":[{"type":"text","text":"done"}],"tokens":{"input":1,"output":1,"cache":{"read":0,"write":0}}}"#,
        );
        v2_row(&fx, "msg_i", "idle", 5, r#"{"outcome":"succeeded"}"#);
        v2_row(
            &fx,
            "msg_cf",
            "compaction",
            6,
            r#"{"status":"failed","summary":"partial"}"#,
        );
        v2_row(
            &fx,
            "msg_c",
            "compaction",
            7,
            r#"{"status":"completed","reason":"auto","summary":"Objective\n- fix it"}"#,
        );

        let source = OpencodeSqlite::new();
        let (events, cursor) = source.read(&fx.binding(), &String::new()).unwrap();
        assert_eq!(
            kinds(&events),
            [
                "turnStart",
                "step",
                "thinking",
                "toolCall",
                "toolResult",
                "toolCall",
                "toolResult",
                "usage",
                "step",
                "assistant",
                "usage",
                "turnEnd",
                "turnStart"
            ]
        );
        assert_eq!(
            events[1].event,
            TranscriptEvent::Step {
                step: "msg_a1".into(),
                model: Some("k3".into())
            }
        );
        assert_eq!(
            events[4].event,
            TranscriptEvent::ToolResult {
                call: "tool_1".into(),
                ok: true,
                output: "a.rs".into()
            }
        );
        assert_eq!(
            events[6].event,
            TranscriptEvent::ToolResult {
                call: "tool_2".into(),
                ok: false,
                output: "no such file".into()
            }
        );
        assert_eq!(
            events[7].event,
            TranscriptEvent::Usage {
                step: None,
                usage: TokenUsage {
                    input: 100,
                    output: 20,
                    cache_read: 50,
                    cache_write: 0,
                    cache_write_1h: 0,
                    reasoning: 5
                }
            }
        );
        assert!(events[1..11]
            .iter()
            .all(|e| e.turn.as_deref() == Some("msg_u")));
        // Only the completed compaction, in the shape the Assistant pane draws as a divider.
        let TranscriptEvent::TurnStart { prompt } = &events[12].event else {
            unreachable!()
        };
        assert!(prompt.starts_with("This session is being continued from a previous conversation"));
        assert!(prompt.ends_with("Objective\n- fix it"));
        assert!(!events.iter().any(|e| matches!(&e.event, TranscriptEvent::TurnStart { prompt } if prompt.contains("partial"))));

        let (again, _) = source.read(&fx.binding(), &cursor).unwrap();
        assert!(again.is_empty());
    }

    #[test]
    fn an_opencode_2_step_still_streaming_is_read_as_it_settles_and_never_twice() {
        let fx = v2_fixture("v2-stream");
        v2_row(&fx, "msg_u", "user", 1, r#"{"text":"go"}"#);
        v2_row(
            &fx,
            "msg_a",
            "assistant",
            2,
            r#"{"time":{"created":2},"content":[{"type":"text","text":"work"},
               {"type":"tool","id":"tool_1","name":"bash","state":{"status":"running","input":{"command":"cargo test"}}}]}"#,
        );
        let source = OpencodeSqlite::new();
        let (first, cursor) = source.read(&fx.binding(), &String::new()).unwrap();
        assert_eq!(
            kinds(&first),
            ["turnStart", "step", "assistant", "toolCall"]
        );

        // A user message queued behind the open step waits for it.
        v2_row(&fx, "msg_u2", "user", 3, r#"{"text":"next"}"#);
        let (idle, cursor) = source.read(&fx.binding(), &cursor).unwrap();
        assert!(idle.is_empty(), "{idle:?}");

        v2_row(
            &fx,
            "msg_a",
            "assistant",
            2,
            r#"{"time":{"created":2,"completed":9},"finish":"tool-calls","content":[{"type":"text","text":"work"},
               {"type":"tool","id":"tool_1","name":"bash","state":{"status":"completed","input":{"command":"cargo test"},"content":[{"type":"text","text":"ok"}]}},
               {"type":"text","text":"passed"}],"tokens":{"input":3,"output":4}}"#,
        );
        let (settled, cursor) = source.read(&fx.binding(), &cursor).unwrap();
        assert_eq!(
            kinds(&settled),
            ["toolResult", "assistant", "usage", "turnEnd", "turnStart"]
        );
        let (after, _) = source.read(&fx.binding(), &cursor).unwrap();
        assert!(after.is_empty());
    }

    #[test]
    fn a_missing_database_is_no_binding_and_never_a_created_file() {
        let path = std::env::temp_dir().join("juancoded-transcripts-absent.db");
        std::fs::remove_file(&path).ok();
        let source = OpencodeSqlite::with_db(&path);
        assert_eq!(
            source.bind(&BindRequest {
                session: "s1".into(),
                provider: "opencode".into(),
                cwd: "/tmp".into(),
                cli_session_id: Some("ses_1".into()),
            }),
            None
        );
        // And reading a binding whose file has since gone is empty, not an error.
        let binding = Binding::OpencodeSqlite {
            db: path.clone(),
            conversation: "ses_1".into(),
        };
        assert!(source.read(&binding, &String::new()).unwrap().0.is_empty());
        assert!(!path.exists(), "reading a store must never create it");
    }

    #[test]
    fn a_session_with_no_discovered_id_yet_does_not_bind() {
        let fx = Fixture::new("noid");
        let source = OpencodeSqlite::with_db(&fx.db);
        let mut req = BindRequest {
            session: "s1".into(),
            provider: "opencode".into(),
            cwd: "/tmp".into(),
            cli_session_id: None,
        };
        assert_eq!(source.bind(&req), None);
        req.cli_session_id = Some("ses_1".into());
        assert_eq!(source.bind(&req), Some(fx.binding()));
        // And a claude session is not this source's business.
        req.provider = "claude".into();
        assert_eq!(source.bind(&req), None);
    }
}
