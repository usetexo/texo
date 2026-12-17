use super::*;

pub(crate) struct TestRoot(pub std::path::PathBuf);
impl TestRoot {
    pub(crate) fn new() -> Self {
        let path = std::env::temp_dir().join(format!("texo-cp-{}", host::new_uuid()));
        fs::create_dir_all(&path).unwrap();
        Self(path)
    }
}
impl Drop for TestRoot {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn op(
    id: &str,
    actor: &str,
    counter: i64,
    collection: &str,
    fence: i64,
    fields: Value,
) -> Operation {
    Operation {
        kind: KIND.into(),
        id: id.into(),
        actor: actor.into(),
        counter,
        collection: collection.into(),
        entity_id: "entity".into(),
        fencing_token: fence,
        updated_ms: 100,
        fields,
    }
}

fn permutations<T: Clone>(items: &[T]) -> Vec<Vec<T>> {
    if items.is_empty() {
        return vec![vec![]];
    }
    let mut result = Vec::new();
    for i in 0..items.len() {
        let mut rest = items.to_vec();
        let first = rest.remove(i);
        for mut tail in permutations(&rest) {
            tail.insert(0, first.clone());
            result.push(tail);
        }
    }
    result
}

#[test]
fn validates_wire_contract_and_bounds_without_creating_databases() {
    let good = op("a", "node", 0, "task", 0, json!({}));
    assert!(good.valid());
    for (key, value) in [
        ("kind", json!("future")),
        ("id", json!(" ")),
        ("actor", json!("")),
        ("counter", json!(-1)),
        ("collection", json!("tasks")),
        ("entity_id", json!("")),
        ("entity_id", json!("x".repeat(161))),
        ("fields", json!([])),
        ("fields", json!({"huge":"x".repeat(MAX_FIELDS_BYTES)})),
        ("fields", json!({"fencing_token":4})),
        ("fencing_token", json!(-1)),
        ("updated_ms", json!(-1)),
    ] {
        let mut v = serde_json::to_value(&good).unwrap();
        v[key] = value;
        assert!(
            !serde_json::from_value::<Operation>(v).unwrap().valid(),
            "{key}"
        );
    }
    let mut unicode = good.clone();
    unicode.entity_id = "界".repeat(160);
    assert!(unicode.valid());
    let root = TestRoot::new();
    assert!(
        mutate(
            &root.0,
            &json!({"actor":"n","collection":"task","entity_id":"e","fields":[]})
        )
        .is_err()
    );
    assert!(!db_path(&root.0).exists());
}

#[test]
fn dispatch_crud_filters_summary_and_physical_isolation() {
    let root = TestRoot::new();
    assert_eq!(get(&root.0, "task", "missing").unwrap(), Value::Null);
    assert_eq!(list(&root.0, "task", None, None).unwrap(), json!([]));
    assert_eq!(summary(&root.0).unwrap()["queued"], 0);
    assert!(!host::host_dir(&root.0).exists());
    for status in ["queued", "running", "needs_attention", "in_review", "done"] {
        let result = crate::dispatch(
            json!({"method":"cp_mutate","root":root.0,"actor":"n","collection":"task",
            "entity_id":status,"fields":{"status":status,"workspace":"w"}}),
        )
        .unwrap();
        assert!(result["op_id"].as_str().unwrap().len() == 36);
        assert_eq!(result["entity"]["status"], status);
    }
    mutate(
        &root.0,
        &json!({"actor":"n","collection":"escalation","entity_id":"e","fields":{"status":"open"}}),
    )
    .unwrap();
    for (id, expires) in [("active", now_ms() + 60000), ("expired", 1)] {
        mutate(
            &root.0,
            &json!({"actor":"n","collection":"resource_lock","entity_id":id,
            "fields":{"holder_node":"n","expires_ms":expires}}),
        )
        .unwrap();
    }
    assert_eq!(
        crate::dispatch(
            json!({"method":"cp_get","root":root.0,"collection":"task","entity_id":"running"})
        )
        .unwrap()["status"],
        "running"
    );
    assert_eq!(crate::dispatch(json!({"method":"cp_list","root":root.0,"collection":"task","status":"running","workspace":"w"})).unwrap().as_array().unwrap().len(),1);
    assert_eq!(
        list(&root.0, "task", None, Some("absent")).unwrap(),
        json!([])
    );
    let s = crate::dispatch(json!({"method":"cp_summary","root":root.0})).unwrap();
    assert_eq!(
        s,
        json!({"queued":1,"running":1,"needs_attention":1,"in_review":1,"done":1,"open_escalations":1,"active_locks":1})
    );
    let conn = open(&root.0).unwrap();
    assert_eq!(
        conn.pragma_query_value::<String, _>(None, "journal_mode", |r| r.get(0))
            .unwrap(),
        "wal"
    );
    let plan: String = conn.query_row("EXPLAIN QUERY PLAN SELECT entity_json FROM cp_entities WHERE account='a' AND collection='task' AND entity_id='e'",[],|r|r.get(3)).unwrap();
    assert!(plan.contains("PRIMARY KEY"), "{plan}");
    let files: Vec<_> = fs::read_dir(host::host_dir(&root.0))
        .unwrap()
        .map(|e| e.unwrap().file_name().to_string_lossy().to_string())
        .collect();
    assert!(
        files.iter().all(|s| s.starts_with("control-plane.sqlite3")),
        "{files:?}"
    );
}

#[test]
fn lww_converges_for_all_orders_actor_and_id_ties_and_replays() {
    let ops = [
        op("a", "a", 7, "task", 0, json!({"title":"first","extra":1})),
        op("b", "b", 7, "task", 0, json!({"title":"second"})),
        op(
            "c",
            "b",
            7,
            "task",
            0,
            json!({"title":"winner","extra":null}),
        ),
        op("z", "z", 6, "task", 0, json!({"title":"old"})),
    ];
    for order in permutations(&ops) {
        let root = TestRoot::new();
        for op in &order {
            apply_incoming(&root.0, std::slice::from_ref(op)).unwrap();
        }
        let entity = get(&root.0, "task", "entity").unwrap();
        assert_eq!(entity["title"], "winner");
        assert_eq!(entity["extra"], Value::Null);
        assert!(!apply_incoming(&root.0, &order).unwrap());
        assert!(pending(&root.0, 256).unwrap().is_empty());
        assert_eq!(get(&root.0, "task", "entity").unwrap(), entity);
    }
}

#[test]
fn fences_all_collections_and_partial_updates_converge() {
    for (collection, field) in [
        ("task", "status"),
        ("escalation", "decision"),
        ("ha_state", "checkpoint"),
        ("resource_lock", "holder_node"),
    ] {
        let ops = [
            op(
                "old",
                "a",
                99,
                collection,
                2,
                json!({field:"old","title":"ordinary"}),
            ),
            op("new", "b", 1, collection, 3, json!({field:"new"})),
            op(
                "stale",
                "c",
                100,
                collection,
                2,
                json!({field:"stale","title":"latest"}),
            ),
            op(
                "partial",
                "d",
                0,
                collection,
                4,
                json!({"reason":"new lease"}),
            ),
        ];
        let mut expected = None;
        for order in permutations(&ops) {
            let root = TestRoot::new();
            apply_incoming(&root.0, &order).unwrap();
            let entity = get(&root.0, collection, "entity").unwrap();
            assert_eq!(entity["fencing_token"], 4);
            assert!(entity.get(field).is_none());
            assert_eq!(entity["title"], "latest");
            if let Some(ref expected) = expected {
                assert_eq!(&entity, expected);
            } else {
                expected = Some(entity);
            }
        }
        let root = TestRoot::new();
        apply_incoming(&root.0, &ops[..3]).unwrap();
        assert_eq!(get(&root.0, collection, "entity").unwrap()[field], "new");
        let same = op("same", "a", 2, collection, 3, json!({field:"same-fence"}));
        apply_incoming(&root.0, &[same]).unwrap();
        assert_eq!(
            get(&root.0, collection, "entity").unwrap()[field],
            "same-fence"
        );
    }
}

#[test]
fn quota_same_positive_window_is_conservative_even_after_wall_clock_expiry() {
    let ops = [
        op(
            "a",
            "a",
            1,
            "quota_stop",
            0,
            json!({"reset_at":100,"hard":true,"remaining":3}),
        ),
        op(
            "b",
            "b",
            20,
            "quota_stop",
            0,
            json!({"reset_at":100,"hard":false,"remaining":90}),
        ),
        op(
            "c",
            "c",
            30,
            "quota_stop",
            0,
            json!({"reset_at":100,"remaining":null}),
        ),
    ];
    for order in permutations(&ops) {
        let root = TestRoot::new();
        apply_incoming(&root.0, &order).unwrap();
        let e = get(&root.0, "quota_stop", "entity").unwrap();
        assert_eq!(e["hard"], true);
        assert_eq!(e["remaining"], 3);
    }
}

#[test]
fn quota_new_window_replaces_and_old_windows_cannot_return() {
    let ops = [
        op(
            "a",
            "z",
            99,
            "quota_stop",
            0,
            json!({"reset_at":100,"hard":true,"remaining":0,"old_only":1}),
        ),
        op(
            "b",
            "a",
            1,
            "quota_stop",
            0,
            json!({"reset_at":200,"hard":false,"remaining":100}),
        ),
        op(
            "c",
            "b",
            2,
            "quota_stop",
            0,
            json!({"reset_at":200,"remaining":70}),
        ),
    ];
    let mut expected = None;
    for order in permutations(&ops) {
        let root = TestRoot::new();
        apply_incoming(&root.0, &order).unwrap();
        let e = get(&root.0, "quota_stop", "entity").unwrap();
        assert_eq!(e["hard"], false);
        assert_eq!(e["remaining"], 70);
        assert!(e.get("old_only").is_none());
        if let Some(ref expected) = expected {
            assert_eq!(&e, expected);
        } else {
            expected = Some(e);
        }
    }
}

#[test]
fn account_partition_clock_ack_and_reopen() {
    let root = TestRoot::new();
    let input =
        json!({"actor":"node","collection":"task","entity_id":"entity","fields":{"title":"local"}});
    let local = mutate(&root.0, &input).unwrap();
    apply_incoming(
        &root.0,
        &[op("remote", "r", 50, "task", 0, json!({"title":"remote"}))],
    )
    .unwrap();
    let second = mutate(&root.0, &input).unwrap();
    assert_eq!(
        pending(&root.0, 256)
            .unwrap()
            .iter()
            .map(|o| o.counter)
            .max(),
        Some(51)
    );
    let ids = vec![
        local["op_id"].as_str().unwrap().into(),
        second["op_id"].as_str().unwrap().into(),
    ];
    fs::write(
        root.0.join("core-account.json"),
        br#"{"server":"s","email":"another"}"#,
    )
    .unwrap();
    assert_eq!(get(&root.0, "task", "entity").unwrap(), Value::Null);
    assert!(pending(&root.0, 256).unwrap().is_empty());
    assert_eq!(ack_partition(&root.0, &ids).unwrap(), ids);
    mutate(&root.0, &input).unwrap();
    assert_eq!(pending(&root.0, 256).unwrap()[0].counter, 1);
    fs::remove_file(root.0.join("core-account.json")).unwrap();
    assert_eq!(pending(&root.0, 256).unwrap().len(), 2);
    assert!(ack_partition(&root.0, &ids).unwrap().is_empty());
    assert!(ack_partition(&root.0, &ids).unwrap().is_empty());
    assert!(pending(&root.0, 256).unwrap().is_empty());
    assert_eq!(get(&root.0, "task", "entity").unwrap()["title"], "local");
}

#[test]
fn invalid_incoming_batch_is_atomic_and_clock_overflow_is_explicit() {
    let root = TestRoot::new();
    let valid = op("v", "a", 1, "task", 0, json!({"title":"valid"}));
    let mut invalid = valid.clone();
    invalid.counter = -1;
    assert!(apply_incoming(&root.0, &[valid, invalid]).is_err());
    assert!(!db_path(&root.0).exists());
    apply_incoming(&root.0, &[op("max", "a", i64::MAX, "task", 0, json!({}))]).unwrap();
    assert!(
        mutate(
            &root.0,
            &json!({"actor":"n","collection":"task","entity_id":"e","fields":{}})
        )
        .is_err()
    );
    assert!(pending(&root.0, 256).unwrap().is_empty());
}

#[test]
fn concurrent_local_mutations_have_unique_transactional_lamport_counters() {
    const ROUNDS: usize = 16;
    const WRITERS: usize = 32;
    const WRITES: usize = 4;
    for round in 0..ROUNDS {
        let root = TestRoot::new();
        let start = std::sync::Arc::new(std::sync::Barrier::new(WRITERS + 1));
        let threads: Vec<_> = (0..WRITERS)
            .map(|n| {
                let path = root.0.clone();
                let start = start.clone();
                std::thread::spawn(move || -> Result<()> {
                    start.wait();
                    for i in 0..WRITES {
                        mutate(
                            &path,
                            &json!({"actor":format!("n{n}"),"collection":"task",
                        "entity_id":format!("{n}-{i}"),"fields":{}}),
                        )?;
                    }
                    Ok(())
                })
            })
            .collect();
        start.wait();
        // Join every writer before inspecting failure or dropping its private root.
        let failures: Vec<_> = threads
            .into_iter()
            .filter_map(|thread| thread.join().expect("writer panicked").err())
            .collect();
        assert!(failures.is_empty(), "round {round}: {failures:?}");
        let mut counters: Vec<_> = pending(&root.0, 256)
            .unwrap()
            .iter()
            .map(|o| o.counter)
            .collect();
        counters.sort();
        assert_eq!(
            counters,
            (1..=(WRITERS * WRITES) as i64).collect::<Vec<_>>(),
            "round {round}"
        );
        assert_eq!(
            list(&root.0, "task", None, None)
                .unwrap()
                .as_array()
                .unwrap()
                .len(),
            WRITERS * WRITES
        );
    }
}

#[test]
fn lease_and_replica_keys_match_fixed_hmac_domains_and_ffi() {
    use base64::{Engine as _, engine::general_purpose::STANDARD as B64};
    let master = [9u8; 32];
    let index = sync_crypto::index_key(&master).unwrap();
    let lease = derive_lease_key(&*index, "task_claim", "t1");
    assert_eq!(
        lease,
        sync_crypto::entry_id(&*index, "texo-lease\nv1\ntask_claim\nt1").unwrap()
    );
    assert_eq!(lease.len(), 44);
    assert_eq!(B64.decode(&lease).unwrap().len(), 32);
    assert_ne!(lease, derive_lease_key(&*index, "escalation_resolve", "t1"));
    assert_eq!(
        control_plane_replica_key(&*index, "o1"),
        sync_crypto::entry_id(&*index, "control-plane-op\nv1\no1").unwrap()
    );
    assert_ne!(
        control_plane_replica_key(&*index, "o1"),
        crate::sync_codec::canonical_key(&*index, "o1")
    );
    assert_eq!(crate::dispatch(json!({"method":"cp_derive_lease_key","masterKey":B64.encode(master),"namespace":"task_claim","id":"t1"})).unwrap()["leaseKey"],lease);
    assert!(crate::dispatch(json!({"method":"cp_derive_lease_key","masterKey":B64.encode([1]),"namespace":"n","id":"i"})).is_err());
}

#[test]
fn conflicting_ids_and_failed_outbox_insertion_roll_back_the_whole_mutation() {
    let root = TestRoot::new();
    let first = op("same-id", "a", 5, "task", 0, json!({"title":"original"}));
    apply_incoming(&root.0, &[first.clone()]).unwrap();
    let conflicting = Operation {
        fields: json!({"title":"changed"}),
        ..first
    };
    assert!(apply_incoming(&root.0, &[conflicting]).is_err());
    let conn = open(&root.0).unwrap();
    conn.execute_batch("CREATE TRIGGER reject_outbox BEFORE INSERT ON cp_pending BEGIN SELECT RAISE(ABORT,'injected failure'); END;").unwrap();
    let input = json!({"actor":"local","collection":"task","entity_id":"entity","fields":{"title":"local"}});
    assert!(mutate(&root.0, &input).is_err());
    assert_eq!(
        clock(&conn, &host::account_fingerprint(&root.0)).unwrap(),
        5
    );
    assert_eq!(get(&root.0, "task", "entity").unwrap()["title"], "original");
    assert_eq!(
        conn.query_row("SELECT COUNT(*) FROM cp_ops", [], |r| r.get::<_, i64>(0))
            .unwrap(),
        1
    );
    conn.execute_batch("DROP TRIGGER reject_outbox").unwrap();
    mutate(&root.0, &input).unwrap();
    assert_eq!(pending(&root.0, 64).unwrap()[0].counter, 6);
}

#[test]
fn quota_numeric_encoding_ties_converge() {
    let ops = [
        op(
            "a",
            "a",
            1,
            "quota_stop",
            0,
            json!({"reset_at":1,"remaining":1}),
        ),
        op(
            "b",
            "b",
            2,
            "quota_stop",
            0,
            json!({"reset_at":1,"remaining":1.0}),
        ),
    ];
    let mut expected = None;
    for order in permutations(&ops) {
        let root = TestRoot::new();
        apply_incoming(&root.0, &order).unwrap();
        let e = get(&root.0, "quota_stop", "entity").unwrap();
        if let Some(ref expected) = expected {
            assert_eq!(&e, expected);
        } else {
            expected = Some(e);
        }
    }
}

#[test]
fn quota_unknown_remaining_and_large_numbers_are_order_independent() {
    for fields in [
        vec![
            json!({"reset_at":1,"remaining":null}),
            json!({"reset_at":1}),
        ],
        vec![
            json!({"reset_at":1,"remaining":9007199254740993u64}),
            json!({"reset_at":1,"remaining":9007199254740992.0}),
            json!({"reset_at":1,"remaining":9007199254740994u64}),
        ],
    ] {
        let ops: Vec<_> = fields
            .into_iter()
            .enumerate()
            .map(|(i, f)| op(&i.to_string(), "n", i as i64, "quota_stop", 0, f))
            .collect();
        let mut expected = None;
        for order in permutations(&ops) {
            let root = TestRoot::new();
            apply_incoming(&root.0, &order).unwrap();
            let e = get(&root.0, "quota_stop", "entity").unwrap();
            if let Some(ref expected) = expected {
                assert_eq!(&e, expected);
            } else {
                expected = Some(e);
            }
        }
    }
    assert!(number_less(
        &json!(9007199254740992.0),
        &json!(9007199254740993u64)
    ));
    assert!(number_less(&json!(-1), &json!(u64::MAX)));
    assert!(number_less(&json!(-1.5), &json!(-1)));
}

#[test]
fn concurrent_process_writer_child() {
    use std::io::{Read, Write};
    let Some(root) = std::env::var_os("TEXO_CP_INIT_TEST_ROOT") else {
        return;
    };
    let actor = std::env::var("TEXO_CP_INIT_TEST_ACTOR").unwrap();
    println!("cp-ready");
    std::io::stdout().flush().unwrap();
    let mut start = [0u8];
    std::io::stdin().read_exact(&mut start).unwrap();
    for i in 0..4 {
        mutate(
            Path::new(&root),
            &json!({"actor":actor,"collection":"task",
            "entity_id":format!("{actor}-{i}"),"fields":{}}),
        )
        .unwrap();
    }
}

#[test]
fn concurrent_process_first_opens_initialize_once_and_keep_all_mutations() {
    use std::io::{BufRead, BufReader, Write};
    use std::process::{Command, Stdio};
    for round in 0..4 {
        let root = TestRoot::new();
        let mut children: Vec<_> = (0..8)
            .map(|n| {
                Command::new(std::env::current_exe().unwrap())
                    .args([
                        "--exact",
                        "control_plane::tests::concurrent_process_writer_child",
                        "--nocapture",
                    ])
                    .env("TEXO_CP_INIT_TEST_ROOT", &root.0)
                    .env("TEXO_CP_INIT_TEST_ACTOR", format!("process-{n}"))
                    .stdin(Stdio::piped())
                    .stdout(Stdio::piped())
                    .stderr(Stdio::piped())
                    .spawn()
                    .unwrap()
            })
            .collect();
        // All processes reach the same pre-open barrier before releasing any.
        for child in &mut children {
            let mut output = BufReader::new(child.stdout.take().unwrap());
            loop {
                let mut line = String::new();
                assert!(
                    output.read_line(&mut line).unwrap() > 0,
                    "child exited before ready"
                );
                if line.contains("cp-ready") {
                    break;
                }
            }
            child.stdout = Some(output.into_inner());
        }
        for child in &mut children {
            child.stdin.take().unwrap().write_all(b"1").unwrap();
        }
        let outputs: Vec<_> = children
            .into_iter()
            .map(|child| child.wait_with_output().unwrap())
            .collect();
        for output in outputs {
            assert!(
                output.status.success(),
                "round {round}: {}\n{}",
                String::from_utf8_lossy(&output.stdout),
                String::from_utf8_lossy(&output.stderr)
            );
        }
        let mut counters: Vec<_> = pending(&root.0, 256)
            .unwrap()
            .into_iter()
            .map(|op| op.counter)
            .collect();
        counters.sort();
        assert_eq!(counters, (1..=32).collect::<Vec<_>>(), "round {round}");
        assert_eq!(
            list(&root.0, "task", None, None)
                .unwrap()
                .as_array()
                .unwrap()
                .len(),
            32
        );
    }
}

#[test]
fn legacy_quota_replay_is_symmetric_and_requires_every_other_field_to_match() {
    let original = op(
        "q",
        "node",
        5,
        "quota_stop",
        1,
        json!({"remaining":31.900000000000006,"reset_at":100,"hard":false}),
    );
    let mut legacy = original.clone();
    legacy.fields["remaining"] = json!(31.90000000000001);
    let root = TestRoot::new();
    assert!(apply_incoming(&root.0, &[legacy.clone()]).unwrap());
    assert!(!apply_incoming(&root.0, &[original.clone()]).unwrap());
    for field in ["hard", "reset_at", "remaining"] {
        let mut conflict = original.clone();
        conflict.fields[field] = match field {
            "hard" => json!(true),
            "reset_at" => json!(101),
            _ => json!(32),
        };
        assert!(apply_incoming(&root.0, &[conflict]).is_err());
    }
    let mut other_actor = original;
    other_actor.actor = "other".into();
    assert!(apply_incoming(&root.0, &[other_actor]).is_err());
    assert_eq!(
        get(&root.0, "quota_stop", "entity").unwrap()["remaining"],
        legacy.fields["remaining"]
    );
    for (collection, a, b) in [
        ("task", json!(31.900000000000006), json!(31.90000000000001)),
        ("quota_stop", json!(1), json!(1.0)),
        ("quota_stop", json!(-0.0), json!(0.0)),
        (
            "quota_stop",
            json!(9007199254740992_u64),
            json!(9007199254740993_u64),
        ),
    ] {
        let root = TestRoot::new();
        let mut record = op("id", "n", 1, collection, 0, json!({"remaining":a}));
        apply_incoming(&root.0, &[record.clone()]).unwrap();
        record.fields["remaining"] = b;
        assert!(apply_incoming(&root.0, &[record]).is_err());
    }
}
