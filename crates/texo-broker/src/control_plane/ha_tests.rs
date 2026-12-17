use super::*;
use crate::lease_client::tests::Cloud;
fn fence(role: HaRole) -> i64 {
    match role {
        HaRole::Leader { fencing_token, .. } => fencing_token,
        _ => panic!("expected leader"),
    }
}
fn seed(root: &Path, collection: &str, id: &str, token: i64, fields: Value) {
    write(root, collection, id, "seed", token, fields).unwrap();
}
fn copy_ops(from: &Path, to: &Path) {
    cp::apply_incoming(to, &cp::pending(from, 256).unwrap()).unwrap();
}
fn payload() -> Checkpoint {
    Checkpoint {
        goal: "finish feature".into(),
        completed: vec!["tests".into()],
        branch: Some("main".into()),
        commit_sha: Some("abc".into()),
        next_steps: vec!["review".into()],
        handoff_ready: true,
        source_node: "a".into(),
    }
}
#[tokio::test]
async fn competing_nodes_renew_step_down_and_expiry() {
    let cloud = Cloud::default();
    let client = cloud.client();
    let a = tempfile::tempdir().unwrap();
    let b = tempfile::tempdir().unwrap();
    let (ra, rb) = tokio::join!(
        ha_tick(a.path(), Some(&client), "s", "a", 15),
        ha_tick(b.path(), Some(&client), "s", "b", 15)
    );
    let (leader, standby, node, other) = if ra.as_ref().unwrap().can_dispatch() {
        (a.path(), b.path(), "a", "b")
    } else {
        (b.path(), a.path(), "b", "a")
    };
    assert_ne!(ra.unwrap().can_dispatch(), rb.unwrap().can_dispatch());
    assert_eq!(
        fence(ha_tick(leader, Some(&client), "s", node, 15).await.unwrap()),
        1
    );
    assert!(step_down(leader, &client, "s", node).await.unwrap());
    assert!(
        !ha_tick(leader, Some(&client), "s", node, 15)
            .await
            .unwrap()
            .can_dispatch()
    );
    assert_eq!(
        fence(
            ha_tick(standby, Some(&client), "s", other, 15)
                .await
                .unwrap()
        ),
        2
    );
    cloud.advance(15);
    let c = tempfile::tempdir().unwrap();
    assert_eq!(
        fence(
            ha_tick(c.path(), Some(&client), "s", "c", 15)
                .await
                .unwrap()
        ),
        3
    );
}
#[tokio::test]
async fn rejected_old_leader_is_standby_and_stale_cp_write_cannot_win() {
    let cloud = Cloud::default();
    let client = cloud.client();
    let a = tempfile::tempdir().unwrap();
    let b = tempfile::tempdir().unwrap();
    assert_eq!(
        fence(
            ha_tick(a.path(), Some(&client), "s", "a", 15)
                .await
                .unwrap()
        ),
        1
    );
    cloud.advance(15);
    copy_ops(a.path(), b.path());
    assert_eq!(
        fence(
            ha_tick(b.path(), Some(&client), "s", "b", 15)
                .await
                .unwrap()
        ),
        2
    );
    assert!(
        !ha_tick(a.path(), Some(&client), "s", "a", 15)
            .await
            .unwrap()
            .can_dispatch()
    );
    copy_ops(b.path(), a.path());
    assert!(
        write(
            a.path(),
            "ha_state",
            "scope:s",
            "a",
            1,
            json!({"phase":"active","leader_node":"a"})
        )
        .is_err()
    );
    assert_eq!(
        cp::get(a.path(), "ha_state", "scope:s").unwrap()["leader_node"],
        "b"
    );
}
#[tokio::test]
async fn ban09_lost_tasks_need_attention_without_replay() {
    let cloud = Cloud::default();
    let c = cloud.client();
    let root = tempfile::tempdir().unwrap();
    ha_tick(root.path(), Some(&c), "s", "a", 15).await.unwrap();
    for (collection, ns) in [("task", "task_claim")] {
        c.claim(ns, collection, "a", 15).await.unwrap();
        seed(
            root.path(),
            collection,
            collection,
            1,
            json!({"status":"running","runner_node":"a","scope_id":"s","session_id":"original"}),
        );
    }
    // A live runner and a different scope must not be marked lost.
    c.claim("task_claim", "live", "a", 60).await.unwrap();
    seed(
        root.path(),
        "task",
        "live",
        1,
        json!({"status":"running","runner_node":"a","scope_id":"s"}),
    );
    seed(
        root.path(),
        "task",
        "unrelated",
        1,
        json!({"status":"running","runner_node":"a","scope_id":"other"}),
    );
    cloud.advance(15);
    assert_eq!(
        fence(ha_tick(root.path(), Some(&c), "s", "b", 15).await.unwrap()),
        2
    );
    for collection in ["task"] {
        let e = cp::get(root.path(), collection, collection).unwrap();
        assert_eq!(e["status"], "needs_attention");
        assert_eq!(
            e["attention_reason"],
            "previous_leader_or_runner_lost_lease"
        );
        assert_eq!(e["session_id"], "original");
        assert_eq!(e["fencing_token"], 2);
        assert!(
            !cp::get(
                root.path(),
                "ha_state",
                &format!("attention:{collection}:{collection}")
            )
            .unwrap()
            .is_null()
        );
    }
    assert_eq!(
        cp::get(root.path(), "task", "live").unwrap()["status"],
        "running"
    );
    assert_eq!(
        cp::get(root.path(), "task", "unrelated").unwrap()["status"],
        "running"
    );
    assert!(
        cloud
            .0
            .lock()
            .unwrap()
            .requests
            .iter()
            .all(|(op, _)| matches!(op.as_str(), "claim" | "renew" | "release" | "status"))
    );
    assert!(!root.path().join("sessions").exists());
    assert!(!root.path().join("schedules.sqlite3").exists());
}
#[tokio::test]
async fn schedule_window_concurrent_same_holder_and_expired_retry_are_one_shot() {
    let cloud = Cloud::default();
    let c = cloud.client();
    let (a, b) = tokio::join!(
        claim_schedule_window(&c, "loop", 120, "node", 15),
        claim_schedule_window(&c, "loop", 120, "node", 15)
    );
    assert_eq!(usize::from(a.unwrap()) + usize::from(b.unwrap()), 1);
    assert!(
        !claim_schedule_window(&c, "loop", 120, "other", 15)
            .await
            .unwrap()
    );
    cloud.advance(15);
    assert!(
        !claim_schedule_window(&c, "loop", 120, "other", 15)
            .await
            .unwrap()
    );
    assert!(
        claim_schedule_window(&c, "loop", 135, "other", 15)
            .await
            .unwrap()
    );
}
#[tokio::test]
async fn cross_machine_checkpoint_handoff_and_third_node_rejected() {
    let cloud = Cloud::default();
    let c = cloud.client();
    let a = tempfile::tempdir().unwrap();
    let b = tempfile::tempdir().unwrap();
    let third = tempfile::tempdir().unwrap();
    let published = checkpoint_publish(a.path(), &c, "task", "a", payload(), true)
        .await
        .unwrap();
    assert_eq!(published["fencing_token"], 1);
    copy_ops(a.path(), b.path());
    copy_ops(a.path(), third.path());
    let result = checkpoint_resume_remote(b.path(), &c, "task", "b", "request-b")
        .await
        .unwrap();
    assert_eq!(result["fencing_token"], 2);
    assert_eq!(result["checkpoint"]["goal"], "finish feature");
    assert_eq!(result["checkpoint"]["handoff_ready"], false);
    assert_eq!(result["leader_node"], "b");
    assert!(
        checkpoint_resume_remote(third.path(), &c, "task", "c", "request-c")
            .await
            .is_err()
    );
    assert_eq!(
        checkpoint_resume_remote(b.path(), &c, "task", "b", "request-b")
            .await
            .unwrap()["fencing_token"],
        2
    );
    // Late old publisher cannot put a handoff back into the ready state.
    seed(
        a.path(),
        "ha_state",
        "checkpoint:task",
        1,
        json!({"checkpoint":payload()}),
    );
    copy_ops(a.path(), b.path());
    assert_eq!(
        checkpoint_get(b.path(), "task").unwrap()["checkpoint"]["handoff_ready"],
        false
    );
    cloud.advance(60);
    assert!(
        checkpoint_resume_remote(b.path(), &c, "task", "b", "request-b")
            .await
            .is_err()
    );
}
#[tokio::test]
async fn held_lease_and_not_ready_checkpoint_never_resume() {
    let cloud = Cloud::default();
    let c = cloud.client();
    let root = tempfile::tempdir().unwrap();
    checkpoint_publish(root.path(), &c, "t", "a", payload(), false)
        .await
        .unwrap();
    assert!(
        checkpoint_resume_remote(root.path(), &c, "t", "b", "r")
            .await
            .is_err()
    );
    let mut not_ready = payload();
    not_ready.handoff_ready = false;
    assert!(
        checkpoint_publish(root.path(), &c, "t", "a", not_ready, true)
            .await
            .is_err()
    );
    assert!(
        checkpoint_resume_remote(root.path(), &c, "missing", "b", "r")
            .await
            .is_err()
    );
}
#[tokio::test]
async fn logged_out_local_only_is_lazy_and_cloud_failure_blocks_dispatch() {
    let root = tempfile::tempdir().unwrap();
    assert_eq!(
        ha_tick::<Cloud>(root.path(), None, "s", "a", 60)
            .await
            .unwrap(),
        HaRole::LocalOnly
    );
    assert!(!texo_layout::host::host_dir(root.path()).exists());
    let cloud = Cloud::default();
    let c = cloud.client();
    ha_tick(root.path(), Some(&c), "s", "a", 60).await.unwrap();
    cloud.0.lock().unwrap().fail = true;
    assert!(ha_tick(root.path(), Some(&c), "s", "a", 60).await.is_err());
}

