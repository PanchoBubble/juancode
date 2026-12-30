//! One WebSocket connection: the whole protocol loop for a single client.
//!
//! Structured as one task selecting over three sources — the socket, the session
//! event bus, and the screen tick — so every piece of per-connection state
//! (attachments, screen streamers, UTF-8 carries) is plain local data. No locks, no
//! shared mutable state, and therefore no ordering question about whether an
//! `inputAck` can overtake the `output` it caused.
//!
//! The connection has an id, and that id is its grid claim. A secondary viewer's
//! attach or resize is arbitrated by the registry rather than silently overwriting
//! the size the CLI is drawing at; when the socket closes, the claim is released so
//! the next client can take over.

use std::collections::{HashMap, HashSet};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use std::time::Duration;

use axum::extract::ws::{Message, WebSocket};
use futures::{SinkExt, StreamExt};
use tokio::sync::broadcast::error::{RecvError, TryRecvError};
use tracing::{debug, warn};

use juancoded_cordis::contribution::ContributionRegistry;
use juancoded_cordis::plugins::QueueChanged;
use juancoded_cordis::services::queue::{Content, QueueApi, QueueError, QueueSnapshot};
use juancoded_cordis::services::transcripts::{TranscriptAppended, TranscriptBatch};
use juancoded_core::chain::{Chain, ChainMemberKind, ChainState, Handoff, HandoffDelivery};
use juancoded_core::heavy::HeavyQueueSnapshot;
use juancoded_core::model::{now_ms, PromptDelivery, PromptDeliveryState, ProviderId, SessionMeta};
use juancoded_persistence::review_store::ReviewStore;
use juancoded_state::registry::{AdoptRequest, Attached, CreateRequest, SessionEvent, StateError};
use juancoded_state::{ClientId, SessionReaper, SessionsApi};

use crate::analytics::Analytics;
use crate::chains::{ChainChange, ChainRefusal, Chains};
use crate::ephemeral::EphemeralPtys;
use crate::global_pause::GlobalPause;
use crate::heavy_watch::HeavyWatch;
use crate::named_key;
use crate::notes::{NoteFailure, Notes};
use crate::screen::ScreenStreamer;
use crate::seed::{deliver_seed, log_outcome, SeedTiming};
use crate::serve::CoreHandles;
use crate::tracked_prs::{TrackRequest, TrackedPrChange, TrackedPrs};
use crate::transcript_pump::TranscriptPlane;
use crate::utf8::Utf8Stream;
use crate::wire::{ClientMessage, ServerMessage, TrackedPrWire};
use juancoded_core::note::Note;
use juancoded_persistence::note_store::NoteSearchResult;

/// Per-connection state the event fan-out reads: which sessions this client is
/// attached to, whose steering queue it is watching, and the UTF-8 carry per session
/// so a split code point is never cut in half across two frames.
struct Fanout {
    attached: HashSet<String>,
    /// Sessions whose queue snapshots this connection asked for. A watch is
    /// per-connection, so unsubscribing stops the frames for this client and nobody
    /// else's, and closing the socket drops the watch with the rest of this state.
    queue_watchers: HashSet<String>,
    /// Sessions whose transcript records this connection asked for. Per-connection
    /// like the queue watch, and dropped with the socket.
    transcript_watchers: HashSet<String>,
    /// The contribution revision this connection last saw, once it asked to watch.
    /// `None` means it is not watching, which is every client that does not know the
    /// surface exists.
    contribution_revision: Option<u64>,
    /// The tracked-PR list this connection was last SENT, once it asked to watch.
    /// `None` means it is not watching.
    ///
    /// The list itself rather than a revision, because this is the comparison that
    /// decides whether a frame goes out at all: the engine publishes after every
    /// mutation and after every poll pass, and only a list that differs from the one
    /// this client is already holding is worth a frame (TRACKED_PRS_ARE_CHANGES). The
    /// poll runs whether or not GitHub moved, so the identical case is the common one,
    /// and a redundant snapshot races whatever the client asked for next — an untrack
    /// answered by a list that still lists the PR.
    tracked_prs: Option<Vec<TrackedPrWire>>,
    /// The heavy-queue change stream, once this connection asked for it. `None` is
    /// not watching, which is every client that does not know the surface exists —
    /// and it is also the gate on the daemon's poll, which reads the shared registry
    /// only while a receiver is out.
    heavy: Option<tokio::sync::broadcast::Receiver<Arc<HeavyQueueSnapshot>>>,
    /// The queue this connection was last SENT, for the reason `tracked_prs` above
    /// keeps its list: a subscribe reads the registry directly, so the first change
    /// the bus carries afterwards is routinely the same queue again, and a client
    /// that was told twice would see its own reorder answered by the snapshot before
    /// it. Dropped with the watch.
    heavy_sent: Option<Arc<HeavyQueueSnapshot>>,
    /// Last full inbox snapshot sent to this subscriber. None means no subscription.
    attention: Option<Vec<crate::attention::AttentionItem>>,
    /// The engine revision `attention` was read at: an unchanged book is not re-read.
    attention_revision: Option<u64>,
    /// Whether this connection asked for the chains. The change stream is received for
    /// the whole connection and only forwarded once this is set, for the reason the
    /// tracked-PR receiver is: one created at subscribe time could miss a change
    /// published between the snapshot and its first `recv`.
    chains: bool,
    /// It asked for note members in those chains.
    note_members: bool,
    /// Standalone notes, not a chain's notes log.
    notes: bool,
    handoffs: bool,
    /// The handoff subscription asked for a preview snapshot (juancode-vyae.1).
    handoff_preview: bool,
    carries: HashMap<String, Utf8Stream>,
    /// Frames a background task owes this client, out of band from the request that
    /// started it. Seeded delivery is the only one today: it outlives the create it
    /// belongs to by the whole of a CLI's boot window, and a delivery that failed has
    /// to say so on the wire rather than in a log nobody dispatching is reading.
    oob: tokio::sync::mpsc::UnboundedSender<ServerMessage>,
    /// The budgets a seeded create's delivery runs under. A field so a test can shrink
    /// the CLI's boot window; the real loop always uses the default.
    seed_timing: SeedTiming,
    /// Lifecycle ops running off this connection's task: create, adopt, reactivate,
    /// restart, a permission flip and delete. Each is git worktree work and/or a pty
    /// spawn that can take seconds (juancode-kelq.3, juancode-zzwl.1), so inline it
    /// froze every other session on this socket. Keyed by session id (a create's
    /// reserved one), with the bus events that session emitted meanwhile: held so the
    /// client still sees the op's reply, then the session's own events. One op per
    /// session at a time; a second is refused while the first runs.
    in_flight: HashMap<String, Vec<SessionEvent>>,
    /// Where an off-task lifecycle op reports back to the loop.
    lifecycle: tokio::sync::mpsc::UnboundedSender<LifecycleDone>,
}

/// An off-task lifecycle op, finished: the key it held in `in_flight`, the frames it
/// owes the client, and the session it attached this client to, if any.
struct LifecycleDone {
    id: String,
    reply: Vec<ServerMessage>,
    attached: Option<String>,
}

/// Read current state, never a queued stale snapshot. Repeated ticks do not spam.
fn push_attention(
    engine: Option<&Arc<crate::attention::Attention>>,
    fanout: &mut Fanout,
    outbound: &mut Vec<ServerMessage>,
) {
    if let (Some(seen), Some(engine)) = (&mut fanout.attention, engine) {
        if engine.poll().is_err() {
            return;
        }
        let revision = engine.revision();
        if fanout.attention_revision == Some(revision) {
            return;
        }
        if let Ok(items) = engine.list() {
            fanout.attention_revision = Some(revision);
            if *seen != items {
                *seen = items.clone();
                outbound.push(ServerMessage::Attention { items });
            }
        }
    }
}

/// Screen-diff cadence: at most one frame per tick, matching the Swift streamer.
const SCREEN_TICK: Duration = Duration::from_millis(80);
/// The grid a client with no viewport of its own gets. Whatever the CLI prints in
/// its first turn is wrapped at the spawn width forever, so a nominal 80x24 would
/// leave a permanently narrow transcript that resizing the pane cannot widen.
const DEFAULT_GRID: (u16, u16) = (120, 40);

static NEXT_CLIENT_ID: AtomicU64 = AtomicU64::new(1);

/// Everything a closing connection has to hand back: the grids it claimed, so the next
/// viewer's resize is applied rather than denied by a connection nobody is holding, and
/// the sessions it declared off-limits, so a pane nobody is looking at any more stops
/// being un-reapable forever.
fn release(sessions: &Arc<dyn SessionsApi>, reaper: Option<&Arc<SessionReaper>>, client: ClientId) {
    sessions.release_client(client);
    if let Some(reaper) = reaper {
        reaper.release_client(client);
    }
}

pub async fn handle(socket: WebSocket, handles: CoreHandles) {
    let CoreHandles {
        analytics,
        attention,
        sessions,
        contributions,
        queue,
        interrupted,
        transcripts,
        reaper,
        // The stuck detector broadcasts on the session bus and answers no frame, so a
        // connection needs the handle for nothing.
        stuck: _,
        pty,
        tracked_prs,
        reviews,
        chains,
        notes,
        global_pause,
        heavy,
        bus,
        identity,
    } = handles;
    let client: ClientId = NEXT_CLIENT_ID.fetch_add(1, Ordering::Relaxed);
    let (mut tx, mut rx) = socket.split();
    let mut events = sessions.subscribe();

    // Queue snapshots come off the cordis bus rather than the registry's event stream,
    // because the queue that publishes them is a mounted service and the snapshot it
    // publishes is already complete. Listening for it means this connection never has
    // to read a queue back out and never has to decide what "now" was: what goes on the
    // wire is the exact value the mutation produced.
    //
    // The listener is an effect held for the length of the connection. Dropping it on
    // the way out is what unregisters it, so a closed socket leaves nothing on the bus.
    let (queue_tx, mut queue_rx) = tokio::sync::mpsc::unbounded_channel::<QueueSnapshot>();
    let _queue_listener = bus.on::<QueueChanged, _>(&format!("wire.queue.{client}"), move |s| {
        // A closed channel is a connection already on its way out; the frame it would
        // have carried is nobody's any more.
        let _ = queue_tx.send(s.clone());
    });

    // The transcript seam announces every batch it reads on the same bus, for the same
    // reason: the pump that read it is not this connection, and what goes on the wire
    // has to be the exact batch the poll produced rather than a re-read of a table
    // whose newest rows may already have moved on.
    let (transcript_tx, mut transcript_rx) =
        tokio::sync::mpsc::unbounded_channel::<TranscriptBatch>();
    let _transcript_listener =
        bus.on::<TranscriptAppended, _>(&format!("wire.transcript.{client}"), move |batch| {
            let _ = transcript_tx.send(batch.clone());
        });

    // Always first on the wire, before anything else can be sent.
    if tx
        .send(Message::Text(
            ServerMessage::ServerInfo {
                client_id: client,
                identity,
            }
            .to_json()
            .into(),
        ))
        .await
        .is_err()
    {
        release(&sessions, reaper.as_ref(), client);
        return;
    }
    // Then who already drives which grid, so a client that arrives mid-flight starts
    // from the truth rather than assuming every grid is free.
    for frame in grid_snapshot(&sessions) {
        if tx
            .send(Message::Text(frame.to_json().into()))
            .await
            .is_err()
        {
            release(&sessions, reaper.as_ref(), client);
            return;
        }
    }

    for (session_id, alert, dispatch_id) in interrupted.map(|i| i.alerts()).unwrap_or_default() {
        let frame = ServerMessage::Stuck {
            session_id,
            alert,
            dispatch_id,
        };
        if tx
            .send(Message::Text(frame.to_json().into()))
            .await
            .is_err()
        {
            release(&sessions, reaper.as_ref(), client);
            return;
        }
    }

    // Subscribed BEFORE the snapshot below, so a pause taken between the two is a
    // duplicate state frame rather than a missed one. The set is a value and it is
    // always complete, so a client that replaces what it holds twice ends up right.
    let mut pause_rx = global_pause.subscribe();
    // Then the pause in effect, if there is one. Not sent at all when the set is empty,
    // the rule `gridChange` above already follows for an unclaimed grid: to a client
    // whose button starts out reading "pause", no frame and the empty set say the same
    // thing.
    let paused_now = global_pause.paused();
    if !paused_now.is_empty()
        && tx
            .send(Message::Text(
                ServerMessage::PauseState { paused: paused_now }
                    .to_json()
                    .into(),
            ))
            .await
            .is_err()
    {
        release(&sessions, reaper.as_ref(), client);
        return;
    }

    // Subscribed for the length of the connection, and gated on the watch below rather
    // than on the subscription: a receiver created when the `subscribeTrackedPrs` frame
    // arrives could miss a change published between the snapshot it answers with and its
    // own first `recv`, and the frame that change would have carried is the whole list.
    // A tree that mounted no store has no engine, so a channel of our own stands in —
    // its sender held here so `recv` pends forever instead of reporting a closed bus on
    // every pass of the loop.
    let (_tracked_idle, mut tracked_rx) = match tracked_prs.as_ref() {
        Some(engine) => (None, engine.subscribe()),
        None => {
            let (tx, rx) = tokio::sync::broadcast::channel::<TrackedPrChange>(1);
            (Some(tx), rx)
        }
    };
    let mut tracked_bus_live = true;
    // The chain change stream, on the same terms and for the same reason.
    let (_chains_idle, mut chains_rx) = match chains.as_ref() {
        Some(engine) => (None, engine.subscribe()),
        None => {
            let (tx, rx) = tokio::sync::broadcast::channel::<ChainChange>(1);
            (Some(tx), rx)
        }
    };
    let mut chains_bus_live = true;
    let (_notes_idle, mut notes_rx) = match notes.as_ref() {
        Some(engine) => (None, engine.subscribe()),
        None => {
            let (tx, rx) = tokio::sync::broadcast::channel::<Note>(1);
            (Some(tx), rx)
        }
    };
    let mut notes_bus_live = true;

    let (oob_tx, mut oob_rx) = tokio::sync::mpsc::unbounded_channel::<ServerMessage>();
    let (lifecycle_tx, mut lifecycle_rx) = tokio::sync::mpsc::unbounded_channel::<LifecycleDone>();
    let mut fanout = Fanout {
        attached: HashSet::new(),
        queue_watchers: HashSet::new(),
        transcript_watchers: HashSet::new(),
        contribution_revision: None,
        tracked_prs: None,
        heavy: None,
        heavy_sent: None,
        attention: None,
        attention_revision: None,
        chains: false,
        note_members: false,
        notes: false,
        handoffs: false,
        handoff_preview: false,
        carries: HashMap::new(),
        oob: oob_tx,
        seed_timing: SeedTiming::default(),
        in_flight: HashMap::new(),
        lifecycle: lifecycle_tx,
    };
    // Tab-scoped, so it lives here rather than in the tree: the editor and shell
    // panes this client opened die with the socket that opened them.
    let mut ephemeral = EphemeralPtys::new(pty, fanout.oob.clone());
    let mut screens: HashMap<String, ScreenStreamer> = HashMap::new();
    let mut ticker = tokio::time::interval(SCREEN_TICK);
    ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);

    loop {
        let mut outbound: Vec<ServerMessage> = Vec::new();

        tokio::select! {
            Some(snapshot) = queue_rx.recv() => {
                // Gated on a watch, like output: a queue is something a client opted
                // into, not a fact about a session everyone is owed.
                if fanout.queue_watchers.contains(&snapshot.session) {
                    outbound.push(ServerMessage::Queue { snapshot });
                }
            }

            tracked = tracked_rx.recv(), if tracked_bus_live => {
                match tracked {
                    Ok(change) => push_tracked(change, &mut fanout, &mut outbound),
                    Err(RecvError::Lagged(n)) => {
                        // Survivable by construction, which is the other reason the list
                        // is never a delta: the next publish is the whole list again.
                        debug!(dropped = n, "connection lagged behind the tracked-PR bus");
                    }
                    // Unreachable: the engine is an `Arc` this connection holds, and a
                    // tree without one gets the stand-in sender above. The guard is
                    // still worth having, because a closed broadcast returns
                    // immediately every time it is polled — an unreachable case that
                    // spins a core is worse than one that disables an arm.
                    Err(RecvError::Closed) => tracked_bus_live = false,
                }
            }

            note = notes_rx.recv(), if notes_bus_live => {
                match note {
                    Ok(note) if fanout.notes => outbound.push(ServerMessage::Note { note }),
                    Ok(_) => {}
                    Err(RecvError::Lagged(n)) => {
                        debug!(dropped = n, "connection lagged behind the note bus");
                        if fanout.notes {
                            if let Some(engine) = notes.as_ref() {
                                match engine.list() {
                                    Ok(notes) => outbound.push(ServerMessage::Notes { notes }),
                                    Err(error) => outbound.push(note_result("subscribe", None, Err(error))),
                                }
                            }
                        }
                    }
                    Err(RecvError::Closed) => notes_bus_live = false,
                }
            }

            change = chains_rx.recv(), if chains_bus_live => {
                match change {
                    Ok(change) => push_chain(change, &fanout, &mut outbound),
                    Err(RecvError::Lagged(n)) => {
                        // Not self-healing the way the tracked list is: a chain frame is
                        // one chain, so the ones dropped here stay stale on this client
                        // until it resubscribes. Resend the whole book instead.
                        debug!(dropped = n, "connection lagged behind the chain bus");
                        if fanout.chains {
                            if let Some(engine) = chains.as_ref() {
                                outbound.push(ServerMessage::Chains { chains: engine.list() });
                            }
                        }
                        if fanout.handoffs { if let Some(engine) = chains.as_ref() { if let Ok(handoffs) = handoff_snapshot(engine, fanout.handoff_preview) { outbound.push(ServerMessage::Handoffs { handoffs, preview: fanout.handoff_preview }); } } }
                    }
                    Err(RecvError::Closed) => chains_bus_live = false,
                }
            }

            Some(batch) = transcript_rx.recv() => {
                // Gated on a watch, like output and like the queue: a transcript is a
                // stream a client opted into.
                if fanout.transcript_watchers.contains(&batch.session) {
                    outbound.push(transcript_frame(&batch.session, false, batch.records.iter()));
                }
            }

            incoming = rx.next() => {
                let Some(Ok(frame)) = incoming else { break };
                match frame {
                    Message::Text(text) => {
                        let mut reply: Vec<ServerMessage> = Vec::new();
                        match ClientMessage::decode(&text) {
                            Ok(msg) => handle_client_message(
                                msg,
                                &Tree {
                                    analytics: analytics.as_ref(),
                                    sessions: &sessions,
                                    contributions: &contributions,
                                    queue: queue.as_ref(),
                                    transcripts: transcripts.as_ref(),
                                    reaper: reaper.as_ref(),
                                    tracked_prs: tracked_prs.as_ref(),
                                    reviews: reviews.as_ref(),
                                    attention: attention.as_ref(),
                                    chains: chains.as_ref(),
                                    notes: notes.as_ref(),
                                    global_pause: &global_pause,
                                    heavy: &heavy,
                                },
                                client,
                                &mut fanout,
                                &mut screens,
                                &mut ephemeral,
                                &mut reply,
                            ),
                            Err(e) => {
                                // One sessionless error, and the connection lives: a
                                // client that can be killed by one bad frame cannot
                                // be upgraded independently of the core.
                                warn!(error = %e, "undecodable frame");
                                reply.push(ServerMessage::Error {
                                    session_id: None,
                                    message: "Invalid JSON".into(),
                                });
                            }
                        }
                        // A handler that moved the arbitrated grid has already put the
                        // broadcast on the bus. Fold that in ahead of the handler's own
                        // reply, so the grant is public before the `created` or the
                        // `resizeAck` it belongs to — the order the Swift core gets for
                        // free by emitting from inside the state change. Bytes and
                        // lifecycle keep their place behind the reply, so `attached`
                        // stays the replay baseline it promises to be.
                        let mut behind: Vec<ServerMessage> = Vec::new();
                        drain_bus(&mut events, &mut fanout, &mut outbound, &mut behind);
                        outbound.extend(reply);
                        outbound.extend(behind);
                    }
                    Message::Close(_) => break,
                    // A client that speaks binary is not a thing today; ignore
                    // rather than tearing the connection down.
                    _ => {}
                }
            }
            Some(done) = lifecycle_rx.recv() => {
                finish_lifecycle(done, &mut fanout, &mut events, &mut outbound);
            }
            frame = oob_rx.recv() => {
                // The sender lives with this connection, so `None` cannot happen
                // while this loop is alive.
                if let Some(frame) = frame {
                    outbound.push(frame);
                }
            }
            event = events.recv() => {
                match event {
                    Ok(event) => push_event(event, &mut fanout, &mut outbound),
                    Err(RecvError::Lagged(n)) => {
                        debug!(dropped = n, "connection lagged behind the session bus");
                    }
                    Err(RecvError::Closed) => break,
                }
            }
            _ = ticker.tick() => {
                push_attention(attention.as_ref(), &mut fanout, &mut outbound);
                for (session_id, streamer) in screens.iter_mut() {
                    if let Some(snapshot) = sessions.snapshot(session_id) {
                        if let Some(frame) = streamer.frame(snapshot) {
                            outbound.push(frame);
                        }
                    }
                }
                // A contribution appears or disappears when a plugin mounts or
                // unmounts, which is not a session event and so has no bus to ride.
                // Comparing one integer on the tick a watcher is already paying for
                // is cheaper than a second broadcast channel for something that
                // changes a handful of times in a daemon's life.
                if let Some(seen) = fanout.contribution_revision {
                    let current = contributions.revision();
                    if current != seen {
                        fanout.contribution_revision = Some(current);
                        outbound.push(ServerMessage::Contributions {
                            snapshot: contributions.snapshot(),
                        });
                    }
                }
            }
        }

        // Ahead of whatever else this pass produced, always: see `prepend_pause`.
        prepend_pause(&mut pause_rx, &mut outbound);
        // And behind it, for the opposite reason: a queue snapshot explains nothing
        // about the frames beside it, so it only has to arrive, not to arrive first.
        drain_heavy(&mut fanout, &mut outbound);

        for msg in outbound {
            if tx.send(Message::Text(msg.to_json().into())).await.is_err() {
                ephemeral.close_all();
                lifecycle_rx.close();
                release(&sessions, reaper.as_ref(), client);
                return;
            }
        }
    }
    // The socket is gone: end the panes it owned, and drop this client's grid claims
    // so the next viewer's resize is applied rather than denied by a connection nobody
    // is holding. The create channel closes first: a create still running then sees
    // nobody to report to and drops the claim itself (see `start_create`).
    ephemeral.close_all();
    lifecycle_rx.close();
    release(&sessions, reaper.as_ref(), client);
}

/// Turn one bus event into the frames this connection owes for it. Output is gated on
/// an attachment because it is a byte stream a client opted into; the session-level
/// broadcasts are not, because a sidebar row and a grid owner are facts about a
/// session a client may never have attached to.
fn push_event(event: SessionEvent, fanout: &mut Fanout, outbound: &mut Vec<ServerMessage>) {
    // A session with a lifecycle op still running here: held until the op's reply is
    // out. The grid grant is not held, because it went ahead of the reply when these
    // ops ran inline too.
    if !fanout.in_flight.is_empty() && !matches!(event, SessionEvent::GridChange { .. }) {
        if let Some(held) = fanout.in_flight.get_mut(event_session(&event)) {
            held.push(event);
            return;
        }
    }
    match event {
        SessionEvent::ProgramStatusChanged {
            session_id,
            records,
        } => outbound.push(ServerMessage::ProgramStatus {
            session_id,
            records,
        }),
        SessionEvent::Output { session_id, bytes } => {
            if fanout.attached.contains(&session_id) {
                let carry = fanout.carries.entry(session_id.clone()).or_default();
                let data = carry.push(&bytes);
                if !data.is_empty() {
                    outbound.push(ServerMessage::Output { session_id, data });
                }
            }
        }
        SessionEvent::Activity {
            session_id,
            state,
            notify,
            changes,
            dispatch_id,
        } => outbound.push(ServerMessage::Activity {
            session_id,
            state,
            notify,
            changes,
            dispatch_id,
        }),
        SessionEvent::Exit {
            session_id,
            exit_code,
        } => outbound.push(ServerMessage::Exit {
            session_id,
            exit_code,
        }),
        SessionEvent::Stuck {
            session_id,
            alert,
            dispatch_id,
        } => outbound.push(ServerMessage::Stuck {
            session_id,
            alert,
            dispatch_id,
        }),
        SessionEvent::ToolRecords {
            session_id,
            records,
        } => outbound.push(ServerMessage::ToolRecords {
            session_id,
            records,
        }),
        SessionEvent::Meta { session_id, meta } => outbound.push(ServerMessage::SessionMeta {
            session_id,
            session: meta,
        }),
        SessionEvent::Deleted {
            session_id,
            worktree_path,
            worktree_removed,
        } => {
            // The byte carry goes with the row: nothing will ever complete a partial
            // UTF-8 sequence for a session that no longer exists, and a later session
            // is never handed this id.
            fanout.attached.remove(&session_id);
            fanout.carries.remove(&session_id);
            outbound.push(ServerMessage::SessionDeleted {
                session_id,
                worktree_path,
                worktree_removed,
            });
        }
        // Deliberately no frame. This announces the registry's own store-backed queue,
        // and the wire's queue is the addressable one mounted as the `queue` service:
        // sending both would put two different lists under one frame type, and the one
        // a client could address by id would be whichever arrived last.
        SessionEvent::QueueChanged { session_id } => {
            debug!(session = %session_id, "ignoring the store queue's change event");
        }
        SessionEvent::GridChange {
            session_id,
            owner,
            cols,
            rows,
        } => outbound.push(ServerMessage::GridChange {
            session_id,
            owner,
            cols,
            rows,
        }),
    }
}

/// The frames this connection owes for one tracked-PR change.
///
/// The list is gated on a watch AND on having moved; the notification only on the
/// watch. That asymmetry is the point of having two changes: a notification is an event
/// that happened once, so re-sending it is not a possibility, while a list is a value,
/// and the only interesting thing about a new one is whether it differs from the one
/// this client is holding.
fn push_tracked(change: TrackedPrChange, fanout: &mut Fanout, outbound: &mut Vec<ServerMessage>) {
    let Some(sent) = fanout.tracked_prs.as_mut() else {
        return;
    };
    match change {
        TrackedPrChange::List(list) => {
            let tracked: Vec<TrackedPrWire> = list.iter().map(Into::into).collect();
            if &tracked == sent {
                return;
            }
            *sent = tracked.clone();
            outbound.push(ServerMessage::TrackedPrs { tracked });
        }
        TrackedPrChange::Notification {
            tracked_id,
            pr_number,
            notification,
        } => outbound.push(ServerMessage::TrackNotification {
            tracked_id,
            pr_number,
            notification,
        }),
    }
}

/// A daemon whose tree mounted no store, and therefore no watch list.
///
/// Its own message rather than silence, and not the `queue-unavailable` shape either:
/// retrying will never help, and a client that heard nothing would leave a Track button
/// spinning on a PR this core is never going to watch.
/// The frame this connection owes for one chain change: nothing until it subscribed,
/// and the chain whole (or its removal) after.
fn push_chain(change: ChainChange, fanout: &Fanout, outbound: &mut Vec<ServerMessage>) {
    match change {
        ChainChange::Upsert(chain) if fanout.chains => outbound.push(ServerMessage::Chain {
            chain: chain_for(chain, fanout),
        }),
        ChainChange::Removed(slug) if fanout.chains => {
            outbound.push(ServerMessage::ChainRemoved { slug })
        }
        ChainChange::Handoff(handoff) if fanout.handoffs => {
            outbound.push(ServerMessage::Handoff { handoff })
        }
        _ => {}
    }
}

/// A chain as this connection asked for it: with its note members only when it said it
/// can read them (`subscribeChains.noteMembers`).
fn chain_for(chain: Chain, fanout: &Fanout) -> Chain {
    if fanout.note_members {
        chain
    } else {
        chain.without_notes()
    }
}

/// What a note operation that worked answers with.
enum NoteReply {
    Note(Note),
    Found(NoteSearchResult),
}

/// The answer to one note operation, to the client that asked.
fn note_result(
    op: &'static str,
    request_id: Option<String>,
    outcome: Result<NoteReply, NoteFailure>,
) -> ServerMessage {
    let (mut note, mut notes, mut total, mut failure) = (None, None, None, None);
    match outcome {
        Ok(NoteReply::Note(one)) => note = Some(one),
        Ok(NoteReply::Found(found)) => {
            notes = Some(found.notes);
            total = Some(found.total);
        }
        Err(e) => failure = Some(e),
    }
    let (error, field, current_note) = failure.map_or((None, None, None), |e| {
        (Some(e.code), e.field, e.current_note)
    });
    ServerMessage::NoteResult {
        request_id,
        op,
        note,
        notes,
        total,
        error,
        field,
        current_note,
    }
}

