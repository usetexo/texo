//! Account-partitioned control-plane journal and incremental materialized projection.
//! No resident cache, timers, layout DB writes or historical replay on reads.
use crate::{host, sync_crypto};
use anyhow::{Context, Result, ensure};
use rusqlite::{Connection, OptionalExtension, Transaction, TransactionBehavior, params};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value, json};
use std::{
    collections::BTreeMap,
    fs::{self, OpenOptions},
    path::Path,
    time::{Duration, SystemTime, UNIX_EPOCH},
};

const SCHEMA: i64 = 1;

pub const KIND: &str = "control-plane-op-v1";
pub const MAX_FIELDS_BYTES: usize = 64 * 1024;

pub fn derive_lease_key(index_key: &[u8], namespace: &str, id: &str) -> String {
    sync_crypto::entry_id(index_key, &format!("texo-lease\nv1\n{namespace}\n{id}"))
        .expect("HMAC key")
}

pub fn control_plane_replica_key(index_key: &[u8], op_id: &str) -> String {
    sync_crypto::entry_id(index_key, &format!("control-plane-op\nv1\n{op_id}")).expect("HMAC key")
}

pub fn valid_collection(collection: &str) -> bool {
    matches!(
        collection,
        "task" | "escalation" | "quota_stop" | "ha_state" | "resource_lock"
    )
}

fn valid_entity_id(id: &str) -> bool {
    !id.trim().is_empty() && id.chars().count() <= 160
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Operation {
    pub kind: String,
    pub id: String,
    pub actor: String,
    pub counter: i64,
    pub collection: String,
    pub entity_id: String,
    pub fencing_token: i64,
    pub updated_ms: i64,
    pub fields: Value,
}

impl Operation {
    pub fn valid(&self) -> bool {
        self.kind == KIND
            && !self.id.trim().is_empty()
            && self.id.len() <= 256
            && !self.actor.trim().is_empty()
            && self.actor.len() <= 256
            && self.counter >= 0
            && self.fencing_token >= 0
            && self.updated_ms >= 0
            && valid_collection(&self.collection)
            && valid_entity_id(&self.entity_id)
            && self.fields.is_object()
            && serde_json::to_vec(&self.fields).is_ok_and(|b| b.len() <= MAX_FIELDS_BYTES)
            && self
                .fields
                .get("fencing_token")
                .is_none_or(|v| v.as_i64() == Some(self.fencing_token))
            && (self.collection != "quota_stop"
                || (self
                    .fields
                    .get("reset_at")
                    .is_none_or(|v| v.as_i64().is_some_and(|n| n >= 0))
                    && self.fields.get("hard").is_none_or(Value::is_boolean)
                    && self
                        .fields
                        .get("remaining")
                        .is_none_or(|v| v.is_null() || v.is_number())))
    }

    fn stamp(&self) -> Stamp {
        Stamp(self.counter, self.actor.clone(), self.id.clone())
    }
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq, PartialOrd, Ord)]
struct Stamp(i64, String, String);

fn protected(collection: &str, field: &str) -> bool {
    match collection {
        "task" => matches!(
            field,
            "status" | "runner_node" | "session_id" | "fencing_token" | "attention_reason"
        ),
        "escalation" => matches!(field, "status" | "decision" | "fencing_token"),
        "ha_state" => matches!(
            field,
            "leader_node" | "fencing_token" | "lease_expires_ms" | "phase" | "checkpoint"
        ),
        "resource_lock" => matches!(
            field,
            "holder_node" | "session_id" | "fencing_token" | "expires_ms"
        ),
        _ => false,
    }
}

fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis()
        .min(i64::MAX as u128) as i64
}

fn db_path(root: &Path) -> std::path::PathBuf {
    host::host_dir(root).join("control-plane.sqlite3")
}

