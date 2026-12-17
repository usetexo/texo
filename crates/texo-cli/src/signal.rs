//!
//!

use anyhow::{Context, Result};
use texo_proto::broker::Request;
use texo_proto::model::{ProgressState, SessionState, TerminalProgress};
use texo_proto::{AgentSession, AgentTool, REVIEW_PENDING_REASON, SessionId};
use serde::Deserialize;
use std::path::{Path, PathBuf};

use crate::client::Client;

fn requests_for_outcome(session: SessionId, outcome: Outcome) -> Vec<Request> {
    let mut requests = Vec::with_capacity(4);
    if !outcome.touched.is_empty() {
        requests.push(Request::TouchedFiles {
            session: session.clone(),
            paths: outcome.touched,
        });
    }
    match outcome.task {
        TaskUpdate::Keep => {}
        TaskUpdate::Set(task) => requests.push(Request::SetSessionTask {
            session: session.clone(),
            task: Some(task),
        }),
        TaskUpdate::Clear => requests.push(Request::SetSessionTask {
            session: session.clone(),
            task: None,
        }),
    }
    match outcome.agent {
        AgentUpdate::Keep => {}
        AgentUpdate::Set(agent) => requests.push(Request::SetSessionAgent {
            session: session.clone(),
            agent: Some(agent),
        }),
        AgentUpdate::Clear => requests.push(Request::SetSessionAgent {
            session: session.clone(),
            agent: None,
        }),
    }
    match outcome.handoff {
        HandoffUpdate::Keep => {}
        HandoffUpdate::Set(handoff) => requests.push(Request::SetSessionHandoff {
            session: session.clone(),
            handoff: Some(handoff),
        }),
        HandoffUpdate::Clear => requests.push(Request::SetSessionHandoff {
            session: session.clone(),
            handoff: None,
        }),
    }
    if let Some(state) = outcome.state {
        requests.push(Request::SetSessionState { program_records: None, session, state, source: Default::default() });
    }
    requests
}

async fn send_requests(client: &mut Client, requests: &[Request]) -> Result<()> {
    for request in requests {
        client.request(request.clone()).await?;
    }
    Ok(())
}

fn queue_requests_in(dir: &std::path::Path, requests: &[Request]) -> Result<std::path::PathBuf> {
    use std::io::Write;
    use std::time::{SystemTime, UNIX_EPOCH};

    std::fs::create_dir_all(dir).with_context(|| format!("Failed to create {}", dir.display()))?;
    let stamp = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos();
    let stem = format!("{stamp:020}-{:010}", std::process::id());
    let final_path = dir.join(format!("{stem}.json"));
    let tmp_path = dir.join(format!(".{stem}.tmp"));
    let bytes = serde_json::to_vec(requests).context("Failed to serialize queued hook")?;
    let mut file = std::fs::File::create(&tmp_path)
        .with_context(|| format!("Failed to create {}", tmp_path.display()))?;
    file.write_all(&bytes)
        .with_context(|| format!("Failed to write {}", tmp_path.display()))?;
    file.sync_all()
        .with_context(|| format!("Failed to sync {}", tmp_path.display()))?;
    std::fs::rename(&tmp_path, &final_path).with_context(|| {
        format!("Failed to commit queued hook {}", final_path.display())
    })?;
    Ok(final_path)
}

fn queue_requests(requests: &[Request]) -> Result<std::path::PathBuf> {
    queue_requests_in(&texo_proto::paths::pending_hooks_dir(), requests)
}

fn current_session() -> Option<SessionId> {
    match std::env::var("TEXO_SESSION") {
        Ok(id) if !id.is_empty() => Some(SessionId::from_raw(id)),
        _ => None,
    }
}

///
fn require_session() -> Result<SessionId> {
    current_session()
        .context("Not inside a texo session (TEXO_SESSION is unset). This command is for scripts running inside a session")
}

pub async fn report(state: SessionState) -> Result<()> {
    report_for(require_session()?, state).await
}

///
pub fn parse_progress(value: &str, percent: Option<u8>) -> Result<Option<TerminalProgress>> {
    let clamp = |p: u8| p.min(100);
    let (state, percent) = match value.trim() {
        "clear" | "done" => return Ok(None),
        "busy" | "indeterminate" => (ProgressState::Indeterminate, None),
        "error" => (ProgressState::Error, percent.map(clamp)),
        "pause" | "paused" => (ProgressState::Paused, percent.map(clamp)),
        number => {
            let parsed = number
                .parse::<u32>()
                .ok()
                .with_context(|| format!("Invalid progress {value:?}: expected 0–100 or busy / error / pause / clear"))?;
            (ProgressState::Normal, Some(parsed.min(100) as u8))
        }
    };
    Ok(Some(TerminalProgress { state, percent }))
}

pub async fn progress(value: &str, percent: Option<u8>) -> Result<()> {
    let progress = parse_progress(value, percent)?;
    let session = require_session()?;
    let mut client = Client::connect_existing()
        .await
        .context("Progress was not reported because the broker is not running. Open the app or run `texo ls` to start it")?;
    match client.request(Request::SetSessionProgress { session, progress }).await? {
        texo_proto::broker::Response::Error { message } => {
            anyhow::bail!("Broker rejected progress: {message} (this machine's Core may need an upgrade)")
        }
        _ => Ok(()),
    }
}

async fn report_for(session: SessionId, state: SessionState) -> Result<()> {
    let mut client = Client::connect_existing()
        .await
        .context("State was not reported because the broker is not running. Open the app or run `texo ls` to start it")?;
    client
        .request(Request::SetSessionState { program_records: None, session, state, source: texo_proto::broker::StatusSource::Explicit })
        .await?;
    Ok(())
}

///
///
/// `{"hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{...},
///   "session_id":"…","turn_id":"…","cwd":"…","permission_mode":"…"}`
///
#[derive(Deserialize)]
struct HookPayload {
    #[serde(default)]
    hook_event_name: Option<String>,
    ///
    #[serde(default, alias = "thread-id")]
    session_id: Option<String>,
    ///
    #[serde(default)]
    cwd: Option<std::path::PathBuf>,
    #[serde(default, rename = "type")]
    kind: Option<String>,
    #[serde(default)]
    message: Option<String>,
    #[serde(default)]
    tool_name: Option<String>,
    ///
    #[serde(default)]
    tool_input: Option<serde_json::Value>,
    #[serde(default)]
    reason: Option<String>,
    ///
    ///
    #[serde(default)]
    session_title: Option<String>,
    ///
    #[serde(default, alias = "last-assistant-message")]
    last_assistant_message: Option<String>,
}

