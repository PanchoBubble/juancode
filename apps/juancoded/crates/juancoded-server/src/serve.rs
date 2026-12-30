//! Listeners: a TCP port for the sidecar and any remote client, and a Unix socket
//! for the local Swift app (no port, no firewall prompt, and the hop the spike
//! measures).

use std::path::PathBuf;
use std::sync::Arc;

use anyhow::{Context, Result};
use axum::extract::{ws::WebSocketUpgrade, State};
use axum::http::StatusCode;
use axum::response::{IntoResponse, Response};
use axum::routing::{any, get};
use axum::{Json, Router};
use tracing::{info, warn};

use juancoded_cordis::services::pty::{PtySpawnApi, PtySpawnService};
use juancoded_cordis::services::queue::{QueueApi, QueueService};
use juancoded_cordis::services::transcripts::TranscriptsService;
use juancoded_cordis::{Bus, ContributionRegistry, Loader};
use juancoded_persistence::review_store::ReviewStore;
use juancoded_state::{
    AnalyticsStoreService, ChainStoreService, NoteStoreService, ReaperConfig, ReaperProbes,
    ReviewStoreService, SessionReaper, SessionsApi, StallPolicy, StoreService, StuckWatch,
};

use crate::chains::Chains;
use crate::conn;
use crate::global_pause::GlobalPause;
use crate::heavy_watch::HeavyWatch;
use crate::identity::{self, DaemonIdentity};
use crate::notify_hook;
use crate::queue_delivery;
use crate::reads;
use crate::seed::SeedTiming;
use crate::tracked_prs::{self, TrackedPrs};
use crate::transcript_pump::{self, TranscriptPlane};

/// What a connection needs from the booted tree: the sessions it drives, the chrome the
/// tree contributes to the built-in surfaces, the steering queue it mutates, and the bus
/// those changes are published on.
///
/// All four come out of **one** loader, which is what [`Self::from_loader`] is for. A
/// handle set assembled field by field could serve one tree's sessions over another
/// tree's bus, and the symptom of that is a queue snapshot that simply never arrives:
/// no error, no log, just a dock that never updates.
#[derive(Clone)]
pub struct CoreHandles {
    /// Local usage analytics. `None` when the tree mounted no store for it; the
    /// `/api/analytics/*` routes then answer 503.
    pub analytics: Option<Arc<crate::analytics::Analytics>>,
    /// Shared inbox; unavailable if its persisted book cannot be loaded.
    pub attention: Option<Arc<crate::attention::Attention>>,
    pub sessions: Arc<dyn SessionsApi>,
    pub contributions: ContributionRegistry,
    /// `None` when the tree mounted no `queue` row. Queue frames then say so rather
    /// than pretending to have queued something.
    pub queue: Option<Arc<dyn QueueApi>>,
    /// What the last daemon died typing, for each client that connects.
    pub interrupted: Option<Arc<queue_delivery::Interrupted>>,
    /// `None` when the tree mounted no `transcripts` row, or no `store` for it to keep
    /// history in. A `subscribeTranscript` then answers with an empty replay rather
    /// than with records this core cannot produce.
    pub transcripts: Option<TranscriptPlane>,
    /// The idle-session reaper. `None` would be a core that never sleeps anything;
    /// this daemon always builds one, because the alternative is what this ticket was
    /// filed about — 19 live sessions, none of them ever dormant. Its two knobs are at
    /// the daemon's boot defaults until a client sends `setReaperPolicy`.
    pub reaper: Option<Arc<SessionReaper>>,
    /// The stuck-session detector. Advisory only: it broadcasts
    /// `SessionEvent::Stuck` and nothing in this process acts on it.
    pub stuck: Option<Arc<StuckWatch>>,
    /// The `pty` service, for the editor and shell panes a connection opens. `None`
    /// when the tree mounted none, and `openEditor` / `openTerminal` then answer with
    /// an error rather than a pane that never paints.
    ///
    /// Reached through the same key the registry uses, deliberately: an ephemeral pty
    /// is not a session, but it is still a child of this daemon, and going around the
    /// service would put it outside the index that ends every child on shutdown.
    pub pty: Option<Arc<dyn PtySpawnApi>>,
    /// The tracked-PR engine. `None` when the tree mounted no `store` for a watch list
    /// to survive in: a watch that is forgotten on restart is not a watch, so the frames
    /// refuse rather than accept a track this core cannot keep.
    pub tracked_prs: Option<Arc<TrackedPrs>>,
    /// The paused set and the pause that fills it. One per daemon, never per
    /// connection: the whole promise of the frames is that a pause taken from the phone
    /// is the set the desktop plays, so both read this object. Always present — a pause
    /// needs only the registry, and the store leg is what makes it survive a restart.
    pub global_pause: Arc<GlobalPause>,
    /// The `heavy` slot queue. One per daemon and never per connection: the registry
    /// is machine state shared with every other `heavy` on this Mac, so two readers
    /// would be two answers to when it changed. Always present — it needs nothing from
    /// the tree, only a directory.
    pub heavy: Arc<HeavyWatch>,
    /// A session's staged diff comments and its last review. `None` when the tree
    /// mounted no store for them, and the review routes then say so rather than
    /// answering with an empty list — an empty list is a promise nothing was staged.
    pub reviews: Option<Arc<dyn ReviewStore>>,
    /// The chains book. `None` when the tree mounted no store for it, and the chain
    /// frames then refuse with `chain-unavailable`: a chain that is forgotten on
    /// restart is not a chain anyone could build a view on.
    pub chains: Option<Arc<Chains>>,
    /// The standalone notes, not a chain's notes log. `None` without a store, and the
    /// note frames then refuse with `notes-unavailable`.
    pub notes: Option<Arc<crate::notes::Notes>>,
    pub bus: Bus,
    /// Captured once, here, and handed to every connection unchanged. A daemon that
    /// recomputed its identity per connection could not be caught being stale.
    pub identity: Arc<DaemonIdentity>,
}