fn open(root: &Path) -> Result<Connection> {
    let path = db_path(root);
    fs::create_dir_all(path.parent().unwrap())?;
    let mut options = OpenOptions::new();
    options.read(true).write(true).create(true).truncate(false);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    // Serialize opens across threads AND processes while WAL/schema may still
    // need initialization. Use a dedicated file so layout's directory lock and
    // SQLite's transaction locks stay independent. Drop this guard before the
    // caller's transaction; there is no resident lock/cache or layout hot-path IO.
    let initialization_lock = options.open(path.with_file_name("control-plane.sqlite3.lock"))?;
    rustix::fs::flock(
        &initialization_lock,
        rustix::fs::FlockOperation::LockExclusive,
    )?;
    drop(options.open(&path)?);
    let mut conn = Connection::open(path)?;
    conn.busy_timeout(Duration::from_secs(5))?;
    let version: i64 = conn.pragma_query_value(None, "user_version", |r| r.get(0))?;
    ensure!(
        version <= SCHEMA,
        "control-plane database schema is newer than this client"
    );
    let mode: String = conn.pragma_query_value(None, "journal_mode", |r| r.get(0))?;
    if !mode.eq_ignore_ascii_case("wal") {
        conn.pragma_update(None, "journal_mode", "WAL")?;
    }
    conn.pragma_update(None, "synchronous", "FULL")?;
    if version == 0 {
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        // Recheck under SQLite's write transaction, even though peer opens also
        // obey the initialization flock. Never migrate a stale version snapshot.
        let version: i64 = tx.pragma_query_value(None, "user_version", |r| r.get(0))?;
        ensure!(
            version <= SCHEMA,
            "control-plane database schema is newer than this client"
        );
        if version == 0 {
            tx.execute_batch("CREATE TABLE IF NOT EXISTS cp_ops (
                account TEXT NOT NULL, op_id TEXT NOT NULL, collection TEXT NOT NULL,
                entity_id TEXT NOT NULL, actor TEXT NOT NULL, counter INTEGER NOT NULL,
                fencing_token INTEGER NOT NULL, updated_ms INTEGER NOT NULL, body_json TEXT NOT NULL,
                PRIMARY KEY(account, op_id)) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS cp_pending (account TEXT NOT NULL, op_id TEXT NOT NULL,
                PRIMARY KEY(account, op_id)) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS cp_meta (account TEXT NOT NULL, key TEXT NOT NULL, value TEXT NOT NULL,
                PRIMARY KEY(account, key)) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS cp_entities (
                account TEXT NOT NULL, collection TEXT NOT NULL, entity_id TEXT NOT NULL,
                fencing_token INTEGER NOT NULL, updated_ms INTEGER NOT NULL,
                field_stamps_json TEXT NOT NULL, entity_json TEXT NOT NULL,
                PRIMARY KEY(account, collection, entity_id)) WITHOUT ROWID;
            CREATE INDEX IF NOT EXISTS cp_status ON cp_entities(account, collection, json_extract(entity_json, '$.status'));
            CREATE INDEX IF NOT EXISTS cp_workspace ON cp_entities(account, collection, json_extract(entity_json, '$.workspace'));
            CREATE INDEX IF NOT EXISTS cp_expiry ON cp_entities(account, collection, json_extract(entity_json, '$.expires_ms'));
            ")?;
            tx.pragma_update(None, "user_version", SCHEMA)?;
        }
        tx.commit()?;
    }
    drop(initialization_lock);
    Ok(conn)
}

fn clock(conn: &Connection, account: &str) -> Result<i64> {
    Ok(conn
        .query_row(
            "SELECT value FROM cp_meta WHERE account=?1 AND key='counter'",
            [account],
            |r| r.get::<_, String>(0),
        )
        .optional()?
        .map(|s| s.parse())
        .transpose()?
        .unwrap_or(0))
}

fn set_clock(tx: &Transaction<'_>, account: &str, counter: i64) -> Result<()> {
    tx.execute("INSERT INTO cp_meta VALUES (?1, 'counter', ?2) ON CONFLICT(account,key) DO UPDATE SET value=excluded.value",
        params![account, counter.to_string()])?;
    Ok(())
}

