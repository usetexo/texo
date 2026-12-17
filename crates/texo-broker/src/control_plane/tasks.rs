//! Local-first task definitions; cloud-fenced execution and one-shot approvals.
use super::*;
use crate::lease_client::{LeaseClient, LeaseGrant, LeaseTransport};
use sha2::{Digest, Sha256};
use texo_layout::control_plane as cp;

/// Deterministic UUIDv5 creation ID bound to `(task_id, expected_fence)`.
pub(crate) fn dispatch_creation_id(task_id: &str, expected_fence: i64) -> String {
    let digest = Sha256::digest(format!("texo-auto-dispatch\nv1\n{task_id}\n{expected_fence}").as_bytes());
    let mut bytes = [0u8; 16];
    bytes.copy_from_slice(&digest[..16]);
    bytes[6] = (bytes[6] & 0x0f) | 0x50;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    texo_proto::creation::format_id(&bytes)
}

fn is_valid_creation_uuid(id: &str) -> bool {
    texo_proto::creation::Intent {
        request_id: id.to_owned(),
        resource: None,
        workspace: None,
        folder: None,
    }
    .valid()
}

fn valid_policy_name(s: &str) -> bool {
    !s.is_empty()
        && s.len() <= 64
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
}

fn is_local_lease_holder(item: &Value) -> bool {
    item["lease_holder"]
        .as_str()
        .is_some_and(|h| h.starts_with("local:"))
}

fn optional_short_text(args: &Value, key: &str, max_bytes: usize) -> Result<Option<Value>> {
    match args.get(key) {
        None => Ok(None),
        Some(Value::Null) => Ok(Some(Value::Null)),
        Some(Value::String(s)) if !s.trim().is_empty() && s.len() <= max_bytes => {
            Ok(Some(json!(s)))
        }
        Some(_) => Err(fault("invalid", &format!("Invalid {key}"))),
    }
}
fn entity(root: &Path, collection: &str, id: &str) -> Result<Value> {
    let v = cp::get(root, collection, id)?;
    check(!v.is_null(), "missing", "Control-plane item does not exist")?;
    Ok(v)
}
fn state(v: &Value, allowed: &[&str]) -> Result<()> {
    check(
        v["status"].as_str().is_some_and(|s| allowed.contains(&s)),
        "state_conflict",
        "Operation is not allowed in the current state",
    )
}
fn write(
    root: &Path,
    actor: &str,
    collection: &str,
    id: &str,
    fence: i64,
    fields: Value,
) -> Result<Value> {
    check(
        serde_json::to_vec(&fields)?.len() <= cp::MAX_FIELDS_BYTES,
        "invalid",
        "Control-plane fields too large",
    )?;
    let entity=cp::mutate(root, &json!({"actor":actor,"collection":collection,"entity_id":id,"fencing_token":fence,"fields":fields}))?["entity"].clone();
    check(
        entity["fencing_token"] == fence,
        "stale_fence",
        "control plane has a newer fencing token",
    )?;
    Ok(entity)
}
fn definition(args: &Value, creating: bool) -> Result<Value> {
    let mut fields = json!({});
    for k in ["title", "prompt"] {
        if creating || args.get(k).is_some() {
            fields[k] = json!(field(args, k)?);
        }
    }
    if let Some(folder) = args.get("folder").filter(|v| !v.is_null()) {
        let s = folder
            .as_str()
            .filter(|s| !s.trim().is_empty() && s.chars().count() <= 160)
            .ok_or_else(|| fault("invalid", "Folder must be 1 to 160 characters"))?;
        fields["folder"] = json!(s);
    }
    if creating || args.get("priority").is_some() {
        let p = args.get("priority").cloned().unwrap_or(json!(1));
        check(
            p.as_u64().is_some_and(|n| n <= 3),
            "invalid",
            "Priority must be an integer from 0 to 3",
        )?;
        fields["priority"] = p;
    }
    if let Some(c) = args.get("constraints").filter(|v| !v.is_null()) {
        check(c.is_object(), "invalid", "Invalid constraints")?;
        let obj = c.as_object().unwrap();
        for (k, v) in obj {
            check(
                match k.as_str() {
                    "role" | "agent" | "permission" => {
                        v.as_str().is_some_and(|s| !s.trim().is_empty())
                    }
                    "model" => {
                        v.as_str()
                            .is_some_and(|s| !s.trim().is_empty() && s.len() <= 128)
                            && obj
                                .get("agent")
                                .and_then(Value::as_str)
                                .is_some_and(|s| !s.trim().is_empty())
                    }
                    "machine" => v
                        .as_str()
                        .is_some_and(|s| !s.trim().is_empty() && s.len() <= 128),
                    "isolation" => v
                        .as_str()
                        .is_some_and(|s| matches!(s, "cow" | "worktree" | "none")),
                    "cwd" => {
                        v.as_str()
                            .is_some_and(|s| !s.trim().is_empty() && s.starts_with('/') && s.len() <= 1024)
                            && obj
                                .get("machine")
                                .and_then(Value::as_str)
                                .is_some_and(|s| !s.trim().is_empty())
                    }
                    "router_policy" => v.as_str().is_some_and(valid_policy_name),
                    "tags" => v.as_array().is_some_and(|a| {
                        a.iter()
                            .all(|v| v.as_str().is_some_and(|s| !s.trim().is_empty()))
                    }),
                    _ => false,
                },
                "invalid",
                "Invalid constraint field",
            )?;
        }
        fields["constraints"] = c.clone();
    }
    Ok(fields)
}

