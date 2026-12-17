//! Platform-independent layout transaction host backed by `file_store` and SQLite receipts.
use crate::{
    context, file_store,
    snapshot::{self, Identity},
};
use anyhow::{Context, Result, ensure};
use rusqlite::{Connection, OptionalExtension, TransactionBehavior, params};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    collections::{BTreeMap, BTreeSet},
    fs::{self, OpenOptions},
    path::{Path, PathBuf},
    time::Duration,
};

pub fn host_dir(root: &Path) -> PathBuf {
    root.join("layout-host")
}

fn sha256_hex(bytes: &[u8]) -> String {
    Sha256::digest(bytes)
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect()
}

pub fn new_uuid() -> String {
    let n = (rand::random::<u128>() & !(0xF << 76) & !(0x3 << 62)) | (0x4 << 76) | (0x2 << 62);
    let h = format!("{n:032x}");
    format!("{}-{}-{}-{}-{}", &h[0..8], &h[8..12], &h[12..16], &h[16..20], &h[20..32])
}

pub fn account_fingerprint(root: &Path) -> String {
    let account = fs::read(root.join("core-account.json"))
        .ok()
        .and_then(|b| serde_json::from_slice::<Value>(&b).ok())
        .and_then(|v| {
            let server = v.get("server")?.as_str()?;
            let email = v.get("email")?.as_str()?;
            Some(format!("{server}\n{email}"))
        })
        .unwrap_or_else(|| "local".to_string());
    sha256_hex(account.as_bytes())
}

fn local_identity(machine: &str) -> Identity {
    Identity {
        machine: machine.to_string(),
        remotes: BTreeMap::new(),
        canonical_view: false,
    }
}

fn open_tx_db(root: &Path) -> Result<Connection> {
    let dir = host_dir(root);
    fs::create_dir_all(&dir)?;
    let path = dir.join("transactions.sqlite3");
    let mut options = OpenOptions::new();
    options.read(true).write(true).create(true).truncate(false);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    drop(options.open(&path)?);
    let conn = Connection::open(&path)?;
    conn.busy_timeout(Duration::from_secs(10))?;
    conn.pragma_update(None, "journal_mode", "WAL")?;
    conn.pragma_update(None, "synchronous", "FULL")?;
    conn.execute_batch(
        "CREATE TABLE IF NOT EXISTS metadata(key TEXT PRIMARY KEY, value BLOB NOT NULL) WITHOUT ROWID;
         CREATE TABLE IF NOT EXISTS records(collection TEXT NOT NULL, key TEXT NOT NULL, body BLOB NOT NULL, position INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(collection, key)) WITHOUT ROWID;",
    )?;
    Ok(conn)
}

fn meta_get(conn: &Connection, key: &str) -> Result<Option<Vec<u8>>> {
    Ok(conn
        .query_row("SELECT value FROM metadata WHERE key=?1", [key], |r| r.get(0))
        .optional()?)
}

fn meta_set(conn: &Connection, key: &str, value: &[u8]) -> Result<()> {
    conn.execute(
        "INSERT INTO metadata VALUES (?1,?2) ON CONFLICT(key) DO UPDATE SET value=excluded.value WHERE value!=excluded.value",
        params![key, value],
    )?;
    Ok(())
}

struct TxState {
    conn: Connection,
    account: String,
    resource: String,
    epoch: String,
    generation: u64,
}

impl TxState {
    fn open(root: &Path) -> Result<Self> {
        let mut conn = open_tx_db(root)?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let epoch = match tx
            .query_row("SELECT value FROM metadata WHERE key='epoch'", [], |r| {
                r.get::<_, Vec<u8>>(0)
            })
            .optional()?
        {
            Some(bytes) => String::from_utf8(bytes)?,
            None => {
                let id = new_uuid();
                tx.execute(
                    "INSERT INTO metadata VALUES ('epoch', ?1)",
                    [id.as_bytes()],
                )?;
                id
            }
        };
        let resource = match tx
            .query_row("SELECT value FROM metadata WHERE key='resource'", [], |r| {
                r.get::<_, Vec<u8>>(0)
            })
            .optional()?
        {
            Some(bytes) => String::from_utf8(bytes)?,
            None => {
                let id = fs::read_to_string(root.join("creation-resource-id"))
                    .ok()
                    .map(|s| s.trim().to_string())
                    .filter(|s| !s.is_empty())
                    .unwrap_or_else(new_uuid);
                tx.execute(
                    "INSERT INTO metadata VALUES ('resource', ?1)",
                    [id.as_bytes()],
                )?;
                id
            }
        };
        let generation = match tx
            .query_row(
                "SELECT value FROM metadata WHERE key='generation'",
                [],
                |r| r.get::<_, Vec<u8>>(0),
            )
            .optional()?
        {
            Some(bytes) => String::from_utf8(bytes)?.parse::<u64>().unwrap_or(0),
            None => {
                tx.execute("INSERT INTO metadata VALUES ('generation', ?1)", [b"0".as_slice()])?;
                0
            }
        };
        tx.commit()?;
        Ok(Self {
            conn,
            account: "local".to_string(),
            resource,
            epoch,
            generation,
        })
    }

