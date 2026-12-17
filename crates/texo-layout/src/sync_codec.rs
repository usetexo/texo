//! Shared replica crypto/codec for `file_store` outbox push and `/v2/replica/changes` pull.
use crate::{control_plane, file_store, host, sync_crypto};
use anyhow::{Context, Result, ensure};
use base64::{Engine as _, engine::general_purpose::STANDARD as B64};
use flate2::read::ZlibDecoder;
use serde_json::{Value, json};
use std::{collections::BTreeMap, io::Read, path::Path};
use zeroize::Zeroizing;

pub fn canonical_key(index_key: &[u8], op_id: &str) -> String {
    sync_crypto::entry_id(index_key, &format!("workspace-operation\nv1\n{op_id}"))
        .expect("HMAC key")
}

pub fn seal_box(entry_key: &[u8], key: &str, plain: &[u8]) -> Result<String> {
    Ok(B64.encode(
        sync_crypto::aes_gcm_seal(entry_key, plain, key.as_bytes())
            .map_err(|_| anyhow::anyhow!("加密布局操作失败"))?,
    ))
}

pub fn open_box(entry_key: &[u8], key: &str, encoded: &str) -> Result<Zeroizing<Vec<u8>>> {
    let bytes = B64.decode(encoded).context("密文不是 base64")?;
    sync_crypto::aes_gcm_open(entry_key, &bytes, key.as_bytes())
}

#[cfg(test)]
fn decode_workspace_operation(entry_key: &[u8], key: &str, encoded: &str) -> Option<Value> {
    let plain = open_box(entry_key, key, encoded).ok()?;
    let value: Value = serde_json::from_slice(&plain).ok()?;
    match value.get("kind").and_then(Value::as_str) {
        Some("workspace-operation-v1") => Some(value),
        Some("workspace-operation-zlib-v1") => {
            let compressed = B64.decode(value.get("data")?.as_str()?).ok()?;
            let mut decoder = ZlibDecoder::new(&compressed[..]);
            let mut raw = Vec::new();
            decoder.read_to_end(&mut raw).ok()?;
            let op: Value = serde_json::from_slice(&raw).ok()?;
            (op.get("kind").and_then(Value::as_str) == Some("workspace-operation-v1")).then_some(op)
        }
        _ => None,
    }
}

// Decrypt once on the hot path; the legacy decoder above is frozen for compatibility tests.
fn decode_replica_operation(entry_key: &[u8], key: &str, encoded: &str) -> Option<Value> {
    let plain = open_box(entry_key, key, encoded).ok()?;
    let value: Value = serde_json::from_slice(&plain).ok()?;
    match value.get("kind").and_then(Value::as_str) {
        Some("control-plane-op-v1" | "workspace-operation-v1") => Some(value),
        Some("workspace-operation-zlib-v1") => {
            let compressed = B64.decode(value.get("data")?.as_str()?).ok()?;
            let mut raw = Vec::new();
            ZlibDecoder::new(&compressed[..])
                .read_to_end(&mut raw)
                .ok()?;
            let op: Value = serde_json::from_slice(&raw).ok()?;
            (op.get("kind").and_then(Value::as_str) == Some("workspace-operation-v1")).then_some(op)
        }
        _ => None,
    }
}

