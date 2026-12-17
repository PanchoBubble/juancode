//! Local usage analytics: a bounded, drop-on-full queue in front of `usage_events`.
//!
//! `record` never awaits and never touches SQLite, so a frame handler or a lifecycle op
//! can call it on any thread. One writer per daemon drains the queue in batches off the
//! runtime (`spawn_blocking`), and `flush` is the same drain, called synchronously on
//! the way out so a quit or an upgrade keeps the last few seconds.
//!
//! The routes are served on the daemon's own listeners (loopback TCP and the user's
//! Unix socket) only; the Swift relay does not forward them to remote clients.

use std::collections::HashSet;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use axum::extract::{Query, State};
use axum::http::StatusCode;
use axum::response::{IntoResponse, Response};
use axum::routing::{get, post};
use axum::{Json, Router};
use serde::Deserialize;
use serde_json::{json, Value};
use tokio::sync::{mpsc, Notify};
use tokio::task::JoinHandle;
use tracing::{debug, warn};

use juancoded_core::model::{now_ms, PromptDeliveryState, SessionMeta};
use juancoded_persistence::analytics_store::{AnalyticsStore, UsageEvent};
use juancoded_state::{SessionEvent, SessionsApi};

use crate::serve::CoreHandles;

const CHANNEL: usize = 1024;
const BATCH: usize = 64;
const FLUSH_EVERY: Duration = Duration::from_secs(5);
const PRUNE_EVERY: Duration = Duration::from_secs(3600);
const MAX_EVENTS_PER_POST: usize = 100;
const DAY_MS: i64 = 86_400_000;

#[derive(Debug, Clone, Copy)]
pub struct AnalyticsConfig {
    pub enabled: bool,
    pub retention_days: i64,
    pub max_rows: usize,
}

impl AnalyticsConfig {
    pub fn from_env() -> Self {
        let var = |k: &str| std::env::var(k).ok();
        Self {
            enabled: !var("JUANCODE_ANALYTICS").is_some_and(|v| {
                matches!(
                    v.trim().to_ascii_lowercase().as_str(),
                    "0" | "false" | "no" | "off"
                )
            }),
            retention_days: var("JUANCODE_ANALYTICS_RETENTION_DAYS")
                .and_then(|v| v.parse().ok())
                .filter(|d| *d > 0)
                .unwrap_or(90),
            max_rows: var("JUANCODE_ANALYTICS_MAX_ROWS")
                .and_then(|v| v.parse().ok())
                .filter(|n| *n > 0)
                .unwrap_or(100_000),
        }
    }
}

pub struct Analytics {
    config: AnalyticsConfig,
    store: Arc<dyn AnalyticsStore>,
    tx: mpsc::Sender<UsageEvent>,
    rx: Mutex<mpsc::Receiver<UsageEvent>>,
    wake: Notify,
}

impl Analytics {
    pub fn new(store: Arc<dyn AnalyticsStore>, config: AnalyticsConfig) -> Arc<Self> {
        let (tx, rx) = mpsc::channel(CHANNEL);
        Arc::new(Self {
            config,
            store,
            tx,
            rx: Mutex::new(rx),
            wake: Notify::new(),
        })
    }

    pub fn enabled(&self) -> bool {
        self.config.enabled
    }

    /// Queue one event. False when disabled or the queue is full; never blocks.
    pub fn record(&self, event: UsageEvent) -> bool {
        if !self.config.enabled || self.tx.try_send(event).is_err() {
            return false;
        }
        if self.tx.max_capacity() - self.tx.capacity() >= BATCH {
            self.wake.notify_one();
        }
        true
    }

    /// A daemon-side lifecycle fact (`kind: "lifecycle"`, `name: "session.<what>"`).
    pub fn session(
        &self,
        what: &str,
        session_id: &str,
        provider: Option<&str>,
        model: Option<String>,
        source: Option<&str>,
        meta: Value,
    ) -> bool {
        self.record(UsageEvent {
            ts: now_ms(),
            kind: "lifecycle".into(),
            name: format!("session.{what}"),
            source: source.map(str::to_owned),
            provider: provider.map(str::to_owned),
            model,
            session_id: Some(session_id.to_owned()),
            meta: (!meta.is_null()).then(|| meta.to_string()),
        })
    }

