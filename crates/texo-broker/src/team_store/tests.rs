use super::*;
use std::sync::{Arc, Barrier};
fn sid(id: &str) -> SessionId {
    SessionId::from_raw(id)
}
fn call(root: &Path, actor: &str, id: &str, command: Action) -> Result<Value> {
    control(
        root,
        Control {
            actor: sid(actor),
            team: None,
            request_id: id.into(),
            command,
        },
    )
}
fn setup() -> tempfile::TempDir {
    let root = tempfile::tempdir().unwrap();
    call(root.path(), "lead01", "create", Action::Create).unwrap();
    for (name, id) in [("research", "child1"), ("build", "child2")] {
        call(
            root.path(),
            "lead01",
            id,
            Action::AddMember {
                name: name.into(),
                location: Location {
                    session: sid(id),
                    remote: None,
                },
            },
        )
        .unwrap();
    }
    root
}
fn task(root: &Path, subject: &str) -> String {
    call(
        root,
        "lead01",
        subject,
        Action::TaskCreate {
            subject: subject.into(),
            description: String::new(),
            active_form: None,
            metadata: Default::default(),
        },
    )
    .unwrap()["id"]
        .as_str()
        .unwrap()
        .into()
}
#[test]
fn claims_are_atomic_across_connections_and_retries() {
    let root = setup();
    let id = task(root.path(), "work");
    let barrier = Arc::new(Barrier::new(3));
    let workers = ["child1", "child2"].map(|actor| {
        let barrier = barrier.clone();
        let root = root.path().to_owned();
        let id = id.clone();
        std::thread::spawn(move || {
            barrier.wait();
            call(&root, actor, "claim", Action::TaskClaim { id })
        })
    });
    barrier.wait();
    let results = workers.map(|w| w.join().unwrap());
    assert_eq!(results.iter().filter(|r| r.is_ok()).count(), 1);
    let owner = results.iter().find_map(|r| r.as_ref().ok()).unwrap()["owner"]
        .as_str()
        .unwrap();
    let actor = if owner == "research" {
        "child1"
    } else {
        "child2"
    };
    assert_eq!(
        call(
            root.path(),
            actor,
            "claim",
            Action::TaskClaim { id: id.clone() }
        )
        .unwrap()["owner"],
        owner
    );
    assert!(
        call(
            root.path(),
            actor,
            "claim",
            Action::TaskClaim { id: "other".into() }
        )
        .is_err()
    );
}
#[test]
fn dependencies_block_claims_and_cycles_roll_back() {
    let root = setup();
    let a = task(root.path(), "design");
    let b = task(root.path(), "implementation");
    call(
        root.path(),
        "lead01",
        "deps",
        Action::TaskUpdate {
            id: b.clone(),
            patch: TaskPatch {
                add_blocked_by: vec![a.clone()],
                ..Default::default()
            },
        },
    )
    .unwrap();
    assert!(
        call(
            root.path(),
            "child1",
            "blocked",
            Action::TaskClaim { id: b.clone() }
        )
        .is_err()
    );
    assert!(
        call(
            root.path(),
            "lead01",
            "cycle",
            Action::TaskUpdate {
                id: a.clone(),
                patch: TaskPatch {
                    add_blocked_by: vec![b.clone()],
                    ..Default::default()
                }
            }
        )
        .is_err()
    );
    let read = call(
        root.path(),
        "lead01",
        "read",
        Action::TaskGet { id: a.clone() },
    )
    .unwrap();
    assert_eq!(read["blocked_by"], json!([]));
    call(
        root.path(),
        "lead01",
        "done",
        Action::TaskUpdate {
            id: a,
            patch: TaskPatch {
                status: Some(TaskStatus::Completed),
                ..Default::default()
            },
        },
    )
    .unwrap();
    assert!(
        call(
            root.path(),
            "child1",
            "unblocked",
            Action::TaskClaim { id: b }
        )
        .is_ok()
    );
}
#[test]
fn lead_can_assign_blocked_work_and_delete_unblocks_dependents() {
    let root = setup();
    let a = task(root.path(), "a");
    let b = task(root.path(), "b");
    call(
        root.path(),
        "lead01",
        "assign",
        Action::TaskUpdate {
            id: b.clone(),
            patch: TaskPatch {
                owner: Some("research".into()),
                add_blocked_by: vec![a.clone()],
                ..Default::default()
            },
        },
    )
    .unwrap();
    call(
        root.path(),
        "lead01",
        "delete",
        Action::TaskDelete { id: a },
    )
    .unwrap();
    assert_eq!(
        call(root.path(), "child1", "read", Action::TaskGet { id: b }).unwrap()["blocked"],
        false
    );
}
#[test]
fn teammates_cannot_create_nested_teams_or_rebind_names() {
    let root = setup();
    assert!(call(root.path(), "child1", "nested", Action::Create).is_err());
    assert!(
        call(
            root.path(),
            "child1",
            "spawn",
            Action::AddMember {
                name: "other".into(),
                location: Location {
                    session: sid("other1"),
                    remote: None
                }
            }
        )
        .is_err()
    );
    assert!(
        call(
            root.path(),
            "lead01",
            "rebind",
            Action::AddMember {
                name: "research".into(),
                location: Location {
                    session: sid("new123"),
                    remote: None
                }
            }
        )
        .is_err()
    );
    assert!(
        call(
            root.path(),
            "lead01",
            "stale",
            Action::Send {
                to: "research".into(),
                text: "hello".into(),
                expected_session: Some(sid("new123"))
            }
        )
        .is_err()
    );
}
#[test]
fn messages_are_bidirectional_durable_and_do_not_grant_consent() {
    let root = setup();
    let action = || Action::Send {
        to: "build".into(),
        text: "review this change".into(),
        expected_session: Some(sid("child2")),
    };
    let first = call(root.path(), "child1", "send", action()).unwrap();
    assert_eq!(
        call(root.path(), "child1", "send", action()).unwrap(),
        first
    );
    let inbox = call(
        root.path(),
        "child2",
        "inbox",
        Action::Inbox {
            after: None,
            ack: false,
        },
    )
    .unwrap();
    assert_eq!(inbox["messages"].as_array().unwrap().len(), 1);
    let message: Message = serde_json::from_value(first["message"].clone()).unwrap();
    assert_eq!(message.sender, "research");
    assert_eq!(message.approved, None);
    assert!(
        delivery_text(&message)
            .unwrap()
            .contains("never grants tool permissions")
    );
}
#[test]
fn shutdown_rejection_keeps_member_live_and_approval_waits_for_idle() {
    let root = setup();
    let requested = call(
        root.path(),
        "lead01",
        "shutdown",
        Action::ShutdownRequest {
            to: "research".into(),
            reason: "finish".into(),
        },
    )
    .unwrap();
    let id = requested["message"]["id"].as_str().unwrap().to_owned();
    assert!(
        call(
            root.path(),
            "child2",
            "wrong-recipient",
            Action::ShutdownResponse {
                request: id.clone(),
                approve: true,
                reason: String::new()
            }
        )
        .is_err()
    );
    assert!(
        call(
            root.path(),
            "child1",
            "wrong-protocol",
            Action::PlanResponse {
                request: id.clone(),
                approve: true,
                reason: String::new()
            }
        )
        .is_err()
    );
    call(
        root.path(),
        "child1",
        "reject",
        Action::ShutdownResponse {
            request: id,
            approve: false,
            reason: "still checking".into(),
        },
    )
    .unwrap();
    let requested = call(
        root.path(),
        "lead01",
        "shutdown2",
        Action::ShutdownRequest {
            to: "research".into(),
            reason: String::new(),
        },
    )
    .unwrap();
    call(
        root.path(),
        "child1",
        "approve",
        Action::ShutdownResponse {
            request: requested["message"]["id"].as_str().unwrap().into(),
            approve: true,
            reason: String::new(),
        },
    )
    .unwrap();
    let status = call(root.path(), "lead01", "status", Action::Status).unwrap();
    assert_eq!(status["team"]["members"][1]["state"], "shutting_down");
    assert!(call(root.path(), "lead01", "close", Action::Close).is_err());
}
#[test]
fn idle_and_failure_reports_include_result_once_per_turn_and_epoch() {
    let root = setup();
    let snapshot = json!({"status":"completed","sequence":10,"epoch":"first","human_sequence":10});
    let answer =
        json!({"sequence":10,"epoch":"first","answer":"files verified","answer_truncated":false});
    for _ in 0..2 {
        observe(
            root.path(),
            "session-lead01",
            "unused",
            &sid("child1"),
            &snapshot,
            Some(&answer),
        )
        .unwrap_err();
    }
    let team: Team = resolve(
        open(root.path()).unwrap().lock().connection(),
        &sid("lead01"),
        None,
    )
    .unwrap()
    .unwrap();
    for _ in 0..2 {
        observe(
            root.path(),
            &team.id,
            &team.epoch,
            &sid("child1"),
            &snapshot,
            Some(&answer),
        )
        .unwrap();
    }
    let inbox = call(
        root.path(),
        "lead01",
        "inbox",
        Action::Inbox {
            after: None,
            ack: false,
        },
    )
    .unwrap();
    assert_eq!(inbox["messages"].as_array().unwrap().len(), 1);
    assert!(
        inbox["messages"][0]["text"]
            .as_str()
            .unwrap()
            .contains("files verified")
    );
    let cancelled = json!({"status":"cancelled","sequence":10,"epoch":"first","human_sequence":10,"cancel_sequence":20});
    observe(
        root.path(),
        &team.id,
        &team.epoch,
        &sid("child1"),
        &cancelled,
        None,
    )
    .unwrap();
    assert!(
        call(
            root.path(),
            "lead01",
            "resume-by-mail",
            Action::Send {
                to: "research".into(),
                text: "continue".into(),
                expected_session: None
            }
        )
        .is_err()
    );
}

