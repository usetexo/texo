//! Active/standby coordination. No session creation lives in this module.
use super::*;
use crate::lease_client::{LeaseClient, LeaseGrant, LeaseTransport};
use serde::{Deserialize, Serialize};
use texo_layout::control_plane as cp;

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(tag = "role", rename_all = "snake_case")]
pub enum HaRole {
    Leader {
        fencing_token: i64,
        expires_at: i64,
    },
    Standby {
        leader_node: Option<String>,
        fencing_token: i64,
        expires_at: i64,
    },
    LocalOnly,
}
impl HaRole {
    pub fn can_dispatch(&self) -> bool {
        matches!(self, Self::Leader { .. } | Self::LocalOnly)
    }
}
fn scope_key(id: &str) -> String {
    format!("scope:{id}")
}
fn candidate_key(id: &str, node: &str) -> String {
    format!("candidate:{id}:{node}")
}
fn checkpoint_key(id: &str) -> String {
    format!("checkpoint:{id}")
}
fn write(
    root: &Path,
    collection: &str,
    id: &str,
    node: &str,
    fence: i64,
    fields: Value,
) -> Result<Value> {
    let r = cp::mutate(
        root,
        &json!({"collection":collection,"entity_id":id,"actor":node,"fencing_token":fence,"fields":fields}),
    )?;
    check(
        r["entity"]["fencing_token"] == fence,
        "stale_fence",
        "control plane has a newer fencing token",
    )?;
    Ok(r["entity"].clone())
}
/// Cross-process serialization is local only; cloud leases remain the authority.
async fn local_lock(root: &Path) -> Result<std::fs::File> {
    let dir = texo_layout::host::host_dir(root);
    tokio::task::spawn_blocking(move || -> Result<std::fs::File> {
        std::fs::create_dir_all(&dir)?;
        let f = std::fs::OpenOptions::new()
            .create(true)
            .truncate(false)
            .read(true)
            .write(true)
            .open(dir.join("ha.lock"))?;
        rustix::fs::flock(&f, rustix::fs::FlockOperation::LockExclusive)?;
        Ok(f)
    })
    .await?
}
fn standby(v: &Value) -> HaRole {
    HaRole::Standby {
        leader_node: v["leader_node"].as_str().map(str::to_owned),
        fencing_token: v["fencing_token"].as_i64().unwrap_or(0),
        expires_at: v["lease_expires_ms"].as_i64().unwrap_or(0) / 1000,
    }
}