    /// [`Self::session`] with provider and model read off the row.
    pub fn session_meta(&self, what: &str, meta: &SessionMeta, source: Option<&str>, extra: Value) {
        self.session(
            what,
            &meta.id,
            Some(meta.provider.as_str()),
            model_of(meta),
            source,
            extra,
        );
    }

    /// Write everything queued so far. Blocking (SQLite); call off the runtime or on
    /// the way out.
    pub fn flush(&self) -> usize {
        let mut rx = self.rx.lock().unwrap_or_else(|p| p.into_inner());
        let mut batch = Vec::new();
        while let Ok(event) = rx.try_recv() {
            batch.push(event);
        }
        if batch.is_empty() {
            return 0;
        }
        match self.store.insert_events(&batch) {
            Ok(n) => n,
            Err(e) => {
                warn!(
                    events = batch.len(),
                    "analytics batch was not written: {e:#}"
                );
                0
            }
        }
    }

    /// Drain the queue without writing, for tests that assert what was recorded.
    #[cfg(test)]
    pub(crate) fn take_queued(&self) -> Vec<UsageEvent> {
        let mut rx = self.rx.lock().unwrap();
        std::iter::from_fn(|| rx.try_recv().ok()).collect()
    }

    fn prune(&self) {
        let cutoff = now_ms() - self.config.retention_days.saturating_mul(DAY_MS);
        if let Err(e) = self.store.prune_events(cutoff, self.config.max_rows) {
            warn!("analytics prune failed: {e:#}");
        }
    }

    /// The batch writer: flushes on `BATCH` queued events or every `FLUSH_EVERY`, and
    /// prunes at start and hourly.
    pub fn spawn_writer(self: &Arc<Self>) -> JoinHandle<()> {
        let this = Arc::clone(self);
        tokio::spawn(async move {
            let mut pruned: Option<Instant> = None;
            loop {
                if pruned.is_none_or(|t| t.elapsed() >= PRUNE_EVERY) {
                    let a = Arc::clone(&this);
                    let _ = tokio::task::spawn_blocking(move || a.prune()).await;
                    pruned = Some(Instant::now());
                }
                tokio::select! {
                    _ = this.wake.notified() => {}
                    _ = tokio::time::sleep(FLUSH_EVERY) => {}
                }
                let a = Arc::clone(&this);
                let _ = tokio::task::spawn_blocking(move || a.flush()).await;
            }
        })
    }

    /// Exits and failed prompt deliveries, read off the session bus: the two facts the
    /// `sessions` row overwrites.
    pub fn spawn_session_watch(self: &Arc<Self>, sessions: Arc<dyn SessionsApi>) -> JoinHandle<()> {
        let this = Arc::clone(self);
        let mut events = sessions.subscribe();
        tokio::spawn(async move {
            let mut prompt_failed: HashSet<String> = HashSet::new();
            loop {
                let event = match events.recv().await {
                    Ok(event) => event,
                    Err(tokio::sync::broadcast::error::RecvError::Lagged(n)) => {
                        debug!(missed = n, "analytics fell behind the session bus");
                        continue;
                    }
                    Err(tokio::sync::broadcast::error::RecvError::Closed) => return,
                };
                match event {
                    SessionEvent::Exit {
                        session_id,
                        exit_code,
                    } => {
                        let Some(meta) = sessions.meta(&session_id) else {
                            continue;
                        };
                        this.session_meta(
                            "exited",
                            &meta,
                            None,
                            json!({
                                "exitCode": exit_code,
                                "durationMs": (now_ms() - meta.created_at).max(0),
                                "dormant": meta.dormant,
                            }),
                        );
                    }
                    SessionEvent::Meta { session_id, meta } => {
                        let Some(delivery) = meta.prompt_delivery.as_ref() else {
                            continue;
                        };
                        let state = match delivery.state {
                            PromptDeliveryState::Failed => "failed",
                            PromptDeliveryState::Refused => "refused",
                            _ => continue,
                        };
                        if prompt_failed.insert(session_id) {
                            this.session_meta(
                                "prompt_failed",
                                &meta,
                                None,
                                json!({ "state": state, "reason": delivery.reason }),
                            );
                        }
                    }
                    SessionEvent::Deleted { session_id, .. } => {
                        prompt_failed.remove(&session_id);
                    }
                    _ => {}
                }
            }
        })
    }
}

