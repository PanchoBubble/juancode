//! A standalone note: a global record of its own, unlike a chain's notes log.

use serde::{Deserialize, Serialize};

pub const MAX_NOTE_TITLE_BYTES: usize = 500;
pub const MAX_NOTE_BODY_BYTES: usize = 1024 * 1024;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "lowercase")]
pub enum NoteState {
    #[default]
    Active,
    Archived,
    Trashed,
}

impl NoteState {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Active => "active",
            Self::Archived => "archived",
            Self::Trashed => "trashed",
        }
    }

    pub fn parse(value: &str) -> Option<Self> {
        match value {
            "active" => Some(Self::Active),
            "archived" => Some(Self::Archived),
            "trashed" => Some(Self::Trashed),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Note {
    pub id: String,
    pub title: String,
    pub body: String,
    pub target_date: Option<String>,
    pub project_cwd: Option<String>,
    pub beads_issue_id: Option<String>,
    pub chain_id: Option<String>,
    pub state: NoteState,
    pub created_at: i64,
    pub updated_at: i64,
    pub revision: i64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct NoteFields {
    pub title: String,
    pub body: String,
    pub target_date: Option<String>,
    pub project_cwd: Option<String>,
    pub beads_issue_id: Option<String>,
    pub chain_id: Option<String>,
    pub state: NoteState,
}

impl Note {
    /// The mutable half, as a full-replacement update carries it.
    pub fn fields(&self) -> NoteFields {
        NoteFields {
            title: self.title.clone(),
            body: self.body.clone(),
            target_date: self.target_date.clone(),
            project_cwd: self.project_cwd.clone(),
            beads_issue_id: self.beads_issue_id.clone(),
            chain_id: self.chain_id.clone(),
            state: self.state,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NoteValidationError {
    pub field: &'static str,
}

pub fn validate_note(fields: &NoteFields) -> Result<(), NoteValidationError> {
    if fields.title.len() > MAX_NOTE_TITLE_BYTES {
        return Err(NoteValidationError { field: "title" });
    }
    if fields.body.len() > MAX_NOTE_BODY_BYTES {
        return Err(NoteValidationError { field: "body" });
    }
    if fields.title.trim().is_empty() && fields.body.trim().is_empty() {
        return Err(NoteValidationError { field: "body" });
    }
    if fields
        .target_date
        .as_deref()
        .is_some_and(|date| !valid_date(date))
    {
        return Err(NoteValidationError {
            field: "targetDate",
        });
    }
    if fields
        .project_cwd
        .as_deref()
        .is_some_and(|cwd| cwd.is_empty() || !cwd.starts_with('/') || cwd.as_bytes().contains(&0))
    {
        return Err(NoteValidationError {
            field: "projectCwd",
        });
    }
    Ok(())
}

pub fn valid_date(value: &str) -> bool {
    let bytes = value.as_bytes();
    if bytes.len() != 10 || bytes[4] != b'-' || bytes[7] != b'-' {
        return false;
    }
    let number = |from: usize, to: usize| -> Option<u32> {
        let part = bytes.get(from..to)?;
        if !part.iter().all(u8::is_ascii_digit) {
            return None;
        }
        std::str::from_utf8(part).ok()?.parse().ok()
    };
    let Some(year) = number(0, 4) else {
        return false;
    };
    let Some(month) = number(5, 7) else {
        return false;
    };
    let Some(day) = number(8, 10) else {
        return false;
    };
    if year == 0 || !(1..=12).contains(&month) {
        return false;
    }
    let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0);
    let days = match month {
        2 if leap => 29,
        2 => 28,
        4 | 6 | 9 | 11 => 30,
        _ => 31,
    };
    (1..=days).contains(&day)
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct NoteSessionLink {
    pub id: String,
    pub note_id: String,
    pub note_revision: i64,
    pub note_snapshot: Note,
    pub dispatch_id: String,
    pub session_id: Option<String>,
    pub created_at: i64,
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fields() -> NoteFields {
        NoteFields {
            title: "Release".into(),
            body: "Ship the notes backend".into(),
            target_date: Some("2028-02-29".into()),
            project_cwd: Some("/repo".into()),
            beads_issue_id: Some("juancode-29s.2".into()),
            chain_id: None,
            state: NoteState::Active,
        }
    }

    #[test]
    fn note_json_uses_the_shared_wire_names_and_nullable_fields() {
        let note = Note {
            id: "n1".into(),
            title: fields().title,
            body: fields().body,
            target_date: None,
            project_cwd: None,
            beads_issue_id: None,
            chain_id: None,
            state: NoteState::Active,
            created_at: 1,
            updated_at: 2,
            revision: 1,
        };
        assert_eq!(
            serde_json::to_value(note).unwrap(),
            serde_json::json!({
                "id":"n1", "title":"Release", "body":"Ship the notes backend",
                "targetDate":null, "projectCwd":null, "beadsIssueId":null,
                "chainId":null, "state":"active", "createdAt":1, "updatedAt":2,
                "revision":1
            })
        );
    }

    #[test]
    fn target_dates_are_real_calendar_dates_not_timestamps() {
        for valid in ["2024-02-29", "2000-02-29", "2026-11-02"] {
            let mut input = fields();
            input.target_date = Some(valid.into());
            assert_eq!(validate_note(&input), Ok(()), "{valid}");
        }
        for invalid in [
            "2023-02-29",
            "1900-02-29",
            "2026-13-01",
            "2026-00-01",
            "2026-01-00",
            "2026-04-31",
            "2026-1-01",
            "2026-01-01T00:00:00Z",
            "0000-01-01",
        ] {
            let mut input = fields();
            input.target_date = Some(invalid.into());
            assert_eq!(
                validate_note(&input),
                Err(NoteValidationError {
                    field: "targetDate"
                }),
                "{invalid}"
            );
        }
    }

    #[test]
    fn empty_notes_bad_paths_and_oversized_text_are_refused() {
        let mut input = fields();
        input.title.clear();
        input.body = "  \n".into();
        assert!(validate_note(&input).is_err());
        let mut input = fields();
        input.project_cwd = Some("relative/path".into());
        assert_eq!(
            validate_note(&input),
            Err(NoteValidationError {
                field: "projectCwd"
            })
        );
        let mut input = fields();
        input.title = "é".repeat(MAX_NOTE_TITLE_BYTES);
        assert_eq!(
            validate_note(&input),
            Err(NoteValidationError { field: "title" })
        );
    }
}
