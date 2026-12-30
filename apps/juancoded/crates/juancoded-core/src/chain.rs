//! Chains: named, cross-project groups of related work.
//!
//! A chain has a stable UUID and a display name. The slug remains a compatibility
//! routing key for saved links; new named chains use their UUID. What it groups are
//! *members* — agent sessions (an Oracle is one of those, distinguished by its cwd
//! and nothing else), tracked PRs, beads issues and Linear tickets — and an item is in
//! at most one chain. Tagging an item that is already in a chain moves it.
//!
//! The types here are the model and its rules. Where the rows live is
//! `juancoded-persistence::chain_store`, and who mutates them and tells every client is
//! `juancoded-server::chains`.

use serde::{Deserialize, Serialize};

/// A durable transfer of responsibility within a chain. Beads remains the issue
/// tracker; `beads_issue` is only a link to its authoritative record.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Handoff {
    pub id: String,
    pub chain_slug: String,
    pub source: HandoffOwner,
    pub target: HandoffOwner,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub beads_issue: Option<String>,
    pub summary: String,
    #[serde(default)]
    pub created_at: i64,
    #[serde(default)]
    pub updated_at: i64,
    #[serde(default)]
    pub state: HandoffState,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub closure_reason: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub predecessor_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub successor_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub evidence_ref: Option<String>,
    #[serde(default)]
    pub delivery: HandoffDelivery,
}

impl Handoff {
    pub fn answer_recipient(&self) -> Option<&str> {
        let (HandoffOwner::Session(asker), HandoffOwner::Human) = (&self.source, &self.target)
        else {
            return None;
        };
        // Match the durable notification header written by session-notifications.ts.
        let is_update = self.summary.split_once('\n').is_some_and(|(header, _)| {
            header
                .strip_prefix(&format!("Result of session {asker} ("))
                .is_some_and(|rest| !rest.starts_with("waiting_input) for "))
                && header.ends_with(
                    ", which is no longer running (exited or asleep), so no agent received it:",
                )
        });
        (!is_update).then_some(asker.as_str())
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", content = "sessionId", rename_all = "snake_case")]
pub enum HandoffOwner {
    Human,
    Session(String),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "snake_case")]
pub enum HandoffState {
    #[default]
    Pending,
    Acknowledged,
    Closed,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "snake_case")]
pub enum HandoffDelivery {
    #[default]
    NotSent,
    /// Reserved before touching the session queue. After a crash this means
    /// submission is uncertain, so recovery must not replay the answer.
    Submitting,
    Sent,
}

/// The longest slug a chain may have. A badge draws the whole slug, so this is a
/// layout bound as much as a sanity one.
pub const MAX_SLUG_LEN: usize = 48;

/// Whether a chain is still being worked. A closed chain keeps its members — closing is
/// "this is done", not "forget this" — and can be reopened.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ChainState {
    Active,
    Inactive,
}

impl ChainState {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Active => "active",
            Self::Inactive => "inactive",
        }
    }

    pub fn parse(s: &str) -> Option<Self> {
        match s {
            "active" => Some(Self::Active),
            "inactive" => Some(Self::Inactive),
            _ => None,
        }
    }
}

/// How long a chain may go without any activity before the daemon closes it
/// (juancode-o3vs). Activity in it afterwards reopens it.
pub const IDLE_CLOSE_MS: i64 = 12 * 60 * 60 * 1000;

/// What a member is. The `ref` that goes with it is the id that kind already has
/// everywhere else, never one minted for chains:
///
/// | kind | ref |
/// | --- | --- |
/// | `session` | the session id (Oracles included) |
/// | `tracked_pr` | the tracked PR's key, `<cwd>#<number>` (`TrackedPr::key`) |
/// | `beads` | the issue id, e.g. `juancode-dbo.1` |
/// | `linear` | the issue identifier, e.g. `ENG-123` |
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ChainMemberKind {
    Session,
    TrackedPr,
    Beads,
    Linear,
    Note,
}

