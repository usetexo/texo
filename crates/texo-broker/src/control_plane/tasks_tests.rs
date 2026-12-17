use super::*;
use crate::lease_client::tests::Cloud;
fn cmd(op: &str, id: &str, args: Value) -> Command {
    Command {
        v: 1,
        op: op.into(),
        request_id: id.into(),
        args,
    }
}
async fn run(
    root: &Path,
    c: &LeaseClient<Cloud>,
    op: &str,
    id: &str,
    args: Value,
) -> Result<Value> {
    mutate(root, "a", &cmd(op, id, args), Some(c)).await
}
#[tokio::test]
async fn task_lifecycle_claim_conflict_review_retry_history() -> Result<()> {
    let root = tempfile::tempdir()?;
    let cloud = Cloud::default();
    let c = cloud.client();
    let item = run(
        root.path(),
        &c,
        "task.create",
        "create",
        json!({"title":"t","prompt":"p"}),
    )
    .await?;
    let id = field(&item, "entity_id")?;
    assert!(
        mutate::<Cloud>(
            root.path(),
            "a",
            &cmd(
                "task.claim",
                "off",
                json!({"id":id,"runner_node":"a","session_id":"s"})
            ),
            None
        )
        .await
        .is_err()
    );
    let running = run(
        root.path(),
        &c,
        "task.claim",
        "claim",
        json!({"id":id,"runner_node":"a","session_id":"s"}),
    )
    .await?;
    assert_eq!(running["fencing_token"], 1);
    assert_eq!(running["status"], "running");
    assert!(
        mutate(
            root.path(),
            "b",
            &cmd(
                "task.complete_review",
                "foreign",
                json!({"id":id,"fencing_token":1,"summary":"wrong node","evidence_refs":[]})
            ),
            Some(&c)
        )
        .await
        .is_err()
    );
    let complete = cmd(
        "task.complete_review",
        "finish",
        json!({"id":id,"fencing_token":1,"summary":"done","evidence_refs":["test"]}),
    );
    let reviewed = mutate(root.path(), "a", &complete, Some(&c)).await?;
    assert_eq!(reviewed["status"], "in_review");
    assert_eq!(
        mutate(root.path(), "a", &complete, Some(&c)).await?["status"],
        "in_review"
    );
    let rejected = run(
        root.path(),
        &c,
        "task.reject",
        "reject",
        json!({"id":id,"note":"fix"}),
    )
    .await?;
    assert_eq!(rejected["history_sessions"], json!(["s"]));
    let again = run(
        root.path(),
        &c,
        "task.claim",
        "claim2",
        json!({"id":id,"runner_node":"a","session_id":"s2"}),
    )
    .await?;
    assert_eq!(again["fencing_token"], 2);
    assert_eq!(again["history_sessions"], json!(["s", "s2"]));
    assert!(!root.path().join("schedules.sqlite3").exists());
    Ok(())
}
#[tokio::test]
async fn stale_task_replica_cannot_replay_after_expiry() -> Result<()> {
    let a = tempfile::tempdir()?;
    let b = tempfile::tempdir()?;
    let cloud = Cloud::default();
    let c = cloud.client();
    let item = run(
        a.path(),
        &c,
        "task.create",
        "create",
        json!({"title":"t","prompt":"p"}),
    )
    .await?;
    let id = field(&item, "entity_id")?;
    cp::apply_incoming(b.path(), &cp::pending(a.path(), 256)?)?;
    run(
        a.path(),
        &c,
        "task.claim",
        "claim",
        json!({"id":id,"runner_node":"a","session_id":"s"}),
    )
    .await?;
    cloud.advance(120);
    assert!(
        run(
            b.path(),
            &c,
            "task.claim",
            "stale",
            json!({"id":id,"runner_node":"a","session_id":"duplicate"})
        )
        .await
        .is_err()
    );
    assert_eq!(cp::get(b.path(), "task", id)?["status"], "needs_attention");
    Ok(())
}
#[tokio::test]
async fn approval_is_single_use_even_after_ttl_and_replica_lag() -> Result<()> {
    let a = tempfile::tempdir()?;
    let b = tempfile::tempdir()?;
    let cloud = Cloud::default();
    let c = cloud.client();
    let raise = cmd(
        "approval.raise",
        "raise",
        json!({"title":"approve","options":[{"id":"yes","effect":"acknowledge"}]}),
    );
    let item = command(a.path(), "a", &raise).await?;
    let id = field(&item, "entity_id")?;
    cp::apply_incoming(b.path(), &cp::pending(a.path(), 256)?)?;
    assert_eq!(
        run(
            a.path(),
            &c,
            "approval.resolve",
            "resolve",
            json!({"id":id,"option_id":"yes"})
        )
        .await?["status"],
        "resolved"
    );
    cloud.advance(30);
    assert!(
        run(
            b.path(),
            &c,
            "approval.resolve",
            "duplicate",
            json!({"id":id,"option_id":"yes"})
        )
        .await
        .is_err()
    );
    assert_eq!(cp::get(b.path(), "escalation", id)?["status"], "open");
    Ok(())
}
#[tokio::test]
async fn command_receipt_conflict_and_offline_definition() -> Result<()> {
    let root = tempfile::tempdir()?;
    let c = cmd("task.create", "same", json!({"title":"t","prompt":"p"}));
    let a = super::super::command(root.path(), "a", &c).await?;
    assert_eq!(a, super::super::command(root.path(), "a", &c).await?);
    let mut other = c.clone();
    other.args["title"] = json!("changed");
    assert!(
        super::super::command(root.path(), "a", &other)
            .await
            .is_err()
    );
    assert!(!root.path().join("schedules.sqlite3").exists());
    Ok(())
}