/// The answer to one chain mutation.
fn chain_result(
    op: &'static str,
    slug: Option<String>,
    request_id: Option<String>,
    outcome: Result<(), &'static str>,
) -> ServerMessage {
    ServerMessage::ChainResult {
        request_id,
        op,
        slug,
        error: outcome.err().map(str::to_string),
    }
}

fn notes_unavailable() -> NoteFailure {
    NoteFailure::new("notes-unavailable")
}

fn tracked_unavailable() -> ServerMessage {
    ServerMessage::Error {
        session_id: None,
        message: "tracked-prs-unavailable".into(),
    }
}

/// Hand a track to the engine, in the background and with nothing replied here.
///
/// Tracking creates a worktree (a fetch among the git it runs) and spawns a CLI, so a
/// handler that waited would hold this connection's whole loop — no output, no acks —
/// for as long as the network took. The answer is the new list, published on the bus so
/// every subscriber gets it rather than only the client that asked: two clients on one
/// daemon must not disagree about what is being watched. That is also what carries a
/// REFUSED adopt, by carrying nothing: the asking client times out on a list that never
/// names the PR.
///
/// `inherit` is the session the PR was tracked from and the book its chain is in: a
/// watch that was made joins that chain, behind the list that announced it. A watch
/// that was refused joins nothing, so a refusal still publishes nothing at all.
fn start_track(
    engine: &Arc<TrackedPrs>,
    cwd: String,
    pr: crate::wire::TrackPrInput,
    adopt_session_id: Option<String>,
    inherit: Option<(String, Arc<Chains>)>,
    owner: ClientId,
) {
    let engine = Arc::clone(engine);
    let req = TrackRequest {
        cwd,
        number: pr.number,
        title: pr.title,
        url: pr.url,
        branch: pr.branch,
        adopt_session_id,
        owner,
    };
    tokio::spawn(async move {
        let entry = engine.track(req).await;
        if let (Some(entry), Some((from, chains))) = (entry, inherit) {
            let snapshot = |s: String| Some(s).filter(|s| !s.is_empty());
            chains.inherit(
                &from,
                ChainMemberKind::TrackedPr,
                &entry.id,
                snapshot(entry.title),
                snapshot(entry.url),
            );
        }
    });
}

/// Fold every event already queued on the bus into frames, splitting them by whether
/// they may overtake the reply the handler is about to send: a grid change describes
/// the state the reply is about, so it goes ahead of it; everything else follows.
///
/// A closed bus is not handled here — the `recv` arm of the loop sees it on the next
/// pass and ends the connection there, so there is one place that decides to stop.
fn event_session(event: &SessionEvent) -> &str {
    match event {
        SessionEvent::ProgramStatusChanged { session_id, .. }
        | SessionEvent::Output { session_id, .. }
        | SessionEvent::Activity { session_id, .. }
        | SessionEvent::Exit { session_id, .. }
        | SessionEvent::Stuck { session_id, .. }
        | SessionEvent::ToolRecords { session_id, .. }
        | SessionEvent::Meta { session_id, .. }
        | SessionEvent::Deleted { session_id, .. }
        | SessionEvent::QueueChanged { session_id }
        | SessionEvent::GridChange { session_id, .. } => session_id,
    }
}

/// The connection's half of an off-task lifecycle op, in the order the inline op
/// used: grid grants ahead, then its reply (`created`, `attached`, an error), then
/// everything the session emitted meanwhile, then whatever else is on the bus.
fn finish_lifecycle(
    done: LifecycleDone,
    fanout: &mut Fanout,
    events: &mut tokio::sync::broadcast::Receiver<SessionEvent>,
    outbound: &mut Vec<ServerMessage>,
) {
    let held = fanout.in_flight.remove(&done.id).unwrap_or_default();
    if let Some(id) = done.attached {
        fanout.attached.insert(id);
    }
    let reply = done.reply;
    let mut ahead = Vec::new();
    let mut behind = Vec::new();
    for event in held {
        push_event(event, fanout, &mut behind);
    }
    drain_bus(events, fanout, &mut ahead, &mut behind);
    outbound.extend(ahead);
    outbound.extend(reply);
    outbound.extend(behind);
}

fn drain_bus(
    events: &mut tokio::sync::broadcast::Receiver<SessionEvent>,
    fanout: &mut Fanout,
    ahead: &mut Vec<ServerMessage>,
    behind: &mut Vec<ServerMessage>,
) {
    loop {
        match events.try_recv() {
            Ok(event) => {
                let bucket = if matches!(event, SessionEvent::GridChange { .. }) {
                    &mut *ahead
                } else {
                    &mut *behind
                };
                push_event(event, fanout, bucket);
            }
            Err(TryRecvError::Lagged(n)) => {
                debug!(dropped = n, "connection lagged behind the session bus");
            }
            Err(TryRecvError::Empty | TryRecvError::Closed) => return,
        }
    }
}

/// Fold every paused-set change already published into frames, in FRONT of the pass
/// that is about to be flushed.
///
/// In front, not behind, and that is the ordering contract of the frame rather than a
/// tidiness preference: a pause records and publishes its set before the first pty
/// dies, so anything pending here is older than any `exit` this pass is carrying, and a
/// client that saw the exits first would be told about a kill it has no record of a
/// pause for. Two channels feeding one `select!` have no order of their own, so the
/// order is imposed here instead of hoped for.
///
/// A lagged receiver is survivable by construction: the next publish is the whole set
/// again, so a dropped one costs a client a frame it would have replaced anyway.
fn prepend_pause(
    pause: &mut tokio::sync::broadcast::Receiver<Vec<String>>,
    outbound: &mut Vec<ServerMessage>,
) {
    let mut ahead = Vec::new();
    loop {
        match pause.try_recv() {
            Ok(paused) => ahead.push(ServerMessage::PauseState { paused }),
            Err(TryRecvError::Lagged(n)) => {
                debug!(dropped = n, "connection lagged behind the pause bus");
            }
            Err(TryRecvError::Empty | TryRecvError::Closed) => break,
        }
    }
    if !ahead.is_empty() {
        outbound.splice(0..0, ahead);
    }
}

/// Every heavy-queue change published since the last pass, for a connection that
/// asked to watch one.
///
/// Drained here rather than selected on, exactly like the pause bus: the screen
/// ticker wakes this loop every 80ms whatever else is happening, so a `try_recv` at
/// the bottom of a pass is a bounded delay and not a frame that waits for traffic.
fn drain_heavy(fanout: &mut Fanout, outbound: &mut Vec<ServerMessage>) {
    let Some(rx) = fanout.heavy.as_mut() else {
        return;
    };
    let mut fresh: Vec<Arc<HeavyQueueSnapshot>> = Vec::new();
    loop {
        match rx.try_recv() {
            Ok(snapshot) => fresh.push(snapshot),
            Err(TryRecvError::Lagged(n)) => {
                // Survivable by construction: the next snapshot is the whole queue
                // again, which is why this frame is never a delta.
                debug!(dropped = n, "connection lagged behind the heavy-queue bus");
            }
            Err(TryRecvError::Empty | TryRecvError::Closed) => break,
        }
    }
    for snapshot in fresh {
        // Only what this connection is not already holding: the same rule the
        // tracked-PR list follows, and for the same reason — a redundant snapshot
        // races whatever the client asked for next.
        if fanout.heavy_sent.as_deref() == Some(&*snapshot) {
            continue;
        }
        fanout.heavy_sent = Some(Arc::clone(&snapshot));
        outbound.push(ServerMessage::HeavyQueue { snapshot });
    }
}

/// Who already drives which session's grid, for a connection that just arrived.
///
/// Only a claimed grid on a live session: a client starts out assuming the grid is
/// free, so silence already says the right thing for an unclaimed one, and a dead pty
/// has no honest grid to report.
fn grid_snapshot(sessions: &Arc<dyn SessionsApi>) -> Vec<ServerMessage> {
    let mut frames = Vec::new();
    for session_id in sessions.ids() {
        if !sessions.is_running(&session_id) {
            continue;
        }
        let Some(owner) = sessions.grid_owner(&session_id) else {
            continue;
        };
        let Some((cols, rows)) = sessions.grid(&session_id) else {
            continue;
        };
        frames.push(ServerMessage::GridChange {
            session_id,
            owner: Some(owner),
            cols,
            rows,
        });
    }
    frames
}

/// `created` then `attached`, in that order: a client learns the identity first and
/// the replay baseline second, and it is attached from the moment it hears about the
/// session rather than after a round trip.
fn push_attached(
    sessions: &Arc<dyn SessionsApi>,
    session_id: &str,
    attached_payload: Attached,
    outbound: &mut Vec<ServerMessage>,
) {
    let replay_exit = attached_payload.replay_exit;
    outbound.push(ServerMessage::Attached {
        session_id: session_id.to_string(),
        scrollback: attached_payload.scrollback,
        grid: sessions.grid(session_id),
        session: attached_payload.meta,
    });
    outbound.push(ServerMessage::ProgramStatus {
        session_id: session_id.into(),
        records: sessions.program_status(session_id),
    });
    // A session that is already over re-states its exit, so a client that missed the
    // live event is not left waiting for one that will never come again.
    if let Some(exit_code) = replay_exit {
        outbound.push(ServerMessage::Exit {
            session_id: session_id.to_string(),
            exit_code,
        });
    }
}

/// `attached` for a respawn that worked, an error frame for one that did not.
fn attached_or_error(
    sessions: &Arc<dyn SessionsApi>,
    session_id: String,
    result: Result<Attached, StateError>,
    reply: &mut Vec<ServerMessage>,
) -> Option<String> {
    match result {
        Ok(payload) => {
            push_attached(sessions, &session_id, payload, reply);
            Some(session_id)
        }
        Err(e) => {
            reply.push(ServerMessage::Error {
                session_id: Some(session_id),
                message: e.to_string(),
            });
            None
        }
    }
}

/// What a create needs past the request itself: who dispatched it and what it carries.
struct CreateJob {
    from_session_id: Option<String>,
    successor_of: Option<String>,
    role: Option<String>,
    epic: Option<String>,
    ticket: Option<String>,
    initial_input: Option<String>,
}

/// Run a create off the connection's task and report back on `fanout.lifecycle`.
///
/// Off-task because a pooled worktree in a big repo is seconds of git (7-13 s in a
/// 36k-file checkout, juancode-kelq.3), and inline that froze every other session's
/// input, output and acks on this socket. The session-level follow-ups run with it,
/// so a client that hangs up mid-create still gets its dispatcher, chain and seed.
fn start_create(
    req: CreateRequest,
    job: CreateJob,
    sessions: &Arc<dyn SessionsApi>,
    chains: Option<&Arc<Chains>>,
    analytics: Option<(Arc<Analytics>, &'static str)>,
    client: ClientId,
    fanout: &mut Fanout,
) {
    let id = uuid::Uuid::new_v4().to_string();
    let provider = req.provider;
    let chains = chains.cloned();
    let oob = fanout.oob.clone();
    let timing = fanout.seed_timing;
    let reserved = id.clone();
    start_lifecycle(id, sessions, client, fanout, move |sessions, reply| {
        match sessions.create_as(reserved.clone(), req) {
            Ok(meta) => {
                if let Some((analytics, source)) = &analytics {
                    analytics.session_meta(
                        "created",
                        &meta,
                        Some(source),
                        serde_json::json!({
                            "worktree": meta.worktree_path.is_some(),
                            "preset": meta.preset,
                            "skipPermissions": meta.skip_permissions,
                        }),
                    );
                }
                let meta = settle_create(sessions, chains.as_deref(), meta, job, oob, timing);
                let id = meta.id.clone();
                reply.push(ServerMessage::Created {
                    session: meta.clone(),
                });
                // Nothing to replay yet, and saying so is the client's baseline for
                // everything that arrives after.
                reply.push(ServerMessage::Attached {
                    session_id: id.clone(),
                    scrollback: String::new(),
                    grid: sessions.grid(&id),
                    session: meta,
                });
                Some(id)
            }
            Err(e) => {
                if let Some((analytics, source)) = &analytics {
                    analytics.session(
                        "create_failed",
                        &reserved,
                        Some(provider.as_str()),
                        None,
                        Some(source),
                        serde_json::json!({ "error": e.to_string() }),
                    );
                }
                reply.push(ServerMessage::Error {
                    session_id: None,
                    message: e.to_string(),
                });
                None
            }
        }
    });
}

/// Whether `id` already has a lifecycle op running on this connection, refusing the
/// frame if so: a delete and a reactivate of one session must not interleave.
fn refuse_if_busy(fanout: &Fanout, id: &str, outbound: &mut Vec<ServerMessage>) -> bool {
    let busy = fanout.in_flight.contains_key(id);
    if busy {
        outbound.push(ServerMessage::Error {
            session_id: Some(id.to_string()),
            message: "Another operation on this session is still running.".into(),
        });
    }
    busy
}

/// Run one lifecycle op off the connection's task and report back on
/// `fanout.lifecycle`. `op` pushes the frames it owes and names the session it
/// attached this client to.
fn start_lifecycle<F>(
    key: String,
    sessions: &Arc<dyn SessionsApi>,
    client: ClientId,
    fanout: &mut Fanout,
    op: F,
) where
    F: FnOnce(&Arc<dyn SessionsApi>, &mut Vec<ServerMessage>) -> Option<String> + Send + 'static,
{
    fanout.in_flight.insert(key.clone(), Vec::new());
    let sessions = Arc::clone(sessions);
    let done = fanout.lifecycle.clone();
    tokio::task::spawn_blocking(move || {
        let mut reply = Vec::new();
        let attached = op(&sessions, &mut reply);
        let claimed = attached.is_some();
        // The connection is gone (its receiver closed before it released this
        // client): drop the grid claim it can no longer drop for us.
        let gone = done
            .send(LifecycleDone {
                id: key,
                reply,
                attached,
            })
            .is_err();
        if gone && claimed {
            sessions.release_client(client);
        }
    });
}

/// The session-level half of a create: dispatcher, rollover, chain and seed. Before
/// `created` goes out, so the chain frame the asker is sent already lists the session.
fn settle_create(
    sessions: &Arc<dyn SessionsApi>,
    chains: Option<&Chains>,
    meta: SessionMeta,
    job: CreateJob,
    oob: tokio::sync::mpsc::UnboundedSender<ServerMessage>,
    timing: SeedTiming,
) -> SessionMeta {
    let CreateJob {
        from_session_id,
        successor_of,
        role,
        epic,
        ticket,
        initial_input,
    } = job;
    let id = meta.id.clone();
    // The dispatcher is the parent the notification outbox escalates to.
    let meta = match from_session_id.as_deref() {
        Some(from) if from != id && sessions.set_parent_session(&id, from) => {
            sessions.meta(&id).unwrap_or(meta)
        }
        _ => meta,
    };
    // A rollover successor inherits the predecessor's dispatcher and worktree, and
    // below its chain and role.
    let meta = match successor_of.as_deref() {
        Some(old) if sessions.take_over(&id, old) => sessions.meta(&id).unwrap_or(meta),
        _ => meta,
    };
    if let Some(chains) = chains {
        if let Some(old) = successor_of.as_deref() {
            chains.succeed(&id, old);
        } else if meta.dispatch_id.is_some() || from_session_id.is_some() {
            chains.chain_dispatch(
                &id,
                from_session_id.as_deref(),
                role.as_deref(),
                epic.as_deref(),
                ticket.as_deref(),
            );
        }
    }
    // Pending on the row before `created` goes out, so no reader ever sees a seeded
    // session with no delivery record at all.
    let Some(text) = initial_input.filter(|t| !t.trim().is_empty()) else {
        return meta;
    };
    sessions.set_prompt_delivery(
        &id,
        PromptDelivery {
            state: PromptDeliveryState::Pending,
            verified: None,
            reason: None,
            at: now_ms(),
        },
    );
    let meta = sessions.meta(&id).unwrap_or(meta);
    spawn_seed(Arc::clone(sessions), id, text, oob, timing);
    meta
}

/// Run one seeded delivery in the background, record its outcome on the session's row,
/// and report a failure to the client that asked for the create.
///
/// The row is the durable record: a dispatcher closes its socket at `created`, so the
/// error frame below usually has nobody left to read it.
///
/// Background because the delivery spans the CLI's whole boot window: a create reply
/// that waited for it would look like a hung daemon. The failure frame matters as
/// much as the delivery — the old behaviour was a prompt sitting typed and unsent
/// with nothing anywhere saying so, which is indistinguishable from an agent that
/// simply had nothing to say.
fn spawn_seed(
    sessions: Arc<dyn SessionsApi>,
    id: String,
    text: String,
    oob: tokio::sync::mpsc::UnboundedSender<ServerMessage>,
    timing: SeedTiming,
) {
    tokio::spawn(async move {
        let outcome = deliver_seed(sessions.clone(), &id, &text, timing).await;
        log_outcome(&id, &outcome);
        sessions.set_prompt_delivery(&id, outcome.delivery());
        // Either failure is a prompt the agent never saw, and the client asked for a
        // create that was supposed to carry one. Which of the two it was matters to the
        // queue's claim boundary and to nobody here.
        if let Some(reason) = outcome.reason() {
            // A closed channel is a client that already left; the log above is then
            // the whole record, which is the best there is to do for it.
            let _ = oob.send(ServerMessage::Error {
                session_id: Some(id),
                message: format!("the initial prompt was not delivered: {reason}"),
            });
        }
    });
}

/// Why a queue mutation did not happen, in the words the queue itself defines.
///
/// The code goes out verbatim, and there are only ever two of them. A missing session,
/// an id that was never real, and an occurrence the delivery engine has already claimed
/// all answer `queue-item-not-found`, because a client holding a stale row cannot tell
/// those apart and must not try: the correct reaction to all three is to stop showing
/// the row and take the next snapshot as the truth.
fn queue_refusal(session: &str, error: QueueError) -> ServerMessage {
    ServerMessage::Error {
        session_id: Some(session.to_string()),
        message: error.code().to_string(),
    }
}

/// A daemon whose tree mounted no `queue` row.
///
/// Its own code, and not one of the two above, because it is not a stale row: retrying
/// will never help and the client should put the dock away rather than resynchronise.
/// The session's own cwd, or `None` when this core holds no such session.
///
/// Looked up on the connection's task, before the work is handed off: a frame naming
/// a session nobody has must be refused now, not by a blocking task that has already
/// been told to run `git` in whatever directory it was handed.
fn git_target(sessions: &Arc<dyn SessionsApi>, session_id: &str) -> Option<String> {
    sessions.meta(session_id).map(|m| m.cwd)
}

/// Which worktree a git write acts on: the session's own, or the one `cwd` names when
/// that path really is one of this repo's worktrees.
///
/// The validation is load-bearing. `cwd` arrives over a socket, and without this the
/// four writes would each be "run git wherever I say" — a push from a directory the
/// client picked, a discard scoped to a tree nobody named. Anything git has not just
/// listed for this repo falls back to the session's own tree rather than being
/// honoured or refused: the fallback is the tree the frame was addressed to anyway.
fn resolve_worktree(session_cwd: &str, requested: Option<&str>) -> String {
    let Some(req) = requested.map(str::trim).filter(|r| !r.is_empty()) else {
        return session_cwd.to_string();
    };
    let same = |a: &str, b: &str| a.trim_end_matches('/') == b.trim_end_matches('/');
    if same(req, session_cwd) {
        return session_cwd.to_string();
    }
    juancoded_core::worktree::list(session_cwd)
        .into_iter()
        .find(|t| same(&t.path, req))
        .map(|t| t.path)
        .unwrap_or_else(|| session_cwd.to_string())
}

/// One git write's outcome as the frame that carries it.
fn changes_reply<T: serde::Serialize>(
    request_id: String,
    session_id: String,
    op: &'static str,
    outcome: Result<T, juancoded_core::git::GitError>,
) -> ServerMessage {
    match outcome {
        Ok(value) => ServerMessage::ChangesResult {
            request_id,
            session_id,
            op,
            result: serde_json::to_value(value).ok(),
            error: None,
        },
        Err(e) => ServerMessage::ChangesResult {
            request_id,
            session_id,
            op,
            result: None,
            error: Some(e.0),
        },
    }
}

fn unknown_session(request_id: &str, session_id: &str, op: &'static str) -> ServerMessage {
    ServerMessage::ChangesResult {
        request_id: request_id.to_string(),
        session_id: session_id.to_string(),
        op,
        result: None,
        error: Some(format!("no session {session_id}")),
    }
}

fn queue_unavailable(session: &str, outbound: &mut Vec<ServerMessage>) {
    outbound.push(ServerMessage::Error {
        session_id: Some(session.to_string()),
        message: "queue-unavailable".into(),
    });
}

/// One batch of transcript records as a frame.
///
/// A record whose JSON cannot be built is dropped rather than allowed to fail the
/// batch: `seq` is what a client orders and de-duplicates by, so a hole is a record it
/// never learns about, while a refused batch is every record after it too.
fn transcript_frame<'a>(
    session: &str,
    replay: bool,
    records: impl Iterator<Item = &'a juancoded_transcripts::TranscriptRecord>,
) -> ServerMessage {
    ServerMessage::Transcript {
        session_id: session.to_string(),
        replay,
        records: records
            .filter_map(|record| serde_json::to_value(record).ok())
            .collect(),
    }
}

/// What one frame handler reads from the booted tree.
///
/// Grouped rather than passed one by one, because the three of them always travel
/// together and always come from the same loader: a handler holding this cannot be
/// looking at one tree's sessions and another tree's queue.
struct Tree<'a> {
    /// Lifecycle facts for local usage analytics; `record` never blocks.
    analytics: Option<&'a Arc<Analytics>>,
    sessions: &'a Arc<dyn SessionsApi>,
    contributions: &'a ContributionRegistry,
    queue: Option<&'a Arc<dyn QueueApi>>,
    transcripts: Option<&'a TranscriptPlane>,
    /// `None` when this core runs no reaper. The two reaper frames then answer with an
    /// error rather than silently doing nothing, which is the failure the no-op
    /// `setReaperIdleWindow` on the Swift client was.
    reaper: Option<&'a Arc<SessionReaper>>,
    /// `None` when the tree mounted no store for a watch list to live in. The
    /// tracked-PR frames then say so rather than accepting a track nothing keeps.
    tracked_prs: Option<&'a Arc<TrackedPrs>>,
    /// A session's staged diff comments and its last review. `None` when the tree
    /// mounted no store for them, and the three review frames then say so rather than
    /// answering with an empty list — an empty list is a promise nothing was staged.
    reviews: Option<&'a Arc<dyn ReviewStore>>,
    /// The shared inbox, absent when its persistent store is unavailable.
    attention: Option<&'a Arc<crate::attention::Attention>>,
    /// The chains book. `None` when the tree mounted no store for it, and the chain
    /// frames then answer `chain-unavailable`.
    chains: Option<&'a Arc<Chains>>,
    notes: Option<&'a Arc<Notes>>,
    /// The paused set. Not optional: a pause needs only the registry, and the store is
    /// what it survives a restart on rather than what it needs to work.
    global_pause: &'a Arc<GlobalPause>,
    /// The `heavy` slot queue. Not optional either, and for a simpler reason: it needs
    /// nothing from the tree at all, only a directory on disk.
    heavy: &'a Arc<HeavyWatch>,
}

/// The answer to every review frame on a tree that mounted no store for one. An error
/// rather than an empty list, because an empty list is a promise that nothing was
/// staged and this core is in no position to make it.
fn no_review_store(session_id: String) -> ServerMessage {
    ServerMessage::Error {
        session_id: Some(session_id),
        message: "this core mounted no review store, so diff comments and reviews have \
                  nowhere to live"
            .into(),
    }
}

/// A session's whole comment list, which is what every mutation is answered with.
/// A read that fails reads as empty: the mutation itself already reported its own
/// failure, and a second error about the same click says nothing new.
fn diff_comments_frame(reviews: &Arc<dyn ReviewStore>, session_id: String) -> ServerMessage {
    ServerMessage::DiffComments {
        comments: Arc::new(reviews.list_comments(&session_id).unwrap_or_default()),
        session_id,
    }
}

/// `ok` on success, `failed` (with the error) otherwise; provider and model off the row.
fn lifecycle_fact<T>(
    analytics: &Analytics,
    sessions: &Arc<dyn SessionsApi>,
    session_id: &str,
    result: &Result<T, StateError>,
    ok: &str,
    failed: &str,
) {
    let meta = sessions.meta(session_id);
    let (what, extra) = match result {
        Ok(_) => (ok, serde_json::Value::Null),
        Err(e) => (failed, serde_json::json!({ "error": e.to_string() })),
    };
    analytics.session(
        what,
        session_id,
        meta.as_ref().map(|m| m.provider.as_str()),
        meta.as_ref().and_then(crate::analytics::model_of),
        None,
        extra,
    );
}

