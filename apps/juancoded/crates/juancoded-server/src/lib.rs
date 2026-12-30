//! The wire layer: the existing juancode WebSocket protocol, served by axum.
//!
//! Nothing new is invented here. `WireProtocol.swift` is the contract, and its TS
//! mirror (`apps/oracle-mcp/src/native-events.ts`) is the other consumer, so this
//! crate is a translation, not a redesign. That is the whole reason the Rust core
//! needs no FFI: the boundary the Swift app would talk over already exists and
//! remote clients already use it.

pub mod analytics;
pub mod artifact_reviews;
pub mod attention;
pub mod caffeinate;
pub mod chains;
pub mod changes;
pub mod conn;
pub mod ephemeral;
pub mod github;
pub mod global_pause;
pub mod heavy_watch;
pub mod identity;
pub mod named_key;
pub mod notes;
pub mod notify_hook;
pub mod owner;
pub mod queue_delivery;
pub mod reads;
pub mod reexec;
pub mod screen;
pub mod seed;
pub mod serve;
pub mod tracked_prs;
pub mod transcript_pump;
pub mod utf8;
pub mod wire;

#[cfg(test)]
mod testing;

pub use chains::{ChainChange, Chains};
pub use identity::DaemonIdentity;
pub use owner::{Orphaned, Ownership, Watchdog};
pub use serve::{serve, CoreHandles, ServeConfig};
pub use tracked_prs::{TrackRequest, TrackedPrChange, TrackedPrs};
pub use wire::{ClientMessage, ServerMessage, CAPABILITIES, PROTOCOL_VERSION};