impl ChainMemberKind {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Session => "session",
            Self::TrackedPr => "tracked_pr",
            Self::Beads => "beads",
            Self::Linear => "linear",
            Self::Note => "note",
        }
    }

    pub fn parse(s: &str) -> Option<Self> {
        match s {
            "session" => Some(Self::Session),
            "tracked_pr" => Some(Self::TrackedPr),
            "beads" => Some(Self::Beads),
            "linear" => Some(Self::Linear),
            "note" => Some(Self::Note),
            _ => None,
        }
    }
}

/// One item in a chain.
///
/// `title` and `url` are a snapshot taken when the item was tagged, for the kinds this
/// daemon cannot look up by itself (a beads issue, a Linear ticket). A session's title
/// lives on its `SessionMeta` and is not copied here; a client draws the live one.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ChainMember {
    pub kind: ChainMemberKind,
    #[serde(rename = "ref")]
    pub ref_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub url: Option<String>,
    /// Epoch ms the item joined THIS chain. A move restamps it; re-tagging it into the
    /// chain it is already in does not.
    pub added_at: i64,
    /// Whether the work is finished, for the kinds whose state only a client can see:
    /// a beads issue or a Linear ticket that was closed, as the client last reported
    /// it. Always `false` for a session or a tracked PR — the daemon reads those itself
    /// (see [`MemberStatus`]) and storing a copy would be a second answer that drifts.
    /// On the wire only while `true`.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub done: bool,
    /// What this member does in the chain (`orchestrator`, `planner`, `implementer`,
    /// `tester`, ...), set by the dispatch that created it. A label only: an unroled
    /// chain is a plain group, and the daemon attaches no behaviour to the value.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub role: Option<String>,
    /// The ticket id this session member works (e.g. `p-1.2`), set by the
    /// dispatch or `setChainMember`. On the wire only when set; ignored for non-session
    /// members.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ticket: Option<String>,
}

impl ChainMember {
    /// Whether the kind is one whose done-state a client reports, rather than one the
    /// daemon reads for itself.
    pub fn is_reported(kind: ChainMemberKind) -> bool {
        matches!(kind, ChainMemberKind::Beads | ChainMemberKind::Linear)
    }
}

/// What the daemon knows about a member it can see for itself.
///
/// The auto-close rule (`juancoded-server::chains`) is "every member is finished", and
/// this is the per-kind meaning of finished, kept beside the model so the rule is
/// testable without a registry or a poller.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MemberStatus {
    /// Still being worked, or not knowable — which is treated the same, so a chain is
    /// never closed on a guess.
    Live,
    Finished,
}

impl Chain {
    /// This chain as a client that predates notes can read it: those decode a member
    /// kind strictly and would drop the whole chain over one note.
    pub fn without_notes(&self) -> Self {
        let mut chain = self.clone();
        chain.members.retain(|m| m.kind != ChainMemberKind::Note);
        chain
    }

    /// Whether this chain is one auto-close should close: active, not empty, and every
    /// member finished. An empty chain never qualifies, so a chain that was just
    /// created (or emptied) stays open until somebody closes it.
    pub fn all_finished(&self, status: impl Fn(&ChainMember) -> MemberStatus) -> bool {
        self.state == ChainState::Active
            && !self.members.is_empty()
            && self
                .members
                .iter()
                .all(|m| status(m) == MemberStatus::Finished)
    }
}

/// A chain and everything in it, members in the order they joined.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Chain {
    pub id: String,
    pub name: String,
    pub slug: String,
    pub state: ChainState,
    pub created_at: i64,
    /// When it was last closed. `None` while active; a reopen clears it.
    pub closed_at: Option<i64>,
    pub members: Vec<ChainMember>,
    /// The chain this one nests under (its slug): a sub-orchestrator's chain names the
    /// chain it was dispatched from (juancode-8oa5.9). Never a cycle. On the wire only
    /// when set, so a client that does not know it sees a top-level chain.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub parent: Option<String>,
    /// The beads epic this chain drives (juancode-gxoe.1), set by the Start-loop
    /// orchestrator dispatch that started it. On the wire only when set.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub epic: Option<String>,
    /// Epoch ms it was pinned (juancode-lrb3.1); orders the sidebar's Pinned section.
    /// `None` is not pinned. On the wire only when set.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pinned_at: Option<i64>,
    /// What every member starts from (juancode-lrb3.1), at most 1200 chars. On the wire
    /// only when set.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub brief: Option<String>,
    /// Epoch ms of the last activity the daemon recorded for it (a member session
    /// working, a reopen); 0 for none. Daemon-only.
    #[serde(skip)]
    pub active_at: i64,
    /// Closed by the idle rule rather than by hand or by its members finishing, so
    /// activity in it reopens it. Daemon-only.
    #[serde(skip)]
    pub idle_closed: bool,
}