pub async fn ha_tick<T: LeaseTransport>(
    root: &Path,
    client: Option<&LeaseClient<T>>,
    scope_id: &str,
    node_id: &str,
    ttl_secs: i64,
) -> Result<HaRole> {
    let Some(client) = client else {
        return Ok(HaRole::LocalOnly);
    };
    let _lock = local_lock(root).await?;
    let id = scope_key(scope_id);
    let previous = cp::get(root, "ha_state", &id)?;
    let candidate = cp::get(root, "ha_state", &candidate_key(scope_id, node_id))?;
    if candidate["phase"] == "stepped_down" {
        return Ok(standby(&previous));
    }
    let old_fence = previous["fencing_token"].as_i64().unwrap_or(0);
    let started = std::time::Instant::now();
    let grant = if previous["leader_node"] == node_id
        && previous["phase"] == "active"
        && candidate["phase"] != "standby"
        && old_fence > 0
    {
        client
            .renew("ha_leader", scope_id, node_id, old_fence, ttl_secs)
            .await?
    } else {
        client
            .claim("ha_leader", scope_id, node_id, ttl_secs)
            .await?
    };
    match grant {
        LeaseGrant::Acquired {
            fencing_token,
            expires_at,
            server_time,
        } => {
            check(
                fencing_token >= old_fence,
                "stale_fence",
                "cloud lease is older than the control plane",
            )?;
            // Always reconcile, including a restart/partial previous reconciliation or late sync.
            // Never compare a task_claim token with a ha_leader token.
            reconcile_lost_runners(
                root,
                client,
                scope_id,
                node_id,
                fencing_token,
                server_time,
                ttl_secs,
            )
            .await?;
            // A large reconciliation may outlive its grant. Revalidate before dispatch.
            let expires_at = if started.elapsed().as_secs() >= (ttl_secs as u64).saturating_sub(10)
            {
                match client
                    .renew("ha_leader", scope_id, node_id, fencing_token, ttl_secs)
                    .await?
                {
                    LeaseGrant::Acquired { expires_at, .. } => expires_at,
                    LeaseGrant::ExpiredOrPreempted {
                        holder_id,
                        fencing_token,
                        expires_at,
                        ..
                    } => {
                        write(
                            root,
                            "ha_state",
                            &candidate_key(scope_id, node_id),
                            node_id,
                            0,
                            json!({"phase":"standby"}),
                        )?;
                        return Ok(HaRole::Standby {
                            leader_node: holder_id,
                            fencing_token,
                            expires_at,
                        });
                    }
                    _ => return Err(fault("lease_lost", "leadership could not be confirmed")),
                }
            } else {
                expires_at
            };
            write(
                root,
                "ha_state",
                &id,
                node_id,
                fencing_token,
                json!({"leader_node":node_id,"lease_expires_ms":expires_at*1000,"phase":"active"}),
            )?;
            if candidate["phase"] != "leader" {
                write(
                    root,
                    "ha_state",
                    &candidate_key(scope_id, node_id),
                    node_id,
                    0,
                    json!({"phase":"leader"}),
                )?;
            }
            Ok(HaRole::Leader {
                fencing_token,
                expires_at,
            })
        }
        LeaseGrant::HeldByOther {
            holder_id,
            fencing_token,
            expires_at,
            ..
        } => Ok(HaRole::Standby {
            leader_node: Some(holder_id),
            fencing_token,
            expires_at,
        }),
        LeaseGrant::ExpiredOrPreempted {
            holder_id,
            fencing_token,
            expires_at,
            ..
        } => {
            write(
                root,
                "ha_state",
                &candidate_key(scope_id, node_id),
                node_id,
                0,
                json!({"phase":"standby"}),
            )?;
            // Do not re-claim in this tick, and never publish using the rejected fence.
            Ok(HaRole::Standby {
                leader_node: holder_id,
                fencing_token,
                expires_at,
            })
        }
    }
}
async fn reconcile_lost_runners<T: LeaseTransport>(
    root: &Path,
    client: &LeaseClient<T>,
    scope: &str,
    node: &str,
    leader_fence: i64,
    time: i64,
    ttl: i64,
) -> Result<()> {
    for collection in ["task"] {
        let entities = cp::list(root, collection, Some("running"), None)?;
        for target in entities.as_array().context("control plane list")? {
            if target["scope_id"].as_str().is_some_and(|s| s != scope)
                || target["runner_node"].as_str().is_none()
            {
                continue;
            }
            let id = field(target, "entity_id")?;
            let namespace = if collection == "task" {
                "task_claim"
            } else {
                "loop_claim"
            };
            let status = client.status(&[client.key(namespace, id)]).await?;
            if status[0].active {
                continue;
            }
            // Claim the runner's own fence domain before touching protected execution fields.
            let LeaseGrant::Acquired { fencing_token, .. } =
                client.claim(namespace, id, node, ttl).await?
            else {
                continue;
            };
            let result = write(
                root,
                collection,
                id,
                node,
                fencing_token,
                json!({"status":"needs_attention","runner_node":target["runner_node"],"session_id":target["session_id"],"lease_holder":null,"attention_reason":"previous_leader_or_runner_lost_lease","attention_event":{"scope_id":scope,"leader_fencing_token":leader_fence,"observed_server_time":time}}),
            );
            if result.is_ok() {
                // Deterministic durable event entity; also travels through the E2EE outbox.
                write(
                    root,
                    "ha_state",
                    &format!("attention:{collection}:{id}"),
                    node,
                    fencing_token,
                    json!({"phase":"needs_attention","checkpoint":{"target_collection":collection,"target_id":id,"scope_id":scope,"leader_fencing_token":leader_fence,"reason":"previous_leader_or_runner_lost_lease","observed_server_time":time}}),
                )?;
            }
            // No session is restarted or adopted; the operator must reconcile it.
            client.release(namespace, id, node, fencing_token).await?;
            result?;
        }
    }
    Ok(())
}

