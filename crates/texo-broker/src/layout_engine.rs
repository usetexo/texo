//! Engine-owned workspace layout & `workspaces.sqlite3` single-writer authority (M3).
//!
//! Unifies `workspaces.sqlite3` persistence (preserving Swift `WorkspacesStore` schema,
//! `.sqlite3.migrated` safety, deterministic set ordering, and the `>=2 -> 0` anti-wipe guard)
//! with `texo_layout::host::handle` CRDT layout transactions inside `texo engine`.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::Mutex;

use anyhow::{Context, Result, bail};
use serde_json::{Value, json};

const UNORDERED_SET_KEYS: &[&str] = &[
    "suspended",
    "todo",
    "mergedContainers",
    "rootExternals",
    "temporary",
];

pub struct LayoutEngine {
    root: PathBuf,
    guard: Mutex<u64>,
}

impl LayoutEngine {
    pub fn new(root: PathBuf) -> Self {
        Self {
            root,
            guard: Mutex::new(0),
        }
    }

    pub fn load_workspaces(&self) -> Result<(Option<Value>, u64)> {
        let rev = self.guard.lock().unwrap_or_else(|e| e.into_inner());
        let data = load_workspaces_at(&self.root)?;
        Ok((data, *rev))
    }

    pub fn save_workspaces(
        &self,
        workspaces: &Value,
        intentionally_removed_folders: &[String],
    ) -> Result<u64> {
        let mut rev = self.guard.lock().unwrap_or_else(|e| e.into_inner());
        save_workspaces_at(&self.root, workspaces, intentionally_removed_folders)?;
        *rev += 1;
        Ok(*rev)
    }

    pub fn query(&self) -> Result<(Value, u64)> {
        let rev = self.guard.lock().unwrap_or_else(|e| e.into_inner());
        let seed = load_workspaces_at(&self.root)?;
        let machine = texo_proto::paths::layout_machine_in(&self.root);
        let value = texo_layout::host::handle(
            &self.root,
            &machine,
            seed.as_ref(),
            &json!({ "op": "query" }),
        )?;
        Ok((value, *rev))
    }

    pub fn command(&self, request: &Value) -> Result<(Value, u64, bool)> {
        let mut rev = self.guard.lock().unwrap_or_else(|e| e.into_inner());
        let seed = load_workspaces_at(&self.root)?;
        let machine = texo_proto::paths::layout_machine_in(&self.root);
        let value = texo_layout::host::handle(&self.root, &machine, seed.as_ref(), request)?;
        let is_read_only = request.get("op").and_then(Value::as_str) == Some("query")
            || (request.get("op").and_then(Value::as_str) == Some("layout_transaction")
                && matches!(
                    request.get("action").and_then(Value::as_str),
                    Some("capabilities" | "query")
                ));
        let mutated = !is_read_only
            && value
                .get("outcome")
                .and_then(Value::as_str)
                .map(|o| o == "saved")
                .unwrap_or(true);
        if mutated {
            if let Some(layout) = value.get("layout") {
                if layout.get("list").and_then(Value::as_array).is_some() {
                    let _ = save_workspaces_at(&self.root, layout, &[]);
                }
            }
            *rev += 1;
        }
        Ok((value, *rev, mutated))
    }
}

pub fn load_workspaces_at(root: &Path) -> Result<Option<Value>> {
    let legacy = root.join("workspaces.json");
    let db_path = texo_storage::database_path(&legacy);
    let marker = db_path.with_extension("sqlite3.migrated");
    if db_path.exists() || marker.exists() {
        let store = texo_storage::Store::open(&db_path, "workspaces")?;
        if texo_storage::meta(store.connection(), "imported")?.is_some() {
            let workspace_rows = texo_storage::rows(store.connection(), "workspace")?;
            let folder_rows = texo_storage::rows(store.connection(), "folder")?;
            let mut list: Vec<Value> = Vec::with_capacity(workspace_rows.len());
            let mut index_by_id: HashMap<String, usize> = HashMap::new();
            for (_, body) in workspace_rows {
                let mut ws: Value = serde_json::from_slice(&body)?;
                if let Some(layout) = ws.get_mut("layout").and_then(Value::as_object_mut) {
                    layout
                        .entry("folders")
                        .or_insert_with(|| Value::Array(Vec::new()));
                }
                if let Some(id) = ws.get("id").and_then(Value::as_str) {
                    index_by_id.insert(id.to_string(), list.len());
                }
                list.push(ws);
            }
            for (_, body) in folder_rows {
                let record: Value = serde_json::from_slice(&body)?;
                let Some(ws_id) = record.get("workspace").and_then(Value::as_str) else {
                    continue;
                };
                let Some(folder) = record.get("folder").cloned() else {
                    continue;
                };
                if let Some(&at) = index_by_id.get(ws_id) {
                    if let Some(folders) = list[at]
                        .get_mut("layout")
                        .and_then(|l| l.get_mut("folders"))
                        .and_then(Value::as_array_mut)
                    {
                        folders.push(folder);
                    }
                }
            }
            if list.is_empty() {
                return Ok(None);
            }
            let current_id = texo_storage::meta(store.connection(), "currentID")?
                .and_then(|bytes| String::from_utf8(bytes).ok())
                .filter(|id| !id.is_empty())
                .unwrap_or_else(|| {
                    list.first()
                        .and_then(|w| w.get("id"))
                        .and_then(Value::as_str)
                        .unwrap_or_default()
                        .to_string()
                });
            return Ok(Some(json!({ "currentID": current_id, "list": list })));
        }
        if marker.exists() {
            return Ok(None);
        }
    }
    let Ok(text) = std::fs::read_to_string(&legacy) else {
        return Ok(None);
    };
    Ok(serde_json::from_str(&text).ok())
}