impl CoreHandles {
    pub fn from_loader(loader: &Loader, sessions: Arc<dyn SessionsApi>) -> Self {
        let sessions_retention = sessions.retention();
        // Both halves of the transcript plane or neither. The hub with no store is a
        // reader whose records nobody keeps, and a store with no hub is a table nothing
        // fills; either one alone would advertise a history that does not survive.
        let transcripts = loader
            .services()
            .resolve::<TranscriptsService>()
            .ok()
            .zip(loader.services().resolve::<StoreService>().ok())
            .map(|(hub, store)| TranscriptPlane::new(hub, store));
        let attention = loader
            .services()
            .resolve::<StoreService>()
            .ok()
            .and_then(|store| {
                match crate::attention::Attention::with_results(
                    Arc::clone(&sessions),
                    store,
                    loader.services().resolve::<ChainStoreService>().ok(),
                ) {
                    Ok(engine) => Some(engine),
                    Err(e) => {
                        warn!("attention unavailable: {e:#}");
                        None
                    }
                }
            });
        let queue = loader.services().resolve::<QueueService>().ok();
        let interrupted = queue.clone().map(|queue| {
            Arc::new(queue_delivery::Interrupted::new(
                Arc::clone(&sessions),
                queue,
            ))
        });
        let reviews = loader.services().resolve::<ReviewStoreService>().ok();
        let chains = loader
            .services()
            .resolve::<ChainStoreService>()
            .ok()
            .map(|store| Chains::new(Arc::clone(&sessions), store));
        let notes = loader
            .services()
            .resolve::<NoteStoreService>()
            .ok()
            .zip(chains.clone())
            .map(|(store, chains)| crate::notes::Notes::new(store, chains));
        let pty = loader.services().resolve::<PtySpawnService>().ok();
        // The reaper reads the transcripts hub directly for its size probe: the hub
        // already holds every binding it has resolved, so one call per sweep replaces a
        // path resolution per session and nothing has to shell out to `stat`.
        // The same probe seam the reaper gets, on purpose: the stuck detector's stall
        // half must not invent a second definition of liveness (juancode-qb5).
        let probes = ReaperProbes::live(loader.services().resolve::<TranscriptsService>().ok());
        let reaper = Some(Arc::new(SessionReaper::new(
            Arc::clone(&sessions),
            queue.clone(),
            probes.clone(),
            ReaperConfig::from_env(),
        )));
        let stuck = {
            let bus_sessions = Arc::clone(&sessions);
            Some(Arc::new(StuckWatch::new(
                Arc::clone(&sessions),
                probes,
                StallPolicy::default(),
                Arc::new(move |id: &str, alert| bus_sessions.publish_stuck(id, alert)),
            )))
        };
        // One engine for the daemon, not one per connection: a PR is polled because
        // somebody is watching it, not because somebody has a socket open. Every
        // connection subscribes to this one and drives it through the same frames.
        let tracked_prs = loader
            .services()
            .resolve::<StoreService>()
            .ok()
            .map(|store| {
                TrackedPrs::new(
                    Arc::clone(&sessions),
                    store,
                    tracked_prs::POLL_INTERVAL,
                    loader.bus().clone(),
                )
            });
        // Same store, and `None` only costs the pause its persistence: the frames work
        // over the registry alone, so a tree with no store still answers a phone.
        let global_pause = GlobalPause::new(
            Arc::clone(&sessions),
            loader.services().resolve::<StoreService>().ok(),
        );
        let analytics = loader
            .services()
            .resolve::<AnalyticsStoreService>()
            .ok()
            .map(|store| {
                crate::analytics::Analytics::new(
                    store,
                    crate::analytics::AnalyticsConfig::from_env(),
                )
            });
        Self {
            analytics,
            attention,
            sessions,
            contributions: loader.contributions().clone(),
            queue,
            interrupted,
            transcripts,
            reaper,
            stuck,
            pty,
            tracked_prs,
            reviews,
            chains,
            notes,
            global_pause,
            // Its root and its config come from the environment, so a conformance run
            // (or a test) points `JUANCODE_HEAVY_ROOT` at a directory of its own rather
            // than reordering the developer's real queue and rewriting the live config
            // beside it.
            heavy: HeavyWatch::from_env(),
            bus: loader.bus().clone(),
            // The retention the registry actually applies, not a second read of the
            // environment: those differ for any tree built with a config of its own,
            // and a number on the wire that nobody enforces is worse than none.
            identity: Arc::new(DaemonIdentity::capture(sessions_retention)),
        }
    }
}