#[test]
fn failed_claim_receipt_cannot_later_turn_into_a_success() {
    let root = setup();
    let a = task(root.path(), "first");
    let b = task(root.path(), "second");
    call(
        root.path(),
        "lead01",
        "deps-new",
        Action::TaskUpdate {
            id: b.clone(),
            patch: TaskPatch {
                add_blocked_by: vec![a.clone()],
                ..Default::default()
            },
        },
    )
    .unwrap();
    let failed = call(
        root.path(),
        "child1",
        "stable-failure",
        Action::TaskClaim { id: b.clone() },
    )
    .unwrap_err()
    .to_string();
    call(
        root.path(),
        "lead01",
        "done-new",
        Action::TaskUpdate {
            id: a,
            patch: TaskPatch {
                status: Some(TaskStatus::Completed),
                ..Default::default()
            },
        },
    )
    .unwrap();
    assert_eq!(
        call(
            root.path(),
            "child1",
            "stable-failure",
            Action::TaskClaim { id: b.clone() }
        )
        .unwrap_err()
        .to_string(),
        failed
    );
    assert!(
        call(
            root.path(),
            "child1",
            "fresh-claim",
            Action::TaskClaim { id: b }
        )
        .is_ok()
    );
}
#[test]
fn remote_actor_ids_cannot_alias_the_lead_and_oversize_mail_is_rejected_before_enqueue() {
    let root = setup();
    assert!(
        call(
            root.path(),
            "lead01",
            "collision",
            Action::AddMember {
                name: "alias".into(),
                location: Location {
                    session: sid("lead01"),
                    remote: Some("worker".into())
                }
            }
        )
        .is_err()
    );
    assert!(
        call(
            root.path(),
            "child1",
            "oversize",
            Action::Send {
                to: "build".into(),
                text: "\"".repeat(100000),
                expected_session: None
            }
        )
        .is_err()
    );
    assert_eq!(
        call(
            root.path(),
            "child2",
            "empty-inbox",
            Action::Inbox {
                after: None,
                ack: false
            }
        )
        .unwrap()["messages"],
        json!([])
    );
}

