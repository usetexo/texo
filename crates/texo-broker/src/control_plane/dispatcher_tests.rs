use super::*;
use crate::state::Workspace;
use std::io::Write;
use texo_proto::attach::ClientFrame;
use tokio::io::AsyncReadExt;
use tokio::net::UnixListener;

fn append_event(root: &Path, session: &SessionId, event: Value) {
    let path = root.join("agents").join(session.as_str()).join("events.jsonl");
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    let mut f = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(path)
        .unwrap();
    writeln!(f, "{event}").unwrap();
}

async fn read_next_input(listener: &UnixListener) -> Value {
    loop {
        let (mut stream, _) = listener.accept().await.unwrap();
        let mut bytes = Vec::new();
        while stream.read_buf(&mut bytes).await.unwrap() > 0 {
            match ClientFrame::decode(&bytes).unwrap() {
                Some((ClientFrame::Input(data), _)) => return serde_json::from_slice(&data).unwrap(),
                Some(_) => panic!("expected an input frame"),
                None => continue,
            }
        }
        // Broker::serve probes host liveness by connecting and closing without a frame.
        assert!(bytes.is_empty(), "truncated input frame");
    }
}

fn complete_mock_turn(root: &Path, session: &SessionId, text: &str) {
    append_event(
        root,
        session,
        json!({ "type": "assistant_message", "seq": 5, "text": format!("已完成任务：{text}") }),
    );
    append_event(root, session, json!({ "type": "turn_completed", "seq": 6 }));
}

fn install_mock_runtime(broker: &Broker, root: PathBuf, auto_complete: bool, quota_fail: bool) {
    let root_for_spawn = root.clone();
    broker.set_dispatch_spawner(Arc::new(move |broker, kind, title, intent, _fp| {
        let root = root_for_spawn.clone();
        let workspace_lock = broker.workspace.clone();
        let events_tx = broker.events.clone();
        Box::pin(async move {
            let sid = SessionId::generate();
            let sock = root.join(format!("s-{sid}.sock"));
            let listener = UnixListener::bind(&sock).unwrap();
            append_event(
                &root,
                &sid,
                json!({
                    "type": "session_started",
                    "seq": 1,
                    "agent": "codex",
                    "capabilities": ["session_control_v1", "prompt_receipts_v1"],
                }),
            );
            append_event(
                &root,
                &sid,
                json!({ "type": "configuration_applied", "seq": 2, "source": "codex" }),
            );
            let session = texo_proto::Session {
                creation: Some(intent),
                title: title.unwrap_or_else(|| "自动任务".into()),
                id: sid.clone(),
                kind,
                archived: false,
                foreground: None,
                program_records: Vec::new(),
                shell_commands: Vec::new(),
                terminal_reports: false,
                renamed: true,
                content_title: None,
                task: None,
                state: SessionState::Idle,
                liveness: Liveness::Hosted {
                    socket: sock,
                    pid: 4242,
                    admission: None,
                },
                created_at: texo_proto::now_millis(),
                snapshot: None,
                parent: None,
                agent: None,
                host_build: None,
                touched: Vec::new(),
                touched_thread: None,
                touched_after: None,
                handoff: None,
                progress: None,
            };
            {
                let mut ws = workspace_lock.lock().unwrap();
                ws.insert_session(session.clone());
            }
            let _ = events_tx.send(Event::SessionAdded {
                session: Box::new(session.clone()),
            });

            let sid_bg = sid.clone();
            let root_bg = root.clone();
            tokio::spawn(async move {
                let msg = read_next_input(&listener).await;
                let rid = msg["request_id"].as_str().unwrap_or("req").to_owned();
                let text = msg["text"].as_str().unwrap_or("").to_owned();
                append_event(
                    &root_bg,
                    &sid_bg,
                    json!({ "type": "user_message", "seq": 3, "request_id": rid, "text": text }),
                );
                append_event(&root_bg, &sid_bg, json!({ "type": "turn_started", "seq": 4 }));
                if quota_fail {
                    append_event(
                        &root_bg,
                        &sid_bg,
                        json!({
                            "type": "turn_failed",
                            "seq": 5,
                            "code": "quota_exhausted",
                            "message": "quota exhausted",
                            "retry_after_seconds": 600,
                            "timestamp_ms": texo_proto::now_millis(),
                        }),
                    );
                } else if auto_complete {
                    complete_mock_turn(&root_bg, &sid_bg, &text);
                }
            });

            Ok(Response::Session {
                session: Box::new(session),
            })
        })
    }));
}