#[derive(Debug, PartialEq, Eq)]
pub enum TaskUpdate {
    Keep,
    Set(String),
    Clear,
}

#[derive(Debug, PartialEq, Eq)]
pub enum AgentUpdate {
    Keep,
    Set(AgentSession),
    Clear,
}

#[derive(Debug, PartialEq, Eq)]
pub enum HandoffUpdate {
    Keep,
    Set(String),
    Clear,
}

#[derive(Debug, PartialEq, Eq)]
pub struct Outcome {
    pub state: Option<SessionState>,
    pub task: TaskUpdate,
    pub agent: AgentUpdate,
    pub handoff: HandoffUpdate,
    pub touched: Vec<String>,
}

impl Outcome {
    fn retain_metadata(&mut self) {
        self.state = None;
    }
}

///
///
/// Claude tools include `Write`, `Edit`, `MultiEdit` and `NotebookEdit`.
///
///
///
fn is_writing_tool(tool: &str) -> bool {
    matches!(
        tool.to_ascii_lowercase().as_str(),
        "write"
            | "edit"
            | "multiedit"
            | "notebookedit"
            | "notebook_edit"
            | "apply_patch"
            | "applypatch"
            | "patch"
            | "write_file"
            | "edit_file"
            | "write_to_file"
            | "replace_file_content"
            | "multi_replace_file_content"
            | "delete_file"
            | "exec"
    )
}

///
///
/// 2. `{"notebook_path": "…"}` —— NotebookEdit
///
fn edited_paths(tool: Option<&str>, input: Option<&serde_json::Value>, cwd: Option<&Path>) -> Vec<String> {
    let (Some(tool), Some(input)) = (tool, input) else { return Vec::new() };
    if !is_writing_tool(tool) {
        return Vec::new();
    }
    let by_key = !tool.eq_ignore_ascii_case("exec");

    let mut raw: Vec<String> = Vec::new();
    if by_key {
        for key in [
            "file_path",
            "filePath",
            "notebook_path",
            "notebookPath",
            "path",
            "target_file",
            "TargetFile",
            "absolute_path",
            "AbsolutePath",
        ] {
            if let Some(p) = input.get(key).and_then(|v| v.as_str()) {
                raw.push(p.to_string());
            }
        }
        if let Some(changes) = input.get("changes").and_then(|v| v.as_object()) {
            raw.extend(changes.keys().cloned());
        }
    }
    collect_strings(input, &mut |text| raw.extend(paths_in_patch(text)));

    let mut out: Vec<String> = Vec::new();
    for path in raw {
        let path = PathBuf::from(path);
        let absolute = if path.is_absolute() {
            path
        } else {
            match cwd {
                Some(cwd) => cwd.join(path),
                None => continue,
            }
        };
        let text = absolute.to_string_lossy().into_owned();
        if !out.contains(&text) {
            out.push(text);
        }
    }
    out
}

///
fn paths_in_patch(text: &str) -> Vec<String> {
    patch_lines(text)
        .filter_map(|line| {
            let line = line.trim();
            for head in ["*** Add File: ", "*** Update File: ", "*** Delete File: "] {
                if let Some(rest) = line.strip_prefix(head) {
                    let rest = rest.trim().trim_end_matches(['"', '\'', ';', '`']).trim();
                    if !rest.is_empty() {
                        return Some(rest.to_string());
                    }
                }
            }
            None
        })
        .collect()
}

///
///
/// ```text
/// const patch = "*** Begin Patch\n*** Update File: /a/b.rs\n@@ …";
/// ```
///
fn patch_lines(text: &str) -> impl Iterator<Item = &str> {
    text.split('\n').flat_map(|line| line.split("\\n"))
}

fn collect_strings(value: &serde_json::Value, f: &mut impl FnMut(&str)) {
    match value {
        serde_json::Value::String(s) => f(s),
        serde_json::Value::Array(items) => items.iter().for_each(|v| collect_strings(v, f)),
        serde_json::Value::Object(map) => map.values().for_each(|v| collect_strings(v, f)),
        _ => {}
    }
}

const MAX_TASK: usize = 60;

///
fn summarize(raw: &str) -> Option<String> {
    let line = raw.lines().map(str::trim).find(|l| !l.is_empty())?;
    let cleaned = texo_proto::model::sanitize_title(line);
    if cleaned.is_empty() {
        return None;
    }
    if cleaned.chars().count() <= MAX_TASK {
        return Some(cleaned);
    }
    let mut out: String = cleaned.chars().take(MAX_TASK).collect();
    out.push('…');
    Some(out)
}

const BACKGROUND: &str = texo_proto::BACKGROUND_WORK;

///
fn is_idle_notice(message: Option<&str>) -> bool {
    message.is_some_and(|m| m.contains("waiting for your input"))
}

const HANDOFF_LABELS: [&str; 3] = ["改了", "要看", "下一步"];

///
fn parse_handoff(text: &str) -> Option<String> {
    let mut found: [Option<String>; 3] = [None, None, None];
    for raw in text.lines() {
        let line = raw
            .trim()
            .trim_start_matches(['-', '*', '•'])
            .trim_start()
            .trim_start_matches("**");
        for (i, label) in HANDOFF_LABELS.iter().enumerate() {
            let Some(rest) = line.strip_prefix(label) else { continue };
            let rest = rest.trim_start_matches("**").trim_start();
            let Some(rest) = rest.strip_prefix(['：', ':']) else { continue };
            let body = rest.trim().trim_matches('*').trim();
            found[i] = Some(format!("{label}：{body}"));
            break;
        }
    }
    let lines: Vec<String> = found.into_iter().flatten().collect();
    if lines.is_empty() {
        return None;
    }
    let joined = texo_proto::model::sanitize_handoff(&lines.join("\n"));
    (!joined.is_empty()).then_some(joined)
}

const STOP_FAILURE_REASON: &str = "出错停了";

fn handoff_from(last_message: Option<&str>) -> HandoffUpdate {
    match last_message {
        None => HandoffUpdate::Keep,
        Some(text) => parse_handoff(text).map_or(HandoffUpdate::Clear, HandoffUpdate::Set),
    }
}

fn handoff_update(event: &str, last_message: Option<&str>) -> HandoffUpdate {
    match event {
        "UserPromptSubmit" | "SessionEnd" => HandoffUpdate::Clear,
        "Stop" => handoff_from(last_message),
        _ => HandoffUpdate::Keep,
    }
}

