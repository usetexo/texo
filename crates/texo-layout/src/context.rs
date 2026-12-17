//! Business queries for launch defaults. Native hosts adapt their tree codecs.
use serde_json::{Value, json};
use std::collections::BTreeSet;

pub fn resolve(layout: &Value, workspace: &Value, folder: Option<&str>, machine: &str) -> Value {
    let folders = layout["folders"].as_array().cloned().unwrap_or_default();
    let binding = |node: &Value| {
        if machine == "local" {
            node["cwd"]
                .as_str()
                .filter(|s| !s.trim().is_empty())
                .map(str::to_string)
        } else {
            node["remoteCwds"][machine]
                .as_str()
                .filter(|s| !s.trim().is_empty())
                .map(str::to_string)
        }
    };
    let mut cwd = None;
    let mut from = None;
    let mut declared = None;
    let mut current = folder.map(str::to_string);
    let mut seen = BTreeSet::new();
    while let Some(id) = current {
        if !seen.insert(id.clone()) {
            break;
        }
        let Some(node) = folders.iter().find(|f| f["id"] == id) else {
            break;
        };
        if cwd.is_none() {
            cwd = binding(node);
            if cwd.is_some() {
                from = node["name"].as_str().map(str::to_string);
            }
        }
        if declared.is_none() {
            declared = node["webProfile"].as_str().map(str::to_string);
        }
        current = node["parent"].as_str().map(str::to_string);
    }
    if cwd.is_none() {
        cwd = binding(workspace);
        if cwd.is_some() {
            from = workspace["name"].as_str().map(str::to_string);
        }
    }
    let profile = declared
        .as_deref()
        .or_else(|| workspace["webProfile"].as_str())
        .filter(|s| !s.is_empty());
    json!({"cwd":cwd,"from":from,"declaredProfile":declared,"profile":profile})
}

/// Read compatibility preferences on the target device; never emit account OPs.
pub fn local_view(mut state: Value, preferences: &Value) -> Value {
    let view = &preferences["layout"];
    if view["version"] != 1 {
        return state;
    }
    if state["list"]
        .as_array()
        .is_some_and(|list| list.iter().any(|w| w["id"] == view["currentID"]))
    {
        state["currentID"] = view["currentID"].clone();
    }
    for w in state["list"].as_array_mut().into_iter().flatten() {
        let Some(id) = w["id"].as_str() else { continue };
        let Some(saved) = view["workspaces"].get(id) else {
            continue;
        };
        let collapsed: BTreeSet<String> = saved["collapsed"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(Value::as_str)
            .map(str::to_string)
            .collect();
        for f in w["layout"]["folders"].as_array_mut().into_iter().flatten() {
            f["collapsed"] = json!(f["id"].as_str().is_some_and(|id| collapsed.contains(id)));
        }
        for field in ["rightPane", "rightPaneFraction"] {
            if let Some(value) = saved.get(field) {
                w["layout"][field] = value.clone();
            }
        }
    }
    state
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn directories_never_borrow_another_machines_slot_and_explicit_default_stops_profile_inheritance()
     {
        let layout = json!({"folders":[{"id":"a","name":"parent","cwd":"/mac","remoteCwds":{"core":"/core"},"webProfile":"company"},{"id":"b","parent":"a","webProfile":""}]});
        let workspace =
            json!({"name":"workspace","remoteCwds":{"other":"/other"},"webProfile":"personal"});
        let core = resolve(&layout, &workspace, Some("b"), "core");
        assert_eq!(core["cwd"], "/core");
        assert_eq!(core["profile"], Value::Null);
        assert_eq!(
            resolve(&layout, &workspace, Some("b"), "local")["cwd"],
            "/mac"
        );
        assert_eq!(
            resolve(&layout, &workspace, Some("b"), "unknown")["cwd"],
            Value::Null
        );
        assert_eq!(
            resolve(&layout, &workspace, Some("missing"), "other")["cwd"],
            "/other"
        );
    }
}