pub async fn step_down<T: LeaseTransport>(
    root: &Path,
    client: &LeaseClient<T>,
    scope: &str,
    node: &str,
) -> Result<bool> {
    let _lock = local_lock(root).await?;
    let key = scope_key(scope);
    let previous = cp::get(root, "ha_state", &key)?;
    // Save local opt-out first, even if the release result is unknown.
    write(
        root,
        "ha_state",
        &candidate_key(scope, node),
        node,
        0,
        json!({"phase":"stepped_down"}),
    )?;
    if previous["leader_node"] != node {
        return Ok(false);
    }
    let fence = previous["fencing_token"].as_i64().context("leader fence")?;
    let released = client.release("ha_leader", scope, node, fence).await?;
    if released {
        write(
            root,
            "ha_state",
            &key,
            node,
            fence,
            json!({"leader_node":Value::Null,"phase":"standby","lease_expires_ms":0}),
        )?;
    }
    Ok(released)
}

/// Temporarily yield HA leadership when entering idle dormancy so another active
/// node can claim leadership or this node can immediately re-elect on wakeup.
/// Unlike `step_down`, this sets candidate phase to `"standby"`, NOT `"stepped_down"`.
pub(crate) async fn release_idle_leader<T: LeaseTransport>(
    root: &Path,
    client: &LeaseClient<T>,
    scope: &str,
    node: &str,
) -> Result<bool> {
    let _lock = local_lock(root).await?;
    let key = scope_key(scope);
    let previous = cp::get(root, "ha_state", &key)?;
    if previous["leader_node"] != node {
        return Ok(false);
    }
    let fence = previous["fencing_token"].as_i64().context("leader fence")?;
    let released = client.release("ha_leader", scope, node, fence).await?;
    write(
        root,
        "ha_state",
        &candidate_key(scope, node),
        node,
        0,
        json!({"phase":"standby"}),
    )?;
    if released {
        write(
            root,
            "ha_state",
            &key,
            node,
            fence,
            json!({"leader_node":Value::Null,"phase":"standby","lease_expires_ms":0}),
        )?;
    }
    Ok(released)
}

/// Clear `"stepped_down"` opt-out when auto-dispatch is explicitly re-enabled.
pub(crate) async fn resume_candidate(root: &Path, scope: &str, node: &str) -> Result<()> {
    let _lock = local_lock(root).await?;
    let key = candidate_key(scope, node);
    let candidate = cp::get(root, "ha_state", &key)?;
    if candidate["phase"] == "stepped_down" {
        write(
            root,
            "ha_state",
            &key,
            node,
            0,
            json!({"phase":"standby"}),
        )?;
    }
    Ok(())
}

