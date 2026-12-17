use super::*;
use crate::control_plane::tests::TestRoot;
use flate2::{Compression, write::ZlibEncoder};
use std::io::Write;

fn layout_op() -> Value {
    json!({"kind":"workspace-operation-v1","id":"layout-op","actor":"node","counter":1,"intent":"edit",
        "changes":[{"path":["folder","f","name"],"value":B64.encode(br#""Synced""#)}]})
}

fn local_cp(root: &Path) -> Value {
    control_plane::mutate(
        root,
        &json!({"actor":"node","collection":"task","entity_id":"t1",
        "fencing_token":2,"fields":{"status":"running","title":"Secret task"}}),
    )
    .unwrap()
}

fn seed_layout(root: &Path) {
    let dir = host::host_dir(root);
    let fp = host::account_fingerprint(root);
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::write(
        dir.join(format!("{fp}.json")),
        serde_json::to_vec(&json!({
        "actor":"node","operations":[layout_op()],"pending":["layout-op"]}))
        .unwrap(),
    )
    .unwrap();
    file_store::page(&dir, &fp, json!({})).unwrap();
}

#[test]
fn failed_epoch_update_rolls_back_both_cursor_fields() {
    let root = TestRoot::new();
    host::set_sync_cursor(&root.0, 100, 2).unwrap();
    let db =
        rusqlite::Connection::open(host::host_dir(&root.0).join("transactions.sqlite3")).unwrap();
    db.execute_batch(
        "CREATE TRIGGER fail_epoch BEFORE UPDATE ON metadata
        WHEN NEW.key='sync_epoch' BEGIN SELECT RAISE(ABORT,'injected failure'); END;",
    )
    .unwrap();
    assert!(host::set_sync_cursor(&root.0, 11, 3).is_err());
    assert_eq!(host::sync_cursor(&root.0).unwrap(), (100, 2));
}

#[test]
fn quota_echo_preserves_operation_identity() {
    let source = TestRoot::new();
    let master = [7u8; 32];
    let remaining = 31.900000000000006_f64;
    control_plane::mutate(
        &source.0,
        &json!({"actor":"node","collection":"quota_stop",
        "entity_id":"q","fields":{"reset_at":100,"remaining":remaining}}),
    )
    .unwrap();
    let push = prepare_push(&source.0, &master, 1).unwrap();
    let changes = push["mutations"].as_array().unwrap();
    assert_eq!(changes.len(), 1);
    let pending = control_plane::pending(&source.0, 1).unwrap();
    assert_eq!(pending[0].fields["remaining"], remaining);
    let applied = apply_pull(&source.0, &master, changes, 12, 3).unwrap();
    assert_eq!(applied["controlPlaneChanged"], false);
    assert_eq!(host::sync_cursor(&source.0).unwrap(), (12, 3));

    // Replay the ciphertext an old writer would have produced. Neither echo
    // acknowledges pending operations. A real conflict must not advance the cursor.
    let entry = sync_crypto::entry_key(&master).unwrap();
    let mut echoed = pending[0].clone();
    let mut change = changes[0].clone();
    for (cursor, value) in [(13, 31.90000000000001), (14, 31.900000000000013)] {
        echoed.fields["remaining"] = json!(value);
        change["box"] = json!(
            seal_box(
                &*entry,
                change["key"].as_str().unwrap(),
                &serde_json::to_vec(&echoed).unwrap()
            )
            .unwrap()
        );
        let result = apply_pull(&source.0, &master, &[change.clone()], cursor, 3);
        if cursor == 13 {
            assert_eq!(result.unwrap()["controlPlaneChanged"], false);
        } else {
            assert!(
                result
                    .unwrap_err()
                    .to_string()
                    .contains("conflicting control-plane")
            );
        }
    }
    assert_eq!(host::sync_cursor(&source.0).unwrap(), (13, 3));
    assert_eq!(
        control_plane::pending(&source.0, 1).unwrap()[0].fields["remaining"],
        remaining
    );
}

#[test]
fn mixed_e2ee_roundtrip_priority_limit_legacy_mapping_and_ack() {
    let source = TestRoot::new();
    let target = TestRoot::new();
    let master = [7u8; 32];
    seed_layout(&source.0);
    let cp = local_cp(&source.0);
    let one = prepare_push(&source.0, &master, 1).unwrap();
    assert_eq!(one["mutations"].as_array().unwrap().len(), 1);
    assert_eq!(
        one["mutationToOp"]
            .as_object()
            .unwrap()
            .values()
            .next()
            .unwrap(),
        "layout-op"
    );
    assert!(
        one["mutationToControlPlaneOp"]
            .as_object()
            .unwrap()
            .is_empty()
    );
    let both = prepare_push(&source.0, &master, 2).unwrap();
    let changes = both["mutations"].as_array().unwrap();
    assert_eq!(changes.len(), 2);
    assert!(!both.to_string().contains("Secret task"));
    let index = sync_crypto::index_key(&master).unwrap();
    assert_eq!(
        changes[1]["key"],
        control_plane::control_plane_replica_key(&*index, cp["op_id"].as_str().unwrap())
    );
    let applied = apply_pull(&target.0, &master, changes, 12, 3).unwrap();
    assert_eq!(
        applied,
        json!({"pulled":1,"changed":true,"controlPlanePulled":1,"controlPlaneChanged":true})
    );
    assert_eq!(host::sync_cursor(&target.0).unwrap(), (12, 3));
    assert_eq!(
        control_plane::get(&target.0, "task", "t1").unwrap()["status"],
        "running"
    );
    let page = file_store::page(
        &host::host_dir(&target.0),
        &host::account_fingerprint(&target.0),
        json!({"pendingOnly":false}),
    )
    .unwrap();
    assert_eq!(page, json!([layout_op()]));
    assert_eq!(
        apply_pull(&target.0, &master, changes, 12, 3).unwrap()["controlPlaneChanged"],
        false
    );
    let ids: Vec<_> = both["mutationToOp"]
        .as_object()
        .unwrap()
        .values()
        .map(|v| v.as_str().unwrap().to_string())
        .collect();
    assert_eq!(ids.len(), 2);
    assert_eq!(ack_push(&source.0, &ids).unwrap()["acked"], 2);
    assert!(
        prepare_push(&source.0, &master, 64).unwrap()["mutations"]
            .as_array()
            .unwrap()
            .is_empty()
    );
    assert!(control_plane::pending(&target.0, 256).unwrap().is_empty());
}

#[test]
fn ban03_frozen_old_decoder_ignores_real_cp_box_and_preserves_layout_database() {
    let source = TestRoot::new();
    let old = TestRoot::new();
    let master = [3u8; 32];
    local_cp(&source.0);
    let prepared = prepare_push(&source.0, &master, 64).unwrap();
    let cp = &prepared["mutations"][0];
    let entry = sync_crypto::entry_key(&master).unwrap();
    assert_eq!(
        decode_workspace_operation(
            &*entry,
            cp["key"].as_str().unwrap(),
            cp["box"].as_str().unwrap()
        ),
        None
    );
    // Exercise the old apply_pull dispatch on a real existing account journal.
    // Its cursor lives in transactions.sqlite3, physically separate from layout.
    seed_layout(&old.0);
    let dir = host::host_dir(&old.0);
    let fp = host::account_fingerprint(&old.0);
    let path = dir.join(format!("{fp}.sqlite3"));
    let before = std::fs::read(&path).unwrap();
    let incoming: Vec<_> = prepared["mutations"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|m| decode_workspace_operation(&*entry, m["key"].as_str()?, m["box"].as_str()?))
        .collect();
    assert!(incoming.is_empty());
    if !incoming.is_empty() {
        file_store::apply(&dir, &fp, json!({"incoming":incoming})).unwrap();
    }
    host::set_sync_cursor(&old.0, 1, 1).unwrap();
    assert_eq!(std::fs::read(&path).unwrap(), before);
    assert!(!dir.join("control-plane.sqlite3").exists());
    assert_eq!(
        file_store::page(&dir, &fp, json!({"pendingOnly":false})).unwrap(),
        json!([layout_op()])
    );
    // A legacy installation with no CP traffic also leaves the new store absent.
    let clean = TestRoot::new();
    seed_layout(&clean.0);
    prepare_push(&clean.0, &master, 64).unwrap();
    ack_push(&clean.0, &["layout-op".into()]).unwrap();
    assert!(
        !host::host_dir(&clean.0)
            .join("control-plane.sqlite3")
            .exists()
    );
}

#[test]
fn cp_only_pull_and_ack_do_not_write_layout_journal() {
    let source = TestRoot::new();
    let target = TestRoot::new();
    let master = [4u8; 32];
    let cp = local_cp(&source.0);
    // Ack directly before any prepare_push so creation of a layout store would be observable.
    ack_push(&source.0, &[cp["op_id"].as_str().unwrap().into()]).unwrap();
    let layout =
        host::host_dir(&source.0).join(format!("{}.sqlite3", host::account_fingerprint(&source.0)));
    assert!(!layout.exists());
    let cp = local_cp(&source.0);
    let prepared = prepare_push(&source.0, &master, 64).unwrap();
    let result = apply_pull(
        &target.0,
        &master,
        prepared["mutations"].as_array().unwrap(),
        9,
        1,
    )
    .unwrap();
    assert_eq!(result["changed"], false);
    assert_eq!(result["pulled"], 0);
    assert_eq!(result["controlPlaneChanged"], true);
    assert!(
        !host::host_dir(&target.0)
            .join(format!("{}.sqlite3", host::account_fingerprint(&target.0)))
            .exists()
    );
    ack_push(&source.0, &[cp["op_id"].as_str().unwrap().into()]).unwrap();
    assert!(control_plane::pending(&source.0, 64).unwrap().is_empty());
}

#[test]
fn compressed_layout_and_malformed_unknown_retired_or_wrong_key_records_are_compatible() {
    let target = TestRoot::new();
    let master = [5u8; 32];
    let entry = sync_crypto::entry_key(&master).unwrap();
    let mut encoder = ZlibEncoder::new(Vec::new(), Compression::default());
    encoder
        .write_all(&serde_json::to_vec(&layout_op()).unwrap())
        .unwrap();
    let compressed =
        json!({"kind":"workspace-operation-zlib-v1","data":B64.encode(encoder.finish().unwrap())});
    let encrypted = |key: &str, value: &Value| json!({"key":key,"box":seal_box(&*entry,key,&serde_json::to_vec(value).unwrap()).unwrap()});
    let mut retired = encrypted("retired", &layout_op());
    retired["retired"] = json!(true);
    let mut tampered = encrypted("original", &layout_op());
    tampered["key"] = json!("tampered");
    let invalid_cp = json!({"kind":control_plane::KIND,"id":"bad","actor":"n","counter":-1,"collection":"task","entity_id":"t","fencing_token":0,"updated_ms":0,"fields":{}});
    let changes = vec![
        encrypted("zlib", &compressed),
        encrypted("future", &json!({"kind":"future"})),
        encrypted("invalid", &invalid_cp),
        retired,
        tampered,
        json!({"key":"bad","box":"bad base64"}),
    ];
    let result = apply_pull(&target.0, &master, &changes, 7, 2).unwrap();
    assert_eq!(
        result,
        json!({"pulled":1,"changed":true,"controlPlanePulled":0,"controlPlaneChanged":false})
    );
    assert_eq!(
        decode_workspace_operation(
            &*entry,
            changes[0]["key"].as_str().unwrap(),
            changes[0]["box"].as_str().unwrap()
        ),
        Some(layout_op())
    );
    assert_eq!(host::sync_cursor(&target.0).unwrap(), (7, 2));
    assert!(prepare_push(&target.0, &[0; 31], 1).is_err());
    assert!(apply_pull(&target.0, &[0; 31], &[], 8, 2).is_err());
    assert_eq!(host::sync_cursor(&target.0).unwrap(), (7, 2));
}