// The legacy JSON reader rounded the decimal significand to f64 *before* dividing.
// An old sender parsed its journal on push, and an old receiver parsed the wire.
// Reproduce exactly one such conversion, in either direction, only for the
// percentage generated by quota_sync. Never compare arbitrary numbers by epsilon.
fn legacy_remaining(value: &Value) -> Option<Value> {
    let n = value.as_f64()?;
    if !value.is_f64() || !(0.0..=100.0).contains(&n) {
        return None;
    }
    let decimal = value.to_string();
    let (whole, fraction) = decimal.split_once('.')?;
    let digits = format!("{whole}{fraction}").parse::<u64>().ok()?;
    let scale = 10_u64.checked_pow(fraction.len().try_into().ok()?)?;
    let legacy = digits as f64 / scale as f64;
    (legacy.to_bits() != n.to_bits()).then(|| json!(legacy))
}

fn is_legacy_quota_echo(existing: &str, op: &Operation) -> Result<bool> {
    if op.collection != "quota_stop" || !op.fields["remaining"].is_f64() {
        return Ok(false);
    }
    let stored: Operation = serde_json::from_str(existing)?;
    let a = &stored.fields["remaining"];
    let b = &op.fields["remaining"];
    if legacy_remaining(a).as_ref() != Some(b) && legacy_remaining(b).as_ref() != Some(a) {
        return Ok(false);
    }
    // Compare the complete original JSON, including every other numeric encoding.
    let mut comparable = op.clone();
    comparable.fields["remaining"] = a.clone();
    Ok(serde_json::to_string(&comparable)? == existing)
}