#[tokio::test]
async fn expired_leader_can_reclaim_on_next_tick_and_stale_checkpoint_cannot_replay() {
    let cloud = Cloud::default();
    let c = cloud.client();
    let root = tempfile::tempdir().unwrap();
    ha_tick(root.path(), Some(&c), "s", "a", 15).await.unwrap();
    cloud.advance(15);
    assert!(
        !ha_tick(root.path(), Some(&c), "s", "a", 15)
            .await
            .unwrap()
            .can_dispatch()
    );
    assert_eq!(
        fence(ha_tick(root.path(), Some(&c), "s", "a", 15).await.unwrap()),
        2
    );
    let other = tempfile::tempdir().unwrap();
    checkpoint_publish(root.path(), &c, "t", "a", payload(), true)
        .await
        .unwrap();
    copy_ops(root.path(), other.path());
    checkpoint_resume_remote(root.path(), &c, "t", "b", "b1")
        .await
        .unwrap();
    cloud.advance(60);
    // The stale replica still says ready at fence 1; cloud has already handed it off.
    assert!(
        checkpoint_resume_remote(other.path(), &c, "t", "c", "c1")
            .await
            .is_err()
    );
}

#[tokio::test]
async fn stale_replica_on_same_successor_cannot_consume_twice() {
    let cloud = Cloud::default();
    let c = cloud.client();
    let a = tempfile::tempdir().unwrap();
    let stale = tempfile::tempdir().unwrap();
    checkpoint_publish(a.path(), &c, "task", "a", payload(), true)
        .await
        .unwrap();
    copy_ops(a.path(), stale.path());
    let first = checkpoint_resume_remote(a.path(), &c, "task", "b", "first")
        .await
        .unwrap();
    assert_eq!(
        checkpoint_resume_remote(a.path(), &c, "task", "b", "first")
            .await
            .unwrap(),
        first
    );
    assert!(
        checkpoint_resume_remote(stale.path(), &c, "task", "b", "second")
            .await
            .is_err()
    );
    cloud.advance(60);
    assert!(
        checkpoint_resume_remote(stale.path(), &c, "task", "b", "second")
            .await
            .is_err()
    );
}

#[tokio::test]
async fn release_idle_leader_allows_immediate_reelection_unlike_step_down() {
    let cloud = Cloud::default();
    let c = cloud.client();
    let root = tempfile::tempdir().unwrap();
    let first = ha_tick(root.path(), Some(&c), "s", "a", 15).await.unwrap();
    assert_eq!(fence(first), 1);
    assert!(release_idle_leader(root.path(), &c, "s", "a").await.unwrap());
    let candidate = cp::get(root.path(), "ha_state", "candidate:s:a").unwrap();
    assert_eq!(candidate["phase"], "standby");
    let reelected = ha_tick(root.path(), Some(&c), "s", "a", 15).await.unwrap();
    assert!(reelected.can_dispatch());
    assert_eq!(fence(reelected), 2);
}