    fn authority(&self) -> Value {
        json!({
            "protocol": 1,
            "identity": {
                "account": self.account,
                "resource": self.resource,
                "target": "local",
            },
            "version": {
                "epoch": self.epoch,
                "generation": self.generation.to_string(),
            },
            "fenceProtocol": 1,
        })
    }

    fn identity_matches(&self, id: &Value) -> bool {
        id.get("account").and_then(Value::as_str) == Some(self.account.as_str())
            && id.get("resource").and_then(Value::as_str) == Some(self.resource.as_str())
            && id.get("target").and_then(Value::as_str) == Some("local")
    }

    fn version_matches(&self, base: &Value) -> bool {
        base.get("epoch").and_then(Value::as_str) == Some(self.epoch.as_str())
            && base.get("generation").and_then(Value::as_str) == Some(&self.generation.to_string())
    }

    fn bump_generation(&mut self) -> Result<()> {
        self.generation = self.generation.saturating_add(1);
        let value = self.generation.to_string();
        meta_set(&self.conn, "generation", value.as_bytes())
    }

    fn get_record(&self, request_id: &str) -> Result<Option<Value>> {
        let bytes: Option<Vec<u8>> = self
            .conn
            .query_row(
                "SELECT body FROM records WHERE collection='receipts' AND key=?1",
                [request_id],
                |r| r.get(0),
            )
            .optional()?;
        bytes
            .map(|b| serde_json::from_slice(&b).map_err(Into::into))
            .transpose()
    }

    fn put_record(&mut self, request_id: &str, record: &Value) -> Result<()> {
        let bytes = serde_json::to_vec(record)?;
        self.conn.execute(
            "INSERT INTO records(collection,key,body,position) VALUES ('receipts',?1,?2,COALESCE((SELECT position FROM records WHERE collection='receipts' AND key=?1),(SELECT COALESCE(MAX(position),-1)+1 FROM records WHERE collection='receipts'))) ON CONFLICT(collection,key) DO UPDATE SET body=excluded.body WHERE body!=excluded.body",
            params![request_id, bytes],
        )?;
        Ok(())
    }
}

fn ensure_seeded(root: &Path, fp: &str, machine: &str, seed: Option<&Value>) -> Result<Value> {
    let dir = host_dir(root);
    let state = file_store::apply(&dir, fp, json!({}))?;
    if state["operationCount"].as_u64() == Some(0) {
        if let Some(existing) = seed {
            let identity = local_identity(machine);
            let captured = snapshot::capture(existing.clone(), &identity, BTreeSet::new());
            if !captured.is_empty() {
                let legacy: BTreeMap<String, Value> = captured
                    .into_iter()
                    .map(|(k, v)| (k, json!({ "value": v, "time": 0.0, "writer": "seed" })))
                    .collect();
                return file_store::apply(&dir, fp, json!({ "legacy": legacy }));
            }
        }
        return file_store::apply(
            &dir,
            fp,
            json!({
                "owner": machine,
                "command": { "op": "create_workspace", "id": "texo-shared-default", "name": "默认" },
            }),
        );
    }
    Ok(state)
}

fn materialize_snapshot(root: &Path, fp: &str, machine: &str, seed: Option<&Value>) -> Result<Value> {
    let page = ensure_seeded(root, fp, machine, seed)?;
    let mut fields = BTreeMap::new();
    if let Some(map) = page["layout"]["fields"].as_object() {
        for (k, entry) in map {
            if let Some(v) = entry.get("value").and_then(Value::as_str) {
                fields.insert(k.clone(), v.to_string());
            }
        }
    }
    let identity = local_identity(machine);
    let materialized =
        snapshot::materialize(&fields, json!({"list": []}), &identity, BTreeSet::new())?;
    let preferences = fs::read_to_string(root.join("view-state.json"))
        .ok()
        .and_then(|s| serde_json::from_str::<Value>(&s).ok())
        .unwrap_or_else(|| json!({}));
    Ok(context::local_view(materialized, &preferences))
}