fn enable_settings(broker: &Broker, patch: Value) {
    broker.settings_engine.patch(&json!({ "auto_dispatch": patch })).unwrap();
}

fn seed_workspace_with_folder(broker: &Broker, ws_id: &str, folder_id: &str, local_cwd: &Path, remote_cwds: Value) {
    let mut ws = json!({
        "id": ws_id,
        "name": "Proj",
        "members": [],
        "layout": {
            "folders": [{
                "id": folder_id,
                "name": "Sub",
                "order": 0,
                "cwd": local_cwd.display().to_string(),
                "remoteCwds": remote_cwds,
            }]
        }
    });
    if local_cwd.as_os_str().is_empty() {
        ws["layout"]["folders"][0].as_object_mut().unwrap().remove("cwd");
    }
    broker
        .layout_engine
        .save_workspaces(&json!({ "currentID": ws_id, "list": [ws] }), &[])
        .unwrap();
}

#[tokio::test]
async fn disabled_and_empty_queue_trigger_zero_background_passes() {
    let dir = tempfile::Builder::new().prefix("ad-idle.").tempdir_in("/tmp").unwrap();
    let broker = Arc::new(Broker::new(Workspace::default(), dir.path().join("state.json")));
    let sock = dir.path().join("broker.sock");
    let listener = UnixListener::bind(&sock).unwrap();
    let handle = tokio::spawn(broker.clone().serve(listener));

    tokio::time::sleep(Duration::from_millis(80)).await;
    assert_eq!(broker.dispatch_passes(), 0, "disabled dispatcher must not tick");

    enable_settings(&broker, json!({ "enabled": true }));
    broker.dispatch_wake.notify_one();
    tokio::time::sleep(Duration::from_millis(120)).await;
    let after_enable = broker.dispatch_passes();
    assert_eq!(after_enable, 1, "should run one startup check and go dormant");
    tokio::time::sleep(Duration::from_millis(150)).await;
    assert_eq!(
        broker.dispatch_passes(),
        after_enable,
        "empty queue must sleep with zero polling timers"
    );

    handle.abort();
}