pub struct ServeConfig {
    /// TCP port for remote clients and the Node sidecar. Deliberately NOT 4280 by
    /// default while both cores exist: the Swift app owns that port and the oracle
    /// sidecar sits on 4281, so a spike must never be able to fight either of them
    /// for a socket. juancode-52e8.2 is where the active core takes over 4280.
    pub port: u16,
    /// Unix socket path for the local client.
    pub socket: PathBuf,
    /// Where to record this daemon's identity while it is listening, so a launcher
    /// can decide whether the running daemon matches the checkout without opening a
    /// socket. `None` writes nothing, which is what a test wants: the default path is
    /// a real one under `$HOME`, and a test that overwrote it would tell the
    /// developer's own live daemon it had stopped.
    pub run_file: Option<PathBuf>,
}

impl Default for ServeConfig {
    fn default() -> Self {
        let home = std::env::var("HOME").unwrap_or_else(|_| "/tmp".into());
        Self {
            port: std::env::var("JUANCODED_PORT")
                .ok()
                .and_then(|p| p.parse().ok())
                .unwrap_or(4290),
            socket: std::env::var("JUANCODED_SOCKET")
                .map(PathBuf::from)
                .unwrap_or_else(|_| PathBuf::from(format!("{home}/.juancode/juancoded.sock"))),
            run_file: juancoded_persistence::db_path()
                .parent()
                .map(|d| d.join(identity::RUN_FILE)),
        }
    }
}

/// Whether something is accepting connections on `path` right now. A refused
/// connect means the file is a leftover from a crashed run and is safe to unlink;
/// a successful one means a live daemon owns it.
async fn is_live(path: &std::path::Path) -> bool {
    if !path.exists() {
        return false;
    }
    tokio::net::UnixStream::connect(path).await.is_ok()
}