///
///
fn outcome_for_hook(
    payload: &str,
    tool: Option<AgentTool>,
    codex_title: Option<&str>,
    working: &dyn Fn() -> bool,
) -> Result<Outcome> {
    let hook: HookPayload = serde_json::from_str(payload).context("Failed to parse hook JSON")?;

    if let Some(kind) = hook.kind.as_deref() {
        return Ok(Outcome {
            state: (kind == "agent-turn-complete").then_some(SessionState::Waiting {
                why: Some(REVIEW_PENDING_REASON.into()),
            }),
            task: if kind == "agent-turn-complete" {
                codex_title
                    .and_then(summarize)
                    .map_or(TaskUpdate::Keep, TaskUpdate::Set)
            } else {
                TaskUpdate::Keep
            },
            agent: AgentUpdate::Keep,
            handoff: if kind == "agent-turn-complete" {
                handoff_from(hook.last_assistant_message.as_deref())
            } else {
                HandoffUpdate::Keep
            },
            touched: Vec::new(),
        });
    }

    let event = hook.hook_event_name.as_deref().unwrap_or("");
    let handoff = handoff_update(event, hook.last_assistant_message.as_deref());

    //
    let writing = edited_paths(
        hook.tool_name.as_deref(),
        hook.tool_input.as_ref(),
        hook.cwd.as_deref(),
    );

    let touched = if event == "PostToolUse" { writing } else { Vec::new() };

    let named = || {
        let raw = if tool == Some(AgentTool::Codex) {
            codex_title
        } else {
            hook.session_title.as_deref()
        };
        raw
            .and_then(summarize)
            .map_or(TaskUpdate::Keep, TaskUpdate::Set)
    };

    let settled = |stopped: SessionState| {
        if working() {
            SessionState::Busy {
                what: Some(BACKGROUND.into()),
            }
        } else {
            stopped
        }
    };

    let (state, task) = match event {
        //
        "UserPromptSubmit" => (Some(SessionState::Busy { what: None }), named()),
        "SessionStart" => (None, named()),
        "PreToolUse" => (
            Some(SessionState::Busy {
                what: hook.tool_name,
            }),
            TaskUpdate::Keep,
        ),
        //
        "PostToolUse" | "PostToolUseFailure" => {
            (Some(SessionState::Busy { what: None }), TaskUpdate::Keep)
        }
        //
        // `PermissionRequest`.
        //
        "Notification" => {
            let idle_notice = is_idle_notice(hook.message.as_deref());
            let waiting = SessionState::Waiting { why: hook.message };
            let state = if idle_notice {
                settled(waiting)
            } else {
                waiting
            };
            (Some(state), TaskUpdate::Keep)
        }
        "PermissionRequest" => (
            Some(SessionState::Waiting {
                why: hook
                    .tool_name
                    .map(|t| format!("要批 {t}"))
                    .or(hook.reason),
            }),
            TaskUpdate::Keep,
        ),
        "Stop" if matches!(tool, Some(AgentTool::Codex | AgentTool::OpenCode | AgentTool::Antigravity | AgentTool::Kimi | AgentTool::Grok | AgentTool::MiniMax | AgentTool::DeepSeekTui)) => (
            Some(SessionState::Waiting {
                why: Some(REVIEW_PENDING_REASON.into()),
            }),
            named(),
        ),
        "Stop" => (Some(settled(SessionState::Idle)), TaskUpdate::Keep),
        "StopFailure" => (
            Some(SessionState::Waiting {
                why: Some(STOP_FAILURE_REASON.into()),
            }),
            TaskUpdate::Keep,
        ),
        "SessionEnd" => (Some(SessionState::Idle), TaskUpdate::Clear),
        _ => (None, TaskUpdate::Keep),
    };

    let agent = match (event, tool, hook.session_id, hook.cwd) {
        ("SessionEnd", ..) => AgentUpdate::Clear,
        (_, Some(tool), Some(id), Some(cwd)) if texo_proto::model::valid_agent_id(&id) => {
            AgentUpdate::Set(AgentSession { tool, id, cwd })
        }
        _ => AgentUpdate::Keep,
    };
    Ok(Outcome {
        state,
        task,
        agent,
        handoff,
        touched,
    })
}

fn codex_title_for(payload: &str, tool: Option<&AgentTool>) -> Option<String> {
    if tool != Some(&AgentTool::Codex) {
        return None;
    }
    let hook: HookPayload = serde_json::from_str(payload).ok()?;
    let should_sync = hook.kind.as_deref() == Some("agent-turn-complete")
        || matches!(
            hook.hook_event_name.as_deref(),
            Some("SessionStart" | "UserPromptSubmit" | "Stop")
        );
    if !should_sync {
        return None;
    }
    crate::codex::thread_name(hook.session_id.as_deref()?)
        .ok()
        .flatten()
}

///
///
///
pub async fn from_antigravity_hook(event: &str) -> Result<()> {
    use tokio::io::AsyncReadExt;
    if current_session().is_none() || std::env::var_os("TEXO_ANTIGRAVITY_PANEL").is_some() { return Ok(()); }
    let mut payload = String::new();
    tokio::io::stdin().take(1024 * 1024).read_to_string(&mut payload).await?;
    if payload.trim().is_empty() { return Ok(()); }
    let normalized = antigravity_payload(event, &serde_json::from_str(&payload)?)?;
    from_hook(Some(normalized.to_string()), Some(AgentTool::Antigravity), true).await
}

fn antigravity_payload(event: &str, value: &serde_json::Value) -> Result<serde_json::Value> {
    let event = match event {
        "PreInvocation" => "UserPromptSubmit",
        "SessionStart" | "PreToolUse" | "PostToolUse" | "Stop" => event,
        _ => anyhow::bail!("Unknown Antigravity hook event"),
    };
    // Copy only the conversation handle and event metadata, excluding prompts.
    let mut payload = serde_json::json!({
        "hook_event_name": event,
        "session_id": value["conversationId"],
        "cwd": value["workspacePaths"][0],
        "tool_name": value["toolName"],
    });
    if event == "PostToolUse"
        && let Some(tool) = value["toolName"].as_str()
        && is_writing_tool(tool)
        && let Some(raw_input) = value
            .get("toolInput")
            .or_else(|| value.get("tool_input"))
            .and_then(|v| v.as_object())
    {
        let mut safe = serde_json::Map::new();
        for key in [
            "file_path",
            "filePath",
            "path",
            "TargetFile",
            "target_file",
            "AbsolutePath",
            "absolute_path",
            "notebook_path",
        ] {
            if let Some(p) = raw_input
                .get(key)
                .and_then(|v| v.as_str())
                .filter(|s| !s.is_empty())
            {
                safe.insert(key.to_string(), serde_json::Value::String(p.to_string()));
            }
        }
        if !safe.is_empty() {
            payload["tool_input"] = serde_json::Value::Object(safe);
        }
    }
    Ok(payload)
}