#[tokio::test]
async fn end_to_end_local_dispatch_cow_isolation_review_reject_and_redispatch() {
    let dir = tempfile::Builder::new().prefix("ad-e2e.").tempdir_in("/tmp").unwrap();
    let project = dir.path().join("repo");
    std::fs::create_dir_all(&project).unwrap();
    std::fs::write(project.join("README.md"), b"hello").unwrap();

    let broker = Arc::new(Broker::new(Workspace::default(), dir.path().join("state.json")));
    enable_settings(&broker, json!({ "enabled": true, "default_agent": "codex", "default_isolation": "cow" }));
    seed_workspace_with_folder(&broker, "ws-1", "fld-1", &project, json!({}));

    let proj_for_sel = project.clone();
    broker.set_dispatch_selector(Arc::new(move |_| {
        let cwd = proj_for_sel.clone();
        Box::pin(async move {
            Ok(json!({
                "selected": {
                    "machine": "local",
                    "agent": "codex",
                    "model": null,
                    "cwd": cwd,
                    "resource_scope": "local",
                }
            }))
        })
    }));
    install_mock_runtime(&broker, dir.path().to_path_buf(), true, false);

    let Response::ControlPlaneReply { reply: created } = broker
        .try_handle(Request::ControlPlaneCommand {
            command: ControlPlaneCommand {
                v: 1,
                request_id: "550e8400-e29b-41d4-a716-446655440000".into(),
                op: "task.create".into(),
                args: json!({
                    "title": "实现功能",
                    "prompt": "写核心逻辑",
                    "workspace": "ws-1",
                    "folder": "fld-1",
                    "priority": 0,
                    "constraints": { "agent": "codex", "isolation": "cow" }
                }),
            },
        })
        .await
        .unwrap()
    else {
        panic!("expected control plane reply");
    };
    let task_id = created["entity_id"].as_str().unwrap().to_owned();

    // First tick: claims, creates CoW sandbox, binds session, delivers prompt.
    broker.dispatcher_tick().await.unwrap();
    let running = cp::get(dir.path(), "task", &task_id).unwrap();
    assert_eq!(running["status"], "running");
    assert_eq!(running["fencing_token"], 1);
    assert_eq!(running["isolation_mode"], "cow");
    let first_session = running["session_id"].as_str().unwrap().to_owned();
    let first_cwd = running["effective_cwd"].as_str().unwrap().to_owned();
    assert_ne!(first_cwd, project.display().to_string());
    assert!(Path::new(&first_cwd).join("README.md").is_file());

    // Wait briefly for mock host to emit turn_completed, then tick to move into in_review.
    tokio::time::sleep(Duration::from_millis(120)).await;
    broker.dispatcher_tick().await.unwrap();
    let review = cp::get(dir.path(), "task", &task_id).unwrap();
    assert_eq!(review["status"], "in_review");
    assert!(review["summary"].as_str().unwrap().contains("写核心逻辑"));
    assert!(review["lease_holder"].is_null());

    // Reject and re-dispatch: must include review_note and preserve history_sessions.
    broker
        .try_handle(Request::ControlPlaneCommand {
            command: ControlPlaneCommand {
                v: 1,
                request_id: "rej-1".into(),
                op: "task.reject".into(),
                args: json!({ "id": task_id, "note": "补齐边界校验" }),
            },
        })
        .await
        .unwrap();
    broker.dispatcher_tick().await.unwrap();
    tokio::time::sleep(Duration::from_millis(120)).await;
    broker.dispatcher_tick().await.unwrap();

    let review2 = cp::get(dir.path(), "task", &task_id).unwrap();
    assert_eq!(review2["status"], "in_review");
    assert_eq!(review2["fencing_token"], 2);
    assert_eq!(review2["history_sessions"].as_array().unwrap().len(), 2);
    assert!(review2["history_sessions"].as_array().unwrap().contains(&json!(first_session)));
    assert!(review2["summary"].as_str().unwrap().contains("补齐边界校验"));
}

#[tokio::test]
async fn missing_cwd_binding_marks_needs_attention_without_retry() {
    let dir = tempfile::Builder::new().prefix("ad-nocwd.").tempdir_in("/tmp").unwrap();
    let broker = Arc::new(Broker::new(Workspace::default(), dir.path().join("state.json")));
    enable_settings(&broker, json!({ "enabled": true }));
    seed_workspace_with_folder(&broker, "ws-empty", "fld-empty", Path::new(""), json!({}));

    let Response::ControlPlaneReply { reply: created } = broker
        .try_handle(Request::ControlPlaneCommand {
            command: ControlPlaneCommand {
                v: 1,
                request_id: "550e8400-e29b-41d4-a716-446655440001".into(),
                op: "task.create".into(),
                args: json!({
                    "title": "无目录任务",
                    "prompt": "检查",
                    "workspace": "ws-empty",
                    "folder": "fld-empty",
                    "constraints": {}
                }),
            },
        })
        .await
        .unwrap()
    else {
        panic!("expected reply");
    };
    let task_id = created["entity_id"].as_str().unwrap().to_owned();
    broker.dispatcher_tick().await.unwrap();

    let item = cp::get(dir.path(), "task", &task_id).unwrap();
    assert_eq!(item["status"], "needs_attention");
    assert_eq!(item["attention_reason"], "missing_project_cwd_binding");
}