pub(crate) fn router(handles: CoreHandles) -> Router {
    Router::new()
        // Both spellings, on purpose: the Swift core serves `/api/health` and remote
        // clients probe it, so a core that only answered `/health` would look down to
        // everything that already exists.
        .route("/health", get(|| async { "ok" }))
        .route("/api/health", get(|| async { "ok" }))
        .route("/ws", get(ws_handler))
        // The per-session reads. Here rather than only on the Swift app's relay,
        // because the daemon is the one process that holds the bytes and the grid they
        // were parsed at; the relay proxies these paths through unchanged.
        .merge(reads::routes())
        .merge(crate::artifact_reviews::routes())
        // The git working tree, both session-addressed (which the relay forwards) and
        // path-addressed (which it does not — see `changes.rs`).
        .merge(crate::changes::routes())
        // The GitHub reads and the review surface. Same reason as the reads above: the
        // relay 501s them, so without these the phone console has no PR view at all.
        .merge(crate::github::routes())
        // And the one route that replaces this daemon's own code. Off unless the
        // build is a debug one AND the flag is set; the handler itself says so rather
        // than the route vanishing, so a client gets an answer instead of a 501 that
        // means something else.
        .merge(crate::reexec::routes())
        // Local usage analytics. Daemon listeners only: the Swift relay does not
        // forward these to remote clients.
        .merge(crate::analytics::routes())
        // Everything else under `/api`. A router miss here would be a bare 404, which
        // is the SAME answer this core gives for a session id it does not hold — and a
        // client cannot act on a status that means two things: the sidecar read one as
        // the other and told callers a live session did not exist (juancode-p8kx). A
        // 501 naming the path says which of the two it is, and it is what the Swift
        // relay already answers for a path the core behind it does not serve.
        .route("/api/{*rest}", any(unserved))
        .with_state(handles)
        .layer(axum::middleware::from_fn(refuse_foreign_origin))
}

/// The router as the TCP port serves it. Nothing proxies to that port, so any other
/// `Host` is a DNS rebind, whose page is same-origin and sends no `Origin` on a GET.
/// Not on the Unix socket: no page reaches it, and its `Host` is arbitrary.
fn tcp_router(app: Router) -> Router {
    app.layer(axum::middleware::from_fn(refuse_foreign_host))
}

async fn refuse_foreign_host(
    request: axum::extract::Request,
    next: axum::middleware::Next,
) -> Response {
    if host_is_loopback(request.headers()) {
        return next.run(request).await;
    }
    (
        StatusCode::FORBIDDEN,
        Json(serde_json::json!({ "error": "requests for another host name are refused" })),
    )
        .into_response()
}

fn host_is_loopback(headers: &axum::http::HeaderMap) -> bool {
    headers
        .get(axum::http::header::HOST)
        .and_then(|h| h.to_str().ok())
        .and_then(|h| h.parse::<axum::http::uri::Authority>().ok())
        .is_some_and(|a| {
            matches!(
                a.host().to_ascii_lowercase().as_str(),
                "127.0.0.1" | "localhost" | "[::1]"
            )
        })
}

/// Any web page can open a socket to loopback, so refuse one before its upgrade
/// (juancode-wq6i.1). Native clients send no `Origin`; `/health` on a tab is same-origin.
async fn refuse_foreign_origin(
    request: axum::extract::Request,
    next: axum::middleware::Next,
) -> Response {
    if origin_allowed(request.headers()) {
        return next.run(request).await;
    }
    (
        StatusCode::FORBIDDEN,
        Json(serde_json::json!({ "error": "requests from another web origin are refused" })),
    )
        .into_response()
}

/// No `Origin`, or exactly the loopback one this daemon was reached on.
fn origin_allowed(headers: &axum::http::HeaderMap) -> bool {
    use axum::http::header::{HOST, ORIGIN};
    let mut origins = headers.get_all(ORIGIN).iter();
    let Some(origin) = origins.next() else {
        return true;
    };
    let Some(host) = headers.get(HOST).and_then(|h| h.to_str().ok()) else {
        return false;
    };
    origins.next().is_none()
        && host_is_loopback(headers)
        && origin.as_bytes()
            == format!("http://{}", host.strip_suffix(":80").unwrap_or(host)).as_bytes()
}

