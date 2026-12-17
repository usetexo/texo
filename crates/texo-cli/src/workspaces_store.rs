//! Read workspace layout from `workspaces.sqlite3`, falling back to legacy `workspaces.json` before migration.
use anyhow::{Result, ensure};
use texo_storage::rusqlite::{Connection, OpenFlags};
use serde_json::{Value, json};
use std::{collections::HashMap, fs, path::Path, time::Duration};

fn workspace_has_content(workspace: &Value) -> bool {
    workspace["members"]
        .as_array()
        .is_some_and(|v| !v.is_empty())
        || workspace["layout"]["folders"]
            .as_array()
            .is_some_and(|v| !v.is_empty())
        || workspace["layout"]["placement"]
            .as_object()
            .is_some_and(|v| !v.is_empty())
}

pub(crate) fn has_layout_content(value: &Value) -> bool {
    value["list"]
        .as_array()
        .is_some_and(|list| list.iter().any(workspace_has_content))
}

/// An empty fallback must be checked independently of the Core projection.
/// Read-only WAL snapshots do not acquire the compatibility store's writer lock.
pub(crate) fn has_stored_layout_content(root: &Path) -> Result<bool> {
    let legacy = root.join("workspaces.json");
    let db_path = texo_storage::database_path(&legacy);
    if !db_path.exists() {
        ensure!(
            !db_path.with_extension("sqlite3.migrated").exists(),
            "migrated layout database missing"
        );
        return if legacy.exists() {
            let layout: Value = serde_json::from_slice(&fs::read(legacy)?)?;
            ensure!(layout["list"].is_array(), "invalid legacy layout");
            Ok(has_layout_content(&layout))
        } else {
            Ok(false)
        };
    }
    let connection = Connection::open_with_flags(&db_path, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
    connection.busy_timeout(Duration::from_millis(50))?;
    let snapshot = connection.unchecked_transaction()?;
    ensure!(
        texo_storage::meta(&snapshot, "imported")?.is_some(),
        "layout database not loaded"
    );
    let mut statement = snapshot.prepare("SELECT collection,body FROM records WHERE collection IN ('workspace','folder') ORDER BY collection")?;
    let rows = statement.query_map([], |row| {
        Ok((row.get::<_, String>(0)?, row.get::<_, Vec<u8>>(1)?))
    })?;
    let mut saw_workspace = false;
    for row in rows {
        let (collection, body) = row?;
        if collection == "folder" {
            return Ok(true);
        }
        let workspace: Value = serde_json::from_slice(&body)?;
        ensure!(
            workspace["id"].as_str().is_some(),
            "invalid workspace record"
        );
        saw_workspace = true;
        if workspace_has_content(&workspace) {
            return Ok(true);
        }
    }
    ensure!(saw_workspace, "initial workspace rows not loaded");
    Ok(false)
}

pub(crate) fn load(root: &Path) -> Result<Option<Value>> {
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
    let Ok(text) = fs::read_to_string(&legacy) else {
        return Ok(None);
    };
    Ok(serde_json::from_str(&text).ok())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_sqlite_workspaces_and_folders() {
        let dir = tempfile::tempdir().unwrap();
        let db_path = dir.path().join("workspaces.sqlite3");
        let mut store = texo_storage::Store::open(&db_path, "workspaces").unwrap();
        store
            .transaction(|tx| {
                texo_storage::set_meta(tx, "currentID", b"w2")?;
                texo_storage::set_meta(tx, "imported", b"1")?;
                texo_storage::put(
                    tx,
                    "workspace",
                    "w1",
                    br#"{"id":"w1","name":"First","members":[],"layout":{"folders":[],"placement":{},"order":{},"priority":{}}}"#,
                    0,
                )?;
                texo_storage::put(
                    tx,
                    "workspace",
                    "w2",
                    br#"{"id":"w2","name":"Second","members":["s1"],"layout":{"folders":[],"placement":{"s1":"f1"},"order":{"s1":0},"priority":{}}}"#,
                    1,
                )?;
                texo_storage::put(
                    tx,
                    "folder",
                    "f1",
                    br#"{"workspace":"w2","folder":{"id":"f1","name":"Focus","collapsed":false}}"#,
                    0,
                )?;
                Ok(())
            })
            .unwrap();
        let loaded = load(dir.path()).unwrap().unwrap();
        assert_eq!(loaded["currentID"], "w2");
        assert_eq!(loaded["list"][0]["name"], "First");
        assert_eq!(loaded["list"][1]["name"], "Second");
        assert_eq!(loaded["list"][1]["layout"]["folders"][0]["name"], "Focus");
    }

    #[test]
    fn falls_back_to_legacy_json_before_migration_and_refuses_after() {
        let dir = tempfile::tempdir().unwrap();
        let legacy = dir.path().join("workspaces.json");
        fs::write(
            &legacy,
            r#"{"currentID":"w1","list":[{"id":"w1","name":"Legacy"}]}"#,
        )
        .unwrap();
        let before = load(dir.path()).unwrap().unwrap();
        assert_eq!(before["list"][0]["name"], "Legacy");

        fs::write(dir.path().join("workspaces.sqlite3.migrated"), b"migrated").unwrap();
        assert!(load(dir.path()).is_err());
    }
}