// Transactionally project one immutable op. A higher fence invalidates prior protected
// fields even when omitted by the new holder, so partial updates converge in any order.
fn apply(tx: &Transaction<'_>, account: &str, op: &Operation) -> Result<bool> {
    let body = serde_json::to_string(op)?;
    let inserted = tx.execute(
        "INSERT OR IGNORE INTO cp_ops VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9)",
        params![
            account,
            op.id,
            op.collection,
            op.entity_id,
            op.actor,
            op.counter,
            op.fencing_token,
            op.updated_ms,
            body
        ],
    )?;
    if inserted == 0 {
        let existing: String = tx.query_row(
            "SELECT body_json FROM cp_ops WHERE account=?1 AND op_id=?2",
            params![account, op.id],
            |r| r.get(0),
        )?;
        ensure!(
            existing == body || is_legacy_quota_echo(&existing, op)?,
            "conflicting control-plane operation id"
        );
        return Ok(false);
    }
    set_clock(tx, account, clock(tx, account)?.max(op.counter))?;
    let old: Option<(i64, i64, String, String)> = tx.query_row(
        "SELECT fencing_token,updated_ms,field_stamps_json,entity_json FROM cp_entities WHERE account=?1 AND collection=?2 AND entity_id=?3",
        params![account, op.collection, op.entity_id], |r| Ok((r.get(0)?,r.get(1)?,r.get(2)?,r.get(3)?))).optional()?;
    let (fence, updated, mut stamps, mut entity) = if let Some((f, u, s, e)) = old {
        (
            f,
            u,
            serde_json::from_str::<BTreeMap<String, Stamp>>(&s)?,
            serde_json::from_str::<Map<String, Value>>(&e)?,
        )
    } else {
        (0, 0, BTreeMap::new(), Map::new())
    };
    let before = entity.clone();
    let quota = op.collection == "quota_stop";
    let old_window = entity.get("reset_at").and_then(Value::as_i64).unwrap_or(0);
    let new_window = op
        .fields
        .get("reset_at")
        .and_then(Value::as_i64)
        .unwrap_or(0);
    if quota && new_window > old_window {
        entity.clear();
        stamps.clear();
    }
    if op.fencing_token > fence {
        entity.retain(|k, _| !protected(&op.collection, k));
        stamps.retain(|k, _| !protected(&op.collection, k));
    }
    let stamp = op.stamp();
    for (field, value) in op.fields.as_object().unwrap() {
        // Envelope metadata cannot be shadowed by business fields.
        if matches!(
            field.as_str(),
            "collection" | "entity_id" | "fencing_token" | "updated_ms"
        ) {
            continue;
        }
        if quota && new_window < old_window {
            continue;
        }
        if protected(&op.collection, field) && op.fencing_token < fence {
            continue;
        }
        if quota && new_window > 0 {
            if field == "hard" {
                let hard = entity.get(field).and_then(Value::as_bool).unwrap_or(false)
                    || value.as_bool().unwrap_or(false);
                entity.insert(field.clone(), json!(hard));
                continue;
            }
            if field == "remaining" {
                // Unknown observations never erase a known stricter stop.
                if value.is_number()
                    && entity
                        .get(field)
                        .is_none_or(|old| old.is_null() || number_less(value, old))
                {
                    entity.insert(field.clone(), value.clone());
                }
                continue;
            }
        }
        if stamps.get(field).is_none_or(|old| stamp > *old) {
            entity.insert(field.clone(), value.clone());
            stamps.insert(field.clone(), stamp.clone());
        }
    }
    let fence = fence.max(op.fencing_token);
    let updated = updated.max(op.updated_ms);
    entity.insert("collection".into(), json!(op.collection));
    entity.insert("entity_id".into(), json!(op.entity_id));
    entity.insert("fencing_token".into(), json!(fence));
    entity.insert("updated_ms".into(), json!(updated));
    let changed = entity != before;
    tx.execute("INSERT INTO cp_entities VALUES (?1,?2,?3,?4,?5,?6,?7)
        ON CONFLICT(account,collection,entity_id) DO UPDATE SET fencing_token=excluded.fencing_token,
        updated_ms=excluded.updated_ms,field_stamps_json=excluded.field_stamps_json,entity_json=excluded.entity_json",
        params![account, op.collection, op.entity_id, fence, updated, serde_json::to_string(&stamps)?, serde_json::to_string(&entity)?])?;
    Ok(changed)
}

// Compare integers against floats without rounding a large integer through f64.
fn unsigned_float_cmp(integer: u64, float: f64) -> std::cmp::Ordering {
    use std::cmp::Ordering;
    if float < 0.0 {
        return Ordering::Greater;
    }
    if float >= 18446744073709551616.0 {
        return Ordering::Less;
    }
    let order = integer.cmp(&(float as u64));
    if order.is_eq() && float.fract() > 0.0 {
        Ordering::Less
    } else {
        order
    }
}

fn integer_float_cmp(integer: &Value, float: f64) -> std::cmp::Ordering {
    if let Some(value) = integer.as_u64() {
        return unsigned_float_cmp(value, float);
    }
    let value = integer.as_i64().unwrap();
    if float >= 0.0 {
        return std::cmp::Ordering::Less;
    }
    unsigned_float_cmp(value.unsigned_abs(), -float).reverse()
}

fn number_less(a: &Value, b: &Value) -> bool {
    let order = if let (Some(a), Some(b)) = (a.as_i64(), b.as_i64()) {
        a.cmp(&b)
    } else if let (Some(a), Some(b)) = (a.as_u64(), b.as_u64()) {
        a.cmp(&b)
    } else if a.as_i64().is_some_and(|n| n < 0) && b.as_u64().is_some() {
        std::cmp::Ordering::Less
    } else if a.as_u64().is_some() && b.as_i64().is_some_and(|n| n < 0) {
        std::cmp::Ordering::Greater
    } else if a.is_i64() || a.is_u64() {
        integer_float_cmp(a, b.as_f64().unwrap())
    } else if b.is_i64() || b.is_u64() {
        integer_float_cmp(b, a.as_f64().unwrap()).reverse()
    } else {
        a.as_f64()
            .unwrap()
            .partial_cmp(&b.as_f64().unwrap())
            .unwrap()
    };
    // Equal numbers may have different JSON encodings (1 vs 1.0, -0.0 vs 0).
    order.is_lt() || (order.is_eq() && a.to_string() < b.to_string())
}