pub async fn from_hook(payload: Option<String>, tool: Option<AgentTool>, metadata_only: bool) -> Result<()> {
    use tokio::io::AsyncReadExt;

    let Some(session) = current_session() else { return Ok(()) };

    let payload = match payload {
        Some(p) => p,
        None => {
            let mut buf = String::new();
            tokio::io::stdin()
                .read_to_string(&mut buf)
                .await
                .context("Failed to read hook stdin")?;
            buf
        }
    };

    if payload.trim().is_empty() {
        return Ok(());
    }
    if tool == Some(AgentTool::Codex)
        && serde_json::from_str::<serde_json::Value>(&payload).ok()
            .is_some_and(|v| v["hook_event_name"] == "SessionStart")
    {
        println!("{}", serde_json::json!({"hookSpecificOutput":{
            "hookEventName":"SessionStart", "additionalContext":crate::skill_runtime::hint()
        }}));
    }
    let codex_title = codex_title_for(&payload, tool.as_ref());
    let mut outcome = outcome_for_hook(
        &payload,
        tool,
        codex_title.as_deref(),
        &|| !metadata_only && crate::background::agent_still_working(),
    )?;
    if metadata_only { outcome.retain_metadata(); }
    if outcome.touched.is_empty()
        && outcome.state.is_none()
        && outcome.task == TaskUpdate::Keep
        && outcome.agent == AgentUpdate::Keep
        && outcome.handoff == HandoffUpdate::Keep
    {
        return Ok(());
    }

    deliver(&requests_for_outcome(session, outcome)).await;
    Ok(())
}

