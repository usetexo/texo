//! Claude metadata settings for one Agent process; no global configuration I/O.
use std::path::Path;
use serde_json::{Value, json};

const EVENTS: &[&str] = &[
    "SessionStart", "UserPromptSubmit", "PostToolUse", "Stop", "SessionEnd",
];

fn hook_command(texo: &Path) -> String {
    format!("{} hook --metadata-only --agent claude # texo-hook", shell_quote(&texo.display().to_string()))
}

pub(crate) fn shell_quote(s: &str) -> String {
    format!("'{}'", s.replace('\'', r"'\''"))
}

pub(super) fn session_settings(texo: &Path) -> Value {
    let mut hooks = serde_json::Map::new();
    for event in EVENTS {
        let mut group = json!({"hooks":[{"type":"command","command":hook_command(texo),"timeout":5}]});
        if *event == "PostToolUse" { group["matcher"] = json!("Write|Edit|MultiEdit|NotebookEdit"); }
        hooks.insert((*event).into(), json!([group]));
    }
    json!({"hooks":hooks})
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn metadata_hooks_only_match_supported_editing_tools() {
        let settings = session_settings(Path::new("/path with spaces/texo"));
        let hooks = settings["hooks"].as_object().unwrap();
        assert_eq!(hooks.len(), 5);
        assert!(!hooks.contains_key("PreToolUse"));
        assert_eq!(hooks["PostToolUse"][0]["matcher"], "Write|Edit|MultiEdit|NotebookEdit");
        assert!(hooks["SessionStart"][0].get("matcher").is_none());
        for event in EVENTS {
            assert!(hooks[*event][0]["hooks"][0]["command"].as_str().unwrap().contains("--metadata-only"));
        }
    }
}
