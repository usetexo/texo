//! Model-facing discovery only. The complete registry still owns validation and permissions.
use serde_json::{Value, json};

pub fn group(name: &str) -> Option<&'static str> {
    match name {
        "record_check" | "read_check" | "set_acceptance" | "reconcile_feedback" => {
            Some("verification")
        }
        "memory_list" | "memory_read" | "memory_write" | "memory_delete" | "memory_search" => {
            Some("memory")
        }
        "web_search" | "web_fetch" => Some("web"),
        "delegate" | "subagent_status" => Some("research"),
        "task_start" | "team_start" | "task_status" | "task_list" | "task_send" | "task_stop"
        | "task_reply" | "task_reconcile" => Some("tasks"),
        "activity" | "save_handoff" | "read_user_request" | "compact_context" => Some("workflow"),
        "language_server" | "apply_refactor" => Some("lsp"),
        "mcp_content" => Some("mcp"),
        // Browser/computer availability is already announced by the connected host.
        "read_file"
        | "view_image"
        | "list_files"
        | "file_info"
        | "search_text"
        | "edit_file"
        | "write_file"
        | "replace_file"
        | "shell"
        | "command_status"
        | "command_stop"
        | "preview_server"
        | "read_tool_output"
        | "load_skill"
        | "read_skill_resource"
        | "request_user_input"
        | "load_tools"
        | "tool_help"
        | "browser"
        | "computer" => None,
        _ => Some("mcp"),
    }
}

pub fn name(definition: &Value) -> &str {
    definition["function"]["name"].as_str().unwrap_or_default()
}

pub fn groups(definitions: &[Value]) -> Vec<&'static str> {
    definitions
        .iter()
        .filter_map(|d| group(name(d)))
        .collect::<std::collections::BTreeSet<_>>()
        .into_iter()
        .collect()
}

pub fn definition(definitions: &[Value]) -> Value {
    let groups = groups(definitions);
    let entries = groups
        .iter()
        .map(|g| {
            let names = definitions
                .iter()
                .filter(|d| group(name(d)) == Some(*g))
                .map(name)
                .collect::<Vec<_>>();
            // A large configured MCP catalog is discoverable by loading the group.
            let short = names
                .iter()
                .take(10)
                .copied()
                .collect::<Vec<_>>()
                .join(", ");
            format!("{g}: {short}{}", if names.len() > 10 { ", …" } else { "" })
        })
        .collect::<Vec<_>>()
        .join("; ");
    json!({"type":"function","function":{"name":"load_tools",
        "description":format!("Load optional tool groups for subsequent requests: {entries}. Loading is idempotent and retained across compaction/restart. It executes no actions and grants no permissions. Load only groups relevant to the task; ordinary directly verified fixes need no verification bookkeeping."),
        "parameters":{"type":"object","properties":{"groups":{"type":"array","minItems":1,"maxItems":8,"uniqueItems":true,"items":{"type":"string","enum":groups}}},"required":["groups"],"additionalProperties":false}}})
}

pub fn remember(loaded: &mut Vec<String>, selected: impl IntoIterator<Item = impl AsRef<str>>) {
    for group in selected {
        let group = group.as_ref();
        if !loaded.iter().any(|g| g == group) {
            loaded.push(group.into());
        }
    }
}

pub fn for_model(definitions: &[Value], loaded: &[String]) -> Vec<Value> {
    let mut out = definitions
        .iter()
        .filter(|d| group(name(d)).is_none() && name(d) != "load_tools")
        .cloned()
        .collect::<Vec<_>>();
    out.push(definition(definitions));
    // Appending in discovery order keeps earlier declarations stable as groups load.
    for selected in loaded {
        out.extend(
            definitions
                .iter()
                .filter(|d| group(name(d)) == Some(selected.as_str()))
                .cloned(),
        );
    }
    out
}

pub fn guidance(selected: &[String]) -> String {
    let mut notes = vec!["Tools are available in the next request. Existing permissions, source restrictions and full argument validation still apply.".to_string()];
    if selected.iter().any(|g| g == "memory") {
        notes.push(include_str!("memory_prompt.txt").into());
    }
    if selected.iter().any(|g| g == "verification") {
        notes.push("Use load_skill verification-methods and its relevant resources for detailed evidence contracts. Execution observations are already retained by the runtime. Add semantic check notes when useful for sustained work; a simple directly verified task requires no ledger entry. A record is a model assessment, never automatic proof or a completion gate.".into());
    }
    notes.join("\n\n")
}

#[cfg(test)]
mod tests {
    use super::*;
    fn def(name: &str) -> Value {
        json!({"function":{"name":name}})
    }
    #[test]
    fn discovery_is_ordered_idempotent_and_does_not_remove_the_registry() {
        let all = vec![
            def("read_file"),
            def("record_check"),
            def("web_fetch"),
            def("memory_read"),
        ];
        let mut loaded = vec![];
        assert!(
            !for_model(&all, &loaded)
                .iter()
                .any(|d| name(d) == "record_check")
        );
        remember(&mut loaded, ["web"]);
        let before = for_model(&all, &loaded);
        remember(&mut loaded, ["memory", "web"]);
        let after = for_model(&all, &loaded);
        assert_eq!(loaded, vec!["web", "memory"]);
        assert_eq!(&after[..before.len()], before.as_slice());
        assert_eq!(all.len(), 4);
        assert!(after.iter().any(|d| name(d) == "memory_read"));
        assert!(!after.iter().any(|d| name(d) == "record_check"));
    }

    #[test]
    fn preview_is_core_and_workflow_loading_does_not_duplicate_it() {
        let all = vec![def("read_file"), def("preview_server"), def("activity")];
        let initial = for_model(&all, &[]);
        assert_eq!(initial.iter().map(name).collect::<Vec<_>>(),
                   vec!["read_file", "preview_server", "load_tools"]);
        let loaded = for_model(&all, &["workflow".into()]);
        assert_eq!(&loaded[..initial.len()], initial.as_slice());
        assert_eq!(loaded.iter().filter(|d| name(d) == "preview_server").count(), 1);
        assert_eq!(name(loaded.last().unwrap()), "activity");
    }
}
