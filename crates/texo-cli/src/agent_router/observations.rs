//! Unified local quota observation store, passive stream capture, activity
//! ledger, and smart probe backoff/circuit-breaker state in agent-resources.sqlite3.
use super::{Probe, Quota, Window, digest, now, record_control_stops};
use anyhow::Result;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::path::Path;
use texo_storage::{Store, get, put, rows};

const LEDGER_WINDOW_SECS: u64 = 5 * 3600;
const IDLE_RETENTION_SECS: u64 = 6 * 3600;
const CLAUDE_ACTIVITY_COOLDOWN_SECS: u64 = 15 * 60;
const UNINSTALLED_BACKOFF_SECS: u64 = 3600;
const MAX_BACKOFF_SECS: u64 = 3600;

#[derive(Clone, Debug, Serialize, Deserialize)]
pub(crate) struct QuotaObservation {
    pub machine: String,
    pub agent: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    pub account: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub plan: Option<String>,
    pub windows: Vec<Window>,
    pub checked_at: u64,
    pub source: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub exhausted_until: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub message: Option<String>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub(crate) struct QuotaLedger {
    pub machine: String,
    pub agent: String,
    pub window_started_at: u64,
    pub turns: u64,
    pub tokens: u64,
    pub last_activity_at: u64,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub(crate) struct ProbeState {
    pub machine: String,
    pub agent: String,
    pub last_attempt_at: u64,
    pub last_success_at: u64,
    pub consecutive_failures: u32,
    pub backoff_until: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub circuit_open_reason: Option<String>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum SmartProbeDecision {
    Probe,
    Skip(&'static str),
}

pub(crate) fn observation_key(machine: &str, agent: &str, model: Option<&str>) -> String {
    digest(format!("{machine}:{agent}:{model:?}").as_bytes())
}

pub(crate) fn agent_key(machine: &str, agent: &str) -> String {
    digest(format!("{machine}:{agent}").as_bytes())
}

fn open_db_at(root: &Path) -> Result<Store> {
    super::resources_store(root)
}

fn canonical_account(
    db: &texo_storage::rusqlite::Connection,
    machine: &str,
    agent: &str,
) -> Option<String> {
    if let Ok(Some(bytes)) = get(db, "quota_observations", &observation_key(machine, agent, None))
        && let Ok(obs) = serde_json::from_slice::<QuotaObservation>(&bytes)
        && obs.account.len() == 64
    {
        return Some(obs.account);
    }
    if let Ok(entries) = rows(db, "resources") {
        for (_, bytes) in entries {
            if let Ok(probe) = serde_json::from_slice::<Probe>(&bytes)
                && probe.machine == machine
                && probe.agent == agent
                && let Some(quota) = probe.quota
                && quota.account.len() == 64
            {
                return Some(quota.account);
            }
        }
    }
    None
}

pub(crate) fn record_probe_observation(
    tx: &texo_storage::rusqlite::Transaction<'_>,
    probe: &Probe,
    source: &str,
    time: u64,
) -> Result<()> {
    let Some(quota) = &probe.quota else {
        return Ok(());
    };
    if quota.windows.is_empty() {
        return Ok(());
    }
    let key = observation_key(&probe.machine, &probe.agent, probe.model.as_deref());
    let existing = get(tx, "quota_observations", &key)?
        .and_then(|b| serde_json::from_slice::<QuotaObservation>(&b).ok());
    if let Some(prev) = &existing
        && prev.checked_at > probe.checked_at
    {
        return Ok(());
    }
    let exhausted_reset = quota
        .windows
        .iter()
        .filter(|w| w.remaining <= 0.0 && w.resets_at > time)
        .map(|w| w.resets_at)
        .max();
    let exhausted_until = exhausted_reset.or_else(|| {
        existing
            .as_ref()
            .and_then(|e| e.exhausted_until)
            .filter(|t| *t > time && quota.windows.iter().any(|w| w.remaining <= 0.0))
    });
    let obs = QuotaObservation {
        machine: probe.machine.clone(),
        agent: probe.agent.clone(),
        model: probe.model.clone(),
        account: quota.account.clone(),
        plan: existing.and_then(|e| e.plan),
        windows: quota.windows.clone(),
        checked_at: probe.checked_at,
        source: source.into(),
        exhausted_until,
        message: probe.reason.clone(),
    };
    put(tx, "quota_observations", &key, &serde_json::to_vec(&obs)?, 0)
}

fn infer_duration_minutes(id: &str) -> Option<u64> {
    if id == "five_hour"
        || id == "codex/primary"
        || id == "kimi/five_hour"
        || id.ends_with("/5h")
        || id.ends_with("-5h")
    {
        Some(300)
    } else if id.starts_with("seven_day")
        || id == "codex/secondary"
        || id == "grok/weekly"
        || id == "kimi/weekly"
        || id.ends_with("-weekly")
    {
        Some(10080)
    } else if id == "grok/monthly" || id == "go/monthly" || id.starts_with("kimi/monthly") {
        Some(43200)
    } else {
        None
    }
}

pub(crate) fn record_passive_rate_limit(agent: &str, event: &Value) {
    let _ = record_passive_rate_limit_at(&texo_proto::paths::root(), agent, event, now());
}

pub(crate) fn record_passive_rate_limit_at(
    root: &Path,
    agent: &str,
    event: &Value,
    fallback_time: u64,
) -> Result<()> {
    let mut windows = Vec::new();
    let mut raw_rows: Vec<(String, &Value)> = Vec::new();
    if let Some(arr) = event.get("windows").and_then(Value::as_array) {
        for row in arr {
            if let Some(id) = row.get("id").and_then(Value::as_str).filter(|s| !s.is_empty()) {
                raw_rows.push((id.to_owned(), row));
            }
        }
    } else {
        for id in ["five_hour", "seven_day"] {
            if let Some(row) = event.get(id).filter(|v| v.is_object()) {
                raw_rows.push((id.to_owned(), row));
            }
        }
    }
    if raw_rows.is_empty() {
        return Ok(());
    }
    for (id, row) in raw_rows {
        let Some(used) = row
            .get("utilization")
            .and_then(Value::as_f64)
            .filter(|v| v.is_finite() && *v >= 0.0)
        else {
            continue;
        };
        let remaining = (100.0 * (1.0 - used.min(1.0))).clamp(0.0, 100.0);
        let resets_at = row
            .get("resets_at")
            .and_then(texo_proto::teams::quota_reset_seconds)
            .unwrap_or(0);
        let label = row
            .get("label")
            .and_then(Value::as_str)
            .filter(|s| !s.trim().is_empty())
            .map(str::to_owned);
        windows.push(Window {
            duration_minutes: infer_duration_minutes(&id),
            id,
            remaining,
            resets_at,
            label,
        });
    }
    if windows.is_empty() {
        return Ok(());
    }

    let checked_at = event
        .get("checked_at")
        .and_then(Value::as_u64)
        .unwrap_or(fallback_time);
    let plan = event
        .get("plan")
        .and_then(Value::as_str)
        .filter(|s| !s.trim().is_empty())
        .map(str::to_owned);
    let message = event
        .get("message")
        .and_then(Value::as_str)
        .filter(|s| !s.trim().is_empty())
        .map(str::to_owned);

    let mut db = open_db_at(root)?;
    let key = observation_key("local", agent, None);
    let existing = get(db.connection(), "quota_observations", &key)?
        .and_then(|b| serde_json::from_slice::<QuotaObservation>(&b).ok());
    if let Some(prev) = &existing
        && prev.checked_at > checked_at
    {
        return Ok(());
    }
    let known_account = canonical_account(db.connection(), "local", agent);
    let account = known_account
        .clone()
        .unwrap_or_else(|| digest(format!("local-stream:{agent}").as_bytes()));
    let exhausted_until = windows
        .iter()
        .filter(|w| w.remaining <= 0.0 && w.resets_at > fallback_time)
        .map(|w| w.resets_at)
        .max();

    let obs = QuotaObservation {
        machine: "local".into(),
        agent: agent.into(),
        model: None,
        account: account.clone(),
        plan: plan.or_else(|| existing.and_then(|e| e.plan)),
        windows: windows.clone(),
        checked_at,
        source: "passive_stream".into(),
        exhausted_until,
        message,
    };
    db.transaction(|tx| put(tx, "quota_observations", &key, &serde_json::to_vec(&obs)?, 0))?;

    if let Some(real_account) = known_account
        && windows.iter().all(|w| w.resets_at > fallback_time)
    {
        let probe = Probe {
            machine: "local".into(),
            cwd: root.to_path_buf(),
            agent: agent.into(),
            checked_at,
            installed: true,
            version: None,
            quota: Some(Quota {
                account: real_account,
                windows,
            }),
            resource_scope: None,
            pool_evidence: None,
            active: 0,
            supervision: false,
            load_per_cpu: None,
            memory_available_percent: None,
            model: None,
            probe_ms: 0,
            reason: None,
        };
        let _ = record_control_stops(&mut db, &[probe], fallback_time);
    }
    Ok(())
}

pub(crate) fn record_passive_exhaustion(
    agent: &str,
    retry_after_seconds: Option<u64>,
    message: Option<&str>,
) {
    let _ = record_passive_exhaustion_at(
        &texo_proto::paths::root(),
        agent,
        retry_after_seconds,
        message,
        now(),
    );
}

pub(crate) fn record_passive_exhaustion_at(
    root: &Path,
    agent: &str,
    retry_after_seconds: Option<u64>,
    message: Option<&str>,
    time: u64,
) -> Result<()> {
    let mut db = open_db_at(root)?;
    let key = observation_key("local", agent, None);
    let existing = get(db.connection(), "quota_observations", &key)?
        .and_then(|b| serde_json::from_slice::<QuotaObservation>(&b).ok());
    let known_account = canonical_account(db.connection(), "local", agent);
    let account = known_account
        .clone()
        .unwrap_or_else(|| digest(format!("local-stream:{agent}").as_bytes()));
    let resets_at = retry_after_seconds
        .filter(|s| *s > 0)
        .map(|s| time.saturating_add(s))
        .unwrap_or(0);
    let exhausted_until = (resets_at > time).then_some(resets_at);

    let mut windows = existing
        .as_ref()
        .map(|e| e.windows.clone())
        .unwrap_or_default();
    if windows.is_empty() {
        windows.push(Window {
            id: format!("{agent}/exhausted"),
            remaining: 0.0,
            resets_at,
            duration_minutes: None,
            label: Some("额度已耗尽".into()),
        });
    } else if let Some(target) = windows
        .iter_mut()
        .min_by(|a, b| a.remaining.total_cmp(&b.remaining))
    {
        target.remaining = 0.0;
        if resets_at > time && target.resets_at <= time {
            target.resets_at = resets_at;
        }
    }

    let obs = QuotaObservation {
        machine: "local".into(),
        agent: agent.into(),
        model: None,
        account: account.clone(),
        plan: existing.and_then(|e| e.plan),
        windows: windows.clone(),
        checked_at: time,
        source: "exhaustion_event".into(),
        exhausted_until,
        message: message.map(str::to_owned),
    };
    db.transaction(|tx| put(tx, "quota_observations", &key, &serde_json::to_vec(&obs)?, 0))?;

    if resets_at > time {
        let stop_windows: Vec<Window> = windows
            .into_iter()
            .filter(|w| w.resets_at > time)
            .collect();
        if !stop_windows.is_empty() {
            let probe = Probe {
                machine: "local".into(),
                cwd: root.to_path_buf(),
                agent: agent.into(),
                checked_at: time,
                installed: true,
                version: None,
                quota: Some(Quota {
                    account: known_account.unwrap_or(account),
                    windows: stop_windows,
                }),
                resource_scope: None,
                pool_evidence: None,
                active: 0,
                supervision: false,
                load_per_cpu: None,
                memory_available_percent: None,
                model: None,
                probe_ms: 0,
                reason: None,
            };
            let _ = record_control_stops(&mut db, &[probe], time);
        }
    }
    Ok(())
}

pub(crate) fn record_passive_turn_activity(agent: &str, tokens: u64) {
    let _ = record_passive_turn_activity_at(&texo_proto::paths::root(), agent, tokens, now());
}

pub(crate) fn record_passive_turn_activity_at(
    root: &Path,
    agent: &str,
    tokens: u64,
    time: u64,
) -> Result<()> {
    let mut db = open_db_at(root)?;
    let key = agent_key("local", agent);
    let existing = get(db.connection(), "quota_ledger", &key)?
        .and_then(|b| serde_json::from_slice::<QuotaLedger>(&b).ok());
    let next = match existing {
        Some(mut ledger)
            if ledger.window_started_at > 0
                && time.saturating_sub(ledger.window_started_at) < LEDGER_WINDOW_SECS =>
        {
            ledger.turns = ledger.turns.saturating_add(1);
            ledger.tokens = ledger.tokens.saturating_add(tokens);
            ledger.last_activity_at = ledger.last_activity_at.max(time);
            ledger
        }
        _ => QuotaLedger {
            machine: "local".into(),
            agent: agent.into(),
            window_started_at: time,
            turns: 1,
            tokens,
            last_activity_at: time,
        },
    };
    db.transaction(|tx| put(tx, "quota_ledger", &key, &serde_json::to_vec(&next)?, 0))
}

fn latest_observation(
    conn: &texo_storage::rusqlite::Connection,
    machine: &str,
    agent: &str,
) -> Option<QuotaObservation> {
    if let Ok(Some(bytes)) = get(conn, "quota_observations", &observation_key(machine, agent, None))
        && let Ok(obs) = serde_json::from_slice::<QuotaObservation>(&bytes)
    {
        return Some(obs);
    }
    rows(conn, "quota_observations")
        .ok()?
        .into_iter()
        .filter_map(|(_, bytes)| serde_json::from_slice::<QuotaObservation>(&bytes).ok())
        .filter(|obs| obs.machine == machine && obs.agent == agent)
        .max_by_key(|obs| obs.checked_at)
}

pub(crate) fn cached_probe_for(
    conn: &texo_storage::rusqlite::Connection,
    machine: &str,
    agent: &str,
    cwd: &Path,
    model: Option<&str>,
) -> Option<Probe> {
    let exact_key = if agent == "codex" && model.is_none() {
        digest(format!("{}:{}", machine, cwd.display()).as_bytes())
    } else {
        digest(format!("{agent}:{machine}:{}:{model:?}", cwd.display()).as_bytes())
    };
    if let Ok(Some(bytes)) = get(conn, "resources", &exact_key)
        && let Ok(probe) = serde_json::from_slice::<Probe>(&bytes)
    {
        return Some(probe);
    }
    rows(conn, "resources")
        .ok()?
        .into_iter()
        .filter_map(|(_, bytes)| serde_json::from_slice::<Probe>(&bytes).ok())
        .filter(|p| p.machine == machine && p.agent == agent && p.model.as_deref() == model)
        .max_by_key(|p| p.checked_at)
}

pub(crate) fn smart_probe_decision(
    conn: &texo_storage::rusqlite::Connection,
    machine: &str,
    agent: &str,
    time: u64,
    force: bool,
) -> SmartProbeDecision {
    if force {
        return SmartProbeDecision::Probe;
    }
    let state = get(conn, "quota_probe_state", &agent_key(machine, agent))
        .ok()
        .flatten()
        .and_then(|b| serde_json::from_slice::<ProbeState>(&b).ok());
    if let Some(state) = &state {
        if state.circuit_open_reason.is_some() {
            return SmartProbeDecision::Skip("circuit_open");
        }
        if state.backoff_until > time {
            return SmartProbeDecision::Skip("backoff");
        }
    }
    let Some(obs) = latest_observation(conn, machine, agent) else {
        return SmartProbeDecision::Probe;
    };
    if obs.windows.is_empty() {
        return SmartProbeDecision::Probe;
    }
    if obs
        .windows
        .iter()
        .any(|w| w.resets_at > 0 && w.resets_at <= time)
    {
        return SmartProbeDecision::Probe;
    }
    let ledger = get(conn, "quota_ledger", &agent_key(machine, agent))
        .ok()
        .flatten()
        .and_then(|b| serde_json::from_slice::<QuotaLedger>(&b).ok());
    let had_activity = ledger
        .as_ref()
        .is_some_and(|l| l.last_activity_at > obs.checked_at);
    if !had_activity {
        if time.saturating_sub(obs.checked_at) <= IDLE_RETENTION_SECS
            && obs.exhausted_until.is_none_or(|t| t > time)
        {
            return SmartProbeDecision::Skip("idle_unchanged");
        }
        return SmartProbeDecision::Probe;
    }
    if agent == "claude" && time.saturating_sub(obs.checked_at) < CLAUDE_ACTIVITY_COOLDOWN_SECS {
        return SmartProbeDecision::Skip("claude_cooldown");
    }
    SmartProbeDecision::Probe
}

fn is_auth_or_tos_error(reason: &str) -> bool {
    let lower = reason.to_ascii_lowercase();
    lower.contains("403")
        || lower.contains("forbidden")
        || lower.contains("terms of service")
        || lower.contains("not signed in")
        || lower.contains("unauthorized")
}

pub(crate) fn record_probe_outcome(
    tx: &texo_storage::rusqlite::Transaction<'_>,
    machine: &str,
    agent: &str,
    installed: bool,
    has_quota: bool,
    error_reason: Option<&str>,
    time: u64,
) -> Result<()> {
    let key = agent_key(machine, agent);
    let mut state = get(tx, "quota_probe_state", &key)?
        .and_then(|b| serde_json::from_slice::<ProbeState>(&b).ok())
        .unwrap_or_else(|| ProbeState {
            machine: machine.into(),
            agent: agent.into(),
            ..Default::default()
        });
    state.last_attempt_at = time;
    if installed && has_quota {
        state.last_success_at = time;
        state.consecutive_failures = 0;
        state.backoff_until = 0;
        state.circuit_open_reason = None;
    } else if !installed {
        state.consecutive_failures = state.consecutive_failures.saturating_add(1);
        state.backoff_until = time.saturating_add(UNINSTALLED_BACKOFF_SECS);
    } else if let Some(reason) = error_reason {
        state.consecutive_failures = state.consecutive_failures.saturating_add(1);
        if is_auth_or_tos_error(reason) {
            state.circuit_open_reason = Some(reason.chars().take(180).collect());
            state.backoff_until = 0;
        } else {
            let shift = (state.consecutive_failures.saturating_sub(1)).min(6);
            let delay = (60_u64.saturating_mul(1_u64 << shift)).min(MAX_BACKOFF_SECS);
            state.backoff_until = time.saturating_add(delay);
        }
    }
    put(tx, "quota_probe_state", &key, &serde_json::to_vec(&state)?, 0)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn passive_rate_limit_and_out_of_order_protection() {
        let dir = tempfile::tempdir().unwrap();
        let t = 1_800_000_000;
        record_passive_rate_limit_at(
            dir.path(),
            "codex",
            &json!({
                "type": "rate_limit",
                "plan": "pro",
                "checked_at": t,
                "windows": [{"id": "codex/primary", "utilization": 0.25, "resets_at": t + 3600}]
            }),
            t,
        )
        .unwrap();
        record_passive_rate_limit_at(
            dir.path(),
            "codex",
            &json!({
                "type": "rate_limit",
                "checked_at": t - 100,
                "windows": [{"id": "codex/primary", "utilization": 0.99, "resets_at": t + 3600}]
            }),
            t,
        )
        .unwrap();

        let db = open_db_at(dir.path()).unwrap();
        let obs = latest_observation(db.connection(), "local", "codex").unwrap();
        assert_eq!(obs.checked_at, t);
        assert_eq!(obs.plan.as_deref(), Some("pro"));
        assert!((obs.windows[0].remaining - 75.0).abs() < 1e-6);
    }

    #[test]
    fn exhaustion_event_records_observation_and_cross_machine_stop() {
        let dir = tempfile::tempdir().unwrap();
        let t = 1_800_000_000;
        record_passive_exhaustion_at(
            dir.path(),
            "antigravity",
            Some(7200),
            Some("Individual quota reached"),
            t,
        )
        .unwrap();
        let db = open_db_at(dir.path()).unwrap();
        let obs = latest_observation(db.connection(), "local", "antigravity").unwrap();
        assert_eq!(obs.source, "exhaustion_event");
        assert_eq!(obs.exhausted_until, Some(t + 7200));
        assert_eq!(obs.windows[0].remaining, 0.0);
        let stops = rows(db.connection(), "control_plane_quota_stops").unwrap();
        assert!(!stops.is_empty());
    }

    #[test]
    fn smart_probe_idle_skip_reset_wakeup_backoff_and_403_circuit_breaker() {
        let dir = tempfile::tempdir().unwrap();
        let t = 1_800_000_000;
        record_passive_rate_limit_at(
            dir.path(),
            "antigravity",
            &json!({
                "type": "rate_limit",
                "checked_at": t,
                "windows": [{"id": "antigravity/gemini-5h", "utilization": 0.2, "resets_at": t + 1000}]
            }),
            t,
        )
        .unwrap();

        {
            let db = open_db_at(dir.path()).unwrap();
            assert_eq!(
                smart_probe_decision(db.connection(), "local", "antigravity", t + 300, false),
                SmartProbeDecision::Skip("idle_unchanged")
            );
            assert_eq!(
                smart_probe_decision(db.connection(), "local", "antigravity", t + 1005, false),
                SmartProbeDecision::Probe
            );
        }

        record_passive_turn_activity_at(dir.path(), "antigravity", 1200, t + 100).unwrap();
        record_passive_turn_activity_at(dir.path(), "antigravity", 800, t + 120).unwrap();
        {
            let mut db = open_db_at(dir.path()).unwrap();
            let ledger: QuotaLedger = serde_json::from_slice(
                &get(db.connection(), "quota_ledger", &agent_key("local", "antigravity"))
                    .unwrap()
                    .unwrap(),
            )
            .unwrap();
            assert_eq!(ledger.turns, 2);
            assert_eq!(ledger.tokens, 2000);
            assert_eq!(
                smart_probe_decision(db.connection(), "local", "antigravity", t + 200, false),
                SmartProbeDecision::Probe
            );

            db.transaction(|tx| {
                record_probe_outcome(tx, "local", "antigravity", true, false, Some("HTTP 429"), t + 200)
            })
            .unwrap();
            assert_eq!(
                smart_probe_decision(db.connection(), "local", "antigravity", t + 210, false),
                SmartProbeDecision::Skip("backoff")
            );

            db.transaction(|tx| {
                record_probe_outcome(
                    tx,
                    "local",
                    "antigravity",
                    true,
                    false,
                    Some("403 Terms of Service"),
                    t + 300,
                )
            })
            .unwrap();
            assert_eq!(
                smart_probe_decision(db.connection(), "local", "antigravity", t + 5000, false),
                SmartProbeDecision::Skip("circuit_open")
            );
            assert_eq!(
                smart_probe_decision(db.connection(), "local", "antigravity", t + 5000, true),
                SmartProbeDecision::Probe
            );
            db.transaction(|tx| record_probe_outcome(tx, "local", "antigravity", true, true, None, t + 5001))
                .unwrap();
            assert_eq!(
                smart_probe_decision(db.connection(), "local", "antigravity", t + 5001, false),
                SmartProbeDecision::Probe
            );
        }
    }

    #[test]
    fn claude_respects_activity_cooldown_and_ledger_rolls_after_five_hours() {
        let dir = tempfile::tempdir().unwrap();
        let t = 1_800_000_000;
        record_passive_rate_limit_at(
            dir.path(),
            "claude",
            &json!({
                "type": "rate_limit",
                "checked_at": t,
                "windows": [{"id": "five_hour", "utilization": 0.1, "resets_at": t + 3600}]
            }),
            t,
        )
        .unwrap();
        record_passive_turn_activity_at(dir.path(), "claude", 500, t + 60).unwrap();
        {
            let db = open_db_at(dir.path()).unwrap();
            assert_eq!(
                smart_probe_decision(db.connection(), "local", "claude", t + 300, false),
                SmartProbeDecision::Skip("claude_cooldown")
            );
            assert_eq!(
                smart_probe_decision(db.connection(), "local", "claude", t + 901, false),
                SmartProbeDecision::Probe
            );
        }

        record_passive_turn_activity_at(dir.path(), "claude", 300, t + 18_500).unwrap();
        let db = open_db_at(dir.path()).unwrap();
        let ledger: QuotaLedger = serde_json::from_slice(
            &get(db.connection(), "quota_ledger", &agent_key("local", "claude"))
                .unwrap()
                .unwrap(),
        )
        .unwrap();
        assert_eq!(ledger.turns, 1);
        assert_eq!(ledger.tokens, 300);
        assert_eq!(ledger.window_started_at, t + 18_500);
    }
}