/// A schedule window is a one-shot, even after expiry. Unique attempts defeat same-holder
/// idempotent cloud claims; only the first ever fencing token may dispatch.
/// Covered by ha_tests; not yet wired into scheduling, so it is test-only for now.
#[cfg(test)]
pub async fn claim_schedule_window<T: LeaseTransport>(
    client: &LeaseClient<T>,
    loop_id: &str,
    window_epoch_sec: i64,
    holder_id: &str,
    ttl_secs: i64,
) -> Result<bool> {
    check(window_epoch_sec >= 0, "invalid", "invalid schedule window")?;
    let attempt = format!("{}:{}", hash(holder_id.as_bytes()), uuid());
    Ok(matches!(
        client
            .claim(
                "schedule_window",
                &format!("{loop_id}:{window_epoch_sec}"),
                &attempt,
                ttl_secs
            )
            .await?,
        LeaseGrant::Acquired {
            fencing_token: 1,
            ..
        }
    ))
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct Checkpoint {
    pub goal: String,
    pub completed: Vec<String>,
    pub branch: Option<String>,
    pub commit_sha: Option<String>,
    pub next_steps: Vec<String>,
    pub handoff_ready: bool,
    pub source_node: String,
}
pub fn checkpoint_get(root: &Path, task: &str) -> Result<Value> {
    cp::get(root, "ha_state", &checkpoint_key(task))
}
pub async fn checkpoint_publish<T: LeaseTransport>(
    root: &Path,
    client: &LeaseClient<T>,
    task: &str,
    node: &str,
    checkpoint: Checkpoint,
    release: bool,
) -> Result<Value> {
    check(
        checkpoint.handoff_ready
            && checkpoint.source_node == node
            && !checkpoint.goal.trim().is_empty(),
        "invalid",
        "checkpoint must be ready and belong to this node",
    )?;
    // Validate size before acquiring; a rejected publish must not extend a lease.
    check(
        serde_json::to_vec(&checkpoint)?.len() <= cp::MAX_FIELDS_BYTES - 512,
        "invalid",
        "checkpoint too large",
    )?;
    let _lock = local_lock(root).await?;
    let task_state = cp::get(root, "task", task)?;
    let holder = task_state["lease_holder"].as_str().unwrap_or(node);
    let grant = if task_state.is_null() {
        client.claim("task_claim", task, holder, 60).await?
    } else {
        check(
            task_state["status"] == "running" && task_state["runner_node"] == node,
            "state_conflict",
            "checkpoint publisher must own the running task",
        )?;
        client
            .renew(
                "task_claim",
                task,
                holder,
                task_state["fencing_token"].as_i64().context("task fence")?,
                60,
            )
            .await?
    };
    let LeaseGrant::Acquired {
        fencing_token,
        expires_at,
        ..
    } = grant
    else {
        return Err(fault("lease_held", "task lease belongs to another node"));
    };
    let entity = write(
        root,
        "ha_state",
        &checkpoint_key(task),
        node,
        fencing_token,
        json!({"checkpoint":checkpoint,"leader_node":node,"lease_expires_ms":expires_at*1000,"phase":"handoff_ready"}),
    )?;
    if release {
        check(
            client
                .release("task_claim", task, holder, fencing_token)
                .await?,
            "lease_lost",
            "task lease changed during publish",
        )?;
    }
    Ok(entity)
}
pub async fn checkpoint_resume_remote<T: LeaseTransport>(
    root: &Path,
    client: &LeaseClient<T>,
    task: &str,
    node: &str,
    request_id: &str,
) -> Result<Value> {
    let _lock = local_lock(root).await?;
    let previous = checkpoint_get(root, task)?;
    let mut checkpoint: Checkpoint = serde_json::from_value(previous["checkpoint"].clone())
        .map_err(|_| fault("missing", "checkpoint does not exist"))?;
    let retry = previous["resume_request_id"] == request_id && previous["leader_node"] == node;
    check(
        checkpoint.handoff_ready || retry,
        "handoff_not_ready",
        "checkpoint is not ready for remote handoff",
    )?;
    check(
        checkpoint.source_node != node,
        "invalid",
        "remote resume requires a different source node",
    )?;
    // Bind the successor to the request, so a stale replica on the same node
    // cannot turn a same-holder cloud retry into a second handoff.
    let holder = format!(
        "handoff:{}",
        hash(format!("{node}:{request_id}").as_bytes())
    );
    let LeaseGrant::Acquired {
        fencing_token,
        expires_at,
        ..
    } = client.claim("task_claim", task, &holder, 60).await?
    else {
        return Err(fault("lease_held", "task lease belongs to another node"));
    };
    let previous_fence = previous["fencing_token"]
        .as_i64()
        .context("checkpoint fence")?;
    // A retry may only recover the same receipt while its original lease remains valid.
    check(
        if retry {
            fencing_token == previous_fence
        } else {
            previous_fence.checked_add(1) == Some(fencing_token)
        },
        "stale_fence",
        "remote handoff requires the next task fencing token; sync and reconcile stale checkpoints",
    )?;
    // A confirmed retry recovers the original receipt without another outbox write.
    if retry {
        return Ok(previous);
    }
    checkpoint.handoff_ready = false;
    let mut checkpoint = serde_json::to_value(checkpoint)?;
    checkpoint["resume_lease_holder"] = json!(holder);
    let entity = write(
        root,
        "ha_state",
        &checkpoint_key(task),
        node,
        fencing_token,
        json!({"checkpoint":checkpoint,"leader_node":node,"lease_expires_ms":expires_at*1000,"phase":"resumed","resume_request_id":request_id}),
    )?;
    Ok(entity) // Explicit caller creates a new session using this payload; never automatic replay.
}

#[cfg(test)]
#[path = "ha_tests.rs"]
mod tests;