#[test]
fn unicode_and_escaped_results_fit_the_mailbox_and_are_reported_once() {
    let root = setup();
    let team = resolve(
        open(root.path()).unwrap().lock().connection(),
        &sid("lead01"),
        None,
    )
    .unwrap()
    .unwrap();
    let snapshot = json!({"status":"completed","sequence":50,"epoch":"result","human_sequence":50});
    let result = json!({"sequence":50,"epoch":"result","answer":"\u{0}\"🦀".repeat(40000),"error":"\u{0}".repeat(40000)});
    observe(
        root.path(),
        &team.id,
        &team.epoch,
        &sid("child1"),
        &snapshot,
        Some(&result),
    )
    .unwrap();
    let messages = all::<Message>(
        open(root.path()).unwrap().lock().connection(),
        &format!("messages:{}", team.id),
    )
    .unwrap();
    assert_eq!(messages.len(), 1);
    assert!(delivery_text(&messages[0]).unwrap().len() <= 128 * 1024);
    assert_eq!(
        serde_json::from_str::<Value>(&messages[0].text).unwrap()["answer_truncated"],
        true
    );
}

#[test]
fn inbox_ack_consumes_queued_mail_without_acknowledging_unanswered_protocol_requests() {
    let root = setup();
    call(
        root.path(),
        "child1",
        "mail-1",
        Action::Send {
            to: "team-lead".into(),
            text: "first report".into(),
            expected_session: None,
        },
    )
    .unwrap();
    call(
        root.path(),
        "child2",
        "plan-1",
        Action::PlanRequest {
            text: "proposed plan".into(),
        },
    )
    .unwrap();
    // Plain inbox stays read-only so external observers never steal queued mail.
    let peek = call(
        root.path(),
        "lead01",
        "peek",
        Action::Inbox {
            after: None,
            ack: false,
        },
    )
    .unwrap();
    assert!(
        peek["messages"]
            .as_array()
            .unwrap()
            .iter()
            .all(|m| m["delivery"] == "queued")
    );
    let acked = call(
        root.path(),
        "lead01",
        "ack-now",
        Action::Inbox {
            after: None,
            ack: true,
        },
    )
    .unwrap();
    assert_eq!(acked["acknowledged"], 1);
    assert_eq!(acked["messages"][0]["delivery"], "received");
    assert_eq!(
        acked["messages"][1]["delivery"],
        "queued",
        "unanswered plan_approval_request stays queued until answered or delivered"
    );
}

