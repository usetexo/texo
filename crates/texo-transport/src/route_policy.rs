//! Shared multi-path connection route selection, active carrier probation,
//! carrier upgrade/retire scheduling, P2P cooldown/STUN rotation, and reconnect backoff.
//!
//! Used by both Android (via `libtexo_engine.so` JSON-RPC) and desktop/CLI (`texo-cli`)
//! so every client executes the exact same routing state machine.

use anyhow::{Context, Result};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

pub const P2P_COOLDOWN_WINDOW_SECONDS: i64 = 120;
pub const DEFAULT_NETWORK_TIMEOUT_MS: u64 = 8_000;
pub const DEFAULT_RELAY_TIMEOUT_MS: u64 = 40_000;
pub const DEFAULT_RELAY_DELAY_MS: u64 = 1_000;
pub const DEFAULT_NETWORK_SETTLE_MS: u64 = 5_000;
pub const DEFAULT_NETWORK_STABLE_RESET_MS: u64 = 60_000;
pub const DEFAULT_DIRECT_PROBATION_MS: u64 = 5_000;
pub const DEFAULT_DIRECT_PROBATION_CONFIRMATIONS: u32 = 3;
pub const DEFAULT_RECONNECT_INITIAL_MS: u64 = 2_000;
pub const DEFAULT_RECONNECT_MAX_MS: u64 = 30_000;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PathKind {
    Relay,
    Direct,
    Network,
}

impl PathKind {
    pub fn rank(self) -> u8 {
        match self {
            Self::Relay => 0,
            Self::Direct => 1,
            Self::Network => 2,
        }
    }
}

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PathCandidate {
    pub id: i64,
    pub kind: PathKind,
    pub confirmed: bool,
    pub confirmations: u32,
    #[serde(default)]
    pub first_confirmed_ms: Option<i64>,
}

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SelectActiveInput {
    pub candidates: Vec<PathCandidate>,
    pub now_ms: i64,
    #[serde(default = "default_probation_ms")]
    pub probation_ms: u64,
    #[serde(default = "default_probation_confirmations")]
    pub min_confirmations: u32,
}

fn default_probation_ms() -> u64 {
    DEFAULT_DIRECT_PROBATION_MS
}