#[tokio::test]
async fn quota_exhausted_records_quota_stop_and_marks_needs_attention() {
    let dir = tempfile::Builder::new().prefix("ad-quota.").tempdir_in("/tmp").unwrap();
    let project = dir.path().join("repo");
    std::fs::create_dir_all(&project).unwrap();

    let broker = Arc::new(Broker::new(Workspace::default(), dir.path().join("state.json")));
    enable_settings(&broker, json!({ "enabled": true, "default_agent": "codex", "default_isolation": "none" }));
    seed_workspace_with_folder(&broker, "ws-q", "fld-q", &project, json!({}));

    let proj = project.clone();
    broker.set_dispatch_selector(Arc::new(move |_| {
        let cwd = proj.clone();
        Box::pin(async move {
            Ok(json!({
                "selected": {
                    "machine": "local",
                    "agent": "codex",
                    "model": null,
                    "cwd": cwd,
                    "resource_scope": "local",
                }
            }))
        })
    }));
    install_mock_runtime(&broker, dir.path().to_path_buf(), false, true);

    let Response::ControlPlaneReply { reply: created } = broker
        .try_handle(Request::ControlPlaneCommand {
            command: ControlPlaneCommand {
                v: 1,
                request_id: "550e8400-e29b-41d4-a716-446655440002".into(),
                op: "task.create".into(),
                args: json!({
                    "title": "额度测试",
                    "prompt": "触发额度耗尽",
                    "workspace": "ws-q",
                    "folder": "fld-q",
                    "constraints": { "isolation": "none" }
                }),
            },
        })
        .await
        .unwrap()
    else {
        panic!("expected reply");
    };
    let task_id = created["entity_id"].as_str().unwrap().to_owned();

    broker.dispatcher_tick().await.unwrap();
    tokio::time::sleep(Duration::from_millis(120)).await;
    broker.dispatcher_tick().await.unwrap();

    let item = cp::get(dir.path(), "task", &task_id).unwrap();
    assert_eq!(item["status"], "needs_attention");
    assert_eq!(item["attention_reason"], "quota_exhausted");
    let stops = cp::list(dir.path(), "quota_stop", None, None).unwrap();
    assert!(!stops.as_array().unwrap().is_empty());
}