pub(super) fn query(root: &Path, op: &str, args: &Value) -> Result<Value> {
    let status = args["status"].as_str();
    let workspace = args["workspace"].as_str();
    match op {
        "task.get" => entity(root, "task", field(args, "id")?),
        "task.list" => cp::list(root, "task", status, workspace),
        "approval.list" => cp::list(root, "escalation", status, workspace),
        "task.summary" if status.is_none() && workspace.is_none() => cp::summary(root),
        "task.summary" => {
            let mut out = json!({"queued":0,"running":0,"needs_attention":0,"in_review":0,"done":0,"cancelled":0});
            for item in cp::list(root, "task", status, workspace)?
                .as_array()
                .unwrap()
            {
                if let Some(s) = item["status"].as_str() {
                    out[s] = json!(out[s].as_u64().unwrap_or(0) + 1);
                }
            }
            Ok(out)
        }
        _ => Err(fault("capability_missing", "Unknown task query")),
    }
}

// Serialized by caller. Offline definition/review edits never load credentials.
async fn mutate<T: LeaseTransport>(
    root: &Path,
    actor: &str,
    c: &Command,
    lease: Option<&LeaseClient<T>>,
) -> Result<Value> {
    let a = &c.args;
    for key in ["note", "head"] {
        check(
            a.get(key).is_none_or(|v| v.is_null() || v.is_string()),
            "invalid",
            "Decision note/head must be text",
        )?;
    }
    if c.op == "task.create" {
        let id = hash(c.request_id.as_bytes())[..32].to_owned();
        let intent = hash(serde_json::to_string(a)?.as_bytes());
        let old = cp::get(root, "task", &id)?;
        if !old.is_null() {
            check(
                old["create_intent"] == intent,
                "identity_conflict",
                "Task request already used",
            )?;
            return Ok(old);
        }
        let mut fields = definition(a, true)?;
        let workspace = a["workspace"].as_str().unwrap_or("texo-shared-default");
        check(
            !workspace.trim().is_empty(),
            "invalid",
            "Workspace must not be empty",
        )?;
        fields["workspace"] = json!(workspace);
        fields["scope_id"] = json!(a["scope_id"].as_str().unwrap_or("global"));
        fields["task_id"] = json!(id);
        fields["status"] = json!("queued");
        fields["history_sessions"] = json!([]);
        fields["created_ms"] = json!(now());
        fields["create_intent"] = json!(intent);
        return write(root, actor, "task", &id, 0, fields);
    }
    let id = field(a, "id")?;
    let collection = if c.op == "approval.resolve" {
        "escalation"
    } else {
        "task"
    };
    let item = entity(root, collection, id)?;
    if collection == "task" && item["last_command"]["request_id"] == c.request_id {
        check(
            item["last_command"]["node"] == actor,
            "state_conflict",
            "This request belongs to another execution node",
        )?;
        check(
            item["last_command"]["fingerprint"] == hash(&serde_json::to_vec(c)?),
            "identity_conflict",
            "Task request ID reused for another intent",
        )?;
        if let Some(holder) = item["lease_release_pending"]["holder"].as_str() {
            let lease = lease.ok_or_else(|| {
                fault(
                    "network_required",
                    "Task saved; reconnect to confirm lease release",
                )
            })?;
            let fence = item["lease_release_pending"]["fence"]
                .as_i64()
                .context("release fence")?;
            check(
                lease.release("task_claim", id, holder, fence).await?,
                "lease_conflict",
                "release not confirmed",
            )?;
            return write(
                root,
                actor,
                "task",
                id,
                fence,
                json!({"lease_release_pending":null}),
            );
        }
        return Ok(item);
    }
    check(
        item["lease_release_pending"].is_null(),
        "needs_attention",
        "Confirm pending lease release before changing task state",
    )?;
    let fence = item["fencing_token"].as_i64().unwrap_or(0);
    let mut fields = json!({});
    let online = || {
        lease.ok_or_else(|| {
            fault(
                "network_required",
                "Connect to account sync before claiming or deciding",
            )
        })
    };
    if c.op == "approval.resolve" {
        state(&item, &["open"])?;
        let option_id = field(a, "option_id")?;
        let option = item["options"]
            .as_array()
            .and_then(|v| v.iter().find(|o| o["id"] == option_id))
            .ok_or_else(|| fault("invalid", "Option is not in the synced snapshot"))?;
        let effect = field(option, "effect")?;
        check(
            matches!(
                effect,
                "acknowledge"
                    | "retry_same"
                    | "reroute_next_gen"
                    | "request_changes"
                    | "stop"
                    | "reopen_cycle"
            ),
            "invalid",
            "Unsupported decision effect",
        )?;
        check(
            effect != "reopen_cycle"
                || (a["head"].is_string()
                    && a["note"].as_str().is_some_and(|s| !s.trim().is_empty())),
            "invalid",
            "Reopen requires review head and note",
        )?;
        let preview = json!({"status":"resolved","decision":{"option_id":option_id,"effect":effect,"note":a["note"],"head":a["head"],"decided_by":actor,"decided_ms":i64::MAX,"fencing_token":i64::MAX}});
        check(
            serde_json::to_vec(&preview)?.len() <= cp::MAX_FIELDS_BYTES,
            "invalid",
            "Decision exceeds control-plane payload limit",
        )?;
        let holder = format!(
            "decision:{}",
            hash(format!("{actor}:{}", c.request_id).as_bytes())
        );
        let next = acquired(
            online()?
                .claim("escalation_resolve", id, &holder, 30)
                .await?,
        )?;
        // An expired first consumer may have committed on a replica we have not
        // seen. Never consume a second time merely because its TTL has elapsed.
        check(
            next == 1 && fence == 0,
            "needs_attention",
            "Prior approval lease exists; sync and reconcile its decision",
        )?;
        state(&entity(root, collection, id)?, &["open"])?;
        let decision = json!({"option_id":option_id,"effect":effect,"note":a["note"],"head":a["head"],"decided_by":actor,"decided_ms":now(),"fencing_token":next});
        return write(
            root,
            actor,
            collection,
            id,
            next,
            json!({"status":"resolved","decision":decision}),
        );
    }
    let mut release = None;
    match c.op.as_str() {
        "task.update" => {
            state(&item, &["queued", "needs_attention"])?;
            fields = definition(a, false)?;
        }
        "task.claim" => {
            state(&item, &["queued"])?;
            let runner = field(a, "runner_node")?;
            check(
                runner == actor,
                "identity_conflict",
                "runner must be the calling node",
            )?;
            let session = match a.get("session_id").filter(|v| !v.is_null()) {
                Some(_) => Some(field(a, "session_id")?),
                None => None,
            };
            let creation_id = match a.get("creation_request_id").filter(|v| !v.is_null()) {
                Some(_) => {
                    let id = field(a, "creation_request_id")?;
                    check(is_valid_creation_uuid(id), "invalid", "Invalid creation_request_id")?;
                    Some(id)
                }
                None => None,
            };
            if session.is_none() {
                check(
                    creation_id.is_some(),
                    "invalid",
                    "session_id or creation_request_id is required",
                )?;
            }
            let effective_agent = optional_short_text(a, "effective_agent", 128)?;
            let effective_model = optional_short_text(a, "effective_model", 128)?;
            let isolation_mode = match a.get("isolation_mode").filter(|v| !v.is_null()) {
                Some(v) => {
                    let s = v
                        .as_str()
                        .filter(|s| matches!(*s, "cow" | "worktree" | "none"))
                        .ok_or_else(|| fault("invalid", "Invalid isolation_mode"))?;
                    Some(json!(s))
                }
                None => None,
            };

            let (holder, next) = if let Some(lease) = lease {
                let holder = format!(
                    "task:{}",
                    hash(format!("{actor}:{}", c.request_id).as_bytes())
                );
                let next = acquired(lease.claim("task_claim", id, &holder, 120).await?)?;
                if Some(next) != fence.checked_add(1) {
                    write(
                        root,
                        actor,
                        "task",
                        id,
                        next,
                        json!({"status":"needs_attention","runner_node":item["runner_node"],"session_id":item["session_id"],"lease_holder":null,"attention_reason":"previous_leader_or_runner_lost_lease"}),
                    )?;
                    let _ = lease.release("task_claim", id, &holder, next).await;
                    return Err(fault(
                        "needs_attention",
                        "Lease generation changed; reconcile before executing",
                    ));
                }
                (holder, next)
            } else if a["local_only"] == true {
                let holder = format!(
                    "local:{actor}:{}",
                    hash(c.request_id.as_bytes())
                );
                let next = fence
                    .checked_add(1)
                    .ok_or_else(|| fault("invalid", "fencing_token overflow"))?;
                (holder, next)
            } else {
                return Err(fault(
                    "network_required",
                    "Connect to account sync before claiming or deciding",
                ));
            };

            let current = entity(root, "task", id)?;
            state(&current, &["queued"])?;
            check(
                current["fencing_token"] == fence,
                "state_conflict",
                "Task changed while acquiring lease",
            )?;
            let mut history = current["history_sessions"]
                .as_array()
                .cloned()
                .unwrap_or_default();
            if let Some(session) = session
                && !history.iter().any(|v| v == session)
            {
                history.push(json!(session));
            }
            let mut claim_fields = json!({
                "status": "running",
                "runner_node": runner,
                "session_id": session.map(|s| json!(s)).unwrap_or(Value::Null),
                "lease_holder": holder,
                "history_sessions": history,
                "attention_reason": null,
                "lease_release_pending": null,
                "waiting_reason": null,
                "dispatch_error": null,
            });
            if let Some(cid) = creation_id {
                claim_fields["creation_request_id"] = json!(cid);
            }
            if session.is_none() {
                claim_fields["effective_cwd"] = Value::Null;
                claim_fields["effective_agent"] = effective_agent.unwrap_or(Value::Null);
                claim_fields["effective_model"] = effective_model.unwrap_or(Value::Null);
                claim_fields["isolation_mode"] = isolation_mode.unwrap_or(Value::Null);
            } else {
                if let Some(v) = effective_agent {
                    claim_fields["effective_agent"] = v;
                }
                if let Some(v) = effective_model {
                    claim_fields["effective_model"] = v;
                }
                if let Some(v) = isolation_mode {
                    claim_fields["isolation_mode"] = v;
                }
            }
            return task_write(root, actor, id, next, c, claim_fields);
        }
        "task.bind_session" => {
            state(&item, &["running"])?;
            check(
                item["runner_node"] == actor,
                "identity_conflict",
                "only the execution node may bind this task",
            )?;
            check(
                a["fencing_token"] == fence && fence > 0,
                "lease_conflict",
                "Valid execution fence required",
            )?;
            let session = field(a, "session_id")?;
            let mut history = item["history_sessions"]
                .as_array()
                .cloned()
                .unwrap_or_default();
            if !history.iter().any(|v| v == session) {
                history.push(json!(session));
            }
            fields = json!({
                "session_id": session,
                "history_sessions": history,
            });
            if let Some(v) = optional_short_text(a, "effective_cwd", 1024)? {
                fields["effective_cwd"] = v;
            }
            if let Some(v) = optional_short_text(a, "effective_agent", 128)? {
                fields["effective_agent"] = v;
            }
            if let Some(v) = optional_short_text(a, "effective_model", 128)? {
                fields["effective_model"] = v;
            }
            if let Some(v) = a.get("isolation_mode").filter(|v| !v.is_null()) {
                let s = v
                    .as_str()
                    .filter(|s| matches!(*s, "cow" | "worktree" | "none"))
                    .ok_or_else(|| fault("invalid", "Invalid isolation_mode"))?;
                fields["isolation_mode"] = json!(s);
            }
        }
        "task.set_waiting" => {
            state(&item, &["running"])?;
            check(
                item["runner_node"] == actor,
                "identity_conflict",
                "only the execution node may update waiting state",
            )?;
            check(
                a["fencing_token"] == fence && fence > 0,
                "lease_conflict",
                "Valid execution fence required",
            )?;
            let waiting_reason = match a.get("waiting_reason") {
                None | Some(Value::Null) => Value::Null,
                Some(Value::String(s))
                    if matches!(s.as_str(), "approval_required" | "user_input_required") =>
                {
                    json!(s)
                }
                Some(_) => return Err(fault("invalid", "Invalid waiting_reason")),
            };
            fields = json!({"waiting_reason": waiting_reason});
            if let Some(v) = optional_short_text(a, "dispatch_error", 512)? {
                fields["dispatch_error"] = v;
            }
        }
        "task.complete_review" => {
            state(&item, &["running"])?;
            check(
                item["runner_node"] == actor,
                "identity_conflict",
                "only the execution node may complete this task",
            )?;
            check(
                a["fencing_token"] == fence && fence > 0,
                "lease_conflict",
                "Valid execution fence required",
            )?;
            let holder = field(&item, "lease_holder")?;
            field(a, "summary")?;
            check(
                a["evidence_refs"].is_array(),
                "invalid",
                "Evidence references required",
            )?;
            let local_holder = is_local_lease_holder(&item);
            if !local_holder {
                let renewed = online()?.renew("task_claim", id, holder, fence, 120).await;
                if !matches!(&renewed, Ok(LeaseGrant::Acquired { .. })) {
                    write(
                        root,
                        actor,
                        "task",
                        id,
                        fence,
                        json!({"status":"needs_attention","lease_holder":null,"attention_reason":"previous_leader_or_runner_lost_lease"}),
                    )?;
                    return Err(fault(
                        "needs_attention",
                        "Execution lease could not be confirmed",
                    ));
                }
                let current = entity(root, "task", id)?;
                state(&current, &["running"])?;
                check(
                    current["fencing_token"] == fence,
                    "lease_conflict",
                    "Task fence changed during completion",
                )?;
                release = Some(holder);
            }
            fields = json!({
                "status": "in_review",
                "summary": a["summary"],
                "evidence_refs": a["evidence_refs"],
                "lease_holder": null,
                "waiting_reason": null,
                "dispatch_error": null,
            });
        }
        "task.approve" => {
            state(&item, &["in_review"])?;
            fields = json!({"status":"done","review_note":a["note"]});
        }
        "task.reject" => {
            state(&item, &["in_review", "needs_attention"])?;
            field(a, "note")?;
            // A needs-attention task may still have an active execution lease.
            // Queueing is safe: a new claim remains locked out until it expires.
            fields = json!({"status":"queued","review_note":a["note"],"attention_reason":null,"waiting_reason":null,"dispatch_error":null});
        }
        "task.mark_attention" => {
            state(&item, &["running", "queued"])?;
            fields = json!({
                "status": "needs_attention",
                "attention_reason": field(a, "attention_reason")?,
                "waiting_reason": null,
            });
            if let Some(v) = optional_short_text(a, "dispatch_error", 512)? {
                fields["dispatch_error"] = v;
            }
            if item["status"] == "running" && a["release_lease"] == true {
                if item["runner_node"].is_string() {
                    check(
                        item["runner_node"] == actor,
                        "identity_conflict",
                        "only the execution node may release this lease",
                    )?;
                }
                if let Some(expected) = a.get("fencing_token").filter(|v| !v.is_null()) {
                    check(
                        *expected == fence,
                        "lease_conflict",
                        "Valid execution fence required",
                    )?;
                }
                fields["lease_holder"] = Value::Null;
                if let Some(holder) = item["lease_holder"].as_str()
                    && !holder.starts_with("local:")
                {
                    release = Some(holder);
                }
            }
        }
        "task.cancel" => {
            state(
                &item,
                &["queued", "running", "needs_attention", "in_review"],
            )?;
            fields["status"] = json!("cancelled");
            fields["lease_holder"] = Value::Null;
            fields["waiting_reason"] = Value::Null;
            if let Some(holder) = item["lease_holder"].as_str()
                && !holder.starts_with("local:")
            {
                release = Some(holder);
            }
        }
        _ => return Err(fault("capability_missing", "Unknown task operation")),
    }
    if let Some(holder) = release {
        fields["lease_release_pending"] = json!({"holder":holder,"fence":fence});
    }
    let result = task_write(root, actor, id, fence, c, fields)?;
    if let Some(holder) = release {
        // State is durable first. Release failure cannot restore running/queued
        // or encourage a duplicate execution. Surface the unconfirmed release.
        check(
            online()?.release("task_claim", id, holder, fence).await?,
            "lease_conflict",
            "release not confirmed",
        )?;
        return write(
            root,
            actor,
            "task",
            id,
            fence,
            json!({"lease_release_pending":null}),
        );
    }
    Ok(result)
}