pub fn mutate(root: &Path, input: &Value) -> Result<Value> {
    let op = Operation {
        kind: KIND.into(),
        id: host::new_uuid(),
        actor: input["actor"].as_str().context("missing actor")?.into(),
        counter: 0,
        collection: input["collection"]
            .as_str()
            .context("missing collection")?
            .into(),
        entity_id: input["entity_id"]
            .as_str()
            .context("missing entity_id")?
            .into(),
        fencing_token: input
            .get("fencing_token")
            .map(|v| v.as_i64().context("invalid fencing_token"))
            .transpose()?
            .unwrap_or(0),
        updated_ms: input
            .get("updated_ms")
            .map(|v| v.as_i64().context("invalid updated_ms"))
            .transpose()?
            .unwrap_or_else(now_ms),
        fields: input["fields"].clone(),
    };
    ensure!(op.valid(), "invalid control-plane operation");
    let account = host::account_fingerprint(root);
    let mut conn = open(root)?;
    let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
    let op = Operation {
        counter: clock(&tx, &account)?
            .checked_add(1)
            .context("control-plane Lamport clock exhausted")?,
        ..op
    };
    apply(&tx, &account, &op)?;
    tx.execute(
        "INSERT INTO cp_pending VALUES (?1,?2)",
        params![account, op.id],
    )?;
    let entity = get_on(&tx, &account, &op.collection, &op.entity_id)?;
    tx.commit()?;
    Ok(json!({"entity": entity, "op_id": op.id}))
}

pub fn apply_incoming(root: &Path, incoming: &[Operation]) -> Result<bool> {
    ensure!(
        incoming.iter().all(Operation::valid),
        "invalid control-plane operation"
    );
    if incoming.is_empty() {
        return Ok(false);
    }
    let account = host::account_fingerprint(root);
    let mut conn = open(root)?;
    let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
    let mut changed = false;
    for op in incoming {
        changed |= apply(&tx, &account, op)?;
    }
    tx.commit()?;
    Ok(changed)
}

pub fn pending(root: &Path, limit: usize) -> Result<Vec<Operation>> {
    if limit == 0 || !db_path(root).exists() {
        return Ok(Vec::new());
    }
    let conn = open(root)?;
    let mut stmt = conn.prepare(
        "SELECT o.body_json FROM cp_pending p JOIN cp_ops o USING(account,op_id)
        WHERE p.account=?1 ORDER BY p.op_id LIMIT ?2",
    )?;
    stmt.query_map(
        params![host::account_fingerprint(root), limit.min(256) as i64],
        |r| r.get::<_, String>(0),
    )?
    .map(|r| Ok(serde_json::from_str(&r?)?))
    .collect()
}

/// Ack known CP operations and return layout IDs for the existing layout ack path.
/// A layout-only installation never opens or creates the control-plane database.
pub fn ack_partition(root: &Path, ids: &[String]) -> Result<Vec<String>> {
    if ids.is_empty() || !db_path(root).exists() {
        return Ok(ids.to_vec());
    }
    let account = host::account_fingerprint(root);
    let mut conn = open(root)?;
    let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
    let mut layout = Vec::new();
    for id in ids {
        let known = tx
            .query_row(
                "SELECT 1 FROM cp_ops WHERE account=?1 AND op_id=?2",
                params![account, id],
                |_| Ok(()),
            )
            .optional()?
            .is_some();
        if known {
            tx.execute(
                "DELETE FROM cp_pending WHERE account=?1 AND op_id=?2",
                params![account, id],
            )?;
        } else {
            layout.push(id.clone());
        }
    }
    tx.commit()?;
    Ok(layout)
}

