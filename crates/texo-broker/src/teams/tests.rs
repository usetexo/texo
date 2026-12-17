use super::*;
use crate::state::Workspace;
use std::io::Write;
use tokio::{io::AsyncReadExt, net::UnixListener};
fn session(id: &str) -> texo_proto::Session {
    serde_json::from_value(json!({"id":id,"kind":"agent_stream","command":["fixture"],"cwd":"/tmp","env":[],"login":false,"title":"fixture","state":"idle","liveness":"restorable","created_at":0})).unwrap()
}
fn append(root: &Path, id: &str, event: Value) {
    let path = root.join("agents").join(id).join("events.jsonl");
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    writeln!(
        std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(path)
            .unwrap(),
        "{event}"
    )
    .unwrap();
}
fn idle(root: &Path, id: &str) {
    append(
        root,
        id,
        json!({"type":"session_started","seq":1,"agent":"fixture","capabilities":["session_control_v1","team_message_v1","team_exit_v1"]}),
    );
    append(
        root,
        id,
        json!({"type":"user_message","seq":2,"text":"user goal"}),
    );
    append(
        root,
        id,
        json!({"type":"assistant_message","seq":3,"text":"verified fixture answer"}),
    );
    append(root, id, json!({"type":"turn_completed","seq":4}));
}
fn ctl(actor: &str, id: &str, command: Action) -> Control {
    Control {
        actor: SessionId::from_raw(actor),
        team: None,
        request_id: id.into(),
        command,
    }
}
async fn input(listener: &UnixListener) -> Value {
    let (mut stream, _) = listener.accept().await.unwrap();
    let mut bytes = vec![];
    let mut chunk = [0; 4096];
    loop {
        let n = stream.read(&mut chunk).await.unwrap();
        assert!(n > 0);
        bytes.extend_from_slice(&chunk[..n]);
        if let Some((texo_proto::attach::ClientFrame::Input(data), _)) =
            texo_proto::attach::ClientFrame::decode(&bytes).unwrap()
        {
            return serde_json::from_slice(&data).unwrap();
        }
    }
}
#[tokio::test]
async fn idle_result_is_delivered_once_and_keeps_independent_tabs() {
    let root = tempfile::Builder::new()
        .prefix("ct.")
        .tempdir_in("/tmp")
        .unwrap();
    let broker = Broker::new(Workspace::default(), root.path().join("state.json"));
    let socket = root.path().join("lead.sock");
    let listener = UnixListener::bind(&socket).unwrap();
    let mut lead = session("lead01");
    lead.liveness = Liveness::Hosted { socket, pid: 123, admission: None };
    let child = session("child1");
    broker.lock().insert_session(lead.clone());
    broker.lock().insert_session(child.clone());
    idle(root.path(), "lead01");
    idle(root.path(), "child1");
    broker
        .team_follow(
            lead.id.clone(),
            Location {
                session: child.id.clone(),
                remote: None,
            },
        )
        .await
        .unwrap();
    let team = broker.local_team(&lead.id).unwrap().unwrap();
    let member = team
        .members
        .iter()
        .find(|m| m.role == Role::Teammate)
        .unwrap();
    broker.team_member_tick(&team, member).await.unwrap();
    let team = broker.local_team(&lead.id).unwrap().unwrap();
    let leader = team.members.iter().find(|m| m.role == Role::Lead).unwrap();
    let path = root.path().to_owned();
    let host = tokio::spawn(async move {
        let frame = input(&listener).await;
        assert_eq!(frame["type"], "team_message");
        assert!(
            frame["text"]
                .as_str()
                .unwrap()
                .contains("verified fixture answer")
        );
        append(
            &path,
            "lead01",
            json!({"type":"agent_message","seq":5,"request_id":frame["request_id"],"text":frame["text"]}),
        );
        append(&path, "lead01", json!({"type":"turn_completed","seq":6}));
    });
    broker.team_member_tick(&team, leader).await.unwrap();
    host.await.unwrap();
    broker.team_member_tick(&team, member).await.unwrap();
    let mail = store::all::<Message>(
        store::open(root.path()).unwrap().lock().connection(),
        &format!("messages:{}", team.id),
    )
    .unwrap();
    assert_eq!(mail.len(), 1);
    assert_eq!(mail[0].delivery, "received");
    // Team shutdown does not archive either tab, even if the user starts a new host.
    assert!(broker.lock().sessions().iter().all(|s| !s.archived));
}
#[tokio::test]
async fn remote_member_uses_one_coordinator_ledger_without_reverse_routes() {
    let root = tempfile::Builder::new()
        .prefix("ct.")
        .tempdir_in("/tmp")
        .unwrap();
    let remote_root = tempfile::Builder::new()
        .prefix("cw.")
        .tempdir_in("/tmp")
        .unwrap();
    let broker = Broker::new(Workspace::default(), root.path().join("state.json"));
    let worker = Arc::new(Broker::new(
        Workspace::default(),
        remote_root.path().join("state.json"),
    ));
    broker.lock().insert_session(session("lead01"));
    worker.lock().insert_session(session("child1"));
    idle(root.path(), "lead01");
    idle(remote_root.path(), "child1");
    std::fs::create_dir_all(root.path().join("run")).unwrap();
    let socket = texo_proto::paths::remote_socket_in(&root.path().join("run"), "worker");
    let listener = UnixListener::bind(socket).unwrap();
    let service_worker = worker.clone();
    let server = tokio::spawn(async move {
        loop {
            let (stream, _) = listener.accept().await.unwrap();
            let worker = service_worker.clone();
            tokio::spawn(async move {
                let _ = worker.serve_client(stream).await;
            });
        }
    });
    broker
        .team_follow(
            SessionId::from_raw("lead01"),
            Location {
                session: SessionId::from_raw("child1"),
                remote: Some("worker".into()),
            },
        )
        .await
        .unwrap();
    let request_worker = worker.clone();
    let request = tokio::spawn(async move {
        request_worker
            .team_action(ctl(
                "child1",
                "create-task",
                Action::TaskCreate {
                    subject: "shared work".into(),
                    description: "remote input".into(),
                    active_form: None,
                    metadata: Default::default(),
                },
            ))
            .await
    });
    for _ in 0..20 {
        if !store::all::<Value>(
            store::open(remote_root.path()).unwrap().lock().connection(),
            "relay_ops",
        )
        .unwrap()
        .is_empty()
        {
            break;
        }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    let team = broker
        .local_team(&SessionId::from_raw("lead01"))
        .unwrap()
        .unwrap();
    let member = team
        .members
        .iter()
        .find(|m| m.role == Role::Teammate)
        .unwrap();
    broker.team_member_tick(&team, member).await.unwrap();
    let result = tokio::time::timeout(Duration::from_secs(3), request)
        .await
        .unwrap()
        .unwrap()
        .unwrap();
    assert_eq!(result["subject"], "shared work");
    let tasks = store::control(root.path(), ctl("lead01", "list", Action::TaskList)).unwrap();
    assert_eq!(tasks["tasks"].as_array().unwrap().len(), 1);
    assert!(
        store::all::<Team>(
            store::open(remote_root.path()).unwrap().lock().connection(),
            "teams"
        )
        .unwrap()
        .is_empty(),
        "Worker has no second mutable team ledger"
    );
    worker
        .team_relay(Relay::End {
            team: team.id.clone(),
            epoch: team.epoch.clone(),
        })
        .unwrap();
    assert_eq!(
        worker
            .team_action(ctl("child1", "closed-status", Action::Status))
            .await
            .unwrap()["ended"],
        true
    );
    assert!(
        worker
            .team_action(ctl("child1", "closed-task", Action::TaskList))
            .await
            .unwrap_err()
            .to_string()
            .contains("ended")
    );
    server.abort();
}

#[tokio::test]
async fn required_plan_uses_the_real_mode_and_restores_only_the_captured_policy() {
    let root = tempfile::Builder::new()
        .prefix("cp.")
        .tempdir_in("/tmp")
        .unwrap();
    let broker = Broker::new(Workspace::default(), root.path().join("state.json"));
    let listener = UnixListener::bind(root.path().join("child.sock")).unwrap();
    let mut child = session("child1");
    child.liveness = Liveness::Hosted {
        socket: root.path().join("child.sock"),
        pid: 123,
        admission: None,
    };
    broker.lock().insert_session(session("lead01"));
    broker.lock().insert_session(child.clone());
    idle(root.path(), "child1");
    append(
        root.path(),
        "child1",
        json!({"seq":5,"type":"session_started","agent":"texo-agent","capabilities":["session_control_v1","team_message_v1","team_policy_cas_v1"]}),
    );
    append(
        root.path(),
        "child1",
        json!({"seq":6,"type":"permission_mode_selected","mode":"auto"}),
    );
    broker
        .team_follow(
            SessionId::from_raw("lead01"),
            Location {
                session: child.id.clone(),
                remote: None,
            },
        )
        .await
        .unwrap();
    let journal = root.path().to_owned();
    let host = tokio::spawn(async move {
        for (seq, mode) in [(7, "plan"), (8, "auto")] {
            let frame = input(&listener).await;
            assert_eq!(
                frame["type"],
                if mode == "plan" {
                    "select_permission_mode"
                } else {
                    "restore_team_permissions"
                }
            );
            assert_eq!(frame["mode"], mode);
            append(
                &journal,
                "child1",
                json!({"seq":seq,"type":"permission_mode_selected","mode":mode}),
            );
        }
    });
    broker
        .team_action(ctl(
            "lead01",
            "require-plan",
            Action::RequirePlanApproval {
                to: "member-child1".into(),
            },
        ))
        .await
        .unwrap();
    let team = broker
        .local_team(&SessionId::from_raw("lead01"))
        .unwrap()
        .unwrap();
    let gate = team.members[1].plan_gate.as_ref().unwrap();
    assert_eq!(gate.restore_mode, "auto");
    assert!(!gate.approved);
    assert!(
        broker
            .team_action(ctl(
                "lead01",
                "forge-policy",
                Action::SetPlanGate {
                    to: "member-child1".into(),
                    gate: PlanGate {
                        provider: "texo-agent".into(),
                        restore_mode: "full-access".into(),
                        approved: true,
                        restored: false,
                        policy_sequence: None,
                        policy_changed: false
                    }
                }
            ))
            .await
            .is_err()
    );
    let requested = broker
        .team_action(ctl(
            "child1",
            "plan",
            Action::PlanRequest {
                text: "Review, then implement the tested change".into(),
            },
        ))
        .await
        .unwrap();
    broker
        .team_action(ctl(
            "lead01",
            "approve-plan",
            Action::PlanResponse {
                request: requested["message"]["id"].as_str().unwrap().into(),
                approve: true,
                reason: "Proceed within the original user scope".into(),
            },
        ))
        .await
        .unwrap();
    let team = broker
        .local_team(&SessionId::from_raw("lead01"))
        .unwrap()
        .unwrap();
    broker
        .team_member_tick(&team, &team.members[1])
        .await
        .unwrap();
    host.await.unwrap();
    let team = broker
        .local_team(&SessionId::from_raw("lead01"))
        .unwrap()
        .unwrap();
    assert!(team.members[1].plan_gate.as_ref().unwrap().restored);
    assert!(
        !broker
            .lock()
            .sessions()
            .iter()
            .find(|s| s.id == child.id)
            .unwrap()
            .archived
    );
}

#[tokio::test]
async fn plan_approval_never_overrides_a_newer_user_permission_choice() {
    let root = tempfile::Builder::new()
        .prefix("cg.")
        .tempdir_in("/tmp")
        .unwrap();
    let broker = Broker::new(Workspace::default(), root.path().join("state.json"));
    let listener = UnixListener::bind(root.path().join("child.sock")).unwrap();
    let mut child = session("child1");
    child.liveness = Liveness::Hosted {
        socket: root.path().join("child.sock"),
        pid: 123,
        admission: None,
    };
    broker.lock().insert_session(session("lead01"));
    broker.lock().insert_session(child.clone());
    append(
        root.path(),
        "child1",
        json!({"seq":1,"type":"session_started","agent":"texo-agent","capabilities":["session_control_v1","team_policy_cas_v1"]}),
    );
    append(
        root.path(),
        "child1",
        json!({"seq":2,"type":"permission_mode_selected","mode":"plan"}),
    );
    append(
        root.path(),
        "child1",
        json!({"seq":3,"type":"user_message","text":"Plan the change"}),
    );
    append(
        root.path(),
        "child1",
        json!({"seq":4,"type":"turn_completed"}),
    );
    append(
        root.path(),
        "child1",
        json!({"seq":5,"type":"permission_mode_selected","mode":"read-only"}),
    );
    broker
        .team_follow(
            SessionId::from_raw("lead01"),
            Location {
                session: child.id.clone(),
                remote: None,
            },
        )
        .await
        .unwrap();
    store::control(
        root.path(),
        ctl(
            "lead01",
            "setup-gate",
            Action::SetPlanGate {
                to: "member-child1".into(),
                gate: PlanGate {
                    provider: "texo-agent".into(),
                    restore_mode: "auto".into(),
                    approved: true,
                    restored: false,
                    policy_sequence: Some(2),
                    policy_changed: false,
                },
            },
        ),
    )
    .unwrap();
    let team = broker
        .local_team(&SessionId::from_raw("lead01"))
        .unwrap()
        .unwrap();
    broker
        .team_member_tick(&team, &team.members[1])
        .await
        .unwrap();
    assert!(
        tokio::time::timeout(Duration::from_millis(100), listener.accept())
            .await
            .is_err()
    );
    let team = broker
        .local_team(&SessionId::from_raw("lead01"))
        .unwrap()
        .unwrap();
    let gate = team.members[1].plan_gate.as_ref().unwrap();
    assert!(gate.restored && gate.policy_changed);
    assert_eq!(
        broker.observe_session(&child.id).await.unwrap()["permission_mode_current"],
        "read-only"
    );
}
#[tokio::test]
async fn legacy_import_is_paused_and_never_needs_an_online_worker() {
    let root = tempfile::Builder::new()
        .prefix("cm.")
        .tempdir_in("/tmp")
        .unwrap();
    let broker = Broker::new(Workspace::default(), root.path().join("state.json"));
    broker.lock().insert_session(session("lead01"));
    let mut old = texo_storage::Store::open(
        &root.path().join("session-supervision.sqlite3"),
        "session-supervision",
    )
    .unwrap();
    old.transaction(|db|store::put(db,"parents","lead01",&json!({"session":"lead01","paused":false,"max_wakes":16,"children":[{"child":{"session":"child1","remote":"offline"},"resource":"fixed-resource","notice":null,"snapshot":{"sequence":21,"epoch":"original"}}]}))).unwrap();
    drop(old);
    tokio::time::timeout(Duration::from_secs(1), broker.migrate_legacy_teams())
        .await
        .unwrap()
        .unwrap();
    let team = broker
        .local_team(&SessionId::from_raw("lead01"))
        .unwrap()
        .unwrap();
    assert!(team.paused);
    assert_eq!(team.members[1].last_turn, 21);
    assert_eq!(
        store::get::<Value>(
            store::open(root.path()).unwrap().lock().connection(),
            &format!("resources:{}", team.id),
            "member-child1"
        )
        .unwrap()
        .unwrap(),
        "fixed-resource"
    );
}

#[tokio::test]
async fn local_actor_namespace_never_resolves_a_same_id_remote_member_in_another_team() {
    let root = tempfile::Builder::new()
        .prefix("cn.")
        .tempdir_in("/tmp")
        .unwrap();
    let broker = Broker::new(Workspace::default(), root.path().join("state.json"));
    broker.lock().insert_session(session("aaaaaa"));
    broker.lock().insert_session(session("zzzzzz"));
    broker
        .team_action(ctl("aaaaaa", "create-a", Action::Create))
        .await
        .unwrap();
    store::control(
        root.path(),
        ctl(
            "aaaaaa",
            "remote-z",
            Action::AddMember {
                name: "remote-z".into(),
                location: Location {
                    session: SessionId::from_raw("zzzzzz"),
                    remote: Some("worker".into()),
                },
            },
        ),
    )
    .unwrap();
    broker
        .team_action(ctl("zzzzzz", "create-z", Action::Create))
        .await
        .unwrap();
    assert_eq!(
        broker
            .team_action(ctl("zzzzzz", "status-z", Action::Status))
            .await
            .unwrap()["team"]["id"],
        "session-zzzzzz"
    );
    let create = || Action::TaskCreate {
        subject: "namespace task".into(),
        description: String::new(),
        active_form: None,
        metadata: Default::default(),
    };
    broker
        .team_action(ctl("zzzzzz", "local-task", create()))
        .await
        .unwrap();
    let foreign = Control {
        actor: SessionId::from_raw("zzzzzz"),
        team: Some("session-aaaaaa".into()),
        request_id: "wrong-local-scope".into(),
        command: Action::TaskList,
    };
    assert!(broker.team_action(foreign).await.is_err());
    assert_eq!(
        store::control(root.path(), ctl("aaaaaa", "list-a", Action::TaskList)).unwrap()["tasks"],
        json!([])
    );
    // The relay's independently verified origin supplies the explicit team;
    // generic member lookup must still accept that remote Location.
    store::control(
        root.path(),
        Control {
            actor: SessionId::from_raw("zzzzzz"),
            team: Some("session-aaaaaa".into()),
            request_id: "verified-remote-op".into(),
            command: create(),
        },
    )
    .unwrap();
    assert_eq!(
        broker
            .team_action(ctl("zzzzzz", "list-z", Action::TaskList))
            .await
            .unwrap()["tasks"]
            .as_array()
            .unwrap()
            .len(),
        1
    );
}

#[tokio::test]
async fn multiple_queued_team_messages_deliver_in_a_single_batch_turn() {
    let root = tempfile::Builder::new()
        .prefix("cb.")
        .tempdir_in("/tmp")
        .unwrap();
    let broker = Broker::new(Workspace::default(), root.path().join("state.json"));
    let socket = root.path().join("lead.sock");
    let listener = UnixListener::bind(&socket).unwrap();
    let mut lead = session("lead01");
    lead.liveness = Liveness::Hosted {
        socket,
        pid: 123,
        admission: None,
    };
    let child1 = session("child1");
    let child2 = session("child2");
    broker.lock().insert_session(lead.clone());
    broker.lock().insert_session(child1.clone());
    broker.lock().insert_session(child2.clone());
    idle(root.path(), "lead01");
    idle(root.path(), "child1");
    idle(root.path(), "child2");
    for child in [&child1, &child2] {
        broker
            .team_follow(
                lead.id.clone(),
                Location {
                    session: child.id.clone(),
                    remote: None,
                },
            )
            .await
            .unwrap();
    }
    store::control(
        root.path(),
        ctl(
            "child1",
            "m1",
            Action::Send {
                to: "team-lead".into(),
                text: "report one".into(),
                expected_session: None,
            },
        ),
    )
    .unwrap();
    store::control(
        root.path(),
        ctl(
            "child2",
            "m2",
            Action::Send {
                to: "team-lead".into(),
                text: "report two".into(),
                expected_session: None,
            },
        ),
    )
    .unwrap();
    let team = broker.local_team(&lead.id).unwrap().unwrap();
    let leader = team.members.iter().find(|m| m.role == Role::Lead).unwrap();
    let path = root.path().to_owned();
    let host = tokio::spawn(async move {
        let frame = input(&listener).await;
        assert_eq!(frame["type"], "team_message");
        let raw = frame["text"].as_str().unwrap();
        let line = raw.lines().nth(1).unwrap();
        let envelope: Value = serde_json::from_str(line).unwrap();
        assert_eq!(envelope["kind"], "batch");
        assert_eq!(envelope["count"], 2);
        assert_eq!(envelope["messages"][0]["delivery"], "delivering");
        append(
            &path,
            "lead01",
            json!({"type":"agent_message","seq":5,"request_id":frame["request_id"],"text":raw}),
        );
        append(&path, "lead01", json!({"type":"turn_completed","seq":6}));
        assert!(
            tokio::time::timeout(Duration::from_millis(200), listener.accept())
                .await
                .is_err(),
            "batched messages woke lead more than once"
        );
    });
    broker.team_member_tick(&team, leader).await.unwrap();
    host.await.unwrap();
    let mail = store::all::<Message>(
        store::open(root.path()).unwrap().lock().connection(),
        &format!("messages:{}", team.id),
    )
    .unwrap();
    assert_eq!(mail.len(), 2);
    assert!(mail.iter().all(|m| m.delivery == "received"));
}

#[tokio::test]
async fn idle_database_is_scanned_once_in_ten_seconds() {
    use std::sync::atomic::Ordering::Relaxed;
    let root = tempfile::tempdir().unwrap();
    drop(store::open(root.path()).unwrap());
    let broker = Arc::new(Broker::new(Workspace::default(), root.path().join("state.json")));
    let task = tokio::spawn(broker.clone().run_teams());
    tokio::time::sleep(Duration::from_secs(10)).await;
    task.abort();
    assert!(task.await.unwrap_err().is_cancelled());
    let wakes = broker.team_passes.load(Relaxed);
    let scans = broker.team_scans.load(Relaxed);
    eprintln!("10s team scheduler passes={wakes}, completed teams collection SELECTs={scans}");
    assert_eq!(scans, 1);
}

#[test]
fn external_sql_writer() {
    let Some(root) = std::env::var_os("POLISH_TEST_DATABASE_ROOT") else { return };
    let db = texo_storage::rusqlite::Connection::open(Path::new(&root).join("agent-teams.sqlite3")).unwrap();
    let body: Vec<u8> = db.query_row(
        "SELECT body FROM records WHERE collection='teams' AND key='session-lead01'", [], |row| row.get(0)
    ).unwrap();
    let mut team: Team = serde_json::from_slice(&body).unwrap();
    team.members[0].state = MemberState::Working;
    team.revision += 1;
    db.execute(
        "UPDATE records SET body=? WHERE collection='teams' AND key='session-lead01'",
        [serde_json::to_vec(&team).unwrap()]
    ).unwrap();
}

#[tokio::test]
async fn team_loop_observes_control_and_external_wal_commit() {
    let root = tempfile::tempdir().unwrap();
    let db = store::open(root.path()).unwrap(); // Keep WAL open across both commits.
    let broker = Arc::new(Broker::new(Workspace::default(), root.path().join("state.json")));
    let lead = session("lead01");
    broker.lock().insert_session(lead);
    idle(root.path(), "lead01");
    let task = tokio::spawn(broker.clone().run_teams());
    tokio::time::timeout(Duration::from_secs(2), async {
        while broker.team_scans.load(std::sync::atomic::Ordering::Relaxed) == 0 {
            tokio::task::yield_now().await;
        }
    }).await.unwrap();
    async fn wait_idle(db: &store::TeamStore) {
        tokio::time::timeout(Duration::from_millis(1800), async {
            loop {
                if store::get::<Team>(db.lock().connection(), "teams", "session-lead01").unwrap()
                    .is_some_and(|t| t.members[0].state == MemberState::Idle) { break }
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        }).await.expect("commit should wake reconciliation before its runtime timer");
    }
    broker.team_action(ctl("lead01", "create", Action::Create)).await.unwrap();
    wait_idle(&db).await;
    let status = std::process::Command::new(std::env::current_exe().unwrap())
        .args(["--exact", "server::teams::tests::external_sql_writer"])
        .env("POLISH_TEST_DATABASE_ROOT", root.path())
        .status().unwrap();
    assert!(status.success());
    assert_eq!(store::get::<Team>(db.lock().connection(), "teams", "session-lead01").unwrap()
        .unwrap().members[0].state, MemberState::Working);
    wait_idle(&db).await;
    task.abort();
}


#[tokio::test]
async fn local_commit_leaves_a_wake_before_the_coordinator_waits() {
    let root = tempfile::tempdir().unwrap();
    let broker = Broker::new(Workspace::default(), root.path().join("state.json"));
    broker.lock().insert_session(session("lead01"));
    broker.team_action(ctl("lead01", "create", Action::Create)).await.unwrap();
    // No filesystem watcher or scheduler has been started.
    tokio::time::timeout(Duration::from_millis(100), broker.team_wake.notified()).await.unwrap();
    assert!(broker.local_team(&SessionId::from_raw("lead01")).unwrap().is_some());
}
