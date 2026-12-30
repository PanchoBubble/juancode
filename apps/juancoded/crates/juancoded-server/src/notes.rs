//! The daemon's one book of standalone notes, and who it tells when one changes.
//!
//! Every write that moves a note between chains goes through here, including
//! `setChainMember` with kind `note` and a chain's deletion, so a note's revision
//! counts all of them and an edit based on an older read is refused.

use std::sync::{Arc, Mutex};

use tokio::sync::broadcast;
use tracing::warn;

use juancoded_core::chain::ChainMemberKind;
use juancoded_core::model::now_ms;
use juancoded_core::note::{Note, NoteFields};
use juancoded_persistence::note_store::{NoteMutation, NoteSearch, NoteSearchResult, NoteStore};

use crate::chains::{ChainRefusal, Chains};

const CHANGE_BUFFER: usize = 256;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NoteFailure {
    pub code: String,
    pub field: Option<String>,
    pub current_note: Option<Box<Note>>,
}

impl NoteFailure {
    pub fn new(code: impl Into<String>) -> Self {
        Self {
            code: code.into(),
            field: None,
            current_note: None,
        }
    }
}

pub struct Notes {
    store: Arc<dyn NoteStore>,
    chains: Arc<Chains>,
    changes: broadcast::Sender<Note>,
    writes: Mutex<()>,
}

impl Notes {
    pub fn new(store: Arc<dyn NoteStore>, chains: Arc<Chains>) -> Arc<Self> {
        Arc::new(Self {
            store,
            chains,
            changes: broadcast::channel(CHANGE_BUFFER).0,
            writes: Mutex::new(()),
        })
    }

    pub fn subscribe(&self) -> broadcast::Receiver<Note> {
        self.changes.subscribe()
    }

    pub fn list(&self) -> Result<Vec<Note>, NoteFailure> {
        self.store.notes().map_err(store_failure)
    }

    pub fn get(&self, id: &str) -> Result<Note, NoteFailure> {
        self.store
            .note(id)
            .map_err(store_failure)?
            .ok_or_else(|| NoteFailure::new("note-not-found"))
    }

    pub fn search(&self, search: &NoteSearch) -> Result<NoteSearchResult, NoteFailure> {
        self.store.search_notes(search).map_err(store_failure)
    }

    pub fn create(&self, fields: &NoteFields) -> Result<Note, NoteFailure> {
        let _write = self.lock();
        let mutation = self
            .store
            .create_note(fields, now_ms())
            .map_err(|error| self.failure(None, error))?;
        Ok(self.publish(mutation))
    }

    pub fn update(
        &self,
        id: &str,
        revision: i64,
        fields: &NoteFields,
    ) -> Result<Note, NoteFailure> {
        let _write = self.lock();
        self.write_update(id, revision, fields)
    }

    /// [`Self::update`] for a caller already holding the write lock.
    fn write_update(
        &self,
        id: &str,
        revision: i64,
        fields: &NoteFields,
    ) -> Result<Note, NoteFailure> {
        let mutation = self
            .store
            .update_note(id, revision, fields, now_ms())
            .map_err(|error| self.failure(Some(id), error))?;
        Ok(self.publish(mutation))
    }

    /// `setChainMember` for a note: move it to chain `slug` (id or slug), or out of any.
    pub fn set_chain(&self, id: &str, slug: Option<&str>) -> Result<(), ChainRefusal> {
        let _write = self.lock();
        let refused = |failure: NoteFailure| match failure.code.as_str() {
            "note-not-found" => "chain-member-not-found",
            "note-chain-not-found" => "chain-not-found",
            _ => "chain-store-failed",
        };
        let note = self.get(id).map_err(refused)?;
        let fields = NoteFields {
            chain_id: slug.map(str::to_string),
            ..note.fields()
        };
        self.write_update(id, note.revision, &fields)
            .map(|_| ())
            .map_err(refused)
    }