fn secure_write(path: &Path, bytes: &[u8]) -> Result<()> {
    let parent = path.parent().context("missing parent dir")?;
    fs::create_dir_all(parent)?;
    let tmp = parent.join(format!(".layout-{:032x}", rand::random::<u128>()));
    let res = (|| {
        let mut opts = OpenOptions::new();
        opts.write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            opts.mode(0o600);
        }
        use std::io::Write;
        let mut f = opts.open(&tmp)?;
        f.write_all(bytes)?;
        f.sync_all()?;
        fs::rename(&tmp, path)?;
        Ok(())
    })();
    let _ = fs::remove_file(&tmp);
    res
}

fn apply_local_view_command(root: &Path, command: &Value) -> Result<bool> {
    let op = command.get("op").and_then(Value::as_str).unwrap_or_default();
    if !matches!(op, "set_collapsed" | "set_right_pane" | "set_right_pane_fraction") {
        return Ok(false);
    }
    let ws = command
        .get("workspace")
        .and_then(Value::as_str)
        .context("缺少工作区")?;
    let path = root.join("view-state.json");
    let mut state = fs::read_to_string(&path)
        .ok()
        .and_then(|s| serde_json::from_str::<Value>(&s).ok())
        .unwrap_or_else(|| json!({ "version": 1, "layout": { "workspaces": {} } }));
    if !state.get("layout").is_some_and(Value::is_object) {
        state["layout"] = json!({ "workspaces": {} });
    }
    if !state["layout"].get("workspaces").is_some_and(Value::is_object) {
        state["layout"]["workspaces"] = json!({});
    }
    if !state["layout"]["workspaces"].get(ws).is_some_and(Value::is_object) {
        state["layout"]["workspaces"][ws] = json!({ "collapsed": [] });
    }
    let ws_view = &mut state["layout"]["workspaces"][ws];
    match op {
        "set_collapsed" => {
            let folder = command.get("folder").and_then(Value::as_str).context("缺少分组")?;
            let collapsed = command.get("collapsed").and_then(Value::as_bool).unwrap_or(false);
            let mut list: Vec<String> = ws_view
                .get("collapsed")
                .and_then(Value::as_array)
                .map(|a| a.iter().filter_map(Value::as_str).map(str::to_string).collect())
                .unwrap_or_default();
            list.retain(|id| id != folder);
            if collapsed {
                list.push(folder.to_string());
            }
            ws_view["collapsed"] = json!(list);
        }
        "set_right_pane" => {
            ws_view["rightPane"] = command.get("session").cloned().unwrap_or(Value::Null);
            if let Some(frac) = command.get("fraction").filter(|v| v.is_number()) {
                ws_view["rightPaneFraction"] = frac.clone();
            }
        }
        "set_right_pane_fraction" => {
            let frac = command
                .get("fraction")
                .and_then(Value::as_f64)
                .context("缺少分栏比例")?;
            ensure!((0.2..=0.7).contains(&frac), "分栏比例超出范围");
            ws_view["rightPaneFraction"] = json!(frac);
        }
        _ => {}
    }
    secure_write(&path, &serde_json::to_vec(&state)?)?;
    Ok(true)
}

fn execute_command(
    root: &Path,
    fp: &str,
    machine: &str,
    seed: Option<&Value>,
    command: &Value,
) -> Result<()> {
    if apply_local_view_command(root, command)? {
        return Ok(());
    }
    let dir = host_dir(root);
    ensure_seeded(root, fp, machine, seed)?;
    file_store::apply(&dir, fp, json!({ "owner": machine, "command": command }))?;
    Ok(())
}

pub fn sync_cursor(root: &Path) -> Result<(u64, i64)> {
    let mut state = TxState::open(root)?;
    let tx = state.conn.transaction()?;
    let cursor = meta_get(&tx, "sync_cursor")?
        .and_then(|b| String::from_utf8(b).ok())
        .and_then(|s| s.parse::<u64>().ok())
        .unwrap_or(0);
    let epoch = meta_get(&tx, "sync_epoch")?
        .and_then(|b| String::from_utf8(b).ok())
        .and_then(|s| s.parse::<i64>().ok())
        .unwrap_or(0);
    tx.commit()?;
    Ok((cursor, epoch))
}