fn stable_json(value: &Value) -> Result<Vec<u8>> {
    fn canonical(value: &Value) -> Value {
        match value {
            Value::Object(map) => {
                let mut sorted: BTreeMap<String, Value> = BTreeMap::new();
                for (k, v) in map {
                    if UNORDERED_SET_KEYS.contains(&k.as_str()) {
                        if let Some(arr) = v.as_array() {
                            if arr.iter().all(Value::is_string) {
                                let mut items: Vec<String> = arr
                                    .iter()
                                    .filter_map(Value::as_str)
                                    .map(str::to_string)
                                    .collect();
                                items.sort();
                                sorted.insert(
                                    k.clone(),
                                    Value::Array(items.into_iter().map(Value::String).collect()),
                                );
                                continue;
                            }
                        }
                    }
                    sorted.insert(k.clone(), canonical(v));
                }
                Value::Object(sorted.into_iter().collect())
            }
            Value::Array(items) => Value::Array(items.iter().map(canonical).collect()),
            other => other.clone(),
        }
    }
    Ok(serde_json::to_vec(&canonical(value))?)
}

fn folder_ids(ws: &Value) -> Vec<String> {
    ws.get("layout")
        .and_then(|l| l.get("folders"))
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(|f| f.get("id").and_then(Value::as_str).map(str::to_string))
                .collect()
        })
        .unwrap_or_default()
}

