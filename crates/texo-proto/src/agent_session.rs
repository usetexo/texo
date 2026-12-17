//! Headless delegation uses the same runtime, journal and permissions as a tab.
use serde::{Deserialize, Serialize};

pub const MODEL_CONTROL_FEATURE: &str = "session_model_control_v1";
pub const QUOTA_OVERRIDE_FEATURE: &str = "session_quota_override_v1";

fn is_false(value: &bool) -> bool {
    !*value
}

/// Only ctx's interactive conversation runtimes can be restarted without
/// repeating an arbitrary startup action. TEXO_SESSION preserves their identity.
pub fn recoverable_command(command: &[String]) -> bool {
    let program = command.first().and_then(|p| std::path::Path::new(p).file_name());
    if program.is_some_and(|p| p == "texo-agent") {
        return command.iter().any(|p| p == "--stdio")
            && !command.iter().any(|p| matches!(p.as_str(), "--print" | "--companion" | "--task-worker")
                || p.starts_with("--task-worker="));
    }
    program.is_some_and(|p| p == "texo") && command.get(1).is_some_and(|p| matches!(p.as_str(),
        "codex-app" | "claude-app" | "claude-tmux-app" | "opencode-app" |
        "deepseek-app" | "kimi-app" | "minimax-app" | "grok-app" | "antigravity-app"))
}

/// Env marker on a helper terminal whose only job is to show another session's
/// official TUI; the value is that session's ID. Helpers are hidden from trees,
/// lists and child queries, never auto-followed, and reused while alive.
pub const TUI_VIEW_ENV: &str = "TEXO_VIEW_OF";

/// The command that opens a panel runtime's official TUI in a terminal, when the
/// runtime keeps one (today: Claude Code inside `claude-tmux-app`). It must run on
/// the runtime's own machine and uses the runtime's own `texo` binary.
pub fn tui_view_command(command: &[String], session: &str) -> Option<Vec<String>> {
    let program = command.first()?;
    (command.get(1).map(String::as_str) == Some("claude-tmux-app")
        && !command.iter().skip(2).any(|arg| arg == "--attach" || arg == "--stop"))
    .then(|| vec![program.clone(), "claude-tmux-app".into(), "--attach".into(), session.into()])
}

/// Whether a terminal session is such a helper view. Also recognises the older
/// helpers the Mac app created by command alone, before the env marker existed.
pub fn is_tui_view(command: &[String], env: &[(String, String)]) -> bool {
    env.iter().any(|(key, _)| key == TUI_VIEW_ENV)
        || (command.get(1).map(String::as_str) == Some("claude-tmux-app") && command.iter().any(|arg| arg == "--attach"))
}

#[cfg(test)]
mod tui_view_tests {
    use super::*;
    fn argv(items: &[&str]) -> Vec<String> { items.iter().map(|s| s.to_string()).collect() }
    #[test]
    fn only_tmux_hosted_claude_offers_a_tui_view() {
        assert_eq!(tui_view_command(&argv(&["/opt/texo", "claude-tmux-app"]), "ab12"),
            Some(argv(&["/opt/texo", "claude-tmux-app", "--attach", "ab12"])));
        assert_eq!(tui_view_command(&argv(&["texo", "claude-app"]), "ab12"), None);
        assert_eq!(tui_view_command(&argv(&["texo", "claude-tmux-app", "--attach", "x"]), "ab12"), None);
        assert_eq!(tui_view_command(&[], "ab12"), None);
    }
    #[test]
    fn helpers_are_recognised_by_marker_or_legacy_command() {
        assert!(is_tui_view(&argv(&["texo", "claude-tmux-app", "--attach", "ab12"]), &[]));
        assert!(is_tui_view(&argv(&["anything"]), &[(TUI_VIEW_ENV.into(), "ab12".into())]));
        assert!(!is_tui_view(&argv(&["claude"]), &[]));
        assert!(!is_tui_view(&argv(&["texo", "claude-tmux-app"]), &[]));
    }
}