pub fn set_sync_cursor(root: &Path, cursor: u64, epoch: i64) -> Result<()> {
    let mut state = TxState::open(root)?;
    let tx = state.conn.transaction()?;
    meta_set(&tx, "sync_cursor", cursor.to_string().as_bytes())?;
    meta_set(&tx, "sync_epoch", epoch.to_string().as_bytes())?;
    tx.commit()?;
    Ok(())
}

pub fn bump_generation(root: &Path) -> Result<()> {
    let mut state = TxState::open(root)?;
    state.bump_generation()
}

/// The native durable outbox owns transport. Mirror the exact immutable intent
/// operations into the Core view before its compatibility cache acknowledges it.
pub fn merge_operations(root: &Path, operations: &[Value]) -> Result<()> {
    if operations.is_empty() {
        return Ok(());
    }
    let decoded: Vec<crate::operations::Operation> = serde_json::from_value(json!(operations))?;
    ensure!(
        decoded.iter().all(crate::operations::Operation::valid),
        "invalid native layout operations"
    );
    let dir = host_dir(root);
    let account = account_fingerprint(root);
    // Mirroring an already applied Core transaction must not invalidate the
    // authority just returned to that client. Actual native edits do invalidate it.
    if file_store::merge_operations(&dir, &account, operations)? {
        bump_generation(root)?;
    }
    Ok(())
}

