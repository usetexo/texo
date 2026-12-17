//! JSON is the only authority for panel questions and approvals. Hooks pause
//! the native Claude process and accept a durable JSON reply, never TUI keys.
use super::*;

const DIR: &str = "TEXO_CLAUDE_JSON_HOOK_DIR";
const BIN: &str = "TEXO_CLAUDE_JSON_HOOK_BIN";

pub(super) fn settings() -> Value {
    let command = format!(
        "if [ -n \"${{{DIR}:-}}\" ] && [ -n \"${{{BIN}:-}}\" ]; then \"${BIN}\" claude-tmux-hook --dir \"${DIR}\"; else printf '{{}}\\n'; fi"
    );
    let handler = json!({"type":"command", "command":command, "timeout":HOOK_TIMEOUT + 5});
    let mut settings = json!({"hooks":{
        "PreToolUse":[{"matcher":"AskUserQuestion|ExitPlanMode", "hooks":[handler]}],
        "PermissionRequest":[{"hooks":[handler]}],
        "Elicitation":[{"hooks":[handler]}]
    }});
    let passive = json!({"type":"command", "command":command, "timeout":5});
    for event in lifecycle::EVENTS {
        settings["hooks"][*event] = json!([{"hooks":[passive]}]);
    }
    settings
}

pub(super) fn command(bin: &str, launch: &Launch, run: &Path) -> Result<String> {
    let settings_path = run.join("interactions.json");
    write_json(&settings_path, &settings())?;
    let mut argv = vec![
        "env".to_owned(),
        format!("{HOOK_DIR_ENV}="),
        format!("{HOOK_BIN_ENV}="),
        format!("{DIR}={}", run.display()),
        format!("{BIN}={}", std::env::current_exe()?.display()),
        bin.to_owned(),
    ];
    argv.extend(claude_args(launch));
    crate::skill_runtime::claude(&mut argv);
    argv.extend([
        "--settings".into(),
        settings_path.to_string_lossy().into_owned(),
    ]);
    Ok(format!(
        "exec {}",
        argv.iter()
            .map(|s| texo_proto::sh_quote(s))
            .collect::<Vec<_>>()
            .join(" ")
    ))
}

pub(super) fn questions(value: &Value) -> Result<Value> {
    if text(value, "hook_event_name") != "Elicitation" {
        let questions = crate::claude_app::shape_questions(&value["tool_input"]["questions"]);
        if questions.as_array().is_none_or(|q| q.is_empty()) {
            bail!("Claude JSON question is empty");
        }
        return Ok(questions);
    }
    let message = text(value, "message");
    if value["mode"] == "url" {
        return Ok(
            json!([{"id":"action", "header":text(value,"mcp_server_name"),
            "question":format!("{message}\n{}", text(value,"url")),
            "options":[{"label":"Continue authentication in Claude TUI"},{"label":"Cancel"}]}]),
        );
    }
    // Keep the complete schema instead of guessing a form from terminal labels.
    // A JSON object can represent every field type, enum and multiselect value.
    let schema = serde_json::to_string_pretty(&value["requested_schema"])?;
    Ok(
        json!([{"id":"content", "header":text(value,"mcp_server_name"),
        "question":format!("{message}\n\nFill in a JSON object using this schema:\n{schema}"), "options":[]}]),
    )
}

