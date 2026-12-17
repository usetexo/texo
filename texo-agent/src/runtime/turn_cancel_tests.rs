//! Actual handler / Store / Turn / Commands / desktop bridge, with controlled
//! tasks and private roots. No provider, App, Core service or credentials.
use super::*;
use crate::turn_cancel::{Error, Outcome, Reason, Request};

fn request(n: u32, turn: &str) -> Request {
    Request {
        request_id: format!("{n:08x}-0000-4000-8000-000000000000"),
        runtime_epoch: "runtime-a".into(),
        expected_turn_id: turn.into(),
    }
}
fn private_store() -> (tempfile::TempDir, Store) {
    let root = tempfile::tempdir().unwrap();
    let mut s = Store::open(root.path().join("session"), root.path(), false).unwrap();
    s.state.turn_cancel_receipts.start("runtime-a", "session-a");
    s.state.turn_id = Some("turn-a".into());
    s.save().unwrap();
    (root, s)
}
fn controlled_turn(id: &str) -> (Turn, watch::Receiver<bool>) {
    let (cancel, rx) = watch::channel(false);
    let (controls, _) = mpsc::unbounded_channel();
    (
        Turn {
            task: tokio::spawn(std::future::pending()),
            cancel,
            turn_id: Some(id.into()),
            turn_only_cancel: Default::default(),
            controls,
            pending_approval: Default::default(),
            pending_question: Default::default(),
            prioritized_control: false,
        },
        rx,
    )
}
struct Services {
    commands: crate::commands::Commands,
    browser: crate::browser::Bridge,
    computer: crate::browser::Bridge,
    has_hooks: bool,
    worker: bool,
}
impl Default for Services {
    fn default() -> Self {
        Self {
            commands: Default::default(),
            browser: Default::default(),
            computer: crate::browser::Bridge::computer(),
            has_hooks: false,
            worker: false,
        }
    }
}
impl Services {
    fn view(&self) -> TurnCancelServices<'_> {
        TurnCancelServices {
            commands: &self.commands,
            browser: &self.browser,
            computer: &self.computer,
            has_hooks: self.has_hooks,
            worker: self.worker,
        }
    }
}
fn execute(s: &mut Store, t: &Turn, v: &Services, r: &Request) -> crate::turn_cancel::Receipt {
    execute_turn_cancel(s, Some(t), v.view(), "runtime-a", r, Store::save).unwrap()
}
fn call() -> Call {
    Call {
        id: "tool-a".into(),
        name: "shell".into(),
        arguments: json!({"command":"not executed"}),
    }
}

