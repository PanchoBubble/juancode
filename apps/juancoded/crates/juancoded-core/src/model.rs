//! Wire model types, mirrored field-for-field from `JuancodeWire/Protocol.swift`.
//! The JSON these produce is consumed by clients written against the Swift core,
//! so field names, casing and enum spellings are protocol, not taste.

use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ProviderId {
    Claude,
    Codex,
    Opencode,
    Kimi,
    Antigravity,
    Cursor,
}

impl ProviderId {
    pub fn parse(raw: &str) -> Option<Self> {
        match raw {
            "claude" => Some(Self::Claude),
            "codex" => Some(Self::Codex),
            "opencode" => Some(Self::Opencode),
            "kimi" => Some(Self::Kimi),
            "antigravity" => Some(Self::Antigravity),
            "cursor" => Some(Self::Cursor),
            _ => None,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Claude => "claude",
            Self::Codex => "codex",
            Self::Opencode => "opencode",
            Self::Kimi => "kimi",
            Self::Antigravity => "antigravity",
            Self::Cursor => "cursor",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SessionActivity {
    Busy,
    Idle,
    WaitingInput,
}

impl SessionActivity {
    /// The wire spelling, for a log field or a veto reason. Deliberately the same
    /// string serde emits, so a line in the daemon log and a frame on the socket
    /// cannot disagree about what a session was doing.
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Busy => "busy",
            Self::Idle => "idle",
            Self::WaitingInput => "waiting_input",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum SessionStatus {
    Running,
    Exited,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum SessionKind {
    Agent,
    Editor,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SessionUsage {
    pub input_tokens: i64,
    pub output_tokens: i64,
    pub cache_read_tokens: i64,
    pub cache_write_tokens: i64,
    pub total_tokens: i64,
    pub cost_usd: Option<f64>,
    /// What the *live* conversation currently occupies of the model's window: the
    /// newest request's input + cache read + cache write, which is
    /// exactly what the next one has to re-send. Codex reports its latest request
    /// total (input + output) directly. Distinct from the cumulative
    /// `input_tokens`, which only ever grows, and it comes back down when the CLI
    /// compacts. `None` until a request lands.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub context_tokens: Option<i64>,
    /// The window `context_tokens` is measured against, reported by the CLI when
    /// available (Codex), otherwise from `crate::pricing`. `None`
    /// for a model we have no window for — the percentage is then not computable, which
    /// is deliberately different from 0%.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub context_window: Option<i64>,
    /// The model of the newest billed request, as the transcript names it (a `/model`
    /// switch moves it; `pinned_model` does not). Rides here because `usage` is already
    /// persisted as JSON and broadcast with every row change. `None` until a request lands.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
}

/// `SessionMeta` — the session row every client renders. `skipPermissions`,
/// `archived`, `dormant` and `kind` are always emitted (the Swift encoder does the
/// same); the optionals are omitted when absent so older clients ignore them.
///
/// `title_is_manual` is the one field that is NOT on the wire, and it is here rather
/// than in a map beside the registry because it travels with the row: it is persisted
/// in the same upsert, restored by the same hydrate, and carried through
/// `restart_fresh` by the same `SessionMeta`, so there is no second store to keep in
/// agreement. It stays off the wire because no client acts on it — the pin's whole job
/// is to stop THIS core adopting an OSC title over a name a person chose, and a client
/// that was told about it could only mirror a decision it does not make (the Swift
/// core keeps the identical flag private to `Session`, and would have nothing to put
/// in the field).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SessionMeta {
    pub id: String,
    pub provider: ProviderId,
    pub cwd: String,
    pub title: String,
    pub status: SessionStatus,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub exit_code: Option<i32>,
    /// ms since epoch, matching the TS `Date.now()` shape.
    pub created_at: i64,
    pub updated_at: i64,
    /// ms since epoch of the CLI's newest transcript record. Unlike `updated_at`, no
    /// resume, exit, daemon restart or row edit moves it.
    #[serde(default)]
    pub last_activity_at: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cli_session_id: Option<String>,
    pub skip_permissions: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub worktree_path: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub usage: Option<SessionUsage>,
    pub archived: bool,
    pub dormant: bool,
    /// The title came from a person, so nothing derived may replace it. Daemon-only:
    /// see the type's doc comment for why it is a field and why it is not on the wire.
    #[serde(skip)]
    pub title_is_manual: bool,
    pub kind: SessionKind,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub parent_session_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub dispatch_id: Option<String>,
    /// The preset name the session was created with (`create.preset`), so a handoff
    /// successor can be started with the same instruction set. The name only: the body
    /// is read from the preset directory at spawn time and is not recorded.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub preset: Option<String>,
    /// The model the session was created pinned to (`create.model`). What the CLI is
    /// running NOW can differ (a `/model` switch), which only its transcript knows.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub pinned_model: Option<String>,
    /// The branch this session was on when a full pool reclaimed its tree. Its
    /// conversation and commits outlived the slot, so a reactivate checks this branch
    /// out into a fresh slot and resumes there. Daemon-only, like `title_is_manual`:
    /// a client sees `cwd` at the repo root and no `worktree_path`, which is true.
    #[serde(skip)]
    pub parked_branch: Option<String>,
    /// How the create's initial prompt fared, for a session created with one. On the
    /// row, not only in an error frame to the asker: a dispatcher hangs up at `created`,
    /// long before a CLI has booted far enough to be typed into.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub prompt_delivery: Option<PromptDelivery>,
    /// The session this one took over from in a context handover (`create.successorOf`,
    /// juancode-hd99.9): authoritative lineage, recorded when the successor is created,
    /// never read back out of a note or a handoff record.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub successor_of: Option<String>,
}

/// Where a seeded create's initial prompt stands. `Submitted` is the CLI taking it, not
/// the task being done; `verified` says whether the text was seen in the box before the
/// Enter. `Failed` means bytes may be on screen, so nothing may re-send it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PromptDeliveryState {
    Pending,
    Submitted,
    Refused,
    Failed,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PromptDelivery {
    pub state: PromptDeliveryState,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub verified: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
    /// ms since epoch of the last state change.
    pub at: i64,
}

impl SessionMeta {
    pub fn new(
        id: String,
        provider: ProviderId,
        cwd: String,
        title: String,
        now_ms: i64,
        skip_permissions: bool,
    ) -> Self {
        Self {
            id,
            provider,
            cwd,
            title,
            status: SessionStatus::Running,
            exit_code: None,
            created_at: now_ms,
            updated_at: now_ms,
            last_activity_at: now_ms,
            cli_session_id: None,
            skip_permissions,
            worktree_path: None,
            usage: None,
            archived: false,
            dormant: false,
            title_is_manual: false,
            kind: SessionKind::Agent,
            parent_session_id: None,
            dispatch_id: None,
            preset: None,
            pinned_model: None,
            parked_branch: None,
            prompt_delivery: None,
            successor_of: None,
        }
    }

    /// The directory an agent is actually working in.
    pub fn effective_cwd(&self) -> &str {
        self.worktree_path.as_deref().unwrap_or(&self.cwd)
    }
}

/// ms since the unix epoch — the timestamp shape every wire field uses.
pub fn now_ms() -> i64 {
    use std::time::{SystemTime, UNIX_EPOCH};
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or_default()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn enum_spellings_match_the_swift_wire() {
        assert_eq!(
            serde_json::to_string(&ProviderId::Claude).unwrap(),
            r#""claude""#
        );
        assert_eq!(
            serde_json::to_string(&SessionActivity::WaitingInput).unwrap(),
            r#""waiting_input""#
        );
        assert_eq!(
            serde_json::to_string(&SessionStatus::Exited).unwrap(),
            r#""exited""#
        );
        assert_eq!(
            serde_json::to_string(&SessionKind::Editor).unwrap(),
            r#""editor""#
        );
    }

    #[test]
    fn meta_omits_absent_optionals_and_camel_cases_the_rest() {
        let meta = SessionMeta::new(
            "s1".into(),
            ProviderId::Claude,
            "/tmp".into(),
            "tmp".into(),
            1_700_000_000_000,
            false,
        );
        let json = serde_json::to_value(&meta).unwrap();
        assert_eq!(json["createdAt"], 1_700_000_000_000i64);
        assert_eq!(json["skipPermissions"], false);
        assert_eq!(json["kind"], "agent");
        assert!(json.get("exitCode").is_none());
        assert!(json.get("cliSessionId").is_none());
        assert!(json.get("preset").is_none());
        assert!(json.get("pinnedModel").is_none());
        // Daemon-only. A client cannot act on the pin, and a field it would have to
        // ignore is a field the other core would have to invent something to put in.
        assert!(json.get("titleIsManual").is_none());
    }
}