    /// Delete a chain and publish the notes that were in it, now in none.
    pub fn delete_chain(&self, slug: &str) -> Result<(), ChainRefusal> {
        let _write = self.lock();
        let held: Vec<String> = self
            .chains
            .list()
            .into_iter()
            .filter(|chain| chain.slug == slug)
            .flat_map(|chain| chain.members)
            .filter(|member| member.kind == ChainMemberKind::Note)
            .map(|member| member.ref_id)
            .collect();
        self.chains.delete(slug)?;
        for id in held {
            if let Ok(note) = self.get(&id) {
                let _ = self.changes.send(note);
            }
        }
        Ok(())
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, ()> {
        self.writes.lock().unwrap_or_else(|e| e.into_inner())
    }

    fn failure(&self, id: Option<&str>, error: anyhow::Error) -> NoteFailure {
        let message = error.to_string();
        let (code, field) = message
            .strip_prefix("note-invalid:")
            .map_or((message.as_str(), None), |field| {
                ("note-invalid", Some(field.to_string()))
            });
        let mut failure = NoteFailure {
            code: match code {
                "note-not-found" | "note-conflict" | "note-invalid" | "note-chain-not-found" => {
                    code.to_string()
                }
                _ => {
                    warn!("a note write failed: {error:#}");
                    "note-store-failed".to_string()
                }
            },
            field,
            current_note: None,
        };
        if failure.code == "note-conflict" {
            failure.current_note =
                id.and_then(|id| self.store.note(id).ok().flatten().map(Box::new));
        }
        failure
    }

    fn publish(&self, mutation: NoteMutation) -> Note {
        if mutation.chain_changed {
            self.chains.refresh_membership(
                mutation.previous_chain_slug.as_deref(),
                mutation.current_chain_slug.as_deref(),
            );
        }
        if mutation.changed {
            let _ = self.changes.send(mutation.note.clone());
        }
        mutation.note
    }
}

fn store_failure(error: anyhow::Error) -> NoteFailure {
    let message = error.to_string();
    if message == "note-chain-not-found" {
        NoteFailure::new(message)
    } else if let Some(field) = message.strip_prefix("note-invalid:") {
        NoteFailure {
            code: "note-invalid".into(),
            field: Some(field.into()),
            current_note: None,
        }
    } else {
        warn!("a note read failed: {error:#}");
        NoteFailure::new("note-store-failed")
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use juancoded_core::note::NoteState;
    use juancoded_persistence::SqliteStore;
    use juancoded_state::SessionsApi;

    fn fixture() -> (Arc<SqliteStore>, Arc<Chains>, Arc<Notes>) {
        let store = Arc::new(SqliteStore::in_memory().unwrap());
        let sessions: Arc<dyn SessionsApi> = crate::testing::FakeChild::new(false).api();
        let chains = Chains::new(sessions, store.clone());
        let notes = Notes::new(store.clone(), chains.clone());
        (store, chains, notes)
    }

    fn fields(title: &str) -> NoteFields {
        NoteFields {
            title: title.into(),
            body: "body".into(),
            target_date: None,
            project_cwd: None,
            beads_issue_id: None,
            chain_id: None,
            state: NoteState::Active,
        }
    }

    #[test]
    fn writes_publish_whole_notes_and_refresh_both_chain_books() {
        let (_, chains, notes) = fixture();
        chains.create("a").unwrap();
        chains.create("b").unwrap();
        let chain_a = chains.list().into_iter().find(|c| c.slug == "a").unwrap();
        let chain_b = chains.list().into_iter().find(|c| c.slug == "b").unwrap();
        let mut events = notes.subscribe();
        let mut input = fields("One");
        input.chain_id = Some(chain_a.id.clone());
        let note = notes.create(&input).unwrap();
        assert_eq!(events.try_recv().unwrap(), note);
        assert_eq!(
            chains.chain_of(ChainMemberKind::Note, &note.id).as_deref(),
            Some("a")
        );
        input.chain_id = Some(chain_b.id);
        input.title = "Two".into();
        let updated = notes.update(&note.id, 1, &input).unwrap();
        assert_eq!(updated.revision, 2);
        assert_eq!(
            chains.chain_of(ChainMemberKind::Note, &note.id).as_deref(),
            Some("b")
        );
    }

    #[test]
    fn chain_side_writes_revise_the_note_so_a_stale_edit_is_refused() {
        let (_, chains, notes) = fixture();
        chains.create("a").unwrap();
        let note = notes.create(&fields("One")).unwrap();
        notes.set_chain(&note.id, Some("a")).unwrap();
        let chained = notes.get(&note.id).unwrap();
        assert_eq!((chained.revision, chained.chain_id.is_some()), (2, true));
        assert_eq!(
            notes.set_chain(&note.id, Some("gone")),
            Err("chain-not-found")
        );
        assert_eq!(
            notes.set_chain("gone", Some("a")),
            Err("chain-member-not-found")
        );
        assert_eq!(notes.get(&note.id).unwrap(), chained);

        let mut events = notes.subscribe();
        notes.delete_chain("a").unwrap();
        let freed = events.try_recv().unwrap();
        assert_eq!((freed.revision, freed.chain_id), (3, None));
        let stale = notes.update(&note.id, 2, &fields("Stale")).unwrap_err();
        assert_eq!(stale.code, "note-conflict");
    }

    #[test]
    fn a_note_keeps_its_chain_from_auto_closing() {
        let (_, chains, notes) = fixture();
        chains.create("a").unwrap();
        let mut input = fields("Open");
        input.chain_id = Some("a".into());
        notes.create(&input).unwrap();
        let ticket = |done| {
            chains
                .set_member_reporting(
                    ChainMemberKind::Beads,
                    "x-1",
                    Some("a"),
                    None,
                    None,
                    Some(done),
                    None,
                )
                .unwrap()
        };
        ticket(false);
        ticket(true);
        assert_eq!(
            chains.list()[0].state,
            juancoded_core::chain::ChainState::Active
        );
    }

    #[test]
    fn conflicts_return_the_current_note_without_an_overwrite() {
        let (_, _, notes) = fixture();
        let note = notes.create(&fields("Original")).unwrap();
        let current = notes.update(&note.id, 1, &fields("User")).unwrap();
        let failure = notes.update(&note.id, 1, &fields("Agent")).unwrap_err();
        assert_eq!(failure.code, "note-conflict");
        assert_eq!(failure.current_note, Some(Box::new(current)));
        assert_eq!(notes.get(&note.id).unwrap().title, "User");
    }
}
