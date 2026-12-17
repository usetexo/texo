//! Shared sync scheduling, single-flight coalescing, retry backoff, checkpoint eligibility,
//! and replica phase planning.
//!
//! Shared across Android (`libtexo_engine.so`), Desktop Engine (`texo-broker`), and CLI
//! so sync cadence, backoff, 412 conflict handling, and checkpoint thresholds stay identical.

use anyhow::{Context, Result};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

pub const PRESENCE_TICK_MS: u64 = 15_000;
pub const REPLICA_TICK_MS: u64 = 30_000;
pub const EDIT_DEBOUNCE_MS: u64 = 2_000;
pub const FOREGROUND_RESUME_PULL_MS: u64 = 60_000;
pub const TRANSPORT_RETRY_DELAYS_MS: &[u64] = &[800, 2_500];
pub const MAX_412_RETRIES: u32 = 4;
pub const PUSH_BATCH_MAX_EVENTS: usize = 200;
pub const PUSH_BATCH_MAX_BYTES: usize = 4 * 1024 * 1024;
pub const RECONCILE_KEY_CHUNK: usize = 200;
pub const CHECKPOINT_DROP_THRESHOLD: usize = 128;
pub const CHECKPOINT_EVENT_SLACK: u64 = 2_048;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RefreshDecision {
    /// Join the already running refresh for the same account; upgrade to manual if requested.
    Join { upgrade_manual: bool },
    /// Cancel any prior in-flight refresh (different account or finished) and start a new one.
    StartNew { cancel_previous: bool },
}

/// Single-flight account refresh coalescer (mirrors `AccountRefreshTasks.kt` & `SyncCoordinator.swift`).
pub fn plan_refresh_launch(
    active_running: bool,
    same_account: bool,
    manual: bool,
) -> RefreshDecision {
    if active_running && same_account {
        RefreshDecision::Join {
            upgrade_manual: manual,
        }
    } else {
        RefreshDecision::StartNew {
            cancel_previous: active_running,
        }
    }
}

/// Foreground periodic tick decision (mirrors `MainActivity.kt` 15s presence / 30s replica loop).
pub fn plan_foreground_tick(round: u64, version: i64, loading: bool) -> Value {
    let refresh_presence = true;
    let refresh_replica = if version == 0 && !loading {
        true
    } else {
        round % 2 == 0
    };
    let background = !(version == 0 && !loading);
    json!({
        "refreshPresence": refresh_presence,
        "refreshReplica": refresh_replica,
        "background": background,
        "nextDelayMs": PRESENCE_TICK_MS,
    })
}

/// Decide whether a failed HTTP transport call or 412 epoch conflict should be retried.
pub fn retry_policy(attempt: u32, status_code: Option<u16>, is_io_error: bool) -> Value {
    if status_code == Some(412) {
        let should_retry = attempt + 1 < MAX_412_RETRIES;
        return json!({
            "retry": should_retry,
            "delayMs": 0,
            "maxAttempts": MAX_412_RETRIES,
        });
    }
    if is_io_error {
        if let Some(&delay_ms) = TRANSPORT_RETRY_DELAYS_MS.get(attempt as usize) {
            return json!({
                "retry": true,
                "delayMs": delay_ms,
                "maxAttempts": TRANSPORT_RETRY_DELAYS_MS.len() + 1,
            });
        }
    }
    json!({
        "retry": false,
        "delayMs": 0,
        "maxAttempts": TRANSPORT_RETRY_DELAYS_MS.len() + 1,
    })
}

/// Unified v3 checkpoint eligibility check (identical across Android, Mac, and Engine).
pub fn should_checkpoint(
    checkpoints_supported: bool,
    force: bool,
    epoch: i64,
    pending_count: usize,
    has_conflicting_heads: bool,
    drop_count: usize,
    remote_events: u64,
    remote_keys: u64,
) -> bool {
    if !checkpoints_supported || !(force || epoch > 1) {
        return false;
    }
    if pending_count > 0 || has_conflicting_heads {
        return false;
    }
    force
        || drop_count >= CHECKPOINT_DROP_THRESHOLD
        || remote_events > remote_keys.saturating_mul(2).saturating_add(CHECKPOINT_EVENT_SLACK)
}