impl Chain {
    /// When this chain last showed any sign of life: created, a member joined, or the
    /// recorded activity — whichever is latest.
    pub fn last_active(&self) -> i64 {
        self.members
            .iter()
            .map(|m| m.added_at)
            .chain([self.created_at, self.active_at])
            .max()
            .unwrap_or(0)
    }
}

/// Why a slug was refused. The `code` is what goes on the wire.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SlugError(pub &'static str);

/// Check a slug: lowercase ASCII letters and digits in dash-separated words, no
/// leading, trailing or doubled dash, at most [`MAX_SLUG_LEN`] long.
///
/// Refused rather than normalised. A client that sent `Auth Rewrite` and got back
/// `auth-rewrite` would hold a name it never chose, and two clients normalising
/// differently is exactly the disagreement an immutable id exists to rule out. The
/// normalising belongs in the UI that offers the name, before it is a name.
pub fn validate_slug(slug: &str) -> Result<(), SlugError> {
    if slug.is_empty() {
        return Err(SlugError("chain-slug-empty"));
    }
    if slug.len() > MAX_SLUG_LEN {
        return Err(SlugError("chain-slug-too-long"));
    }
    let words_ok = slug.split('-').all(|word| {
        !word.is_empty()
            && word
                .bytes()
                .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit())
    });
    if !words_ok {
        return Err(SlugError("chain-slug-invalid"));
    }
    Ok(())
}