/// The honest answer for an `/api` path this core has no route for.
///
/// Worded like `CoreProxyServer.unservedMessage` on the Swift side, because a client
/// reads one sentence shape whichever process answered it.
async fn unserved(uri: axum::http::Uri) -> Response {
    (
        StatusCode::NOT_IMPLEMENTED,
        Json(serde_json::json!({
            "error": format!(
                "{} is not served with the rust core: this daemon has no route for it.",
                uri.path()
            )
        })),
    )
        .into_response()
}

async fn ws_handler(ws: WebSocketUpgrade, State(handles): State<CoreHandles>) -> impl IntoResponse {
    ws.on_upgrade(move |socket| conn::handle(socket, handles))
}

/// Serve on both listeners until one of them fails.
pub async fn serve(handles: CoreHandles, config: ServeConfig) -> Result<()> {
    // Capture attention even with no clients connected. The guard aborts on shutdown.
    let _attention = handles.attention.as_ref().map(|engine| engine.spawn());
    // One pump for the daemon, not one per connection: a queued message is delivered
    // because a session can take it, not because somebody is watching the dock.
    let identity = Arc::clone(&handles.identity);
    let _pump = handles.queue.clone().map(|queue| {
        queue_delivery::spawn_pump(
            Arc::clone(&handles.sessions),
            queue,
            SeedTiming::default(),
            queue_delivery::PUMP_TICK,
        )
    });
    // The other pump, and the same reason for being one: a transcript is read because
    // a session wrote one, not because a client is looking at the pane.
    let _transcripts = handles.transcripts.clone().map(|plane| {
        transcript_pump::spawn_pump(
            Arc::clone(&handles.sessions),
            plane,
            transcript_pump::PUMP_TICK,
            handles.stuck.clone(),
        )
    });
    // And the fourth, which is the only one that changes nothing: the stall sweep
    // notices a session claiming to work with nothing behind it and says so. It never
    // kills, sleeps or types — the reaper is the thing that acts, and it refuses to
    // touch exactly these sessions.
    let _stuck = handles.stuck.as_ref().map(|watch| watch.spawn());
    // And the fifth, which starts only if something is already being watched: the poll
    // loop belongs to the watch list rather than to the daemon, so a restart with a
    // restored watch list resumes polling and one with an empty list spawns nothing
    // until a client tracks a PR.
    if let Some(tracked) = handles.tracked_prs.as_ref() {
        tracked.start_if_tracking();
    }
    // A deleted or pruned session leaves its chain here, rather than staying a member
    // nothing can draw, and a chain whose last unfinished member just finished closes
    // itself. One sweep per daemon, like everything above, and one follower of the
    // watch list, because a merged PR is the other thing that finishes a member.
    let _chains = handles
        .chains
        .as_ref()
        .map(|chains| chains.spawn_session_sweep());
    let _chain_prs = handles
        .chains
        .as_ref()
        .zip(handles.tracked_prs.as_ref())
        .map(|(chains, tracked)| chains.spawn_pr_watch(Arc::clone(tracked)));
    // And the third: a session goes dormant because it has been verifiably idle, not
    // because somebody is looking at the dock. Nothing here binds or spawns — the loop
    // is a no-op tick while the window is disabled and the cap is off.
    let _reaper = handles.reaper.as_ref().map(|reaper| reaper.spawn());
    // And the last, which is the only one that reads something no session owns: the
    // shared `heavy` registry. A no-op tick until a client subscribes.
    let _heavy = handles.heavy.spawn();
    // And the outbound one: the user's notification webhook, fired by the DAEMON so
    // background work reaches them with the desktop app closed (juancode-52e8.14.7).
    // One per daemon rather than one per connection — see `notify_hook`. Everything
    // else about notifications stays in the Node sidecar, which reads the same
    // `activity` broadcast over its own socket.
    let _notify = notify_hook::spawn(
        Arc::clone(&handles.sessions),
        juancoded_core::notify::config_path(),
    );
    // Batch writer and the exit / prompt-failure watch; both no-ops without a store.
    let _analytics = handles.analytics.as_ref().map(|a| {
        (
            a.spawn_writer(),
            a.spawn_session_watch(Arc::clone(&handles.sessions)),
        )
    });
    let upgrade_handles = handles.clone();
    let app = router(handles);

    if let Some(dir) = config.socket.parent() {
        std::fs::create_dir_all(dir).with_context(|| format!("mkdir {}", dir.display()))?;
    }
    // Refuse before touching anything if a daemon is already there. The socket path
    // is shared state: unlinking it while another instance holds it leaves that
    // instance running but unreachable, which is how a failed second start used to
    // break the first one.
    if is_live(&config.socket).await {
        anyhow::bail!(
            "another juancoded is already listening on {}",
            config.socket.display()
        );
    }
    // TCP first, so a port clash fails before the socket path is disturbed.
    let tcp = tokio::net::TcpListener::bind(("127.0.0.1", config.port))
        .await
        .with_context(|| format!("bind 127.0.0.1:{}", config.port))?;
    // Only now is the leftover socket provably stale.
    let _ = std::fs::remove_file(&config.socket);
    let uds = tokio::net::UnixListener::bind(&config.socket)
        .with_context(|| format!("bind {}", config.socket.display()))?;

    // The upgrade trigger, armed before the run file advertises it. Only the process
    // that won the bind may answer it: see `reexec::listen_for_upgrades`.
    let _caffeinate = crate::caffeinate::spawn(
        Arc::clone(&upgrade_handles.sessions),
        upgrade_handles.tracked_prs.clone(),
    );
    let _upgrades = crate::reexec::listen_for_upgrades(upgrade_handles);

    // Only now, with both listeners up, is this process the daemon. Written here and
    // not in `main` so a start that lost the race for the socket cannot overwrite the
    // run file belonging to the daemon that won it.
    if let Some(path) = config.run_file.as_deref() {
        if let Err(e) = identity::write_run_file(&identity, config.port, path) {
            // Not fatal: the run file is how a launcher AVOIDS ending a healthy
            // daemon. Refusing to serve without one would trade a missing warning for
            // a dead core.
            warn!("could not write the run file at {}: {e:#}", path.display());
        }
    }
    info!(
        socket = %config.socket.display(),
        port = config.port,
        pid = identity.pid,
        build_stamp_ms = identity.build_stamp_ms,
        sessions_per_project = identity.sessions_per_project,
        "juancoded listening"
    );

    let uds_app = app.clone();
    let uds_task = tokio::spawn(async move { axum::serve(uds, uds_app).await });
    let tcp_task = tokio::spawn(async move { axum::serve(tcp, tcp_router(app)).await });

    let outcome: Result<()> = tokio::select! {
        r = uds_task => r?.context("unix listener stopped"),
        r = tcp_task => r?.context("tcp listener stopped"),
    };
    // A daemon that stopped must stop claiming a pid. A crash leaves the file behind
    // instead, which is why every reader checks the pid is alive before trusting it.
    if let Some(path) = config.run_file.as_deref() {
        identity::remove_run_file(path);
    }
    outcome
}