#[tokio::test]
async fn dual_node_remote_delegation_over_unix_socket_runs_on_worker() {
    let leader_dir = tempfile::Builder::new().prefix("ad-lead.").tempdir_in("/tmp").unwrap();
    let worker_dir = tempfile::Builder::new().prefix("ad-work.").tempdir_in("/tmp").unwrap();
    let worker_repo = worker_dir.path().join("repo");
    std::fs::create_dir_all(&worker_repo).unwrap();

    let leader = Arc::new(Broker::new(Workspace::default(), leader_dir.path().join("state.json")));
    let worker = Arc::new(Broker::new(Workspace::default(), worker_dir.path().join("state.json")));

    enable_settings(&leader, json!({ "enabled": true, "default_agent": "codex", "default_isolation": "none" }));
    enable_settings(&worker, json!({ "enabled": false, "accept_remote_dispatch": true, "default_agent": "codex", "default_isolation": "none" }));
    // dispatch.accept wakes the worker's dispatcher even with auto-dispatch disabled.
    // Keep the mock turn running until both the task and its session have been checked.
    install_mock_runtime(&worker, worker_dir.path().to_path_buf(), false, false);

    // Bind worker at leader's `run/r-worker.sock`.
    std::fs::create_dir_all(leader_dir.path().join("run")).unwrap();
    let remote_sock = texo_proto::paths::remote_socket_in(&leader_dir.path().join("run"), "worker");
    let listener = UnixListener::bind(&remote_sock).unwrap();
    let worker_srv = tokio::spawn(worker.clone().serve(listener));
    leader.remotes.insert_test_up_remote("worker");

    seed_workspace_with_folder(
        &leader,
        "ws-r",
        "fld-r",
        Path::new(""),
        json!({ "worker": worker_repo.display().to_string() }),
    );
    let wr = worker_repo.clone();
    leader.set_dispatch_selector(Arc::new(move |input| {
        let cwd = wr.clone();
        assert_eq!(input["candidates"][0]["machine"], "worker");
        Box::pin(async move {
            Ok(json!({
                "selected": {
                    "machine": "worker",
                    "agent": "codex",
                    "model": null,
                    "cwd": cwd,
                    "resource_scope": "worker-scope",
                }
            }))
        })
    }));

    // Create task on leader and sync pending op into worker (simulating E2EE sync).
    let Response::ControlPlaneReply { reply: created } = leader
        .try_handle(Request::ControlPlaneCommand {
            command: ControlPlaneCommand {
                v: 1,
                request_id: "550e8400-e29b-41d4-a716-446655440003".into(),
                op: "task.create".into(),
                args: json!({
                    "title": "远端执行",
                    "prompt": "在远端运行",
                    "workspace": "ws-r",
                    "folder": "fld-r",
                    "constraints": { "isolation": "none" }
                }),
            },
        })
        .await
        .unwrap()
    else {
        panic!("expected reply");
    };
    let task_id = created["entity_id"].as_str().unwrap().to_owned();
    cp::apply_incoming(worker_dir.path(), &cp::pending(leader_dir.path(), 256).unwrap()).unwrap();

    // Leader selects worker and delegates over Unix socket `dispatch.accept`.
    leader.dispatcher_tick().await.unwrap();
    let worker_scope = worker.creation_scope().unwrap();
    let running_on_worker = cp::get(worker_dir.path(), "task", &task_id).unwrap();
    assert_eq!(running_on_worker["status"], "running");
    assert_eq!(running_on_worker["runner_node"], worker_scope);
    let session = SessionId::from_raw(running_on_worker["session_id"].as_str().unwrap());
    let turn = worker.supervision_answer(&session).await.unwrap();
    assert_eq!(turn["status"], "running");
    assert_eq!(turn["request_id"], running_on_worker["creation_request_id"]);
    assert_eq!(turn["prompt"], "在远端运行");

    // Worker completes the task locally without Leader involvement.
    complete_mock_turn(worker_dir.path(), &session, turn["prompt"].as_str().unwrap());
    worker.dispatcher_tick().await.unwrap();
    let review = cp::get(worker_dir.path(), "task", &task_id).unwrap();
    assert_eq!(review["status"], "in_review");
    assert_eq!(review["session_id"], running_on_worker["session_id"]);
    assert!(review["summary"].as_str().unwrap().contains("在远端运行"));

    worker_srv.abort();
}

#[tokio::test]
async fn startup_reconciliation_marks_unconfirmed_claim_as_needs_attention_without_replay() {
    let dir = tempfile::Builder::new().prefix("ad-rec.").tempdir_in("/tmp").unwrap();
    let broker = Arc::new(Broker::new(Workspace::default(), dir.path().join("state.json")));
    let node = broker.creation_scope().unwrap();

    let Response::ControlPlaneReply { reply: created } = broker
        .try_handle(Request::ControlPlaneCommand {
            command: ControlPlaneCommand {
                v: 1,
                request_id: "550e8400-e29b-41d4-a716-446655440004".into(),
                op: "task.create".into(),
                args: json!({
                    "title": "恢复测试",
                    "prompt": "崩溃前已认领",
                    "workspace": "ws-rec",
                    "constraints": {}
                }),
            },
        })
        .await
        .unwrap()
    else {
        panic!("expected reply");
    };
    let task_id = created["entity_id"].as_str().unwrap().to_owned();
    let cid = tasks::dispatch_creation_id(&task_id, 1);

    // Simulate crash right after claim, before session creation.
    broker
        .try_handle(Request::ControlPlaneCommand {
            command: ControlPlaneCommand {
                v: 1,
                request_id: "claim-crash".into(),
                op: "task.claim".into(),
                args: json!({
                    "id": task_id,
                    "runner_node": node,
                    "creation_request_id": cid,
                    "local_only": true
                }),
            },
        })
        .await
        .unwrap();

    broker.reconcile_startup().await.unwrap();
    let after = cp::get(dir.path(), "task", &task_id).unwrap();
    assert_eq!(after["status"], "needs_attention");
    assert_eq!(after["attention_reason"], "dispatch_interrupted_before_confirm");
}