pub(super) fn answer(
    value: &Value,
    answers: &serde_json::Map<String, Value>,
    cancel: bool,
) -> Result<Value> {
    if text(value, "hook_event_name") != "Elicitation" {
        let mut result = question_reply(value, answers, cancel)?;
        if value["hook_event_name"] == "PermissionRequest" && !cancel {
            let input = result["hookSpecificOutput"]["updatedInput"].take();
            result = json!({"hookSpecificOutput":{"hookEventName":"PermissionRequest",
                "decision":{"behavior":"allow","updatedInput":input}}});
        }
        return Ok(result);
    }
    if cancel {
        return Ok(denied(value, "User cancelled the answer"));
    }
    if value["mode"] == "url" {
        return match answers.get("action").and_then(Value::as_str) {
            Some("Continue authentication in Claude TUI") => Ok(json!({})),
            Some("Cancel") => Ok(denied(value, "User cancelled authentication")),
            _ => bail!("Select an authentication action"),
        };
    }
    let content = answers
        .get("content")
        .and_then(Value::as_str)
        .context("Enter a JSON object")?;
    let content: Value = serde_json::from_str(content).context("Answer is not valid JSON")?;
    let object = content.as_object().context("Answer must be a JSON object")?;
    if let Some(required) = value["requested_schema"]["required"].as_array() {
        for key in required.iter().filter_map(Value::as_str) {
            if !object.contains_key(key) {
                bail!("Answer is missing field: {key}");
            }
        }
    }
    Ok(
        json!({"hookSpecificOutput":{"hookEventName":"Elicitation", "action":"accept", "content":content}}),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::{Arc, Mutex};

    fn question() -> Value {
        json!({"hook_event_name":"PreToolUse","tool_name":"AskUserQuestion","tool_use_id":"call-json",
            "tool_input":{"questions":[{"header":"Choice","question":"Which path?","options":[
                {"label":"One","description":"Complete first description"},{"label":"Two","description":"Complete second description"}],"multiSelect":true}]}})
    }

    #[tokio::test]
    async fn json_question_does_not_read_the_screen_and_replies_once_with_original_input() {
        let dir = tempfile::tempdir().unwrap();
        let sink = Arc::new(Mutex::new(Vec::new()));
        let mut bridge = observe::tests::bridge(dir.path(), sink.clone()).await;
        // There is deliberately no tmux executable: any screen/keypress access fails.
        for name in ["pending", "responses"] {
            private_dir(&bridge.run_dir().join(name)).unwrap();
        }
        let value = question();
        bridge.pending.insert("json-request".into(), value.clone());
        bridge.show_pending().await.unwrap();
        bridge.show_pending().await.unwrap();
        let events: Vec<Value> = sink
            .lock()
            .unwrap()
            .iter()
            .map(|s| serde_json::from_str(s).unwrap())
            .collect();
        let cards: Vec<_> = events
            .iter()
            .filter(|v| v["type"] == "user_input_required")
            .collect();
        assert_eq!(cards.len(), 1);
        assert!(cards[0].get("terminal_interaction").is_none());
        assert_eq!(cards[0]["questions"][0]["multi_select"], true);
        assert_eq!(
            cards[0]["questions"][0]["options"][1]["description"],
            "Complete second description"
        );
        let answers: serde_json::Map<String, Value> =
            serde_json::from_value(json!({"Which path?":"Two, custom answer"})).unwrap();
        for _ in 0..2 {
            bridge
                .input(Input::UserInput {
                    request_id: "json-request".into(),
                    answers: answers.clone(),
                    cancel: false,
                })
                .await
                .unwrap();
        }
        let reply: Value = serde_json::from_slice(
            &std::fs::read(bridge.run_dir().join("responses/json-request.json")).unwrap(),
        )
        .unwrap();
        assert_eq!(
            reply["hookSpecificOutput"]["updatedInput"]["questions"],
            value["tool_input"]["questions"]
        );
        assert_eq!(
            reply["hookSpecificOutput"]["updatedInput"]["answers"]["Which path?"],
            "Two, custom answer"
        );
        assert_eq!(
            sink.lock()
                .unwrap()
                .iter()
                .filter(|s| s.contains("user_input_resolved"))
                .count(),
            1
        );
    }

    #[test]
    fn elicitation_preserves_typed_json_and_cancellation() {
        let value = json!({"hook_event_name":"Elicitation","mcp_server_name":"test", "message":"Choose fields",
            "requested_schema":{"type":"object","required":["enabled"],"properties":{"enabled":{"type":"boolean"}}}});
        assert!(
            questions(&value).unwrap()[0]["question"]
                .as_str()
                .unwrap()
                .contains("boolean")
        );
        let good = serde_json::from_value(
            json!({"content":"{\"enabled\":false,\"count\":2,\"tags\":[\"a\"]}"}),
        )
        .unwrap();
        let result = answer(&value, &good, false).unwrap();
        assert_eq!(result["hookSpecificOutput"]["content"]["enabled"], false);
        assert_eq!(result["hookSpecificOutput"]["content"]["count"], 2);
        assert_eq!(
            answer(&value, &good, true).unwrap()["hookSpecificOutput"]["action"],
            "cancel"
        );
        let incomplete = serde_json::from_value(json!({"content":"{}"})).unwrap();
        assert!(answer(&value, &incomplete, false).is_err());
    }

    #[test]
    fn private_process_settings_install_decisions_and_passive_lifecycle_hooks() {
        let settings = settings();
        assert_eq!(settings["hooks"].as_object().unwrap().len(), 3 + lifecycle::EVENTS.len());
        assert_eq!(settings["hooks"]["Stop"][0]["hooks"][0]["timeout"], 5);
        assert_eq!(
            settings["hooks"]["PreToolUse"][0]["matcher"],
            "AskUserQuestion|ExitPlanMode"
        );
    }

    #[tokio::test]
    async fn an_early_hook_waits_for_its_pane_identity_instead_of_being_denied() {
        let dir = tempfile::tempdir().unwrap();
        let mut bridge = observe::tests::bridge(dir.path(), Arc::new(Mutex::new(Vec::new()))).await;
        bridge.record.json_interactions = true;
        let queue = bridge.run_dir().join("queue");
        private_dir(&queue).unwrap();
        let request = queue.join("early.json");
        write_json(&request, &question()).unwrap();
        bridge.drain_hooks().await.unwrap();
        assert!(request.exists());
        assert!(bridge.pending.is_empty());
        assert!(!bridge.run_dir().join("responses").exists());
    }
}
