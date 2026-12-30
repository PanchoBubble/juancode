//! Notes: the standalone, revision-checked note store (migration 29). Not a chain's
//! notes log (`chain_note`), which the oracle sidecar keeps in files of its own.
//!
//! A note's chain is never stored here: it is the `chain_members` row with
//! `kind = 'note'`, written in the same transaction as the note.

use anyhow::Result;
// IMMEDIATE transactions for the reason chain_store.rs gives: read-then-write.
use rusqlite::{params, Connection, OptionalExtension, TransactionBehavior};

use juancoded_core::note::{validate_note, Note, NoteFields, NoteSessionLink, NoteState};

use crate::SqliteStore;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NoteSearch {
    pub query: Option<String>,
    pub state: Option<NoteState>,
    pub chain_id: Option<String>,
    pub target_date_from: Option<String>,
    pub target_date_to: Option<String>,
    pub limit: usize,
    pub offset: usize,
}

impl Default for NoteSearch {
    fn default() -> Self {
        Self {
            query: None,
            state: Some(NoteState::Active),
            chain_id: None,
            target_date_from: None,
            target_date_to: None,
            limit: 50,
            offset: 0,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NoteSearchResult {
    pub notes: Vec<Note>,
    pub total: usize,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NoteMutation {
    pub note: Note,
    pub previous_chain_slug: Option<String>,
    pub current_chain_slug: Option<String>,
    pub chain_changed: bool,
    pub changed: bool,
}

pub trait NoteStore: Send + Sync {
    fn notes(&self) -> Result<Vec<Note>>;
    fn note(&self, id: &str) -> Result<Option<Note>>;
    fn search_notes(&self, search: &NoteSearch) -> Result<NoteSearchResult>;
    fn create_note(&self, fields: &NoteFields, at: i64) -> Result<NoteMutation>;
    fn update_note(
        &self,
        id: &str,
        revision: i64,
        fields: &NoteFields,
        at: i64,
    ) -> Result<NoteMutation>;

    fn record_note_session_link(&self, link: &NoteSessionLink) -> Result<bool>;
    fn attach_note_session(&self, dispatch_id: &str, session_id: &str) -> Result<bool>;
    fn note_session_links(&self, note_id: &str) -> Result<Vec<NoteSessionLink>>;
}

const NOTE_COLUMNS: &str = "n.id, n.title, n.body, n.target_date, n.project_cwd, \
     n.beads_issue_id, c.id, n.state, n.created_at, n.updated_at, n.revision, m.chain_slug";
const NOTE_JOINS: &str = "FROM notes n \
     LEFT JOIN chain_members m ON m.kind='note' AND m.ref=n.id \
     LEFT JOIN chains c ON c.slug=m.chain_slug";

fn note_from_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<(Note, Option<String>)> {
    let state: String = row.get(7)?;
    let note = Note {
        id: row.get(0)?,
        title: row.get(1)?,
        body: row.get(2)?,
        target_date: row.get(3)?,
        project_cwd: row.get(4)?,
        beads_issue_id: row.get(5)?,
        chain_id: row.get(6)?,
        state: NoteState::parse(&state).ok_or(rusqlite::Error::InvalidQuery)?,
        created_at: row.get(8)?,
        updated_at: row.get(9)?,
        revision: row.get(10)?,
    };
    Ok((note, row.get(11)?))
}

fn notes_with(
    conn: &Connection,
    suffix: &str,
    params: &[&dyn rusqlite::ToSql],
) -> Result<Vec<(Note, Option<String>)>> {
    let sql = format!("SELECT {NOTE_COLUMNS} {NOTE_JOINS} {suffix}");
    let mut stmt = conn.prepare(&sql)?;
    let rows = stmt.query_map(params, note_from_row)?;
    Ok(rows.collect::<rusqlite::Result<Vec<_>>>()?)
}

fn resolve_chain(conn: &Connection, id: &str) -> Result<Option<(String, String)>> {
    Ok(conn
        .query_row(
            "SELECT slug, id FROM chains WHERE id=?1 OR slug=?1 ORDER BY id=?1 DESC LIMIT 1",
            [id],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .optional()?)
}

fn set_membership(
    tx: &rusqlite::Transaction<'_>,
    note_id: &str,
    chain_slug: Option<&str>,
    at: i64,
) -> Result<()> {
    if let Some(slug) = chain_slug {
        tx.execute(
            "INSERT INTO chain_members(kind,ref,chain_slug,title,url,added_at,done) \
             VALUES('note',?1,?2,NULL,NULL,?3,0) \
             ON CONFLICT(kind,ref) DO UPDATE SET chain_slug=excluded.chain_slug, \
             title=NULL, url=NULL, added_at=excluded.added_at, done=0",
            params![note_id, slug, at],
        )?;
    } else {
        tx.execute(
            "DELETE FROM chain_members WHERE kind='note' AND ref=?1",
            [note_id],
        )?;
    }
    Ok(())
}

fn fields_match(note: &Note, fields: &NoteFields) -> bool {
    note.title == fields.title
        && note.body == fields.body
        && note.target_date == fields.target_date
        && note.project_cwd == fields.project_cwd
        && note.beads_issue_id == fields.beads_issue_id
        && note.state == fields.state
}

impl NoteStore for SqliteStore {
    fn notes(&self) -> Result<Vec<Note>> {
        let conn = self.conn_for_notes();
        Ok(
            notes_with(&conn, "ORDER BY n.updated_at DESC, n.id ASC", &[])?
                .into_iter()
                .map(|(note, _)| note)
                .collect(),
        )
    }

    fn note(&self, id: &str) -> Result<Option<Note>> {
        let conn = self.conn_for_notes();
        Ok(notes_with(&conn, "WHERE n.id=?1", &[&id])?
            .into_iter()
            .next()
            .map(|(note, _)| note))
    }

    fn search_notes(&self, search: &NoteSearch) -> Result<NoteSearchResult> {
        let conn = self.conn_for_notes();
        let chain_id = match search.chain_id.as_deref() {
            Some(id) => Some(
                resolve_chain(&conn, id)?
                    .ok_or_else(|| anyhow::anyhow!("note-chain-not-found"))?
                    .1,
            ),
            None => None,
        };
        let query = search
            .query
            .as_deref()
            .map(str::trim)
            .filter(|query| !query.is_empty())
            .map(str::to_lowercase);
        let mut matching: Vec<Note> =
            notes_with(&conn, "ORDER BY n.updated_at DESC, n.id ASC", &[])?
                .into_iter()
                .map(|(note, _)| note)
                .filter(|note| search.state.is_none_or(|state| note.state == state))
                .filter(|note| chain_id.is_none() || note.chain_id == chain_id)
                .filter(|note| {
                    search.target_date_from.as_ref().is_none_or(|from| {
                        note.target_date.as_ref().is_some_and(|date| date >= from)
                    })
                })
                .filter(|note| {
                    search
                        .target_date_to
                        .as_ref()
                        .is_none_or(|to| note.target_date.as_ref().is_some_and(|date| date <= to))
                })
                .filter(|note| {
                    query.as_ref().is_none_or(|query| {
                        note.title.to_lowercase().contains(query)
                            || note.body.to_lowercase().contains(query)
                    })
                })
                .collect();
        let total = matching.len();
        let notes = matching
            .drain(..)
            .skip(search.offset)
            .take(search.limit)
            .collect();
        Ok(NoteSearchResult { notes, total })
    }

    fn create_note(&self, fields: &NoteFields, at: i64) -> Result<NoteMutation> {
        validate_note(fields).map_err(|error| anyhow::anyhow!("note-invalid:{}", error.field))?;
        let mut conn = self.conn_for_notes();
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let chain = match fields.chain_id.as_deref() {
            Some(id) => Some(
                resolve_chain(&tx, id)?.ok_or_else(|| anyhow::anyhow!("note-chain-not-found"))?,
            ),
            None => None,
        };
        let note = Note {
            id: uuid::Uuid::new_v4().to_string(),
            title: fields.title.clone(),
            body: fields.body.clone(),
            target_date: fields.target_date.clone(),
            project_cwd: fields.project_cwd.clone(),
            beads_issue_id: fields.beads_issue_id.clone(),
            chain_id: chain.as_ref().map(|(_, id)| id.clone()),
            state: fields.state,
            created_at: at,
            updated_at: at,
            revision: 1,
        };
        tx.execute(
            "INSERT INTO notes(id,title,body,target_date,project_cwd,beads_issue_id,state,created_at,updated_at,revision) \
             VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,1)",
            params![
                note.id,
                note.title,
                note.body,
                note.target_date,
                note.project_cwd,
                note.beads_issue_id,
                note.state.as_str(),
                note.created_at,
                note.updated_at
            ],
        )?;
        set_membership(
            &tx,
            &note.id,
            chain.as_ref().map(|(slug, _)| slug.as_str()),
            at,
        )?;
        tx.commit()?;
        Ok(NoteMutation {
            note,
            previous_chain_slug: None,
            current_chain_slug: chain.map(|(slug, _)| slug),
            chain_changed: fields.chain_id.is_some(),
            changed: true,
        })
    }

    fn update_note(
        &self,
        id: &str,
        revision: i64,
        fields: &NoteFields,
        at: i64,
    ) -> Result<NoteMutation> {
        validate_note(fields).map_err(|error| anyhow::anyhow!("note-invalid:{}", error.field))?;
        let mut conn = self.conn_for_notes();
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let Some((current, previous_slug)) =
            notes_with(&tx, "WHERE n.id=?1", &[&id])?.into_iter().next()
        else {
            anyhow::bail!("note-not-found");
        };
        if current.revision != revision {
            anyhow::bail!("note-conflict");
        }
        let chain = match fields.chain_id.as_deref() {
            Some(id) => Some(
                resolve_chain(&tx, id)?.ok_or_else(|| anyhow::anyhow!("note-chain-not-found"))?,
            ),
            None => None,
        };
        let mut proposed = current.clone();
        proposed.title = fields.title.clone();
        proposed.body = fields.body.clone();
        proposed.target_date = fields.target_date.clone();
        proposed.project_cwd = fields.project_cwd.clone();
        proposed.beads_issue_id = fields.beads_issue_id.clone();
        proposed.chain_id = chain.as_ref().map(|(_, id)| id.clone());
        proposed.state = fields.state;
        if fields_match(&current, fields) && current.chain_id == proposed.chain_id {
            tx.commit()?;
            return Ok(NoteMutation {
                note: current,
                previous_chain_slug: previous_slug.clone(),
                current_chain_slug: previous_slug,
                chain_changed: false,
                changed: false,
            });
        }
        proposed.revision += 1;
        proposed.updated_at = at;
        tx.execute(
            "UPDATE notes SET title=?2,body=?3,target_date=?4,project_cwd=?5, \
             beads_issue_id=?6,state=?7,updated_at=?8,revision=?9 WHERE id=?1 AND revision=?10",
            params![
                id,
                proposed.title,
                proposed.body,
                proposed.target_date,
                proposed.project_cwd,
                proposed.beads_issue_id,
                proposed.state.as_str(),
                proposed.updated_at,
                proposed.revision,
                revision
            ],
        )?;
        let chain_changed = previous_slug != chain.as_ref().map(|(slug, _)| slug.clone());
        if chain_changed {
            set_membership(&tx, id, chain.as_ref().map(|(slug, _)| slug.as_str()), at)?;
        }
        tx.commit()?;
        Ok(NoteMutation {
            note: proposed,
            previous_chain_slug: previous_slug,
            current_chain_slug: chain.map(|(slug, _)| slug),
            chain_changed,
            changed: true,
        })
    }

    fn record_note_session_link(&self, link: &NoteSessionLink) -> Result<bool> {
        let snapshot = serde_json::to_string(&link.note_snapshot)?;
        let conn = self.conn_for_notes();
        let inserted = conn.execute(
            "INSERT INTO note_session_links(id,note_id,note_revision,note_snapshot,dispatch_id,session_id,created_at) \
             VALUES(?1,?2,?3,?4,?5,?6,?7) ON CONFLICT(dispatch_id) DO NOTHING",
            params![
                link.id,
                link.note_id,
                link.note_revision,
                snapshot,
                link.dispatch_id,
                link.session_id,
                link.created_at
            ],
        )?;
        if inserted == 1 {
            return Ok(true);
        }
        let existing: String = conn.query_row(
            "SELECT note_snapshot FROM note_session_links WHERE dispatch_id=?1",
            [&link.dispatch_id],
            |row| row.get(0),
        )?;
        let existing: Note = serde_json::from_str(&existing)?;
        if existing == link.note_snapshot {
            return Ok(false);
        }
        anyhow::bail!("note-launch-conflict")
    }

    fn attach_note_session(&self, dispatch_id: &str, session_id: &str) -> Result<bool> {
        Ok(self.conn_for_notes().execute(
            "UPDATE note_session_links SET session_id=?2 WHERE dispatch_id=?1",
            params![dispatch_id, session_id],
        )? > 0)
    }

    fn note_session_links(&self, note_id: &str) -> Result<Vec<NoteSessionLink>> {
        let conn = self.conn_for_notes();
        let mut stmt = conn.prepare(
            "SELECT id,note_id,note_revision,note_snapshot,dispatch_id,session_id,created_at \
             FROM note_session_links WHERE note_id=?1 ORDER BY created_at,id",
        )?;
        let rows = stmt.query_map([note_id], |row| {
            let snapshot: String = row.get(3)?;
            Ok(NoteSessionLink {
                id: row.get(0)?,
                note_id: row.get(1)?,
                note_revision: row.get(2)?,
                note_snapshot: serde_json::from_str(&snapshot)
                    .map_err(|_| rusqlite::Error::InvalidQuery)?,
                dispatch_id: row.get(4)?,
                session_id: row.get(5)?,
                created_at: row.get(6)?,
            })
        })?;
        Ok(rows.collect::<rusqlite::Result<Vec<_>>>()?)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::chain_store::ChainStore;
    use juancoded_core::chain::ChainMemberKind;

    fn fields(title: &str) -> NoteFields {
        NoteFields {
            title: title.into(),
            body: format!("Body for {title}"),
            target_date: None,
            project_cwd: None,
            beads_issue_id: None,
            chain_id: None,
            state: NoteState::Active,
        }
    }

    #[test]
    fn notes_chains_and_provenance_survive_reopening_the_file() {
        let dir = std::env::temp_dir().join(format!("juancoded-notes-{}", uuid::Uuid::new_v4()));
        let path = dir.join("store.db");
        let (id, link) = {
            let store = SqliteStore::open(&path).unwrap();
            store.create_chain("work", 1).unwrap();
            let chain = store.chains().unwrap().remove(0);
            let mut input = fields("Recover me");
            input.target_date = Some("2026-12-24".into());
            input.project_cwd = Some("/gone/after/restart".into());
            input.chain_id = Some(chain.id.clone());
            let note = store.create_note(&input, 10).unwrap().note;
            let link = NoteSessionLink {
                id: uuid::Uuid::new_v4().to_string(),
                note_id: note.id.clone(),
                note_revision: note.revision,
                note_snapshot: note.clone(),
                dispatch_id: "dispatch-1".into(),
                session_id: None,
                created_at: 11,
            };
            assert!(store.record_note_session_link(&link).unwrap());
            assert!(store
                .attach_note_session("dispatch-1", "session-1")
                .unwrap());
            (note.id, link)
        };
        let store = SqliteStore::open(&path).unwrap();
        let note = store.note(&id).unwrap().unwrap();
        assert_eq!(note.title, "Recover me");
        assert_eq!(note.target_date.as_deref(), Some("2026-12-24"));
        assert!(note.chain_id.is_some());
        assert_eq!(
            store.chains().unwrap()[0].members[0].kind,
            ChainMemberKind::Note
        );
        let links = store.note_session_links(&id).unwrap();
        assert_eq!(links.len(), 1);
        assert_eq!(links[0].session_id.as_deref(), Some("session-1"));
        assert_eq!(links[0].note_snapshot, link.note_snapshot);
        std::fs::remove_dir_all(dir).ok();
    }

    #[test]
    fn a_stale_revision_cannot_overwrite_or_rechain_a_note() {
        let store = SqliteStore::in_memory().unwrap();
        store.create_chain("a", 1).unwrap();
        store.create_chain("b", 2).unwrap();
        let chains = store.chains().unwrap();
        let mut input = fields("Original");
        input.chain_id = Some(chains[0].id.clone());
        let note = store.create_note(&input, 1).unwrap().note;
        let mut user = fields("User edit");
        user.chain_id = Some(chains[0].id.clone());
        let current = store.update_note(&note.id, 1, &user, 2).unwrap().note;
        let mut agent = fields("Stale agent edit");
        agent.chain_id = Some(chains[1].id.clone());
        assert_eq!(
            store
                .update_note(&note.id, 1, &agent, 3)
                .unwrap_err()
                .to_string(),
            "note-conflict"
        );
        assert_eq!(store.note(&note.id).unwrap(), Some(current));
        assert!(store.chains().unwrap()[1].members.is_empty());
    }

    #[test]
    fn a_bad_chain_rolls_back_the_whole_write_and_noops_do_not_revise() {
        let store = SqliteStore::in_memory().unwrap();
        let note = store.create_note(&fields("Original"), 1).unwrap().note;
        let mut input = fields("Lost edit");
        input.chain_id = Some("missing".into());
        assert_eq!(
            store
                .update_note(&note.id, 1, &input, 2)
                .unwrap_err()
                .to_string(),
            "note-chain-not-found"
        );
        assert_eq!(store.note(&note.id).unwrap(), Some(note.clone()));
        let noop = store
            .update_note(&note.id, 1, &fields("Original"), 3)
            .unwrap();
        assert!(!noop.changed);
        assert_eq!(noop.note.revision, 1);
        assert_eq!(noop.note.updated_at, 1);
    }

    /// The note row is written before its membership, so a membership that fails has to
    /// take the note write back with it.
    #[test]
    fn a_failed_membership_write_leaves_neither_a_note_nor_a_changed_one() {
        let store = SqliteStore::in_memory().unwrap();
        store.create_chain("a", 1).unwrap();
        let note = store.create_note(&fields("Original"), 1).unwrap().note;
        store
            .conn_for_notes()
            .execute_batch(
                "CREATE TRIGGER refuse BEFORE INSERT ON chain_members \
                 BEGIN SELECT RAISE(ABORT, 'disk'); END;",
            )
            .unwrap();
        let mut input = fields("Edited");
        input.chain_id = Some("a".into());
        assert!(store.update_note(&note.id, 1, &input, 2).is_err());
        assert!(store.create_note(&input, 2).is_err());
        assert_eq!(store.notes().unwrap(), vec![note]);
    }

    #[test]
    fn search_filters_before_paginating_and_provenance_keeps_the_old_snapshot() {
        let store = SqliteStore::in_memory().unwrap();
        let mut first = fields("Alpha");
        first.body = "Shared launch context".into();
        first.target_date = Some("2026-11-03".into());
        let first = store.create_note(&first, 1).unwrap().note;
        let mut second = fields("Beta");
        second.body = "shared body".into();
        second.target_date = Some("2026-12-03".into());
        store.create_note(&second, 2).unwrap();
        let found = store
            .search_notes(&NoteSearch {
                query: Some("SHARED".into()),
                target_date_from: Some("2026-11-01".into()),
                target_date_to: Some("2026-11-30".into()),
                limit: 1,
                ..Default::default()
            })
            .unwrap();
        assert_eq!(found.total, 1);
        assert_eq!(found.notes, vec![first.clone()]);
        let link = NoteSessionLink {
            id: "link".into(),
            note_id: first.id.clone(),
            note_revision: 1,
            note_snapshot: first.clone(),
            dispatch_id: "dispatch".into(),
            session_id: None,
            created_at: 3,
        };
        assert!(store.record_note_session_link(&link).unwrap());
        assert!(!store.record_note_session_link(&link).unwrap());
        store
            .update_note(&first.id, 1, &fields("New title"), 4)
            .unwrap();
        assert_eq!(
            store.note_session_links(&first.id).unwrap()[0].note_snapshot,
            first
        );
    }
}