fn default_probation_confirmations() -> u32 {
    DEFAULT_DIRECT_PROBATION_CONFIRMATIONS
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SelectActiveOutput {
    pub selected_id: Option<i64>,
    pub selected_kind: Option<PathKind>,
    pub relay_ready: bool,
}

/// Rank confirmed carriers (`network > direct > relay`), enforcing DIRECT probation
/// (`confirmations >= min_confirmations` and `elapsed >= probation_ms`) whenever a
/// confirmed relay carrier is available. Ties break by newest carrier id.
pub fn select_active_path(input: &SelectActiveInput) -> SelectActiveOutput {
    let relay_ready = input
        .candidates
        .iter()
        .any(|c| c.kind == PathKind::Relay && c.confirmed);

    let best = input
        .candidates
        .iter()
        .filter(|c| {
            if !c.confirmed {
                return false;
            }
            if c.kind != PathKind::Direct || !relay_ready {
                return true;
            }
            let first = c.first_confirmed_ms.unwrap_or(input.now_ms);
            let elapsed = input.now_ms.saturating_sub(first);
            c.confirmations >= input.min_confirmations && elapsed >= input.probation_ms as i64
        })
        .max_by(|a, b| a.kind.rank().cmp(&b.kind.rank()).then_with(|| a.id.cmp(&b.id)));

    SelectActiveOutput {
        selected_id: best.map(|c| c.id),
        selected_kind: best.map(|c| c.kind),
        relay_ready,
    }
}

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CarrierLoopState {
    pub now_ms: i64,
    pub active: Option<PathKind>,
    pub relay_present: bool,
    pub direct_present: bool,
    pub network_present: bool,
    pub allow_network: bool,
    pub allow_relay: bool,
    pub allow_direct: bool,
    pub network_job_active: bool,
    pub relay_job_active: bool,
    pub direct_job_active: bool,
    pub network_next_ms: i64,
    pub relay_next_ms: i64,
    pub direct_next_ms: i64,
    pub network_emergency_backoff_ms: u64,
    pub network_upgrade_backoff_ms: u64,
    pub relay_backoff_ms: u64,
    pub direct_failures: u64,
    pub prev_direct_failures: u64,
    pub network_failures: u64,
    pub prev_network_failures: u64,
    pub network_active_since_ms: Option<i64>,
    pub had_active: bool,
    pub p2p_cooldown_active: bool,
    #[serde(default = "default_network_settle_ms")]
    pub network_settle_ms: u64,
}

fn default_network_settle_ms() -> u64 {
    DEFAULT_NETWORK_SETTLE_MS
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CarrierLoopOutput {
    pub had_active: bool,
    pub network_active_since_ms: Option<i64>,
    pub network_emergency_backoff_ms: u64,
    pub network_upgrade_backoff_ms: u64,
    pub relay_backoff_ms: u64,
    pub network_next_ms: i64,
    pub relay_next_ms: i64,
    pub direct_next_ms: i64,
    pub direct_failures: u64,
    pub network_failures: u64,
    pub retire_relay: bool,
    pub retire_direct: bool,
    pub start_p2p_cooldown: bool,
    pub dial_network: bool,
    pub dial_relay: bool,
    pub dial_direct: bool,
}

/// One deterministic scheduling step for the unified multi-path carrier supervisor.
/// Mirrors `texo-cli/src/relay_client.rs::maintain_unified_paths` and Android `MultipathConnections`.
pub fn step_carrier_loop(state: &CarrierLoopState) -> CarrierLoopOutput {
    let now = state.now_ms;
    let mut had_active = state.had_active;
    let mut network_emergency_backoff = state.network_emergency_backoff_ms;
    let mut network_upgrade_backoff = state.network_upgrade_backoff_ms;
    let mut relay_backoff = state.relay_backoff_ms;
    let mut network_next = state.network_next_ms;
    let mut relay_next = state.relay_next_ms;
    let mut direct_next = state.direct_next_ms;
    let mut direct_failures = state.prev_direct_failures;
    let mut network_failures = state.prev_network_failures;
    let mut network_active_since = state.network_active_since_ms;
    let mut retire_relay = false;
    let mut retire_direct = false;
    let mut start_p2p_cooldown = false;

    if state.active.is_some() {
        had_active = true;
    } else if had_active {
        had_active = false;
        network_emergency_backoff = 250;
        relay_backoff = 1_000;
        network_next = now;
        relay_next = now;
    }

    if state.active == Some(PathKind::Network) {
        let since = network_active_since.get_or_insert(now);
        let settled_ms = now.saturating_sub(*since);
        if settled_ms >= DEFAULT_NETWORK_STABLE_RESET_MS as i64 {
            network_upgrade_backoff = 2_000;
        }
        if settled_ms >= state.network_settle_ms as i64 {
            if state.relay_present {
                retire_relay = true;
            }
            if state.direct_present {
                retire_direct = true;
            }
        }
    } else {
        network_active_since = None;
    }

    if state.direct_failures != direct_failures {
        direct_failures = state.direct_failures;
        start_p2p_cooldown = true;
        direct_next = now.saturating_add(P2P_COOLDOWN_WINDOW_SECONDS * 1_000);
    }

    if state.network_failures != network_failures {
        network_failures = state.network_failures;
        if state.active.is_some() {
            network_next = now.saturating_add(network_upgrade_backoff as i64);
            network_upgrade_backoff = (network_upgrade_backoff.saturating_mul(2)).min(30_000);
        } else {
            network_next = now;
            relay_next = now;
        }
    }

    let dial_network = state.allow_network
        && !state.network_present
        && !state.network_job_active
        && now >= network_next;

    let dial_relay = state.allow_relay
        && !state.network_present
        && !state.relay_present
        && !state.relay_job_active
        && now >= relay_next;

    let dial_direct = state.allow_direct
        && !state.network_present
        && !state.network_job_active
        && !dial_network
        && state.relay_present
        && !state.direct_present
        && !state.direct_job_active
        && now >= direct_next
        && !state.p2p_cooldown_active
        && !start_p2p_cooldown;

    CarrierLoopOutput {
        had_active,
        network_active_since_ms: network_active_since,
        network_emergency_backoff_ms: network_emergency_backoff,
        network_upgrade_backoff_ms: network_upgrade_backoff,
        relay_backoff_ms: relay_backoff,
        network_next_ms: network_next,
        relay_next_ms: relay_next,
        direct_next_ms: direct_next,
        direct_failures,
        network_failures,
        retire_relay,
        retire_direct,
        start_p2p_cooldown,
        dial_network,
        dial_relay,
        dial_direct,
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct BackoffResult {
    pub retry_after_ms: u64,
    pub next_backoff_ms: u64,
}

/// Compute next carrier retry delay and updated backoff ceiling.
pub fn carrier_retry_backoff(
    kind: PathKind,
    has_active: bool,
    current_backoff_ms: u64,
    absent_candidate: bool,
) -> BackoffResult {
    match kind {
        PathKind::Network if absent_candidate => BackoffResult {
            retry_after_ms: if has_active { 2_000 } else { 500 },
            next_backoff_ms: current_backoff_ms,
        },
        PathKind::Network if !has_active => BackoffResult {
            retry_after_ms: current_backoff_ms,
            next_backoff_ms: current_backoff_ms.saturating_mul(2).min(2_000),
        },
        PathKind::Network => BackoffResult {
            retry_after_ms: current_backoff_ms,
            next_backoff_ms: current_backoff_ms.saturating_mul(2).min(30_000),
        },
        PathKind::Relay => BackoffResult {
            retry_after_ms: current_backoff_ms,
            next_backoff_ms: current_backoff_ms.saturating_mul(2).min(10_000),
        },
        PathKind::Direct => BackoffResult {
            retry_after_ms: (P2P_COOLDOWN_WINDOW_SECONDS as u64) * 1_000,
            next_backoff_ms: (P2P_COOLDOWN_WINDOW_SECONDS as u64) * 1_000,
        },
    }
}

/// Per-server reconnect backoff (`ServerConnections`: `2s -> 4s -> ... -> 30s`, reset on manual wake).
pub fn server_reconnect_backoff(current_ms: u64, woken_manually: bool) -> u64 {
    if woken_manually {
        DEFAULT_RECONNECT_INITIAL_MS
    } else {
        current_ms
            .max(DEFAULT_RECONNECT_INITIAL_MS)
            .saturating_mul(2)
            .min(DEFAULT_RECONNECT_MAX_MS)
    }
}

/// Evaluate whether a persisted P2P cooldown timestamp (`until_secs`) is still active at `now_secs`.
/// Rejects timestamps further than `P2P_COOLDOWN_WINDOW_SECONDS` in the future (clock rollback guard).
pub fn p2p_cooldown_is_active(until_secs: i64, now_secs: i64) -> bool {
    until_secs > now_secs && until_secs <= now_secs.saturating_add(P2P_COOLDOWN_WINDOW_SECONDS)
}

/// Compute STUN server list for a sync server URL.
pub fn p2p_stun_servers(server: &str, _prefer_self_host: bool) -> Vec<String> {
    if let Ok(value) = std::env::var("TEXO_P2P_STUN") {
        return value.split(',').map(str::trim).filter(|s| !s.is_empty()).map(String::from).collect();
    }
    let trimmed = server.trim();
    let Some((scheme, without_scheme)) = trimmed.split_once("://") else {
        return Vec::new();
    };
    if scheme.is_empty() || !scheme.chars().all(|c| c.is_ascii_alphanumeric() || matches!(c, '+' | '-' | '.')) {
        return Vec::new();
    }
    let authority = without_scheme.split(['/', '?', '#']).next().unwrap_or("");
    let host_port = authority
        .rsplit_once('@')
        .map(|(_, h)| h)
        .unwrap_or(authority);
    let raw_host = if let Some(rest) = host_port.strip_prefix('[') {
        rest.split(']').next().unwrap_or("")
    } else {
        host_port.split(':').next().unwrap_or("")
    };
    let host = raw_host.trim().to_ascii_lowercase();
    if host.is_empty()
        || host.chars().any(char::is_whitespace)
        || matches!(host.as_str(), "localhost" | "127.0.0.1" | "::1")
    {
        return Vec::new();
    }
    let authority = if host.contains(':') { format!("[{host}]") } else { host };
    vec![format!("stun:{authority}:3478")]
}

/// Account dial plan: race virtual network with hedged relay (or relay-only when forced).
pub fn account_dial_plan(
    relay_only: bool,
    network_available: bool,
    network_timeout_ms: Option<u64>,
    relay_timeout_ms: Option<u64>,
    relay_delay_ms: Option<u64>,
) -> Value {
    let net_timeout = network_timeout_ms.unwrap_or(DEFAULT_NETWORK_TIMEOUT_MS);
    let rel_timeout = relay_timeout_ms.unwrap_or(DEFAULT_RELAY_TIMEOUT_MS);
    let delay = if relay_only || !network_available {
        0
    } else {
        relay_delay_ms.unwrap_or(DEFAULT_RELAY_DELAY_MS)
    };
    json!({
        "attemptNetwork": !relay_only && network_available,
        "attemptRelay": true,
        "relayDelayMs": delay,
        "networkTimeoutMs": net_timeout,
        "relayTimeoutMs": rel_timeout,
    })
}

/// JSON-RPC dispatcher invoked by `texo-layout::dispatch` when `feature = "transport"` is enabled.
pub fn dispatch(method: &str, input: &Value) -> Result<Option<Value>> {
    let out = match method {
        "transport_select_active_path" => {
            let req: SelectActiveInput = serde_json::from_value(input["state"].clone())
                .context("invalid transport_select_active_path state")?;
            serde_json::to_value(select_active_path(&req))?
        }
        "transport_carrier_step" => {
            let req: CarrierLoopState = serde_json::from_value(input["state"].clone())
                .context("invalid transport_carrier_step state")?;
            serde_json::to_value(step_carrier_loop(&req))?
        }
        "transport_carrier_backoff" => {
            let kind: PathKind = serde_json::from_value(input["kind"].clone())
                .context("missing carrier kind")?;
            let has_active = input["hasActive"].as_bool().unwrap_or(false);
            let current = input["currentBackoffMs"].as_u64().unwrap_or(1_000);
            let absent = input["absentCandidate"].as_bool().unwrap_or(false);
            serde_json::to_value(carrier_retry_backoff(kind, has_active, current, absent))?
        }
        "transport_reconnect_backoff" => {
            let current = input["currentMs"]
                .as_u64()
                .unwrap_or(DEFAULT_RECONNECT_INITIAL_MS);
            let woken = input["wokenManually"].as_bool().unwrap_or(false);
            json!({ "nextMs": server_reconnect_backoff(current, woken) })
        }
        "transport_p2p_cooldown_active" => {
            let until_secs = input["untilSecs"].as_i64().context("missing untilSecs")?;
            let now_secs = input["nowSecs"].as_i64().context("missing nowSecs")?;
            json!({
                "active": p2p_cooldown_is_active(until_secs, now_secs),
                "windowSeconds": P2P_COOLDOWN_WINDOW_SECONDS,
            })
        }
        "transport_p2p_stun_servers" => {
            let server = input["server"].as_str().unwrap_or("");
            let prefer_self_host = input["preferSelfHost"].as_bool().unwrap_or(true);
            let servers = p2p_stun_servers(server, prefer_self_host);
            let attempt = input["attempt"].as_u64();
            let selected = attempt.and_then(|a| {
                if servers.is_empty() {
                    None
                } else {
                    Some(servers[(a as usize) % servers.len()].clone())
                }
            });
            json!({
                "servers": servers,
                "selected": selected,
            })
        }
        "transport_account_dial_plan" => account_dial_plan(
            input["relayOnly"].as_bool().unwrap_or(false),
            input["networkAvailable"].as_bool().unwrap_or(true),
            input["networkTimeoutMs"].as_u64(),
            input["relayTimeoutMs"].as_u64(),
            input["relayDelayMs"].as_u64(),
        ),
        _ => return Ok(None),
    };
    Ok(Some(out))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn active_path_enforces_direct_probation_when_relay_is_ready() {
        let candidates = vec![
            PathCandidate {
                id: 1,
                kind: PathKind::Relay,
                confirmed: true,
                confirmations: 1,
                first_confirmed_ms: Some(1_000),
            },
            PathCandidate {
                id: 2,
                kind: PathKind::Direct,
                confirmed: true,
                confirmations: 2,
                first_confirmed_ms: Some(2_000),
            },
        ];
        // Too few confirmations -> stays on Relay.
        let before = select_active_path(&SelectActiveInput {
            candidates: candidates.clone(),
            now_ms: 8_000,
            probation_ms: 5_000,
            min_confirmations: 3,
        });
        assert_eq!(before.selected_id, Some(1));
        assert_eq!(before.selected_kind, Some(PathKind::Relay));

        // 3 confirmations and >= 5s -> promotes Direct.
        let mut promoted_candidates = candidates;
        promoted_candidates[1].confirmations = 3;
        let after = select_active_path(&SelectActiveInput {
            candidates: promoted_candidates.clone(),
            now_ms: 7_000,
            probation_ms: 5_000,
            min_confirmations: 3,
        });
        assert_eq!(after.selected_id, Some(2));
        assert_eq!(after.selected_kind, Some(PathKind::Direct));

        // Network always beats both Direct and Relay once confirmed.
        promoted_candidates.push(PathCandidate {
            id: 3,
            kind: PathKind::Network,
            confirmed: true,
            confirmations: 1,
            first_confirmed_ms: Some(7_000),
        });
        let net = select_active_path(&SelectActiveInput {
            candidates: promoted_candidates,
            now_ms: 7_000,
            probation_ms: 5_000,
            min_confirmations: 3,
        });
        assert_eq!(net.selected_id, Some(3));
        assert_eq!(net.selected_kind, Some(PathKind::Network));
    }

    #[test]
    fn carrier_loop_retires_fallbacks_after_network_settles_and_handles_failures() {
        let base = CarrierLoopState {
            now_ms: 10_000,
            active: Some(PathKind::Network),
            relay_present: true,
            direct_present: true,
            network_present: true,
            allow_network: true,
            allow_relay: true,
            allow_direct: true,
            network_job_active: false,
            relay_job_active: false,
            direct_job_active: false,
            network_next_ms: 0,
            relay_next_ms: 0,
            direct_next_ms: 0,
            network_emergency_backoff_ms: 250,
            network_upgrade_backoff_ms: 8_000,
            relay_backoff_ms: 1_000,
            direct_failures: 0,
            prev_direct_failures: 0,
            network_failures: 0,
            prev_network_failures: 0,
            network_active_since_ms: Some(4_000),
            had_active: true,
            p2p_cooldown_active: false,
            network_settle_ms: 5_000,
        };
        let settled = step_carrier_loop(&base);
        assert!(settled.retire_relay);
        assert!(settled.retire_direct);
        assert!(!settled.dial_network);
        assert!(!settled.dial_relay);
        assert!(!settled.dial_direct);
        assert_eq!(settled.network_upgrade_backoff_ms, 8_000);

        // After 60s stable on Network, upgrade backoff resets to 2s.
        let mut stable = base.clone();
        stable.now_ms = 64_000;
        assert_eq!(step_carrier_loop(&stable).network_upgrade_backoff_ms, 2_000);

        // Direct failure triggers 120s P2P cooldown and blocks immediate P2P redial.
        let mut direct_lost = base;
        direct_lost.active = Some(PathKind::Relay);
        direct_lost.network_present = false;
        direct_lost.direct_present = false;
        direct_lost.direct_failures = 1;
        let out = step_carrier_loop(&direct_lost);
        assert!(out.start_p2p_cooldown);
        assert!(!out.dial_direct);
        assert_eq!(out.direct_next_ms, 10_000 + 120_000);
    }

    #[test]
    fn stun_and_cooldown_match_cross_platform_rules() {
        for preference in [true, false] {
            assert_eq!(p2p_stun_servers("https://sync.example.org:8443/sync", preference), ["stun:sync.example.org:3478"]);
            assert_eq!(p2p_stun_servers("https://[2001:db8::1]/sync", preference), ["stun:[2001:db8::1]:3478"]);
        }
        assert!(p2p_stun_servers("http://127.0.0.1:8080", true).is_empty());
        assert!(p2p_stun_servers("not a url", true).is_empty());
        assert!(p2p_cooldown_is_active(1_060, 1_000));
        assert!(!p2p_cooldown_is_active(1_000, 1_000));
        assert!(!p2p_cooldown_is_active(1_200, 1_000));
    }

    #[test]
    fn reconnect_backoff_doubles_and_resets_on_manual_wake() {
        assert_eq!(server_reconnect_backoff(2_000, false), 4_000);
        assert_eq!(server_reconnect_backoff(16_000, false), 30_000);
        assert_eq!(server_reconnect_backoff(30_000, true), 2_000);
    }
}