struct ReleaseFailure {
    cloud: Cloud,
    fail: std::sync::atomic::AtomicBool,
}
impl LeaseTransport for ReleaseFailure {
    async fn post(&self, op: &str, body: Value) -> crate::lease_client::Result<(u16, Value)> {
        if op == "release" && self.fail.swap(false, std::sync::atomic::Ordering::SeqCst) {
            return Err(crate::lease_client::LeaseError::Transport);
        }
        self.cloud.post(op, body).await
    }
}
#[tokio::test]
async fn completion_release_failure_retries_only_release() -> Result<()> {
    let root = tempfile::tempdir()?;
    let cloud = Cloud::default();
    let c = LeaseClient::new(
        ReleaseFailure {
            cloud: cloud.clone(),
            fail: std::sync::atomic::AtomicBool::new(true),
        },
        vec![7; 32],
    );
    let make = cmd("task.create", "create", json!({"title":"t","prompt":"p"}));
    let item = mutate(root.path(), "a", &make, Some(&c)).await?;
    let id = field(&item, "entity_id")?;
    mutate(
        root.path(),
        "a",
        &cmd(
            "task.claim",
            "claim",
            json!({"id":id,"runner_node":"a","session_id":"s"}),
        ),
        Some(&c),
    )
    .await?;
    let done = cmd(
        "task.complete_review",
        "done",
        json!({"id":id,"fencing_token":1,"summary":"done","evidence_refs":[]}),
    );
    assert!(mutate(root.path(), "a", &done, Some(&c)).await.is_err());
    let saved = cp::get(root.path(), "task", id)?;
    assert_eq!(saved["status"], "in_review");
    assert!(saved["lease_release_pending"].is_object());
    assert!(
        mutate(
            root.path(),
            "a",
            &cmd("task.approve", "approve", json!({"id":id})),
            Some(&c)
        )
        .await
        .is_err()
    );
    let before = cloud.0.lock().unwrap().requests.len();
    assert_eq!(
        mutate(root.path(), "a", &done, Some(&c)).await?["status"],
        "in_review"
    );
    let requests = &cloud.0.lock().unwrap().requests;
    assert_eq!(requests.len(), before + 1);
    assert_eq!(requests.last().unwrap().0, "release");
    Ok(())
}
#[tokio::test]
async fn expired_completion_becomes_attention_without_review() -> Result<()> {
    let root = tempfile::tempdir()?;
    let cloud = Cloud::default();
    let c = cloud.client();
    let item = run(
        root.path(),
        &c,
        "task.create",
        "create",
        json!({"title":"t","prompt":"p"}),
    )
    .await?;
    let id = field(&item, "entity_id")?;
    run(
        root.path(),
        &c,
        "task.claim",
        "claim",
        json!({"id":id,"runner_node":"a","session_id":"s"}),
    )
    .await?;
    cloud.advance(120);
    assert!(
        run(
            root.path(),
            &c,
            "task.complete_review",
            "done",
            json!({"id":id,"fencing_token":1,"summary":"done","evidence_refs":[]})
        )
        .await
        .is_err()
    );
    assert_eq!(
        cp::get(root.path(), "task", id)?["status"],
        "needs_attention"
    );
    assert!(cp::get(root.path(), "task", id)?["lease_holder"].is_null());
    let cancelled = run(root.path(), &c, "task.cancel", "cancel-after-expiry", json!({"id":id})).await?;
    assert_eq!(cancelled["status"], "cancelled");
    assert!(cancelled["lease_release_pending"].is_null());
    Ok(())
}
#[tokio::test]
async fn ha_reconciled_and_generation_gap_attention_tasks_cancel_cleanly_without_lease_leak() -> Result<()> {
    let root = tempfile::tempdir()?;
    let cloud = Cloud::default();
    let c = cloud.client();
    let item = run(
        root.path(),
        &c,
        "task.create",
        "create-ha",
        json!({"title":"t","prompt":"p"}),
    )
    .await?;
    let id = field(&item, "entity_id")?;
    run(
        root.path(),
        &c,
        "task.claim",
        "claim-ha",
        json!({"id":id,"runner_node":"a","session_id":"s"}),
    )
    .await?;
    cloud.advance(120);
    super::ha::ha_tick(root.path(), Some(&c), "global", "b", 60).await?;
    let attention = cp::get(root.path(), "task", id)?;
    assert_eq!(attention["status"], "needs_attention");
    assert!(attention["lease_holder"].is_null());
    let cancelled = run(
        root.path(),
        &c,
        "task.cancel",
        "cancel-ha",
        json!({"id":id}),
    )
    .await?;
    assert_eq!(cancelled["status"], "cancelled");
    assert!(cancelled["lease_release_pending"].is_null());

    // Lease generation gap on claim must release the newly acquired lease and clear lease_holder.
    let gap = run(
        root.path(),
        &c,
        "task.create",
        "create-gap",
        json!({"title":"g","prompt":"p"}),
    )
    .await?;
    let gap_id = field(&gap, "entity_id")?;
    let _ = c.claim("task_claim", gap_id, "other-node", 15).await?;
    cloud.advance(20);
    assert!(
        run(
            root.path(),
            &c,
            "task.claim",
            "claim-gap",
            json!({"id":gap_id,"runner_node":"a","session_id":"s2"}),
        )
        .await
        .is_err()
    );
    let status = c.status(&[c.key("task_claim", gap_id)]).await?;
    assert!(!status[0].active);
    let gap_state = cp::get(root.path(), "task", gap_id)?;
    assert_eq!(gap_state["status"], "needs_attention");
    assert!(gap_state["lease_holder"].is_null());
    let gap_cancelled = run(
        root.path(),
        &c,
        "task.cancel",
        "cancel-gap",
        json!({"id":gap_id}),
    )
    .await?;
    assert_eq!(gap_cancelled["status"], "cancelled");
    assert!(gap_cancelled["lease_release_pending"].is_null());
    Ok(())
}