pub fn save_workspaces_at(
    root: &Path,
    workspaces: &Value,
    intentionally_removed_folders: &[String],
) -> Result<()> {
    let list = workspaces
        .get("list")
        .and_then(Value::as_array)
        .context("workspaces.list must be an array")?;
    if list.is_empty() {
        bail!("workspaces.list cannot be empty");
    }
    let current_id = workspaces
        .get("currentID")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .or_else(|| list.first().and_then(|w| w.get("id")).and_then(Value::as_str))
        .context("missing currentID")?;

    // Anti-wipe guard matching Swift `WorkspacesStore.save`: block `>=2 -> 0` folder drops
    // unless every removed folder id was explicitly marked intentional.
    if let Ok(Some(old)) = load_workspaces_at(root) {
        let removed_set: HashSet<&str> = intentionally_removed_folders
            .iter()
            .map(String::as_str)
            .collect();
        if let Some(old_list) = old.get("list").and_then(Value::as_array) {
            for was in old_list {
                let Some(was_id) = was.get("id").and_then(Value::as_str) else {
                    continue;
                };
                let old_folders = folder_ids(was);
                if old_folders.len() < 2 {
                    continue;
                }
                if let Some(now) = list
                    .iter()
                    .find(|w| w.get("id").and_then(Value::as_str) == Some(was_id))
                {
                    if folder_ids(now).is_empty()
                        && !old_folders.iter().all(|id| removed_set.contains(id.as_str()))
                    {
                        let name = was
                            .get("name")
                            .and_then(Value::as_str)
                            .unwrap_or(was_id);
                        bail!(
                            "Blocked clearing workspace {name:?}: it had {} folders and the update would remove all of them",
                            old_folders.len()
                        );
                    }
                }
            }
        }
    }

    std::fs::create_dir_all(root)?;
    let db_path = texo_storage::database_path(&root.join("workspaces.json"));
    let mut store = texo_storage::Store::open(&db_path, "workspaces")?;
    store.transaction(|tx| {
        let existing_workspaces: HashSet<String> = texo_storage::rows(tx, "workspace")?
            .into_iter()
            .map(|(k, _)| k)
            .collect();
        let existing_folders: HashSet<String> = texo_storage::rows(tx, "folder")?
            .into_iter()
            .map(|(k, _)| k)
            .collect();

        texo_storage::set_meta(tx, "currentID", current_id.as_bytes())?;
        let mut kept_workspaces = HashSet::new();
        let mut kept_folders = HashSet::new();

        for (index, ws) in list.iter().enumerate() {
            let ws_id = ws
                .get("id")
                .and_then(Value::as_str)
                .context("workspace missing id")?;
            let folders = ws
                .get("layout")
                .and_then(|l| l.get("folders"))
                .and_then(Value::as_array)
                .cloned()
                .unwrap_or_default();

            let mut ws_only = ws.clone();
            if let Some(layout) = ws_only.get_mut("layout").and_then(Value::as_object_mut) {
                layout.insert("folders".into(), Value::Array(Vec::new()));
            }
            let ws_bytes = stable_json(&ws_only)?;
            texo_storage::put(tx, "workspace", ws_id, &ws_bytes, index as i64)?;
            kept_workspaces.insert(ws_id.to_string());

            for (folder_index, folder) in folders.into_iter().enumerate() {
                let folder_id = folder
                    .get("id")
                    .and_then(Value::as_str)
                    .context("folder missing id")?
                    .to_string();
                let record = json!({ "workspace": ws_id, "folder": folder });
                let folder_bytes = stable_json(&record)?;
                texo_storage::put(tx, "folder", &folder_id, &folder_bytes, folder_index as i64)?;
                kept_folders.insert(folder_id);
            }
        }

        for removed in existing_workspaces.difference(&kept_workspaces) {
            texo_storage::remove(tx, "workspace", removed)?;
        }
        for removed in existing_folders.difference(&kept_folders) {
            texo_storage::remove(tx, "folder", removed)?;
        }
        texo_storage::set_meta(tx, "imported", b"1")?;
        Ok(())
    })?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_workspaces(folders: Vec<Value>) -> Value {
        json!({
            "currentID": "w1",
            "list": [{
                "id": "w1",
                "name": "默认",
                "members": ["s1"],
                "layout": {
                    "folders": folders,
                    "placement": { "s1": "f1" },
                    "order": { "s1": 0 },
                    "priority": {},
                    "suspended": ["b", "a"]
                }
            }]
        })
    }

    fn shared_mac_layout(root: &Path) -> Value {
        std::fs::write(
            root.join("machine-id"),
            "00000000-0002-4000-8000-000000000002\n",
        )
        .unwrap();
        let mut original = sample_workspaces(vec![json!({"id":"f1","name":"Review"})]);
        original["list"][0]["layout"]["tags"] = json!({"s1":["original"]});
        original["list"][0]["layout"]["suspended"] = json!(["a", "b"]);
        save_workspaces_at(root, &original, &[]).unwrap();
        // GUI/sync has already established the canonical machine identity before
        // the next startup falls back to the Engine while layout.sock is absent.
        texo_layout::host::handle(
            root,
            "mac-000000000002",
            Some(&original),
            &json!({"op":"query"}),
        )
        .unwrap();
        original
    }

    #[test]
    fn startup_query_preserves_local_ids_from_existing_shared_layout() {
        let dir = tempfile::tempdir().unwrap();
        let original = shared_mac_layout(dir.path());
        let engine = LayoutEngine::new(dir.path().to_path_buf());
        let (view, _) = engine.query().unwrap();
        assert_eq!(view["list"][0]["members"], original["list"][0]["members"]);
        assert_eq!(view["list"][0]["layout"]["placement"]["s1"], "f1");
        assert_eq!(view["list"][0]["layout"]["tags"]["s1"], json!(["original"]));
        assert_eq!(engine.load_workspaces().unwrap().0.unwrap(), original);
    }

    #[test]
    fn startup_tag_transaction_preserves_local_ownership_and_persists_marks() {
        let dir = tempfile::tempdir().unwrap();
        shared_mac_layout(dir.path());
        let engine = LayoutEngine::new(dir.path().to_path_buf());
        let (cap, _, _) = engine
            .command(&json!({"op":"layout_transaction","action":"capabilities"}))
            .unwrap();
        assert_eq!(cap["layout"]["list"][0]["members"], json!(["s1"]));
        let command = json!({"op":"manage_session","session":"s1","expected_workspace":"w1",
            "action":{"kind":"set","tags":["changed"]}});
        let (saved, _, mutated) = engine.command(&json!({"op":"layout_transaction","action":"execute",
            "intent":{"requestID":"startup-tag","identity":cap["authority"]["identity"],
                "base":cap["authority"]["version"],"commandJSON":serde_json::to_string(&command).unwrap()}})).unwrap();
        assert_eq!(saved["outcome"], "saved", "{saved}");
        assert!(mutated);
        let disk = engine.load_workspaces().unwrap().0.unwrap();
        assert_eq!(disk["list"][0]["members"], json!(["s1"]));
        assert_eq!(disk["list"][0]["layout"]["placement"]["s1"], "f1");
        assert_eq!(disk["list"][0]["layout"]["tags"]["s1"], json!(["changed"]));
    }

    #[test]
    fn gui_tag_save_survives_later_unrelated_core_transaction() {
        let dir = tempfile::tempdir().unwrap();
        let mut edited = shared_mac_layout(dir.path());
        let before = edited.clone();
        let engine = LayoutEngine::new(dir.path().to_path_buf());
        // The GUI's ordered writer records its account outbox, then calls this
        // Engine API before acknowledging saved_locally. Cloud delivery can lag.
        edited["list"][0]["layout"]["tags"]["s1"] = json!(["fresh-gui-tag"]);
        let identity = texo_layout::snapshot::Identity {
            machine: "mac-000000000002".into(), remotes: BTreeMap::new(), canonical_view: false,
        };
        let prepared = texo_layout::replica::prepare_edit(serde_json::from_value(json!({
            "old":texo_layout::snapshot::capture(before, &identity, Default::default()),
            "new":texo_layout::snapshot::capture(edited.clone(), &identity, Default::default()),
            "operations":[],"writer":identity.machine,
        })).unwrap()).unwrap();
        let operations: Vec<Value> = prepared.into_iter().map(|op| serde_json::to_value(op).unwrap()).collect();
        // WorkspacePersistence now mirrors these same durable native operations
        // before asking the Engine to save its compatibility cache.
        texo_layout::host::merge_operations(dir.path(), &operations).unwrap();
        engine.save_workspaces(&edited, &[]).unwrap();
        assert_eq!(engine.load_workspaces().unwrap().0.unwrap()["list"][0]["layout"]["tags"]["s1"], json!(["fresh-gui-tag"]));
        let alias = "00000000-0002-4000-8000-000000000002/s1";
        let late = json!({"kind":"workspace-operation-v1","id":"late-old-alias","actor":"old-device","counter":999999,
            "intent":"edit","changes":[
                {"path":["session",alias,"workspace"],"value":texo_layout::operations::value(&json!("w1"))},
                {"path":["session",alias,"tags"],"value":texo_layout::operations::value(&json!(["stale-alias"]))}]});
        texo_layout::host::merge_operations(dir.path(), &[late]).unwrap();
        let (cap, _, _) = engine.command(&json!({"op":"layout_transaction","action":"capabilities"})).unwrap();
        let command = json!({"op":"create_folder","workspace":"w1","id":"unrelated","name":"Unrelated","parent":null});
        let (saved, _, mutated) = engine.command(&json!({"op":"layout_transaction","action":"execute",
            "intent":{"requestID":"after-gui-tag","identity":cap["authority"]["identity"],
                "base":cap["authority"]["version"],"commandJSON":serde_json::to_string(&command).unwrap()}})).unwrap();
        assert_eq!(saved["outcome"], "saved");
        assert!(mutated);
        let disk = engine.load_workspaces().unwrap().0.unwrap();
        assert!(disk["list"][0]["layout"]["folders"].as_array().unwrap().iter().any(|f| f["id"] == "unrelated"));
        assert_eq!(disk["list"][0]["layout"]["tags"]["s1"], json!(["fresh-gui-tag"]),
            "an unrelated Core command must not replace a successfully saved GUI tag with its older projection");
    }

    #[test]
    fn native_mirror_replays_are_idempotent_and_only_value_changes_revoke_authority() {
        let dir = tempfile::tempdir().unwrap();
        shared_mac_layout(dir.path());
        let cap = || texo_layout::host::handle(dir.path(), "mac-000000000002", None,
            &json!({"op":"layout_transaction","action":"capabilities"})).unwrap();
        let before = cap();
        let mut op = json!({"kind":"workspace-operation-v1","id":"native-tag","actor":"native","counter":5000,
            "intent":"edit","changes":[{"path":["session","mac-000000000002/s1","tags"],
                "value":texo_layout::operations::value(&json!(["fresh"]))}]});
        texo_layout::host::merge_operations(dir.path(), &[op.clone()]).unwrap();
        let changed = cap();
        assert_ne!(before["authority"]["version"], changed["authority"]["version"]);
        assert_eq!(changed["layout"]["list"][0]["layout"]["tags"]["s1"], json!(["fresh"]));
        let state = || texo_layout::file_store::apply(&texo_layout::host::host_dir(dir.path()),
            &texo_layout::host::account_fingerprint(dir.path()), json!({})).unwrap();
        let count = state()["operationCount"].clone();
        texo_layout::host::merge_operations(dir.path(), &[op.clone()]).unwrap();
        assert_eq!(state()["operationCount"], count);
        assert_eq!(cap()["authority"]["version"], changed["authority"]["version"]);
        op["id"] = json!("native-same-value"); op["counter"] = json!(5001);
        texo_layout::host::merge_operations(dir.path(), &[op.clone()]).unwrap();
        assert_eq!(cap()["authority"]["version"], changed["authority"]["version"]);
        let saved = texo_layout::host::handle(dir.path(), "mac-000000000002", None,
            &json!({"op":"layout_transaction","action":"execute","intent":{"requestID":"old-capability",
                "identity":before["authority"]["identity"],"base":before["authority"]["version"],
                "commandJSON":"{\"op\":\"create_folder\",\"workspace\":\"w1\",\"id\":\"unsafe\",\"name\":\"Unsafe\"}"}})).unwrap();
        assert_eq!(saved["outcome"], "rejected");
        let before_invalid = state();
        op["id"] = json!("invalid-native"); op["counter"] = json!(-1);
        assert!(texo_layout::host::merge_operations(dir.path(), &[op]).is_err());
        assert_eq!(state(), before_invalid);
    }

    #[test]
    fn round_trips_workspaces_sqlite_and_enforces_anti_wipe_guard() {
        let dir = tempfile::tempdir().unwrap();
        let engine = LayoutEngine::new(dir.path().to_path_buf());
        let initial = sample_workspaces(vec![
            json!({ "id": "f1", "name": "Alpha", "collapsed": false }),
            json!({ "id": "f2", "name": "Beta", "collapsed": true }),
        ]);

        let rev1 = engine.save_workspaces(&initial, &[]).unwrap();
        assert_eq!(rev1, 1);

        let (loaded, rev_loaded) = engine.load_workspaces().unwrap();
        assert_eq!(rev_loaded, 1);
        let loaded = loaded.unwrap();
        assert_eq!(loaded["currentID"], "w1");
        assert_eq!(loaded["list"][0]["layout"]["folders"].as_array().unwrap().len(), 2);
        assert_eq!(loaded["list"][0]["layout"]["suspended"], json!(["a", "b"]));

        // Unintentional wipe (>=2 -> 0) is rejected.
        let wiped = sample_workspaces(vec![]);
        assert!(engine.save_workspaces(&wiped, &[]).is_err());

        // Explicit intentional removal of both folders is allowed.
        let rev2 = engine
            .save_workspaces(&wiped, &["f1".into(), "f2".into()])
            .unwrap();
        assert_eq!(rev2, 2);
        let (after, _) = engine.load_workspaces().unwrap();
        assert!(after.unwrap()["list"][0]["layout"]["folders"].as_array().unwrap().is_empty());
    }

    #[test]
    fn engine_command_executes_layout_transaction_and_bumps_revision() {
        let dir = tempfile::tempdir().unwrap();
        let engine = LayoutEngine::new(dir.path().to_path_buf());
        let (cap, rev0, mutated0) = engine
            .command(&json!({ "op": "layout_transaction", "action": "capabilities" }))
            .unwrap();
        assert_eq!(rev0, 0);
        assert!(!mutated0);
        let ws_id = cap["layout"]["currentID"].as_str().unwrap().to_string();
        let cmd = json!({
            "op": "create_folder",
            "workspace": ws_id,
            "id": "f-eng",
            "name": "EngineFolder",
            "parent": Value::Null
        });
        let (exec, rev1, mutated1) = engine
            .command(&json!({
                "op": "layout_transaction",
                "action": "execute",
                "intent": {
                    "requestID": "req-engine-1",
                    "identity": cap["authority"]["identity"],
                    "base": cap["authority"]["version"],
                    "commandJSON": serde_json::to_string(&cmd).unwrap(),
                }
            }))
            .unwrap();
        assert_eq!(exec["outcome"], "saved");
        assert_eq!(rev1, 1);
        assert!(mutated1);
    }
}