#[cfg(test)]
mod recovery_tests {
    use super::*;
    #[test]
    fn recovery_only_starts_interactive_conversation_adapters() {
        let allowed = [vec!["/opt/texo-agent", "--stdio"], vec!["texo", "codex-app"],
            vec!["texo", "claude-tmux-app"], vec!["texo", "kimi-app"]];
        let denied = [vec!["sh", "-c", "texo codex-app"], vec!["texo-agent", "--print"],
            vec!["texo-agent", "--stdio", "--companion"], vec!["texo-agent", "--stdio", "--task-worker=x"],
            vec!["texo", "new"]];
        for command in allowed { assert!(recoverable_command(&command.into_iter().map(str::to_owned).collect::<Vec<_>>())); }
        for command in denied { assert!(!recoverable_command(&command.into_iter().map(str::to_owned).collect::<Vec<_>>())); }
    }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct RequiredModel {
    pub model: String,
    pub effort: String,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(tag = "action", rename_all = "snake_case", deny_unknown_fields)]
pub enum Action {
    /// Bounded status metadata for unattended polling, without task text.
    Observe,
    /// Automatic continuation: runtime must atomically confirm idle + cursor.
    Wake { request_id: String, text: String, after_sequence: u64 },
    /// Runtime atomically checks idle/cursor, then exits cooperatively.
    TeamExit { request_id: String, after_sequence: u64 },
    /// Typed, independently journaled team mail. It never grants user consent.
    TeamMessage { request_id: String, text: String, after_sequence: u64 },
    /// Reserve before delivery; an uncertain delivery is never replayed.
    Send {
        request_id: String,
        text: String,
        #[serde(default, skip_serializing_if = "is_false")]
        allow_quota_override: bool,
    },
    /// Check the configured turn at the runtime's prompt boundary before delivery.
    SendWithModel {
        request_id: String,
        text: String,
        require_model: RequiredModel,
        #[serde(default, skip_serializing_if = "is_false")]
        allow_quota_override: bool,
    },
    Read {
        #[serde(default)]
        request_id: Option<String>,
    },
    /// Select an already-saved endpoint, without accepting/copying credentials.
    Configure {
        provider: String,
        base_url: String,
        model: String,
    },
    RestoreTeamPermissions { mode: String, after_sequence: u64 },
    SelectPermissionMode { mode: String },
    SelectModel {
        model: String,
    },
    /// Read the current runtime's catalog and its accepted/next-turn settings.
    ReadModel,
    /// Validate the selection against the current runtime's catalog and save it
    /// for this session. Omitted fields keep the current next-turn setting.
    SetModel {
        model: Option<String>,
        effort: Option<String>,
    },
}

pub fn valid_request_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= 64
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))
}

#[cfg(test)]
mod wire_tests {
    use super::*;

    #[test]
    fn quota_override_field_preserves_legacy_wire_compatibility() {
        let default_send = Action::Send {
            request_id: "r1".into(),
            text: "hi".into(),
            allow_quota_override: false,
        };
        let default_json = serde_json::to_value(&default_send).unwrap();
        assert_eq!(
            default_json,
            serde_json::json!({"action": "send", "request_id": "r1", "text": "hi"})
        );

        let legacy: Action = serde_json::from_str(
            r#"{"action":"send_with_model","request_id":"r2","text":"work","require_model":{"model":"m","effort":"high"}}"#,
        )
        .unwrap();
        assert!(matches!(
            legacy,
            Action::SendWithModel { allow_quota_override: false, .. }
        ));

        for action in [
            Action::Send {
                request_id: "r3".into(),
                text: "override".into(),
                allow_quota_override: true,
            },
            Action::SendWithModel {
                request_id: "r4".into(),
                text: "override".into(),
                require_model: RequiredModel {
                    model: "m".into(),
                    effort: "high".into(),
                },
                allow_quota_override: true,
            },
        ] {
            let wire = serde_json::to_value(&action).unwrap();
            assert_eq!(wire["allow_quota_override"], serde_json::json!(true));
            let decoded: Action = serde_json::from_value(wire).unwrap();
            assert!(matches!(
                decoded,
                Action::Send { allow_quota_override: true, .. }
                    | Action::SendWithModel { allow_quota_override: true, .. }
            ));
        }
    }
}