#[cfg(test)]
mod tests {
    use super::*;

    use axum::body::Body;
    use axum::http::Request;
    use tower::ServiceExt;

    async fn status_of(path: &str) -> (StatusCode, String) {
        let response = router(crate::testing::handles())
            .oneshot(Request::builder().uri(path).body(Body::empty()).unwrap())
            .await
            .expect("routed");
        let status = response.status();
        let body = axum::body::to_bytes(response.into_body(), 64 * 1024)
            .await
            .expect("body");
        (status, String::from_utf8_lossy(&body).into_owned())
    }

    /// The distinction juancode-p8kx was filed for: a path this core has no route for
    /// is a 501 naming it, NOT the 404 that a session id this core does not hold gets.
    /// A client that cannot tell those apart reports a live session as missing.
    #[tokio::test]
    async fn an_api_path_with_no_route_is_a_501_and_a_real_route_still_answers() {
        let (status, body) = status_of("/api/sessions/nope/does-not-exist").await;
        assert_eq!(status, StatusCode::NOT_IMPLEMENTED, "{body}");
        assert!(body.contains("/api/sessions/nope/does-not-exist"), "{body}");

        // The wildcard must not shadow the routes merged before it.
        let (status, body) = status_of("/api/health").await;
        assert_eq!(status, StatusCode::OK, "{body}");
        // And a session id nobody holds is still a 404 on a route that does exist.
        let (status, body) = status_of("/api/sessions/nope/scrollback").await;
        assert_eq!(status, StatusCode::NOT_FOUND, "{body}");
    }