pub fn prepare_push(root: &Path, master: &[u8], limit: usize) -> Result<Value> {
    ensure!(master.len() == 32, "invalid vault key length");
    let index_key = sync_crypto::index_key(master)?;
    let entry_key = sync_crypto::entry_key(master)?;
    let fp = host::account_fingerprint(root);
    let dir = host::host_dir(root);
    let limit = limit.clamp(1, 256);
    let page = file_store::page(&dir, &fp, json!({ "limit": limit, "pendingOnly": true }))?;
    let mut mutations = Vec::new();
    let mut mutation_to_op = BTreeMap::new();
    for op in page.as_array().into_iter().flatten() {
        let Some(op_id) = op.get("id").and_then(Value::as_str) else {
            continue;
        };
        let key = canonical_key(&*index_key, op_id);
        let plain = serde_json::to_vec(op)?;
        let box_ = seal_box(&*entry_key, &key, &plain)?;
        let hash = sync_crypto::sha256_hex(box_.as_bytes());
        let mutation_id = sync_crypto::replica_event_id(&key, &hash, false);
        mutation_to_op.insert(mutation_id.clone(), op_id.to_string());
        mutations.push(json!({
            "id": mutation_id,
            "key": key,
            "box": box_,
            "retired": false,
            "parents": [],
        }));
    }
    let mut mutation_to_cp_op = BTreeMap::new();
    for op in control_plane::pending(root, limit.saturating_sub(mutations.len()))? {
        let key = control_plane::control_plane_replica_key(&*index_key, &op.id);
        let box_ = seal_box(&*entry_key, &key, &serde_json::to_vec(&op)?)?;
        let hash = sync_crypto::sha256_hex(box_.as_bytes());
        let mutation_id = sync_crypto::replica_event_id(&key, &hash, false);
        // Existing Mac/Android/CLI callers only read mutationToOp. Keep that map
        // complete so they can ack both journals without a coordinated UI upgrade.
        mutation_to_op.insert(mutation_id.clone(), op.id.clone());
        mutation_to_cp_op.insert(mutation_id.clone(), op.id);
        mutations.push(
            json!({"id": mutation_id, "key": key, "box": box_, "retired": false, "parents": []}),
        );
    }
    Ok(
        json!({ "mutations": mutations, "mutationToOp": mutation_to_op,
        "mutationToControlPlaneOp": mutation_to_cp_op }),
    )
}

pub fn apply_pull(
    root: &Path,
    master: &[u8],
    changes: &[Value],
    next_cursor: u64,
    epoch: i64,
) -> Result<Value> {
    ensure!(master.len() == 32, "invalid vault key length");
    let entry_key = sync_crypto::entry_key(master)?;
    let fp = host::account_fingerprint(root);
    let dir = host::host_dir(root);
    let mut incoming = Vec::new();
    let mut control_incoming = Vec::new();
    for item in changes {
        if item.get("retired") == Some(&Value::Bool(true)) {
            continue;
        }
        let Some(key) = item.get("key").and_then(Value::as_str) else {
            continue;
        };
        let Some(encoded) = item.get("box").and_then(Value::as_str) else {
            continue;
        };
        if let Some(op) = decode_replica_operation(&*entry_key, key, encoded) {
            if op["kind"] == control_plane::KIND {
                if let Ok(op) = serde_json::from_value::<control_plane::Operation>(op) {
                    if op.valid() {
                        control_incoming.push(op);
                    }
                }
            } else {
                incoming.push(op);
            }
        }
    }
    let changed = !incoming.is_empty();
    let count = incoming.len();
    if changed {
        file_store::apply(&dir, &fp, json!({ "incoming": incoming }))?;
        host::bump_generation(root)?;
    }
    let control_changed = control_plane::apply_incoming(root, &control_incoming)?;
    host::set_sync_cursor(root, next_cursor, epoch)?;
    Ok(json!({ "pulled": count, "changed": changed,
        "controlPlanePulled": control_incoming.len(), "controlPlaneChanged": control_changed }))
}

pub fn ack_push(root: &Path, acked_op_ids: &[String]) -> Result<Value> {
    if acked_op_ids.is_empty() {
        return Ok(json!({ "acked": 0 }));
    }
    let fp = host::account_fingerprint(root);
    let dir = host::host_dir(root);
    let layout_ids = control_plane::ack_partition(root, acked_op_ids)?;
    if !layout_ids.is_empty() {
        file_store::apply(&dir, &fp, json!({ "acknowledged": layout_ids }))?;
    }
    Ok(json!({ "acked": acked_op_ids.len() }))
}

#[cfg(test)]
#[path = "sync_codec_tests.rs"]
mod tests;
