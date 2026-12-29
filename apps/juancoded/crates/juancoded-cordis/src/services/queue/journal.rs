//! The queue's rows in the core's own database file, so a restart does not drop them.
//!
//! Its own connection, for the reason the goal journal has one: the plugin mounts
//! without the state layer's `store`. Rows hang off `sessions` with a cascade, so
//! deleting or pruning a session takes its queued text with it.
//!
//! Only text is stored. Keys are for the prompt on screen now, and replaying one into
//! whatever is on screen after a restart would answer something else.

use std::path::Path;
use std::sync::Mutex;

use rusqlite::{params, Connection, Result};

use super::{Content, ItemState, Occurrence};

pub struct QueueJournal {
    conn: Mutex<Connection>,
}

impl QueueJournal {
    pub fn open(path: &str) -> anyhow::Result<Self> {
        if let Some(dir) = Path::new(path).parent() {
            std::fs::create_dir_all(dir)?;
        }
        let conn = Connection::open(path)?;
        juancoded_persistence::schema::migrate(&conn)?;
        Ok(Self {
            conn: Mutex::new(conn),
        })
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, Connection> {
        self.conn.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// Every stored row with its session, in delivery order.
    pub(super) fn load(&self) -> Result<Vec<(String, Occurrence)>> {
        let conn = self.lock();
        let mut stmt = conn.prepare(
            "SELECT session_id, id, text, source, created_at, in_flight FROM queue \
             ORDER BY session_id, position",
        )?;
        let rows = stmt.query_map([], |r| {
            Ok((
                r.get(0)?,
                Occurrence {
                    id: r.get(1)?,
                    content: Content::Text { text: r.get(2)? },
                    source: r.get(3)?,
                    created_at: r.get(4)?,
                    state: if r.get(5)? {
                        ItemState::InFlight
                    } else {
                        ItemState::Pending
                    },
                },
            ))
        })?;
        rows.collect()
    }

    pub(super) fn insert(&self, session: &str, item: &Occurrence) -> Result<()> {
        let Some(text) = item.content.as_text() else {
            return Ok(());
        };
        self.lock()
            .execute(
                "INSERT INTO queue (id, session_id, text, source, created_at, position) \
                 VALUES (?1,?2,?3,?4,?5, COALESCE((SELECT MAX(position) FROM queue WHERE \
                 session_id = ?2), 0) + 1)",
                params![item.id, session, text, item.source, item.created_at],
            )
            .map(drop)
    }

    pub(super) fn set_text(&self, id: &str, text: &str) -> Result<()> {
        self.lock()
            .execute(
                "UPDATE queue SET text = ?2 WHERE id = ?1",
                params![id, text],
            )
            .map(drop)
    }

    pub(super) fn set_in_flight(&self, id: &str, in_flight: bool) -> Result<()> {
        self.lock()
            .execute(
                "UPDATE queue SET in_flight = ?2 WHERE id = ?1",
                params![id, in_flight],
            )
            .map(drop)
    }

    pub(super) fn delete(&self, id: &str) -> Result<()> {
        self.lock()
            .execute("DELETE FROM queue WHERE id = ?1", params![id])
            .map(drop)
    }

    pub(super) fn clear(&self, session: &str) -> Result<()> {
        self.lock()
            .execute("DELETE FROM queue WHERE session_id = ?1", params![session])
            .map(drop)
    }
}