fn task_write(
    root: &Path,
    actor: &str,
    id: &str,
    fence: i64,
    c: &Command,
    mut fields: Value,
) -> Result<Value> {
    fields["last_command"] =
        json!({"request_id":c.request_id,"node":actor,"fingerprint":hash(&serde_json::to_vec(c)?)});
    write(root, actor, "task", id, fence, fields)
}

fn acquired(grant: LeaseGrant) -> Result<i64> {
    match grant {
        LeaseGrant::Acquired { fencing_token, .. } => Ok(fencing_token),
        _ => Err(fault("lease_conflict", "lease held, expired or preempted")),
    }
}
pub(crate) async fn renew_lease(
    root: &Path,
    actor: &str,
    id: &str,
    expected_fence: i64,
) -> Result<bool> {
    let item = cp::get(root, "task", id)?;
    if item["status"] != "running"
        || item["runner_node"] != actor
        || item["fencing_token"] != expected_fence
    {
        return Ok(false);
    }
    let Some(holder) = item["lease_holder"].as_str() else {
        return Ok(false);
    };
    if holder.starts_with("local:") {
        return Ok(true);
    }
    let Some(c) = client(root)? else {
        return Ok(false);
    };
    let grant = c
        .renew("task_claim", id, holder, expected_fence, 120)
        .await?;
    Ok(matches!(grant, LeaseGrant::Acquired { .. }))
}