#[tokio::test]
async fn crash_safe_claim_without_session_then_bind_and_waiting_and_local_only() -> Result<()> {
    let root = tempfile::tempdir()?;
    let cloud = Cloud::default();
    let c = cloud.client();

    // 1. Extended task.create fields & validation.
    assert!(
        run(
            root.path(),
            &c,
            "task.create",
            "bad-cwd",
            json!({"title":"t","prompt":"p","constraints":{"cwd":"/tmp/no-machine"}}),
        )
        .await
        .is_err()
    );
    assert!(
        run(
            root.path(),
            &c,
            "task.create",
            "bad-model",
            json!({"title":"t","prompt":"p","constraints":{"model":"gpt-5"}}),
        )
        .await
        .is_err()
    );
    let created = run(
        root.path(),
        &c,
        "task.create",
        "auto-1",
        json!({
            "title": "Auto task",
            "prompt": "Fix bug",
            "folder": "fld-1",
            "constraints": {
                "agent": "codex",
                "model": "gpt-5",
                "isolation": "cow",
                "router_policy": "default"
            }
        }),
    )
    .await?;
    let id = field(&created, "entity_id")?;
    assert_eq!(created["folder"], "fld-1");

    // 2. Claim with null session_id + deterministic creation_request_id.
    let cid = super::dispatch_creation_id(id, 1);
    let claimed = run(
        root.path(),
        &c,
        "task.claim",
        "claim-auto",
        json!({
            "id": id,
            "runner_node": "a",
            "creation_request_id": cid,
            "effective_agent": "codex",
            "effective_model": "gpt-5",
            "isolation_mode": "cow"
        }),
    )
    .await?;
    assert_eq!(claimed["status"], "running");
    assert!(claimed["session_id"].is_null());
    assert_eq!(claimed["creation_request_id"], cid);
    assert_eq!(claimed["fencing_token"], 1);

    // 3. Bind real session_id idempotently under fencing token 1.
    let bound = run(
        root.path(),
        &c,
        "task.bind_session",
        "bind-1",
        json!({
            "id": id,
            "fencing_token": 1,
            "session_id": "sess-1",
            "effective_cwd": "/tmp/sandbox/s1"
        }),
    )
    .await?;
    assert_eq!(bound["session_id"], "sess-1");
    assert_eq!(bound["history_sessions"], json!(["sess-1"]));
    assert_eq!(bound["effective_cwd"], "/tmp/sandbox/s1");

    // 4. Waiting state keeps running and lease alive.
    let waiting = run(
        root.path(),
        &c,
        "task.set_waiting",
        "wait-1",
        json!({"id": id, "fencing_token": 1, "waiting_reason": "approval_required"}),
    )
    .await?;
    assert_eq!(waiting["status"], "running");
    assert_eq!(waiting["waiting_reason"], "approval_required");

    // 5. Mark attention with lease release clears holder and releases cloud lease.
    let attention = run(
        root.path(),
        &c,
        "task.mark_attention",
        "att-1",
        json!({
            "id": id,
            "attention_reason": "session_exited_before_completion",
            "dispatch_error": "exited 1",
            "fencing_token": 1,
            "release_lease": true
        }),
    )
    .await?;
    assert_eq!(attention["status"], "needs_attention");
    assert!(attention["lease_holder"].is_null());
    assert!(attention["waiting_reason"].is_null());
    let status = c.status(&[c.key("task_claim", id)]).await?;
    assert!(!status[0].active);

    // 6. LocalOnly mode (lease == None, local_only == true) claims, completes, and cancels cleanly.
    let local_root = tempfile::tempdir()?;
    let local_task = mutate::<Cloud>(
        local_root.path(),
        "local-node",
        &cmd("task.create", "lc-create", json!({"title":"l","prompt":"p"})),
        None,
    )
    .await?;
    let lid = field(&local_task, "entity_id")?;
    let lcid = super::dispatch_creation_id(lid, 1);
    let lclaim = mutate::<Cloud>(
        local_root.path(),
        "local-node",
        &cmd(
            "task.claim",
            "lc-claim",
            json!({"id":lid,"runner_node":"local-node","creation_request_id":lcid,"local_only":true}),
        ),
        None,
    )
    .await?;
    assert_eq!(lclaim["fencing_token"], 1);
    mutate::<Cloud>(
        local_root.path(),
        "local-node",
        &cmd(
            "task.bind_session",
            "lc-bind",
            json!({"id":lid,"fencing_token":1,"session_id":"ls-1"}),
        ),
        None,
    )
    .await?;
    let ldone = mutate::<Cloud>(
        local_root.path(),
        "local-node",
        &cmd(
            "task.complete_review",
            "lc-done",
            json!({"id":lid,"fencing_token":1,"summary":"ok","evidence_refs":["session:ls-1"]}),
        ),
        None,
    )
    .await?;
    assert_eq!(ldone["status"], "in_review");
    mutate::<Cloud>(
        local_root.path(),
        "local-node",
        &cmd("task.reject", "lc-rej", json!({"id":lid,"note":"redo"})),
        None,
    )
    .await?;
    let lclaim2 = mutate::<Cloud>(
        local_root.path(),
        "local-node",
        &cmd(
            "task.claim",
            "lc-claim2",
            json!({"id":lid,"runner_node":"local-node","creation_request_id":super::dispatch_creation_id(lid,2),"local_only":true}),
        ),
        None,
    )
    .await?;
    assert_eq!(lclaim2["fencing_token"], 2);
    let lcancel = mutate::<Cloud>(
        local_root.path(),
        "local-node",
        &cmd("task.cancel", "lc-cancel", json!({"id":lid})),
        None,
    )
    .await?;
    assert_eq!(lcancel["status"], "cancelled");
    Ok(())
}