pub fn handle(root: &Path, machine: &str, seed: Option<&Value>, request: &Value) -> Result<Value> {
    let fp = account_fingerprint(root);
    let op = request.get("op").and_then(Value::as_str).unwrap_or_default();
    if op == "query" {
        return materialize_snapshot(root, &fp, machine, seed);
    }
    if op != "layout_transaction" {
        let mut tx_state = TxState::open(root)?;
        execute_command(root, &fp, machine, seed, request)?;
        tx_state.bump_generation()?;
        return materialize_snapshot(root, &fp, machine, seed);
    }
    let mut tx_state = TxState::open(root)?;
    let action = request.get("action").and_then(Value::as_str).unwrap_or_default();
    match action {
        "capabilities" => Ok(json!({
            "outcome": "saved",
            "layout": materialize_snapshot(root, &fp, machine, seed)?,
            "authority": tx_state.authority(),
        })),
        "query" => {
            let Some(intent) = request.get("intent") else {
                return Ok(json!({ "outcome": "rejected" }));
            };
            let Some(request_id) = intent.get("requestID").and_then(Value::as_str) else {
                return Ok(json!({ "outcome": "rejected" }));
            };
            let Some(stored) = tx_state.get_record(request_id)? else {
                return Ok(json!({ "outcome": "rejected" }));
            };
            if stored.get("intent") != Some(intent) {
                return Ok(json!({ "outcome": "rejected" }));
            }
            if let Some(fence) = stored.get("fence") {
                return Ok(json!({
                    "outcome": "unknown",
                    "receipt": stored["receipt"],
                    "fence": fence,
                }));
            }
            Ok(json!({
                "outcome": stored["receipt"]["outcome"],
                "receipt": stored["receipt"],
            }))
        }
        "seal" => {
            let Some(intent) = request.get("intent") else {
                return Ok(json!({ "outcome": "rejected" }));
            };
            let Some(request_id) = intent.get("requestID").and_then(Value::as_str) else {
                return Ok(json!({ "outcome": "rejected" }));
            };
            if let Some(stored) = tx_state.get_record(request_id)? {
                if stored.get("intent") != Some(intent) {
                    return Ok(json!({ "outcome": "rejected" }));
                }
                if let Some(fence) = stored.get("fence") {
                    return Ok(json!({
                        "outcome": "unknown",
                        "receipt": stored["receipt"],
                        "fence": fence,
                    }));
                }
                return Ok(json!({
                    "outcome": stored["receipt"]["outcome"],
                    "receipt": stored["receipt"],
                }));
            }
            if !tx_state.identity_matches(&intent["identity"]) {
                return Ok(json!({ "outcome": "rejected" }));
            }
            let command_json = intent["commandJSON"].as_str().unwrap_or_default();
            let command_hash = sha256_hex(command_json.as_bytes());
            let receipt = json!({
                "requestID": request_id,
                "identity": intent["identity"],
                "base": intent["base"],
                "commandHash": command_hash,
                "outcome": "unknown",
            });
            let fence = json!({
                "protocolVersion": 1,
                "requestID": request_id,
                "identity": intent["identity"],
                "base": intent["base"],
                "commandHash": command_hash,
                "sealID": new_uuid(),
                "sealedBy": tx_state.authority()["version"],
                "decision": "admission_revoked",
            });
            tx_state.put_record(
                request_id,
                &json!({ "intent": intent, "receipt": receipt, "fence": fence }),
            )?;
            Ok(json!({
                "outcome": "unknown",
                "receipt": receipt,
                "fence": fence,
            }))
        }
        "execute" => {
            let Some(intent) = request.get("intent") else {
                return Ok(json!({ "outcome": "rejected" }));
            };
            let Some(request_id) = intent.get("requestID").and_then(Value::as_str) else {
                return Ok(json!({ "outcome": "rejected" }));
            };
            let Some(command_json) = intent.get("commandJSON").and_then(Value::as_str) else {
                return Ok(json!({ "outcome": "rejected" }));
            };
            if let Some(stored) = tx_state.get_record(request_id)? {
                if stored.get("intent") != Some(intent) {
                    return Ok(json!({ "outcome": "rejected" }));
                }
                if let Some(fence) = stored.get("fence") {
                    return Ok(json!({
                        "outcome": "unknown",
                        "receipt": stored["receipt"],
                        "fence": fence,
                    }));
                }
                let outcome = stored["receipt"]["outcome"].as_str().unwrap_or("rejected");
                return Ok(json!({
                    "outcome": outcome,
                    "receipt": stored["receipt"],
                    "authority": tx_state.authority(),
                    "layout": materialize_snapshot(root, &fp, machine, seed)?,
                }));
            }
            let command_hash = sha256_hex(command_json.as_bytes());
            if !tx_state.identity_matches(&intent["identity"]) || !tx_state.version_matches(&intent["base"]) {
                let receipt = json!({
                    "requestID": request_id,
                    "identity": intent["identity"],
                    "base": intent["base"],
                    "commandHash": command_hash,
                    "outcome": "rejected",
                });
                tx_state.put_record(request_id, &json!({ "intent": intent, "receipt": receipt }))?;
                return Ok(json!({
                    "outcome": "rejected",
                    "receipt": receipt,
                    "authority": tx_state.authority(),
                    "layout": materialize_snapshot(root, &fp, machine, seed)?,
                }));
            }
            let command: Value = match serde_json::from_str(command_json) {
                Ok(v) => v,
                Err(e) => {
                    let receipt = json!({
                        "requestID": request_id,
                        "identity": intent["identity"],
                        "base": intent["base"],
                        "commandHash": command_hash,
                        "outcome": "rejected",
                    });
                    tx_state.put_record(request_id, &json!({ "intent": intent, "receipt": receipt }))?;
                    return Ok(json!({
                        "outcome": "rejected",
                        "receipt": receipt,
                        "authority": tx_state.authority(),
                        "layout": materialize_snapshot(root, &fp, machine, seed)?,
                        "message": e.to_string(),
                    }));
                }
            };
            match execute_command(root, &fp, machine, seed, &command) {
                Ok(()) => {
                    tx_state.bump_generation()?;
                    let receipt = json!({
                        "requestID": request_id,
                        "identity": intent["identity"],
                        "base": intent["base"],
                        "commandHash": command_hash,
                        "outcome": "saved",
                    });
                    tx_state.put_record(request_id, &json!({ "intent": intent, "receipt": receipt }))?;
                    Ok(json!({
                        "outcome": "saved",
                        "receipt": receipt,
                        "authority": tx_state.authority(),
                        "layout": materialize_snapshot(root, &fp, machine, seed)?,
                    }))
                }
                Err(e) => {
                    let receipt = json!({
                        "requestID": request_id,
                        "identity": intent["identity"],
                        "base": intent["base"],
                        "commandHash": command_hash,
                        "outcome": "rejected",
                    });
                    tx_state.put_record(request_id, &json!({ "intent": intent, "receipt": receipt }))?;
                    Ok(json!({
                        "outcome": "rejected",
                        "receipt": receipt,
                        "authority": tx_state.authority(),
                        "layout": materialize_snapshot(root, &fp, machine, seed)?,
                        "message": e.to_string(),
                    }))
                }
            }
        }
        _ => Ok(json!({ "outcome": "rejected" })),
    }
}