pub fn model_of(meta: &SessionMeta) -> Option<String> {
    meta.usage
        .as_ref()
        .and_then(|u| u.model.clone())
        .or_else(|| meta.pinned_model.clone())
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct UsageEventInput {
    #[serde(default)]
    ts: Option<i64>,
    kind: String,
    name: String,
    #[serde(default)]
    source: Option<String>,
    #[serde(default)]
    provider: Option<String>,
    #[serde(default)]
    model: Option<String>,
    #[serde(default)]
    session_id: Option<String>,
    #[serde(default)]
    meta: Option<Value>,
}

#[derive(Debug, Deserialize)]
struct EventsBody {
    events: Vec<UsageEventInput>,
}

fn validate(input: UsageEventInput, now: i64) -> Result<UsageEvent, String> {
    if !matches!(input.kind.as_str(), "ui" | "shortcut" | "session") {
        return Err(format!(
            "kind must be ui, shortcut or session, not {:?}",
            input.kind
        ));
    }
    if input.name.trim().is_empty() || input.name.len() > 128 {
        return Err("name must be 1..=128 bytes".into());
    }
    let short = |v: &Option<String>, what: &str| match v {
        Some(s) if s.len() > 64 => Err(format!("{what} must be at most 64 bytes")),
        _ => Ok(()),
    };
    short(&input.source, "source")?;
    short(&input.provider, "provider")?;
    if input.model.as_ref().is_some_and(|m| m.len() > 128) {
        return Err("model must be at most 128 bytes".into());
    }
    if input.session_id.as_ref().is_some_and(|s| s.len() > 128) {
        return Err("sessionId must be at most 128 bytes".into());
    }
    let meta = input.meta.filter(|m| !m.is_null()).map(|m| m.to_string());
    if meta.as_ref().is_some_and(|m| m.len() > 512) {
        return Err("meta must serialize to at most 512 bytes".into());
    }
    Ok(UsageEvent {
        ts: input.ts.filter(|t| *t > 0).unwrap_or(now),
        kind: input.kind,
        name: input.name,
        source: input.source,
        provider: input.provider,
        model: input.model,
        session_id: input.session_id,
        meta,
    })
}

fn bad_request(message: impl Into<String>) -> Response {
    (
        StatusCode::BAD_REQUEST,
        Json(json!({ "error": message.into() })),
    )
        .into_response()
}

fn unavailable() -> Response {
    (
        StatusCode::SERVICE_UNAVAILABLE,
        Json(json!({ "error": "this core mounted no analytics store" })),
    )
        .into_response()
}

async fn post_events(
    State(handles): State<CoreHandles>,
    body: Result<Json<EventsBody>, axum::extract::rejection::JsonRejection>,
) -> Response {
    let Some(analytics) = handles.analytics else {
        return unavailable();
    };
    let Json(body) = match body {
        Ok(body) => body,
        Err(e) => return bad_request(e.body_text()),
    };
    if body.events.len() > MAX_EVENTS_PER_POST {
        return bad_request(format!("at most {MAX_EVENTS_PER_POST} events per request"));
    }
    let now = now_ms();
    let mut events = Vec::with_capacity(body.events.len());
    for (i, input) in body.events.into_iter().enumerate() {
        match validate(input, now) {
            Ok(e) => events.push(e),
            Err(why) => return bad_request(format!("events[{i}]: {why}")),
        }
    }
    let total = events.len();
    if !analytics.enabled() {
        return (
            StatusCode::ACCEPTED,
            Json(json!({ "accepted": 0, "dropped": total, "disabled": true })),
        )
            .into_response();
    }
    let accepted = events
        .into_iter()
        .filter(|e| analytics.record(e.clone()))
        .count();
    (
        StatusCode::ACCEPTED,
        Json(json!({ "accepted": accepted, "dropped": total - accepted })),
    )
        .into_response()
}

#[derive(Debug, Deserialize)]
struct SummaryQuery {
    days: Option<String>,
    from: Option<i64>,
    to: Option<i64>,
}

/// `(from_ms, to_ms)` for a summary query; `days` wins over `from`/`to`.
fn window(q: &SummaryQuery, now: i64) -> Result<(Option<i64>, Option<i64>), String> {
    match q.days.as_deref() {
        Some("all") => Ok((None, None)),
        Some(d) => match d.parse::<i64>() {
            Ok(n) if (1..=3650).contains(&n) => Ok((Some(now - n * DAY_MS), None)),
            _ => Err("days must be all or 1..=3650".into()),
        },
        None if q.from.is_some() || q.to.is_some() => Ok((q.from, q.to)),
        None => Ok((Some(now - 30 * DAY_MS), None)),
    }
}

async fn get_summary(
    State(handles): State<CoreHandles>,
    Query(q): Query<SummaryQuery>,
) -> Response {
    let Some(analytics) = handles.analytics else {
        return unavailable();
    };
    let (from, to) = match window(&q, now_ms()) {
        Ok(w) => w,
        Err(why) => return bad_request(why),
    };
    let store = Arc::clone(&analytics.store);
    match tokio::task::spawn_blocking(move || store.summary(from, to)).await {
        Ok(Ok(summary)) => Json(summary).into_response(),
        Ok(Err(e)) => (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(json!({ "error": format!("{e:#}") })),
        )
            .into_response(),
        Err(e) => (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(json!({ "error": e.to_string() })),
        )
            .into_response(),
    }
}

async fn delete_events(State(handles): State<CoreHandles>) -> Response {
    let Some(analytics) = handles.analytics else {
        return unavailable();
    };
    let store = Arc::clone(&analytics.store);
    match tokio::task::spawn_blocking(move || store.clear_events()).await {
        Ok(Ok(deleted)) => Json(json!({ "deleted": deleted })).into_response(),
        Ok(Err(e)) => (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(json!({ "error": format!("{e:#}") })),
        )
            .into_response(),
        Err(e) => (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(json!({ "error": e.to_string() })),
        )
            .into_response(),
    }
}

pub fn routes() -> Router<CoreHandles> {
    Router::new()
        .route(
            "/api/analytics/events",
            post(post_events).delete(delete_events),
        )
        .route("/api/analytics/summary", get(get_summary))
}

#[cfg(test)]
mod tests {
    use super::*;

    use axum::body::Body;
    use axum::http::Request;
    use tower::ServiceExt;

    fn handles_with(enabled: bool) -> (CoreHandles, Arc<Analytics>) {
        let mut handles = crate::testing::handles();
        let store = Arc::clone(
            &handles
                .analytics
                .as_ref()
                .expect("test tree mounts a store")
                .store,
        );
        let analytics = Analytics::new(
            store,
            AnalyticsConfig {
                enabled,
                retention_days: 90,
                max_rows: 100_000,
            },
        );
        handles.analytics = Some(Arc::clone(&analytics));
        (handles, analytics)
    }

    async fn call(
        handles: &CoreHandles,
        method: &str,
        uri: &str,
        body: Value,
    ) -> (StatusCode, Value) {
        let response = crate::serve::router(handles.clone())
            .oneshot(
                Request::builder()
                    .method(method)
                    .uri(uri)
                    .header("content-type", "application/json")
                    .body(if body.is_null() {
                        Body::empty()
                    } else {
                        Body::from(body.to_string())
                    })
                    .unwrap(),
            )
            .await
            .expect("routed");
        let status = response.status();
        let bytes = axum::body::to_bytes(response.into_body(), 1 << 20)
            .await
            .unwrap();
        (
            status,
            serde_json::from_slice(&bytes).unwrap_or(Value::Null),
        )
    }

    fn ui(name: &str) -> Value {
        json!({ "kind": "ui", "name": name, "source": "sidebar", "meta": { "x": 1 } })
    }

    #[tokio::test]
    async fn posted_events_land_on_flush_and_summary_and_clear_see_them() {
        let (handles, analytics) = handles_with(true);
        let (status, body) = call(
            &handles,
            "POST",
            "/api/analytics/events",
            json!({ "events": [ui("sidebar.open"), ui("sidebar.open")] }),
        )
        .await;
        assert_eq!(status, StatusCode::ACCEPTED, "{body}");
        assert_eq!(body, json!({ "accepted": 2, "dropped": 0 }));
        // Accepted is queued, not written, until a flush.
        assert_eq!(analytics.store.clear_events().unwrap(), 0);
        assert_eq!(analytics.flush(), 2);
        call(
            &handles,
            "POST",
            "/api/analytics/events",
            json!({ "events": [ui("a"), ui("a")] }),
        )
        .await;
        assert_eq!(analytics.flush(), 2);
        let (status, summary) = call(
            &handles,
            "GET",
            "/api/analytics/summary?days=7",
            Value::Null,
        )
        .await;
        assert_eq!(status, StatusCode::OK, "{summary}");
        let top = &summary["ui"]["topActions"];
        assert!(
            top.as_array()
                .unwrap()
                .iter()
                .any(|a| a["name"] == "a" && a["count"] == 2),
            "{summary}"
        );
        for q in [
            "days=all",
            "days=30",
            "days=90",
            "from=0&to=99999999999999",
            "",
        ] {
            let (status, _) = call(
                &handles,
                "GET",
                &format!("/api/analytics/summary?{q}"),
                Value::Null,
            )
            .await;
            assert_eq!(status, StatusCode::OK, "{q}");
        }
        let (status, _) = call(
            &handles,
            "GET",
            "/api/analytics/summary?days=0",
            Value::Null,
        )
        .await;
        assert_eq!(status, StatusCode::BAD_REQUEST);

        let (status, body) = call(&handles, "DELETE", "/api/analytics/events", Value::Null).await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(body, json!({ "deleted": 4 }));
    }

    #[tokio::test]
    async fn invalid_posts_are_refused() {
        let (handles, analytics) = handles_with(true);
        let too_many: Vec<Value> = (0..101).map(|_| ui("x")).collect();
        for body in [
            json!({ "events": too_many }),
            json!({ "events": [{ "kind": "lifecycle", "name": "x" }] }),
            json!({ "events": [{ "kind": "ui", "name": "" }] }),
            json!({ "events": [{ "kind": "ui", "name": "x".repeat(129) }] }),
            json!({ "events": [{ "kind": "ui", "name": "x", "source": "s".repeat(65) }] }),
            json!({ "events": [{ "kind": "ui", "name": "x", "meta": { "m": "m".repeat(600) } }] }),
            json!({ "nope": [] }),
        ] {
            let (status, _) = call(&handles, "POST", "/api/analytics/events", body.clone()).await;
            assert_eq!(status, StatusCode::BAD_REQUEST, "{body}");
        }
        assert_eq!(analytics.flush(), 0);
    }

    #[tokio::test]
    async fn disabled_drops_without_writing() {
        let (handles, analytics) = handles_with(false);
        let (status, body) = call(
            &handles,
            "POST",
            "/api/analytics/events",
            json!({ "events": [ui("a"), ui("b")] }),
        )
        .await;
        assert_eq!(status, StatusCode::ACCEPTED);
        assert_eq!(
            body,
            json!({ "accepted": 0, "dropped": 2, "disabled": true })
        );
        assert!(!analytics.session("created", "s", None, None, None, Value::Null));
        assert_eq!(analytics.flush(), 0);
        assert_eq!(analytics.store.clear_events().unwrap(), 0);
    }

    #[test]
    fn a_full_queue_drops_instead_of_blocking() {
        let (handles, analytics) = handles_with(true);
        drop(handles);
        let accepted = (0..CHANNEL + 10)
            .filter(|_| analytics.session("created", "s", None, None, None, Value::Null))
            .count();
        assert_eq!(accepted, CHANNEL);
    }

    #[tokio::test]
    async fn the_bus_watch_records_exits_and_one_prompt_failure_per_session() {
        use crate::testing::FakeChild;
        use juancoded_core::model::PromptDelivery;
        use juancoded_state::registry::SessionEvent as Event;

        let (_handles, analytics) = handles_with(true);
        let child = FakeChild::new(false);
        let sessions = child.api();
        let _watch = analytics.spawn_session_watch(Arc::clone(&sessions));
        let id = sessions
            .ids()
            .into_iter()
            .next()
            .expect("the fake's session");
        let mut meta = sessions.meta(&id).expect("its row");
        meta.prompt_delivery = Some(PromptDelivery {
            state: PromptDeliveryState::Failed,
            verified: None,
            reason: Some("never landed".into()),
            at: 0,
        });
        for _ in 0..2 {
            child.publish(Event::Meta {
                session_id: id.clone(),
                meta: meta.clone(),
            });
        }
        child.publish(Event::Exit {
            session_id: id.clone(),
            exit_code: Some(0),
        });
        let deadline = Instant::now() + Duration::from_secs(10);
        let mut written = 0;
        while written < 2 && Instant::now() < deadline {
            tokio::time::sleep(Duration::from_millis(20)).await;
            written += analytics.flush();
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
        written += analytics.flush();
        assert_eq!(written, 2);
        let summary = analytics.store.summary(None, None).unwrap();
        assert_eq!(summary.lifecycle.prompt_failed, 1);
        assert_eq!(summary.lifecycle.exited, 1);
    }
}