///
pub(crate) async fn deliver(requests: &[Request]) {
    if let Some(mut client) = Client::connect_existing().await
        && send_requests(&mut client, requests).await.is_ok()
    {
        return;
    }

    let queued = queue_requests(requests).ok();
    tokio::time::sleep(std::time::Duration::from_millis(50)).await;
    if let Some(mut client) = Client::connect_existing().await
        && send_requests(&mut client, requests).await.is_ok()
        && let Some(path) = queued
    {
        let _ = std::fs::remove_file(path);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn progress_words_map_onto_the_five_osc_9_4_states() {
        let bar = |state, percent| Some(TerminalProgress { state, percent });
        assert_eq!(parse_progress("42", None).unwrap(), bar(ProgressState::Normal, Some(42)));
        assert_eq!(parse_progress("250", None).unwrap(), bar(ProgressState::Normal, Some(100)));
        assert_eq!(parse_progress("busy", Some(9)).unwrap(), bar(ProgressState::Indeterminate, None));
        assert_eq!(parse_progress("error", Some(63)).unwrap(), bar(ProgressState::Error, Some(63)));
        assert_eq!(parse_progress("error", None).unwrap(), bar(ProgressState::Error, None));
        assert_eq!(parse_progress("pause", Some(200)).unwrap(), bar(ProgressState::Paused, Some(100)));
        assert_eq!(parse_progress("clear", None).unwrap(), None);
        for typo in ["4x", "-1", "", "bsy"] {
            assert!(parse_progress(typo, None).is_err(), "{typo:?} 不能静默当成别的");
        }
    }

    #[test]
    fn antigravity_hooks_record_exact_handle_without_prompt_or_credentials() {
        let source = serde_json::json!({"conversationId":"abc-123", "workspacePaths":["/work/project"],
            "toolName":"run_command", "lastUserInput":"private prompt", "accessToken":"secret"});
        for event in ["SessionStart", "PreInvocation", "PreToolUse", "PostToolUse", "Stop"] {
            let value = antigravity_payload(event, &source).unwrap();
            let raw = value.to_string();
            assert!(!raw.contains("private prompt") && !raw.contains("secret"));
            let result = outcome_for_hook(&raw, Some(AgentTool::Antigravity), None, &|| false).unwrap();
            assert!(matches!(result.agent, AgentUpdate::Set(AgentSession { tool: AgentTool::Antigravity, ref id, .. }) if id == "abc-123"));
            if event == "PreInvocation" { assert!(matches!(result.state, Some(SessionState::Busy { .. }))); }
            if event == "Stop" { assert!(matches!(result.state, Some(SessionState::Waiting { .. }))); }
        }
        assert!(antigravity_payload("unknown", &source).is_err());

        let write_hook = serde_json::json!({
            "conversationId": "abc-123",
            "workspacePaths": ["/work/project"],
            "toolName": "write_to_file",
            "toolInput": {"TargetFile": "/work/project/src/main.rs", "CodeContent": "secret"},
            "lastUserInput": "private prompt",
            "accessToken": "secret"
        });
        let normalized = antigravity_payload("PostToolUse", &write_hook).unwrap();
        let raw = normalized.to_string();
        assert!(!raw.contains("private prompt") && !raw.contains("secret"));
        let outcome = outcome_for_hook(&raw, Some(AgentTool::Antigravity), None, &|| false).unwrap();
        assert_eq!(outcome.touched, vec!["/work/project/src/main.rs"]);
    }

    #[test]
    fn opencode_lowercase_edit_tools_and_camel_case_filepath_are_recorded() {
        let write_payload = r#"{"hook_event_name":"PostToolUse","tool_name":"write","tool_input":{"filePath":"src/a.ts"},"cwd":"/proj"}"#;
        assert_eq!(touched_of(write_payload), vec!["/proj/src/a.ts"]);
        let edit_payload = r#"{"hook_event_name":"PostToolUse","tool_name":"edit","tool_input":{"filePath":"/proj/src/b.ts"},"cwd":"/proj"}"#;
        assert_eq!(touched_of(edit_payload), vec!["/proj/src/b.ts"]);
    }

    fn outcome(payload: &str, tool: Option<AgentTool>) -> Result<Outcome> {
        outcome_for_hook(payload, tool, None, &|| false)
    }

    #[test]
    fn metadata_hooks_never_emit_state_but_preserve_resume_title_and_handoff() {
        for event in ["SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "Stop", "SessionEnd", "PermissionRequest", "Notification", "StopFailure"] {
            let raw = serde_json::json!({"hook_event_name":event, "session_id":"abc123", "cwd":"/work",
                "session_title":"修复登录", "last_assistant_message":"改了：登录\n要看：测试\n下一步：验收"}).to_string();
            let mut result = outcome(&raw, Some(AgentTool::Claude)).unwrap();
            let expected_agent = format!("{:?}", result.agent);
            let expected_task = format!("{:?}", result.task);
            let expected_handoff = format!("{:?}", result.handoff);
            result.retain_metadata();
            assert!(result.state.is_none(), "{event}");
            assert_eq!(format!("{:?}", result.agent), expected_agent);
            assert_eq!(format!("{:?}", result.task), expected_task);
            assert_eq!(format!("{:?}", result.handoff), expected_handoff);
            assert!(!requests_for_outcome(SessionId::from_raw("abc123"), result).iter()
                .any(|request| matches!(request, Request::SetSessionState { .. })), "{event}");
        }
    }

    #[test]
    fn metadata_hooks_keep_completed_file_writes_without_an_agent_handle() {
        let mut result = outcome(r#"{"hook_event_name":"PostToolUse","tool_name":"Write","tool_input":{"file_path":"/work/a.rs"}}"#, None).unwrap();
        result.retain_metadata();
        assert_eq!(result.agent, AgentUpdate::Keep);
        let requests = requests_for_outcome(SessionId::from_raw("abc123"), result);
        assert!(matches!(requests.as_slice(), [Request::TouchedFiles { paths, .. }] if paths == &["/work/a.rs"]));
    }

    fn outcome_while_working(payload: &str) -> Option<SessionState> {
        outcome_for_hook(payload, Some(AgentTool::Claude), None, &|| true)
            .unwrap()
            .state
    }

    fn state_of(payload: &str) -> Result<Option<SessionState>> {
        Ok(outcome(payload, None)?.state)
    }

    fn state_of_tool(payload: &str, tool: AgentTool) -> Result<Option<SessionState>> {
        Ok(outcome(payload, Some(tool))?.state)
    }

    fn task_of(payload: &str) -> TaskUpdate {
        outcome(payload, None).unwrap().task
    }

    fn touched_of(payload: &str) -> Vec<String> {
        outcome(payload, None).unwrap().touched
    }

    fn handoff_of(payload: &str, tool: Option<AgentTool>) -> HandoffUpdate {
        outcome(payload, tool).unwrap().handoff
    }

    #[test]
    fn opencode_hooks_preserve_handle_and_report_review_pending() {
        let payload = r#"{"hook_event_name":"Stop","session_id":"ses_test","cwd":"/tmp","session_title":"Test"}"#;
        let outcome = outcome_for_hook(payload, Some(AgentTool::OpenCode), None, &|| false).unwrap();
        assert!(matches!(outcome.state, Some(SessionState::Waiting { .. })));
        assert!(matches!(outcome.agent, AgentUpdate::Set(AgentSession { tool: AgentTool::OpenCode, .. })));
    }

    #[test]
    fn a_stop_with_the_three_lines_becomes_a_handoff() {
        let stop = r#"{"hook_event_name":"Stop","session_id":"019f","cwd":"/tmp",
            "last_assistant_message":"跑完了。\n\n- **下一步**：等你确认后跑 --dry-run\n- **改了**：release.d/context.sh 的 verify()\n**要看：** 报错文案我拿不准\n"}"#;
        assert_eq!(
            handoff_of(stop, Some(AgentTool::Claude)),
            HandoffUpdate::Set(
                "改了：release.d/context.sh 的 verify()\n要看：报错文案我拿不准\n下一步：等你确认后跑 --dry-run"
                    .into()
            )
        );
    }

    #[test]
    fn a_stop_without_the_lines_clears_the_stale_handoff() {
        let stop = r#"{"hook_event_name":"Stop","last_assistant_message":"好的，改完了。"}"#;
        assert_eq!(handoff_of(stop, Some(AgentTool::Claude)), HandoffUpdate::Clear);
        assert_eq!(
            handoff_of(r#"{"hook_event_name":"Stop","session_id":"019f"}"#, Some(AgentTool::Codex)),
            HandoffUpdate::Keep
        );
    }

    #[test]
    fn a_new_turn_and_the_session_end_clear_the_handoff() {
        assert_eq!(handoff_of(r#"{"hook_event_name":"UserPromptSubmit"}"#, None), HandoffUpdate::Clear);
        assert_eq!(handoff_of(r#"{"hook_event_name":"SessionEnd"}"#, None), HandoffUpdate::Clear);
        assert_eq!(
            handoff_of(r#"{"hook_event_name":"PreToolUse","tool_name":"Bash"}"#, None),
            HandoffUpdate::Keep
        );
        assert_eq!(
            handoff_of(r#"{"hook_event_name":"PostToolUse","tool_name":"Bash"}"#, None),
            HandoffUpdate::Keep
        );
    }

    #[test]
    fn codex_notify_carries_the_handoff_under_a_hyphenated_key() {
        let done = r#"{"type":"agent-turn-complete","thread-id":"019f","turn-id":"t1",
            "last-assistant-message":"改了：README\n要看：无\n下一步：无"}"#;
        assert_eq!(
            handoff_of(done, Some(AgentTool::Codex)),
            HandoffUpdate::Set("改了：README\n要看：无\n下一步：无".into())
        );
    }

    #[test]
    fn a_partial_handoff_still_counts_and_the_last_occurrence_wins() {
        assert_eq!(
            parse_handoff("改了: a\n改了：b\n下一步：c"),
            Some("改了：b\n下一步：c".into())
        );
        assert_eq!(parse_handoff("要看看这个"), None);
        assert_eq!(parse_handoff("改了什么：x"), None);
        let long = format!("改了：{}", "x".repeat(500));
        assert_eq!(parse_handoff(&long).unwrap().chars().count(), 200);
    }

    #[test]
    fn the_handoff_rides_along_as_its_own_request() {
        let outcome = outcome(
            r#"{"hook_event_name":"Stop","session_id":"019f","cwd":"/tmp",
                "last_assistant_message":"改了：x\n要看：y\n下一步：z"}"#,
            Some(AgentTool::Claude),
        )
        .unwrap();
        let requests = requests_for_outcome(SessionId::from_raw("a3f9k2"), outcome);
        assert!(requests.iter().any(|r| matches!(
            r,
            Request::SetSessionHandoff { handoff: Some(h), .. } if h == "改了：x\n要看：y\n下一步：z"
        )));
    }

    #[test]
    fn a_write_reports_the_file_it_wrote() {
        let payload = r#"{"hook_event_name":"PostToolUse","tool_name":"Write",
            "tool_input":{"file_path":"/proj/src/app.rs","content":"…"},"cwd":"/proj"}"#;
        assert_eq!(touched_of(payload), vec!["/proj/src/app.rs".to_string()]);
    }

    #[test]
    fn reading_a_file_is_not_changing_it() {
        let payload = r#"{"hook_event_name":"PostToolUse","tool_name":"Read",
            "tool_input":{"file_path":"/proj/src/app.rs"},"cwd":"/proj"}"#;
        assert!(touched_of(payload).is_empty());
    }

    #[test]
    fn nothing_is_recorded_before_the_tool_actually_ran() {
        let payload = r#"{"hook_event_name":"PreToolUse","tool_name":"Edit",
            "tool_input":{"file_path":"/proj/src/app.rs"},"cwd":"/proj"}"#;
        assert!(touched_of(payload).is_empty());
    }

    #[test]
    fn a_relative_path_is_resolved_against_the_agents_cwd() {
        let payload = r#"{"hook_event_name":"PostToolUse","tool_name":"apply_patch",
            "tool_input":{"input":"*** Begin Patch\n*** Update File: src/app.rs\n@@\n-a\n+b\n*** End Patch"},
            "cwd":"/proj"}"#;
        assert_eq!(touched_of(payload), vec!["/proj/src/app.rs".to_string()]);
    }

    #[test]
    fn a_patch_touching_three_files_reports_three() {
        let patch = "*** Begin Patch\n*** Add File: a.rs\n*** Update File: b.rs\n\
                     *** Delete File: c.rs\n*** End Patch";
        let payload = format!(
            r#"{{"hook_event_name":"PostToolUse","tool_name":"apply_patch",
                "tool_input":{{"input":{}}},"cwd":"/proj"}}"#,
            serde_json::to_string(patch).unwrap()
        );
        assert_eq!(
            touched_of(&payload),
            vec!["/proj/a.rs".to_string(), "/proj/b.rs".into(), "/proj/c.rs".into()]
        );
    }

    #[test]
    fn codex_applies_patches_from_inside_an_exec_script() {
        let script = "const patch = \"*** Begin Patch\\n\
                      *** Update File: /Users/n/proj/memory.md\\n@@\\n+一行\\n\
                      *** End Patch\";\ntext(await tools.apply_patch(patch));";
        let payload = format!(
            r#"{{"hook_event_name":"PostToolUse","tool_name":"exec",
                "tool_input":{{"input":{}}},"cwd":"/proj"}}"#,
            serde_json::to_string(script).unwrap()
        );
        assert_eq!(touched_of(&payload), vec!["/Users/n/proj/memory.md".to_string()]);
    }

    #[test]
    fn an_exec_that_only_looks_around_changes_nothing() {
        let payload = r#"{"hook_event_name":"PostToolUse","tool_name":"exec",
            "tool_input":{"input":"text(await tools.exec_command({cmd: \"grep -rn foo src/app.rs\"}))"},
            "cwd":"/proj"}"#;
        assert!(touched_of(payload).is_empty());
    }

    #[test]
    fn a_patch_is_found_no_matter_which_field_carries_it() {
        let payload = r#"{"hook_event_name":"PostToolUse","tool_name":"exec",
            "tool_input":{"上游下一版新起的字段":{"嵌一层":"*** Begin Patch\n*** Add File: x.rs\n*** End Patch"}},
            "cwd":"/proj"}"#;
        assert_eq!(touched_of(payload), vec!["/proj/x.rs".to_string()]);
    }

    #[test]
    fn an_unknown_tool_input_shape_is_silently_nothing() {
        let payload = r#"{"hook_event_name":"PostToolUse","tool_name":"Write",
            "tool_input":{"完全没见过的字段":1},"cwd":"/proj"}"#;
        assert!(touched_of(payload).is_empty());
    }

    #[test]
    fn a_write_also_becomes_one_touched_files_request() {
        let payload = r#"{"hook_event_name":"PostToolUse","tool_name":"Edit",
            "tool_input":{"file_path":"/proj/x.rs"},"cwd":"/proj"}"#;
        let outcome = outcome(payload, Some(AgentTool::Claude)).unwrap();
        let requests = requests_for_outcome(SessionId::from_raw("a3f9k2"), outcome);
        assert!(requests.iter().any(|r| matches!(
            r,
            Request::TouchedFiles { paths, .. } if paths == &vec!["/proj/x.rs".to_string()]
        )));
    }

    #[test]
    fn an_offline_completion_is_written_as_one_replayable_batch() {
        let dir = std::env::temp_dir().join(format!(
            "texo-hook-queue-test-{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        let outcome = outcome(
            r#"{"hook_event_name":"Stop","session_id":"019f","cwd":"/tmp"}"#,
            Some(AgentTool::Codex),
        )
        .unwrap();
        let requests = requests_for_outcome(SessionId::from_raw("a3f9k2"), outcome);
        let path = queue_requests_in(&dir, &requests).unwrap();
        let replayed: Vec<Request> =
            serde_json::from_slice(&std::fs::read(path).unwrap()).unwrap();

        assert_eq!(replayed.len(), 2, "把手和状态要作为同一批留下");
        assert!(matches!(
            replayed.last(),
            Some(Request::SetSessionState {
                state: SessionState::Waiting { .. },
                ..
            })
        ));
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn a_prompt_submission_means_the_agent_started_working() {
        let s = state_of(r#"{"hook_event_name":"UserPromptSubmit"}"#).unwrap();
        assert_eq!(s, Some(SessionState::Busy { what: None }));
    }

    #[test]
    fn a_tool_call_carries_the_tool_name_into_the_status() {
        let s = state_of(r#"{"hook_event_name":"PreToolUse","tool_name":"Bash"}"#).unwrap();
        assert_eq!(
            s,
            Some(SessionState::Busy {
                what: Some("Bash".into())
            })
        );
    }

    #[test]
    fn a_notification_is_the_one_that_asks_for_a_human() {
        let s = state_of(
            r#"{"hook_event_name":"Notification","message":"Claude needs your permission to use Bash"}"#,
        )
        .unwrap();
        match s {
            Some(SessionState::Waiting { why: Some(why) }) => {
                assert!(why.contains("permission"), "该把原因带上：{why}")
            }
            other => panic!("Notification 该映射成 Waiting，实际 {other:?}"),
        }
    }

    #[test]
    fn an_idle_notice_still_waits_when_there_is_nothing_left_to_do() {
        let s = state_of(
            r#"{"hook_event_name":"Notification","message":"Claude is waiting for your input"}"#,
        )
        .unwrap();
        assert!(matches!(s, Some(SessionState::Waiting { .. })), "{s:?}");
    }

    #[test]
    fn stopping_returns_the_session_to_idle() {
        for event in ["Stop", "SessionEnd"] {
            let s = state_of(&format!(r#"{{"hook_event_name":"{event}"}}"#)).unwrap();
            assert_eq!(s, Some(SessionState::Idle), "{event}");
        }
    }

    #[test]
    fn a_turn_that_ends_with_background_work_still_counts_as_working() {
        for payload in [
            r#"{"hook_event_name":"Stop"}"#,
            r#"{"hook_event_name":"Notification","message":"Claude is waiting for your input"}"#,
        ] {
            assert_eq!(
                outcome_while_working(payload),
                Some(SessionState::Busy {
                    what: Some(BACKGROUND.into())
                }),
                "{payload}"
            );
        }
    }

    #[test]
    fn a_permission_request_outranks_background_work() {
        for message in [
            "Claude needs your permission to use Bash",
            "某种没见过的通知",
        ] {
            let payload = format!(r#"{{"hook_event_name":"Notification","message":"{message}"}}"#);
            assert!(
                matches!(
                    outcome_while_working(&payload),
                    Some(SessionState::Waiting { .. })
                ),
                "{message}"
            );
        }
    }

    #[test]
    fn a_finished_session_is_idle_regardless_of_background_work() {
        assert_eq!(
            outcome_while_working(r#"{"hook_event_name":"SessionEnd"}"#),
            Some(SessionState::Idle)
        );
    }

    #[test]
    fn a_finished_tool_clears_the_tool_name() {
        let s = state_of(r#"{"hook_event_name":"PostToolUse","tool_name":"Bash"}"#).unwrap();
        assert_eq!(s, Some(SessionState::Busy { what: None }));
    }

    #[test]
    fn a_subagent_stopping_does_not_mean_the_session_is_idle() {
        assert_eq!(state_of(r#"{"hook_event_name":"SubagentStop"}"#).unwrap(), None);
    }

    #[test]
    fn unknown_events_are_ignored_rather_than_failing() {
        assert_eq!(
            state_of(r#"{"hook_event_name":"SomeFutureEvent"}"#).unwrap(),
            None
        );
        assert_eq!(state_of(r#"{}"#).unwrap(), None);
    }

    #[test]
    fn extra_fields_do_not_break_parsing() {
        let s = state_of(
            r#"{"hook_event_name":"Stop","session_id":"x","cwd":"/tmp","brand_new_field":[1,2]}"#,
        )
        .unwrap();
        assert_eq!(s, Some(SessionState::Idle));
    }

    #[test]
    fn malformed_json_is_reported_not_swallowed() {
        assert!(state_of("not json at all").is_err());
    }

    #[tokio::test]
    async fn a_hook_fired_outside_a_ctx_session_exits_quietly() {
        //
        unsafe { std::env::remove_var("TEXO_SESSION") };
        let result = from_hook(Some(r#"{"hook_event_name":"SessionEnd"}"#.into()), None, false).await;
        assert!(result.is_ok(), "不在会话里必须安静退出：{result:?}");
    }

    #[test]
    fn typing_signal_by_hand_outside_a_session_still_errors() {
        unsafe { std::env::remove_var("TEXO_SESSION") };
        assert!(require_session().is_err());
    }

    #[test]
    fn codex_turn_completion_waits_for_a_human_to_review_it() {
        let s = state_of_tool(
            r#"{"type":"agent-turn-complete","thread-id":"019f","turn-id":"t1","last-assistant-message":"done"}"#,
            AgentTool::Codex,
        )
        .unwrap();
        assert_eq!(
            s,
            Some(SessionState::Waiting {
                why: Some(REVIEW_PENDING_REASON.into())
            })
        );
    }


    #[test]
    fn the_title_is_the_sessions_topic_not_the_latest_prompt() {
        assert_eq!(
            task_of(
                r#"{"hook_event_name":"UserPromptSubmit","prompt":"继续","session_title":"整理今日的热门新闻"}"#
            ),
            TaskUpdate::Set("整理今日的热门新闻".into())
        );
    }

    #[test]
    fn a_prompt_alone_is_not_a_title() {
        assert_eq!(
            task_of(r#"{"hook_event_name":"UserPromptSubmit","prompt":"整理今日的热门新闻"}"#),
            TaskUpdate::Keep
        );
    }

    #[test]
    fn resuming_a_session_brings_its_title_along() {
        assert_eq!(
            task_of(r#"{"hook_event_name":"SessionStart","session_title":"整理今日的热门新闻"}"#),
            TaskUpdate::Set("整理今日的热门新闻".into())
        );
    }

    #[test]
    fn resuming_a_session_names_it_without_claiming_it_is_working() {
        assert_eq!(
            state_of(r#"{"hook_event_name":"SessionStart","session_title":"整理新闻"}"#).unwrap(),
            None
        );
    }

    #[test]
    fn only_the_first_line_becomes_the_title() {
        let payload =
            r#"{"hook_event_name":"SessionStart","session_title":"\n  修一下登录页  \n还有别的\n"}"#;
        assert_eq!(task_of(payload), TaskUpdate::Set("修一下登录页".into()));
    }

    #[test]
    fn a_long_title_is_cut_on_a_character_boundary() {
        let long = "改".repeat(200);
        let payload = format!(r#"{{"hook_event_name":"SessionStart","session_title":"{long}"}}"#);
        let TaskUpdate::Set(title) = task_of(&payload) else {
            panic!("该有标题")
        };
        assert_eq!(title.chars().count(), MAX_TASK + 1, "截断后加一个省略号");
        assert!(title.ends_with('…'));
        assert!(title.chars().all(|c| c == '改' || c == '…'), "没切出半个字");
    }

    fn agent_of(payload: &str, tool: Option<AgentTool>) -> AgentUpdate {
        outcome(payload, tool).unwrap().agent
    }

    const REAL: &str = r#"{"hook_event_name":"PreToolUse","tool_name":"Bash",
        "session_id":"df9915da-cfaa-4f7b-9507-b249e16c600c","turn_id":"019g",
        "cwd":"/Users/me/proj","permission_mode":"auto"}"#;

    #[test]
    fn every_event_carries_the_handle_back() {
        let AgentUpdate::Set(agent) = agent_of(REAL, Some(AgentTool::Claude)) else {
            panic!("PreToolUse 也该记下把手")
        };
        assert_eq!(agent.tool, AgentTool::Claude);
        assert_eq!(agent.id, "df9915da-cfaa-4f7b-9507-b249e16c600c");
        assert_eq!(agent.cwd, std::path::PathBuf::from("/Users/me/proj"));
    }

    #[test]
    fn a_hook_that_does_not_say_which_agent_it_is_records_nothing() {
        assert_eq!(agent_of(REAL, None), AgentUpdate::Keep);
    }

    #[test]
    fn ending_the_session_drops_the_handle() {
        let payload = r#"{"hook_event_name":"SessionEnd","session_id":"df9915da","cwd":"/tmp"}"#;
        assert_eq!(agent_of(payload, Some(AgentTool::Claude)), AgentUpdate::Clear);
    }

    #[test]
    fn a_bogus_session_id_is_dropped_rather_than_stored() {
        let payload = r#"{"hook_event_name":"Stop","session_id":"a'; rm -rf ~; echo '","cwd":"/tmp"}"#;
        assert_eq!(agent_of(payload, Some(AgentTool::Claude)), AgentUpdate::Keep);
    }

    #[test]
    fn codex_notify_does_not_pretend_to_know_a_handle() {
        let payload = r#"{"type":"agent-turn-complete","session_id":"019f"}"#;
        assert_eq!(agent_of(payload, Some(AgentTool::Codex)), AgentUpdate::Keep);
    }

    #[test]
    fn tool_calls_do_not_touch_the_title() {
        for event in ["PreToolUse", "PostToolUse", "Notification", "Stop"] {
            assert_eq!(
                task_of(&format!(r#"{{"hook_event_name":"{event}"}}"#)),
                TaskUpdate::Keep,
                "{event}"
            );
        }
    }

    #[test]
    fn a_finished_turn_keeps_its_title_but_a_finished_session_drops_it() {
        assert_eq!(task_of(r#"{"hook_event_name":"Stop"}"#), TaskUpdate::Keep);
        assert_eq!(
            task_of(r#"{"hook_event_name":"SessionEnd"}"#),
            TaskUpdate::Clear
        );
    }

    #[test]
    fn an_empty_or_whitespace_title_leaves_the_old_one_alone() {
        for title in ["", "   ", "\\n\\n"] {
            assert_eq!(
                task_of(&format!(
                    r#"{{"hook_event_name":"SessionStart","session_title":"{title}"}}"#
                )),
                TaskUpdate::Keep,
                "{title:?}"
            );
        }
    }

    #[test]
    fn codex_hooks_go_through_the_same_mapping_as_claudes() {
        let pre = r#"{"session_id":"019f","turn_id":"019g","cwd":"/tmp",
            "hook_event_name":"PreToolUse","model":"gpt-5.6-sol",
            "permission_mode":"bypassPermissions","tool_name":"Bash",
            "tool_input":{"command":"echo hi"},"tool_use_id":"exec-4e"}"#;
        assert_eq!(
            state_of(pre).unwrap(),
            Some(SessionState::Busy {
                what: Some("Bash".into())
            })
        );

        let stop = r#"{"session_id":"019f","turn_id":"019g","cwd":"/tmp",
            "hook_event_name":"Stop","stop_hook_active":false,
            "last_assistant_message":"收到"}"#;
        assert_eq!(state_of(stop).unwrap(), Some(SessionState::Idle));
    }

    #[test]
    fn a_turn_that_dies_on_an_api_error_stops_spinning() {
        assert_eq!(
            state_of_tool(
                r#"{"hook_event_name":"StopFailure","session_id":"s","cwd":"/tmp"}"#,
                AgentTool::Claude
            )
            .unwrap(),
            Some(SessionState::Waiting {
                why: Some(STOP_FAILURE_REASON.into())
            })
        );
        assert!(matches!(
            handoff_of(r#"{"hook_event_name":"StopFailure"}"#, Some(AgentTool::Claude)),
            HandoffUpdate::Keep
        ));
    }

    #[test]
    fn a_failed_tool_unsticks_the_tool_name_but_touches_nothing() {
        let failed = r#"{"hook_event_name":"PostToolUseFailure","tool_name":"Write",
            "tool_input":{"file_path":"/tmp/x.txt"},"cwd":"/tmp"}"#;
        assert_eq!(state_of(failed).unwrap(), Some(SessionState::Busy { what: None }));
        assert!(touched_of(failed).is_empty(), "没写成的文件不算改动");
    }

    #[test]
    fn codex_asks_for_approval_with_permission_request_not_notification() {
        assert_eq!(
            state_of(r#"{"hook_event_name":"PermissionRequest","tool_name":"Bash"}"#).unwrap(),
            Some(SessionState::Waiting {
                why: Some("要批 Bash".into())
            })
        );
        assert_eq!(
            state_of(r#"{"hook_event_name":"PermissionRequest","reason":"要写这个文件"}"#).unwrap(),
            Some(SessionState::Waiting {
                why: Some("要写这个文件".into())
            })
        );
        assert_eq!(
            state_of(r#"{"hook_event_name":"PermissionRequest"}"#).unwrap(),
            Some(SessionState::Waiting { why: None })
        );
    }

    #[test]
    fn codex_prompt_text_is_not_mistaken_for_its_title() {
        assert_eq!(
            task_of(r#"{"type":"agent-turn-complete","input-messages":["旧的","把测试跑一遍"]}"#),
            TaskUpdate::Keep
        );
    }

    #[test]
    fn codex_completion_syncs_the_title_looked_up_by_thread_id() {
        let outcome = outcome_for_hook(
            r#"{"type":"agent-turn-complete","thread-id":"019f"}"#,
            Some(AgentTool::Codex),
            Some("修好 Codex 同步"),
            &|| false,
        )
        .unwrap();
        assert_eq!(outcome.task, TaskUpdate::Set("修好 Codex 同步".into()));
    }

    #[test]
    fn a_codex_stop_also_waits_for_review_and_syncs_the_title() {
        let outcome = outcome_for_hook(
            r#"{"hook_event_name":"Stop","session_id":"019f"}"#,
            Some(AgentTool::Codex),
            Some("修好 Codex 同步"),
            &|| false,
        )
        .unwrap();
        assert_eq!(
            outcome.state,
            Some(SessionState::Waiting {
                why: Some(REVIEW_PENDING_REASON.into())
            })
        );
        assert_eq!(outcome.task, TaskUpdate::Set("修好 Codex 同步".into()));
    }

    #[test]
    fn a_title_from_an_agent_is_treated_as_untrusted_input() {
        //
        assert_eq!(
            task_of(r#"{"hook_event_name":"SessionStart","session_title":"\u001b[31m红\u0007"}"#),
            TaskUpdate::Set("[31m红".into())
        );
    }

    #[test]
    fn an_unknown_codex_event_changes_nothing() {
        assert_eq!(
            state_of(r#"{"type":"some-future-codex-event"}"#).unwrap(),
            None
        );
    }

    #[test]
    fn the_two_agents_schemas_do_not_interfere() {
        assert_eq!(
            state_of(r#"{"hook_event_name":"Stop"}"#).unwrap(),
            Some(SessionState::Idle)
        );
        assert_eq!(
            state_of(r#"{"type":"agent-turn-complete"}"#).unwrap(),
            Some(SessionState::Waiting {
                why: Some(REVIEW_PENDING_REASON.into())
            })
        );
        assert_eq!(state_of(r#"{"type":"unrelated"}"#).unwrap(), None);
    }
}