#[tokio::test]
async fn turn_cancel_marks_only_original_flag_and_duplicate_is_read_only() {
    let (_root, mut s) = private_store();
    let (t, mut rx) = controlled_turn("turn-a");
    let v = Services::default();
    let r = request(1, "turn-a");
    let receipt = execute(&mut s, &t, &v, &r);
    assert_eq!(receipt.outcome, Outcome::CancelMarked);
    assert_eq!(receipt.reason, Reason::Marked);
    assert!(*rx.borrow_and_update());
    assert_eq!(execute(&mut s, &t, &v, &r), receipt);
    assert!(!rx.has_changed().unwrap());
    let other = request(1, "turn-b");
    assert_eq!(
        execute_turn_cancel(&mut s, Some(&t), v.view(), "runtime-a", &other, Store::save),
        Err(Error::RequestConflict)
    );
    assert!(!rx.has_changed().unwrap());
    let mut changed_epoch = r.clone();
    changed_epoch.runtime_epoch = "runtime-b".into();
    assert_eq!(
        execute_turn_cancel(
            &mut s,
            Some(&t),
            v.view(),
            "runtime-a",
            &changed_epoch,
            Store::save
        ),
        Err(Error::RequestConflict)
    );
    assert!(!rx.has_changed().unwrap());
    assert_eq!(s.state.turn_cancel_receipts.query(&r).unwrap(), receipt);
    let old_version = rx.borrow_and_update().to_owned();
    assert!(old_version);
    // A natural terminal does not alter this request's flag receipt.
    s.event("turn_completed", json!({})).unwrap();
    assert_eq!(s.state.turn_cancel_receipts.query(&r).unwrap(), receipt);
    t.task.abort();
}
#[tokio::test]
async fn turn_cancel_exact_instance_and_store_identity_are_both_required() {
    for mismatch in ["store", "instance", "none"] {
        let (_root, mut s) = private_store();
        let (t, rx) = controlled_turn(if mismatch == "instance" {
            "turn-b"
        } else {
            "turn-a"
        });
        let v = Services::default();
        let r = request(2, "turn-a");
        if mismatch == "store" {
            s.state.turn_id = Some("turn-b".into());
        }
        let turn = if mismatch == "none" { None } else { Some(&t) };
        let receipt =
            execute_turn_cancel(&mut s, turn, v.view(), "runtime-a", &r, Store::save).unwrap();
        assert_eq!(receipt.outcome, Outcome::NotApplied);
        assert!(!*rx.borrow());
        t.task.abort();
    }
}
#[tokio::test]
async fn turn_cancel_t1_to_t2_to_t1_aba_cannot_reapply_a_rejected_uuid() {
    let (_root, mut s) = private_store();
    let (t2, rx2) = controlled_turn("turn-b");
    let v = Services::default();
    let r = request(3, "turn-a");
    s.state.turn_id = Some("turn-b".into());
    let rejected = execute(&mut s, &t2, &v, &r);
    assert_eq!(rejected.outcome, Outcome::NotApplied);
    assert!(!*rx2.borrow());
    t2.task.abort();
    let (t1, rx1) = controlled_turn("turn-a");
    s.state.turn_id = Some("turn-a".into());
    assert_eq!(execute(&mut s, &t1, &v, &r), rejected);
    assert!(!*rx1.borrow());
    t1.task.abort();
}
#[tokio::test]
async fn turn_cancel_query_before_execute_is_unknown_not_a_fence() {
    let (_root, mut s) = private_store();
    let (t, rx) = controlled_turn("turn-a");
    let v = Services::default();
    let r = request(4, "turn-a");
    let before = serde_json::to_value(&s.state.turn_cancel_receipts).unwrap();
    assert_eq!(
        s.state.turn_cancel_receipts.query(&r).unwrap().outcome,
        Outcome::Unknown
    );
    assert_eq!(
        serde_json::to_value(&s.state.turn_cancel_receipts).unwrap(),
        before
    );
    assert_eq!(execute(&mut s, &t, &v, &r).outcome, Outcome::CancelMarked);
    assert!(*rx.borrow());
    t.task.abort();
}
#[tokio::test]
async fn turn_cancel_refuses_pending_queue_ongoing_hooks_workers_and_existing_cancel() {
    for kind in ["pending", "queued", "ongoing", "hooks", "worker", "already"] {
        let (_root, mut s) = private_store();
        let (t, rx) = controlled_turn("turn-a");
        let mut v = Services::default();
        match kind {
            "pending" => s.state.pending.push(call()),
            "queued" => s.state.queued.push(Message::text("user", "private queued")),
            "ongoing" => {
                crate::activity::update(&mut s.state.activity,&json!({"action":"start","objective":"private fixture","stop_condition":"fixture stops","interval_seconds":1})).unwrap();
            }
            "hooks" => v.has_hooks = true,
            "worker" => v.worker = true,
            _ => t.request_cancel(),
        }
        let state = serde_json::to_value(&s.state.activity).unwrap();
        let pending = s.state.pending.len();
        let queued = s.state.queued.len();
        assert_eq!(
            execute(&mut s, &t, &v, &request(5, "turn-a")).outcome,
            Outcome::NotApplied,
            "{kind}"
        );
        assert_eq!(*rx.borrow(), kind == "already");
        assert_eq!(s.state.pending.len(), pending);
        assert_eq!(s.state.queued.len(), queued);
        assert_eq!(serde_json::to_value(&s.state.activity).unwrap(), state);
        t.task.abort();
    }
}
#[tokio::test]
async fn turn_cancel_never_calls_global_command_stop() {
    let (_root, mut s) = private_store();
    let (t, rx) = controlled_turn("turn-a");
    let v = Services::default();
    let job = v
        .commands
        .start(&s.dir, std::future::pending::<Result<Value>>(), 0, false)
        .await
        .unwrap();
    let id = job["command_id"].as_str().unwrap();
    assert_eq!(
        execute(&mut s, &t, &v, &request(6, "turn-a")).outcome,
        Outcome::NotApplied
    );
    assert!(!*rx.borrow());
    assert_eq!(v.commands.running(), vec![id.to_owned()]);
    v.commands.stop(id).unwrap();
    t.task.abort();
}
#[tokio::test]
async fn turn_cancel_refuses_actual_browser_and_computer_pending_without_cancelling_them() {
    for computer in [false, true] {
        let (_root, s) = private_store();
        let store = Arc::new(Mutex::new(s));
        let (t, rx) = controlled_turn("turn-a");
        let v = Services::default();
        let bridge = if computer {
            v.computer.clone()
        } else {
            v.browser.clone()
        };
        bridge.connect("a".repeat(32), true).unwrap();
        let owner = bridge.clone();
        let own_store = store.clone();
        let task = tokio::spawn(async move {
            owner
                .execute(
                    own_store,
                    &Call {
                        id: "host-call".into(),
                        name: if computer { "computer" } else { "browser" }.into(),
                        arguments: json!({}),
                    },
                )
                .await
        });
        for _ in 0..10000 {
            if bridge.has_pending() {
                break;
            }
            tokio::task::yield_now().await;
        }
        assert!(bridge.has_pending());
        let receipt = execute(&mut store.lock().unwrap(), &t, &v, &request(7, "turn-a"));
        assert_eq!(receipt.outcome, Outcome::NotApplied);
        assert!(!*rx.borrow());
        assert!(bridge.has_pending());
        task.abort();
        let _ = task.await;
        t.task.abort();
    }
}
#[tokio::test]
async fn turn_cancel_claim_save_failure_is_unknown_and_cannot_replay_after_storage_recovers() {
    let (_root, mut s) = private_store();
    let (t, rx) = controlled_turn("turn-a");
    let v = Services::default();
    let r = request(8, "turn-a");
    let fault = s.dir.join("texo-agent-state.json.tmp");
    std::fs::create_dir(&fault).unwrap();
    let first = execute(&mut s, &t, &v, &r);
    assert_eq!(first.outcome, Outcome::Unknown);
    assert_eq!(first.reason, Reason::StorageUnconfirmed);
    assert!(!*rx.borrow());
    std::fs::remove_dir(fault).unwrap();
    assert_eq!(execute(&mut s, &t, &v, &r), first);
    assert!(!*rx.borrow());
    t.task.abort();
}
#[tokio::test]
async fn turn_cancel_post_flag_commit_failure_is_unknown_never_not_applied_or_replayed() {
    let (_root, mut s) = private_store();
    let (t, mut rx) = controlled_turn("turn-a");
    let v = Services::default();
    let r = request(9, "turn-a");
    let fault = s.dir.join("texo-agent-state.json.tmp");
    let mut saves = 0;
    let first = execute_turn_cancel(&mut s, Some(&t), v.view(), "runtime-a", &r, |s| {
        saves += 1;
        if saves == 2 {
            std::fs::create_dir(&fault)?;
        }
        s.save()
    })
    .unwrap();
    assert_eq!(saves, 2);
    assert!(*rx.borrow_and_update());
    assert_eq!(first.outcome, Outcome::Unknown);
    assert_eq!(first.reason, Reason::StorageUnconfirmed);
    std::fs::remove_dir(fault).unwrap();
    assert_eq!(execute(&mut s, &t, &v, &r), first);
    assert!(!rx.has_changed().unwrap());
    s.save().unwrap();
    let loaded = crate::snapshot::load(&s.dir.join("texo-agent-state.json")).unwrap();
    let ledger: crate::turn_cancel::Ledger =
        serde_json::from_value(loaded["turn_cancel_receipts"].clone()).unwrap();
    assert_eq!(ledger.query(&r).unwrap(), first);
    t.task.abort();
}
#[tokio::test]
async fn turn_cancel_restarted_epoch_never_reconstructs_or_marks_the_old_target() {
    let (_root, mut s) = private_store();
    let (t, mut rx) = controlled_turn("turn-a");
    let v = Services::default();
    let r = request(10, "turn-a");
    execute(&mut s, &t, &v, &r);
    rx.borrow_and_update();
    t.task.abort();
    // Even an identical turn ID in a fresh task instance cannot revive an old
    // epoch. The new task starts with an unmarked original watch flag.
    let (t, mut rx) = controlled_turn("turn-a");
    s.state.turn_cancel_receipts.start("runtime-b", "session-a");
    let query = s.state.turn_cancel_receipts.query(&r).unwrap();
    assert_eq!(query.outcome, Outcome::Unknown);
    assert_eq!(query.reason, Reason::RuntimeChanged);
    let stale =
        execute_turn_cancel(&mut s, Some(&t), v.view(), "runtime-b", &r, Store::save).unwrap();
    assert_eq!(stale.outcome, Outcome::Unknown);
    assert!(!rx.has_changed().unwrap());
    assert!(!*rx.borrow_and_update());
    t.task.abort();
}
#[tokio::test]
async fn turn_cancel_scoped_cleanup_keeps_later_queue_legacy_global_cancel_still_discards() {
    let (_root, mut s) = private_store();
    let (t, rx) = controlled_turn("turn-a");
    let v = Services::default();
    execute(&mut s, &t, &v, &request(11, "turn-a"));
    s.state
        .queued
        .push(Message::text("user", "after scoped stop"));
    settle_cancelled_queue(&mut s, t.turn_only_cancel.load(Ordering::SeqCst));
    assert_eq!(s.state.queued.len(), 1);
    // Both round admission and final_status use this same original Store-lock
    // drain guard, so a late response cannot absorb a later user's input.
    assert!(!take_turn_queue(&mut s, &rx, &t.turn_only_cancel));
    assert_eq!(s.state.queued.len(), 1);
    t.request_cancel();
    settle_cancelled_queue(&mut s, t.turn_only_cancel.load(Ordering::SeqCst));
    assert!(s.state.queued.is_empty());
    assert_eq!(s.state.messages.last().unwrap().text, "after scoped stop");
    t.task.abort();
}
#[tokio::test]
async fn turn_cancel_capacity_never_evicts_and_old_receipts_remain_read_only() {
    let (_root, mut s) = private_store();
    let (t, mut rx) = controlled_turn("turn-a");
    let v = Services::default();
    for n in 0..256 {
        // Target mismatch is a real permanent not-applied result, and consumes
        // capacity exactly as a marked or storage-unknown request does.
        assert_eq!(
            execute(&mut s, &t, &v, &request(n, "turn-b")).outcome,
            Outcome::NotApplied
        );
    }
    assert!(!*rx.borrow_and_update());
    let before = serde_json::to_value(&s.state.turn_cancel_receipts).unwrap();
    assert_eq!(
        execute_turn_cancel(
            &mut s,
            Some(&t),
            v.view(),
            "runtime-a",
            &request(256, "turn-a"),
            Store::save
        ),
        Err(Error::Capacity)
    );
    assert_eq!(
        serde_json::to_value(&s.state.turn_cancel_receipts).unwrap(),
        before
    );
    assert_eq!(
        execute(&mut s, &t, &v, &request(0, "turn-b")).outcome,
        Outcome::NotApplied
    );
    assert!(!rx.has_changed().unwrap());
    t.task.abort();
}
#[tokio::test]
async fn turn_cancel_invalid_identifiers_do_not_claim_mark_or_echo_arbitrary_text() {
    let (_root, s) = private_store();
    let store = Arc::new(Mutex::new(s));
    let (t, rx) = controlled_turn("turn-a");
    let v = Services::default();
    let mut r = request(257, "turn-a");
    r.expected_turn_id = "private arbitrary text\n/path".into();
    let before = serde_json::to_value(&store.lock().unwrap().state.turn_cancel_receipts).unwrap();
    let result = execute_turn_cancel(
        &mut store.lock().unwrap(),
        Some(&t),
        v.view(),
        "runtime-a",
        &r,
        Store::save,
    );
    assert_eq!(result, Err(Error::InvalidRequest));
    emit_turn_cancel_result(&store, &r, result).unwrap();
    assert!(!*rx.borrow());
    assert_eq!(
        serde_json::to_value(&store.lock().unwrap().state.turn_cancel_receipts).unwrap(),
        before
    );
    let events = std::fs::read_to_string(store.lock().unwrap().dir.join("events.jsonl")).unwrap();
    let row: Value = serde_json::from_str(events.lines().last().unwrap()).unwrap();
    assert_eq!(row["type"], "turn_cancel_error");
    assert_eq!(row["code"], "invalid_request");
    assert!(row.get("request").is_none());
    assert!(!events.contains("private arbitrary"));
    t.task.abort();
}
#[tokio::test]
async fn turn_cancel_store_lock_orders_tool_registration_against_marking() {
    for cancel_first in [true, false] {
        let (_root, s) = private_store();
        let store = Arc::new(Mutex::new(s));
        let (t, rx) = controlled_turn("turn-a");
        let v = Services::default();
        let r = request(12, "turn-a");
        let flag = t.turn_only_cancel.clone();
        let registered = Arc::new(AtomicBool::new(false));
        let wrote = registered.clone();
        let own = store.clone();
        let tool_cancel = rx.clone();
        let (go, gate) = tokio::sync::oneshot::channel();
        let worker = tokio::spawn(async move {
            gate.await.unwrap();
            let mut s = own.lock().unwrap();
            let admitted = register_turn_response(&mut s, &tool_cancel, &flag, &[call()], |_| {
                wrote.store(true, Ordering::SeqCst);
                Ok(())
            })
            .unwrap();
            admitted
        });
        if cancel_first {
            assert_eq!(
                execute(&mut store.lock().unwrap(), &t, &v, &r).outcome,
                Outcome::CancelMarked
            );
            go.send(()).unwrap();
            assert!(!worker.await.unwrap());
            assert!(!registered.load(Ordering::SeqCst));
            assert!(store.lock().unwrap().state.pending.is_empty());
        } else {
            go.send(()).unwrap();
            assert!(worker.await.unwrap());
            assert!(registered.load(Ordering::SeqCst));
            assert_eq!(
                execute(&mut store.lock().unwrap(), &t, &v, &r).outcome,
                Outcome::NotApplied
            );
            assert!(!*rx.borrow());
        }
        t.task.abort();
    }
}
#[tokio::test]
async fn turn_cancel_receipt_is_written_by_original_event_log_without_claiming_terminal() {
    let (_root, s) = private_store();
    let store = Arc::new(Mutex::new(s));
    let (t, rx) = controlled_turn("turn-a");
    let v = Services::default();
    let r = request(13, "turn-a");
    let result = execute_turn_cancel(
        &mut store.lock().unwrap(),
        Some(&t),
        v.view(),
        "runtime-a",
        &r,
        Store::save,
    );
    emit_turn_cancel_result(&store, &r, result).unwrap();
    assert!(*rx.borrow());
    let events = std::fs::read_to_string(store.lock().unwrap().dir.join("events.jsonl")).unwrap();
    let rows = events
        .lines()
        .map(|l| serde_json::from_str::<Value>(l).unwrap())
        .collect::<Vec<_>>();
    let receipt = rows
        .iter()
        .find(|r| r["type"] == "turn_cancel_receipt")
        .unwrap();
    assert_eq!(receipt["request"]["expected_turn_id"], "turn-a");
    assert_eq!(receipt["outcome"], "cancel_marked");
    assert!(!rows.iter().any(|r| matches!(
        r["type"].as_str(),
        Some("turn_completed" | "turn_cancelled" | "turn_failed")
    )));
    t.task.abort();
}
#[test]
fn turn_cancel_protocol_is_finite_and_legacy_unit_cancel_is_unchanged() {
    assert!(matches!(
        serde_json::from_value::<Input>(json!({"type":"cancel"})).unwrap(),
        Input::Cancel
    ));
    for kind in ["cancel_turn", "cancel_turn_query"] {
        let mut raw = serde_json::to_value(request(14, "turn-a")).unwrap();
        raw["type"] = kind.into();
        assert!(serde_json::from_value::<Input>(raw.clone()).is_ok());
        raw["text"] = "forbidden".into();
        assert!(serde_json::from_value::<Input>(raw).is_err());
    }
    // Legacy serde unit variants ignore extra fields; preserve that exact raw
    // behavior. Callers must use the new discriminator/capability, never attach
    // target fields to a legacy global Cancel as a compatibility fallback.
    assert!(matches!(
        serde_json::from_value::<Input>(json!({"type":"cancel","expected_turn_id":"turn-a"}))
            .unwrap(),
        Input::Cancel
    ));
}

#[test]
fn turn_cancel_receipts_remain_finite_metadata_through_original_envelope_and_replay() {
    use texo_agent_protocol::{compact_history, envelope, should_emit};
    let fields = json!({"request":{"request_id":"00000000-0000-4000-8000-000000000001","runtime_epoch":"runtime-a","expected_turn_id":"turn-a"},"session_id":"session-a","outcome":"cancel_marked","reason":"marked"});
    assert!(should_emit("turn_cancel_receipt", &fields));
    let receipt = envelope("turn_cancel_receipt", fields.clone(), 9);
    let wire = receipt.to_string();
    let replay = compact_history(&[wire.as_str()]);
    assert_eq!(replay, vec![wire]);
    let restored: Value = serde_json::from_str(&replay[0]).unwrap();
    assert_eq!(restored["request"], fields["request"]);
    assert_eq!(restored["outcome"], "cancel_marked");
    assert!(restored.get("turn_cancelled").is_none());
    assert!(restored.get("consumed").is_none());
}