pub(super) async fn command(root: &Path, actor: &str, c: &Command) -> Result<Value> {
    if c.op == "approval.raise" {
        let id = hash(c.request_id.as_bytes())[..32].to_owned();
        let previous = cp::get(root, "escalation", &id)?;
        if !previous.is_null() {
            return Ok(previous);
        }
        field(&c.args, "title")?;
        let options = c.args["options"]
            .as_array()
            .context("approval options required")?;
        ensure!(
            !options.is_empty() && options.len() <= 16,
            "invalid approval options"
        );
        let mut seen = std::collections::BTreeSet::new();
        for option in options {
            ensure!(
                seen.insert(field(option, "id")?),
                "duplicate approval option"
            );
            field(option, "effect")?;
        }
        let mut fields = c.args.clone();
        fields["status"] = json!("open");
        fields["created_ms"] = json!(now());
        fields["raised_by"] = json!(actor);
        fields.as_object_mut().unwrap().remove("decision");
        return write(root, actor, "escalation", &id, 0, fields);
    }
    let needs_lease = matches!(
        c.op.as_str(),
        "task.claim" | "task.complete_review" | "approval.resolve"
    ) || (c.op == "task.cancel" && {
        let item = cp::get(root, "task", field(&c.args, "id")?)?;
        item["lease_holder"]
            .as_str()
            .is_some_and(|h| !h.starts_with("local:"))
            || item["lease_release_pending"].is_object()
    }) || (c.op == "task.mark_attention"
        && c.args["release_lease"] == true
        && {
            let item = cp::get(root, "task", field(&c.args, "id")?)?;
            item["lease_holder"]
                .as_str()
                .is_some_and(|h| !h.starts_with("local:"))
        });
    let lease = if needs_lease { client(root)? } else { None };
    mutate::<HttpLeaseTransport>(root, actor, c, lease.as_ref()).await
}
#[cfg(test)]
#[path = "tasks_tests.rs"]
mod tests;