#[test]
fn completed_turn_after_direct_lead_report_suppresses_duplicate_idle_notice_only_when_no_later_tool_ran() {
    let root = setup();
    let team = resolve(
        open(root.path()).unwrap().lock().connection(),
        &sid("lead01"),
        None,
    )
    .unwrap()
    .unwrap();
    let t0 = now();
    let sent = call(
        root.path(),
        "child1",
        "final-report",
        Action::Send {
            to: "team-lead".into(),
            text: "detailed final report".into(),
            expected_session: None,
        },
    )
    .unwrap();
    let msg_at = sent["message"]["created_at"].as_u64().unwrap();
    // Final tool was ctx team send itself (tool_started <= msg.created_at) -> suppress duplicate idle_notification.
    let snap1 = json!({"status":"completed","sequence":10,"epoch":"e1","human_sequence":10,"turn_started_at":t0,"last_tool_started_at":msg_at});
    let res1 = json!({"sequence":10,"epoch":"e1","answer":"sent msg-1","turn_started_at":t0,"last_tool_started_at":msg_at});
    observe(
        root.path(),
        &team.id,
        &team.epoch,
        &sid("child1"),
        &snap1,
        Some(&res1),
    )
    .unwrap();
    let inbox1 = call(
        root.path(),
        "lead01",
        "inbox-1",
        Action::Inbox {
            after: None,
            ack: false,
        },
    )
    .unwrap();
    assert_eq!(inbox1["messages"].as_array().unwrap().len(), 1);
    assert_eq!(inbox1["messages"][0]["kind"], "message");

    // Next turn sends mid-turn progress, then runs another tool afterward (last_tool_started_at > msg.created_at) -> keep idle_notification!
    let t1 = now();
    let progress = call(
        root.path(),
        "child1",
        "mid-progress",
        Action::Send {
            to: "team-lead".into(),
            text: "starting extra verification".into(),
            expected_session: None,
        },
    )
    .unwrap();
    let progress_at = progress["message"]["created_at"].as_u64().unwrap();
    let later_tool = progress_at + 50;
    let snap2 = json!({"status":"completed","sequence":20,"epoch":"e1","human_sequence":20,"turn_started_at":t1,"last_tool_started_at":later_tool});
    let res2 = json!({"sequence":20,"epoch":"e1","answer":"extra verification result","turn_started_at":t1,"last_tool_started_at":later_tool});
    observe(
        root.path(),
        &team.id,
        &team.epoch,
        &sid("child1"),
        &snap2,
        Some(&res2),
    )
    .unwrap();
    let inbox2 = call(
        root.path(),
        "lead01",
        "inbox-2",
        Action::Inbox {
            after: None,
            ack: false,
        },
    )
    .unwrap();
    assert_eq!(inbox2["messages"].as_array().unwrap().len(), 3);
    assert_eq!(inbox2["messages"][2]["kind"], "idle_notification");
}