fn handle_client_message(
    msg: ClientMessage,
    tree: &Tree<'_>,
    client: ClientId,
    fanout: &mut Fanout,
    screens: &mut HashMap<String, ScreenStreamer>,
    ephemeral: &mut EphemeralPtys,
    outbound: &mut Vec<ServerMessage>,
) {
    let Tree {
        analytics,
        attention,
        sessions,
        contributions,
        queue,
        transcripts,
        reaper,
        tracked_prs,
        reviews,
        chains,
        notes,
        global_pause,
        heavy,
    } = *tree;
    match msg {
        ClientMessage::Create {
            provider,
            cwd,
            cols,
            rows,
            initial_input,
            skip_permissions,
            model,
            preset,
            isolate_worktree,
            worktree_name,
            workspace_checkout,
            // Older clients still send their yes to a question this core no longer
            // asks: a reclaim parks the old session rather than deleting it.
            reclaim_slot: _,
            dispatch_id,
            from_session_id,
            role,
            epic,
            ticket,
            successor_of,
        } => {
            let Some(provider_id) = ProviderId::parse(&provider) else {
                outbound.push(ServerMessage::Error {
                    session_id: None,
                    message: format!("Unknown provider: {provider}"),
                });
                return;
            };
            let (cols, rows) = grid_or_default(cols, rows);
            let source = if dispatch_id.is_some() {
                "dispatch"
            } else {
                "ui"
            };
            let req = CreateRequest {
                provider: provider_id,
                cwd,
                cols,
                rows,
                skip_permissions: skip_permissions.unwrap_or(false),
                // An empty string reads as no pin and no preset, so a client that
                // always sends both keys gets the CLI's own default rather than a
                // bare `--model` and a preset name with nothing behind it.
                model: model.filter(|m| !m.is_empty()),
                preset: preset.filter(|p| !p.is_empty()),
                isolate_worktree: isolate_worktree.unwrap_or(false),
                worktree_name: worktree_name.filter(|n| !n.is_empty()),
                checkout_branch: None,
                workspace_checkout,
                dispatch_id,
                owner: client,
            };
            start_create(
                req,
                CreateJob {
                    from_session_id,
                    successor_of,
                    role,
                    epic,
                    ticket,
                    initial_input,
                },
                sessions,
                chains,
                analytics.cloned().map(|a| (a, source)),
                client,
                fanout,
            );
        }

        ClientMessage::AdoptExternal {
            provider,
            cli_session_id,
            cwd,
            start_ms,
            cols,
            rows,
        } => {
            let Some(provider_id) = ProviderId::parse(&provider) else {
                outbound.push(ServerMessage::Error {
                    session_id: None,
                    message: format!("Unknown provider: {provider}"),
                });
                return;
            };
            let (cols, rows) =
                grid_or_default(Some(cols).filter(|c| *c > 0), Some(rows).filter(|r| *r > 0));
            let req = AdoptRequest {
                provider: provider_id,
                cli_session_id,
                cwd,
                start_ms,
                cols,
                rows,
                owner: client,
            };
            // The new session's id is the registry's to pick, so the op is keyed by
            // one of its own and holds no events; the client has no row for the
            // session to misplace them on until `created`.
            let key = format!("adopt:{}", uuid::Uuid::new_v4());
            start_lifecycle(key, sessions, client, fanout, move |sessions, reply| {
                match sessions.adopt_external(req) {
                    // Already ours: silence is the answer, not a duplicate session.
                    Ok(None) => None,
                    Ok(Some(meta)) => {
                        let id = meta.id.clone();
                        reply.push(ServerMessage::Created { session: meta });
                        match sessions.attach(&id, client, cols, rows) {
                            Ok(payload) => {
                                push_attached(sessions, &id, payload, reply);
                                Some(id)
                            }
                            Err(e) => {
                                reply.push(ServerMessage::Error {
                                    session_id: Some(id),
                                    message: e.to_string(),
                                });
                                None
                            }
                        }
                    }
                    Err(e) => {
                        reply.push(ServerMessage::Error {
                            session_id: None,
                            message: e.to_string(),
                        });
                        None
                    }
                }
            });
        }

        // Off-task: a stopped session's replay rebuild reads up to 256 KB from SQLite
        // and feeds the VT, and a regrid flushes scrollback; inline that stalls every
        // other session on this connection.
        ClientMessage::Attach {
            session_id,
            cols,
            rows,
        } => {
            if refuse_if_busy(fanout, &session_id, outbound) {
                return;
            }
            let id = session_id.clone();
            start_lifecycle(id, sessions, client, fanout, move |sessions, reply| {
                attached_or_error(
                    sessions,
                    session_id.clone(),
                    sessions.attach(&session_id, client, cols, rows),
                    reply,
                )
            });
        }

        ClientMessage::ReopenResult {
            session_id,
            cols,
            rows,
        } => {
            if refuse_if_busy(fanout, &session_id, outbound) {
                return;
            }
            let attention = attention.cloned();
            start_lifecycle(
                session_id.clone(),
                sessions,
                client,
                fanout,
                move |sessions, reply| {
                    let result = (|| {
                        let meta = attention
                            .ok_or(StateError::NotFound)?
                            .closed_session(&session_id)
                            .map_err(|e| StateError::Store(e.to_string()))?
                            .ok_or(StateError::NotFound)?;
                        sessions.reopen_result(meta, client, cols, rows)
                    })();
                    attached_or_error(sessions, session_id, result, reply)
                },
            );
        }

        // Off-task: a parked session checks its branch out into a slot first, which is
        // the same git a create runs.
        ClientMessage::Reactivate {
            session_id,
            cols,
            rows,
        } => {
            if refuse_if_busy(fanout, &session_id, outbound) {
                return;
            }
            let id = session_id.clone();
            let analytics = analytics.cloned();
            start_lifecycle(id, sessions, client, fanout, move |sessions, reply| {
                let result = sessions.reactivate(&session_id, client, cols, rows);
                // `Ok(None)` was already live: nothing was resumed.
                if let Some(analytics) = analytics.as_ref().filter(|_| !matches!(result, Ok(None)))
                {
                    lifecycle_fact(
                        analytics,
                        sessions,
                        &session_id,
                        &result,
                        "resumed",
                        "resume_failed",
                    );
                }
                match result {
                    // Already live: the client is welcome to it, and there is nothing
                    // to say.
                    Ok(None) => Some(session_id),
                    Ok(Some(payload)) => {
                        push_attached(sessions, &session_id, payload, reply);
                        Some(session_id)
                    }
                    Err(StateError::Unresumable(reason)) => {
                        reply.push(ServerMessage::Unresumable { session_id, reason });
                        None
                    }
                    Err(e) => {
                        reply.push(ServerMessage::Error {
                            session_id: Some(session_id),
                            message: e.to_string(),
                        });
                        None
                    }
                }
            });
        }

        // No `unresumable` leg and no scrollback to replay: a fresh conversation needs
        // neither a resumable id nor the history it is leaving behind. The `attached`
        // that comes back carries the id the client already knows, so the pane the
        // restart was asked for survives it.
        ClientMessage::RestartFresh {
            session_id,
            cols,
            rows,
        } => {
            if refuse_if_busy(fanout, &session_id, outbound) {
                return;
            }
            let id = session_id.clone();
            let analytics = analytics.cloned();
            start_lifecycle(id, sessions, client, fanout, move |sessions, reply| {
                let result = sessions.restart_fresh(&session_id, client, cols, rows);
                if let (Some(analytics), Ok(_)) = (&analytics, &result) {
                    if let Some(meta) = sessions.meta(&session_id) {
                        analytics.session_meta(
                            "restarted_fresh",
                            &meta,
                            None,
                            serde_json::Value::Null,
                        );
                    }
                }
                attached_or_error(sessions, session_id.clone(), result, reply)
            });
        }

        ClientMessage::SetSkipPermissions {
            session_id,
            skip_permissions,
            cols,
            rows,
        } => {
            let (cols, rows) =
                grid_or_default(Some(cols).filter(|c| *c > 0), Some(rows).filter(|r| *r > 0));
            if refuse_if_busy(fanout, &session_id, outbound) {
                return;
            }
            let id = session_id.clone();
            start_lifecycle(id, sessions, client, fanout, move |sessions, reply| {
                let respawned = sessions.set_skip_permissions(
                    &session_id,
                    skip_permissions,
                    client,
                    cols,
                    rows,
                );
                attached_or_error(sessions, session_id, respawned, reply)
            });
        }

        ClientMessage::Input {
            session_id,
            data,
            seq,
        } => {
            // An editor or shell pane is addressed by the same frame as a session, so
            // the id is looked for here first. Ids are uuids from two generators that
            // cannot collide, so the order is about who answers, not about ambiguity.
            if ephemeral.holds(&session_id) {
                ephemeral.input(&session_id, data.as_bytes());
            } else if let Err(e) = sessions.human_input(&session_id, data.as_bytes()) {
                debug!(session = session_id, error = %e, "input went nowhere");
            }
            // Acked after the write attempt either way: the ack means the frame was
            // received and processed, and a dead pty surfaces through its own `exit`.
            if let Some(seq) = seq {
                outbound.push(ServerMessage::InputAck { session_id, seq });
            }
        }

        ClientMessage::Key {
            session_id,
            keys,
            seq,
        } => {
            // Resolved here, never client-side: the vocabulary is the core's
            // (juancode-uigs). All or nothing — an unrecognised name refuses the whole
            // frame rather than writing the bytes that DID resolve, because a
            // half-applied "Up, Up, Enter" answers a permission prompt on the wrong
            // row. And no bracketed paste: that wrapper is what makes `input` literal.
            match named_key::resolve(&keys) {
                Ok(bytes) => {
                    if ephemeral.holds(&session_id) {
                        ephemeral.input(&session_id, &bytes);
                    } else if let Err(e) = sessions.human_input(&session_id, &bytes) {
                        outbound.push(ServerMessage::Error {
                            session_id: Some(session_id.clone()),
                            message: format!(
                                "Session is not running — no pty to send keys to: {e}"
                            ),
                        });
                    }
                }
                Err(name) => outbound.push(ServerMessage::Error {
                    session_id: Some(session_id.clone()),
                    message: format!(
                        "Unknown key \"{name}\". Known keys: {}",
                        named_key::names().join(", ")
                    ),
                }),
            }
            if let Some(seq) = seq {
                outbound.push(ServerMessage::InputAck { session_id, seq });
            }
        }

        ClientMessage::Resize {
            session_id,
            cols,
            rows,
            seq,
            take,
        } => {
            // A session's grid is arbitrated between its viewers; an ephemeral pty's
            // is not, because it has exactly one. So an ephemeral resize is never
            // denied and never has an owner to report — there is nobody to lose to.
            let (applied, denied, owner) = if ephemeral.holds(&session_id) {
                (ephemeral.resize(&session_id, cols, rows), false, None)
            } else {
                let outcome = if take {
                    sessions.take_grid(&session_id, client, cols, rows)
                } else {
                    sessions.resize(&session_id, client, cols, rows)
                };
                (outcome.applied, outcome.denied, outcome.owner)
            };
            if let Some(seq) = seq {
                outbound.push(ServerMessage::ResizeAck {
                    session_id,
                    seq,
                    cols,
                    rows,
                    applied,
                    denied,
                    owner,
                });
            }
        }

        ClientMessage::ReleaseGrid { session_id } => sessions.release_grid(&session_id, client),

        ClientMessage::Kill { session_id } => {
            if ephemeral.holds(&session_id) {
                // The `exit` comes from the pty's own pump, exactly as it would if the
                // editor had quit on its own, so there is nothing to push here.
                ephemeral.kill(&session_id);
            } else if let Err(e) = sessions.kill(&session_id) {
                outbound.push(ServerMessage::Error {
                    session_id: Some(session_id),
                    message: e.to_string(),
                });
            }
        }

        ClientMessage::OpenEditor {
            cwd,
            file,
            line,
            cols,
            rows,
        } => match ephemeral.open_editor(&cwd, &file, line, cols, rows) {
            Ok(editor_id) => outbound.push(ServerMessage::EditorReady { editor_id }),
            Err(e) => outbound.push(ServerMessage::Error {
                session_id: None,
                message: format!("Failed to open editor: {e}"),
            }),
        },

        ClientMessage::OpenTerminal {
            cwd,
            cols,
            rows,
            request_id,
        } => match ephemeral.open_terminal(&cwd, cols, rows) {
            // The client's own id, echoed rather than regenerated: it is the only
            // thing that tells two simultaneous opens apart, and a core that made up
            // its own would answer both with something neither client asked for.
            Ok(terminal_id) => outbound.push(ServerMessage::TerminalReady {
                terminal_id,
                request_id,
            }),
            Err(e) => outbound.push(ServerMessage::Error {
                session_id: None,
                message: format!("Failed to open terminal: {e}"),
            }),
        },

        ClientMessage::SleepSession { session_id } => {
            // The dormant row and the `exit` behind it are broadcast by the registry,
            // so there is nothing to push on success: a client hears the same two
            // frames whether the sweep slept the session or it asked for it.
            //
            // A session whose pty is already gone is refused rather than flagged.
            // Dormancy is the row that says "there is a conversation here, wake me";
            // stamping it onto one that crashed, or onto one the user killed, would
            // put those rows in the set a global play revives.
            match sessions.sleep(&session_id) {
                Ok(_) => {
                    if let Some((analytics, meta)) = analytics.zip(sessions.meta(&session_id)) {
                        analytics.session_meta(
                            "slept",
                            &meta,
                            Some("manual"),
                            serde_json::Value::Null,
                        );
                    }
                }
                Err(e) => outbound.push(ServerMessage::Error {
                    session_id: Some(session_id),
                    message: e.to_string(),
                }),
            }
        }

        // No reply of their own, for the reason `sleepSession` has none: the
        // `pauseState` IS the answer, and it is broadcast rather than pushed here so
        // every surface hears the same set from the same place at the same time.
        ClientMessage::PauseAll => {
            // Synchronous, and the sleeps in order behind the publish: a kill is cheap,
            // and "the set lands before the first pty dies" is a rule this keeps by
            // construction rather than by scheduling.
            global_pause.pause_all();
        }

        ClientMessage::ResumeAll => {
            // The clear is published by `take_for_resume` before it returns, so the
            // button stops reading "paused" the moment the play starts.
            let revivals = global_pause.take_for_resume();
            if !revivals.is_empty() {
                // Off this connection's task: a revival is a real CLI spawn, and a play
                // over a big pause would otherwise stop this socket reading for seconds
                // — including the attach the client sends the moment it sees the state.
                let book = Arc::clone(global_pause);
                tokio::spawn(async move { book.revive_all(revivals).await });
            }
        }

        ClientMessage::SetMeta {
            session_id,
            title,
            archived,
            parent_session_id,
        } => {
            // Nothing to push on success: the registry broadcasts the row it wrote, so
            // the acting connection hears the same `sessionMeta` every observer does
            // and there is no second, privately-shaped answer to keep in agreement.
            //
            // A session this core does not hold is refused. Silence would be the worst
            // of the three answers here — the desktop writes the new name into its own
            // mirror before the frame goes out, so a rename that reached nobody looks
            // exactly like one that landed until the next backfill takes it away again,
            // which is the bug (juancode-0yao).
            if let Err(e) = sessions.set_meta(&session_id, title.as_deref(), archived) {
                outbound.push(ServerMessage::Error {
                    session_id: Some(session_id),
                    message: e.to_string(),
                });
                return;
            }
            if let Some(parent) = parent_session_id {
                if let Some(message) = parent_refusal(sessions, &session_id, &parent) {
                    outbound.push(ServerMessage::Error {
                        session_id: Some(session_id),
                        message,
                    });
                } else {
                    // Unchanged is not an error; the registry broadcasts a real move.
                    sessions.set_parent_session(&session_id, &parent);
                }
            }
        }

        ClientMessage::ListSessions => {
            let list = sessions.sessions();
            // Only sessions with records: absence means empty, and a client starts
            // every connection with no records, so thousands of `[]` frames said nothing.
            let statuses: Vec<_> = list
                .iter()
                .filter_map(|meta| {
                    let records = sessions.program_status(&meta.id);
                    (!records.is_empty()).then(|| ServerMessage::ProgramStatus {
                        session_id: meta.id.clone(),
                        records,
                    })
                })
                .collect();
            outbound.push(ServerMessage::Sessions { sessions: list });
            outbound.extend(statuses);
        }

        ClientMessage::SessionReview {
            session_id,
            refresh,
        } => {
            let Some(reviews) = reviews.map(Arc::clone) else {
                outbound.push(no_review_store(session_id));
                return;
            };
            if sessions.meta(&session_id).is_none() {
                outbound.push(ServerMessage::Error {
                    session_id: Some(session_id.clone()),
                    message: format!("no session `{session_id}`"),
                });
                return;
            }
            if !refresh {
                // A read is cheap, so it is answered inline like every other read here.
                let result = reviews.get_review(&session_id).ok().flatten().map(Arc::new);
                outbound.push(ServerMessage::Review { session_id, result });
                return;
            }
            // A refresh is a whole model turn. Off this connection's task, for the
            // reason `searchSessions` is: the socket it arrived on is carrying every
            // attached session's pty bytes, and holding those for four minutes to run a
            // review would freeze every pane on this client.
            let Some(meta) = sessions.meta(&session_id) else {
                return;
            };
            let oob = fanout.oob.clone();
            tokio::spawn(async move {
                let comments = reviews.list_comments(&session_id).unwrap_or_default();
                let cwd = meta.cwd.clone();
                let files = tokio::task::spawn_blocking(move || {
                    juancoded_core::review::working_tree_files(&cwd)
                })
                .await
                .unwrap_or_default();
                let result = juancoded_core::review::run_review(
                    &meta.cwd,
                    &files,
                    &comments,
                    juancoded_core::model::now_ms(),
                )
                .await;
                // Cached even when it failed: "the last pass errored, and this is why"
                // is what the panel shows, and losing it would make a failed review
                // look like a review nobody ever ran.
                let _ = reviews.save_review(&session_id, &result);
                let _ = oob.send(ServerMessage::Review {
                    session_id,
                    result: Some(Arc::new(result)),
                });
            });
        }

        ClientMessage::DiffCommentAdd {
            session_id,
            file,
            side,
            line,
            end_line,
            body,
            quote,
            commit_sha,
            commit_subject,
        } => {
            let Some(reviews) = reviews else {
                outbound.push(no_review_store(session_id));
                return;
            };
            let side = match side.as_str() {
                "old" => juancoded_core::review::CommentSide::Old,
                "new" => juancoded_core::review::CommentSide::New,
                // Refused rather than defaulted: a comment on the wrong side of a hunk
                // hangs off a line the author never wrote.
                other => {
                    outbound.push(ServerMessage::Error {
                        session_id: Some(session_id),
                        message: format!("side must be `old` or `new`, not `{other}`"),
                    });
                    return;
                }
            };
            let text = body.trim();
            if text.is_empty() {
                outbound.push(ServerMessage::Error {
                    session_id: Some(session_id),
                    message: "a diff comment needs a body".into(),
                });
                return;
            }
            let end = end_line.unwrap_or(line);
            let comment = juancoded_core::review::DiffComment {
                id: uuid::Uuid::new_v4().to_string(),
                session_id: session_id.clone(),
                file,
                side,
                // Normalised rather than trusted: a selection dragged upwards arrives
                // backwards, and a backwards range highlights nothing.
                line: line.min(end),
                end_line: line.max(end),
                body: text.to_string(),
                created_at: juancoded_core::model::now_ms(),
                quote,
                commit_sha,
                commit_subject,
            };
            if let Err(e) = reviews.add_comment(&comment) {
                outbound.push(ServerMessage::Error {
                    session_id: Some(session_id),
                    message: e.to_string(),
                });
                return;
            }
            outbound.push(diff_comments_frame(reviews, session_id));
        }

        ClientMessage::DiffCommentDelete {
            session_id,
            comment_id,
        } => {
            let Some(reviews) = reviews else {
                outbound.push(no_review_store(session_id));
                return;
            };
            let outcome = match &comment_id {
                Some(id) => reviews.remove_comment(&session_id, id).map(|removed| {
                    // A miss is reported rather than swallowed: the client was holding a
                    // comment this core does not have, which is worth it knowing.
                    (!removed).then(|| format!("no comment `{id}` on `{session_id}`"))
                }),
                None => reviews.clear_comments(&session_id).map(|()| None),
            };
            match outcome {
                Ok(None) => {}
                Ok(Some(message)) => outbound.push(ServerMessage::Error {
                    session_id: Some(session_id.clone()),
                    message,
                }),
                Err(e) => {
                    outbound.push(ServerMessage::Error {
                        session_id: Some(session_id),
                        message: e.to_string(),
                    });
                    return;
                }
            }
            outbound.push(diff_comments_frame(reviews, session_id));
        }

        ClientMessage::SearchSessions {
            query,
            limit,
            request_id,
        } => {
            // Off this connection's task, unlike every other frame here, because it is
            // the only one that reads the whole store: a scan of the conversation
            // records costs a few hundred milliseconds warm and a few seconds on the
            // first one after a start, and the socket it arrived on is the same socket
            // carrying every attached session's pty bytes. Answered out of band with
            // the `requestId` the client sent, which is what makes a late answer
            // discardable rather than confusing.
            let sessions = Arc::clone(sessions);
            let oob = fanout.oob.clone();
            tokio::task::spawn_blocking(move || {
                let hits = sessions.search(&query, limit);
                // A closed channel is a client that hung up mid-search; its answer is
                // nobody's now.
                let _ = oob.send(ServerMessage::SearchResults { request_id, hits });
            });
        }

        ClientMessage::HostInfo { request_id } => {
            let oob = fanout.oob.clone();
            tokio::task::spawn_blocking(move || {
                let providers = [
                    "claude",
                    "codex",
                    "opencode",
                    "kimi",
                    "antigravity",
                    "cursor",
                ]
                .into_iter()
                .filter(|p| juancoded_core::provider::resolve_provider_bin(p).is_some())
                .map(str::to_string)
                .collect();
                let home = std::env::var("HOME").unwrap_or_default();
                let _ = oob.send(ServerMessage::HostInfo {
                    request_id,
                    home,
                    providers,
                });
            });
        }

        // The four git writes. All four go the same way: resolve which worktree the
        // frame means, run it off this task, and answer with the `requestId` it came
        // with — so a slow one (a drafted commit message is seconds of a `claude` run)
        // never holds up the pty bytes on the same socket, and a late answer is
        // discardable rather than confusing.
        ClientMessage::SessionCommit {
            session_id,
            message,
            cwd,
            request_id,
        } => {
            let Some(target) = git_target(sessions, &session_id) else {
                outbound.push(unknown_session(&request_id, &session_id, "commit"));
                return;
            };
            let oob = fanout.oob.clone();
            tokio::task::spawn_blocking(move || {
                let cwd = resolve_worktree(&target, cwd.as_deref());
                let _ = oob.send(changes_reply(
                    request_id,
                    session_id,
                    "commit",
                    juancoded_core::git::commit_all(&cwd, &message),
                ));
            });
        }

        ClientMessage::SessionPush {
            session_id,
            cwd,
            request_id,
        } => {
            let Some(target) = git_target(sessions, &session_id) else {
                outbound.push(unknown_session(&request_id, &session_id, "push"));
                return;
            };
            let oob = fanout.oob.clone();
            tokio::task::spawn_blocking(move || {
                let cwd = resolve_worktree(&target, cwd.as_deref());
                let _ = oob.send(changes_reply(
                    request_id,
                    session_id,
                    "push",
                    juancoded_core::git::push_current(&cwd),
                ));
            });
        }

        ClientMessage::SessionRevert {
            session_id,
            path,
            hunk_index,
            cwd,
            request_id,
        } => {
            let Some(target) = git_target(sessions, &session_id) else {
                outbound.push(unknown_session(&request_id, &session_id, "revert"));
                return;
            };
            let oob = fanout.oob.clone();
            tokio::task::spawn_blocking(move || {
                let cwd = resolve_worktree(&target, cwd.as_deref());
                let outcome = match hunk_index {
                    Some(index) => juancoded_core::git::revert_hunk(&cwd, &path, index),
                    None => juancoded_core::git::revert_file(&cwd, &path),
                };
                let _ = oob.send(changes_reply(request_id, session_id, "revert", outcome));
            });
        }

        ClientMessage::SessionCommitMessage {
            session_id,
            cwd,
            request_id,
        } => {
            let Some(target) = git_target(sessions, &session_id) else {
                outbound.push(unknown_session(&request_id, &session_id, "commitMessage"));
                return;
            };
            let oob = fanout.oob.clone();
            // A task rather than `spawn_blocking`: the draft is an async `claude` run
            // with a timeout, and the blocking pool is for the `git` forks.
            tokio::task::spawn(async move {
                let cwd =
                    tokio::task::spawn_blocking(move || resolve_worktree(&target, cwd.as_deref()))
                        .await
                        .unwrap_or_default();
                let files = tokio::task::spawn_blocking({
                    let cwd = cwd.clone();
                    move || juancoded_core::git::diff(&cwd).files
                })
                .await
                .unwrap_or_default();
                let outcome = juancoded_core::commit_message::generate(&cwd, &files).await;
                let _ = oob.send(match outcome {
                    Ok(message) => ServerMessage::ChangesResult {
                        request_id,
                        session_id,
                        op: "commitMessage",
                        result: Some(serde_json::json!({ "message": message })),
                        error: None,
                    },
                    Err(e) => ServerMessage::ChangesResult {
                        request_id,
                        session_id,
                        op: "commitMessage",
                        result: None,
                        error: Some(e.0),
                    },
                });
            });
        }

        ClientMessage::DeleteSession { session_id } => {
            if refuse_if_busy(fanout, &session_id, outbound) {
                return;
            }
            // The frame is broadcast by the registry rather than pushed here: a
            // delete has to reach every connection, and a client that hears about its
            // own delete twice is a client that dropped the row twice. Off-task,
            // because releasing the worktree is git (seconds in a big repo).
            let id = session_id.clone();
            let attention = attention.cloned();
            let transcripts = transcripts.cloned();
            let analytics = analytics.cloned();
            start_lifecycle(id, sessions, client, fanout, move |sessions, reply| {
                // Read before the row goes.
                let row = analytics.as_ref().and(sessions.meta(&session_id));
                if let Some(attention) = attention {
                    if let Some(plane) = transcripts {
                        crate::transcript_pump::Pump::new().poll_session(
                            sessions,
                            &plane,
                            &session_id,
                            std::time::Instant::now(),
                        );
                    }
                    if let Err(e) = attention.retain_before_close(&session_id) {
                        reply.push(ServerMessage::Error {
                            session_id: Some(session_id),
                            message: e.to_string(),
                        });
                        return None;
                    }
                }
                match sessions.delete(&session_id) {
                    Ok(_) => {
                        if let Some((analytics, meta)) = analytics.as_ref().zip(row.as_ref()) {
                            analytics.session_meta("deleted", meta, None, serde_json::Value::Null);
                        }
                    }
                    Err(e) => reply.push(ServerMessage::Error {
                        session_id: Some(session_id),
                        message: e.to_string(),
                    }),
                }
                None
            });
        }

        ClientMessage::SubscribeScreen { session_id } => {
            // The grid dies with the pty, so a screen viewer on a dead session is
            // told to fall back to `attach` rather than handed a frozen picture.
            if !sessions.is_running(&session_id) {
                outbound.push(ServerMessage::Error {
                    session_id: Some(session_id),
                    message: StateError::NotRunning.to_string(),
                });
                return;
            }
            screens.insert(session_id.clone(), ScreenStreamer::new(session_id));
        }

        ClientMessage::UnsubscribeScreen { session_id } => {
            screens.remove(&session_id);
        }

        // Every one of these answers from the mounted `queue` service. A baseline goes
        // out on subscribe and a complete snapshot on every change, so a client's whole
        // job is to replace what it holds; there is no delta frame to miss.
        ClientMessage::SubscribeQueue { session_id } => {
            // Idempotent per session: a second subscribe from the same connection is
            // not a second snapshot.
            if !fanout.queue_watchers.insert(session_id.clone()) {
                return;
            }
            let Some(queue) = queue else {
                return queue_unavailable(&session_id, outbound);
            };
            // A session nobody has queued to gets an empty queue at revision 0 rather
            // than silence, which is what a client subscribing before the first message
            // needs in order to draw an empty dock instead of guessing.
            outbound.push(ServerMessage::Queue {
                snapshot: queue.snapshot(&session_id),
            });
        }

        ClientMessage::UnsubscribeQueue { session_id } => {
            fanout.queue_watchers.remove(&session_id);
        }

        // The transcript plane's baseline, and the same contract as the queue's: what
        // is answered here is complete for the history the daemon kept, and everything
        // after it arrives on the bus.
        //
        // The history is read out of the store rather than out of the CLI's own file.
        // Two reasons, both about this being the connection loop: replaying from the
        // source means re-parsing a jsonl that routinely runs to tens of megabytes,
        // and a session whose file has since been pruned would answer with nothing at
        // all. What the pump read is already ours.
        ClientMessage::SubscribeTranscript { session_id } => {
            if !fanout.transcript_watchers.insert(session_id.clone()) {
                return;
            }
            // A session with no transcript gets an empty replay rather than silence,
            // which is what a client needs in order to draw an empty panel instead of
            // waiting for a frame that is not coming. Same for a core with no plane
            // mounted: it does not advertise the capability, and a client that asked
            // anyway is answered honestly.
            let records = transcripts
                .map(|plane| plane.history(&session_id))
                .unwrap_or_default();
            outbound.push(ServerMessage::Transcript {
                session_id,
                replay: true,
                records,
            });
        }

        ClientMessage::UnsubscribeTranscript { session_id } => {
            fanout.transcript_watchers.remove(&session_id);
        }

        ClientMessage::QueueMessage { session_id, text } => {
            let Some(queue) = queue else {
                return queue_unavailable(&session_id, outbound);
            };
            // The queue keeps no session table of its own, so nothing below would
            // refuse a message addressed to a session that never existed: it would open
            // a lane for it and the client would watch its message sit there forever.
            // `queue-item-not-found` and not a code of its own, on the same grounds the
            // mutations share it: the session or the row you named is not there.
            if sessions.meta(&session_id).is_none() {
                return outbound.push(queue_refusal(&session_id, QueueError::NotFound));
            }
            // A whitespace-only text is not a message: it is dropped, and no snapshot
            // goes out for a queue that did not move. The snapshot for a real one rides
            // the bus like every other change, so every watcher sees it and not only
            // the client that sent this frame.
            if text.trim().is_empty() {
                return;
            }
            queue.enqueue(&session_id, Content::text(text), "wire");
        }

        ClientMessage::EditQueued {
            session_id,
            message_id,
            text,
        } => {
            let Some(queue) = queue else {
                return queue_unavailable(&session_id, outbound);
            };
            if let Err(e) = queue.edit(&session_id, &message_id, &text) {
                outbound.push(queue_refusal(&session_id, e));
            }
        }

        ClientMessage::DequeueMessage {
            session_id,
            message_id,
        } => {
            let Some(queue) = queue else {
                return queue_unavailable(&session_id, outbound);
            };
            if let Err(e) = queue.remove(&session_id, &message_id) {
                outbound.push(queue_refusal(&session_id, e));
            }
        }

        // The contribution surface is complete daemon-side and the `contributions`
        // capability is still withheld: nothing renders a descriptor yet, so a client
        // that switched its chrome on off the capability would draw nothing.
        ClientMessage::SubscribeContributions => {
            let snapshot = contributions.snapshot();
            // Idempotent: a second subscribe from the same connection is not a second
            // snapshot, exactly as for the queue.
            if fanout.contribution_revision == Some(snapshot.revision) {
                return;
            }
            fanout.contribution_revision = Some(snapshot.revision);
            outbound.push(ServerMessage::Contributions { snapshot });
        }

        ClientMessage::UnsubscribeContributions => {
            fanout.contribution_revision = None;
        }
        ClientMessage::HeavyQueueSubscribe => {
            // The receiver first, then the snapshot: a change landing between the two
            // is a duplicate frame rather than a missed one, and the frame is a
            // complete state, so a client that replaces what it holds twice ends up
            // right. Taking it again on a second subscribe would drop whatever the
            // first one has not drained yet, so an existing watch is left alone.
            if fanout.heavy.is_none() {
                fanout.heavy = Some(heavy.subscribe());
            }
            let snapshot = heavy.snapshot();
            fanout.heavy_sent = Some(Arc::clone(&snapshot));
            outbound.push(ServerMessage::HeavyQueue { snapshot });
        }
        ClientMessage::HeavyQueueUnsubscribe => {
            // Dropping the receiver is also what releases the daemon's poll: with no
            // receiver out, the tick reads no files at all.
            fanout.heavy = None;
            fanout.heavy_sent = None;
        }
        ClientMessage::HeavySetPriority { pid, prio } => {
            if !heavy.set_priority(pid, prio) {
                outbound.push(ServerMessage::Error {
                    session_id: None,
                    message: "heavy-job-not-found".into(),
                });
            }
        }
        ClientMessage::HeavySetSlots { slots } => {
            if !heavy.set_slots(slots) {
                outbound.push(ServerMessage::Error {
                    session_id: None,
                    message: "heavy-slots-invalid".into(),
                });
            }
        }
        ClientMessage::HeavyCancel { pid } => {
            // A pid with no entry in this queue is refused rather than signalled: see
            // `HeavyWatch::cancel` for why that check is the frame's safety property
            // and not a nicety.
            if !heavy.cancel(pid) {
                outbound.push(ServerMessage::Error {
                    session_id: None,
                    message: "heavy-job-not-found".into(),
                });
            }
        }

        ClientMessage::ActivateContribution {
            contribution,
            target,
            payload,
        } => {
            // The daemon runs the owning plugin's handler and answers. An id nobody
            // claims is `unhandled`, not an error: the client's snapshot is simply
            // older than the tree.
            let activation = juancoded_cordis::Activation {
                contribution: contribution.clone(),
                target,
                payload,
            };
            outbound.push(ServerMessage::ContributionResult {
                outcome: contributions.activate(&activation),
                contribution,
            });
        }

        // Feature-detected away by well-behaved clients; ignored either way, so an
        // older core can never kill a newer client.
        ClientMessage::SetReaperPolicy {
            minutes,
            window_ms,
            max_live,
        } => {
            let Some(reaper) = reaper else {
                outbound.push(ServerMessage::Error {
                    session_id: None,
                    message: "This core runs no session reaper".into(),
                });
                return;
            };
            // `windowMs` wins over `minutes`: it is the precise spelling, and a client
            // that sends both meant the exact one.
            if let Some(ms) = window_ms.or_else(|| minutes.map(|m| m * 60_000)) {
                reaper.set_window_ms(ms);
            }
            if let Some(max) = max_live {
                reaper.set_max_live(max);
            }
            debug!(
                window_ms = reaper.window_ms(),
                max_live = reaper.max_live(),
                "reaper policy set by a client"
            );
        }

        ClientMessage::SetReaperProtectedIds { session_ids } => {
            let Some(reaper) = reaper else {
                outbound.push(ServerMessage::Error {
                    session_id: None,
                    message: "This core runs no session reaper".into(),
                });
                return;
            };
            reaper.set_protected(client, session_ids.into_iter().collect());
        }

        // ── Tracked PRs (juancode-4lnv) ───────────────────────────────────────────
        ClientMessage::SubscribeTrackedPrs => {
            let Some(engine) = tracked_prs else {
                outbound.push(tracked_unavailable());
                return;
            };
            // Idempotent, like `subscribeQueue`: a second subscribe from one connection
            // is not a second snapshot. An empty list is still a snapshot, though —
            // silence would leave a client unable to tell "nothing is tracked" from
            // "this core did not answer".
            if fanout.tracked_prs.is_some() {
                return;
            }
            let tracked: Vec<TrackedPrWire> = engine.list().iter().map(Into::into).collect();
            fanout.tracked_prs = Some(tracked.clone());
            outbound.push(ServerMessage::TrackedPrs { tracked });
        }

        ClientMessage::TrackPr {
            cwd,
            pr,
            from_session_id,
        } => {
            let Some(engine) = tracked_prs else {
                outbound.push(tracked_unavailable());
                return;
            };
            let inherit = from_session_id.zip(chains.cloned());
            start_track(engine, cwd, pr, None, inherit, client);
        }

        ClientMessage::TrackPrInSession {
            cwd,
            pr,
            session_id,
        } => {
            let Some(engine) = tracked_prs else {
                outbound.push(tracked_unavailable());
                return;
            };
            let inherit = chains.map(|c| (session_id.clone(), Arc::clone(c)));
            start_track(engine, cwd, pr, Some(session_id), inherit, client);
        }

        ClientMessage::PrWebhook { repo, number } => {
            let Some(engine) = tracked_prs else {
                outbound.push(tracked_unavailable());
                return;
            };
            // Synchronous and unanswered: matching is a map lookup, and the refresh it
            // schedules is what takes the time. A count goes to the log rather than back
            // down the socket — the answer a client acts on is the list, and a client
            // that learns "0 matched" has nothing to do with it that the list does not
            // already say.
            engine.ingest_webhook(&repo, number);
        }

        ClientMessage::UntrackPr { tracked_id } => {
            let Some(engine) = tracked_prs else {
                outbound.push(tracked_unavailable());
                return;
            };
            // An id that is not tracked is silence, not an error: a client holding a
            // stale row and a client that untracked twice both want the same thing, and
            // the list they are already holding says it.
            engine.untrack(&tracked_id);
        }

        ClientMessage::ResolveTrackNotification {
            tracked_id,
            notification_id,
        } => {
            let Some(engine) = tracked_prs else {
                outbound.push(tracked_unavailable());
                return;
            };
            engine.resolve_notification(&tracked_id, &notification_id);
        }

        // Shared attention inbox (juancode-01n).
        ClientMessage::SubscribeAttention => {
            match tree.attention.and_then(|engine| engine.list().ok()) {
                Some(items) => {
                    fanout.attention = Some(items.clone());
                    outbound.push(ServerMessage::Attention { items });
                }
                None => outbound.push(ServerMessage::AttentionResult {
                    ok: false,
                    error: Some("attention-unavailable".into()),
                    request_id: None,
                }),
            }
        }
        ClientMessage::AcknowledgeAttention { id, request_id } => {
            let result = tree
                .attention
                .ok_or_else(|| anyhow::anyhow!("attention-unavailable"))
                .and_then(|engine| engine.acknowledge(&id));
            outbound.push(ServerMessage::AttentionResult {
                ok: result.is_ok(),
                error: result.err().map(|e| e.to_string()),
                request_id,
            });
        }
        // ── Chains (juancode-dbo.1) ───────────────────────────────────────────────
        ClientMessage::SubscribeChains { note_members } => {
            let Some(engine) = chains else {
                outbound.push(chain_result(
                    "subscribe",
                    None,
                    None,
                    Err("chain-unavailable"),
                ));
                return;
            };
            // Idempotent: a second subscribe is not a second snapshot.
            if fanout.chains {
                return;
            }
            fanout.chains = true;
            fanout.note_members = note_members;
            outbound.push(ServerMessage::Chains {
                chains: engine
                    .list()
                    .into_iter()
                    .map(|chain| chain_for(chain, fanout))
                    .collect(),
            });
        }

        ClientMessage::CreateChain {
            slug,
            name,
            request_id,
        } => {
            let outcome = chains.map_or(Err("chain-unavailable"), |c| match name {
                Some(name) => c.create_named(&slug, &name),
                None => c.create(&slug),
            });
            outbound.push(chain_result("create", Some(slug), request_id, outcome));
        }

        ClientMessage::CloseChain { slug, request_id } => {
            let outcome = chains.map_or(Err("chain-unavailable"), |c| c.close(&slug));
            outbound.push(chain_result("close", Some(slug), request_id, outcome));
        }

        ClientMessage::ReopenChain { slug, request_id } => {
            let outcome = chains.map_or(Err("chain-unavailable"), |c| c.reopen(&slug));
            outbound.push(chain_result("reopen", Some(slug), request_id, outcome));
        }

        ClientMessage::DeleteChain { slug, request_id } => {
            let outcome = match (notes, chains) {
                (Some(n), _) => n.delete_chain(&slug),
                (None, Some(c)) => c.delete(&slug),
                (None, None) => Err("chain-unavailable"),
            };
            outbound.push(chain_result("delete", Some(slug), request_id, outcome));
        }

        ClientMessage::SetChainParent {
            slug,
            parent,
            request_id,
        } => {
            let outcome = chains.map_or(Err("chain-unavailable"), |c| {
                c.set_parent(&slug, parent.as_deref())
            });
            outbound.push(chain_result("setParent", Some(slug), request_id, outcome));
        }

        ClientMessage::SetChainPinned {
            slug,
            pinned_at,
            request_id,
        } => {
            let outcome =
                chains.map_or(Err("chain-unavailable"), |c| c.set_pinned(&slug, pinned_at));
            outbound.push(chain_result("setPinned", Some(slug), request_id, outcome));
        }

        ClientMessage::SetChainEpic {
            session_id,
            epic,
            request_id,
        } => {
            let outcome = chains.map_or(Err("chain-unavailable"), |c| {
                c.set_epic_for_session(&session_id, &epic)
            });
            let slug = outcome.as_ref().ok().cloned();
            outbound.push(chain_result(
                "setEpic",
                slug,
                request_id,
                outcome.map(|_| ()),
            ));
        }

        ClientMessage::SetChainBrief {
            slug,
            brief,
            request_id,
        } => {
            let outcome = chains.map_or(Err("chain-unavailable"), |c| {
                c.set_brief(&slug, brief.as_deref())
            });
            outbound.push(chain_result("setBrief", Some(slug), request_id, outcome));
        }

        ClientMessage::RenameChain {
            slug,
            name,
            request_id,
        } => {
            let outcome = chains.map_or(Err("chain-unavailable"), |c| c.rename(&slug, &name));
            outbound.push(chain_result("rename", Some(slug), request_id, outcome));
        }

        ClientMessage::SetChainMember {
            kind,
            ref_id,
            slug,
            title,
            url,
            done,
            ticket,
            request_id,
        } => {
            // A note's chain is part of the note, so its revision has to count the move.
            let outcome = if kind == ChainMemberKind::Note {
                notes.map_or(Err("chain-unavailable"), |n| {
                    n.set_chain(&ref_id, slug.as_deref())
                })
            } else {
                chains.map_or(Err("chain-unavailable"), |c| {
                    c.set_member_reporting(kind, &ref_id, slug.as_deref(), title, url, done, ticket)
                })
            };
            outbound.push(chain_result("setMember", slug, request_id, outcome));
        }

        ClientMessage::SubscribeNotes => {
            // Idempotent: a second subscribe is not a second snapshot.
            if fanout.notes {
                return;
            }
            match notes.ok_or_else(notes_unavailable).and_then(|n| n.list()) {
                Ok(notes) => {
                    fanout.notes = true;
                    outbound.push(ServerMessage::Notes { notes });
                }
                Err(error) => outbound.push(note_result("subscribe", None, Err(error))),
            }
        }
        ClientMessage::GetNote { id, request_id } => {
            let outcome = notes.ok_or_else(notes_unavailable).and_then(|n| n.get(&id));
            outbound.push(note_result("get", request_id, outcome.map(NoteReply::Note)));
        }
        ClientMessage::SearchNotes { search, request_id } => {
            let outcome = notes
                .ok_or_else(notes_unavailable)
                .and_then(|n| n.search(&search));
            outbound.push(note_result(
                "search",
                request_id,
                outcome.map(NoteReply::Found),
            ));
        }
        ClientMessage::CreateNote { fields, request_id } => {
            let outcome = notes
                .ok_or_else(notes_unavailable)
                .and_then(|n| n.create(&fields));
            outbound.push(note_result(
                "create",
                request_id,
                outcome.map(NoteReply::Note),
            ));
        }
        ClientMessage::UpdateNote {
            id,
            revision,
            fields,
            request_id,
        } => {
            let outcome = notes
                .ok_or_else(notes_unavailable)
                .and_then(|n| n.update(&id, revision, &fields));
            outbound.push(note_result(
                "update",
                request_id,
                outcome.map(NoteReply::Note),
            ));
        }
        ClientMessage::InvalidNote {
            op,
            field,
            request_id,
        } => {
            let failure = NoteFailure {
                field: Some(field.into()),
                ..NoteFailure::new("note-invalid")
            };
            outbound.push(note_result(op, request_id, Err(failure)));
        }

        ClientMessage::SubscribeHandoffs { preview } => {
            let Some(engine) = chains else {
                outbound.push(handoff_result(
                    "subscribe",
                    None,
                    None,
                    Err("handoff-unavailable"),
                ));
                return;
            };
            if fanout.handoffs {
                return;
            }
            match handoff_snapshot(engine, preview) {
                Ok(handoffs) => {
                    fanout.handoffs = true;
                    fanout.handoff_preview = preview;
                    outbound.push(ServerMessage::Handoffs { handoffs, preview });
                }
                Err(error) => outbound.push(handoff_result("subscribe", None, None, Err(error))),
            }
        }
        ClientMessage::FetchHandoffs { slug, handoff_id } => {
            let Some(engine) = chains else {
                outbound.push(handoff_result(
                    "fetch",
                    None,
                    None,
                    Err("handoff-unavailable"),
                ));
                return;
            };
            match engine.handoffs() {
                Ok(all) => outbound.extend(
                    all.into_iter()
                        .filter(|h| match (&handoff_id, &slug) {
                            (Some(id), _) => &h.id == id,
                            (None, Some(slug)) => &h.chain_slug == slug,
                            (None, None) => false,
                        })
                        .map(|mut h| {
                            // A chain's history in the mode the subscription chose; one
                            // handoff asked for by id is the full read.
                            if handoff_id.is_none() && fanout.handoff_preview {
                                cut_summary(&mut h);
                            }
                            ServerMessage::Handoff { handoff: h }
                        }),
                ),
                Err(error) => outbound.push(handoff_result("fetch", handoff_id, None, Err(error))),
            }
        }
        ClientMessage::CreateHandoff {
            handoff,
            request_id,
        } => {
            let id = handoff.id.clone();
            let outcome = chains.map_or(Err("handoff-unavailable"), |engine| {
                engine.create_handoff(handoff)
            });
            outbound.push(handoff_result("create", Some(id), request_id, outcome));
        }
        ClientMessage::AdvanceHandoff {
            predecessor_id,
            handoff,
            request_id,
        } => {
            let id = handoff.id.clone();
            let outcome = chains.map_or(Err("handoff-unavailable"), |engine| {
                engine.advance_handoff(&predecessor_id, handoff)
            });
            outbound.push(handoff_result("advance", Some(id), request_id, outcome));
        }
        ClientMessage::AcknowledgeHandoff {
            handoff_id,
            request_id,
        } => {
            let outcome = chains.map_or(Err("handoff-unavailable"), |engine| {
                engine.acknowledge_handoff(&handoff_id)
            });
            outbound.push(handoff_result(
                "acknowledge",
                Some(handoff_id),
                request_id,
                outcome,
            ));
        }
        ClientMessage::CloseHandoff {
            handoff_id,
            reason,
            request_id,
        } => {
            let outcome = chains.map_or(Err("handoff-unavailable"), |engine| {
                engine.close_handoff(&handoff_id, &reason)
            });
            // A question to the human (chain_ask, juancode-8oa5.2) is answered by closing
            // it: the answer goes to the asker through its queue, which lands it on the
            // next idle and never over a draft. Only the call that closed it queues, so
            // the native inbox and a Telegram reply racing each other deliver once.
            // Mark delivery=sent once queued to a running asker; if the asker is not
            // running yet, delivery stays not_sent so the loop wake-up cron can recover.
            if let (Ok(Some(closed)), Some(queue)) = (&outcome, queue) {
                if closed.delivery == HandoffDelivery::Submitting {
                    if let Some(asker) = closed.answer_recipient() {
                        if sessions.is_running(asker) {
                            queue.enqueue(asker, Content::text(reason.clone()), "handoff");
                            if let Some(engine) = chains {
                                if let Err(code) = engine.mark_handoff_delivered(&handoff_id) {
                                    warn!(handoff = %handoff_id, code, "could not mark handoff answer delivered");
                                }
                            }
                        }
                    }
                }
            }
            let outcome = outcome.map(|_| ());
            outbound.push(handoff_result(
                "close",
                Some(handoff_id),
                request_id,
                outcome,
            ));
        }
        ClientMessage::MarkHandoffDelivered {
            handoff_id,
            request_id,
        } => {
            let outcome = chains.map_or(Err("handoff-unavailable"), |engine| {
                engine.mark_handoff_delivered(&handoff_id)
            });
            outbound.push(handoff_result(
                "markDelivered",
                Some(handoff_id),
                request_id,
                outcome,
            ));
        }

        ClientMessage::Unknown { r#type } => debug!(r#type, "ignoring unimplemented message"),
    }
}

/// The `handoffs` snapshot: every handoff whole, or (preview) only open chains' handoffs
/// with summaries cut, which keeps a phone's connect small (juancode-vyae.1: the whole
/// book was 3.1 MB, nearly all of it summaries of closed chains).
fn handoff_snapshot(engine: &Chains, preview: bool) -> Result<Vec<Handoff>, ChainRefusal> {
    let all = engine.handoffs()?;
    if !preview {
        return Ok(all);
    }
    let open: HashSet<String> = engine
        .list()
        .into_iter()
        .filter(|c| c.state == ChainState::Active)
        .map(|c| c.slug)
        .collect();
    Ok(all
        .into_iter()
        .filter(|h| open.contains(&h.chain_slug))
        .map(|mut h| {
            cut_summary(&mut h);
            h
        })
        .collect())
}

fn cut_summary(h: &mut Handoff) {
    if let Some((at, _)) = h
        .summary
        .char_indices()
        .nth(crate::wire::HANDOFF_PREVIEW_CHARS)
    {
        h.summary.truncate(at);
    }
}

fn handoff_result(
    op: &'static str,
    id: Option<String>,
    request_id: Option<String>,
    outcome: Result<(), &str>,
) -> ServerMessage {
    ServerMessage::HandoffResult {
        request_id,
        op,
        id,
        error: outcome.err().map(str::to_string),
    }
}

/// Why `parent` cannot become `id`'s parent: unknown, itself, or a descendant of
/// `id` (a loop the escalation walk and the sidebar tree would both chase).
fn parent_refusal(sessions: &Arc<dyn SessionsApi>, id: &str, parent: &str) -> Option<String> {
    if sessions.meta(parent).is_none() {
        return Some("Parent session not found".into());
    }
    let mut cur = Some(parent.to_string());
    for _ in 0..=sessions.sessions().len() {
        let c = cur?;
        if c == id {
            return Some("Parent session would create a loop".into());
        }
        cur = sessions.meta(&c).and_then(|m| m.parent_session_id);
    }
    None
}

fn grid_or_default(cols: Option<u16>, rows: Option<u16>) -> (u16, u16) {
    (
        cols.unwrap_or(DEFAULT_GRID.0),
        rows.unwrap_or(DEFAULT_GRID.1),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use juancoded_core::chain::ChainMemberKind;
    use juancoded_state::registry::CreateRequest;

    fn fanout() -> Fanout {
        Fanout {
            attached: HashSet::new(),
            queue_watchers: HashSet::new(),
            transcript_watchers: HashSet::new(),
            contribution_revision: None,
            tracked_prs: None,
            heavy: None,
            heavy_sent: None,
            attention: None,
            attention_revision: None,
            chains: false,
            note_members: false,
            notes: false,
            handoffs: false,
            handoff_preview: false,
            carries: HashMap::new(),
            // Nothing in these tests reads the side channel; the receiver is dropped
            // and a send on it is the no-op a departed client already gets.
            oob: tokio::sync::mpsc::unbounded_channel().0,
            seed_timing: SeedTiming::default(),
            in_flight: HashMap::new(),
            // `Wire::step` swaps in a sender it reads; without one a create's
            // completion goes nowhere, like a departed client's.
            lifecycle: tokio::sync::mpsc::unbounded_channel().0,
        }
    }

    /// The same, against a real booted tree's contributions rather than an empty
    /// registry, for the frames that only mean something with chrome mounted.
    fn contribution_step(
        msg: ClientMessage,
        handles: &CoreHandles,
        fanout: &mut Fanout,
    ) -> Vec<ServerMessage> {
        let mut reply = Vec::new();
        let mut screens = HashMap::new();
        let mut ephemeral = EphemeralPtys::new(handles.pty.clone(), fanout.oob.clone());
        handle_client_message(
            msg,
            &Tree {
                analytics: handles.analytics.as_ref(),
                sessions: &handles.sessions,
                contributions: &handles.contributions,
                queue: handles.queue.as_ref(),
                transcripts: handles.transcripts.as_ref(),
                reaper: handles.reaper.as_ref(),
                tracked_prs: handles.tracked_prs.as_ref(),
                reviews: handles.reviews.as_ref(),
                attention: handles.attention.as_ref(),
                chains: handles.chains.as_ref(),
                notes: handles.notes.as_ref(),
                global_pause: &handles.global_pause,
                heavy: &handles.heavy,
            },
            1,
            fanout,
            &mut screens,
            &mut ephemeral,
            &mut reply,
        );
        reply
    }

    /// A registry of its own for every heavy-queue test, so nothing here can read,
    /// reorder or signal the developer's real `/tmp/claude-heavy-$UID` — or rewrite
    /// the live `~/.claude/heavy-queue.json` that other tooling on this machine reads.
    fn heavy_fixture(name: &str) -> (std::path::PathBuf, Arc<HeavyWatch>) {
        let root = std::env::temp_dir().join(format!(
            "conn-heavy-{}-{name}-{:?}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(root.join("queue")).unwrap();
        for (pid, since) in [(10, 100), (20, 200)] {
            let entry = serde_json::json!({
                "pid": pid, "prio": 0, "since": since, "slot": 0,
                "cmd": "pnpm build", "cwd": "/repo/pandora", "child": serde_json::Value::Null,
            });
            std::fs::write(
                root.join(format!("queue/{pid}.json")),
                serde_json::to_vec(&entry).unwrap(),
            )
            .unwrap();
        }
        let queue = juancoded_core::heavy::HeavyQueue::new(root.clone(), root.join("cfg.json"))
            .with_probes(Box::new(|_| true), Box::new(|_| None));
        (root, HeavyWatch::new(queue))
    }

    /// One frame through the handler against an isolated queue, folding in the
    /// pushed snapshots the loop would have drained afterwards.
    fn heavy_step(
        msg: ClientMessage,
        handles: &CoreHandles,
        heavy: &Arc<HeavyWatch>,
        fanout: &mut Fanout,
    ) -> Vec<ServerMessage> {
        let mut reply = Vec::new();
        let mut screens = HashMap::new();
        let mut ephemeral = EphemeralPtys::new(handles.pty.clone(), fanout.oob.clone());
        handle_client_message(
            msg,
            &Tree {
                analytics: handles.analytics.as_ref(),
                sessions: &handles.sessions,
                contributions: &handles.contributions,
                queue: handles.queue.as_ref(),
                transcripts: handles.transcripts.as_ref(),
                reaper: handles.reaper.as_ref(),
                tracked_prs: handles.tracked_prs.as_ref(),
                reviews: handles.reviews.as_ref(),
                attention: handles.attention.as_ref(),
                chains: handles.chains.as_ref(),
                notes: handles.notes.as_ref(),
                global_pause: &handles.global_pause,
                heavy,
            },
            1,
            fanout,
            &mut screens,
            &mut ephemeral,
            &mut reply,
        );
        drain_heavy(fanout, &mut reply);
        reply
    }

    fn waiting_pids(frames: &[ServerMessage]) -> Vec<Vec<i32>> {
        frames
            .iter()
            .filter_map(|m| match m {
                ServerMessage::HeavyQueue { snapshot } => {
                    Some(snapshot.waiting.iter().map(|j| j.pid).collect())
                }
                _ => None,
            })
            .collect()
    }

    #[tokio::test]
    async fn subscribing_to_the_heavy_queue_answers_with_the_whole_line() {
        let handles = crate::testing::handles();
        let (root, heavy) = heavy_fixture("subscribe");
        let mut fanout = fanout();

        let first = heavy_step(
            ClientMessage::HeavyQueueSubscribe,
            &handles,
            &heavy,
            &mut fanout,
        );
        assert_eq!(waiting_pids(&first), vec![vec![10, 20]]);
        assert!(fanout.heavy.is_some(), "the watch is held per connection");

        // A reorder reaches a subscriber without another subscribe, and the frame is
        // the whole queue rather than a delta.
        let after = heavy_step(
            ClientMessage::HeavySetPriority { pid: 20, prio: 5 },
            &handles,
            &heavy,
            &mut fanout,
        );
        assert_eq!(waiting_pids(&after), vec![vec![20, 10]]);

        heavy_step(
            ClientMessage::HeavyQueueUnsubscribe,
            &handles,
            &heavy,
            &mut fanout,
        );
        assert!(fanout.heavy.is_none());
        // And nothing reaches a connection that stopped watching.
        let silent = heavy_step(
            ClientMessage::HeavySetPriority { pid: 20, prio: 9 },
            &handles,
            &heavy,
            &mut fanout,
        );
        assert!(waiting_pids(&silent).is_empty());
        std::fs::remove_dir_all(&root).ok();
    }

    #[tokio::test]
    async fn the_three_heavy_refusals_say_which_one_they_are() {
        let handles = crate::testing::handles();
        let (root, heavy) = heavy_fixture("refusals");
        let mut fanout = fanout();
        heavy_step(
            ClientMessage::HeavyQueueSubscribe,
            &handles,
            &heavy,
            &mut fanout,
        );

        let message = |frames: Vec<ServerMessage>| match frames.first() {
            Some(ServerMessage::Error { message, .. }) => message.clone(),
            other => panic!("expected an error, got {other:?}"),
        };

        // A job that finished between a client's snapshot and its click.
        assert_eq!(
            message(heavy_step(
                ClientMessage::HeavySetPriority { pid: 999, prio: 1 },
                &handles,
                &heavy,
                &mut fanout,
            )),
            "heavy-job-not-found"
        );
        // A queue with no slots admits nothing forever.
        assert_eq!(
            message(heavy_step(
                ClientMessage::HeavySetSlots { slots: 0 },
                &handles,
                &heavy,
                &mut fanout,
            )),
            "heavy-slots-invalid"
        );
        // And the one that matters: a pid this queue does not hold is refused rather
        // than signalled, so the frame is not an arbitrary-kill gadget.
        assert_eq!(
            message(heavy_step(
                ClientMessage::HeavyCancel { pid: 424_242 },
                &handles,
                &heavy,
                &mut fanout,
            )),
            "heavy-job-not-found"
        );
        std::fs::remove_dir_all(&root).ok();
    }

    #[tokio::test]
    async fn widening_the_heavy_queue_is_published_as_state() {
        let handles = crate::testing::handles();
        let (root, heavy) = heavy_fixture("slots");
        let mut fanout = fanout();
        heavy_step(
            ClientMessage::HeavyQueueSubscribe,
            &handles,
            &heavy,
            &mut fanout,
        );

        let frames = heavy_step(
            ClientMessage::HeavySetSlots { slots: 3 },
            &handles,
            &heavy,
            &mut fanout,
        );
        let [ServerMessage::HeavyQueue { snapshot }] = &frames[..] else {
            panic!("expected one queue frame, got {frames:?}");
        };
        assert_eq!(snapshot.slots, 3);
        // The wrapper's own default for the other half, reported rather than invented.
        assert_eq!(snapshot.worker_cap, 4);
        std::fs::remove_dir_all(&root).ok();
    }

    #[tokio::test]
    async fn a_search_is_answered_out_of_band_under_the_id_the_client_sent() {
        // The two facts the wire owes a search box: the answer arrives on the socket
        // without the handler having held it up, and it carries back the id that says
        // which keystroke it belongs to. What is IN it is the store's business, and
        // `juancoded-persistence` tests that.
        let handles = crate::testing::handles();
        let (oob_tx, mut oob_rx) = tokio::sync::mpsc::unbounded_channel();
        let mut fanout = fanout();
        fanout.oob = oob_tx;

        let reply = contribution_step(
            ClientMessage::SearchSessions {
                query: "the reaper window".into(),
                limit: 10,
                request_id: "r-7".into(),
            },
            &handles,
            &mut fanout,
        );
        assert!(
            reply.is_empty(),
            "the handler answers nothing inline: {reply:?}"
        );

        let answer = tokio::time::timeout(std::time::Duration::from_secs(5), oob_rx.recv())
            .await
            .expect("the search answered within five seconds")
            .expect("the side channel is open");
        let ServerMessage::SearchResults { request_id, .. } = answer else {
            panic!("expected search results, got {answer:?}");
        };
        assert_eq!(request_id, "r-7");
    }

    #[tokio::test]
    async fn a_preview_handoff_snapshot_holds_open_chains_with_cut_summaries() {
        use juancoded_core::chain::{HandoffDelivery, HandoffOwner, HandoffState};
        // juancode-vyae.1: the whole book was 3.1 MB on every phone connect.
        let mut handles = crate::testing::handles();
        let store: Arc<dyn juancoded_persistence::chain_store::ChainStore> =
            Arc::new(juancoded_persistence::SqliteStore::in_memory().unwrap());
        let chains = crate::chains::Chains::new(Arc::clone(&handles.sessions), store);
        handles.chains = Some(Arc::clone(&chains));
        let owner = handles
            .sessions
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
            .unwrap()
            .id;
        let long = "é".repeat(crate::wire::HANDOFF_PREVIEW_CHARS + 50);
        for (id, slug) in [("live", "open-chain"), ("old", "done-chain")] {
            chains.create(slug).unwrap();
            chains
                .create_handoff(Handoff {
                    id: id.into(),
                    chain_slug: slug.into(),
                    source: HandoffOwner::Session(owner.clone()),
                    target: HandoffOwner::Human,
                    beads_issue: None,
                    summary: long.clone(),
                    created_at: 0,
                    updated_at: 0,
                    state: HandoffState::Pending,
                    closure_reason: None,
                    predecessor_id: None,
                    successor_id: None,
                    evidence_ref: None,
                    delivery: HandoffDelivery::NotSent,
                })
                .unwrap();
        }
        chains.close("done-chain").unwrap();

        // An old client (no flag) still gets every handoff whole.
        let mut old = fanout();
        let reply = contribution_step(
            ClientMessage::SubscribeHandoffs { preview: false },
            &handles,
            &mut old,
        );
        let json: serde_json::Value = serde_json::from_str(&reply[0].to_json()).unwrap();
        assert_eq!(json["handoffs"].as_array().unwrap().len(), 2);
        assert_eq!(json["handoffs"][0]["summary"], long.as_str());
        assert!(json.get("preview").is_none());

        // A preview subscriber: only the open chain, the summary a cut string.
        let mut phone = fanout();
        let reply = contribution_step(
            ClientMessage::SubscribeHandoffs { preview: true },
            &handles,
            &mut phone,
        );
        let json: serde_json::Value = serde_json::from_str(&reply[0].to_json()).unwrap();
        assert_eq!(json["type"], "handoffs");
        assert_eq!(json["preview"], true);
        let items = json["handoffs"].as_array().unwrap();
        assert_eq!(items.len(), 1);
        assert_eq!(items[0]["id"], "live");
        let preview = items[0]["summary"].as_str().unwrap();
        assert_eq!(preview.chars().count(), crate::wire::HANDOFF_PREVIEW_CHARS);
        assert!(long.starts_with(preview));

        // The closed chain's history on demand, previewed; one handoff by id, whole.
        let fetched = contribution_step(
            ClientMessage::FetchHandoffs {
                slug: Some("done-chain".into()),
                handoff_id: None,
            },
            &handles,
            &mut phone,
        );
        let [ServerMessage::Handoff { handoff }] = fetched.as_slice() else {
            panic!("expected one handoff frame, got {fetched:?}");
        };
        assert_eq!(
            (handoff.id.as_str(), handoff.summary.chars().count()),
            ("old", crate::wire::HANDOFF_PREVIEW_CHARS)
        );
        let fetched = contribution_step(
            ClientMessage::FetchHandoffs {
                slug: None,
                handoff_id: Some("old".into()),
            },
            &handles,
            &mut phone,
        );
        let [ServerMessage::Handoff { handoff }] = fetched.as_slice() else {
            panic!("expected one handoff frame, got {fetched:?}");
        };
        assert_eq!(handoff.summary, long);
    }

    #[test]
    fn subscribing_to_contributions_answers_with_the_whole_list_once() {
        let handles = crate::testing::handles();
        let mut fanout = fanout();

        let first = contribution_step(ClientMessage::SubscribeContributions, &handles, &mut fanout);
        let [ServerMessage::Contributions { snapshot }] = &first[..] else {
            panic!("expected one snapshot, got {first:?}");
        };
        assert_eq!(snapshot.schema_version, 1);
        let ids: Vec<&str> = snapshot.items.iter().map(|c| c.id.as_str()).collect();
        assert!(ids.contains(&"session.badge.waiting"), "{ids:?}");

        // A second subscribe on an unchanged tree is not a second snapshot.
        assert!(
            contribution_step(ClientMessage::SubscribeContributions, &handles, &mut fanout,)
                .is_empty()
        );

        // And unsubscribing stops the watch for this connection only.
        contribution_step(
            ClientMessage::UnsubscribeContributions,
            &handles,
            &mut fanout,
        );
        assert_eq!(fanout.contribution_revision, None);
    }

    #[test]
    fn activating_a_contribution_answers_with_what_the_plugin_decided() {
        let handles = crate::testing::handles();
        let mut fanout = fanout();

        let out = contribution_step(
            ClientMessage::ActivateContribution {
                contribution: juancoded_cordis::plugins::INTERRUPT_ID.into(),
                target: Some("s-1".into()),
                payload: serde_json::Value::Null,
            },
            &handles,
            &mut fanout,
        );
        let [ServerMessage::ContributionResult {
            contribution,
            outcome,
        }] = &out[..]
        else {
            panic!("expected one result, got {out:?}");
        };
        assert_eq!(contribution, juancoded_cordis::plugins::INTERRUPT_ID);
        assert_eq!(
            outcome,
            &juancoded_cordis::ActivationOutcome::Handled {
                result: serde_json::json!({ "interrupted": "s-1" })
            }
        );
    }

    #[test]
    fn activating_an_id_the_tree_does_not_have_is_answered_not_an_error() {
        let handles = crate::testing::handles();
        let mut fanout = fanout();
        let out = contribution_step(
            ClientMessage::ActivateContribution {
                contribution: "nobody.here".into(),
                target: None,
                payload: serde_json::Value::Null,
            },
            &handles,
            &mut fanout,
        );
        assert!(matches!(
            out.as_slice(),
            [ServerMessage::ContributionResult {
                outcome: juancoded_cordis::ActivationOutcome::Unhandled,
                ..
            }]
        ));
    }

    #[tokio::test]
    async fn subscribing_to_a_transcript_answers_with_a_baseline_and_only_once() {
        let handles = crate::testing::handles();
        let id = handles
            .sessions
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
            .id;
        let mut fanout = fanout();

        // A session with no transcript yet is an empty replay, not silence: a client
        // needs to know the panel is empty rather than that its frame is still coming.
        let first = contribution_step(
            ClientMessage::SubscribeTranscript {
                session_id: id.clone(),
            },
            &handles,
            &mut fanout,
        );
        match first.as_slice() {
            [ServerMessage::Transcript {
                session_id,
                replay,
                records,
            }] => {
                assert_eq!(session_id, &id);
                assert!(*replay, "the baseline is a replay");
                assert!(records.is_empty());
            }
            other => panic!("expected one transcript frame, got {other:?}"),
        }
        assert!(fanout.transcript_watchers.contains(&id));

        // Idempotent per session, like the queue's: a second subscribe is not a second
        // baseline, because a client that re-sent one would redraw a history it holds.
        let again = contribution_step(
            ClientMessage::SubscribeTranscript {
                session_id: id.clone(),
            },
            &handles,
            &mut fanout,
        );
        assert!(again.is_empty());

        // Unsubscribing drops the watch, and with it every live batch the bus carries.
        contribution_step(
            ClientMessage::UnsubscribeTranscript {
                session_id: id.clone(),
            },
            &handles,
            &mut fanout,
        );
        assert!(!fanout.transcript_watchers.contains(&id));
    }

    /// One connection's worth of the loop, minus the socket.
    ///
    /// It exists because the queue's frames no longer come from the registry's event
    /// stream: a mutation publishes a complete snapshot on the cordis bus, and the loop
    /// forwards it to whichever of its watchers it belongs to. A test that read the
    /// queue back out instead would be asserting its own read rather than the frame the
    /// client would have received, and would pass just as happily if nothing were
    /// published at all.
    struct Wire {
        handles: CoreHandles,
        events: tokio::sync::broadcast::Receiver<SessionEvent>,
        published: Arc<std::sync::Mutex<Vec<QueueSnapshot>>>,
        /// This connection's editor and shell panes, held across steps because that is
        /// what they are: an `openTerminal` in one frame and the `resize` that
        /// addresses it in the next are the same pane.
        ephemeral: EphemeralPtys,
        /// Where the ephemeral pumps put their `output` and `exit` frames — the side
        /// channel the real loop drains in its own select arm.
        oob: tokio::sync::mpsc::UnboundedReceiver<ServerMessage>,
        tracked: tokio::sync::broadcast::Receiver<TrackedPrChange>,
        /// The paused-set changes the loop folds in ahead of everything else.
        pause: tokio::sync::broadcast::Receiver<Vec<String>>,
        /// The chain changes, which the loop forwards on its own arm after the reply.
        chains: tokio::sync::broadcast::Receiver<ChainChange>,
        /// Off-task creates report here; `step` waits for them like the loop's arm.
        lifecycle_tx: tokio::sync::mpsc::UnboundedSender<LifecycleDone>,
        lifecycle: tokio::sync::mpsc::UnboundedReceiver<LifecycleDone>,
        notes: tokio::sync::broadcast::Receiver<Note>,
        _listener: juancoded_cordis::Effect,
    }

    impl Wire {
        fn new() -> Self {
            let handles = crate::testing::handles();
            let events = handles.sessions.subscribe();
            let published: Arc<std::sync::Mutex<Vec<QueueSnapshot>>> = Arc::default();
            let sink = Arc::clone(&published);
            let listener = handles.bus.on::<QueueChanged, _>("test.queue", move |s| {
                sink.lock().unwrap().push(s.clone());
            });
            let (oob_tx, oob) = tokio::sync::mpsc::unbounded_channel();
            let (lifecycle_tx, lifecycle) = tokio::sync::mpsc::unbounded_channel();
            let tracked = handles
                .tracked_prs
                .as_ref()
                .expect("the test tree mounts a store, so it has a watch list")
                .subscribe();
            let pause = handles.global_pause.subscribe();
            let chains = handles
                .chains
                .as_ref()
                .expect("the test tree mounts a store, so it has a chains book")
                .subscribe();
            let notes = handles
                .notes
                .as_ref()
                .expect("the test tree mounts a store, so it has a notes book")
                .subscribe();
            Self {
                ephemeral: EphemeralPtys::with_commands(
                    handles.pty.clone(),
                    oob_tx,
                    crate::ephemeral::testing::cat_commands(),
                ),
                handles,
                events,
                published,
                oob,
                tracked,
                pause,
                chains,
                lifecycle_tx,
                lifecycle,
                notes,
                _listener: listener,
            }
        }

        /// Wait for one frame the pumps owe this client, or give up.
        ///
        /// A real pty is a real process: its first bytes and its exit arrive when the
        /// scheduler says so, not when the frame that started it returns.
        async fn awaited(&mut self, within: Duration) -> Option<ServerMessage> {
            tokio::time::timeout(within, self.oob.recv()).await.ok()?
        }

        fn tracked_prs(&self) -> &Arc<TrackedPrs> {
            self.handles
                .tracked_prs
                .as_ref()
                .expect("the test tree mounts a watch list")
        }

        /// The tracked-PR frames the loop's own select arm would have produced, waiting
        /// up to a second for the first one.
        ///
        /// A wait rather than a drain, because `trackPr` is deliberately answered by a
        /// background task — it makes a worktree and spawns a CLI — so the frame arrives
        /// after the handler has already returned. That is the shape of the real thing,
        /// not a test artefact.
        /// The frames of a change the test is waiting FOR, waited out by content.
        ///
        /// A track spawns the driving session, which is a worktree's worth of git and a
        /// CLI exec before the new list is published: measured at 3.88s on 2026-09-19 on
        /// a machine whose EndpointSecurity agent charges ~0.7s for every exec, against
        /// the one second this used to allow — which is the whole of why this was red,
        /// and none of it was the wire. So the wait ends when the frame arrives, and the
        /// clock is only here so a genuine hang fails instead of running forever.
        async fn tracked_frames(&mut self, fanout: &mut Fanout) -> Vec<ServerMessage> {
            let hang = std::time::Instant::now() + Duration::from_secs(60);
            let mut out = Vec::new();
            while out.is_empty() && std::time::Instant::now() < hang {
                if let Ok(Ok(change)) =
                    tokio::time::timeout(Duration::from_millis(100), self.tracked.recv()).await
                {
                    push_tracked(change, fanout, &mut out);
                }
            }
            out.append(&mut self.queued_tracked_frames(fanout));
            out
        }

        /// The frames of the changes already published, and no clock at all.
        ///
        /// What "nothing was sent" has to mean for the clauses that assert it. Every
        /// publisher a test drives here — `poll_once`, `untrack` — has published before
        /// it returns, so a drain that comes back empty IS the assertion, where a wait
        /// would only be another measurement of how fast the machine is.
        fn queued_tracked_frames(&mut self, fanout: &mut Fanout) -> Vec<ServerMessage> {
            let mut out = Vec::new();
            while let Ok(change) = self.tracked.try_recv() {
                push_tracked(change, fanout, &mut out);
            }
            out
        }

        fn sessions(&self) -> &Arc<dyn SessionsApi> {
            &self.handles.sessions
        }

        fn queue(&self) -> &Arc<dyn QueueApi> {
            self.handles
                .queue
                .as_ref()
                .expect("the test tree mounts a queue")
        }

        fn session(&self) -> String {
            self.sessions()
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

        /// Feed one frame through the handler and fold in everything the loop would have
        /// sent for it, in the loop's own order: the registry's events, the handler's
        /// own reply, and then each published snapshot, gated on this connection's
        /// watches exactly as the loop gates them.
        fn step(&mut self, msg: ClientMessage, fanout: &mut Fanout) -> Vec<ServerMessage> {
            self.published.lock().unwrap().clear();
            fanout.lifecycle = self.lifecycle_tx.clone();
            let mut reply = Vec::new();
            let mut screens = HashMap::new();
            handle_client_message(
                msg,
                &Tree {
                    analytics: self.handles.analytics.as_ref(),
                    sessions: &self.handles.sessions,
                    contributions: &self.handles.contributions,
                    queue: self.handles.queue.as_ref(),
                    transcripts: self.handles.transcripts.as_ref(),
                    reaper: self.handles.reaper.as_ref(),
                    tracked_prs: self.handles.tracked_prs.as_ref(),
                    reviews: self.handles.reviews.as_ref(),
                    attention: self.handles.attention.as_ref(),
                    chains: self.handles.chains.as_ref(),
                    notes: self.handles.notes.as_ref(),
                    global_pause: &self.handles.global_pause,
                    heavy: &self.handles.heavy,
                },
                1,
                fanout,
                &mut screens,
                &mut self.ephemeral,
                &mut reply,
            );
            let mut ahead = Vec::new();
            let mut behind = Vec::new();
            drain_bus(&mut self.events, fanout, &mut ahead, &mut behind);
            ahead.extend(reply);
            ahead.extend(behind);
            // A create runs on the blocking pool; blocking this thread on it is fine.
            let deadline = std::time::Instant::now() + Duration::from_secs(30);
            while !fanout.in_flight.is_empty() {
                match self.lifecycle.try_recv() {
                    Ok(done) => finish_lifecycle(done, fanout, &mut self.events, &mut ahead),
                    Err(_) => {
                        assert!(
                            std::time::Instant::now() < deadline,
                            "a create never finished"
                        );
                        std::thread::sleep(Duration::from_millis(5));
                    }
                }
            }
            ahead.extend(self.forwarded(fanout));
            // Behind the reply, as the loop's own arm delivers them: the mutation
            // published while the handler ran, and the arm runs on the next pass.
            while let Ok(change) = self.chains.try_recv() {
                push_chain(change, fanout, &mut ahead);
            }
            while let Ok(note) = self.notes.try_recv() {
                if fanout.notes {
                    ahead.push(ServerMessage::Note { note });
                }
            }
            // Last, and it goes to the FRONT: the same rule the loop applies at its
            // flush, so a test sees the set ahead of the exits it caused.
            prepend_pause(&mut self.pause, &mut ahead);
            drain_heavy(fanout, &mut ahead);
            ahead
        }

        /// Wait for a session's pty to actually die.
        ///
        /// A kill is asynchronous and every rule the pause follows is a predicate on
        /// liveness, so a test that asserted before the reap would be asserting the
        /// wrong state. Polled rather than read off the bus, because `step` needs those
        /// events to build the frames it returns.
        async fn wait_for_exit(&self, id: &str) {
            let deadline = std::time::Instant::now() + Duration::from_secs(10);
            while self.handles.sessions.is_running(id) {
                assert!(std::time::Instant::now() < deadline, "no exit for {id}");
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
        }

        /// The queue frames the loop's own select arm would have produced.
        fn forwarded(&self, fanout: &Fanout) -> Vec<ServerMessage> {
            self.published
                .lock()
                .unwrap()
                .iter()
                .filter(|s| fanout.queue_watchers.contains(&s.session))
                .cloned()
                .map(|snapshot| ServerMessage::Queue { snapshot })
                .collect()
        }
    }

    /// The queue snapshots in a batch of frames, as their item texts. Everything else a
    /// session emits while this runs (output, activity, a grid grant) is somebody else's
    /// assertion.
    fn snapshots(frames: &[ServerMessage]) -> Vec<Vec<String>> {
        frames
            .iter()
            .filter_map(|f| match f {
                ServerMessage::Queue { snapshot } => Some(
                    snapshot
                        .items
                        .iter()
                        .map(|i| i.content.as_text().unwrap_or("<keys>").to_string())
                        .collect(),
                ),
                _ => None,
            })
            .collect()
    }

    /// Every error code in a batch of frames.
    fn codes(frames: &[ServerMessage]) -> Vec<&str> {
        frames
            .iter()
            .filter_map(|f| match f {
                ServerMessage::Error { message, .. } => Some(message.as_str()),
                _ => None,
            })
            .collect()
    }

    /// The wire half of scenario 10: a watcher gets the complete ordered list on
    /// subscribe and after every change, gets nothing for a change that did not happen,
    /// and stops hearing about the queue once it unsubscribes.
    #[tokio::test]
    async fn a_watcher_gets_the_whole_queue_on_subscribe_and_after_every_change() {
        let mut wire = Wire::new();
        let mut fanout = fanout();
        let id = wire.session();

        let subscribed = wire.step(
            ClientMessage::SubscribeQueue {
                session_id: id.clone(),
            },
            &mut fanout,
        );
        assert_eq!(
            snapshots(&subscribed),
            vec![Vec::<String>::new()],
            "an empty queue is still a snapshot: silence would leave a client guessing"
        );

        // A second subscribe is not a second snapshot.
        let again = wire.step(
            ClientMessage::SubscribeQueue {
                session_id: id.clone(),
            },
            &mut fanout,
        );
        assert!(snapshots(&again).is_empty());

        let first = wire.step(
            ClientMessage::QueueMessage {
                session_id: id.clone(),
                text: "first".into(),
            },
            &mut fanout,
        );
        assert_eq!(snapshots(&first), vec![vec!["first".to_string()]]);

        let second = wire.step(
            ClientMessage::QueueMessage {
                session_id: id.clone(),
                text: "second".into(),
            },
            &mut fanout,
        );
        assert_eq!(
            snapshots(&second),
            vec![vec!["first".to_string(), "second".to_string()]],
            "the frame is the whole list, in insertion order, not a delta"
        );

        let blank = wire.step(
            ClientMessage::QueueMessage {
                session_id: id.clone(),
                text: "   ".into(),
            },
            &mut fanout,
        );
        assert!(
            snapshots(&blank).is_empty(),
            "a whitespace-only message is not queued, so no snapshot goes out"
        );

        // An edit keeps the occurrence's id and its place, so the snapshot that follows
        // is the same two rows in the same order with one of them rewritten.
        let head = wire.queue().snapshot(&id).items[0].id.clone();
        let edited = wire.step(
            ClientMessage::EditQueued {
                session_id: id.clone(),
                message_id: head.clone(),
                text: "first, revised".into(),
            },
            &mut fanout,
        );
        assert_eq!(
            snapshots(&edited),
            vec![vec!["first, revised".to_string(), "second".to_string()]]
        );
        assert_eq!(
            wire.queue().snapshot(&id).items[0].id,
            head,
            "an edit is not a requeue: a new id would send the message to the back"
        );

        let dequeued = wire.step(
            ClientMessage::DequeueMessage {
                session_id: id.clone(),
                message_id: head,
            },
            &mut fanout,
        );
        assert_eq!(snapshots(&dequeued), vec![vec!["second".to_string()]]);

        let missing = wire.step(
            ClientMessage::DequeueMessage {
                session_id: id.clone(),
                message_id: "never-queued".into(),
            },
            &mut fanout,
        );
        assert!(
            snapshots(&missing).is_empty(),
            "removing nothing changes nothing, so no snapshot goes out"
        );
        assert_eq!(codes(&missing), ["queue-item-not-found"]);

        let _ = wire.step(
            ClientMessage::UnsubscribeQueue {
                session_id: id.clone(),
            },
            &mut fanout,
        );
        let after = wire.step(
            ClientMessage::QueueMessage {
                session_id: id.clone(),
                text: "third".into(),
            },
            &mut fanout,
        );
        assert!(
            snapshots(&after).is_empty(),
            "the watch is gone, so the queue is no longer this client's business"
        );
        // The message itself was still queued: unsubscribing is a client's choice about
        // frames, not a mute button on the queue.
        assert_eq!(wire.queue().snapshot(&id).items.len(), 2);
    }

    /// The claim is where a client's addressing rights end. Once the delivery engine
    /// holds an occurrence, editing it would rewrite text that is already in the agent's
    /// box, so both mutations answer the same code a stale id gets.
    #[tokio::test]
    async fn an_occurrence_the_engine_has_claimed_is_no_longer_the_clients_to_change() {
        let mut wire = Wire::new();
        let mut fanout = fanout();
        let id = wire.session();
        let _ = wire.step(
            ClientMessage::SubscribeQueue {
                session_id: id.clone(),
            },
            &mut fanout,
        );
        let _ = wire.step(
            ClientMessage::QueueMessage {
                session_id: id.clone(),
                text: "ship it".into(),
            },
            &mut fanout,
        );
        let item = wire.queue().snapshot(&id).items[0].id.clone();

        // The engine takes the row. Held, not settled: this is the state a delivery is
        // in while its paste sits in the box waiting for the Enter.
        let claim = wire.queue().claim_next(&id).expect("the head is claimable");
        assert_eq!(claim.id, item);

        let edit = wire.step(
            ClientMessage::EditQueued {
                session_id: id.clone(),
                message_id: item.clone(),
                text: "actually, do not".into(),
            },
            &mut fanout,
        );
        assert_eq!(codes(&edit), ["queue-item-not-found"]);
        let remove = wire.step(
            ClientMessage::DequeueMessage {
                session_id: id.clone(),
                message_id: item.clone(),
            },
            &mut fanout,
        );
        assert_eq!(codes(&remove), ["queue-item-not-found"]);
        assert_eq!(
            wire.queue()
                .snapshot(&id)
                .get(&item)
                .unwrap()
                .content
                .as_text(),
            Some("ship it"),
            "a refused edit must not have changed anything"
        );

        // A missing session answers with the very same code, and that is deliberate: a
        // client holding a stale row cannot tell the two apart and must not try.
        let ghost = wire.step(
            ClientMessage::DequeueMessage {
                session_id: "no-such-session".into(),
                message_id: item,
            },
            &mut fanout,
        );
        assert_eq!(codes(&ghost), ["queue-item-not-found"]);
    }

    /// A queue watch is per-connection: one client's unsubscribe cannot silence
    /// another's, and a change made by anyone reaches every watcher.
    #[tokio::test]
    async fn one_connections_watch_says_nothing_about_anothers() {
        let mut wire = Wire::new();
        let mut watcher = fanout();
        let mut bystander = fanout();
        let id = wire.session();
        let _ = wire.step(
            ClientMessage::SubscribeQueue {
                session_id: id.clone(),
            },
            &mut watcher,
        );

        // The bystander sends the message and hears nothing back: it never asked to
        // watch. The watcher hears about it because the snapshot is published to the
        // bus, not returned to whoever caused it.
        let sent = wire.step(
            ClientMessage::QueueMessage {
                session_id: id.clone(),
                text: "steer".into(),
            },
            &mut bystander,
        );
        assert!(snapshots(&sent).is_empty(), "it never asked to watch");

        let heard = wire.forwarded(&watcher);
        assert_eq!(snapshots(&heard), vec![vec!["steer".to_string()]]);
    }

    #[tokio::test]
    async fn answering_a_question_queues_it_to_the_asker_once() {
        use juancoded_core::chain::{Handoff, HandoffDelivery, HandoffOwner, HandoffState};
        let mut wire = Wire::new();
        let mut fanout = fanout();
        let asker = wire.session();
        let chains = Arc::clone(wire.handles.chains.as_ref().unwrap());
        chains.create("ask").unwrap();
        let question = Handoff {
            id: "q1".into(),
            chain_slug: "ask".into(),
            source: HandoffOwner::Session(asker.clone()),
            target: HandoffOwner::Human,
            beads_issue: None,
            summary: "❓ Which?".into(),
            created_at: 0,
            updated_at: 0,
            state: HandoffState::Pending,
            closure_reason: None,
            predecessor_id: None,
            successor_id: None,
            evidence_ref: None,
            delivery: HandoffDelivery::NotSent,
        };
        chains.create_handoff(question.clone()).unwrap();
        chains
            .create_handoff(Handoff {
                id: "update".into(),
                summary: format!(
                    "Result of session {asker} (idle) for parent, which is no longer running (exited or asleep), so no agent received it:\nRESULT\nstatus: done"
                ),
                ..question
            })
            .unwrap();
        let acknowledged = wire.step(
            ClientMessage::AcknowledgeHandoff {
                handoff_id: "update".into(),
                request_id: None,
            },
            &mut fanout,
        );
        assert!(
            acknowledged.iter().any(|frame| matches!(
                frame,
                ServerMessage::HandoffResult {
                    op: "acknowledge",
                    error: None,
                    ..
                }
            )),
            "{acknowledged:?}"
        );
        assert!(chains
            .handoffs()
            .unwrap()
            .iter()
            .any(|handoff| handoff.id == "update" && handoff.state == HandoffState::Acknowledged));
        wire.step(
            ClientMessage::CloseHandoff {
                handoff_id: "update".into(),
                reason: "legacy reply".into(),
                request_id: None,
            },
            &mut fanout,
        );
        assert!(wire.queue().snapshot(&asker).items.is_empty());
        let close = |reason: &str| ClientMessage::CloseHandoff {
            handoff_id: "q1".into(),
            reason: reason.into(),
            request_id: None,
        };
        // Native inbox and Telegram racing with the same answer, then a different one.
        wire.step(close("Option B"), &mut fanout);
        wire.step(close("Option B"), &mut fanout);
        let late = wire.step(close("Option A"), &mut fanout);
        assert!(matches!(
            late.as_slice(),
            [ServerMessage::HandoffResult { error: Some(e), .. }] if e == "handoff-closed"
        ));
        let queued: Vec<String> = wire
            .queue()
            .snapshot(&asker)
            .items
            .iter()
            .map(|o| o.content.as_text().unwrap_or("<keys>").to_string())
            .collect();
        assert_eq!(queued, vec!["Option B".to_string()]);
        let after = chains.handoffs().unwrap();
        assert_eq!(
            after.iter().find(|h| h.id == "q1").unwrap().delivery,
            HandoffDelivery::Sent
        );
        assert_eq!(
            after.iter().find(|h| h.id == "update").unwrap().delivery,
            HandoffDelivery::NotSent
        );

        // Non-Claude providers (e.g. cursor) also queue once and mark delivery=sent;
        // a non-running asker does neither so delivery stays not_sent for recovery.
        let cursor_asker = wire
            .sessions()
            .create(CreateRequest {
                provider: ProviderId::Cursor,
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
            .expect("create cursor")
            .id;
        chains
            .create_handoff(Handoff {
                id: "q-cursor".into(),
                chain_slug: "ask".into(),
                source: HandoffOwner::Session(cursor_asker.clone()),
                target: HandoffOwner::Human,
                beads_issue: None,
                summary: "❓ Continue with cursor?".into(),
                created_at: 0,
                updated_at: 0,
                state: HandoffState::Pending,
                closure_reason: None,
                predecessor_id: None,
                successor_id: None,
                evidence_ref: None,
                delivery: HandoffDelivery::NotSent,
            })
            .unwrap();
        wire.step(
            ClientMessage::CloseHandoff {
                handoff_id: "q-cursor".into(),
                reason: "Yes, ship it".into(),
                request_id: None,
            },
            &mut fanout,
        );
        let cursor_queued: Vec<String> = wire
            .queue()
            .snapshot(&cursor_asker)
            .items
            .iter()
            .map(|o| o.content.as_text().unwrap_or("<keys>").to_string())
            .collect();
        assert_eq!(cursor_queued, vec!["Yes, ship it".to_string()]);
        assert_eq!(
            chains
                .handoffs()
                .unwrap()
                .iter()
                .find(|h| h.id == "q-cursor")
                .unwrap()
                .delivery,
            HandoffDelivery::Sent
        );

        let exited_asker = wire.session();
        chains
            .create_handoff(Handoff {
                id: "q-exited".into(),
                chain_slug: "ask".into(),
                source: HandoffOwner::Session(exited_asker.clone()),
                target: HandoffOwner::Human,
                beads_issue: None,
                summary: "❓ Still awake?".into(),
                created_at: 0,
                updated_at: 0,
                state: HandoffState::Pending,
                closure_reason: None,
                predecessor_id: None,
                successor_id: None,
                evidence_ref: None,
                delivery: HandoffDelivery::NotSent,
            })
            .unwrap();
        wire.sessions().kill(&exited_asker).unwrap();
        let deadline = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while wire.sessions().is_running(&exited_asker) {
            assert!(tokio::time::Instant::now() < deadline, "never exited");
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        wire.step(
            ClientMessage::CloseHandoff {
                handoff_id: "q-exited".into(),
                reason: "Answer while asleep".into(),
                request_id: None,
            },
            &mut fanout,
        );
        assert!(wire.queue().snapshot(&exited_asker).items.is_empty());
        assert_eq!(
            chains
                .handoffs()
                .unwrap()
                .iter()
                .find(|h| h.id == "q-exited")
                .unwrap()
                .delivery,
            HandoffDelivery::NotSent
        );
    }

    /// Every lifecycle frame leaves its analytics fact; a failed create names its provider.
    #[tokio::test]
    async fn lifecycle_frames_record_usage_events() {
        let mut wire = Wire::new();
        let mut fanout = fanout();
        let analytics = Arc::clone(
            wire.handles
                .analytics
                .as_ref()
                .expect("the test tree mounts a store"),
        );
        let create = |cwd: &str, dispatch_id: Option<String>| ClientMessage::Create {
            provider: "claude".into(),
            cwd: cwd.into(),
            cols: None,
            rows: None,
            initial_input: None,
            skip_permissions: None,
            model: Some("opus".into()),
            preset: None,
            isolate_worktree: None,
            worktree_name: None,
            workspace_checkout: None,
            reclaim_slot: None,
            dispatch_id,
            from_session_id: None,
            role: None,
            epic: None,
            ticket: None,
            successor_of: None,
        };
        let sent = wire.step(create("/tmp", Some("d-1".into())), &mut fanout);
        let id = sent
            .iter()
            .find_map(|f| match f {
                ServerMessage::Created { session } => Some(session.id.clone()),
                _ => None,
            })
            .unwrap_or_else(|| panic!("no created in {sent:?}"));
        wire.step(create("/definitely/not/a/dir", None), &mut fanout);
        let sleep = |wire: &mut Wire, fanout: &mut Fanout| {
            wire.step(
                ClientMessage::SleepSession {
                    session_id: id.clone(),
                },
                fanout,
            );
        };
        async fn settle(wire: &Wire, id: &str) {
            let deadline = std::time::Instant::now() + Duration::from_secs(5);
            while wire.sessions().is_running(id) {
                assert!(std::time::Instant::now() < deadline, "never exited");
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
        }
        sleep(&mut wire, &mut fanout);
        settle(&wire, &id).await;
        wire.step(
            ClientMessage::RestartFresh {
                session_id: id.clone(),
                cols: 80,
                rows: 24,
            },
            &mut fanout,
        );
        sleep(&mut wire, &mut fanout);
        settle(&wire, &id).await;
        wire.step(
            ClientMessage::Reactivate {
                session_id: id.clone(),
                cols: 80,
                rows: 24,
            },
            &mut fanout,
        );
        wire.step(
            ClientMessage::DeleteSession {
                session_id: id.clone(),
            },
            &mut fanout,
        );

        let events = analytics.take_queued();
        let names: Vec<&str> = events.iter().map(|e| e.name.as_str()).collect();
        let created = events
            .iter()
            .find(|e| e.name == "session.created")
            .expect("{names:?}");
        assert_eq!(created.source.as_deref(), Some("dispatch"));
        assert_eq!(created.provider.as_deref(), Some("claude"));
        assert_eq!(created.model.as_deref(), Some("opus"));
        assert_eq!(created.session_id.as_deref(), Some(id.as_str()));
        let failed = events
            .iter()
            .find(|e| e.name == "session.create_failed")
            .unwrap_or_else(|| panic!("{names:?}"));
        assert_eq!(failed.source.as_deref(), Some("ui"));
        assert_eq!(failed.provider.as_deref(), Some("claude"));
        for name in [
            "session.slept",
            "session.restarted_fresh",
            "session.deleted",
        ] {
            assert!(names.contains(&name), "{name} missing from {names:?}");
        }
        assert!(
            names.contains(&"session.resumed") || names.contains(&"session.resume_failed"),
            "{names:?}"
        );
        assert!(events
            .iter()
            .all(|e| e.kind == "lifecycle" && e.name.starts_with("session.")));
    }

    #[tokio::test]
    async fn queueing_to_a_session_that_does_not_exist_answers_with_an_error() {
        let mut wire = Wire::new();
        let mut fanout = fanout();
        let frames = wire.step(
            ClientMessage::QueueMessage {
                session_id: "no-such-session".into(),
                text: "hello".into(),
            },
            &mut fanout,
        );
        assert_eq!(codes(&frames), ["queue-item-not-found"]);
        assert!(
            snapshots(&frames).is_empty(),
            "nothing was queued, so there is no snapshot to send"
        );
    }

    /// The pause frame, and the row it must leave behind.
    ///
    /// A `kill` and a `sleepSession` both end the pty; the only thing that tells the
    /// two apart afterwards is `dormant` on the daemon's own row, which is why the
    /// desktop writing that flag onto its private mirror instead was a pause this core
    /// could not see (juancode-nizo).
    #[tokio::test]
    async fn sleeping_a_session_broadcasts_a_dormant_row() {
        let mut rig = Wire::new();
        let mut fanout = fanout();
        let id = rig.session();
        fanout.attached.insert(id.clone());

        let frames = rig.step(
            ClientMessage::SleepSession {
                session_id: id.clone(),
            },
            &mut fanout,
        );
        assert!(
            frames.iter().any(|f| matches!(
                f,
                ServerMessage::SessionMeta { session, .. } if session.id == id && session.dormant
            )),
            "no dormant row went out: {frames:?}"
        );
        assert!(
            !frames
                .iter()
                .any(|f| matches!(f, ServerMessage::Error { .. })),
            "{frames:?}"
        );
        assert!(rig.sessions().meta(&id).expect("the row stays").dormant);
    }

    /// The rename frame, and the row it has to leave behind.
    ///
    /// There is no reply to assert: the effect IS the `sessionMeta` every connection
    /// hears, which is the point — the acting client and every observer are told the
    /// same thing by the same frame, and there is no second, privately-shaped answer
    /// that could disagree with it.
    #[tokio::test]
    async fn setting_a_title_broadcasts_the_row_and_pins_the_name() {
        let mut rig = Wire::new();
        let mut fanout = fanout();
        let id = rig.session();
        fanout.attached.insert(id.clone());

        let frames = rig.step(
            ClientMessage::SetMeta {
                session_id: id.clone(),
                title: Some("the refactor".into()),
                archived: Some(true),
                parent_session_id: None,
            },
            &mut fanout,
        );
        assert!(
            frames.iter().any(|f| matches!(
                f,
                ServerMessage::SessionMeta { session, .. }
                    if session.id == id && session.title == "the refactor" && session.archived
            )),
            "no renamed row went out: {frames:?}"
        );
        assert!(
            !frames
                .iter()
                .any(|f| matches!(f, ServerMessage::Error { .. })),
            "{frames:?}"
        );
        let row = rig.sessions().meta(&id).expect("the row stays");
        assert_eq!(row.title, "the refactor");
        assert!(row.archived);
        // The pin is the load-bearing half: without it the CLI's next window title
        // takes the name back within seconds (juancode-0yao).
        assert!(row.title_is_manual);
    }

    /// A rename addressed to nothing is refused. Silence is the worst of the three
    /// answers: the desktop writes the new name into its own mirror before the frame
    /// goes out, so a rename that reached nobody looks exactly like one that landed —
    /// right up until the next backfill takes it away again.
    #[test]
    fn setting_meta_on_a_session_this_core_does_not_hold_answers_an_error() {
        let mut rig = Wire::new();
        let mut fanout = fanout();

        let frames = rig.step(
            ClientMessage::SetMeta {
                session_id: "no-such-session".into(),
                title: Some("named".into()),
                archived: None,
                parent_session_id: None,
            },
            &mut fanout,
        );
        let [ServerMessage::Error {
            session_id,
            message,
        }] = &frames[..]
        else {
            panic!("expected one error, got {frames:?}");
        };
        assert_eq!(session_id.as_deref(), Some("no-such-session"));
        assert_eq!(message, "Session not found");
    }

    /// The session that follows a delegate becomes its parent, so the sidebar nests
    /// the delegate under it and not under the dispatcher that handed it on
    /// (juancode-1fgy). A parent that would close a loop is refused and changes nothing.
    #[tokio::test]
    async fn set_meta_reparents_a_delegate_to_its_follower_and_refuses_a_loop() {
        let mut rig = Wire::new();
        let mut fanout = fanout();
        let dispatcher = rig.session();
        let follower = rig.session();
        let delegate = rig.session();
        assert!(rig.sessions().set_parent_session(&delegate, &dispatcher));
        let reparent = |id: &str, parent: &str| ClientMessage::SetMeta {
            session_id: id.into(),
            title: None,
            archived: None,
            parent_session_id: Some(parent.into()),
        };

        let frames = rig.step(reparent(&delegate, &follower), &mut fanout);
        assert!(
            !frames
                .iter()
                .any(|f| matches!(f, ServerMessage::Error { .. })),
            "{frames:?}"
        );
        let parent_of =
            |rig: &Wire, id: &str| rig.sessions().meta(id).and_then(|m| m.parent_session_id);
        assert_eq!(
            parent_of(&rig, &delegate).as_deref(),
            Some(follower.as_str())
        );

        // The follower under its own delegate would be a loop.
        let frames = rig.step(reparent(&follower, &delegate), &mut fanout);
        assert!(
            frames
                .iter()
                .any(|f| matches!(f, ServerMessage::Error { .. })),
            "{frames:?}"
        );
        assert_eq!(parent_of(&rig, &follower), None);
    }

    /// A frame for a session this core has no live pty for is refused, and refused
    /// without flagging anything: a `dormant` row is the set a global play revives, so
    /// a crash relabelled as asleep would be woken as if the user had paused it.
    #[test]
    fn sleeping_a_session_that_is_not_running_answers_an_error() {
        let mut rig = Wire::new();
        let mut fanout = fanout();

        let frames = rig.step(
            ClientMessage::SleepSession {
                session_id: "no-such-session".into(),
            },
            &mut fanout,
        );
        let [ServerMessage::Error {
            session_id,
            message,
        }] = &frames[..]
        else {
            panic!("expected one error, got {frames:?}");
        };
        assert_eq!(session_id.as_deref(), Some("no-such-session"));
        assert_eq!(message, "Session is not running");
    }

    /// The paused set in `frames`, or a panic naming what came instead.
    fn pause_state(frames: &[ServerMessage]) -> Vec<String> {
        frames
            .iter()
            .find_map(|f| match f {
                ServerMessage::PauseState { paused } => Some(paused.clone()),
                _ => None,
            })
            .unwrap_or_else(|| panic!("no pauseState in {frames:?}"))
    }

    /// `pauseAll` answers with the set and nothing else, and what the set leaves out is
    /// the load-bearing half: a row that ended on its own is not in it, so the play
    /// cannot resurrect it as if somebody had paused it.
    #[tokio::test]
    async fn pausing_answers_with_the_set_and_omits_the_row_that_already_ended() {
        let mut rig = Wire::new();
        let mut fanout = fanout();
        let live = rig.session();
        let dead = rig.session();
        rig.sessions().kill(&dead).expect("the second one ends");
        rig.wait_for_exit(&dead).await;

        let frames = rig.step(ClientMessage::PauseAll, &mut fanout);

        assert_eq!(pause_state(&frames), vec![live]);
        assert!(
            !pause_state(&frames).contains(&dead),
            "a crashed row woken by a global play is indistinguishable from a paused one"
        );
        // Ahead of everything else in the batch. The set is recorded before the first
        // pty dies, so a client is never told about a kill it has no record of a pause
        // for — and an `exit` consumed ahead of the state is exactly that.
        assert!(
            matches!(frames.first(), Some(ServerMessage::PauseState { .. })),
            "the set must lead the batch: {frames:?}"
        );
        assert!(
            !frames
                .iter()
                .any(|f| matches!(f, ServerMessage::Error { .. })),
            "{frames:?}"
        );
    }

    /// The identical rule from the other side: `targets` filters on liveness and not on
    /// the dormant flag, so a session the user slept themselves stays their sleep.
    #[tokio::test]
    async fn a_session_already_asleep_is_not_taken_over_by_the_pause() {
        let mut rig = Wire::new();
        let mut fanout = fanout();
        let live = rig.session();
        let asleep = rig.session();
        rig.step(
            ClientMessage::SleepSession {
                session_id: asleep.clone(),
            },
            &mut fanout,
        );
        rig.wait_for_exit(&asleep).await;
        assert!(rig.sessions().meta(&asleep).expect("the row stays").dormant);

        let frames = rig.step(ClientMessage::PauseAll, &mut fanout);

        assert_eq!(pause_state(&frames), vec![live]);
    }

    /// `resumeAll` clears the set BEFORE it revives anything, so the button stops
    /// reading "paused" the moment the play starts — and a revival that fails leaves a
    /// clickable sleeping row rather than a pause that never lifts.
    ///
    /// The fake CLI here writes no conversation id, so every revival in this test IS a
    /// failure, which is the leg worth asserting: the pause still lifts.
    #[tokio::test]
    async fn a_resume_lifts_the_pause_even_when_the_revival_cannot_happen() {
        let mut rig = Wire::new();
        let mut fanout = fanout();
        let id = rig.session();
        let paused = rig.step(ClientMessage::PauseAll, &mut fanout);
        assert_eq!(pause_state(&paused), vec![id.clone()]);
        rig.wait_for_exit(&id).await;

        let played = rig.step(ClientMessage::ResumeAll, &mut fanout);

        assert!(
            pause_state(&played).is_empty(),
            "the pause has to lift before a single pty respawns: {played:?}"
        );
        assert!(rig.handles.global_pause.paused().is_empty());
    }

    /// Nothing live is not a pause, and an empty set is not a frame: a client whose
    /// button starts out reading "pause" learns nothing from being told so.
    #[tokio::test]
    async fn pausing_with_nothing_live_says_nothing() {
        let mut rig = Wire::new();
        let mut fanout = fanout();
        let only = rig.session();
        rig.sessions().kill(&only).expect("it ends");
        rig.wait_for_exit(&only).await;

        let frames = rig.step(ClientMessage::PauseAll, &mut fanout);

        assert!(
            !frames
                .iter()
                .any(|f| matches!(f, ServerMessage::PauseState { .. })),
            "{frames:?}"
        );
    }

    /// The whole reason `terminalReady` carries a `requestId`.
    ///
    /// A client can have several opens in flight — a tab strip opening three shells at
    /// once, a phone and a desktop on one daemon — and two `terminalReady` frames
    /// carrying only a fresh id each give it no way to say which pane either belongs
    /// to. Echoing the client's own id is what makes them tellable apart.
    #[tokio::test]
    async fn two_terminals_opened_at_once_are_told_apart_by_their_request_ids() {
        let mut rig = Wire::new();
        let mut fanout = fanout();

        let mut ready = Vec::new();
        for req in ["req-a", "req-b"] {
            ready.extend(rig.step(
                ClientMessage::OpenTerminal {
                    cwd: "/tmp".into(),
                    cols: 80,
                    rows: 24,
                    request_id: req.into(),
                },
                &mut fanout,
            ));
        }

        let pairs: Vec<(String, String)> = ready
            .iter()
            .filter_map(|f| match f {
                ServerMessage::TerminalReady {
                    terminal_id,
                    request_id,
                } => Some((request_id.clone(), terminal_id.clone())),
                _ => None,
            })
            .collect();
        assert_eq!(pairs.len(), 2, "one ready per open: {ready:?}");
        assert_eq!(pairs[0].0, "req-a");
        assert_eq!(pairs[1].0, "req-b");
        assert_ne!(pairs[0].1, pairs[1].1, "two opens, two ptys");
    }

    /// The handshake answer is one `sessions` frame plus a `programStatus` only for a
    /// session that has records: an empty one is what the client already assumes.
    #[tokio::test]
    async fn list_sessions_sends_no_empty_program_status_frames() {
        let mut rig = Wire::new();
        let mut fanout = fanout();
        let id = rig.session();
        let reply = rig.step(ClientMessage::ListSessions, &mut fanout);
        let listed: Vec<_> = reply
            .iter()
            .filter_map(|m| match m {
                ServerMessage::Sessions { sessions } => Some(sessions.len()),
                _ => None,
            })
            .collect();
        assert_eq!(listed.len(), 1, "one sessions frame: {reply:?}");
        assert!(listed[0] >= 1);
        assert!(
            !reply
                .iter()
                .any(|m| matches!(m, ServerMessage::ProgramStatus { .. })),
            "no records, no frame: {reply:?}"
        );
        let _ = rig.sessions().kill(&id);
    }

    #[tokio::test]
    async fn a_plain_shell_reports_progress_and_input_acknowledges_completion() {
        let mut rig = Wire::new();
        let mut fanout = fanout();
        let opened = rig.step(
            ClientMessage::OpenTerminal {
                cwd: "/tmp".into(),
                cols: 80,
                rows: 24,
                request_id: "status".into(),
            },
            &mut fanout,
        );
        let [ServerMessage::TerminalReady { terminal_id, .. }] = &opened[..] else {
            panic!("{opened:?}")
        };
        let id = terminal_id.clone();
        for (data, wanted) in [
            ("\x1b]7501;state=working:progress=40\x07\n", "working"),
            ("\x1b]7501;state=done\x07\n", "done"),
            ("next\n", ""),
        ] {
            rig.step(
                ClientMessage::Input {
                    session_id: id.clone(),
                    data: data.into(),
                    seq: None,
                },
                &mut fanout,
            );
            tokio::time::timeout(Duration::from_secs(10), async {
                loop {
                    let frame = rig
                        .awaited(Duration::from_secs(5))
                        .await
                        .expect("status reply");
                    if let ServerMessage::ProgramStatus {
                        session_id,
                        records,
                    } = frame
                    {
                        assert_eq!(session_id, id);
                        if records.first().map_or("", |r| r.state.as_str()) == wanted {
                            if wanted == "working" {
                                assert_eq!(records[0].progress, Some(40));
                            }
                            break;
                        }
                    }
                }
            })
            .await
            .expect("bounded status wait");
        }
        assert!(
            rig.sessions().meta(&id).is_none(),
            "a shell is not a duplicate session/inbox"
        );
        rig.ephemeral.kill(&id);
    }

    /// An ephemeral pty is addressed by the frames a session is addressed by, which is
    /// the whole point of handing the client an id for it: `resize` acks it, `input`
    /// reaches it, its bytes come back as `output` under that id, and `kill` ends it
    /// with an `exit` under the same one.
    #[tokio::test]
    async fn a_shell_pty_answers_the_same_frames_a_session_does() {
        let mut rig = Wire::new();
        let mut fanout = fanout();

        let opened = rig.step(
            ClientMessage::OpenTerminal {
                cwd: "/tmp".into(),
                cols: 80,
                rows: 24,
                request_id: "req".into(),
            },
            &mut fanout,
        );
        let [ServerMessage::TerminalReady { terminal_id, .. }] = &opened[..] else {
            panic!("expected one terminalReady, got {opened:?}");
        };
        let id = terminal_id.clone();

        // Unarbitrated: one tab owns this pane, so there is nobody to be denied by and
        // no owner to report.
        let acked = rig.step(
            ClientMessage::Resize {
                session_id: id.clone(),
                cols: 100,
                rows: 30,
                seq: Some(1),
                take: false,
            },
            &mut fanout,
        );
        let [ServerMessage::ResizeAck {
            session_id,
            seq,
            cols,
            rows,
            applied,
            denied,
            owner,
        }] = &acked[..]
        else {
            panic!("expected one resizeAck, got {acked:?}");
        };
        assert_eq!(
            (session_id.as_str(), *seq, *cols, *rows),
            (id.as_str(), 1, 100, 30)
        );
        assert!(*applied, "the pty is live, so the grid reached it");
        assert!(!*denied);
        assert_eq!(*owner, None);

        rig.step(
            ClientMessage::Input {
                session_id: id.clone(),
                data: "ping\n".into(),
                seq: None,
            },
            &mut fanout,
        );
        let echoed = rig
            .awaited(Duration::from_secs(5))
            .await
            .expect("the pty echoed what it was written");
        let ServerMessage::Output { session_id, data } = &echoed else {
            panic!("expected output, got {echoed:?}");
        };
        assert_eq!(session_id, &id, "bytes arrive under the pty's own id");
        assert!(data.contains("ping"), "{data:?}");

        rig.step(
            ClientMessage::Kill {
                session_id: id.clone(),
            },
            &mut fanout,
        );
        let exit = loop {
            let frame = rig
                .awaited(Duration::from_secs(5))
                .await
                .expect("a killed pty exits");
            if let ServerMessage::Exit { .. } = frame {
                break frame;
            }
        };
        let ServerMessage::Exit {
            session_id,
            exit_code,
        } = &exit
        else {
            unreachable!()
        };
        assert_eq!(session_id, &id);
        assert!(exit_code.is_some(), "an exit reports a code, not silence");
    }

    /// The path in an `openEditor` comes from a client, and the editor runs as whoever
    /// runs the daemon. `cwd` is the confinement, so a file outside it is refused
    /// rather than opened.
    #[tokio::test]
    async fn an_editor_will_not_open_a_file_outside_the_directory_it_was_given() {
        let mut rig = Wire::new();
        let mut fanout = fanout();

        let frames = rig.step(
            ClientMessage::OpenEditor {
                cwd: "/tmp".into(),
                file: "../etc/passwd".into(),
                line: None,
                cols: 80,
                rows: 24,
            },
            &mut fanout,
        );
        let [ServerMessage::Error {
            session_id,
            message,
        }] = &frames[..]
        else {
            panic!("expected one error, got {frames:?}");
        };
        assert_eq!(session_id.as_deref(), None, "no pane, so no id to blame");
        assert!(
            message.contains("outside the working directory"),
            "{message}"
        );
    }

    /// A git repo with one commit, for the tracked-PR test below: tracking makes a
    /// worktree off it, and a path that is not a repo would measure the fallback rather
    /// than the thing.
    /// Tagged per test: the tests below run concurrently, and a single process-scoped
    /// path would have each one wiping the repo the other was tracking.
    fn tracked_pr_repo(tag: &str) -> std::path::PathBuf {
        let dir =
            std::env::temp_dir().join(format!("juancoded-wire-pr-{tag}-{}", std::process::id()));
        std::fs::remove_dir_all(&dir).ok();
        let root = dir.join("repo");
        std::fs::create_dir_all(&root).unwrap();
        for args in [
            vec!["init", "--quiet", "--initial-branch=main"],
            vec!["add", "-A"],
        ] {
            std::process::Command::new("git")
                .args(&args)
                .current_dir(&root)
                .output()
                .expect("git");
        }
        std::fs::write(root.join("f.txt"), "base\n").unwrap();
        std::process::Command::new("git")
            .args(["add", "f.txt"])
            .current_dir(&root)
            .output()
            .expect("git");
        std::process::Command::new("git")
            .args([
                "-c",
                "user.name=t",
                "-c",
                "user.email=t@localhost",
                "commit",
                "--quiet",
                "-m",
                "base",
            ])
            .current_dir(&root)
            .output()
            .expect("git");
        root
    }

    /// The wire half of scenario 14, and every clause of it.
    ///
    /// Subscribing answers with the whole watch list, empty included. Tracking spawns
    /// the driving session and pushes a replacement list. A poll pass that learned
    /// nothing pushes NOTHING — the clause that matters most, because a daemon that
    /// re-announces an unchanged list turns every poll into desktop churn and races
    /// whatever the client asks for next. Untracking pushes the list back.
    #[tokio::test]
    async fn the_tracked_pr_list_goes_out_whole_and_only_when_it_moved() {
        std::env::set_var("JUANCODE_GH_BIN", "/usr/bin/false");
        let mut wire = Wire::new();
        let mut fanout = fanout();
        let root = tracked_pr_repo("spawn");
        let cwd = root.to_string_lossy().to_string();

        let subscribed = wire.step(ClientMessage::SubscribeTrackedPrs, &mut fanout);
        let [ServerMessage::TrackedPrs { tracked }] = &subscribed[..] else {
            panic!("expected one empty list, got {subscribed:?}");
        };
        assert!(
            tracked.is_empty(),
            "an empty watch list is still a snapshot: silence would leave a client guessing"
        );

        // A second subscribe is not a second snapshot.
        assert!(wire
            .step(ClientMessage::SubscribeTrackedPrs, &mut fanout)
            .is_empty());

        let sent = wire.step(
            ClientMessage::TrackPr {
                cwd: cwd.clone(),
                pr: crate::wire::TrackPrInput {
                    number: 4242,
                    title: "conformance fixture PR".into(),
                    url: "https://example.invalid/pr/4242".into(),
                    branch: "main".into(),
                },
                from_session_id: None,
            },
            &mut fanout,
        );
        assert!(
            !sent
                .iter()
                .any(|f| matches!(f, ServerMessage::Error { .. })),
            "{sent:?}"
        );
        let frames = wire.tracked_frames(&mut fanout).await;
        let [ServerMessage::TrackedPrs { tracked }] = &frames[..] else {
            panic!("expected one replacement list, got {frames:?}");
        };
        let [entry] = &tracked[..] else {
            panic!("the whole set, which is one PR: {tracked:?}");
        };
        assert_eq!(entry.number, 4242);
        assert_eq!(
            entry.cwd, cwd,
            "keyed by the repo, not by the agent's worktree"
        );
        assert_eq!(entry.state, "watching");
        assert!(entry.notifications.is_empty());
        let session = entry.session_id.clone().expect("a driving session");
        assert!(
            wire.sessions().meta(&session).is_some(),
            "the list names a session this core really has"
        );
        let tracked_id = entry.id.clone();

        // The poll pass. `gh` is pointed at /usr/bin/false, so it finds nothing — and a
        // list that did not change is not re-announced.
        wire.tracked_prs().poll_once().await;
        assert!(
            wire.queued_tracked_frames(&mut fanout).is_empty(),
            "an unchanged list must not be pushed again"
        );

        let sent = wire.step(ClientMessage::UntrackPr { tracked_id }, &mut fanout);
        assert!(
            !sent
                .iter()
                .any(|f| matches!(f, ServerMessage::Error { .. })),
            "{sent:?}"
        );
        let frames = wire.tracked_frames(&mut fanout).await;
        let [ServerMessage::TrackedPrs { tracked }] = &frames[..] else {
            panic!("expected the list back, got {frames:?}");
        };
        assert!(tracked.is_empty(), "{tracked:?}");

        std::fs::remove_dir_all(root.parent().unwrap()).ok();
    }

    /// The wire half of the adopt: `trackPrInSession` puts the watch into a session this
    /// core already holds, spawns nothing, and answers on the same list every other
    /// track answers on — so a subscriber that knows nothing about this frame still sees
    /// the PR appear.
    #[tokio::test]
    async fn tracking_in_an_existing_session_adopts_it_rather_than_spawning() {
        std::env::set_var("JUANCODE_GH_BIN", "/usr/bin/false");
        let mut wire = Wire::new();
        let mut fanout = fanout();
        let root = tracked_pr_repo("adopt");
        let cwd = root.to_string_lossy().to_string();
        let mine = wire.session();
        let before = wire.sessions().ids().len();

        // Folded in with the registry's own events for the session just created, so the
        // snapshot is looked for rather than asserted to be the only frame.
        let subscribed = wire.step(ClientMessage::SubscribeTrackedPrs, &mut fanout);
        assert!(
            subscribed
                .iter()
                .any(|f| matches!(f, ServerMessage::TrackedPrs { tracked } if tracked.is_empty())),
            "{subscribed:?}"
        );

        let sent = wire.step(
            ClientMessage::TrackPrInSession {
                cwd: cwd.clone(),
                pr: crate::wire::TrackPrInput {
                    number: 4242,
                    title: "conformance fixture PR".into(),
                    url: "https://example.invalid/pr/4242".into(),
                    branch: "main".into(),
                },
                session_id: mine.clone(),
            },
            &mut fanout,
        );
        assert!(
            !sent
                .iter()
                .any(|f| matches!(f, ServerMessage::Error { .. })),
            "{sent:?}"
        );
        let frames = wire.tracked_frames(&mut fanout).await;
        let [ServerMessage::TrackedPrs { tracked }] = &frames[..] else {
            panic!("expected one replacement list, got {frames:?}");
        };
        let [entry] = &tracked[..] else {
            panic!("the whole set, which is one PR: {tracked:?}");
        };
        assert_eq!(entry.session_id.as_deref(), Some(mine.as_str()));
        assert_eq!(
            wire.sessions().ids().len(),
            before,
            "the session the client named IS the tracker: nothing else was spawned"
        );

        std::fs::remove_dir_all(root.parent().unwrap()).ok();
    }

    /// A connection that never subscribed hears nothing about the watch list, however
    /// much it moves — the same rule output and the queue follow.
    #[tokio::test]
    async fn a_connection_that_did_not_subscribe_is_not_sent_the_list() {
        let mut wire = Wire::new();
        let mut fanout = fanout();
        wire.tracked_prs().untrack("nothing-tracked-under-this-id");
        assert!(wire.queued_tracked_frames(&mut fanout).is_empty());
        assert!(fanout.tracked_prs.is_none());
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn deleting_a_session_retains_its_result_before_removing_transcript_history() {
        use juancoded_persistence::TranscriptRow;
        let mut wire = Wire::new();
        let id = wire.session();
        let store = wire.handles.transcripts.as_ref().unwrap().store.clone();
        store
            .append_transcript(
                &id,
                &[TranscriptRow {
                    seq: 1,
                    json: serde_json::json!({
                        "session": id, "source": "claude-jsonl", "seq": 1,
                        "kind": "assistant", "text": "Final saved output"
                    })
                    .to_string(),
                }],
                0,
            )
            .unwrap();
        // An older persisted completion has no snapshot yet; delete must save it first.
        store
            .save_attention(
                &serde_json::json!([{
                    "id": "result", "sessionId": id, "kind": "completion", "createdAt": 1,
                    "updatedAt": 1, "acknowledged": false, "resolved": false
                }])
                .to_string(),
            )
            .unwrap();
        // Only orchestrators retain owner-facing results. Keep this deletion
        // fixture eligible under the unread policy while testing transcript retention.
        use juancoded_persistence::chain_store::ChainStore;
        let chains = Arc::new(juancoded_persistence::SqliteStore::in_memory().unwrap());
        chains.create_chain("work", 1).unwrap();
        chains.set_chain_epic("work", Some("p-1")).unwrap();
        let member = serde_json::from_value(serde_json::json!({
            "kind": "session", "ref": id, "addedAt": 1,
            "role": "orchestrator", "ticket": "p-1.2"
        }))
        .unwrap();
        chains.set_member("work", &member).unwrap();
        let attention = crate::attention::Attention::with_results(
            wire.sessions().clone(),
            store.clone(),
            Some(chains),
        )
        .unwrap();
        wire.handles.attention = Some(attention.clone());
        // The fixture supplies the persisted transcript, without reading a real CLI file.
        wire.handles.transcripts = None;
        let frames = wire.step(
            ClientMessage::DeleteSession {
                session_id: id.clone(),
            },
            &mut fanout(),
        );
        assert!(
            !frames
                .iter()
                .any(|f| matches!(f, ServerMessage::Error { .. })),
            "{frames:?}"
        );
        assert!(wire.sessions().meta(&id).is_none());
        assert!(store.transcript(&id, 0).unwrap().is_empty());
        let items: Vec<_> = attention
            .list()
            .unwrap()
            .into_iter()
            .filter(|i| i.result.is_some())
            .collect();
        assert_eq!(items.len(), 1);
        assert_eq!(items[0].id, "result");
        assert!(!items[0].acknowledged);
        let result = items[0].result.as_ref().unwrap();
        assert_eq!(result.output, "Final saved output");
        assert_eq!(result.ticket.as_deref(), Some("p-1.2"));
        assert_eq!(result.epic.as_deref(), Some("p-1"));
        assert_eq!(result.session.id, id);
        assert!(result.closed_at.is_some());
        let restored = crate::attention::Attention::new(wire.sessions().clone(), store).unwrap();
        assert_eq!(
            restored
                .list()
                .unwrap()
                .into_iter()
                .filter(|i| i.result.is_some())
                .collect::<Vec<_>>(),
            items
        );
        let reopen = || ClientMessage::ReopenResult {
            session_id: id.clone(),
            cols: 80,
            rows: 24,
        };
        let frames = wire.step(reopen(), &mut fanout());
        assert!(
            frames
                .iter()
                .any(|f| matches!(f, ServerMessage::Attached { .. })),
            "{frames:?}"
        );
        assert_eq!(
            wire.sessions().meta(&id).unwrap().cli_session_id,
            result.session.cli_session_id
        );
        assert!(wire
            .step(reopen(), &mut fanout())
            .iter()
            .any(|f| matches!(f, ServerMessage::Error { .. })));
    }

    #[tokio::test]
    async fn attention_subscribers_converge_and_unknown_acknowledgements_are_refused() {
        use juancoded_core::model::SessionActivity;
        use juancoded_persistence::SqliteStore;
        let child = crate::testing::FakeChild::new(false);
        let engine = crate::attention::Attention::new(
            child.api(),
            Arc::new(SqliteStore::in_memory().unwrap()),
        )
        .unwrap();
        let mut wire = Wire::new();
        wire.handles.attention = Some(engine.clone());
        let mut desktop = fanout();
        let mut phone = fanout();
        let mut old_client = fanout();
        assert!(
            matches!(wire.step(ClientMessage::SubscribeAttention, &mut desktop).as_slice(), [ServerMessage::Attention { items }] if items.is_empty())
        );
        wire.step(ClientMessage::SubscribeAttention, &mut phone);
        child.publish(SessionEvent::Activity {
            session_id: "fake".into(),
            state: SessionActivity::Busy,
            notify: false,
            changes: None,
            dispatch_id: None,
        });
        child.publish(SessionEvent::Activity {
            session_id: "fake".into(),
            state: SessionActivity::Idle,
            notify: true,
            changes: None,
            dispatch_id: None,
        });
        let mut frames = Vec::new();
        push_attention(Some(&engine), &mut old_client, &mut frames);
        assert!(
            frames.is_empty(),
            "old clients get no new unsolicited frames"
        );
        push_attention(Some(&engine), &mut desktop, &mut frames);
        let id = desktop.attention.as_ref().unwrap()[0].id.clone();
        assert_eq!(frames.len(), 1);
        push_attention(Some(&engine), &mut desktop, &mut frames);
        assert_eq!(frames.len(), 1, "unchanged snapshots do not spam");
        let request = ClientMessage::decode(&format!(
            r#"{{"type":"acknowledgeAttention","id":"{id}","requestId":"read-1"}}"#
        ))
        .unwrap();
        let result = wire.step(request, &mut phone);
        assert_eq!(result[0].to_value()["ok"], true);
        assert_eq!(result[0].to_value()["requestId"], "read-1");
        push_attention(Some(&engine), &mut desktop, &mut frames);
        push_attention(Some(&engine), &mut phone, &mut frames);
        assert_eq!(desktop.attention, phone.attention);
        assert!(desktop.attention.as_ref().unwrap()[0].acknowledged);
        let mut reconnect = fanout();
        wire.step(ClientMessage::SubscribeAttention, &mut reconnect);
        assert_eq!(reconnect.attention, desktop.attention);
        let result = wire.step(
            ClientMessage::AcknowledgeAttention {
                id: "unknown".into(),
                request_id: None,
            },
            &mut phone,
        );
        assert_eq!(result[0].to_value()["error"], "attention-not-found");
        assert!(child.written().is_empty());
        wire.handles.attention = None;
        let result = wire.step(ClientMessage::SubscribeAttention, &mut reconnect);
        assert_eq!(result[0].to_value()["error"], "attention-unavailable");
    }

    fn note_fields(title: &str) -> juancoded_core::note::NoteFields {
        juancoded_core::note::NoteFields {
            title: title.into(),
            body: "agent-visible body".into(),
            target_date: Some("2026-11-02".into()),
            project_cwd: Some("/a/checkout/that/does/not/exist".into()),
            beads_issue_id: Some("juancode-29s.2".into()),
            chain_id: None,
            state: juancoded_core::note::NoteState::Active,
        }
    }

    #[tokio::test]
    async fn notes_survive_replay_refuse_stale_writes_and_never_authorize_a_launch() {
        let mut wire = Wire::new();
        let mut fanout = fanout();
        let sessions_before = wire.sessions().ids().len();
        assert!(
            matches!(wire.step(ClientMessage::SubscribeNotes, &mut fanout).as_slice(), [ServerMessage::Notes { notes }] if notes.is_empty())
        );
        let created = wire.step(
            ClientMessage::CreateNote {
                fields: note_fields("Original"),
                request_id: Some("create-1".into()),
            },
            &mut fanout,
        );
        assert!(matches!(created[0], ServerMessage::NoteResult { .. }));
        assert!(
            matches!(created[1], ServerMessage::Note { .. }),
            "the durable result precedes its event"
        );
        let note = match &created[0] {
            ServerMessage::NoteResult {
                note: Some(note), ..
            } => note.clone(),
            other => panic!("create failed: {other:?}"),
        };
        assert_eq!(
            wire.sessions().ids().len(),
            sessions_before,
            "projectCwd is metadata, not launch authorization"
        );

        let current_fields = note_fields("User edit");
        let current = wire.step(
            ClientMessage::UpdateNote {
                id: note.id.clone(),
                revision: 1,
                fields: current_fields.clone(),
                request_id: None,
            },
            &mut fanout,
        );
        assert_eq!(current[0].to_value()["note"]["revision"], 2);
        let conflict = wire.step(
            ClientMessage::UpdateNote {
                id: note.id.clone(),
                revision: 1,
                fields: note_fields("Stale agent edit"),
                request_id: Some("stale".into()),
            },
            &mut fanout,
        );
        assert_eq!(conflict.len(), 1, "a refused write emits no change event");
        assert_eq!(conflict[0].to_value()["error"], "note-conflict");
        assert_eq!(conflict[0].to_value()["currentNote"]["title"], "User edit");
        let noop = wire.step(
            ClientMessage::UpdateNote {
                id: note.id.clone(),
                revision: 2,
                fields: current_fields,
                request_id: None,
            },
            &mut fanout,
        );
        assert_eq!(noop.len(), 1);
        assert_eq!(noop[0].to_value()["note"]["revision"], 2);

        let mut reconnect = self::fanout();
        let replay = wire.step(ClientMessage::SubscribeNotes, &mut reconnect);
        assert!(
            matches!(replay.as_slice(), [ServerMessage::Notes { notes }] if notes.len() == 1 && notes[0].title == "User edit")
        );
        let search = wire.step(
            ClientMessage::SearchNotes {
                search: juancoded_persistence::note_store::NoteSearch {
                    query: Some("USER".into()),
                    state: None,
                    ..Default::default()
                },
                request_id: None,
            },
            &mut reconnect,
        );
        assert_eq!(search[0].to_value()["total"], 1);
        wire.handles.notes = None;
        let unavailable = wire.step(
            ClientMessage::GetNote {
                id: note.id,
                request_id: None,
            },
            &mut reconnect,
        );
        assert_eq!(unavailable[0].to_value()["error"], "notes-unavailable");
    }

    /// A client that predates notes reads chain members strictly, so one note would cost
    /// it the whole chain. It never asked for them, so it is never sent one.
    #[tokio::test]
    async fn a_client_without_notes_never_sees_a_note_frame_or_a_note_member() {
        let mut wire = Wire::new();
        let (mut legacy, mut current) = (fanout(), fanout());
        let subscribe = |text: &str| ClientMessage::decode(text).unwrap();
        wire.step(subscribe(r#"{"type":"subscribeChains"}"#), &mut legacy);
        wire.step(
            subscribe(r#"{"type":"subscribeChains","noteMembers":true}"#),
            &mut current,
        );
        wire.step(
            ClientMessage::CreateChain {
                name: None,
                slug: "a".into(),
                request_id: None,
            },
            &mut current,
        );
        let created = wire.step(
            ClientMessage::CreateNote {
                fields: note_fields("One"),
                request_id: None,
            },
            &mut current,
        );
        let id = created[0].to_value()["note"]["id"]
            .as_str()
            .unwrap()
            .to_string();
        let tag = |slug: Option<&str>| ClientMessage::SetChainMember {
            kind: ChainMemberKind::Note,
            ref_id: id.clone(),
            slug: slug.map(str::to_string),
            title: None,
            url: None,
            done: None,
            ticket: None,
            request_id: None,
        };
        assert_eq!(
            chain_frames(&wire.step(tag(Some("a")), &mut current)),
            ["result:setMember:ok", "chain:a:active:1"]
        );
        wire.step(tag(None), &mut current);
        let seen = wire.step(tag(Some("a")), &mut legacy);
        assert_eq!(
            chain_frames(&seen),
            ["result:setMember:ok", "chain:a:active:0"]
        );
        assert!(!seen.iter().any(|f| f.to_value()["type"] == "note"));
        let mut reconnect = fanout();
        let book = wire.step(subscribe(r#"{"type":"subscribeChains"}"#), &mut reconnect);
        assert_eq!(
            book[0].to_value()["chains"][0]["members"],
            serde_json::json!([])
        );

        let invalid = wire.step(
            subscribe(r#"{"type":"createNote","requestId":"c","title":"t"}"#),
            &mut legacy,
        );
        assert_eq!(
            invalid[0].to_value(),
            serde_json::json!({"type":"noteResult","requestId":"c","op":"create","ok":false,
                   "error":"note-invalid","field":"body"})
        );
    }

    fn chain_frames(frames: &[ServerMessage]) -> Vec<String> {
        frames
            .iter()
            .filter_map(|f| match f {
                ServerMessage::Chains { chains } => Some(format!(
                    "chains[{}]",
                    chains
                        .iter()
                        .map(|c| c.slug.as_str())
                        .collect::<Vec<_>>()
                        .join(",")
                )),
                ServerMessage::Chain { chain } => Some(format!(
                    "chain:{}:{}:{}",
                    chain.slug,
                    chain.state.as_str(),
                    chain.members.len()
                )),
                ServerMessage::ChainRemoved { slug } => Some(format!("removed:{slug}")),
                ServerMessage::ChainResult { op, error, .. } => {
                    Some(format!("result:{op}:{}", error.as_deref().unwrap_or("ok")))
                }
                _ => None,
            })
            .collect()
    }

    #[tokio::test]
    async fn a_chain_mutation_answers_the_asker_and_then_tells_every_subscriber() {
        let mut wire = Wire::new();
        let mut fanout = fanout();
        // Before subscribing, a mutation is answered but its change is not forwarded.
        let early = wire.step(
            ClientMessage::CreateChain {
                name: None,
                slug: "early".into(),
                request_id: Some("r0".into()),
            },
            &mut fanout,
        );
        assert_eq!(chain_frames(&early), ["result:create:ok"]);

        let subscribed = wire.step(
            ClientMessage::SubscribeChains { note_members: true },
            &mut fanout,
        );
        assert_eq!(chain_frames(&subscribed), ["chains[early]"]);
        assert!(chain_frames(&wire.step(
            ClientMessage::SubscribeChains { note_members: true },
            &mut fanout
        ))
        .is_empty());

        let created = wire.step(
            ClientMessage::CreateChain {
                name: None,
                slug: "auth-rewrite".into(),
                request_id: Some("r1".into()),
            },
            &mut fanout,
        );
        assert_eq!(
            chain_frames(&created),
            ["result:create:ok", "chain:auth-rewrite:active:0"]
        );
        let [ServerMessage::ChainResult {
            request_id, slug, ..
        }, ..] = &created[..]
        else {
            panic!("{created:?}")
        };
        assert_eq!(request_id.as_deref(), Some("r1"));
        assert_eq!(slug.as_deref(), Some("auth-rewrite"));

        let refused = wire.step(
            ClientMessage::CreateChain {
                name: None,
                slug: "Auth".into(),
                request_id: None,
            },
            &mut fanout,
        );
        assert_eq!(chain_frames(&refused), ["result:create:chain-slug-invalid"]);

        let session = wire.session();
        let tag = |slug: &str| ClientMessage::SetChainMember {
            kind: ChainMemberKind::Session,
            ref_id: session.clone(),
            slug: Some(slug.into()),
            title: None,
            url: None,
            done: None,
            ticket: None,
            request_id: None,
        };
        assert_eq!(
            chain_frames(&wire.step(tag("auth-rewrite"), &mut fanout)),
            ["result:setMember:ok", "chain:auth-rewrite:active:1"]
        );
        assert_eq!(
            chain_frames(&wire.step(tag("early"), &mut fanout)),
            [
                "result:setMember:ok",
                "chain:early:active:1",
                "chain:auth-rewrite:active:0"
            ],
            "a move publishes the chain it joined and the chain it left"
        );

        assert_eq!(
            chain_frames(&wire.step(
                ClientMessage::CloseChain {
                    slug: "early".into(),
                    request_id: None
                },
                &mut fanout
            )),
            ["result:close:ok", "chain:early:inactive:1"]
        );
        assert_eq!(
            chain_frames(&wire.step(
                ClientMessage::DeleteChain {
                    slug: "early".into(),
                    request_id: None
                },
                &mut fanout
            )),
            ["result:delete:ok", "removed:early"]
        );
        assert_eq!(
            wire.handles
                .chains
                .as_ref()
                .unwrap()
                .chain_of(ChainMemberKind::Session, &session),
            None,
            "deleting the chain untagged the session"
        );
        let _ = wire.sessions().kill(&session);
    }

    fn chain_book(wire: &Wire) -> &Arc<Chains> {
        wire.handles
            .chains
            .as_ref()
            .expect("the test tree mounts a chains book")
    }

    /// A seeded create from a client that hangs up at `created`, the way a dispatcher
    /// does (juancode-zdrt). The returned frames are all that client ever reads; the
    /// outcome has to be on the session row, which is what `/api/sessions` serves.
    async fn seeded_create_then_hang_up(wire: &mut Wire) -> (String, Option<PromptDeliveryState>) {
        let mut fanout = fanout();
        fanout.seed_timing = SeedTiming {
            ready_max_ms: 1_500,
            ready_poll_ms: 50,
            land_ms: 1_000,
            land_deadline_ms: 3_000,
            submit_settle_ms: 50,
            submit_ms: 2_000,
            confirm_ms: 6_000,
            poll_ms: 50,
            ..SeedTiming::default()
        };
        let sent = wire.step(
            ClientMessage::Create {
                provider: "claude".into(),
                cwd: "/tmp".into(),
                cols: None,
                rows: None,
                initial_input: Some("a dispatched prompt".into()),
                skip_permissions: None,
                model: None,
                preset: None,
                isolate_worktree: None,
                worktree_name: None,
                workspace_checkout: None,
                reclaim_slot: None,
                dispatch_id: None,
                from_session_id: None,
                role: None,
                epic: None,
                ticket: None,
                successor_of: None,
            },
            &mut fanout,
        );
        let created = sent
            .iter()
            .find_map(|f| match f {
                ServerMessage::Created { session } => Some(session.clone()),
                _ => None,
            })
            .unwrap_or_else(|| panic!("no created in {sent:?}"));
        // The client is gone: its fanout, and the receiver behind `oob`, drop here.
        drop(fanout);
        (created.id, created.prompt_delivery.map(|d| d.state))
    }

    async fn settled_delivery(wire: &Wire, id: &str) -> juancoded_core::model::PromptDelivery {
        let until = std::time::Instant::now() + Duration::from_secs(30);
        loop {
            // The listing is what `/api/sessions` returns, so this is the row a
            // reader that never held the socket sees.
            let row = wire
                .sessions()
                .sessions()
                .into_iter()
                .find(|m| m.id == id)
                .and_then(|m| m.prompt_delivery);
            match row {
                Some(d) if d.state != PromptDeliveryState::Pending => return d,
                _ if std::time::Instant::now() > until => {
                    panic!("the delivery never left pending: {row:?}")
                }
                _ => tokio::time::sleep(Duration::from_millis(50)).await,
            }
        }
    }

    #[tokio::test]
    async fn a_seeded_create_whose_client_hangs_up_at_created_still_records_submitted() {
        let mut wire = Wire::new();
        let (id, at_created) = seeded_create_then_hang_up(&mut wire).await;
        assert_eq!(at_created, Some(PromptDeliveryState::Pending));

        let done = settled_delivery(&wire, &id).await;
        assert_eq!(done.state, PromptDeliveryState::Submitted, "{done:?}");
        let _ = wire.sessions().kill(&id);
    }

    #[tokio::test]
    async fn a_seeded_create_whose_client_hangs_up_and_whose_session_dies_is_not_left_pending() {
        let mut wire = Wire::new();
        let (id, at_created) = seeded_create_then_hang_up(&mut wire).await;
        assert_eq!(at_created, Some(PromptDeliveryState::Pending));
        wire.sessions().kill(&id).unwrap();

        let done = settled_delivery(&wire, &id).await;
        assert!(
            matches!(
                done.state,
                PromptDeliveryState::Refused | PromptDeliveryState::Failed
            ),
            "{done:?}"
        );
        assert!(done.reason.is_some(), "a failure says why: {done:?}");
    }

    #[tokio::test]
    async fn a_rollover_successor_keeps_its_predecessors_chain_role_and_dispatcher() {
        let mut wire = Wire::new();
        let mut fanout = fanout();
        let orchestrator = wire.session();
        chain_book(&wire).create("ads").unwrap();
        chain_book(&wire)
            .set_member(
                ChainMemberKind::Session,
                &orchestrator,
                Some("ads"),
                None,
                None,
            )
            .unwrap();
        let create = |from: Option<String>,
                      role: Option<&str>,
                      ticket: Option<&str>,
                      successor_of: Option<String>| {
            ClientMessage::Create {
                provider: "claude".into(),
                cwd: "/tmp".into(),
                cols: None,
                rows: None,
                initial_input: None,
                skip_permissions: None,
                model: None,
                preset: None,
                isolate_worktree: None,
                worktree_name: None,
                workspace_checkout: None,
                reclaim_slot: None,
                dispatch_id: None,
                from_session_id: from,
                role: role.map(str::to_string),
                epic: None,
                ticket: ticket.map(str::to_string),
                successor_of,
            }
        };
        let created_id = |frames: &[ServerMessage]| {
            frames
                .iter()
                .find_map(|f| match f {
                    ServerMessage::Created { session } => Some(session.id.clone()),
                    _ => None,
                })
                .unwrap_or_else(|| panic!("no created in {frames:?}"))
        };
        let worker = created_id(&wire.step(
            create(
                Some(orchestrator.clone()),
                Some("implementer"),
                Some("juancode-irrp"),
                None,
            ),
            &mut fanout,
        ));
        let successor =
            created_id(&wire.step(create(None, None, None, Some(worker.clone())), &mut fanout));

        assert_eq!(
            wire.sessions()
                .meta(&successor)
                .and_then(|m| m.parent_session_id),
            Some(orchestrator.clone())
        );
        let member = chain_book(&wire).list()[0]
            .members
            .iter()
            .find(|m| m.ref_id == successor)
            .cloned()
            .expect("the successor is in its predecessor's chain");
        assert_eq!(member.role.as_deref(), Some("implementer"));
        assert_eq!(member.ticket.as_deref(), Some("juancode-irrp"));
    }

    #[tokio::test]
    async fn a_session_dispatched_from_a_chained_oracle_joins_its_chain() {
        let mut wire = Wire::new();
        let mut fanout = fanout();
        let oracle = wire.session();
        chain_book(&wire).create("auth-rewrite").unwrap();
        chain_book(&wire)
            .set_member(
                ChainMemberKind::Session,
                &oracle,
                Some("auth-rewrite"),
                None,
                None,
            )
            .unwrap();
        wire.step(
            ClientMessage::SubscribeChains { note_members: true },
            &mut fanout,
        );

        let dispatch = |from: Option<String>, role: Option<&str>| ClientMessage::Create {
            provider: "claude".into(),
            cwd: "/tmp".into(),
            cols: None,
            rows: None,
            initial_input: None,
            skip_permissions: None,
            model: None,
            preset: None,
            isolate_worktree: None,
            worktree_name: None,
            workspace_checkout: None,
            reclaim_slot: None,
            dispatch_id: None,
            from_session_id: from,
            role: role.map(str::to_string),
            epic: None,
            ticket: None,
            successor_of: None,
        };
        let created_id = |frames: &[ServerMessage]| {
            frames
                .iter()
                .find_map(|f| match f {
                    ServerMessage::Created { session } => Some(session.id.clone()),
                    _ => None,
                })
                .unwrap_or_else(|| panic!("no created in {frames:?}"))
        };

        let sent = wire.step(
            dispatch(Some(oracle.clone()), Some("implementer")),
            &mut fanout,
        );
        let child = created_id(&sent);
        // The dispatcher is recorded on the child, on the wire and in the registry.
        assert!(sent
            .iter()
            .any(|f| matches!(f, ServerMessage::Created { session }
            if session.parent_session_id.as_deref() == Some(oracle.as_str()))));
        assert_eq!(
            wire.sessions()
                .meta(&child)
                .and_then(|m| m.parent_session_id),
            Some(oracle.clone())
        );
        assert_eq!(
            chain_book(&wire)
                .chain_of(ChainMemberKind::Session, &child)
                .as_deref(),
            Some("auth-rewrite")
        );
        // The dispatcher is recorded as parent, on the `created` row itself, so the
        // notification outbox can walk a slept child up to it (juancode-25kc).
        let parent_of = sent.iter().find_map(|f| match f {
            ServerMessage::Created { session } => session.parent_session_id.clone(),
            _ => None,
        });
        assert_eq!(parent_of.as_deref(), Some(oracle.as_str()));
        let role_of = |wire: &Wire, id: &str| {
            chain_book(wire).list()[0]
                .members
                .iter()
                .find(|m| m.ref_id == id)
                .and_then(|m| m.role.clone())
        };
        assert_eq!(role_of(&wire, &child).as_deref(), Some("implementer"));
        // A retag (a person moving or refreshing the member) keeps the dispatch's role.
        chain_book(&wire)
            .set_member(
                ChainMemberKind::Session,
                &child,
                Some("auth-rewrite"),
                None,
                None,
            )
            .unwrap();
        assert_eq!(role_of(&wire, &child).as_deref(), Some("implementer"));
        // A dispatching root session is promoted to the chain's orchestrator (a75063e6).
        assert_eq!(role_of(&wire, &oracle).as_deref(), Some("orchestrator"));
        let created_at = sent
            .iter()
            .position(|f| matches!(f, ServerMessage::Created { .. }))
            .unwrap();
        let chain_at = sent
            .iter()
            .position(|f| matches!(f, ServerMessage::Chain { chain } if chain.members.len() == 2))
            .unwrap_or_else(|| panic!("no chain frame listing the child in {sent:?}"));
        assert!(
            created_at < chain_at,
            "the chain names a session the client already has"
        );

        // No hint, no chain: an ordinary create is untouched.
        let plain = created_id(&wire.step(dispatch(None, None), &mut fanout));
        assert_eq!(
            chain_book(&wire).chain_of(ChainMemberKind::Session, &plain),
            None
        );

        // A dispatch from a session in no chain starts one holding both.
        let loner = wire.session();
        let sent = wire.step(dispatch(Some(loner.clone()), None), &mut fanout);
        let orphan = created_id(&sent);
        let started = chain_book(&wire)
            .chain_of(ChainMemberKind::Session, &orphan)
            .expect("the dispatch is chained");
        assert_eq!(
            chain_book(&wire)
                .chain_of(ChainMemberKind::Session, &loner)
                .as_deref(),
            Some(started.as_str())
        );
        assert!(
            sent.iter().any(
                |f| matches!(f, ServerMessage::Chain { chain } if chain.slug == started && chain.members.len() == 2)
            ),
            "the new chain is published whole: {sent:?}"
        );

        for id in [oracle, child, plain, loner, orphan] {
            let _ = wire.sessions().kill(&id);
        }
    }

    #[tokio::test]
    async fn dispatches_without_a_known_source_get_their_own_chain() {
        let mut wire = Wire::new();
        let mut fanout = fanout();
        wire.step(
            ClientMessage::SubscribeChains { note_members: true },
            &mut fanout,
        );
        let mut ids = Vec::new();
        for from in [None, Some("missing-source".to_string())] {
            let sent = wire.step(
                ClientMessage::Create {
                    provider: "claude".into(),
                    cwd: "/tmp".into(),
                    cols: None,
                    rows: None,
                    initial_input: None,
                    skip_permissions: None,
                    model: None,
                    preset: None,
                    isolate_worktree: None,
                    worktree_name: None,
                    workspace_checkout: None,
                    reclaim_slot: None,
                    dispatch_id: Some(uuid::Uuid::new_v4().to_string()),
                    from_session_id: from,
                    role: None,
                    epic: None,
                    ticket: None,
                    successor_of: None,
                },
                &mut fanout,
            );
            let (created_at, session) = sent
                .iter()
                .enumerate()
                .find_map(|(i, frame)| match frame {
                    ServerMessage::Created { session } => Some((i, session)),
                    _ => None,
                })
                .unwrap_or_else(|| panic!("no created in {sent:?}"));
            ids.push(session.id.clone());
            assert_eq!(
                session.parent_session_id, None,
                "an unknown source is not a parent"
            );
            let chains = chain_book(&wire);
            let slug = chains
                .chain_of(ChainMemberKind::Session, &session.id)
                .expect("every dispatch gets a chain");
            let chain_at = sent
                .iter()
                .position(|frame| {
                    matches!(frame, ServerMessage::Chain { chain }
                    if chain.slug == slug && chain.members.len() == 1
                    && chain.members[0].ref_id == session.id
                    && chain.name == session.title)
                })
                .expect("publish a named chain holding the dispatched session");
            assert!(created_at < chain_at);
            chains.chain_dispatch(&session.id, None, None, None, None);
            assert_eq!(
                chains.chain_of(ChainMemberKind::Session, &session.id),
                Some(slug)
            );
        }
        assert_eq!(
            chain_book(&wire).list().len(),
            2,
            "independent dispatches get separate chains"
        );
        for id in ids {
            let _ = wire.sessions().kill(&id);
        }
    }

    /// The join happens on the track's own task, after the list is published, so it
    /// is waited for by content like the list is.
    async fn chain_of_eventually(wire: &Wire, kind: ChainMemberKind, id: &str) -> Option<String> {
        let hang = std::time::Instant::now() + Duration::from_secs(10);
        loop {
            let slug = chain_book(wire).chain_of(kind, id);
            if slug.is_some() || std::time::Instant::now() >= hang {
                return slug;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    }

    #[tokio::test]
    async fn a_pr_tracked_in_a_chained_session_joins_that_sessions_chain() {
        std::env::set_var("JUANCODE_GH_BIN", "/usr/bin/false");
        let mut wire = Wire::new();
        let mut fanout = fanout();
        let root = tracked_pr_repo("chain-adopt");
        let cwd = root.to_string_lossy().to_string();
        let mine = wire.session();
        chain_book(&wire).create("auth-rewrite").unwrap();
        chain_book(&wire)
            .set_member(
                ChainMemberKind::Session,
                &mine,
                Some("auth-rewrite"),
                None,
                None,
            )
            .unwrap();
        wire.step(ClientMessage::SubscribeTrackedPrs, &mut fanout);

        wire.step(
            ClientMessage::TrackPrInSession {
                cwd: cwd.clone(),
                pr: crate::wire::TrackPrInput {
                    number: 4243,
                    title: "chained fixture PR".into(),
                    url: "https://example.invalid/pr/4243".into(),
                    branch: "main".into(),
                },
                session_id: mine.clone(),
            },
            &mut fanout,
        );
        let frames = wire.tracked_frames(&mut fanout).await;
        let [ServerMessage::TrackedPrs { tracked }] = &frames[..] else {
            panic!("expected one replacement list, got {frames:?}");
        };
        let key = tracked[0].id.clone();
        assert_eq!(
            chain_of_eventually(&wire, ChainMemberKind::TrackedPr, &key)
                .await
                .as_deref(),
            Some("auth-rewrite")
        );
        let member = chain_book(&wire).list()[0]
            .members
            .iter()
            .find(|m| m.kind == ChainMemberKind::TrackedPr)
            .cloned()
            .unwrap();
        assert_eq!(member.title.as_deref(), Some("chained fixture PR"));
        assert_eq!(
            member.url.as_deref(),
            Some("https://example.invalid/pr/4243")
        );

        let _ = wire.sessions().kill(&mine);
        std::fs::remove_dir_all(root.parent().unwrap()).ok();
    }

    #[tokio::test]
    async fn a_spawned_track_joins_the_chain_of_the_session_it_was_tracked_from() {
        std::env::set_var("JUANCODE_GH_BIN", "/usr/bin/false");
        let mut wire = Wire::new();
        let mut fanout = fanout();
        let root = tracked_pr_repo("chain-spawn");
        let cwd = root.to_string_lossy().to_string();
        let from = wire.session();
        chain_book(&wire).create("auth-rewrite").unwrap();
        chain_book(&wire)
            .set_member(
                ChainMemberKind::Session,
                &from,
                Some("auth-rewrite"),
                None,
                None,
            )
            .unwrap();
        wire.step(ClientMessage::SubscribeTrackedPrs, &mut fanout);

        wire.step(
            ClientMessage::TrackPr {
                cwd: cwd.clone(),
                pr: crate::wire::TrackPrInput {
                    number: 4244,
                    title: "spawned fixture PR".into(),
                    url: String::new(),
                    branch: "main".into(),
                },
                from_session_id: Some(from.clone()),
            },
            &mut fanout,
        );
        let frames = wire.tracked_frames(&mut fanout).await;
        let [ServerMessage::TrackedPrs { tracked }] = &frames[..] else {
            panic!("expected one replacement list, got {frames:?}");
        };
        let entry = &tracked[0];
        assert_ne!(
            entry.session_id.as_deref(),
            Some(from.as_str()),
            "it still spawned"
        );
        assert_eq!(
            chain_of_eventually(&wire, ChainMemberKind::TrackedPr, &entry.id)
                .await
                .as_deref(),
            Some("auth-rewrite")
        );
        let member = chain_book(&wire).list()[0]
            .members
            .iter()
            .find(|m| m.kind == ChainMemberKind::TrackedPr)
            .cloned()
            .unwrap();
        assert_eq!(member.url, None, "an empty snapshot is no snapshot");

        if let Some(tracker) = entry.session_id.clone() {
            let _ = wire.sessions().kill(&tracker);
        }
        let _ = wire.sessions().kill(&from);
        std::fs::remove_dir_all(root.parent().unwrap()).ok();
    }

    #[tokio::test]
    async fn the_last_ticket_reported_done_closes_its_chain_after_the_report_is_published() {
        let mut wire = Wire::new();
        let mut fanout = fanout();
        wire.step(
            ClientMessage::SubscribeChains { note_members: true },
            &mut fanout,
        );
        wire.step(
            ClientMessage::CreateChain {
                name: None,
                slug: "billing".into(),
                request_id: None,
            },
            &mut fanout,
        );
        let ticket = |done: Option<bool>| ClientMessage::SetChainMember {
            kind: ChainMemberKind::Linear,
            ref_id: "ENG-1".into(),
            slug: Some("billing".into()),
            title: None,
            url: None,
            done,
            ticket: None,
            request_id: None,
        };
        assert_eq!(
            chain_frames(&wire.step(ticket(None), &mut fanout)),
            ["result:setMember:ok", "chain:billing:active:1"]
        );
        assert_eq!(
            chain_frames(&wire.step(ticket(Some(true)), &mut fanout)),
            [
                "result:setMember:ok",
                "chain:billing:active:1",
                "chain:billing:inactive:1"
            ],
            "the report lands, then the close it caused"
        );
    }

    /// juancode-zzwl.1: deleting a worktree session releases its tree, which is git
    /// (p50 4 s, up to 35 s measured). It must not stall the socket it arrived on:
    /// another session's input and output keep flowing while it runs.
    #[tokio::test(flavor = "multi_thread")]
    async fn a_slow_delete_does_not_stall_another_sessions_input_and_output() {
        use tokio_tungstenite::tungstenite::Message as Ws;

        // Every checkout in this repo takes two seconds, including the
        // `git switch --detach` that parks a deleted session's slot.
        let root = std::env::temp_dir().join(format!("juancoded-zzwl1-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        let repo = root.join("repo");
        std::fs::create_dir_all(&repo).unwrap();
        let git = |args: &[&str]| {
            let ok = std::process::Command::new("git")
                .args(["-c", "user.name=t", "-c", "user.email=t@t"])
                .args(["-c", "commit.gpgsign=false"])
                .args(args)
                .current_dir(&repo)
                .status()
                .unwrap()
                .success();
            assert!(ok, "git {args:?}");
        };
        git(&["init", "-q", "-b", "main"]);
        git(&["commit", "-q", "--allow-empty", "-m", "init"]);
        let hook = repo.join(".git/hooks/post-checkout");
        std::fs::write(&hook, "#!/bin/sh\nsleep 2\n").unwrap();
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&hook, std::fs::Permissions::from_mode(0o755)).unwrap();

        let handles = crate::testing::handles();
        let sessions = handles.sessions.clone();
        let request = |cwd: String, isolate: bool| CreateRequest {
            provider: ProviderId::Claude,
            cwd,
            cols: 80,
            rows: 24,
            skip_permissions: false,
            model: None,
            preset: None,
            isolate_worktree: isolate,
            worktree_name: isolate.then(|| "zzwl1".to_string()),
            checkout_branch: None,
            workspace_checkout: None,
            dispatch_id: None,
            owner: 99,
        };
        let echo = sessions.create(request("/tmp".into(), false)).unwrap().id;
        let doomed = sessions
            .create(request(repo.to_string_lossy().into(), true))
            .unwrap();
        assert!(doomed.worktree_path.is_some(), "the session has no tree");

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let server = tokio::spawn(async move {
            axum::serve(listener, crate::serve::router(handles))
                .await
                .unwrap();
        });
        let (mut ws, _) = tokio_tungstenite::connect_async(format!("ws://{addr}/ws"))
            .await
            .unwrap();
        let send = |v: serde_json::Value| Ws::Text(v.to_string().into());
        ws.send(send(serde_json::json!({
            "type": "attach", "sessionId": echo, "cols": 80, "rows": 24,
        })))
        .await
        .unwrap();
        ws.send(send(serde_json::json!({
            "type": "deleteSession", "sessionId": doomed.id,
        })))
        .await
        .unwrap();
        let started = std::time::Instant::now();
        ws.send(send(serde_json::json!({
            "type": "input", "sessionId": echo, "data": "zzwl1-ping\n",
        })))
        .await
        .unwrap();

        let mut echoed_at = None;
        let deadline = started + Duration::from_secs(20);
        let deleted_at = loop {
            let left = deadline.saturating_duration_since(std::time::Instant::now());
            let frame = tokio::time::timeout(left, ws.next())
                .await
                .expect("the delete never finished")
                .unwrap()
                .unwrap();
            let Ws::Text(text) = frame else { continue };
            let v: serde_json::Value = serde_json::from_str(&text).unwrap();
            let kind = v["type"].as_str().unwrap_or_default();
            let sid = v["sessionId"].as_str().unwrap_or_default();
            if kind == "output" && sid == echo && v["data"].as_str().unwrap().contains("zzwl1-ping")
            {
                echoed_at.get_or_insert(started.elapsed());
            }
            match kind {
                "sessionDeleted" if sid == doomed.id => break started.elapsed(),
                "error" => panic!("delete failed: {v}"),
                _ => {}
            }
        };
        let echoed_at = echoed_at.expect("the other session's echo never arrived");
        assert!(
            deleted_at >= Duration::from_secs(2),
            "the hook did not slow the delete: {deleted_at:?}"
        );
        assert!(
            echoed_at < Duration::from_secs(1),
            "input/output stalled behind the delete: echo at {echoed_at:?}, delete done at {deleted_at:?}"
        );

        server.abort();
        for s in sessions.sessions() {
            let _ = sessions.kill(&s.id);
        }
        let _ = std::fs::remove_dir_all(&root);
    }

    /// juancode-kelq.3: a create is seconds of git in a big repo (7-13 s measured in a
    /// 36k-file checkout). It must not stall the socket it arrived on: another
    /// session's input and output keep flowing, and the create's own frames still come
    /// out `created` then `attached`.
    #[tokio::test(flavor = "multi_thread")]
    async fn a_slow_create_does_not_stall_another_sessions_input_and_output() {
        use tokio_tungstenite::tungstenite::Message as Ws;

        // A repo whose checkouts take two seconds: the hook runs on every
        // `git worktree add` and `git switch` a pooled create makes.
        let root = std::env::temp_dir().join(format!("juancoded-kelq3-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        let repo = root.join("repo");
        std::fs::create_dir_all(&repo).unwrap();
        let git = |args: &[&str]| {
            let ok = std::process::Command::new("git")
                .args([
                    "-c",
                    "user.name=t",
                    "-c",
                    "user.email=t@t",
                    "-c",
                    "commit.gpgsign=false",
                ])
                .args(args)
                .current_dir(&repo)
                .status()
                .unwrap()
                .success();
            assert!(ok, "git {args:?}");
        };
        git(&["init", "-q", "-b", "main"]);
        git(&["commit", "-q", "--allow-empty", "-m", "init"]);
        let hook = repo.join(".git/hooks/post-checkout");
        std::fs::write(&hook, "#!/bin/sh\nsleep 2\n").unwrap();
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&hook, std::fs::Permissions::from_mode(0o755)).unwrap();

        let handles = crate::testing::handles();
        let sessions = handles.sessions.clone();
        let echo = sessions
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
                owner: 99,
            })
            .unwrap()
            .id;

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let server = tokio::spawn(async move {
            axum::serve(listener, crate::serve::router(handles))
                .await
                .unwrap();
        });
        let (mut ws, _) = tokio_tungstenite::connect_async(format!("ws://{addr}/ws"))
            .await
            .unwrap();
        let send = |v: serde_json::Value| Ws::Text(v.to_string().into());
        ws.send(send(serde_json::json!({
            "type": "attach", "sessionId": echo, "cols": 80, "rows": 24,
        })))
        .await
        .unwrap();
        ws.send(send(serde_json::json!({
            "type": "create", "provider": "claude", "cwd": repo.to_string_lossy(),
            "isolateWorktree": true, "worktreeName": "kelq3",
        })))
        .await
        .unwrap();
        let started = std::time::Instant::now();
        ws.send(send(serde_json::json!({
            "type": "input", "sessionId": echo, "data": "kelq3-ping\n",
        })))
        .await
        .unwrap();

        let mut echoed_at = None;
        let mut order: Vec<String> = Vec::new();
        let deadline = started + Duration::from_secs(20);
        while order.iter().all(|t| t != "attached-new") {
            let left = deadline.saturating_duration_since(std::time::Instant::now());
            let frame = tokio::time::timeout(left, ws.next())
                .await
                .expect("the create never finished")
                .unwrap()
                .unwrap();
            let Ws::Text(text) = frame else { continue };
            let v: serde_json::Value = serde_json::from_str(&text).unwrap();
            let kind = v["type"].as_str().unwrap_or_default();
            let sid = v["sessionId"].as_str().unwrap_or_default();
            if kind == "output" && sid == echo && v["data"].as_str().unwrap().contains("kelq3-ping")
            {
                echoed_at.get_or_insert(started.elapsed());
            }
            match kind {
                "created" => order.push("created".into()),
                "attached" if sid != echo => order.push("attached-new".into()),
                "error" => panic!("create failed: {v}"),
                _ => {}
            }
        }
        let created_at = started.elapsed();
        let echoed_at = echoed_at.expect("the other session's echo never arrived");
        assert!(
            created_at >= Duration::from_secs(2),
            "the hook did not slow the create: {created_at:?}"
        );
        assert!(
            echoed_at < Duration::from_secs(1),
            "input/output stalled behind the create: echo at {echoed_at:?}, create done at {created_at:?}"
        );
        assert_eq!(order, ["created", "attached-new"]);

        server.abort();
        for s in sessions.sessions() {
            let _ = sessions.kill(&s.id);
        }
        let _ = std::fs::remove_dir_all(&root);
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn a_slow_attach_does_not_stall_another_sessions_ack_and_output_and_preserves_order() {
        use std::sync::{Condvar, Mutex};
        use tokio_tungstenite::tungstenite::Message as Ws;

        struct AttachGate {
            inner: Arc<dyn SessionsApi>,
            target: String,
            entered: (Mutex<bool>, Condvar),
            release: (Mutex<bool>, Condvar),
        }

        impl SessionsApi for AttachGate {
            fn subscribe(&self) -> tokio::sync::broadcast::Receiver<SessionEvent> {
                self.inner.subscribe()
            }
            fn ids(&self) -> Vec<String> {
                self.inner.ids()
            }
            fn sessions(&self) -> Vec<SessionMeta> {
                self.inner.sessions()
            }
            fn meta(&self, id: &str) -> Option<SessionMeta> {
                self.inner.meta(id)
            }
            fn is_running(&self, id: &str) -> bool {
                self.inner.is_running(id)
            }
            fn program_status(
                &self,
                id: &str,
            ) -> Vec<juancoded_vt::program_status::ProgramStatusRecord> {
                self.inner.program_status(id)
            }
            fn activity(&self, id: &str) -> Option<juancoded_core::model::SessionActivity> {
                self.inner.activity(id)
            }
            fn snapshot(&self, id: &str) -> Option<juancoded_vt::Snapshot> {
                self.inner.snapshot(id)
            }
            fn grid(&self, id: &str) -> Option<(u16, u16)> {
                self.inner.grid(id)
            }
            fn scrollback(&self, id: &str) -> Option<String> {
                self.inner.scrollback(id)
            }
            fn grid_owner(&self, id: &str) -> Option<ClientId> {
                self.inner.grid_owner(id)
            }
            fn retention(&self) -> usize {
                self.inner.retention()
            }
            fn create(&self, req: CreateRequest) -> Result<SessionMeta, StateError> {
                self.inner.create(req)
            }
            fn create_as(&self, id: String, req: CreateRequest) -> Result<SessionMeta, StateError> {
                self.inner.create_as(id, req)
            }
            fn adopt_external(
                &self,
                req: juancoded_state::registry::AdoptRequest,
            ) -> Result<Option<SessionMeta>, StateError> {
                self.inner.adopt_external(req)
            }
            fn attach(
                &self,
                id: &str,
                owner: ClientId,
                cols: u16,
                rows: u16,
            ) -> Result<juancoded_state::registry::Attached, StateError> {
                if id == self.target {
                    {
                        let (lock, cvar) = &self.entered;
                        *lock.lock().unwrap() = true;
                        cvar.notify_all();
                    }
                    let (lock, cvar) = &self.release;
                    let mut released = lock.lock().unwrap();
                    let deadline = std::time::Instant::now() + Duration::from_secs(10);
                    while !*released {
                        let left = deadline.saturating_duration_since(std::time::Instant::now());
                        if left.is_zero() {
                            break;
                        }
                        let (g, _) = cvar.wait_timeout(released, left).unwrap();
                        released = g;
                    }
                }
                self.inner.attach(id, owner, cols, rows)
            }
            fn reactivate(
                &self,
                id: &str,
                owner: ClientId,
                cols: u16,
                rows: u16,
            ) -> Result<Option<juancoded_state::registry::Attached>, StateError> {
                self.inner.reactivate(id, owner, cols, rows)
            }
            fn restart_fresh(
                &self,
                id: &str,
                owner: ClientId,
                cols: u16,
                rows: u16,
            ) -> Result<juancoded_state::registry::Attached, StateError> {
                self.inner.restart_fresh(id, owner, cols, rows)
            }
            fn set_skip_permissions(
                &self,
                id: &str,
                skip: bool,
                owner: ClientId,
                cols: u16,
                rows: u16,
            ) -> Result<juancoded_state::registry::Attached, StateError> {
                self.inner.set_skip_permissions(id, skip, owner, cols, rows)
            }
            fn set_meta(
                &self,
                id: &str,
                title: Option<&str>,
                archived: Option<bool>,
            ) -> Result<(), StateError> {
                self.inner.set_meta(id, title, archived)
            }
            fn input(&self, id: &str, data: &[u8]) -> Result<(), StateError> {
                self.inner.input(id, data)
            }
            fn human_input(&self, id: &str, data: &[u8]) -> Result<(), StateError> {
                self.inner.human_input(id, data)
            }
            fn queue(&self, id: &str) -> Vec<juancoded_state::QueuedMessage> {
                self.inner.queue(id)
            }
            fn queue_message(
                &self,
                id: &str,
                text: &str,
            ) -> Result<Option<juancoded_state::QueuedMessage>, StateError> {
                self.inner.queue_message(id, text)
            }
            fn dequeue_message(&self, id: &str, message_id: &str) -> Result<bool, StateError> {
                self.inner.dequeue_message(id, message_id)
            }
            fn resize(
                &self,
                id: &str,
                owner: ClientId,
                cols: u16,
                rows: u16,
            ) -> juancoded_state::ResizeOutcome {
                self.inner.resize(id, owner, cols, rows)
            }
            fn take_grid(
                &self,
                id: &str,
                owner: ClientId,
                cols: u16,
                rows: u16,
            ) -> juancoded_state::ResizeOutcome {
                self.inner.take_grid(id, owner, cols, rows)
            }
            fn release_grid(&self, id: &str, owner: ClientId) {
                self.inner.release_grid(id, owner)
            }
            fn release_client(&self, owner: ClientId) {
                self.inner.release_client(owner)
            }
            fn kill(&self, id: &str) -> Result<(), StateError> {
                self.inner.kill(id)
            }
            fn delete(&self, id: &str) -> Result<juancoded_state::Deleted, StateError> {
                self.inner.delete(id)
            }
            fn on_transcript(&self, id: &str, records: &[juancoded_transcripts::TranscriptRecord]) {
                self.inner.on_transcript(id, records)
            }
            fn fold_usage(&self, id: &str, records: &[juancoded_transcripts::TranscriptRecord]) {
                self.inner.fold_usage(id, records)
            }
            fn flush_all(&self) -> usize {
                self.inner.flush_all()
            }
            fn reap_probe(&self, id: &str) -> Option<juancoded_state::ReapProbe> {
                self.inner.reap_probe(id)
            }
            fn mark_dormant(&self, id: &str) -> bool {
                self.inner.mark_dormant(id)
            }
            fn publish_stuck(&self, id: &str, alert: juancoded_state::StuckAlert) {
                self.inner.publish_stuck(id, alert)
            }
        }

        let mut handles = crate::testing::handles();
        let real = handles.sessions.clone();
        let make = || {
            real.create(CreateRequest {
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
                owner: 99,
            })
            .unwrap()
            .id
        };
        let echo = make();
        let slow = make();
        let gate = Arc::new(AttachGate {
            inner: real.clone(),
            target: slow.clone(),
            entered: (Mutex::new(false), Condvar::new()),
            release: (Mutex::new(false), Condvar::new()),
        });
        handles.sessions = gate.clone();

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let server = tokio::spawn(async move {
            axum::serve(listener, crate::serve::router(handles))
                .await
                .unwrap();
        });
        let (mut ws, _) = tokio_tungstenite::connect_async(format!("ws://{addr}/ws"))
            .await
            .unwrap();
        let send = |v: serde_json::Value| Ws::Text(v.to_string().into());

        // Attach to `echo` first and wait until it completes.
        ws.send(send(serde_json::json!({
            "type": "attach", "sessionId": echo, "cols": 0, "rows": 0,
        })))
        .await
        .unwrap();
        loop {
            let frame = tokio::time::timeout(Duration::from_secs(5), ws.next())
                .await
                .expect("echo attach timed out")
                .unwrap()
                .unwrap();
            let Ws::Text(text) = frame else { continue };
            let v: serde_json::Value = serde_json::from_str(&text).unwrap();
            if v["type"] == "attached" && v["sessionId"] == echo {
                break;
            }
        }

        // Start a blocked attach on `slow` and wait until the blocking task has entered it.
        ws.send(send(serde_json::json!({
            "type": "attach", "sessionId": slow, "cols": 0, "rows": 0,
        })))
        .await
        .unwrap();
        let gate_entered = gate.clone();
        tokio::task::spawn_blocking(move || {
            let (lock, cvar) = &gate_entered.entered;
            let mut entered = lock.lock().unwrap();
            let deadline = std::time::Instant::now() + Duration::from_secs(5);
            while !*entered {
                let left = deadline.saturating_duration_since(std::time::Instant::now());
                assert!(!left.is_zero(), "attach never entered the blocking task");
                let (g, _) = cvar.wait_timeout(entered, left).unwrap();
                entered = g;
            }
        })
        .await
        .unwrap();

        // While `slow`'s attach is paused, emit output on `slow` (must be held behind its
        // `attached` frame) AND send input to `echo` (ack + output must arrive immediately).
        real.input(&slow, b"slow-held-output\n").unwrap();
        ws.send(send(serde_json::json!({
            "type": "input", "sessionId": echo, "data": "qb7q3-ping\n", "seq": 42,
        })))
        .await
        .unwrap();

        let mut got_ack = false;
        let mut got_echo = false;
        let deadline = std::time::Instant::now() + Duration::from_secs(5);
        while !got_ack || !got_echo {
            let left = deadline.saturating_duration_since(std::time::Instant::now());
            let frame = tokio::time::timeout(left, ws.next())
                .await
                .expect("inputAck/output stalled behind slow attach")
                .unwrap()
                .unwrap();
            let Ws::Text(text) = frame else { continue };
            let v: serde_json::Value = serde_json::from_str(&text).unwrap();
            let kind = v["type"].as_str().unwrap_or_default();
            let sid = v["sessionId"].as_str().unwrap_or_default();
            assert!(
                !(kind == "output" && sid == slow),
                "output for attaching session overtook its attached frame: {v}"
            );
            if kind == "inputAck" && sid == echo && v["seq"] == 42 {
                got_ack = true;
            }
            if kind == "output"
                && sid == echo
                && v["data"].as_str().unwrap_or("").contains("qb7q3-ping")
            {
                got_echo = true;
            }
        }

        // Release `slow`'s attach and confirm `attached` arrives before any output for `slow`.
        {
            let (lock, cvar) = &gate.release;
            *lock.lock().unwrap() = true;
            cvar.notify_all();
        }
        let mut saw_slow_attached = false;
        let mut saw_slow_output = false;
        let deadline = std::time::Instant::now() + Duration::from_secs(5);
        while !saw_slow_attached || !saw_slow_output {
            let left = deadline.saturating_duration_since(std::time::Instant::now());
            let frame = tokio::time::timeout(left, ws.next())
                .await
                .expect("slow attach never completed")
                .unwrap()
                .unwrap();
            let Ws::Text(text) = frame else { continue };
            let v: serde_json::Value = serde_json::from_str(&text).unwrap();
            let kind = v["type"].as_str().unwrap_or_default();
            let sid = v["sessionId"].as_str().unwrap_or_default();
            if sid == slow && kind == "attached" {
                assert!(
                    !saw_slow_output,
                    "attached for slow session must precede its output"
                );
                saw_slow_attached = true;
            }
            if sid == slow && kind == "output" {
                assert!(
                    saw_slow_attached,
                    "output for slow session arrived before attached: {v}"
                );
                if v["data"]
                    .as_str()
                    .unwrap_or("")
                    .contains("slow-held-output")
                {
                    saw_slow_output = true;
                }
            }
        }

        server.abort();
        for s in real.sessions() {
            let _ = real.kill(&s.id);
        }
    }
}