/// Make a slug out of free text, for a chain the daemon names itself (a dispatch from a
/// session in no chain starts one, named after that session). Lowercase ASCII words,
/// everything else a separator, cut at a word boundary to leave `room` bytes of
/// [`MAX_SLUG_LEN`] for a `-2` style suffix. `None` when nothing of the text survives.
pub fn slug_from_text(text: &str, room: usize) -> Option<String> {
    let limit = MAX_SLUG_LEN.saturating_sub(room);
    let mut slug = String::new();
    for word in text
        .split(|c: char| !c.is_ascii_alphanumeric())
        .filter(|w| !w.is_empty())
    {
        let word = word.to_ascii_lowercase();
        let needed = if slug.is_empty() {
            word.len()
        } else {
            word.len() + 1
        };
        if slug.len() + needed > limit {
            if slug.is_empty() {
                slug.push_str(&word[..limit]);
            }
            break;
        }
        if !slug.is_empty() {
            slug.push('-');
        }
        slug.push_str(&word);
    }
    (!slug.is_empty()).then_some(slug)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn free_text_becomes_a_valid_slug_cut_at_a_word() {
        assert_eq!(
            slug_from_text("Fix the Auth_Rewrite (v2)!", 4).as_deref(),
            Some("fix-the-auth-rewrite-v2")
        );
        assert_eq!(slug_from_text("  ¿qué?  ", 4).as_deref(), Some("qu"));
        assert_eq!(slug_from_text("—", 4), None);
        let long = "word ".repeat(30);
        let slug = slug_from_text(&long, 4).unwrap();
        assert!(
            slug.len() <= MAX_SLUG_LEN - 4 && !slug.ends_with('-'),
            "{slug}"
        );
        let one = slug_from_text(&"a".repeat(100), 4).unwrap();
        assert_eq!(one.len(), MAX_SLUG_LEN - 4);
        for s in [slug, one] {
            assert_eq!(validate_slug(&s), Ok(()));
        }
    }

    #[test]
    fn a_slug_is_lowercase_words_joined_by_single_dashes() {
        for ok in ["auth-rewrite", "a", "v2", "q4-2026-launch", "x-1-y"] {
            assert_eq!(validate_slug(ok), Ok(()), "{ok}");
        }
        for (bad, code) in [
            ("", "chain-slug-empty"),
            ("Auth-Rewrite", "chain-slug-invalid"),
            ("auth rewrite", "chain-slug-invalid"),
            ("-auth", "chain-slug-invalid"),
            ("auth-", "chain-slug-invalid"),
            ("auth--rewrite", "chain-slug-invalid"),
            ("auth_rewrite", "chain-slug-invalid"),
            ("authé", "chain-slug-invalid"),
        ] {
            assert_eq!(validate_slug(bad), Err(SlugError(code)), "{bad:?}");
        }
        assert_eq!(
            validate_slug(&"a".repeat(MAX_SLUG_LEN + 1)),
            Err(SlugError("chain-slug-too-long"))
        );
        assert_eq!(validate_slug(&"a".repeat(MAX_SLUG_LEN)), Ok(()));
    }

    #[test]
    fn kinds_and_states_round_trip_through_their_wire_spelling() {
        for kind in [
            ChainMemberKind::Session,
            ChainMemberKind::TrackedPr,
            ChainMemberKind::Beads,
            ChainMemberKind::Linear,
        ] {
            assert_eq!(ChainMemberKind::parse(kind.as_str()), Some(kind));
            assert_eq!(
                serde_json::to_value(kind).unwrap(),
                serde_json::Value::String(kind.as_str().into())
            );
        }
        for state in [ChainState::Active, ChainState::Inactive] {
            assert_eq!(ChainState::parse(state.as_str()), Some(state));
        }
        assert_eq!(ChainMemberKind::parse("pr"), None);
    }

    #[test]
    fn a_member_serialises_ref_under_its_wire_name() {
        let member = ChainMember {
            kind: ChainMemberKind::Beads,
            ref_id: "juancode-dbo.1".into(),
            title: Some("Chains core".into()),
            url: None,
            added_at: 7,
            done: false,
            role: None,
            ticket: None,
        };
        let v = serde_json::to_value(&member).unwrap();
        assert_eq!(
            v,
            serde_json::json!({
                "kind": "beads", "ref": "juancode-dbo.1", "title": "Chains core", "addedAt": 7
            })
        );
        let done = ChainMember {
            done: true,
            role: None,
            ticket: Some("juancode-irrp".into()),
            ..member
        };
        let done_v = serde_json::to_value(&done).unwrap();
        assert_eq!(done_v["done"], true);
        assert_eq!(done_v["ticket"], "juancode-irrp");
    }

    #[test]
    fn only_an_active_chain_with_every_member_finished_qualifies_for_auto_close() {
        let member = |ref_id: &str| ChainMember {
            kind: ChainMemberKind::Beads,
            ref_id: ref_id.into(),
            title: None,
            url: None,
            added_at: 1,
            done: false,
            role: None,
            ticket: None,
        };
        let mut chain = Chain {
            id: "test-id".into(),
            name: "Test".into(),
            slug: "a".into(),
            state: ChainState::Active,
            created_at: 1,
            closed_at: None,
            parent: None,
            epic: None,
            pinned_at: None,
            brief: None,
            members: Vec::new(),
            active_at: 0,
            idle_closed: false,
        };
        let finished = |_: &ChainMember| MemberStatus::Finished;
        assert!(
            !chain.all_finished(finished),
            "an empty chain never closes itself"
        );
        chain.members = vec![member("x-1"), member("x-2")];
        assert!(chain.all_finished(finished));
        assert!(!chain.all_finished(|m| if m.ref_id == "x-2" {
            MemberStatus::Live
        } else {
            MemberStatus::Finished
        }));
        chain.state = ChainState::Inactive;
        assert!(
            !chain.all_finished(finished),
            "a closed chain is not closed twice"
        );
    }
}
