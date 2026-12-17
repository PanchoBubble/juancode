//! Local event history; historical session facts remain in `sessions`.

use std::collections::BTreeMap;

use anyhow::Result;
use rusqlite::{params, TransactionBehavior};
use serde::{Deserialize, Serialize};

use crate::SqliteStore;

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct UsageEvent {
    pub ts: i64,
    pub kind: String,
    pub name: String,
    pub source: Option<String>,
    pub provider: Option<String>,
    pub model: Option<String>,
    pub session_id: Option<String>,
    pub meta: Option<String>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AnalyticsSummary {
    pub window: WindowSummary,
    pub sessions: SessionsSummary,
    pub lifecycle: LifecycleCounts,
    pub providers: Vec<ProviderSummary>,
    pub models: Vec<ModelSummary>,
    pub ui: UiSummary,
    pub daily: Vec<DailySummary>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WindowSummary {
    pub from_ms: Option<i64>,
    pub to_ms: Option<i64>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SessionsSummary {
    pub total: u64,
    pub agent: u64,
    pub editor: u64,
    pub worktree: u64,
    pub main_checkout: u64,
    pub dispatched: u64,
    pub prompt_failures: u64,
    pub total_tokens: i64,
    pub cost_usd: f64,
    pub median_duration_ms: Option<f64>,
    pub p90_duration_ms: Option<f64>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LifecycleCounts {
    pub created: u64,
    pub create_failed: u64,
    pub resumed: u64,
    pub restarted_fresh: u64,
    pub slept: u64,
    pub exited: u64,
    pub deleted: u64,
    pub prompt_failed: u64,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ProviderSummary {
    pub provider: String,
    pub sessions: u64,
    pub worktree: u64,
    pub total_tokens: i64,
    pub cost_usd: f64,
    pub avg_duration_ms: Option<f64>,
    pub prompt_failures: u64,
    pub create_failures: u64,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ModelSummary {
    pub model: String,
    pub sessions: u64,
    pub total_tokens: i64,
    pub cost_usd: f64,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct UiSummary {
    pub top_actions: Vec<UiActionCount>,
    pub by_category: Vec<CategoryCount>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct UiActionCount {
    pub name: String,
    pub kind: String,
    pub source: Option<String>,
    pub count: u64,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CategoryCount {
    pub category: String,
    pub count: u64,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DailySummary {
    pub date: String,
    pub sessions: u64,
    pub ui_events: u64,
    pub cost_usd: f64,
}

pub trait AnalyticsStore: Send + Sync {
    fn insert_events(&self, events: &[UsageEvent]) -> Result<usize>;
    fn prune_events(&self, cutoff_ms: i64, max_rows: usize) -> Result<usize>;
    fn clear_events(&self) -> Result<usize>;
    /// Inclusive bounds, applied to session creation time and event time separately.
    fn summary(&self, from_ms: Option<i64>, to_ms: Option<i64>) -> Result<AnalyticsSummary>;
}

impl AnalyticsStore for SqliteStore {
    fn insert_events(&self, events: &[UsageEvent]) -> Result<usize> {
        let mut conn = self.conn_for_analytics();
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let mut inserted = 0;
        {
            let mut stmt = tx.prepare_cached(
                "INSERT INTO usage_events(ts,kind,name,source,provider,model,session_id,meta)
                 VALUES(?1,?2,?3,?4,?5,?6,?7,?8)",
            )?;
            for event in events {
                if event.kind.trim().is_empty() || event.name.trim().is_empty() {
                    continue;
                }
                let meta = event.meta.as_deref().map(|meta| {
                    let mut end = meta.len().min(512);
                    while !meta.is_char_boundary(end) {
                        end -= 1;
                    }
                    &meta[..end]
                });
                inserted += stmt.execute(params![
                    event.ts,
                    event.kind,
                    event.name,
                    event.source,
                    event.provider,
                    event.model,
                    event.session_id,
                    meta
                ])?;
            }
        }
        tx.commit()?;
        Ok(inserted)
    }

    fn prune_events(&self, cutoff_ms: i64, max_rows: usize) -> Result<usize> {
        let mut conn = self.conn_for_analytics();
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let mut removed = tx.execute("DELETE FROM usage_events WHERE ts < ?1", [cutoff_ms])?;
        removed += tx.execute(
            "DELETE FROM usage_events WHERE id IN (
                SELECT id FROM usage_events ORDER BY ts DESC, id DESC LIMIT -1 OFFSET ?1)",
            [i64::try_from(max_rows).unwrap_or(i64::MAX)],
        )?;
        tx.commit()?;
        Ok(removed)
    }

    fn clear_events(&self) -> Result<usize> {
        Ok(self
            .conn_for_analytics()
            .execute("DELETE FROM usage_events", [])?)
    }

    fn summary(&self, from_ms: Option<i64>, to_ms: Option<i64>) -> Result<AnalyticsSummary> {
        let mut conn = self.conn_for_analytics();
        // All aggregates see one snapshot, including writers on other connections.
        let tx = conn.transaction()?;
        let mut result = AnalyticsSummary {
            window: WindowSummary { from_ms, to_ms },
            ..Default::default()
        };
        let mut providers: BTreeMap<String, ProviderSummary> = [
            "claude",
            "codex",
            "cursor",
            "opencode",
            "kimi",
            "antigravity",
        ]
        .into_iter()
        .map(|provider| {
            (
                provider.into(),
                ProviderSummary {
                    provider: provider.into(),
                    ..Default::default()
                },
            )
        })
        .collect();
        let mut models: BTreeMap<String, ModelSummary> = BTreeMap::new();
        let mut daily: BTreeMap<String, DailySummary> = BTreeMap::new();
        let mut durations = Vec::new();
        let mut provider_durations: BTreeMap<String, (f64, u64)> = BTreeMap::new();
        {
            let mut stmt = tx.prepare(
                "SELECT provider, kind, worktree_path IS NOT NULL, dispatch_id IS NOT NULL,
                    json_extract(CASE WHEN json_valid(prompt_delivery) THEN prompt_delivery END, '$.state') IN ('failed','refused'),
                    COALESCE(json_extract(CASE WHEN json_valid(usage) THEN usage END, '$.totalTokens'), 0),
                    COALESCE(json_extract(CASE WHEN json_valid(usage) THEN usage END, '$.costUsd'), 0.0),
                    COALESCE(json_extract(CASE WHEN json_valid(usage) THEN usage END, '$.model'), pinned_model, '(default)'),
                    CASE WHEN status = 'exited' AND updated_at >= created_at THEN updated_at - created_at END,
                    strftime('%Y-%m-%d', created_at / 1000.0, 'unixepoch')
                 FROM sessions WHERE (?1 IS NULL OR created_at >= ?1) AND (?2 IS NULL OR created_at <= ?2)",
            )?;
            let mut rows = stmt.query(params![from_ms, to_ms])?;
            while let Some(row) = rows.next()? {
                let provider: String = row.get(0)?;
                let editor = row.get::<_, String>(1)? == "editor";
                let worktree = u64::from(row.get::<_, bool>(2)?);
                let failed = u64::from(row.get::<_, Option<bool>>(4)?.unwrap_or(false));
                let tokens: i64 = row.get(5)?;
                let cost: f64 = row.get(6)?;
                let model: String = row.get(7)?;
                let duration: Option<f64> = row.get(8)?;
                let sessions = &mut result.sessions;
                sessions.total += 1;
                sessions.editor += u64::from(editor);
                sessions.agent += u64::from(!editor);
                sessions.worktree += worktree;
                sessions.main_checkout += 1 - worktree;
                sessions.dispatched += u64::from(row.get::<_, bool>(3)?);
                sessions.prompt_failures += failed;
                sessions.total_tokens += tokens;
                sessions.cost_usd += cost;
                let p = providers
                    .entry(provider.clone())
                    .or_insert_with(|| ProviderSummary {
                        provider: provider.clone(),
                        ..Default::default()
                    });
                p.sessions += 1;
                p.worktree += worktree;
                p.total_tokens += tokens;
                p.cost_usd += cost;
                p.prompt_failures += failed;
                if let Some(duration) = duration {
                    durations.push(duration);
                    let stats = provider_durations.entry(provider).or_default();
                    stats.0 += duration;
                    stats.1 += 1;
                }
                let m = models.entry(model.clone()).or_insert_with(|| ModelSummary {
                    model,
                    ..Default::default()
                });
                m.sessions += 1;
                m.total_tokens += tokens;
                m.cost_usd += cost;
                if let Some(date) = row.get::<_, Option<String>>(9)? {
                    let day = daily.entry(date.clone()).or_insert_with(|| DailySummary {
                        date,
                        ..Default::default()
                    });
                    day.sessions += 1;
                    day.cost_usd += cost;
                }
            }
        }
        durations.sort_by(f64::total_cmp);
        if !durations.is_empty() {
            let n = durations.len();
            result.sessions.median_duration_ms =
                Some((durations[(n - 1) / 2] + durations[n / 2]) / 2.0);
            // Nearest-rank percentile includes the longest session in small samples.
            result.sessions.p90_duration_ms = Some(durations[(9 * n).div_ceil(10) - 1]);
        }
        for (provider, (total, count)) in provider_durations {
            providers.get_mut(&provider).unwrap().avg_duration_ms = Some(total / count as f64);
        }
        {
            let mut stmt = tx.prepare(
                "SELECT name, kind, source, provider, count(*) FROM usage_events
                 WHERE (?1 IS NULL OR ts >= ?1) AND (?2 IS NULL OR ts <= ?2)
                 GROUP BY name, kind, source, provider ORDER BY name, kind, source, provider",
            )?;
            let mut rows = stmt.query(params![from_ms, to_ms])?;
            let mut actions: BTreeMap<(String, String, Option<String>), u64> = BTreeMap::new();
            let mut categories: BTreeMap<String, u64> = BTreeMap::new();
            while let Some(row) = rows.next()? {
                let name: String = row.get(0)?;
                let kind: String = row.get(1)?;
                let count = row.get::<_, i64>(4)? as u64;
                let lifecycle = &mut result.lifecycle;
                match name.as_str() {
                    "session.created" => lifecycle.created += count,
                    "session.create_failed" => {
                        lifecycle.create_failed += count;
                        if let Some(provider) = row.get::<_, Option<String>>(3)? {
                            providers
                                .entry(provider.clone())
                                .or_insert_with(|| ProviderSummary {
                                    provider,
                                    ..Default::default()
                                })
                                .create_failures += count;
                        }
                    }
                    "session.resumed" => lifecycle.resumed += count,
                    "session.restarted_fresh" => lifecycle.restarted_fresh += count,
                    "session.slept" => lifecycle.slept += count,
                    "session.exited" => lifecycle.exited += count,
                    "session.deleted" => lifecycle.deleted += count,
                    "session.prompt_failed" => lifecycle.prompt_failed += count,
                    _ => {}
                }
                if kind == "ui" || kind == "shortcut" {
                    *categories
                        .entry(name.split('.').next().unwrap_or(&name).into())
                        .or_default() += count;
                    *actions.entry((name, kind, row.get(2)?)).or_default() += count;
                }
            }
            result.ui.top_actions = actions
                .into_iter()
                .map(|((name, kind, source), count)| UiActionCount {
                    name,
                    kind,
                    source,
                    count,
                })
                .collect();
            result.ui.top_actions.sort_by(|a, b| {
                b.count
                    .cmp(&a.count)
                    .then_with(|| (&a.name, &a.kind, &a.source).cmp(&(&b.name, &b.kind, &b.source)))
            });
            result.ui.top_actions.truncate(50);
            result.ui.by_category = categories
                .into_iter()
                .map(|(category, count)| CategoryCount { category, count })
                .collect();
        }
        {
            let mut stmt = tx.prepare(
                "SELECT strftime('%Y-%m-%d', ts / 1000.0, 'unixepoch'), count(*) FROM usage_events
                 WHERE (?1 IS NULL OR ts >= ?1) AND (?2 IS NULL OR ts <= ?2) AND kind IN ('ui','shortcut')
                 GROUP BY 1 ORDER BY 1",
            )?;
            let mut rows = stmt.query(params![from_ms, to_ms])?;
            while let Some(row) = rows.next()? {
                if let Some(date) = row.get::<_, Option<String>>(0)? {
                    daily
                        .entry(date.clone())
                        .or_insert_with(|| DailySummary {
                            date,
                            ..Default::default()
                        })
                        .ui_events = row.get::<_, i64>(1)? as u64;
                }
            }
        }
        result.providers = providers.into_values().collect();
        result.models = models.into_values().collect();
        result.daily = daily.into_values().collect();
        tx.commit()?;
        Ok(result)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn event(ts: i64, kind: &str, name: &str) -> UsageEvent {
        UsageEvent {
            ts,
            kind: kind.into(),
            name: name.into(),
            ..Default::default()
        }
    }

    fn historical_sessions(store: &SqliteStore) {
        store.conn_for_analytics().execute_batch(r#"
            INSERT INTO sessions(id,provider,cwd,title,status,created_at,updated_at,kind,worktree_path,dispatch_id,usage,pinned_model,prompt_delivery) VALUES
            ('a','claude','/p','A','exited',0,100,'agent','/w','dispatch',
             '{"totalTokens":100,"costUsd":1.25,"model":"live-model"}','pinned','{"state":"failed"}'),
            ('b','codex','/p','B','exited',1000,1300,'agent',NULL,NULL,
             '{"totalTokens":200,"costUsd":2.5}', 'pinned','{"state":"refused"}'),
            ('c','cursor','/p','C','running',86400000,86400900,'editor',NULL,NULL,NULL,NULL,NULL),
            ('d','kimi','/p','D','exited',2000,1999,'agent',NULL,NULL,'invalid',NULL,'invalid'),
            ('e','claude','/p','E','exited',3000,3500,'agent',NULL,NULL,
             '{"totalTokens":50,"costUsd":0.25,"model":"live-model"}',NULL,'{"state":"delivered"}');
        "#).unwrap();
    }

    #[test]
    fn historical_rollups_need_no_events_and_use_inclusive_creation_window() {
        let store = SqliteStore::in_memory().unwrap();
        historical_sessions(&store);
        let summary = store.summary(None, None).unwrap();
        let s = &summary.sessions;
        assert_eq!(
            (
                s.total,
                s.agent,
                s.editor,
                s.worktree,
                s.main_checkout,
                s.dispatched,
                s.prompt_failures
            ),
            (5, 4, 1, 1, 4, 1, 2)
        );
        assert_eq!((s.total_tokens, s.cost_usd), (350, 4.0));
        assert_eq!(
            (s.median_duration_ms, s.p90_duration_ms),
            (Some(300.0), Some(500.0))
        );
        assert_eq!(summary.providers.len(), 6);
        let claude = summary
            .providers
            .iter()
            .find(|p| p.provider == "claude")
            .unwrap();
        assert_eq!(
            (
                claude.sessions,
                claude.worktree,
                claude.total_tokens,
                claude.cost_usd,
                claude.prompt_failures
            ),
            (2, 1, 150, 1.5, 1)
        );
        assert_eq!(claude.avg_duration_ms, Some(300.0));
        let kimi = summary
            .providers
            .iter()
            .find(|p| p.provider == "kimi")
            .unwrap();
        assert_eq!(kimi.avg_duration_ms, None, "invalid durations are excluded");
        let live = summary
            .models
            .iter()
            .find(|m| m.model == "live-model")
            .unwrap();
        assert_eq!(
            (live.sessions, live.total_tokens, live.cost_usd),
            (2, 150, 1.5)
        );
        assert_eq!(
            summary
                .models
                .iter()
                .find(|m| m.model == "pinned")
                .unwrap()
                .sessions,
            1
        );
        assert_eq!(
            summary
                .models
                .iter()
                .find(|m| m.model == "(default)")
                .unwrap()
                .sessions,
            2
        );
        assert_eq!(summary.daily.len(), 2);
        assert_eq!(
            (
                &*summary.daily[0].date,
                summary.daily[0].sessions,
                summary.daily[0].cost_usd
            ),
            ("1970-01-01", 4, 4.0)
        );
        assert_eq!(summary.daily[1].date, "1970-01-02");
        assert!(summary.ui.top_actions.is_empty());
        assert_eq!(summary.lifecycle.created, 0);
        let bounded = store.summary(Some(1000), Some(2000)).unwrap();
        assert_eq!(bounded.sessions.total, 2);
        assert_eq!(bounded.sessions.median_duration_ms, Some(300.0));
        assert_eq!(bounded.sessions.cost_usd, 2.5);
        assert_eq!(store.summary(None, Some(0)).unwrap().sessions.total, 1);
        assert_eq!(
            store.summary(Some(86400000), None).unwrap().sessions.total,
            1
        );
        assert_eq!(store.summary(Some(2), Some(1)).unwrap().sessions.total, 0);
        let json = serde_json::to_value(&summary).unwrap();
        assert_eq!(json["sessions"]["promptFailures"], 2);
        assert_eq!(json["sessions"]["totalTokens"], 350);
        serde_json::from_value::<AnalyticsSummary>(json).unwrap();
    }

    #[test]
    fn events_roll_up_lifecycle_providers_ui_and_utc_days_without_double_counting_sessions() {
        let store = SqliteStore::in_memory().unwrap();
        historical_sessions(&store);
        let mut events = Vec::new();
        for name in [
            "created",
            "create_failed",
            "resumed",
            "restarted_fresh",
            "slept",
            "exited",
            "deleted",
            "prompt_failed",
        ] {
            let mut e = event(0, "lifecycle", &format!("session.{name}"));
            e.provider = Some("codex".into());
            events.push(e);
        }
        for provider in ["claude", "codex"] {
            let mut e = event(0, "ui", "sidebar.open");
            e.provider = Some(provider.into());
            e.source = Some("sidebar".into());
            events.push(e);
        }
        events.push(event(86400000, "shortcut", "sidebar.close"));
        events.push(event(2 * 86400000, "ui", "launcher"));
        events.push(event(-1, "ui", "before.open"));
        events.push(event(0, "other", "ignored.action"));
        store.insert_events(&events).unwrap();
        let summary = store.summary(Some(0), Some(2 * 86400000)).unwrap();
        assert_eq!(summary.sessions.total, 5);
        let c = &summary.lifecycle;
        assert_eq!(
            [
                c.created,
                c.create_failed,
                c.resumed,
                c.restarted_fresh,
                c.slept,
                c.exited,
                c.deleted,
                c.prompt_failed
            ],
            [1; 8]
        );
        assert_eq!(
            summary
                .providers
                .iter()
                .find(|p| p.provider == "codex")
                .unwrap()
                .create_failures,
            1
        );
        assert_eq!(
            summary
                .providers
                .iter()
                .find(|p| p.provider == "claude")
                .unwrap()
                .create_failures,
            0
        );
        assert_eq!(summary.ui.top_actions.len(), 3);
        assert_eq!(
            (
                &*summary.ui.top_actions[0].name,
                summary.ui.top_actions[0].count
            ),
            ("sidebar.open", 2)
        );
        assert_eq!(summary.ui.top_actions[0].source.as_deref(), Some("sidebar"));
        assert_eq!(
            summary
                .ui
                .by_category
                .iter()
                .find(|c| c.category == "sidebar")
                .unwrap()
                .count,
            3
        );
        assert_eq!(
            summary
                .ui
                .by_category
                .iter()
                .find(|c| c.category == "launcher")
                .unwrap()
                .count,
            1
        );
        assert_eq!(
            summary
                .daily
                .iter()
                .map(|d| (d.sessions, d.ui_events, d.cost_usd))
                .collect::<Vec<_>>(),
            vec![(4, 2, 4.0), (1, 1, 0.0), (0, 1, 0.0)]
        );
        assert_eq!(
            store.summary(None, None).unwrap().daily[0].date,
            "1969-12-31"
        );
        let bounded = store.summary(Some(86400000), Some(86400000)).unwrap();
        assert_eq!(
            (
                bounded.sessions.total,
                bounded.ui.top_actions.len(),
                bounded.lifecycle.created
            ),
            (1, 1, 0)
        );
        let more = (0..55)
            .map(|i| event(0, "ui", &format!("action.{i:02}")))
            .collect::<Vec<_>>();
        store.insert_events(&more).unwrap();
        let summary = store.summary(None, None).unwrap();
        assert_eq!(summary.ui.top_actions.len(), 50);
        assert_eq!(
            summary
                .ui
                .by_category
                .iter()
                .find(|c| c.category == "action")
                .unwrap()
                .count,
            55,
            "categories include actions outside top 50"
        );
    }

    #[test]
    fn batch_validation_utf8_retention_and_clear_preserve_sessions() {
        let store = SqliteStore::in_memory().unwrap();
        historical_sessions(&store);
        let mut e = event(5, "ui", "test.action");
        e.meta = Some(format!("{}éé", "a".repeat(511)));
        e.session_id = Some("a".into());
        assert_eq!(
            store
                .insert_events(&[e, event(2, "", "bad"), event(2, "ui", "  ")])
                .unwrap(),
            1
        );
        let meta: String = store
            .conn_for_analytics()
            .query_row("SELECT meta FROM usage_events", [], |r| r.get(0))
            .unwrap();
        assert_eq!(meta, "a".repeat(511));
        assert_eq!(store.insert_events(&[]).unwrap(), 0);
        store
            .conn_for_analytics()
            .execute("DELETE FROM sessions WHERE id='a'", [])
            .unwrap();
        assert_eq!(
            store.summary(None, None).unwrap().ui.top_actions[0].count,
            1,
            "no session cascade"
        );
        store
            .insert_events(&[
                event(4, "ui", "old"),
                event(5, "ui", "tie"),
                event(6, "ui", "new"),
            ])
            .unwrap();
        assert_eq!(
            store.prune_events(5, 2).unwrap(),
            2,
            "age then cap, oldest timestamp/id first"
        );
        let names: Vec<String> = store
            .conn_for_analytics()
            .prepare("SELECT name FROM usage_events ORDER BY ts,id")
            .unwrap()
            .query_map([], |r| r.get(0))
            .unwrap()
            .collect::<rusqlite::Result<_>>()
            .unwrap();
        assert_eq!(names, ["tie", "new"]);
        assert_eq!(store.prune_events(0, usize::MAX).unwrap(), 0);
        assert_eq!(store.clear_events().unwrap(), 2);
        assert_eq!(store.summary(None, None).unwrap().sessions.total, 4);
        store.insert_events(&[event(5, "ui", "test")]).unwrap();
        assert_eq!(
            store.prune_events(0, 0).unwrap(),
            1,
            "zero is a zero-row cap"
        );
        assert_eq!(store.clear_events().unwrap(), 0);
    }

    #[test]
    fn failed_batch_rolls_back_all_rows() {
        let store = SqliteStore::in_memory().unwrap();
        store.conn_for_analytics().execute_batch("CREATE TRIGGER reject_event BEFORE INSERT ON usage_events WHEN NEW.name='reject' BEGIN SELECT RAISE(ABORT,'rejected'); END;").unwrap();
        assert!(store
            .insert_events(&[event(0, "ui", "ok"), event(0, "ui", "reject")])
            .is_err());
        assert!(store.summary(None, None).unwrap().ui.top_actions.is_empty());
        assert_eq!(
            store.insert_events(&[event(0, "ui", "ok")]).unwrap(),
            1,
            "connection remains usable"
        );
    }

    #[test]
    fn empty_summary_and_even_median() {
        let store = SqliteStore::in_memory().unwrap();
        let s = store.summary(None, None).unwrap();
        assert_eq!(
            (
                s.sessions.total,
                s.sessions.median_duration_ms,
                s.sessions.p90_duration_ms
            ),
            (0, None, None)
        );
        historical_sessions(&store);
        let s = store.summary(Some(0), Some(1000)).unwrap();
        assert_eq!(
            (s.sessions.median_duration_ms, s.sessions.p90_duration_ms),
            (Some(200.0), Some(300.0))
        );
    }
}