/// Compute the exact prefix length of `pending_box_lengths` that fits inside one `/v2/replica/push` batch
/// (`<= 200` events and `<= 4 MiB`, always taking at least 1 event if non-empty).
pub fn select_push_batch_count(pending_box_lengths: &[usize]) -> usize {
    let mut count = 0usize;
    let mut bytes = 0usize;
    for &len in pending_box_lengths.iter().take(PUSH_BATCH_MAX_EVENTS) {
        if count > 0 && bytes.saturating_add(len) > PUSH_BATCH_MAX_BYTES {
            break;
        }
        bytes = bytes.saturating_add(len);
        count += 1;
    }
    count
}

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ReplicaSyncPhaseInput {
    pub local_epoch: i64,
    pub remote_epoch: i64,
    pub initialized: bool,
    pub local_entry_count: usize,
    pub missing_key_count: usize,
    pub pending_count: usize,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ReplicaSyncPhasePlan {
    pub needs_rebase: bool,
    pub needs_reconcile: bool,
    pub needs_missing_repair: bool,
    pub reconcile_chunk_size: usize,
    pub push_max_events: usize,
    pub push_max_bytes: usize,
}

pub fn plan_replica_sync(input: &ReplicaSyncPhaseInput) -> ReplicaSyncPhasePlan {
    let needs_rebase = input.local_epoch != input.remote_epoch;
    let needs_reconcile = !needs_rebase && !input.initialized && input.local_entry_count > 0;
    let needs_missing_repair = !needs_rebase && input.missing_key_count > 0;
    ReplicaSyncPhasePlan {
        needs_rebase,
        needs_reconcile,
        needs_missing_repair,
        reconcile_chunk_size: RECONCILE_KEY_CHUNK,
        push_max_events: PUSH_BATCH_MAX_EVENTS,
        push_max_bytes: PUSH_BATCH_MAX_BYTES,
    }
}

/// JSON-RPC dispatcher invoked by `texo_layout::dispatch`.
pub fn dispatch(method: &str, input: &Value) -> Result<Option<Value>> {
    let out = match method {
        "sync_refresh_plan" => {
            let active_running = input["activeRunning"].as_bool().unwrap_or(false);
            let same_account = input["sameAccount"].as_bool().unwrap_or(false);
            let manual = input["manual"].as_bool().unwrap_or(false);
            serde_json::to_value(plan_refresh_launch(active_running, same_account, manual))?
        }
        "sync_foreground_tick" => {
            let round = input["round"].as_u64().unwrap_or(0);
            let version = input["vaultVersion"].as_i64().context("missing vaultVersion")?;
            let loading = input["loading"].as_bool().unwrap_or(false);
            plan_foreground_tick(round, version, loading)
        }
        "sync_retry_policy" => {
            let attempt = input["attempt"].as_u64().unwrap_or(0) as u32;
            let status_code = input["statusCode"].as_u64().map(|v| v as u16);
            let is_io_error = input["isIoError"].as_bool().unwrap_or(false);
            retry_policy(attempt, status_code, is_io_error)
        }
        "sync_checkpoint_policy" => {
            let eligible = should_checkpoint(
                input["checkpointsSupported"].as_bool().unwrap_or(false),
                input["force"].as_bool().unwrap_or(false),
                input["epoch"].as_i64().unwrap_or(1),
                input["pendingCount"].as_u64().unwrap_or(0) as usize,
                input["hasConflictingHeads"].as_bool().unwrap_or(false),
                input["dropCount"].as_u64().unwrap_or(0) as usize,
                input["remoteEvents"].as_u64().unwrap_or(0),
                input["remoteKeys"].as_u64().unwrap_or(0),
            );
            json!({ "checkpoint": eligible })
        }
        "sync_push_batch_count" => {
            let lengths: Vec<usize> = input["lengths"]
                .as_array()
                .context("missing lengths")?
                .iter()
                .map(|v| v.as_u64().unwrap_or(0) as usize)
                .collect();
            json!({ "count": select_push_batch_count(&lengths) })
        }
        "sync_replica_plan" => {
            let req: ReplicaSyncPhaseInput = serde_json::from_value(input["state"].clone())
                .context("invalid sync_replica_plan state")?;
            serde_json::to_value(plan_replica_sync(&req))?
        }
        _ => return Ok(None),
    };
    Ok(Some(out))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn refresh_coalescer_joins_same_account_and_cancels_different_account() {
        assert_eq!(
            plan_refresh_launch(true, true, false),
            RefreshDecision::Join {
                upgrade_manual: false
            }
        );
        assert_eq!(
            plan_refresh_launch(true, true, true),
            RefreshDecision::Join {
                upgrade_manual: true
            }
        );
        assert_eq!(
            plan_refresh_launch(true, false, false),
            RefreshDecision::StartNew {
                cancel_previous: true
            }
        );
        assert_eq!(
            plan_refresh_launch(false, true, false),
            RefreshDecision::StartNew {
                cancel_previous: false
            }
        );
    }

    #[test]
    fn retry_policy_matches_transport_and_412_budgets() {
        let r0 = retry_policy(0, None, true);
        assert_eq!(r0["retry"], true);
        assert_eq!(r0["delayMs"], 800);
        let r1 = retry_policy(1, None, true);
        assert_eq!(r1["retry"], true);
        assert_eq!(r1["delayMs"], 2500);
        let r2 = retry_policy(2, None, true);
        assert_eq!(r2["retry"], false);

        assert_eq!(retry_policy(2, Some(412), false)["retry"], true);
        assert_eq!(retry_policy(3, Some(412), false)["retry"], false);
        assert_eq!(retry_policy(0, Some(409), false)["retry"], false);
    }

    #[test]
    fn checkpoint_and_push_batch_bounds_are_enforced() {
        assert!(!should_checkpoint(false, true, 2, 0, false, 200, 5000, 10));
        assert!(!should_checkpoint(true, false, 1, 0, false, 200, 5000, 10));
        assert!(should_checkpoint(true, false, 2, 0, false, 128, 100, 50));
        assert!(should_checkpoint(true, false, 2, 0, false, 0, 2150, 50));
        assert!(!should_checkpoint(true, false, 2, 1, false, 200, 5000, 10));
        assert!(!should_checkpoint(true, false, 2, 0, true, 200, 5000, 10));

        assert_eq!(select_push_batch_count(&[]), 0);
        assert_eq!(select_push_batch_count(&[5 * 1024 * 1024, 10]), 1);
        assert_eq!(
            select_push_batch_count(&[2 * 1024 * 1024, 2 * 1024 * 1024, 1]),
            2
        );
        assert_eq!(select_push_batch_count(&vec![10; 250]), 200);
    }
}