fn get_on(conn: &Connection, account: &str, collection: &str, id: &str) -> Result<Value> {
    let raw: Option<String> = conn.query_row("SELECT entity_json FROM cp_entities WHERE account=?1 AND collection=?2 AND entity_id=?3",
        params![account,collection,id], |r| r.get(0)).optional()?;
    Ok(raw
        .map(|s| serde_json::from_str(&s))
        .transpose()?
        .unwrap_or(Value::Null))
}

pub fn get(root: &Path, collection: &str, id: &str) -> Result<Value> {
    ensure!(
        valid_collection(collection) && valid_entity_id(id),
        "invalid control-plane entity key"
    );
    if !db_path(root).exists() {
        return Ok(Value::Null);
    }
    get_on(
        &open(root)?,
        &host::account_fingerprint(root),
        collection,
        id,
    )
}

pub fn list(
    root: &Path,
    collection: &str,
    status: Option<&str>,
    workspace: Option<&str>,
) -> Result<Value> {
    ensure!(
        valid_collection(collection),
        "invalid control-plane collection"
    );
    if !db_path(root).exists() {
        return Ok(json!([]));
    }
    let conn = open(root)?;
    let mut sql =
        "SELECT entity_json FROM cp_entities WHERE account=?1 AND collection=?2".to_string();
    let mut args = vec![host::account_fingerprint(root), collection.to_string()];
    if let Some(status) = status {
        sql.push_str(" AND json_extract(entity_json,'$.status')=?");
        args.push(status.into());
    }
    if let Some(workspace) = workspace {
        sql.push_str(" AND json_extract(entity_json,'$.workspace')=?");
        args.push(workspace.into());
    }
    sql.push_str(" ORDER BY entity_id");
    let mut stmt = conn.prepare(&sql)?;
    let values: Result<Vec<Value>> = stmt
        .query_map(rusqlite::params_from_iter(args), |r| r.get::<_, String>(0))?
        .map(|r| Ok(serde_json::from_str(&r?)?))
        .collect();
    Ok(json!(values?))
}

pub fn summary(root: &Path) -> Result<Value> {
    let mut result = json!({"queued":0,"running":0,"needs_attention":0,"in_review":0,"done":0,"open_escalations":0,"active_locks":0});
    if !db_path(root).exists() {
        return Ok(result);
    }
    let conn = open(root)?;
    let account = host::account_fingerprint(root);
    let mut stmt = conn.prepare(
        "SELECT json_extract(entity_json,'$.status'),COUNT(*) FROM cp_entities
        WHERE account=?1 AND collection='task' GROUP BY json_extract(entity_json,'$.status')",
    )?;
    for row in stmt.query_map([&account], |r| {
        Ok((r.get::<_, Option<String>>(0)?, r.get::<_, i64>(1)?))
    })? {
        let (status, n) = row?;
        if let Some(status) = status.filter(|s| {
            matches!(
                s.as_str(),
                "queued" | "running" | "needs_attention" | "in_review" | "done"
            )
        }) {
            result[status] = json!(n);
        }
    }
    result["open_escalations"] = json!(conn.query_row("SELECT COUNT(*) FROM cp_entities WHERE account=?1 AND collection='escalation' AND json_extract(entity_json,'$.status')='open'", [&account], |r| r.get::<_,i64>(0))?);
    result["active_locks"] = json!(conn.query_row("SELECT COUNT(*) FROM cp_entities WHERE account=?1 AND collection='resource_lock' AND json_extract(entity_json,'$.expires_ms')>?2 AND length(json_extract(entity_json,'$.holder_node'))>0", params![account,now_ms()], |r| r.get::<_,i64>(0))?);
    Ok(result)
}

#[cfg(test)]
#[path = "control_plane_tests.rs"]
pub(crate) mod tests;
