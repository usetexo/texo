//! Thin CLI wrapper delegating layout host operations to shared `texo_layout::host`.
use anyhow::Result;
use serde_json::Value;
use std::path::Path;

pub(crate) fn handle_at(root: &Path, request: &Value) -> Result<Value> {
    let machine = texo_proto::paths::layout_machine_in(root);
    let seed = crate::workspaces_store::load(root).ok().flatten();
    texo_layout::host::handle(root, &machine, seed.as_ref(), request)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn direct_startup_fallback_uses_the_same_identity_as_the_mac_gui() {
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(
            dir.path().join("machine-id"),
            "00000000-0002-4000-8000-000000000002\n",
        )
        .unwrap();
        let seed = json!({"currentID":"w","list":[{"id":"w","name":"Work","members":["s"],
            "layout":{"folders":[{"id":"f","name":"Review"}],"placement":{"s":"f"},"tags":{"s":["original"]}}}]});
        texo_layout::host::handle(
            dir.path(),
            "mac-000000000002",
            Some(&seed),
            &json!({"op":"query"}),
        )
        .unwrap();
        let view = handle_at(dir.path(), &json!({"op":"query"})).unwrap();
        assert_eq!(view["list"][0]["members"], json!(["s"]));
        assert_eq!(view["list"][0]["layout"]["placement"]["s"], "f");
        assert_eq!(view["list"][0]["layout"]["tags"]["s"], json!(["original"]));
    }

    #[test]
    fn capabilities_execute_and_idempotent_query_work_in_core_host() {
        let dir = tempfile::tempdir().unwrap();
        let cap = handle_at(dir.path(), &json!({ "op": "layout_transaction", "action": "capabilities" })).unwrap();
        assert_eq!(cap["outcome"], "saved");
        let authority = cap["authority"].clone();
        let ws_id = cap["layout"]["currentID"].as_str().unwrap().to_string();

        let cmd = json!({ "op": "create_folder", "workspace": ws_id, "id": "f1", "name": "Focus", "parent": Value::Null });
        let intent = json!({
            "requestID": texo_layout::host::new_uuid(),
            "identity": authority["identity"],
            "base": authority["version"],
            "commandJSON": serde_json::to_string(&cmd).unwrap(),
        });
        let exec = handle_at(dir.path(), &json!({ "op": "layout_transaction", "action": "execute", "intent": intent })).unwrap();
        assert_eq!(exec["outcome"], "saved", "{exec}");
        assert_eq!(exec["layout"]["list"][0]["layout"]["folders"][0]["name"], "Focus");

        let queried = handle_at(dir.path(), &json!({ "op": "layout_transaction", "action": "query", "intent": intent })).unwrap();
        assert_eq!(queried["outcome"], "saved");
        assert_eq!(queried["receipt"], exec["receipt"]);
    }

    #[test]
    fn place_node_manage_folder_and_collapsed_work_in_core_host() {
        let dir = tempfile::tempdir().unwrap();
        let cap = handle_at(dir.path(), &json!({ "op": "layout_transaction", "action": "capabilities" })).unwrap();
        let ws_id = cap["layout"]["currentID"].as_str().unwrap().to_string();
        let mut auth = cap["authority"].clone();

        for (id, name) in [("f1", "重点"), ("f2", "review"), ("f3", "本周")] {
            let cmd = json!({ "op": "create_folder", "workspace": ws_id, "id": id, "name": name, "parent": Value::Null });
            let exec = handle_at(dir.path(), &json!({
                "op": "layout_transaction",
                "action": "execute",
                "intent": {
                    "requestID": texo_layout::host::new_uuid(),
                    "identity": auth["identity"],
                    "base": auth["version"],
                    "commandJSON": serde_json::to_string(&cmd).unwrap(),
                },
            })).unwrap();
            assert_eq!(exec["outcome"], "saved", "{exec}");
            auth = exec["authority"].clone();
        }

        let place = json!({
            "op": "place_node",
            "workspace": ws_id,
            "node": "f1",
            "kind": "folder",
            "parent": Value::Null,
            "after": "f2",
            "temporary": false,
            "siblings": ["f2", "f3"],
        });
        let moved = handle_at(dir.path(), &json!({
            "op": "layout_transaction",
            "action": "execute",
            "intent": {
                "requestID": texo_layout::host::new_uuid(),
                "identity": auth["identity"],
                "base": auth["version"],
                "commandJSON": serde_json::to_string(&place).unwrap(),
            },
        })).unwrap();
        assert_eq!(moved["outcome"], "saved", "{moved}");
        let folders: Vec<&str> = moved["layout"]["list"][0]["layout"]["folders"]
            .as_array()
            .unwrap()
            .iter()
            .filter_map(|f| f["id"].as_str())
            .collect();
        assert_eq!(folders, vec!["f2", "f1", "f3"]);
    }
}