    /// The real handshake against a bound listener: a page's `Origin` must be refused
    /// before the upgrade, and a client that sends none must still get its socket.
    #[tokio::test]
    async fn a_foreign_web_origin_is_refused_before_the_upgrade() {
        use tokio_tungstenite::tungstenite::{client::IntoClientRequest, Error};

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let app = router(crate::testing::handles());
        let server = tokio::spawn(async move { axum::serve(listener, app).await });

        let handshake = |origin: Option<String>, host: Option<&'static str>| async move {
            let mut request = format!("ws://{addr}/ws").into_client_request().unwrap();
            if let Some(origin) = origin {
                request
                    .headers_mut()
                    .insert("origin", origin.parse().unwrap());
            }
            if let Some(host) = host {
                request.headers_mut().insert("host", host.parse().unwrap());
            }
            match tokio_tungstenite::connect_async(request).await {
                Ok((_, response)) => response.status().as_u16(),
                Err(Error::Http(response)) => response.status().as_u16(),
                Err(e) => panic!("{e}"),
            }
        };

        assert_eq!(handshake(None, None).await, 101);
        assert_eq!(handshake(Some(format!("http://{addr}")), None).await, 101);
        for origin in [
            "https://evil.example".to_string(),
            "null".to_string(),
            "http://127.0.0.1:1".to_string(),
            format!("https://{addr}"),
            format!("http://{addr}.evil.example"),
        ] {
            assert_eq!(handshake(Some(origin.clone()), None).await, 403, "{origin}");
        }
        // A rebound name matches its own Host, and is still not this machine's.
        let rebound = handshake(Some("http://evil.example".into()), Some("evil.example"));
        assert_eq!(rebound.await, 403);
        server.abort();
    }

    /// Notes are written over the socket alone, so its handshake is what guards them.
    #[tokio::test]
    async fn a_note_can_be_written_over_the_socket_but_not_by_a_foreign_page() {
        use futures_util::{SinkExt, StreamExt};
        use tokio_tungstenite::tungstenite::{client::IntoClientRequest, Message};

        let handles = crate::testing::handles();
        let notes = handles.notes.clone().expect("a store is mounted");
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("ws://{}/ws", listener.local_addr().unwrap());
        let server = tokio::spawn(async move { axum::serve(listener, router(handles)).await });

        let mut foreign = url.as_str().into_client_request().unwrap();
        foreign
            .headers_mut()
            .insert("origin", "https://evil.example".parse().unwrap());
        assert!(tokio_tungstenite::connect_async(foreign).await.is_err());
        assert!(notes.list().unwrap().is_empty());

        let (mut socket, _) = tokio_tungstenite::connect_async(url).await.unwrap();
        // A body at the 1 MiB limit has to fit the frame that carries it.
        let body = "b".repeat(juancoded_core::note::MAX_NOTE_BODY_BYTES);
        let frame = serde_json::json!({
            "type": "createNote", "requestId": "n", "title": "T", "body": body,
        });
        socket
            .send(Message::Text(frame.to_string().into()))
            .await
            .unwrap();
        let reply = loop {
            let text = socket.next().await.unwrap().unwrap().into_text().unwrap();
            let value: serde_json::Value = serde_json::from_str(&text).unwrap();
            if value["type"] == "noteResult" {
                break value;
            }
        };
        assert_eq!(
            (&reply["ok"], &reply["requestId"]),
            (&true.into(), &"n".into())
        );
        assert_eq!(notes.list().unwrap().len(), 1);
        server.abort();
    }

    /// A rebound page's GET carries no `Origin`, only its own `Host`. Over real
    /// listeners, because the TCP port and the Unix socket answer it differently.
    #[tokio::test]
    async fn a_foreign_host_is_refused_on_tcp_but_not_on_the_unix_socket() {
        use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

        async fn get(mut stream: impl AsyncRead + AsyncWrite + Unpin, headers: &str) -> String {
            let request = format!("GET /api/health HTTP/1.1\r\n{headers}Connection: close\r\n\r\n");
            stream.write_all(request.as_bytes()).await.unwrap();
            let mut reply = String::new();
            stream.read_to_string(&mut reply).await.unwrap();
            reply.split(' ').nth(1).unwrap().to_string()
        }

        let app = router(crate::testing::handles());
        let tcp = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = tcp.local_addr().unwrap();
        let path = std::env::temp_dir().join(format!("jcd-host-{}.sock", std::process::id()));
        let _ = std::fs::remove_file(&path);
        let uds = tokio::net::UnixListener::bind(&path).unwrap();
        let uds_app = app.clone();
        let uds_server = tokio::spawn(async move { axum::serve(uds, uds_app).await });
        let tcp_server = tokio::spawn(async move { axum::serve(tcp, tcp_router(app)).await });

        for (headers, expected) in [
            (format!("Host: {addr}\r\n"), "200"),
            ("Host: localhost:4290\r\n".into(), "200"),
            ("Host: LOCALHOST\r\n".into(), "200"),
            ("Host: [::1]:4290\r\n".into(), "200"),
            (format!("Host: {addr}\r\nOrigin: http://{addr}\r\n"), "200"),
            ("Host: evil.example:4290\r\n".into(), "403"),
            ("Host: 127.0.0.1.evil.example\r\n".into(), "403"),
            (
                "Host: evil.example\r\nOrigin: http://evil.example\r\n".into(),
                "403",
            ),
            (
                "Host: evil.example\r\nX-Forwarded-For: 127.0.0.1\r\n".into(),
                "403",
            ),
            (
                "Host: evil.example\r\nCf-Access-Jwt-Assertion: x\r\n".into(),
                "403",
            ),
            (String::new(), "403"),
        ] {
            let stream = tokio::net::TcpStream::connect(addr).await.unwrap();
            assert_eq!(get(stream, &headers).await, expected, "{headers}");
        }
        for headers in ["Host: juancoded\r\n", "Host: localhost\r\n"] {
            let stream = tokio::net::UnixStream::connect(&path).await.unwrap();
            assert_eq!(get(stream, headers).await, "200", "{headers}");
        }
        uds_server.abort();
        tcp_server.abort();
        let _ = std::fs::remove_file(&path);
    }

    #[tokio::test]
    async fn a_missing_or_stale_socket_is_not_live_but_a_bound_one_is() {
        let dir = std::env::temp_dir().join(format!("juancoded-test-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("probe.sock");

        assert!(!is_live(&path).await, "a missing path cannot be live");

        // A plain file standing in for a socket left behind by a crashed run.
        std::fs::write(&path, b"").unwrap();
        assert!(!is_live(&path).await, "a stale path must be reclaimable");
        std::fs::remove_file(&path).unwrap();

        let _listener = tokio::net::UnixListener::bind(&path).unwrap();
        assert!(is_live(&path).await, "a bound socket must read as live");
        std::fs::remove_file(&path).ok();
        std::fs::remove_dir_all(&dir).ok();
    }

    #[tokio::test]
    async fn a_second_serve_refuses_and_leaves_the_first_socket_intact() {
        let dir = std::env::temp_dir().join(format!("juancoded-test2-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let socket = dir.join("live.sock");

        let held = tokio::net::UnixListener::bind(&socket).unwrap();

        let err = serve(
            crate::testing::handles(),
            ServeConfig {
                port: 0,
                socket: socket.clone(),
                run_file: None,
            },
        )
        .await
        .expect_err("second serve must refuse");
        assert!(err.to_string().contains("already listening"), "{err}");
        // The live socket is still connectable — the refusal touched nothing.
        assert!(is_live(&socket).await);
        drop(held);
        std::fs::remove_dir_all(&dir).ok();
    }
}
