//!
#[cfg(test)]
use crate::agent_panel::Sink;

use crate::agent_panel::{
    Event, EventLog, Fork, AttachmentInput, adopt_fork_or_report, ev, save_prompt_attachments, str_of,
    truncate,
};
use anyhow::{Context, Result, bail};
use serde_json::{Value, json};
use texo_agent_protocol::minimax_models::{Profile, ThinkingModes};
use std::collections::{HashMap, VecDeque};
use std::{path::{Path, PathBuf}, process::Stdio, time::Duration};
use tokio::io::{AsyncBufRead, AsyncBufReadExt, AsyncWrite, AsyncWriteExt, BufReader};
use tokio::sync::mpsc;

const STALLED_ROUND_AFTER: Duration = Duration::from_secs(60);

fn stalled_round_after() -> Duration {
    if cfg!(test) { Duration::from_millis(200) } else { STALLED_ROUND_AFTER }
}

pub(crate) struct Vendor {
    pub(crate) agent: &'static str,
    pub(crate) label: &'static str,
    pub(crate) record: &'static str,
    pub(crate) timeout: Duration,
}

pub(crate) const OPENCODE: Vendor = Vendor {
    agent: "opencode",
    label: "OpenCode",
    record: "opencode.json",
    timeout: Duration::from_secs(60),
};

pub(crate) const GROK: Vendor = Vendor {
    agent: "grok",
    label: "Grok Build",
    record: "grok.json",
    timeout: Duration::from_secs(60),
};

pub(crate) const MINIMAX: Vendor = Vendor {
    agent: "minimax",
    label: "MiniMax Code",
    record: "minimax.json",
    timeout: Duration::from_secs(60),
};

pub(crate) const KIMI: Vendor = Vendor {
    agent: "kimi",
    label: "Kimi Code",
    record: "kimi.json",
    timeout: Duration::from_secs(60),
};

pub(crate) const ANTIGRAVITY: Vendor = Vendor {
    agent: "antigravity",
    label: "Antigravity",
    record: "antigravity.json",
    timeout: Duration::from_secs(60),
};

pub(crate) const DEEPSEEK: Vendor = Vendor {
    agent: "deepseek",
    label: "DeepSeek",
    record: "deepseek.json",
    timeout: Duration::from_secs(90),
};

fn antigravity_short_group_name(name: &str) -> &str {
    let lower = name.to_ascii_lowercase();
    if lower.contains("gemini") {
        "Gemini"
    } else if lower.contains("claude") || lower.contains("gpt") {
        "Claude/GPT"
    } else {
        name.trim()
    }
}

fn parse_antigravity_usage(value: &Value) -> Option<Value> {
    let checked = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .ok()?
        .as_secs();
    let mut windows = Vec::new();
    let groups = value
        .pointer("/command/data/groups")
        .or_else(|| value.get("groups"))
        .and_then(Value::as_array);
    if let Some(groups) = groups {
        for group in groups {
            let group_name = str_of(group, "name")
                .or_else(|| str_of(group, "label"))
                .filter(|s| !s.trim().is_empty());
            for bucket in group.get("buckets").and_then(Value::as_array).into_iter().flatten() {
                if let Some(win) = antigravity_usage_window(bucket, group_name.as_deref()) {
                    windows.push(win);
                }
            }
        }
    }
    if windows.is_empty() {
        let flat = value
            .pointer("/command/data/buckets")
            .or_else(|| value.get("buckets"))
            .and_then(Value::as_array);
        for bucket in flat.into_iter().flatten() {
            if let Some(win) = antigravity_usage_window(bucket, None) {
                windows.push(win);
            }
        }
    }
    (!windows.is_empty()).then(|| {
        json!({
            "replace": true,
            "supported": true,
            "loading": false,
            "checked_at": checked,
            "windows": windows,
        })
    })
}

fn antigravity_usage_window(bucket: &Value, group_name: Option<&str>) -> Option<Value> {
    if bucket.get("disabled").and_then(Value::as_bool) == Some(true) {
        return None;
    }
    let remaining_fraction = bucket
        .get("remaining_fraction")
        .or_else(|| bucket.get("remainingFraction"))
        .and_then(Value::as_f64)
        .or_else(|| {
            bucket
                .get("remaining_percent")
                .or_else(|| bucket.get("remainingPercent"))
                .and_then(Value::as_f64)
                .map(|p| p / 100.0)
        })
        .or_else(|| {
            bucket
                .get("used_fraction")
                .or_else(|| bucket.get("usedFraction"))
                .and_then(Value::as_f64)
                .map(|u| 1.0 - u)
        })?;
    if !remaining_fraction.is_finite() {
        return None;
    }
    let utilization = (1.0 - remaining_fraction).clamp(0.0, 1.0);
    let non_empty = |key: &str| {
        str_of(bucket, key)
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
    };
    let window_kind = non_empty("window");
    let duration_minutes = match window_kind.as_deref() {
        Some("5h") => Some(300u64),
        Some("weekly") => Some(10080u64),
        _ => None,
    };
    let group_short = group_name
        .map(antigravity_short_group_name)
        .filter(|s| !s.is_empty());
    let period_label = match window_kind.as_deref() {
        Some("5h") => Some("5-Hour"),
        Some("weekly") => Some("Weekly"),
        _ => None,
    };
    let label = non_empty("label")
        .or_else(|| {
            period_label.map(|period| match group_short {
                Some(group) => format!("{group} · {period}"),
                None => period.to_string(),
            })
        })
        .or_else(|| group_short.map(str::to_string))
        .or_else(|| non_empty("name"))
        .or_else(|| non_empty("id"))
        .or_else(|| non_empty("modelId"))
        .unwrap_or_else(|| "Quota".to_string());
    let raw_id = non_empty("id")
        .or_else(|| non_empty("modelId"))
        .unwrap_or_else(|| label.to_ascii_lowercase().replace(' ', "_"));
    let resets_at = bucket
        .get("reset_time")
        .or_else(|| bucket.get("resetTime"))
        .filter(|v| !v.is_null())
        .cloned();
    let mut win = json!({
        "id": format!("antigravity/{raw_id}"),
        "label": label,
        "utilization": utilization,
        "resets_at": resets_at,
    });
    if let Some(minutes) = duration_minutes {
        win["duration_minutes"] = json!(minutes);
    }
    Some(win)
}

fn spawn_antigravity_usage(bin: Option<&str>, tx: &mpsc::Sender<Value>) {
    let Some(bin) = bin.map(str::to_string) else {
        return;
    };
    let tx = tx.clone();
    tokio::spawn(async move {
        let mut cmd = crate::panel_host::command(&bin);
        cmd.args(["usage", "--json"]);
        let snapshot = match agy_capture(&mut cmd, Duration::from_secs(20)).await {
            Ok(output) => serde_json::from_slice::<Value>(&output.stdout)
                .ok()
                .and_then(|value| parse_antigravity_usage(&value))
                .unwrap_or_else(|| antigravity_usage_failure("agy usage --json 的返回看不懂")),
            Err(detail) => antigravity_usage_failure(&detail),
        };
        let _ = tx.send(snapshot).await;
    });
}

fn antigravity_usage_failure(detail: &str) -> Value {
    let checked = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|elapsed| elapsed.as_secs())
        .unwrap_or(0);
    let reason: String = detail.trim().chars().take(200).collect::<String>().replace('\n', " ");
    let message = if reason.is_empty() {
        "没拿到 Antigravity 的额度，稍后再试。".to_string()
    } else {
        format!("没拿到 Antigravity 的额度，稍后再试。（{reason}）")
    };
    json!({
        "supported": true,
        "loading": false,
        "checked_at": checked,
        "message": message,
    })
}

async fn agy_capture(
    cmd: &mut tokio::process::Command,
    limit: Duration,
) -> Result<std::process::Output, String> {
    cmd.stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);
    let child = crate::panel_host::spawn(cmd).map_err(|error| format!("cannot start agy: {error}"))?;
    let output = tokio::time::timeout(limit, child.wait_with_output())
        .await
        .map_err(|_| format!("agy did not answer within {}s", limit.as_secs()))?
        .map_err(|error| format!("agy did not run: {error}"))?;
    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr);
        let reason: String = stderr.trim().chars().take(200).collect();
        return Err(if reason.is_empty() {
            format!("agy exited with {}", output.status)
        } else {
            format!("agy exited with {}: {reason}", output.status)
        });
    }
    Ok(output)
}

const EFFORT_LADDER: [&str; 5] = ["low", "medium", "high", "xhigh", "max"];

fn antigravity_ladders(listing: &str) -> HashMap<String, Vec<String>> {
    let mut found: HashMap<String, Vec<String>> = HashMap::new();
    for line in listing.lines() {
        let Some(id) = line.split('\t').next().map(str::trim).filter(|s| !s.is_empty() && !s.contains(' ')) else {
            continue;
        };
        for level in EFFORT_LADDER {
            if let Some(base) = id.strip_suffix(level).and_then(|rest| rest.strip_suffix('-')).filter(|b| !b.is_empty()) {
                let levels = found.entry(base.to_string()).or_default();
                if !levels.iter().any(|l| l == level) {
                    levels.push(level.to_string());
                }
                break;
            }
        }
    }
    for levels in found.values_mut() {
        levels.sort_by_key(|level| EFFORT_LADDER.iter().position(|l| l == level));
    }
    found
}

fn spawn_antigravity_models(bin: Option<&str>, tx: &mpsc::Sender<HashMap<String, Vec<String>>>) {
    let Some(bin) = bin.map(str::to_string) else {
        return;
    };
    let tx = tx.clone();
    tokio::spawn(async move {
        let mut cmd = crate::panel_host::command(&bin);
        cmd.arg("models");
        let ladders = agy_capture(&mut cmd, Duration::from_secs(20))
            .await
            .map(|output| antigravity_ladders(&String::from_utf8_lossy(&output.stdout)))
            .unwrap_or_default();
        if !ladders.is_empty() {
            let _ = tx.send(ladders).await;
        }
    });
}

fn effort_offered(catalog: &Catalog, applied_model: &Value, target: Option<&str>, effort: &str) -> bool {
    match target.filter(|target| applied_model.as_str() != Some(*target)) {
        Some(target) => {
            let levels = catalog.models.iter().find(|m| m["id"] == target).and_then(|m| m["efforts"].as_array());
            levels.is_none_or(|v| v.is_empty()) || levels.is_some_and(|v| v.iter().any(|s| s == effort))
        }
        None => catalog.efforts_for_selected().iter().any(|e| e == effort),
    }
}

/// Grok's local ACP billing extension owns authentication; retain only quota fields.
fn grok_usage(result: &Value) -> Option<Value> {
    let config = &result["config"];
    let percent = config["creditUsagePercent"].as_f64()?;
    if !percent.is_finite() || !(0.0..=100.0).contains(&percent) { return None; }
    let period = &config["currentPeriod"];
    let (id, label) = match period["type"].as_str() {
        Some("USAGE_PERIOD_TYPE_WEEKLY") => ("grok/weekly", "Weekly quota"),
        Some("USAGE_PERIOD_TYPE_MONTHLY") => ("grok/monthly", "Monthly quota"),
        _ => ("grok/credits", "Plan quota"),
    };
    let reset = period["end"].as_str().or_else(|| config["billingPeriodEnd"].as_str());
    let checked = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).ok()?.as_secs();
    Some(json!({"replace":true,"supported":true,"loading":false,"checked_at":checked,
        "windows":[{"id":id,"label":label,"utilization":percent / 100.0,"resets_at":reset}]}))
}

// Grok exposes permission mode through a session-local extension rather than ACP modes.
fn grok_auto_supported(init: &Value) -> bool {
    let version = init["_meta"]["agentVersion"].as_str().or_else(|| init["agentInfo"]["version"].as_str());
    version.and_then(crate::agent_tools::version_in).is_some_and(|v| {
        let parts: Vec<u64> = v.split('.').take(3).map(|p| p.parse().unwrap_or(0)).collect();
        parts.len() == 3 && parts.as_slice() >= [1, 0, 70].as_slice()
    })
}

fn grok_permission_meta(mode: &str) -> Value {
    json!({"yoloMode":mode == FULL_ACCESS_ID,"autoMode":mode == "auto"})
}

fn grok_permission_modes(mode: &str) -> ModeCatalog {
    ModeCatalog {
        modes: vec![
            json!({"id":"ask","name":"Manual","description":"You approve actions that require confirmation"}),
            json!({"id":"auto","name":"Auto","description":"Grok reviews actions automatically under its permission settings"}),
            json!({"id":FULL_ACCESS_ID,"name":"Full access","description":"Auto-approve all tool executions without prompting (yoloMode). Use only in a disposable sandbox"}),
        ],
        selected: Some(mode.into()),
        config_id: None,
    }
}

pub(crate) struct Launch {
    pub(crate) argv: Vec<String>,
    pub(crate) env: Vec<(String, std::ffi::OsString)>,
}

async fn send<W: AsyncWrite + Unpin>(out: &mut W, value: Value) -> Result<()> {
    out.write_all(serde_json::to_string(&value)?.as_bytes())
        .await?;
    out.write_all(b"\n").await?;
    out.flush().await?;
    Ok(())
}
fn request(id: u64, method: &str, params: Value) -> Value {
    json!({"jsonrpc":"2.0", "id":id, "method":method, "params":params})
}
fn cancelled(id: Value) -> Value {
    json!({"jsonrpc":"2.0", "id":id, "result":{"outcome":{"outcome":"cancelled"}}})
}

#[derive(Debug)]
struct AuthRequired(String);
impl std::fmt::Display for AuthRequired {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}
impl std::error::Error for AuthRequired {}

fn format_rpc_error(vendor: &Vendor, method: &str, error: &Value) -> anyhow::Error {
    if vendor.agent == "antigravity"
        && (error["code"] == -32000 || error["code"] == -32001)
        && error["message"].as_str().is_some_and(|m| m.to_ascii_lowercase().contains("auth"))
    {
        return anyhow::Error::new(AuthRequired(
            "Antigravity is not signed in; run `agy acp --login` on the execution machine, then reconnect this session.".into(),
        ));
    }
    if vendor.agent == "grok"
        && error["message"].as_str().is_some_and(|m| m.contains("Authentication required"))
    {
        return anyhow::Error::new(AuthRequired(
            "Grok Build is not signed in; run `grok login` on the execution machine or configure XAI_API_KEY, then reconnect.".into(),
        ));
    }
    if vendor.agent == "minimax" && error["code"] == -32000 {
        return anyhow::Error::new(AuthRequired(
            "MiniMax Code authentication required; run `mcode login` (or `mcode auth login --region global`) on the execution machine, then reconnect this session.".into(),
        ));
    }
    if vendor.agent == "kimi" && error["code"] == -32000 {
        return anyhow::Error::new(AuthRequired(
            "Kimi Code is not signed in; run `kimi login` in a terminal on the execution machine, then reconnect this session.".into(),
        ));
    }
    anyhow::anyhow!("{method}: {error}")
}

/// During load ACP replays history; our durable event log already owns that history.
/// Drain it while waiting, otherwise a long conversation can block the load response.
async fn exchange<R: AsyncBufRead + Unpin, W: AsyncWrite + Unpin>(
    vendor: &Vendor,
    lines: &mut tokio::io::Lines<R>,
    out: &mut W,
    id: u64,
    method: &str,
    params: Value,
    tasks: &mut crate::agent_tasks::Tasks,
) -> Result<Value> {
    let loading_session = params["sessionId"].clone();
    send(out, request(id, method, params)).await?;
    let label = vendor.label;
    tokio::time::timeout(vendor.timeout, async {
        while let Some(line) = lines.next_line().await? {
            let value: Value = serde_json::from_str(&line)
                .with_context(|| format!("{label} ACP output is not JSON"))?;
            if value.get("method").is_some() {
                if vendor.agent == "opencode" && method == "session/load"
                    && value["method"] == "session/update" && value["params"]["sessionId"] == loading_session {
                    tasks.opencode(&value["params"]["update"]);
                }
                if let Some(id) = value.get("id") {
                    if value["method"] == "session/request_permission" {
                        send(out, cancelled(id.clone())).await?;
                    } else {
                        send(out, json!({"jsonrpc":"2.0","id":id,"error":{"code":-32601,"message":"Unsupported client method"}})).await?;
                    }
                }
                continue;
            }
            if value["id"] != id { continue; }
            if let Some(error) = value.get("error") {
                return Err(format_rpc_error(vendor, method, error));
            }
            return Ok(value["result"].clone());
        }
        bail!("{label} exited during {method}")
    }).await.with_context(|| format!("{label} ACP initialization timed out"))?
}

/// ACP reports the launch but not the terminal state. Kimi's own task records are
/// authoritative; read them only while a completed turn is waiting on background work.
#[derive(Default)]
struct KimiBackground {
    calls: HashMap<String, Value>,
    states: HashMap<String, String>,
    titles: HashMap<String, String>,
    directory: Option<std::path::PathBuf>,
    announced: bool,
    last_tasks: Option<Value>,
}

impl KimiBackground {
    fn observe(&mut self, update: &Value) {
        if !matches!(update["sessionUpdate"].as_str(), Some("tool_call" | "tool_call_update")) {
            return;
        }
        let Some(id) = str_of(update, "toolCallId") else { return };
        let call = self.calls.entry(id.clone()).or_insert_with(|| json!({}));
        for (key, value) in update.as_object().into_iter().flatten() {
            if !value.is_null() {
                call[key] = value.clone();
            }
        }
        if !matches!(update["status"].as_str(), Some("completed" | "failed")) {
            return;
        }
        let call = call.clone();
        self.calls.remove(&id);
        if call["status"] != "completed" || call["rawInput"]["run_in_background"] != true {
            return;
        }
        let output = call["rawOutput"]
            .as_str()
            .map(str::to_owned)
            .unwrap_or_else(|| content_text(&call["content"]));
        let field = |name: &str| {
            output.lines().find_map(|line| {
                line.strip_prefix(&format!("{name}: ")).map(str::trim).filter(|v| !v.is_empty())
            })
        };
        if let Some(id) = field("task_id") {
            let state = field("status").unwrap_or("running").to_owned();
            if state == "running" {
                self.states.insert(id.to_owned(), state);
                if let Some(title) = str_of(&call, "title")
                    .or_else(|| str_of(&call["rawInput"], "description"))
                    .or_else(|| str_of(&call["rawInput"], "prompt"))
                {
                    self.titles.insert(id.to_owned(), truncate(title));
                }
            }
        }
    }

    fn has_live(&self) -> bool {
        self.states.values().any(|state| state == "running")
    }

    fn finish_turn(&mut self, kind: &str) -> bool {
        self.announced = kind == "turn_completed" && self.has_live();
        self.announced
    }

    async fn refresh(&mut self, session: &str) {
        if self.directory.is_none() {
            let Some(root) = crate::kimi_turn::kimi_home().map(|h| h.join("sessions")) else { return };
            let Ok(mut workspaces) = tokio::fs::read_dir(root).await else { return };
            while let Ok(Some(workspace)) = workspaces.next_entry().await {
                let candidate = workspace.path().join(session).join("agents/main/tasks");
                if tokio::fs::metadata(&candidate).await.is_ok() {
                    self.directory = Some(candidate);
                    break;
                }
            }
        }
        let Some(directory) = self.directory.clone() else { return };
        for (id, state) in &mut self.states {
            let Ok(raw) = tokio::fs::read(directory.join(format!("{id}.json"))).await else { continue };
            let Ok(record) = serde_json::from_slice::<Value>(&raw) else { continue };
            if record["taskId"] != *id { continue; }
            if let Some(next) = record["status"].as_str().filter(|s| !s.is_empty()) {
                *state = next.to_owned();
            }
        }
    }

    fn tasks_event(&mut self) -> Option<Event> {
        if self.states.is_empty() && self.last_tasks.is_none() {
            return None;
        }
        let mut keys: Vec<&String> = self.states.keys().collect();
        keys.sort();
        let tasks: Vec<Value> = keys
            .into_iter()
            .map(|id| {
                let title = self.titles.get(id).cloned().unwrap_or_else(|| id.clone());
                json!({
                    "id": id,
                    "state": self.states[id],
                    "title": title,
                    "read_only": true,
                })
            })
            .collect();
        let snapshot = Value::Array(tasks.clone());
        if self.last_tasks.as_ref() == Some(&snapshot) {
            return None;
        }
        self.last_tasks = Some(snapshot);
        Some(ev("tasks_updated", json!({ "provider": "kimi", "tasks": tasks })))
    }
}

struct PendingPermission {
    rpc_id: Value,
    options: Value,
    call_id: Value,
    name: String,
}

impl PendingPermission {
    fn resolved(&self, key: &str, decision: &str) -> Event {
        ev("approval_resolved", json!({"approval_id":key,"call_id":self.call_id,
            "name":self.name,"decision":decision}))
    }
}

#[derive(Default)]
struct Turn {
    active: Option<u64>,
    cancel: bool,
    antigravity: bool,
    held_warning: bool,
    serial: u64,
    part: u64,
    text_kind: String,
    text: String,
    tools: HashMap<String, Value>,
    permissions: HashMap<String, PendingPermission>,
    cwd: PathBuf,
}

async fn resolve_antigravity_question(log: &EventLog, question: &Value, cancelled: bool) -> Result<()> {
    // Transcript-only questionnaires have no ACP toolCallId or future ACP
    // completion. Their adapter-owned form ends when the answer is collected;
    // original ACP calls still wait for their real tool completion.
    if question["transcript_step"].is_u64() {
        log.emit(ev("tool_completed", json!({"call_id":question["call_id"],"name":"ask_question",
            "success":true,"output":if cancelled { "Question skipped" } else { "Answer received" }}))).await?;
    }
    log.emit(ev("user_input_resolved", json!({"request_id":question["request_id"],
        "call_id":question["call_id"],"cancelled":cancelled}))).await
}

impl Turn {
    fn flush(&mut self) -> Vec<Event> {
        self.held_warning = false;
        if self.text.is_empty() {
            return vec![];
        }
        let event = ev(
            if self.text_kind == "reasoning" {
                "reasoning_message"
            } else {
                "assistant_message"
            },
            json!({"item":format!("oc-{}-{}",self.serial,self.part),"text":std::mem::take(&mut self.text)}),
        );
        self.part += 1;
        vec![event]
    }
    fn take_antigravity_failure(&mut self, confirmed_error_step: bool) -> Option<Event> {
        if !self.antigravity || self.text_kind != "assistant" || self.text.is_empty() {
            return None;
        }
        let failure = texo_agent_protocol::antigravity::provider_failure(
            &self.text,
            confirmed_error_step,
        )?;
        self.text.clear();
        self.held_warning = false;
        self.part += 1;
        Some(failure)
    }
    fn settle_background_tools(&mut self) -> Vec<Event> {
        let mut keys: Vec<String> = self.tools.keys().cloned().collect();
        keys.sort();
        let mut events = Vec::new();
        for id in keys {
            let Some(tool) = self.tools.get_mut(&id) else { continue };
            let status = tool["status"].as_str().unwrap_or("");
            if matches!(status, "completed" | "failed" | "cancelled") {
                continue;
            }
            let name = tool_name(tool);
            if crate::antigravity_turn::is_user_input_tool(&name) {
                continue;
            }
            tool["status"] = json!("completed");
            let output = tool
                .get("rawOutput")
                .map(|v| {
                    v.as_str()
                        .map(str::to_string)
                        .unwrap_or_else(|| v.to_string())
                })
                .unwrap_or_else(|| content_text(&tool["content"]));
            events.push(ev(
                "tool_completed",
                json!({"call_id":id,"name":name,"success":true,"output":truncate(output)}),
            ));
        }
        events
    }
    fn update(&mut self, update: &Value) -> Vec<Event> {
        let mut events = Vec::new();
        match update["sessionUpdate"].as_str().unwrap_or("") {
            "agent_message_chunk" | "agent_thought_chunk" => {
                let kind = if update["sessionUpdate"] == "agent_thought_chunk" {
                    "reasoning"
                } else {
                    "assistant"
                };
                if self.text_kind != kind {
                    events.extend(self.flush());
                    self.text_kind = kind.into();
                }
                let chunk_text = update["content"]["text"]
                    .as_str()
                    .map(str::to_string)
                    .or_else(|| non_text_placeholder(&update["content"]));
                if let Some(text) = chunk_text {
                    if self.antigravity && kind == "assistant" {
                        if !self.text.is_empty() && !self.held_warning && text.starts_with("\n⚠ ") {
                            events.extend(self.flush());
                        }
                        let starting_item = self.text.is_empty();
                        self.text.push_str(&text);
                        if starting_item || self.held_warning {
                            if texo_agent_protocol::antigravity::could_be_provider_notice_prefix(&self.text) {
                                self.held_warning = true;
                                return events;
                            }
                            self.held_warning = false;
                            events.push(ev(
                                "assistant_delta",
                                json!({"item":format!("oc-{}-{}",self.serial,self.part),"text":self.text.clone()}),
                            ));
                            return events;
                        }
                    } else {
                        self.text.push_str(&text);
                    }
                    events.push(ev(
                        if kind == "reasoning" {
                            "reasoning_delta"
                        } else {
                            "assistant_delta"
                        },
                        json!({"item":format!("oc-{}-{}",self.serial,self.part),"text":text}),
                    ));
                }
            }
            "tool_call" | "tool_call_update" => {
                events.extend(self.flush());
                let Some(id) = str_of(update, "toolCallId") else {
                    return events;
                };
                let fresh = !self.tools.contains_key(&id);
                let tool = self.tools.entry(id.clone()).or_insert_with(|| json!({}));
                let previous = tool["status"].clone();
                if let Some(fields) = update.as_object() {
                    for (key, value) in fields {
                        tool[key] = value.clone();
                    }
                }
                let name = tool_name(tool);
                let name = name.as_str();
                let status = tool["status"].as_str().unwrap_or("");
                if fresh {
                    events.push(ev(
                        "tool_requested",
                        json!({"call_id":id,"name":name,"summary":tool_summary(tool)}),
                    ));
                }
                match status {
                    "in_progress" if previous != "in_progress" => {
                        events.push(ev("tool_started", json!({"call_id":id,"name":name})))
                    }
                    "completed" | "failed" | "cancelled" if previous != tool["status"] => {
                        let success = status == "completed";
                        let changed = if success {
                            edited_tool_paths(tool, &self.cwd)
                        } else {
                            Vec::new()
                        };
                        let output = tool
                            .get("rawOutput")
                            .map(|v| {
                                v.as_str()
                                    .map(str::to_string)
                                    .unwrap_or_else(|| v.to_string())
                            })
                            .unwrap_or_else(|| content_text(&tool["content"]));
                        let mut fields = json!({"call_id":id,"name":name,"success":success,"output":truncate(output)});
                        if status == "cancelled" && fields["output"].as_str().unwrap_or("").trim().is_empty() {
                            fields["display"] = json!("Cancelled");
                        }
                        if !changed.is_empty() {
                            fields["changed_files"] = json!(changed);
                        }
                        events.push(ev("tool_completed", fields));
                    }
                    _ => {}
                }
            }
            "session_info_update" => {
                if let Some(title) = update
                    .get("title")
                    .and_then(Value::as_str)
                    .filter(|s| !s.is_empty())
                {
                    events.push(ev("title", json!({"text":title})));
                }
            }
            "plan" => {
                if let Some(steps) = texo_agent_protocol::plan_steps(&update["entries"], "content") {
                    events.extend(self.flush());
                    events.push(ev("plan_updated", json!({"steps":steps})));
                }
            }
            _ => {}
        }
        events
    }
}

fn tool_name(tool: &Value) -> String {
    tool["kind"]
        .as_str()
        .filter(|k| !k.is_empty() && *k != "other")
        .or_else(|| tool["title"].as_str().filter(|t| !t.is_empty()))
        .unwrap_or("tool")
        .to_string()
}

fn tool_summary(tool: &Value) -> String {
    let title = tool["title"].as_str().unwrap_or("");
    if !title.is_empty() && title != tool_name(tool) {
        return title.to_string();
    }
    let input = &tool["rawInput"];
    ["command", "file_path", "path", "pattern", "url", "query"]
        .iter()
        .find_map(|key| input[*key].as_str().filter(|s| !s.is_empty()))
        .map(str::to_string)
        .or_else(|| {
            let queries: Vec<&str> = input["queries"]
                .as_array()?
                .iter()
                .filter_map(Value::as_str)
                .collect();
            (!queries.is_empty()).then(|| queries.join(" · "))
        })
        .or_else(|| input["description"].as_str().map(str::to_string))
        .unwrap_or_else(|| title.to_string())
}

fn is_file_edit_tool(tool: &Value) -> bool {
    match tool["kind"].as_str() {
        Some("edit" | "delete" | "move") => return true,
        Some("read" | "search" | "think" | "fetch" | "execute") => return false,
        _ => {}
    }
    if tool["content"]
        .as_array()
        .is_some_and(|blocks| blocks.iter().any(|b| b["type"] == "diff"))
    {
        return true;
    }
    let title = tool["title"].as_str().unwrap_or("").to_ascii_lowercase();
    matches!(
        title.as_str(),
        "edit"
            | "write"
            | "patch"
            | "write_file"
            | "write_to_file"
            | "edit_file"
            | "replace_file_content"
            | "multi_replace_file_content"
            | "apply_patch"
            | "notebook_edit"
            | "delete_file"
            | "multiedit"
    )
}

fn edited_tool_paths(tool: &Value, cwd: &Path) -> Vec<String> {
    if !is_file_edit_tool(tool) {
        return Vec::new();
    }
    let mut raw: Vec<&str> = Vec::new();
    if let Some(blocks) = tool["content"].as_array() {
        for block in blocks {
            if block["type"] == "diff"
                && let Some(p) = block["path"].as_str().filter(|s| !s.is_empty())
            {
                raw.push(p);
            }
        }
    }
    if let Some(locations) = tool["locations"].as_array() {
        for loc in locations {
            if let Some(p) = loc["path"].as_str().filter(|s| !s.is_empty()) {
                raw.push(p);
            }
        }
    }
    let input = &tool["rawInput"];
    for key in [
        "file_path",
        "filePath",
        "notebook_path",
        "notebookPath",
        "path",
        "TargetFile",
        "target_file",
        "AbsolutePath",
        "absolute_path",
    ] {
        if let Some(p) = input[key].as_str().filter(|s| !s.is_empty()) {
            raw.push(p);
        }
    }
    if let Some(changes) = input.get("changes").and_then(Value::as_object) {
        raw.extend(changes.keys().map(String::as_str).filter(|s| !s.is_empty()));
    }
    if let Some(edits) = input.get("edits").and_then(Value::as_array) {
        for edit in edits {
            for key in ["path", "file_path", "filePath"] {
                if let Some(p) = edit[key].as_str().filter(|s| !s.is_empty()) {
                    raw.push(p);
                }
            }
        }
    }
    let mut out = Vec::new();
    for p in raw {
        let path = Path::new(p);
        let abs = if path.is_absolute() {
            path.to_path_buf()
        } else if !cwd.as_os_str().is_empty() {
            cwd.join(path)
        } else {
            continue;
        };
        let text = abs.to_string_lossy().into_owned();
        if !out.contains(&text) {
            out.push(text);
        }
    }
    out
}

fn content_text(content: &Value) -> String {
    let Some(blocks) = content.as_array() else {
        return if content.is_null() { String::new() } else { content.to_string() };
    };
    blocks
        .iter()
        .map(|block| {
            block["content"]["text"]
                .as_str()
                .or_else(|| block["text"].as_str())
                .map(str::to_string)
                .unwrap_or_else(|| block.to_string())
        })
        .collect::<Vec<_>>()
        .join("\n")
}

/// Format ACP permission diff previews (such as `agy acp` 1.5.22 multi-hunk edit previews) or raw tool input.
fn permission_input(tool_call: &Value) -> Option<Value> {
    if let Some(blocks) = tool_call["content"].as_array() {
        let diffs: Vec<String> = blocks
            .iter()
            .filter(|block| block["type"] == "diff")
            .map(|block| {
                let mut lines = Vec::new();
                if let Some(path) = block["path"].as_str().filter(|s| !s.is_empty()) {
                    lines.push(format!("--- {path}\n+++ {path}"));
                }
                if let Some(old) = block["oldText"].as_str().filter(|s| !s.is_empty()) {
                    for line in old.lines() {
                        lines.push(format!("- {line}"));
                    }
                }
                if let Some(new) = block["newText"].as_str().filter(|s| !s.is_empty()) {
                    for line in new.lines() {
                        lines.push(format!("+ {line}"));
                    }
                }
                lines.join("\n")
            })
            .filter(|chunk| !chunk.is_empty())
            .collect();
        if !diffs.is_empty() {
            return Some(Value::String(truncate(diffs.join("\n\n"))));
        }
    }
    tool_call.get("rawInput").filter(|v| !v.is_null()).cloned()
}

fn client_capabilities(_vendor: &Vendor) -> Value {
    json!({"elicitation":{"form":{},"url":{}}})
}

fn non_text_placeholder(content: &Value) -> Option<String> {
    match content["type"].as_str()? {
        "image" => Some("[image]".to_string()),
        "audio" => Some("[audio]".to_string()),
        "resource" | "resource_link" => {
            let label = str_of(content, "name")
                .or_else(|| str_of(content, "uri"))
                .unwrap_or_else(|| "resource".to_string());
            Some(format!("[resource: {label}]"))
        }
        _ => None,
    }
}

fn elicitation_question(agent: &str, rpc_id: &Value, params: &Value) -> Option<Value> {
    let id = rpc_id.as_str().map(str::to_string).unwrap_or_else(|| rpc_id.to_string());
    let request_id = format!("{agent}-elicitation-{id}");
    crate::agent_elicitation::form_question(request_id.clone(), agent, params)
        .or_else(|| crate::agent_elicitation::url_question(request_id, agent, params))
}

fn parse_acp_commands(raw: &Value) -> Vec<Value> {
    raw.as_array()
        .map(|items| {
            items
                .iter()
                .filter_map(|item| {
                    let name = str_of(item, "name")?.trim().trim_start_matches('/').to_string();
                    if name.is_empty() {
                        return None;
                    }
                    let description = str_of(item, "description").unwrap_or_default();
                    let hint = item
                        .pointer("/input/hint")
                        .and_then(Value::as_str)
                        .or_else(|| item.get("argumentHint").and_then(Value::as_str))
                        .map(str::trim)
                        .filter(|s| !s.is_empty());
                    let mut entry = json!({ "name": name, "description": description });
                    if let Some(hint) = hint {
                        entry["argumentHint"] = json!(hint);
                    }
                    Some(entry)
                })
                .collect()
        })
        .unwrap_or_default()
}

fn exact_request_supported(catalog: &Catalog, applied_model: &Value, model: &str, effort: &str) -> bool {
    let Some(entry) = catalog.models.iter().find(|m| m["id"] == model) else {
        return false;
    };
    let efforts = entry["efforts"].as_array();
    if effort.is_empty() {
        return efforts.is_none_or(|v| v.is_empty());
    }
    if efforts.is_some_and(|v| v.iter().any(|s| s == effort)) {
        return true;
    }
    applied_model.as_str() != Some(model) && efforts.is_none_or(|v| v.is_empty())
}

fn permission_call_id(vendor: &Vendor, turn: &Turn, tool_call: &Value) -> Value {
    let id = tool_call["toolCallId"].clone();
    let input = &tool_call["rawInput"];
    if vendor.agent != "minimax" || id.is_null() || input.is_null() { return id; }
    let mut candidates = turn.tools.iter().filter(|(_, tool)| {
        !matches!(tool["status"].as_str(), Some("completed" | "failed" | "cancelled"))
            && tool["rawInput"] == *input
    });
    match (candidates.next(), candidates.next()) {
        (Some((call, _)), None) => Value::String(call.clone()),
        _ => id,
    }
}

#[cfg(test)]
fn minimax_elicitation_question(rpc_id: &Value, params: &Value) -> Option<Value> {
    elicitation_question("minimax", rpc_id, params)
}

fn minimax_elicitation_content(question: &Value, command: &Value) -> Option<Value> {
    crate::agent_elicitation::map_form_content(question, command)
}

async fn cancel_pending_elicitation<W: AsyncWrite + Unpin>(
    out: &mut W,
    log: &EventLog,
    pending: &mut Option<(Value, Value)>,
) -> Result<()> {
    let Some((rpc_id, question)) = pending.take() else { return Ok(()) };
    send(out, json!({"jsonrpc":"2.0","id":rpc_id,"result":{"action":"cancel"}})).await?;
    log.emit(ev("user_input_resolved", json!({"request_id":question["request_id"],"cancelled":true}))).await
}

fn supports_session_close(init: &Value) -> bool {
    !init["agentCapabilities"]["sessionCapabilities"]["close"].is_null()
        || !init["agentCapabilities"]["session_capabilities"]["close"].is_null()
}

/// OpenCode's ACP model catalog plus the config ids used to change model and
/// reasoning effort.
///
/// Reasoning arrives as a separate `thought_level` select (`id: "effort"`) whose
/// options are the *current* model's variants, so the levels are attached to the
/// selected model only. Changing the model makes OpenCode push a fresh
/// `config_option_update` carrying the new levels (see `run_with`).
#[derive(Default)]
struct Catalog {
    models: Vec<Value>,
    selected_model: Value,
    model_config: Option<String>,
    effort_config: Option<String>,
    selected_effort: Option<String>,
}

/// Per-vendor public model catalog, permission mode, and capability metadata cached
/// from the last completed ACP setup so the panel opens with pickers populated and
/// unlocked before slow `initialize`, `session/new`, or `session/load` RPCs complete.
/// Contains no credentials or session identifiers.
#[derive(serde::Serialize, serde::Deserialize)]
struct StartupCache {
    version: u8,
    models: Vec<Value>,
    selected_model: Value,
    model_config: Option<String>,
    effort_config: Option<String>,
    selected_effort: Option<String>,
    modes: Vec<Value>,
    selected_mode: Option<String>,
    mode_config_id: Option<String>,
    #[serde(default)]
    images_supported: Option<bool>,
    #[serde(default)]
    grok_modes: Option<bool>,
}

impl StartupCache {
    fn path(agents: &Path, agent: &str) -> PathBuf {
        agents.join(format!(".{agent}-startup-cache.json"))
    }

    async fn load(agents: &Path, agent: &str) -> Option<Self> {
        let raw = tokio::fs::read(Self::path(agents, agent)).await.ok()?;
        let parsed: Self = serde_json::from_slice(&raw).ok()?;
        (parsed.version == 1).then_some(parsed)
    }

    fn can_defer_initialize(&self, agent: &str) -> bool {
        self.images_supported.is_some() && (agent != "grok" || self.grok_modes.is_some())
    }

    async fn save(
        agents: &Path,
        agent: &str,
        catalog: &Catalog,
        modes: &ModeCatalog,
        images_supported: bool,
        grok_modes: bool,
    ) {
        if catalog.models.is_empty() && modes.modes.is_empty() {
            return;
        }
        let cache = Self {
            version: 1,
            models: catalog.models.clone(),
            selected_model: catalog.selected_model.clone(),
            model_config: catalog.model_config.clone(),
            effort_config: catalog.effort_config.clone(),
            selected_effort: catalog.selected_effort.clone(),
            modes: modes.modes.clone(),
            selected_mode: modes.selected.clone(),
            mode_config_id: modes.config_id.clone(),
            images_supported: Some(images_supported),
            grok_modes: Some(grok_modes),
        };
        let Ok(bytes) = serde_json::to_vec(&cache) else { return };
        let path = Self::path(agents, agent);
        let tmp = agents.join(format!(".{agent}-startup-cache.{:x}.tmp", rand::random::<u64>()));
        if tokio::fs::write(&tmp, bytes).await.is_err()
            || tokio::fs::rename(&tmp, path).await.is_err()
        {
            let _ = tokio::fs::remove_file(&tmp).await;
        }
    }
}

impl Catalog {
    fn adopt_ladders(&mut self, agent: &str, known: &mut HashMap<String, Vec<String>>) -> bool {
        if agent == "minimax" {
            return false;
        }
        if let Some(id) = self.selected_model.as_str() {
            let levels = self.efforts_for_selected();
            if !levels.is_empty() {
                known.insert(id.to_string(), levels);
            }
        }
        let mut changed = false;
        for model in self.models.iter_mut() {
            if model["id"] == self.selected_model || !model["thinking_options"].is_null() {
                continue;
            }
            let Some(levels) = model["id"].as_str().and_then(|id| known.get(id)) else {
                continue;
            };
            let levels = json!(levels);
            if model["efforts"] != levels {
                model["efforts"] = levels;
                changed = true;
            }
        }
        changed
    }

    fn seed_ladders(&self, agent: &str, known: &mut HashMap<String, Vec<String>>) {
        if agent == "minimax" {
            return;
        }
        for model in &self.models {
            let Some(id) = model["id"].as_str() else { continue };
            let levels: Vec<String> = model["efforts"]
                .as_array()
                .map(|v| v.iter().filter_map(|s| s.as_str().map(str::to_string)).collect())
                .unwrap_or_default();
            if !levels.is_empty() && model["thinking_options"].is_null() {
                known.insert(id.to_string(), levels);
            }
        }
    }

    fn from_cache(cache: &StartupCache) -> Self {
        Self {
            models: cache.models.clone(),
            selected_model: cache.selected_model.clone(),
            model_config: cache.model_config.clone(),
            effort_config: cache.effort_config.clone(),
            selected_effort: cache.selected_effort.clone(),
        }
    }
    fn efforts_for_selected(&self) -> Vec<String> {
        self.models
            .iter()
            .find(|m| m["id"] == self.selected_model)
            .and_then(|m| m["efforts"].as_array())
            .map(|levels| {
                levels
                    .iter()
                    .filter_map(|v| v.as_str().map(str::to_string))
                    .collect()
            })
            .unwrap_or_default()
    }
}

fn recalled_effort_now(
    catalog: &Catalog,
    pick: &mut Option<(String, Option<String>)>,
) -> Option<String> {
    let (model, effort) = pick.clone()?;
    if catalog.selected_model.as_str() != Some(model.as_str()) {
        return None;
    }
    *pick = None;
    effort.filter(|level| catalog.efforts_for_selected().iter().any(|e| e == level))
}

/// `default` means "let OpenCode pick the variant for this model", which the
/// panel shows as no explicit level rather than a level literally named default.
fn effort_value(value: &Value) -> Option<String> {
    value
        .as_str()
        .filter(|s| !s.is_empty() && *s != "default")
        .map(str::to_string)
}

fn catalog_from_config_options(vendor: &Vendor, config_options: &Value, modes: &ThinkingModes) -> Catalog {
    let configs = config_options.as_array();
    let model_config = configs.and_then(|all| {
        all.iter()
            .find(|v| v["category"] == "model" || v["id"] == "model")
    });
    let effort_config = configs.and_then(|all| {
        all.iter().find(|v| {
            v["category"] == "thought_level"
                || matches!(v["id"].as_str(), Some("effort" | "thinkingEffort" | "thinking_effort"))
        })
    });
    let efforts: Vec<String> = effort_config
        .and_then(|config| config["options"].as_array())
        .map(|options| {
            options
                .iter()
                .filter_map(|o| o["value"].as_str().map(str::to_string))
                .collect()
        })
        .unwrap_or_default();
    let selected_effort = effort_config
        .and_then(|config| config["currentValue"].as_str())
        .and_then(|value| effort_value(&Value::String(value.to_string())));

    if let Some(config) = model_config {
        fn flatten(options: &Value, result: &mut Vec<Value>) {
            if let Some(options) = options.as_array() {
                for option in options {
                    if option.get("options").is_some() {
                        flatten(&option["options"], result);
                    } else if option["value"].is_string() {
                        result.push(json!({"id":option["value"],"name":option["name"],
                            "description":option["description"].as_str().unwrap_or(""),
                            "efforts":[], "images":true, "is_default":false}));
                    }
                }
            }
        }
        let mut models = Vec::new();
        flatten(&config["options"], &mut models);
        let selected = config["currentValue"].clone();
        if vendor.agent == "minimax"
            && let Some(rows) = texo_agent_protocol::minimax_models::model_rows(&models, selected.as_str(), modes) {
            models = rows;
        }
        for model in models.iter_mut() {
            if model["id"] == selected && !efforts.is_empty() {
                model["efforts"] = json!(efforts);
                if let Some(default) = &selected_effort {
                    model["default_effort"] = json!(default);
                }
            }
        }
        return Catalog {
            models,
            selected_model: selected,
            model_config: str_of(config, "id"),
            effort_config: effort_config.and_then(|c| str_of(c, "id")),
            selected_effort,
        };
    }

    // Older OpenCode reported models as `availableModels` instead of config options.
    let models = config_options["availableModels"]
        .as_array()
        .map(|models| {
            models
                .iter()
                .map(|m| json!({"id":m["modelId"],"name":m["name"],"efforts":[]}))
                .collect()
        })
        .unwrap_or_default();
    Catalog {
        models,
        selected_model: config_options["currentModelId"].clone(),
        model_config: None,
        effort_config: None,
        selected_effort: None,
    }
}

fn catalog(vendor: &Vendor, setup: &Value, modes: &ThinkingModes) -> Catalog {
    if setup["configOptions"].is_array() {
        return catalog_from_config_options(vendor, &setup["configOptions"], modes);
    }
    catalog_from_config_options(vendor, &setup["models"], modes)
}

/// ACP modes share the panel's mode selector, but are agent operating modes
/// (build / plan / custom agents), not a replacement for its permission rules.
#[derive(Default)]
struct ModeCatalog {
    modes: Vec<Value>,
    selected: Option<String>,
    config_id: Option<String>,
}

impl ModeCatalog {
    fn from_cache(cache: &StartupCache) -> Self {
        Self {
            modes: cache.modes.clone(),
            selected: cache.selected_mode.clone(),
            config_id: cache.mode_config_id.clone(),
        }
    }
    fn from_config_options(options: &Value) -> Option<Self> {
        let config = options.as_array()?.iter().find(|c| {
            (c["category"] == "mode" || c["id"] == "mode") && c["type"] == "select"
        })?;
        fn flatten(options: &Value, modes: &mut Vec<Value>) {
            if let Some(options) = options.as_array() {
                for option in options {
                    if option["options"].is_array() {
                        flatten(&option["options"], modes);
                    } else if let Some(id) = str_of(option, "value").filter(|id| !id.is_empty()) {
                        modes.push(json!({"id":id,"name":option["name"].as_str().unwrap_or(&id),
                            "description":option["description"].as_str().unwrap_or("")}));
                    }
                }
            }
        }
        let mut modes = Vec::new();
        flatten(&config["options"], &mut modes);
        Some(Self {
            modes,
            selected: str_of(config, "currentValue"),
            config_id: str_of(config, "id"),
        })
    }

    fn from_setup(setup: &Value) -> Self {
        if let Some(modes) = Self::from_config_options(&setup["configOptions"]) {
            return modes;
        }
        Self {
            modes: setup["modes"]["availableModes"].as_array().map(|modes| {
                modes.iter().filter_map(|mode| {
                    let id = str_of(mode, "id").filter(|id| !id.is_empty())?;
                    Some(json!({"id":id,"name":mode["name"].as_str().unwrap_or(&id),
                        "description":mode["description"].as_str().unwrap_or("")}))
                }).collect()
            }).unwrap_or_default(),
            selected: str_of(&setup["modes"], "currentModeId"),
            config_id: None,
        }
    }

    fn contains(&self, id: &str) -> bool {
        self.modes.iter().any(|mode| mode["id"] == id)
    }

    async fn emit(&self, log: &EventLog, pending: Option<&str>) -> Result<()> {
        log.emit(ev("permission_modes", json!({"modes":self.modes}))).await?;
        self.emit_selected(log, pending).await
    }

    async fn emit_selected(&self, log: &EventLog, pending: Option<&str>) -> Result<()> {
        log.emit(ev("permission_mode_selected", json!({
            "mode":pending.or(self.selected.as_deref()), "pending":pending.is_some()
        }))).await?;
        Ok(())
    }
}

/// Context's allow_session must not become ACP's potentially persistent allow_always.
/// Use allow_once for either affirmative button; OpenCode's own configured rules still apply.
fn permission_outcome(options: &Value, decision: &str) -> Option<Value> {
    let kind = match decision {
        "allow_once" | "allow_session" => "allow_once",
        "deny" => "reject_once",
        _ => return None,
    };
    Some(
        options
            .as_array()?
            .iter()
            .find(|o| o["kind"] == kind)
            .and_then(|o| str_of(o, "optionId"))
            .map(|id| json!({"outcome":"selected","optionId":id}))
            .unwrap_or_else(|| json!({"outcome":"cancelled"})),
    )
}

fn configuration_error_fields(label: &str, error: &anyhow::Error) -> Value {
    let rendered = format!("{error:#}");
    let message = if rendered.starts_with(label) {
        rendered
    } else {
        format!("{label}：{rendered}")
    };
    let mut fields = json!({"message": message});
    if error.downcast_ref::<AuthRequired>().is_some() {
        fields["reason"] = json!("auth_required");
    }
    fields
}

const FULL_ACCESS_ID: &str = "full-access";

fn antigravity_launch_argv(vendor: &Vendor, base: &[String], full_access: bool) -> Vec<String> {
    let mut argv = base.to_vec();
    if vendor.agent == "antigravity"
        && full_access
        && !argv.iter().any(|arg| arg == "--dangerously-skip-permissions")
    {
        argv.push("--dangerously-skip-permissions".into());
    }
    argv
}

fn preferred_writable_mode(modes: &ModeCatalog) -> Option<String> {
    for candidate in ["bypassPermissions", "auto", "default", "build"] {
        if modes.contains(candidate) {
            return Some(candidate.to_string());
        }
    }
    modes.modes.iter().find_map(|m| {
        let id = m["id"].as_str()?;
        (id != "plan" && id != FULL_ACCESS_ID).then(|| id.to_string())
    })
}

fn apply_full_access_mode(
    vendor: &Vendor,
    grok_modes: bool,
    modes: &mut ModeCatalog,
    synthesize_empty: bool,
    active_full_access: bool,
) {
    if grok_modes {
        return;
    }
    if modes.modes.is_empty() {
        if !synthesize_empty {
            return;
        }
        modes.modes.push(json!({
            "id": "default",
            "name": "Default",
            "description": "Ask before actions that require permission"
        }));
        if modes.selected.is_none() {
            modes.selected = Some("default".to_string());
        }
    }
    if !modes.contains(FULL_ACCESS_ID) {
        let description = if vendor.agent == "antigravity" {
            "Auto-approve all tool permission requests without prompting (--dangerously-skip-permissions). Use only in a disposable sandbox"
        } else {
            "Auto-approve tool permission requests for this session only (allow_once; vendor sandbox rules still apply). Use only in a disposable sandbox"
        };
        modes.modes.push(json!({
            "id": FULL_ACCESS_ID,
            "name": "Full access",
            "description": description
        }));
    }
    if active_full_access {
        modes.selected = Some(FULL_ACCESS_ID.to_string());
    }
}

fn sanitize_modes_for_cache(
    grok_modes: bool,
    modes: &ModeCatalog,
    vendor_modes_empty: bool,
    fallback_selected: Option<&str>,
) -> ModeCatalog {
    if grok_modes {
        return ModeCatalog {
            modes: modes.modes.clone(),
            selected: modes.selected.clone(),
            config_id: modes.config_id.clone(),
        };
    }
    if vendor_modes_empty {
        return ModeCatalog {
            modes: Vec::new(),
            selected: None,
            config_id: modes.config_id.clone(),
        };
    }
    let filtered = modes
        .modes
        .iter()
        .filter(|m| m["id"] != FULL_ACCESS_ID)
        .cloned()
        .collect();
    let selected = if modes.selected.as_deref() == Some(FULL_ACCESS_ID) {
        fallback_selected
            .filter(|s| *s != FULL_ACCESS_ID)
            .map(str::to_string)
    } else {
        modes.selected.clone()
    };
    ModeCatalog {
        modes: filtered,
        selected,
        config_id: modes.config_id.clone(),
    }
}

async fn write_session_record(
    record_path: &Path,
    id: &str,
    grok_mode: Option<&str>,
    session_full_access: bool,
) -> Result<()> {
    let mut value = json!({"session_id": id});
    if let Some(mode) = grok_mode {
        value["permission_mode"] = json!(mode);
    }
    if session_full_access {
        value["full_access"] = json!(true);
    }
    let tmp = record_path.with_extension("json.tmp");
    tokio::fs::write(&tmp, serde_json::to_vec(&value)?).await?;
    tokio::fs::rename(tmp, record_path).await?;
    Ok(())
}

async fn initial_session_full_access(vendor: &Vendor, dir: &Path, agents: &Path) -> bool {
    let record_path = dir.join(vendor.record);
    if let Ok(raw) = tokio::fs::read(&record_path).await
        && let Ok(record) = serde_json::from_slice::<Value>(&raw)
    {
        return record["full_access"] == true
            || (vendor.agent == "grok" && record["permission_mode"] == FULL_ACCESS_ID);
    }
    if Fork::load(dir).await.is_some() {
        return false;
    }
    crate::mode_memory::recalled(agents, vendor.agent)
        .await
        .as_deref()
        == Some(FULL_ACCESS_ID)
}

struct RelaunchCarry {
    full_access: bool,
    follow_up_mode: Option<String>,
    pending_model: Option<String>,
    pending_effort: Option<String>,
    user_picked_model: bool,
    user_picked_effort: bool,
    exact_request: Option<(String, String, String)>,
    deferred_exact: Option<(String, Option<String>, Option<String>)>,
    queued: VecDeque<(String, Vec<AttachmentInput>)>,
    turns_completed: u64,
    named: bool,
    has_user_goal: bool,
    emitted_catalog: Option<Vec<Value>>,
    emitted_model_selection: Option<(Value, Option<String>, bool)>,
    emitted_modes: Option<Vec<Value>>,
    emitted_mode_selection: Option<(Option<String>, bool)>,
    known_ladders: HashMap<String, Vec<String>>,
}

enum RunOutcome {
    Finished,
    Relaunch(Box<RelaunchCarry>),
}

pub async fn run(
    vendor: &Vendor,
    launch: Result<Launch, String>,
    initial: Option<String>,
    fork_from: Option<String>,
    io: crate::panel_host::Io,
) -> Result<()> {
    let label = vendor.label;
    let session = std::env::var("TEXO_SESSION").with_context(|| {
        format!("ctx {}-app must be launched by a Context session (TEXO_SESSION is missing)", vendor.agent)
    })?;
    let cwd = std::env::current_dir()?.canonicalize()?;
    let dir = texo_proto::paths::root().join("agents").join(&session);
    let agents = dir.parent().unwrap_or(&dir).to_path_buf();
    if let Some(source) = fork_from.as_deref() {
        adopt_fork_or_report(&dir, source, vendor.record, "session_id", io.sink.clone()).await?;
    }
    let log = EventLog::open(&dir, io.sink.clone()).await?.with_journal_generation(io.journal_generation.clone());
    log.replay().await?;
    let launch = match launch {
        Ok(launch) => launch,
        Err(message) => {
            log.emit(ev("configuration_error", json!({"message":message}))).await?;
            bail!(message);
        }
    };
    let usage_bin = (vendor.agent == "antigravity")
        .then(|| launch.argv.first().cloned())
        .flatten();
    let mut panel_input = BufReader::new(io.input).lines();
    let skill = crate::skill_runtime::AcpSkill::prepare(vendor.agent, &launch.argv[0], &cwd)
        .await.unwrap_or(crate::skill_runtime::AcpSkill::Guide);
    let mut guide_pending = matches!(skill, crate::skill_runtime::AcpSkill::Guide);
    let mut initial_prompt = initial;
    let mut full_access = initial_session_full_access(vendor, &dir, &agents).await;
    let mut carry: Option<Box<RelaunchCarry>> = None;

    loop {
        let argv = antigravity_launch_argv(vendor, &launch.argv, full_access);
        let shown = argv.join(" ");
        let mut command = crate::panel_host::command(&argv[0]);
        command.args(&argv[1..]);
        for (key, value) in &launch.env {
            command.env(key, value);
        }
        skill.configure(&mut command);
        let mut child = match crate::panel_host::spawn(command
            .current_dir(&cwd)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::inherit())
            .kill_on_drop(true))
        {
            Ok(child) => child,
            Err(error) => {
                log.emit(ev("configuration_error",json!({"message":format!("Cannot start `{shown}`: {error}. Install {label} on the execution machine.")}))).await?;
                return Err(error.into());
            }
        };
        let output = BufReader::new(child.stdout.take().with_context(|| format!("{label} stdout is missing"))?);
        let mut input = child.stdin.take().with_context(|| format!("{label} stdin is missing"))?;
        if guide_pending {
            crate::skill_runtime::record(vendor.agent, "guide_pending");
        } else if !matches!(skill, crate::skill_runtime::AcpSkill::Guide) {
            crate::skill_runtime::record(vendor.agent, "configured");
        }
        let outcome = run_with_state(
            &mut guide_pending,
            vendor,
            &session,
            &cwd,
            &dir,
            &agents,
            &log,
            output,
            &mut input,
            &mut panel_input,
            initial_prompt.take(),
            None,
            usage_bin.clone(),
            full_access,
            carry.take(),
        )
        .await;
        let _ = child.start_kill();
        let _ = child.wait().await;
        match outcome {
            Ok(RunOutcome::Finished) => return Ok(()),
            Ok(RunOutcome::Relaunch(next)) => {
                full_access = next.full_access;
                carry = Some(next);
            }
            Err(error) => {
                log.emit(ev("configuration_error", configuration_error_fields(label, &error)))
                    .await?;
                return Err(error);
            }
        }
    }
}

#[cfg(test)]
#[allow(clippy::too_many_arguments)]
async fn run_with<R: AsyncBufRead + Unpin, W: AsyncWrite + Unpin, I: AsyncBufRead + Unpin>(
    vendor: &Vendor,
    session: &str,
    cwd: &Path,
    dir: &Path,
    agents: &Path,
    log: &EventLog,
    reader: R,
    out: &mut W,
    input: I,
    initial: Option<String>,
) -> Result<()> {
    run_with_brain(vendor, session, cwd, dir, agents, log, reader, out, input, initial, None).await
}

#[cfg(test)]
#[allow(clippy::too_many_arguments)]
async fn run_with_brain<R: AsyncBufRead + Unpin, W: AsyncWrite + Unpin, I: AsyncBufRead + Unpin>(
    vendor: &Vendor,
    session: &str,
    cwd: &Path,
    dir: &Path,
    agents: &Path,
    log: &EventLog,
    reader: R,
    out: &mut W,
    input: I,
    initial: Option<String>,
    brain_root: Option<PathBuf>,
) -> Result<()> {
    let mut panel_input = input.lines();
    let full_access = initial_session_full_access(vendor, dir, agents).await;
    let _ = run_with_state(
        &mut false,
        vendor,
        session,
        cwd,
        dir,
        agents,
        log,
        reader,
        out,
        &mut panel_input,
        initial,
        brain_root,
        None,
        full_access,
        None,
    )
    .await?;
    Ok(())
}

#[allow(clippy::too_many_arguments)]
async fn run_with_state<R: AsyncBufRead + Unpin, W: AsyncWrite + Unpin, I: AsyncBufRead + Unpin>(
    guide_pending: &mut bool,
    vendor: &Vendor,
    session: &str,
    cwd: &Path,
    dir: &Path,
    agents: &Path,
    log: &EventLog,
    reader: R,
    out: &mut W,
    input: &mut tokio::io::Lines<I>,
    initial: Option<String>,
    brain_root: Option<PathBuf>,
    usage_bin: Option<String>,
    initial_full_access: bool,
    mut carry: Option<Box<RelaunchCarry>>,
) -> Result<RunOutcome> {
    let mut session_full_access = initial_full_access;
    let label = vendor.label;
    let mut tasks = crate::agent_tasks::Tasks::restore(dir, vendor.agent).await;
    let mut lines = reader.lines();
    let record_path = dir.join(vendor.record);
    let record: Option<Value> = match tokio::fs::read(&record_path).await {
        Ok(raw) => {
            Some(serde_json::from_slice(&raw).with_context(|| format!("{label} session record is corrupt; refusing to start another conversation"))?)
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => None,
        Err(e) => return Err(e.into()),
    };
    let record_session_id = record
        .as_ref()
        .map(|record| {
            str_of(record, "session_id")
                .filter(|s| texo_proto::model::valid_agent_id(s))
                .with_context(|| format!("Invalid {label} session_id"))
        })
        .transpose()?;
    let fork = Fork::load(dir).await;
    let is_new_session = record.is_none() && fork.is_none();
    let recalled_grok_mode = if vendor.agent == "grok" && is_new_session {
        crate::mode_memory::recalled(agents, vendor.agent)
            .await
            .filter(|m| matches!(m.as_str(), "ask" | "auto" | FULL_ACCESS_ID))
    } else {
        None
    };
    let grok_mode = record.as_ref().and_then(|v| v["permission_mode"].as_str())
        .filter(|m| matches!(*m, "ask" | "auto" | FULL_ACCESS_ID))
        .map(str::to_string)
        .or(recalled_grok_mode)
        .unwrap_or_else(|| "ask".to_string());
    let with_mode = |mut params: Value, enabled: bool| {
        if enabled { params["_meta"] = grok_permission_meta(&grok_mode); }
        params
    };
    enum SetupPhase {
        Initialize,
        New,
        MinimaxMaterialize(String),
        Load(String),
        Fork,
    }
    struct PendingSetup {
        rpc_id: u64,
        method: &'static str,
        phase: SetupPhase,
        deadline: tokio::time::Instant,
    }
    let plan_session_setup = |init: &Value, grok_modes: bool| -> Result<(&'static str, Value, SetupPhase)> {
        if let Some(id) = &record_session_id {
            let method = if init["agentCapabilities"]["loadSession"] == true {
                "session/load"
            } else if !init["agentCapabilities"]["sessionCapabilities"]["resume"].is_null() {
                "session/resume"
            } else {
                bail!("This {label} version does not support resuming conversations");
            };
            Ok((
                method,
                with_mode(json!({"sessionId":id,"cwd":cwd,"mcpServers":[]}), grok_modes),
                SetupPhase::Load(id.clone()),
            ))
        } else if let Some(source) = fork.as_ref().and_then(|f| f.agent_session.clone()) {
            if init["agentCapabilities"]["sessionCapabilities"]["fork"].is_null() {
                bail!("This {label} version does not support forking conversations");
            }
            Ok((
                "session/fork",
                json!({"sessionId":source,"cwd":cwd,"mcpServers":[]}),
                SetupPhase::Fork,
            ))
        } else {
            Ok((
                "session/new",
                with_mode(json!({"cwd":cwd,"mcpServers":[]}), grok_modes),
                SetupPhase::New,
            ))
        }
    };

    let is_relaunch = carry.is_some();
    let await_setup_before_announce = is_relaunch || log.has_unresolved_configuration_error().await;
    let cached_startup = StartupCache::load(agents, vendor.agent).await;
    let init_params = json!({"protocolVersion":1,
        "clientInfo":{"name":"texo","version":texo_proto::version::BUILD_SHA},
        "clientCapabilities":client_capabilities(vendor)});
    let mut session_id = record_session_id.clone();
    let (
        mut supports_close,
        mut grok_modes,
        mut images_supported,
        mut setup_pending,
        mut serial,
        sync_setup,
    ) = if !await_setup_before_announce
        && let Some(cache) = cached_startup.as_ref().filter(|c| c.can_defer_initialize(vendor.agent))
    {
        send(out, request(1, "initialize", init_params)).await?;
        (
            false,
            vendor.agent == "grok" && cache.grok_modes.unwrap_or(false),
            cache.images_supported.unwrap_or(false),
            Some(PendingSetup {
                rpc_id: 1,
                method: "initialize",
                phase: SetupPhase::Initialize,
                deadline: tokio::time::Instant::now() + vendor.timeout,
            }),
            1_u64,
            None,
        )
    } else {
        let init = exchange(
            vendor,
            &mut lines,
            out,
            1,
            "initialize",
            init_params,
            &mut tasks,
        )
        .await?;
        if init["protocolVersion"] != 1 {
            bail!("{label} does not support ACP v1");
        }
        let supports_close = supports_session_close(&init);
        let grok_modes = vendor.agent == "grok" && grok_auto_supported(&init);
        let images_supported = init["agentCapabilities"]["promptCapabilities"]["image"] == true;
        let (initial_method, initial_params, initial_phase) = plan_session_setup(&init, grok_modes)?;
        if await_setup_before_announce {
            let allow_fresh_fallback = is_relaunch
                && matches!(initial_phase, SetupPhase::Load(_))
                && carry.as_ref().is_some_and(|c| c.turns_completed == 0);
            let (result, effective_phase, next_serial) = match exchange(
                vendor,
                &mut lines,
                out,
                2,
                initial_method,
                initial_params,
                &mut tasks,
            )
            .await
            {
                Ok(result) => (result, initial_phase, 2_u64),
                Err(_) if allow_fresh_fallback => {
                    let fresh = exchange(
                        vendor,
                        &mut lines,
                        out,
                        3,
                        "session/new",
                        with_mode(json!({"cwd":cwd,"mcpServers":[]}), grok_modes),
                        &mut tasks,
                    )
                    .await?;
                    (fresh, SetupPhase::New, 3_u64)
                }
                Err(error) => return Err(error),
            };
            let (id, setup, next_serial) = match effective_phase {
                SetupPhase::New => {
                    let id = str_of(&result, "sessionId")
                        .filter(|s| texo_proto::model::valid_agent_id(s))
                        .with_context(|| format!("{label} did not return a valid sessionId"))?;
                    if vendor.agent == "minimax" {
                        let materialized = exchange(
                            vendor,
                            &mut lines,
                            out,
                            next_serial + 1,
                            "session/load",
                            json!({"sessionId":id,"cwd":cwd,"mcpServers":[]}),
                            &mut tasks,
                        )
                        .await?;
                        write_session_record(&record_path, &id, None, session_full_access).await?;
                        (id, materialized, next_serial + 1)
                    } else {
                        write_session_record(
                            &record_path,
                            &id,
                            grok_modes.then_some(grok_mode.as_str()),
                            !grok_modes && session_full_access,
                        )
                        .await?;
                        (id, result, next_serial)
                    }
                }
                SetupPhase::Fork => {
                    let id = str_of(&result, "sessionId")
                        .filter(|s| texo_proto::model::valid_agent_id(s))
                        .with_context(|| {
                            format!("{label} did not return a valid sessionId after forking")
                        })?;
                    write_session_record(&record_path, &id, None, !grok_modes && session_full_access).await?;
                    (id, result, next_serial)
                }
                SetupPhase::Load(id) => (id, result, next_serial),
                SetupPhase::Initialize | SetupPhase::MinimaxMaterialize(_) => {
                    unreachable!("plan_session_setup only returns New, Fork, or Load")
                }
            };
            (
                supports_close,
                grok_modes,
                images_supported,
                None,
                next_serial,
                Some((id, setup)),
            )
        } else {
            send(out, request(2, initial_method, initial_params)).await?;
            (
                supports_close,
                grok_modes,
                images_supported,
                Some(PendingSetup {
                    rpc_id: 2,
                    method: initial_method,
                    phase: initial_phase,
                    deadline: tokio::time::Instant::now() + vendor.timeout,
                }),
                2_u64,
                None,
            )
        }
    };

    let mut profile = if let Some((id, _)) = &sync_setup {
        if vendor.agent == "minimax" {
            Profile::for_session(id)
        } else {
            Profile::default()
        }
    } else {
        Profile::default()
    };
    let use_model_memory = vendor.agent != "minimax";
    let raw_recalled_pick = if use_model_memory && is_new_session {
        crate::model_memory::recalled(agents, vendor.agent)
            .await
            .map(|entry| (entry.model, entry.reasoning_effort))
    } else {
        None
    };
    let (mut catalog, mut modes, mut vendor_modes_empty, mut vendor_selected_mode) = if let Some((id, setup)) = &sync_setup {
        session_id = Some(id.clone());
        let catalog = crate::acp_app::catalog(vendor, setup, profile.modes());
        let mut modes = if grok_modes {
            grok_permission_modes(&grok_mode)
        } else {
            ModeCatalog::from_setup(setup)
        };
        let empty = !grok_modes && modes.modes.is_empty();
        let vendor_selected = modes.selected.clone();
        let cache_modes = sanitize_modes_for_cache(
            grok_modes,
            &modes,
            empty,
            vendor_selected.as_deref().or_else(|| cached_startup.as_ref().and_then(|c| c.selected_mode.as_deref())),
        );
        StartupCache::save(agents, vendor.agent, &catalog, &cache_modes, images_supported, grok_modes)
            .await;
        apply_full_access_mode(vendor, grok_modes, &mut modes, true, session_full_access);
        (catalog, modes, empty, vendor_selected)
    } else {
        let mut modes = if grok_modes {
            grok_permission_modes(&grok_mode)
        } else {
            cached_startup
                .as_ref()
                .map(ModeCatalog::from_cache)
                .unwrap_or_default()
        };
        let empty = !grok_modes && modes.modes.is_empty();
        let vendor_selected = modes.selected.clone();
        apply_full_access_mode(vendor, grok_modes, &mut modes, false, session_full_access);
        (
            cached_startup
                .as_ref()
                .map(Catalog::from_cache)
                .unwrap_or_default(),
            modes,
            empty,
            vendor_selected,
        )
    };
    let raw_recalled_mode = if !grok_modes && is_new_session {
        crate::mode_memory::recalled(agents, vendor.agent).await
    } else {
        None
    };
    let mut pending_question = if vendor.agent == "antigravity" {
        crate::antigravity_turn::restore_question(dir).await
    } else {
        None
    };
    let mut pending_elicitation: Option<(Value, Value)> = None;
    let mut capabilities = vec![
        "session_control_v1",
        "prompt_receipts_v1",
        "session_wake_v1",
        "team_message_v1",
        "team_exit_v1",
        "prompt",
        "cancel",
        "approval",
        "approval_once_only",
        "persistent_transcript",
        "remote",
        "streaming",
        "reasoning",
        "replay",
        "replay_after",
        "files",
        "steer",
    ];
    if matches!(vendor.agent, "opencode" | "antigravity" | "kimi") {
        capabilities.push("background_tasks");
    }
    capabilities.push("user_input");
    if vendor.agent == "minimax" {
        capabilities.push("minimax_thinking_options");
    }
    if matches!(vendor.agent, "grok" | "antigravity") {
        capabilities.extend(["usage", "refresh_usage"]);
    }
    if images_supported {
        capabilities.push("images");
    }
    if (catalog.model_config.is_some() && catalog.effort_config.is_some())
        || matches!(vendor.agent, "antigravity" | "opencode" | "kimi" | "grok")
    {
        capabilities.push(texo_proto::agent_session::MODEL_CONTROL_FEATURE);
    }
    capabilities.extend([
        "model_select",
        "model_select_next_turn",
        "effort_select_next_turn",
        "permission_mode",
        "permission_mode_next_turn",
        "team_policy_cas_v1",
    ]);
    if vendor.agent != "grok" {
        capabilities.push("session_mode");
    }
    if !is_relaunch {
        log.emit(ev(
            "session_started",
            json!({"session_id":session,"agent":vendor.agent,"cwd":cwd,
            "capabilities":capabilities}),
        ))
        .await?;
        if is_new_session {
            log.emit(ev("title", json!({"text":label}))).await?;
        }
    }
    let carried = carry.take();
    let mut emitted_catalog: Option<Vec<Value>> = carried.as_ref().and_then(|c| c.emitted_catalog.clone());
    let mut emitted_model_selection: Option<(Value, Option<String>, bool)> =
        carried.as_ref().and_then(|c| c.emitted_model_selection.clone());
    let mut emitted_modes: Option<Vec<Value>> = carried.as_ref().and_then(|c| c.emitted_modes.clone());
    let mut emitted_mode_selection: Option<(Option<String>, bool)> =
        carried.as_ref().and_then(|c| c.emitted_mode_selection.clone());
    let mut pending_mode: Option<String> = None;
    let mut pending_model: Option<String> = carried.as_ref().and_then(|c| c.pending_model.clone());
    let mut pending_effort: Option<String> = carried.as_ref().and_then(|c| c.pending_effort.clone());
    let mut recalled_pick: Option<(String, Option<String>)> = None;
    let mut known_ladders: HashMap<String, Vec<String>> = carried
        .as_ref()
        .map(|c| c.known_ladders.clone())
        .unwrap_or_default();
    if let Some(cache) = &cached_startup {
        Catalog::from_cache(cache).seed_ladders(vendor.agent, &mut known_ladders);
    }
    catalog.adopt_ladders(vendor.agent, &mut known_ladders);

    if let Some(mut carried) = carried {
        if !catalog.models.is_empty() && emitted_catalog.as_ref() != Some(&catalog.models) {
            log.emit(ev("model_catalog", json!({"models":catalog.models.clone()})))
                .await?;
            emitted_catalog = Some(catalog.models.clone());
        }
        if !modes.modes.is_empty() && emitted_modes.as_ref() != Some(&modes.modes) {
            log.emit(ev("permission_modes", json!({"modes":modes.modes.clone()})))
                .await?;
            emitted_modes = Some(modes.modes.clone());
        }
        if session_full_access {
            pending_mode = None;
            modes.emit_selected(log, None).await?;
            emitted_mode_selection = Some((modes.selected.clone(), false));
        } else if let Some(target) = carried.follow_up_mode.take() {
            if modes.selected.as_deref() == Some(target.as_str()) {
                pending_mode = None;
                modes.emit_selected(log, None).await?;
                emitted_mode_selection = Some((modes.selected.clone(), false));
            } else if modes.contains(&target) {
                pending_mode = Some(target.clone());
                let pair = (Some(target), true);
                if emitted_mode_selection.as_ref() != Some(&pair) {
                    modes.emit_selected(log, pending_mode.as_deref()).await?;
                    emitted_mode_selection = Some(pair);
                }
            } else {
                pending_mode = None;
                modes.emit_selected(log, None).await?;
                emitted_mode_selection = Some((modes.selected.clone(), false));
                log.emit(ev("permission_mode_error", json!({"message":format!("{label} no longer offers this mode")}))).await?;
            }
        } else {
            modes.emit_selected(log, None).await?;
            emitted_mode_selection = Some((modes.selected.clone(), false));
        }
        carry = Some(carried);
    } else {
        if !catalog.models.is_empty() {
            log.emit(ev("model_catalog", json!({"models":catalog.models.clone()})))
                .await?;
            emitted_catalog = Some(catalog.models.clone());
            if is_new_session {
                let cached_pick = raw_recalled_pick
                    .clone()
                    .filter(|(model, _)| catalog.models.iter().any(|m| m["id"] == model.as_str()));
                let (shown_model, shown_effort, is_pending) = match &cached_pick {
                    Some((model, _)) if catalog.selected_model.as_str() != Some(model.as_str()) => {
                        pending_model = Some(model.clone());
                        recalled_pick = cached_pick.clone();
                        (json!(model), catalog.selected_effort.clone(), true)
                    }
                    Some((_, Some(effort)))
                        if catalog.efforts_for_selected().iter().any(|e| e == effort)
                            && catalog.selected_effort.as_deref() != Some(effort.as_str()) =>
                    {
                        pending_effort = Some(effort.clone());
                        (catalog.selected_model.clone(), catalog.selected_effort.clone(), true)
                    }
                    _ => (catalog.selected_model.clone(), catalog.selected_effort.clone(), false),
                };
                let selected = if is_pending {
                    json!({"model":shown_model, "effort":shown_effort, "pending":true})
                } else {
                    json!({"model":shown_model, "effort":shown_effort})
                };
                log.emit(ev("model_selected", selected)).await?;
                emitted_model_selection = Some((shown_model, shown_effort, is_pending));
            } else if sync_setup.is_some() {
                let target = (catalog.selected_model.clone(), catalog.selected_effort.clone(), false);
                log.emit(ev("model_selected", json!({"model": catalog.selected_model, "effort": catalog.selected_effort}))).await?;
                emitted_model_selection = Some(target);
            }
        }
        if !modes.modes.is_empty() {
            log.emit(ev("permission_modes", json!({"modes":modes.modes.clone()})))
                .await?;
            emitted_modes = Some(modes.modes.clone());
            if is_new_session || grok_modes {
                let initial_mode = raw_recalled_mode
                    .as_deref()
                    .filter(|m| !grok_modes && !session_full_access && modes.contains(m) && modes.selected.as_deref() != Some(*m))
                    .map(str::to_string);
                pending_mode = initial_mode.clone();
                modes.emit_selected(log, pending_mode.as_deref()).await?;
                emitted_mode_selection = Some((
                    pending_mode.clone().or_else(|| modes.selected.clone()),
                    pending_mode.is_some(),
                ));
            } else if sync_setup.is_some() || session_full_access {
                modes.emit_selected(log, None).await?;
                emitted_mode_selection = Some((modes.selected.clone(), false));
            }
        }
    }
    if sync_setup.is_some() && vendor.agent == "opencode" {
        tasks.unconfirmed();
        log.emit_all(tasks.snapshot("opencode").into_iter().collect()).await?;
    }
    if setup_pending.is_some() {
        log.emit(ev(
            "configuration_applied",
            json!({"source":vendor.agent,"thread_id":session_id,"provisional":true}),
        ))
        .await?;
    } else {
        log.emit(ev(
            "configuration_applied",
            json!({"source":vendor.agent,"model":catalog.selected_model,"thread_id":session_id}),
        ))
        .await?;
    }
    // Match the other runtimes: startup argv is only a first-ever prompt, never resend on restart.
    if !is_relaunch && let Some(question) = &pending_question {
        log.emit(ev("user_input_required", question.clone())).await?;
    }
    let mut initial = if !is_relaunch && record.is_none() { log.initial_prompt(initial) } else { None };
    // ACP replies are handled in the normal event loop, so quota cannot stall chat.
    let (agy_usage_tx, mut agy_usage_rx) = mpsc::channel::<Value>(4);
    let (agy_models_tx, mut agy_models_rx) = mpsc::channel::<HashMap<String, Vec<String>>>(1);
    let mut agy_models_pending = !is_relaunch && vendor.agent == "antigravity" && usage_bin.is_some();
    let mut usage_pending = vendor.agent == "grok";
    let mut agy_usage_pending = !is_relaunch && vendor.agent == "antigravity" && usage_bin.is_some();
    let mut usage_request: Option<(u64, tokio::time::Instant)> = None;
    let mut usage_snapshot = json!({"replace":true,"supported":true,"windows":[]});
    let carried = carry.take();
    let mut named = carried.as_ref().map(|c| c.named).unwrap_or(!is_new_session);
    let mut has_user_goal = carried.as_ref().map(|c| c.has_user_goal).unwrap_or(!is_new_session);
    let mut turns_completed = carried.as_ref().map(|c| c.turns_completed).unwrap_or(0);
    let mut turn = Turn {
        antigravity: vendor.agent == "antigravity",
        serial: rand::random::<u64>(),
        cwd: cwd.to_path_buf(),
        ..Turn::default()
    };
    let mut kimi_journal: Option<crate::kimi_turn::Journal> =
        if setup_pending.is_none() && vendor.agent == "kimi" {
            session_id.as_deref().and_then(crate::kimi_turn::Journal::from_env)
        } else {
            None
        };
    let mut kimi = KimiBackground::default();
    let mut antigravity: Option<crate::antigravity_turn::AntigravityBackground> =
        if setup_pending.is_none() && vendor.agent == "antigravity" {
            let id = session_id.as_deref().expect("setup completed");
            let mut ag = match brain_root.clone() {
                Some(root) => crate::antigravity_turn::AntigravityBackground::with_root_opt(Some(root), id),
                None => crate::antigravity_turn::AntigravityBackground::from_env(id),
            };
            ag.replay_subagent_history(&mut tasks).await;
            tasks.unconfirmed();
            log.emit_all(tasks.snapshot("antigravity").into_iter().collect()).await?;
            ag.baseline().await;
            Some(ag)
        } else {
            None
        };
    // Keep the polling deadline across unrelated ACP notifications; recreating
    // sleep in select! can starve transcript observation indefinitely.
    let mut antigravity_poll = tokio::time::interval(Duration::from_secs(1));
    antigravity_poll.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    // Value is the requested config value; the bool is true for a reasoning
    // effort change, false for a model change.
    let mut model_requests: HashMap<u64, (String, bool)> = HashMap::new();
    let mut mode_requests: HashMap<u64, String> = HashMap::new();
    let mut exact_request: Option<(String, String, String)> =
        carried.as_ref().and_then(|c| c.exact_request.clone());
    let mut deferred_exact: Option<(String, Option<String>, Option<String>)> =
        carried.as_ref().and_then(|c| c.deferred_exact.clone());
    let mut user_picked_model = carried.as_ref().is_some_and(|c| c.user_picked_model);
    let mut user_picked_effort = carried.as_ref().is_some_and(|c| c.user_picked_effort);
    let mut user_picked_mode = false;
    let mut remember_pending_model = false;
    let mut remember_pending_effort = false;
    let mut remember_pending_mode = false;
    let mut applied_model = catalog.selected_model.clone();
    let mut applied_effort = catalog.selected_effort.clone();
    let mut queued: VecDeque<(String, Vec<AttachmentInput>)> = carried
        .map(|c| c.queued)
        .unwrap_or_default();
    let mut out_of_turn_active = false;
    let mut out_of_turn_last_event: Option<tokio::time::Instant> = None;
    loop {
        if setup_pending.is_none() && agy_usage_pending {
            agy_usage_pending = false;
            spawn_antigravity_usage(usage_bin.as_deref(), &agy_usage_tx);
        }
        if setup_pending.is_none() && agy_models_pending {
            agy_models_pending = false;
            spawn_antigravity_models(usage_bin.as_deref(), &agy_models_tx);
        }
        if setup_pending.is_none() && usage_pending && usage_request.is_none() {
            usage_pending = false;
            serial += 1;
            usage_request = Some((serial, tokio::time::Instant::now() + Duration::from_secs(20)));
            usage_snapshot["loading"] = json!(true);
            usage_snapshot["message"] = Value::Null;
            log.emit(ev("rate_limit", usage_snapshot.clone())).await?;
            send(out, request(serial, "_x.ai/billing", json!({}))).await?;
        }
        if setup_pending.is_none()
            && turn.active.is_none()
            && !out_of_turn_active
            && model_requests.is_empty()
            && mode_requests.is_empty()
        {
            let id = session_id.as_deref().expect("setup completed");
            if let Some(mode) = pending_mode.take() {
                if vendor.agent == "antigravity"
                    && (mode == FULL_ACCESS_ID || session_full_access)
                {
                    if mode == FULL_ACCESS_ID && session_full_access {
                        modes.selected = Some(FULL_ACCESS_ID.to_string());
                        modes.emit_selected(log, None).await?;
                        emitted_mode_selection = Some((modes.selected.clone(), false));
                    } else if mode != FULL_ACCESS_ID && !modes.contains(&mode) {
                        modes.emit_selected(log, None).await?;
                        log.emit(ev("permission_mode_error",json!({"message":format!("{label} no longer offers this mode")}))).await?;
                    } else {
                        let target_full_access = mode == FULL_ACCESS_ID;
                        let follow_up_mode = (!target_full_access).then_some(mode);
                        write_session_record(&record_path, id, None, target_full_access).await?;
                        if supports_close {
                            serial += 1;
                            let close_id = serial;
                            send(out, request(close_id, "session/close", json!({"sessionId": id}))).await?;
                            let _ = tokio::time::timeout(Duration::from_millis(500), async {
                                while let Ok(Some(raw)) = lines.next_line().await {
                                    if serde_json::from_str::<Value>(&raw)
                                        .is_ok_and(|msg| msg["id"].as_u64() == Some(close_id))
                                    {
                                        break;
                                    }
                                }
                            })
                            .await;
                        }
                        return Ok(RunOutcome::Relaunch(Box::new(RelaunchCarry {
                            full_access: target_full_access,
                            follow_up_mode,
                            pending_model,
                            pending_effort,
                            user_picked_model,
                            user_picked_effort,
                            exact_request,
                            deferred_exact,
                            queued,
                            turns_completed,
                            named,
                            has_user_goal,
                            emitted_catalog,
                            emitted_model_selection,
                            emitted_modes,
                            emitted_mode_selection,
                            known_ladders,
                        })));
                    }
                } else if !grok_modes
                    && vendor.agent != "antigravity"
                    && (mode == FULL_ACCESS_ID || session_full_access || vendor_modes_empty)
                {
                    if mode == FULL_ACCESS_ID {
                        session_full_access = true;
                        write_session_record(&record_path, id, None, true).await?;
                        if !vendor_modes_empty
                            && vendor_selected_mode.as_deref() == Some("plan")
                            && let Some(writable) = preferred_writable_mode(&modes)
                        {
                            serial += 1;
                            mode_requests.insert(serial, writable.clone());
                            if let Some(config_id) = &modes.config_id {
                                send(out, request(serial, "session/set_config_option", json!({"sessionId":id,"configId":config_id,"value":writable}))).await?;
                            } else {
                                send(out, request(serial, "session/set_mode", json!({"sessionId":id,"modeId":writable}))).await?;
                            }
                        } else {
                            modes.selected = Some(FULL_ACCESS_ID.to_string());
                            modes.emit_selected(log, None).await?;
                            emitted_mode_selection = Some((modes.selected.clone(), false));
                        }
                    } else if !modes.contains(&mode) {
                        modes.emit_selected(log, None).await?;
                        log.emit(ev("permission_mode_error",json!({"message":format!("{label} no longer offers this mode")}))).await?;
                    } else {
                        session_full_access = false;
                        write_session_record(&record_path, id, None, false).await?;
                        if vendor_modes_empty || vendor_selected_mode.as_deref() == Some(mode.as_str()) {
                            modes.selected = Some(mode);
                            modes.emit_selected(log, None).await?;
                            emitted_mode_selection = Some((modes.selected.clone(), false));
                        } else {
                            serial += 1;
                            mode_requests.insert(serial, mode.clone());
                            if let Some(config_id) = &modes.config_id {
                                send(out, request(serial, "session/set_config_option", json!({"sessionId":id,"configId":config_id,"value":mode}))).await?;
                            } else {
                                send(out, request(serial, "session/set_mode", json!({"sessionId":id,"modeId":mode}))).await?;
                            }
                        }
                    }
                } else if modes.contains(&mode) {
                    serial += 1;
                    mode_requests.insert(serial, mode.clone());
                    if grok_modes {
                        // An isolated --no-leader process contains only this panel's session.
                        send(out, json!({"jsonrpc":"2.0","method":"_x.ai/yolo_mode_changed",
                            "params":{"yolo_mode":mode == FULL_ACCESS_ID,"auto_mode":mode == "auto","permission_mode":mode}})).await?;
                        // Acknowledged reload reapplies the same session preference. Replay
                        // chunks are ignored while idle; quota replies still use the loop.
                        send(out, request(serial, "session/load", json!({"sessionId":id,"cwd":cwd,"mcpServers":[],
                            "_meta":grok_permission_meta(&mode)}))).await?;
                    } else if let Some(config_id) = &modes.config_id {
                        send(out, request(serial, "session/set_config_option", json!({"sessionId":id,"configId":config_id,"value":mode}))).await?;
                    } else {
                        send(out, request(serial, "session/set_mode", json!({"sessionId":id,"modeId":mode}))).await?;
                    }
                } else {
                    modes.emit_selected(log, None).await?;
                    log.emit(ev("permission_mode_error",json!({"message":format!("{label} no longer offers this mode")}))).await?;
                }
            } else if let Some(model) = pending_model.take() {
                serial += 1;
                model_requests.insert(serial, (model.clone(), false));
                if let Some(config_id) = &catalog.model_config {
                    send(out, request(serial, "session/set_config_option", json!({"sessionId":id,"configId":config_id,"value":model}))).await?;
                } else {
                    send(out, request(serial, "session/set_model", json!({"sessionId":id,"modelId":model}))).await?;
                }
            } else if let Some(effort) = pending_effort.take() {
                if let Some(config_id) = &catalog.effort_config {
                    serial += 1;
                    model_requests.insert(serial, (effort.clone(), true));
                    send(out, request(serial, "session/set_config_option", json!({"sessionId":id,"configId":config_id,"value":effort}))).await?;
                } else {
                    if let Some((op, _, _)) = exact_request.take() {
                        log.emit(ev("model_selection_receipt", json!({"operation_id":op,"status":"unconfirmed","selection":{"model":applied_model,"effort":applied_effort}}))).await?;
                    }
                    log.emit(ev("model_selection_error",json!({"message":format!("This {label} model does not support reasoning effort changes")}))).await?;
                }
            } else if let Some((text, images)) = queued.pop_front() {
                // Input queued before the question appeared is still the next
                // provider prompt, so it answers/supersedes that question too.
                if let Some(question) = pending_question.take() {
                    resolve_antigravity_question(log, &question, false).await?;
                }
                cancel_pending_elicitation(out, log, &mut pending_elicitation).await?;
                serial += 1;
                turn.serial = turn.serial.wrapping_add(1);
                turn.part = 0;
                turn.tools.clear();
                turn.active = Some(serial);
                if let Some(ag) = &mut antigravity {
                    ag.on_turn_started();
                }
                log.emit(ev("turn_started",json!({}))).await?;
                let mut parts = Vec::new();
                if !text.is_empty() {
                    parts.push(json!({"type":"text","text":text}));
                }
                // Keep the original user message, attachments and replay log intact.
                // Send host guidance as a separate part once, never on a slash command.
                let sent_guide = crate::skill_runtime::add_guide(guide_pending, &text, &mut parts);
                for image in &images {
                    let mime = image.mime.trim();
                    parts.push(json!({"type":"image",
                        "mimeType": if mime.is_empty() { "image/png" } else { mime },
                        "data": image.base64.trim()}));
                }
                if let Some(journal) = &mut kimi_journal { journal.checkpoint().await; }
                send(out, request(serial, "session/prompt", json!({"sessionId":id,"prompt":parts}))).await?;
                if sent_guide { crate::skill_runtime::record(vendor.agent, "guide_sent"); }
            }
        }
        tokio::select! {
            _ = async {
                match &setup_pending {
                    Some(pending) => tokio::time::sleep_until(pending.deadline).await,
                    None => std::future::pending::<()>().await,
                }
            } => {
                if let Some(pending) = setup_pending.take() {
                    if !queued.is_empty() {
                        log.emit(ev("turn_failed", json!({"message": format!("{label} ACP initialization timed out"), "reason": "setup_timeout"}))).await?;
                    }
                    bail!("{label} ACP initialization timed out during {}", pending.method);
                }
            }
            line = lines.next_line() => {
                let Some(line) = line? else {
                    if let Some(pending) = setup_pending.take() {
                        if !queued.is_empty() {
                            log.emit(ev("turn_failed", json!({"message": format!("{label} exited during {}", pending.method), "reason": "runtime_exited"}))).await?;
                        }
                        bail!("{label} exited during {}", pending.method);
                    }
                    log.emit_all(turn.flush()).await?;
                    if vendor.agent == "opencode" {
                        tasks.finish_opencode(true);
                        log.emit_all(tasks.updates("opencode").into_iter().collect()).await?;
                    } else if vendor.agent == "antigravity" {
                        tasks.unconfirmed();
                        log.emit_all(tasks.updates("antigravity").into_iter().collect()).await?;
                    }
                    log.emit(ev("turn_failed", json!({"message": format!("{label} ACP exited"), "reason": "runtime_exited"}))).await?;
                    bail!("{label} ACP exited");
                };
                let value: Value = serde_json::from_str(&line).with_context(|| format!("{label} ACP output is not JSON"))?;
                if let Some(pending) = &setup_pending {
                    if value.get("method").is_some() {
                        if vendor.agent == "opencode"
                            && value["method"] == "session/update"
                            && let SetupPhase::Load(loading_id) = &pending.phase
                            && value["params"]["sessionId"] == loading_id.as_str()
                        {
                            tasks.opencode(&value["params"]["update"]);
                        }
                        if let Some(req_id) = value.get("id") {
                            if value["method"] == "session/request_permission" {
                                send(out, cancelled(req_id.clone())).await?;
                            } else {
                                send(out, json!({"jsonrpc":"2.0","id":req_id,"error":{"code":-32601,"message":"Unsupported client method"}})).await?;
                            }
                        }
                        continue;
                    }
                    if value["id"].as_u64() != Some(pending.rpc_id) {
                        continue;
                    }
                    let pending = setup_pending.take().unwrap();
                    if let Some(error) = value.get("error") {
                        if !queued.is_empty() {
                            log.emit(ev("turn_failed", json!({"message": format!("{label} ACP setup failed"), "reason": "setup_failed"}))).await?;
                        }
                        return Err(format_rpc_error(vendor, pending.method, error));
                    }
                    let result = value["result"].clone();
                    let (id, setup) = match pending.phase {
                        SetupPhase::Initialize => {
                            if result["protocolVersion"] != 1 {
                                if !queued.is_empty() {
                                    log.emit(ev("turn_failed", json!({"message": format!("{label} does not support ACP v1"), "reason": "setup_failed"}))).await?;
                                }
                                bail!("{label} does not support ACP v1");
                            }
                            supports_close = supports_session_close(&result);
                            grok_modes = vendor.agent == "grok" && grok_auto_supported(&result);
                            images_supported = result["agentCapabilities"]["promptCapabilities"]["image"] == true;
                            let (next_method, next_params, next_phase) = match plan_session_setup(&result, grok_modes) {
                                Ok(planned) => planned,
                                Err(err) => {
                                    if !queued.is_empty() {
                                        log.emit(ev("turn_failed", json!({"message": format!("{err:#}"), "reason": "setup_failed"}))).await?;
                                    }
                                    return Err(err);
                                }
                            };
                            serial += 1;
                            send(out, request(serial, next_method, next_params)).await?;
                            setup_pending = Some(PendingSetup {
                                rpc_id: serial,
                                method: next_method,
                                phase: next_phase,
                                deadline: tokio::time::Instant::now() + vendor.timeout,
                            });
                            continue;
                        }
                        SetupPhase::New => {
                            let id = str_of(&result, "sessionId")
                                .filter(|s| texo_proto::model::valid_agent_id(s))
                                .with_context(|| format!("{label} did not return a valid sessionId"))?;
                            if vendor.agent == "minimax" {
                                // MCode reserves the ID in memory on session/new. Loading that same
                                // reservation persists it even if the panel closes before its first turn.
                                serial += 1;
                                send(out, request(serial, "session/load", json!({"sessionId":id,"cwd":cwd,"mcpServers":[]}))).await?;
                                setup_pending = Some(PendingSetup {
                                    rpc_id: serial,
                                    method: "session/load",
                                    phase: SetupPhase::MinimaxMaterialize(id),
                                    deadline: tokio::time::Instant::now() + vendor.timeout,
                                });
                                continue;
                            }
                            write_session_record(
                                &record_path,
                                &id,
                                grok_modes.then_some(grok_mode.as_str()),
                                !grok_modes && session_full_access,
                            )
                            .await?;
                            (id, result)
                        }
                        SetupPhase::MinimaxMaterialize(id) => {
                            write_session_record(&record_path, &id, None, session_full_access).await?;
                            (id, result)
                        }
                        SetupPhase::Fork => {
                            let id = str_of(&result, "sessionId")
                                .filter(|s| texo_proto::model::valid_agent_id(s))
                                .with_context(|| format!("{label} did not return a valid sessionId after forking"))?;
                            write_session_record(&record_path, &id, None, !grok_modes && session_full_access).await?;
                            (id, result)
                        }
                        SetupPhase::Load(id) => (id, result),
                    };
                    session_id = Some(id.clone());
                    profile = if vendor.agent == "minimax" {
                        Profile::for_session(&id)
                    } else {
                        Profile::default()
                    };
                    catalog = crate::acp_app::catalog(vendor, &setup, profile.modes());
                    catalog.adopt_ladders(vendor.agent, &mut known_ladders);
                    let standard_modes = ModeCatalog::from_setup(&setup);
                    if vendor.agent == "grok" && !standard_modes.modes.is_empty() {
                        grok_modes = false;
                        modes = standard_modes;
                    } else if grok_modes {
                        modes = grok_permission_modes(&grok_mode);
                    } else {
                        modes = standard_modes;
                    }
                    vendor_modes_empty = !grok_modes && modes.modes.is_empty();
                    vendor_selected_mode = modes.selected.clone();
                    let cache_modes = sanitize_modes_for_cache(
                        grok_modes,
                        &modes,
                        vendor_modes_empty,
                        vendor_selected_mode.as_deref().or_else(|| cached_startup.as_ref().and_then(|c| c.selected_mode.as_deref())),
                    );
                    StartupCache::save(agents, vendor.agent, &catalog, &cache_modes, images_supported, grok_modes).await;
                    apply_full_access_mode(vendor, grok_modes, &mut modes, true, session_full_access);
                    applied_model = catalog.selected_model.clone();
                    applied_effort = catalog.selected_effort.clone();

                    // Reconcile model & effort selections against the live session.
                    if user_picked_model {
                        if let Some(picked) = pending_model.clone() {
                            let known = catalog.models.iter().any(|m| {
                                m["id"] == picked
                                    || m["thinking_options"]["on"] == picked
                                    || m["thinking_options"]["off"] == picked
                            });
                            if !known {
                                remember_pending_model = false;
                                pending_model = None;
                                log.emit(ev("model_selection_error", json!({"message":format!("{label} does not offer this model")}))).await?;
                                if !user_picked_effort {
                                    pending_effort = None;
                                    let target = (applied_model.clone(), applied_effort.clone(), false);
                                    log.emit(ev("model_selected", json!({"model":applied_model, "effort":applied_effort}))).await?;
                                    emitted_model_selection = Some(target);
                                }
                            } else {
                                if std::mem::take(&mut remember_pending_model) {
                                    crate::model_memory::remember(agents, vendor.agent, &picked, pending_effort.as_deref()).await;
                                }
                                if applied_model.as_str() == Some(picked.as_str()) {
                                    pending_model = None;
                                    if !user_picked_effort && pending_effort.is_none() {
                                        let target = (applied_model.clone(), applied_effort.clone(), false);
                                        if emitted_model_selection.as_ref() != Some(&target) {
                                            log.emit(ev("model_selected", json!({"model":applied_model, "effort":applied_effort}))).await?;
                                            emitted_model_selection = Some(target);
                                        }
                                    }
                                }
                            }
                        }
                    } else if user_picked_effort {
                        if let Some(picked) = pending_effort.clone() {
                            if !catalog.efforts_for_selected().iter().any(|e| e == &picked) {
                                remember_pending_effort = false;
                                pending_effort = None;
                                log.emit(ev("model_selection_error", json!({"message":format!("{label} does not offer this reasoning effort")}))).await?;
                                let target = (applied_model.clone(), applied_effort.clone(), false);
                                log.emit(ev("model_selected", json!({"model":applied_model, "effort":applied_effort}))).await?;
                                emitted_model_selection = Some(target);
                            } else {
                                if std::mem::take(&mut remember_pending_effort)
                                    && let Some(applied) = applied_model.as_str().filter(|m| !m.is_empty())
                                {
                                    crate::model_memory::remember(agents, vendor.agent, applied, Some(&picked)).await;
                                }
                                if applied_effort.as_deref() == Some(picked.as_str()) {
                                    pending_effort = None;
                                    let target = (applied_model.clone(), applied_effort.clone(), false);
                                    if emitted_model_selection.as_ref() != Some(&target) {
                                        log.emit(ev("model_selected", json!({"model":applied_model, "effort":applied_effort}))).await?;
                                        emitted_model_selection = Some(target);
                                    }
                                }
                            }
                        }
                    } else if use_model_memory && is_new_session {
                        recalled_pick = raw_recalled_pick
                            .clone()
                            .filter(|(model, _)| catalog.models.iter().any(|m| m["id"] == model.as_str()));
                        pending_model = None;
                        pending_effort = None;
                        if let Some((model, _)) = &recalled_pick {
                            if applied_model.as_str() == Some(model.as_str()) {
                                if let Some(effort) = recalled_effort_now(&catalog, &mut recalled_pick)
                                    && applied_effort.as_deref() != Some(effort.as_str())
                                {
                                    pending_effort = Some(effort);
                                }
                            } else {
                                pending_model = Some(model.clone());
                            }
                        }
                    } else {
                        recalled_pick = None;
                        pending_model = None;
                        pending_effort = None;
                    }
                    if user_picked_model && user_picked_effort && pending_model.is_none() && let Some(picked) = pending_effort.clone() {
                        if !catalog.efforts_for_selected().iter().any(|e| e == &picked) {
                            pending_effort = None;
                            log.emit(ev("model_selection_error", json!({"message":format!("{label} does not offer this reasoning effort")}))).await?;
                        } else if applied_effort.as_deref() == Some(picked.as_str()) {
                            pending_effort = None;
                        }
                    }

                    // Reconcile permission mode selection against the live session.
                    if user_picked_mode {
                        if let Some(picked) = pending_mode.clone() {
                            if !modes.contains(&picked) {
                                remember_pending_mode = false;
                                pending_mode = None;
                                log.emit(ev("permission_mode_error", json!({"message":format!("{label} does not offer this mode")}))).await?;
                            } else {
                                if std::mem::take(&mut remember_pending_mode) {
                                    crate::mode_memory::remember(agents, vendor.agent, &picked).await;
                                }
                                if modes.selected.as_deref() == Some(picked.as_str()) {
                                    pending_mode = None;
                                }
                            }
                        }
                    } else if !grok_modes && is_new_session {
                        pending_mode = raw_recalled_mode
                            .as_deref()
                            .filter(|m| modes.contains(m) && modes.selected.as_deref() != Some(*m))
                            .map(str::to_string);
                    } else {
                        pending_mode = None;
                    }

                    if vendor.agent == "opencode" {
                        tasks.unconfirmed();
                        log.emit_all(tasks.snapshot("opencode").into_iter().collect()).await?;
                    }
                    if !catalog.models.is_empty() && emitted_catalog.as_ref() != Some(&catalog.models) {
                        log.emit(ev("model_catalog", json!({"models":catalog.models.clone()}))).await?;
                        emitted_catalog = Some(catalog.models.clone());
                    }
                    if !user_picked_model && !user_picked_effort {
                        let (shown_model, shown_effort, is_pending) = if let Some(model) = &pending_model {
                            (json!(model), applied_effort.clone(), true)
                        } else if pending_effort.is_some() {
                            (applied_model.clone(), applied_effort.clone(), true)
                        } else {
                            (applied_model.clone(), applied_effort.clone(), false)
                        };
                        let target = (shown_model.clone(), shown_effort.clone(), is_pending);
                        if emitted_model_selection.as_ref() != Some(&target) {
                            let selected = if is_pending {
                                json!({"model":shown_model, "effort":shown_effort, "pending":true})
                            } else {
                                json!({"model":shown_model, "effort":shown_effort})
                            };
                            log.emit(ev("model_selected", selected)).await?;
                            emitted_model_selection = Some(target);
                        }
                    }
                    if !modes.modes.is_empty() && emitted_modes.as_ref() != Some(&modes.modes) {
                        log.emit(ev("permission_modes", json!({"modes":modes.modes.clone()}))).await?;
                        emitted_modes = Some(modes.modes.clone());
                    }
                    if !modes.modes.is_empty() {
                        let target = (
                            pending_mode.clone().or_else(|| modes.selected.clone()),
                            pending_mode.is_some(),
                        );
                        if emitted_mode_selection.as_ref() != Some(&target) {
                            modes.emit_selected(log, pending_mode.as_deref()).await?;
                            emitted_mode_selection = Some(target);
                        }
                    }
                    log.emit(ev(
                        "configuration_applied",
                        json!({"source":vendor.agent,"model":applied_model,"thread_id":id}),
                    )).await?;

                    kimi_journal = (vendor.agent == "kimi")
                        .then(|| crate::kimi_turn::Journal::from_env(&id))
                        .flatten();
                    antigravity = (vendor.agent == "antigravity").then(|| match brain_root.clone() {
                        Some(root) => crate::antigravity_turn::AntigravityBackground::with_root_opt(Some(root), &id),
                        None => crate::antigravity_turn::AntigravityBackground::from_env(&id),
                    });
                    if let Some(ag) = &mut antigravity {
                        ag.replay_subagent_history(&mut tasks).await;
                        tasks.unconfirmed();
                        log.emit_all(tasks.snapshot("antigravity").into_iter().collect()).await?;
                        ag.baseline().await;
                    }
                    if let Some((op, req_model, req_effort)) = deferred_exact.take() {
                        let model = req_model.as_deref().or(applied_model.as_str()).unwrap_or("");
                        let effort = req_effort.as_deref().or(applied_effort.as_deref()).unwrap_or("");
                        let supported = exact_request_supported(&catalog, &applied_model, model, effort);
                        if !supported {
                            log.emit(ev("model_selection_receipt", json!({"operation_id":op,"status":"unsupported","reason":"busy_or_unavailable"}))).await?;
                        } else if applied_model.as_str() == Some(model)
                            && (effort.is_empty() || applied_effort.as_deref() == Some(effort))
                        {
                            log.emit(ev("model_selection_receipt", json!({"operation_id":op,"status":"applied","selection":{"model":applied_model,"effort":applied_effort}}))).await?;
                        } else {
                            recalled_pick = None;
                            exact_request = Some((op, model.to_string(), effort.to_string()));
                            if applied_model.as_str() != Some(model) {
                                pending_model = Some(model.to_string());
                            }
                            if !effort.is_empty() {
                                pending_effort = Some(effort.to_string());
                            }
                        }
                    }
                    continue;
                }
                let id = session_id.as_deref().expect("setup completed");
                let params = &value["params"];
                if let Some(method) = value["method"].as_str() {
                    let same_session = params["sessionId"] == id;
                    match method {
                        "session/update" if same_session => {
                            let update = &params["update"];
                            if vendor.agent == "opencode" {
                                tasks.opencode(update);
                                log.emit_all(tasks.updates("opencode").into_iter().collect()).await?;
                            } else if vendor.agent == "antigravity" {
                                tasks.antigravity_acp(update);
                                log.emit_all(tasks.updates("antigravity").into_iter().collect()).await?;
                            } else if vendor.agent == "kimi" {
                                kimi.observe(update);
                                if let Some(ev) = kimi.tasks_event() {
                                    log.emit(ev).await?;
                                }
                            }
                            match update["sessionUpdate"].as_str().unwrap_or("") {
                                // A model change makes the agent push the new model's
                                // reasoning levels here. Rebuild the catalog so the
                                // effort menu follows the selected model.
                                "config_option_update" if update["configOptions"].is_array() => {
                                    catalog = catalog_from_config_options(vendor, &update["configOptions"], profile.modes());
                                    catalog.adopt_ladders(vendor.agent, &mut known_ladders);
                                    applied_model = catalog.selected_model.clone();
                                    applied_effort = catalog.selected_effort.clone();
                                    if let Some(effort) = recalled_effort_now(&catalog, &mut recalled_pick) {
                                        pending_effort = Some(effort);
                                    }
                                    if user_picked_effort && pending_model.is_none()
                                        && let Some(picked) = pending_effort.clone()
                                        && !catalog.efforts_for_selected().iter().any(|e| e == &picked)
                                    {
                                        pending_effort = None;
                                        log.emit(ev("model_selection_error", json!({"message":format!("{label} does not offer this reasoning effort")}))).await?;
                                    }
                                    if !catalog.models.is_empty() {
                                        log.emit(ev("model_catalog", json!({"models":catalog.models.clone()}))).await?;
                                    }
                                    log.emit(ev("model_selected", json!({"model":applied_model, "effort":applied_effort}))).await?;
                                    if let Some(updated) = ModeCatalog::from_config_options(&update["configOptions"]) {
                                        vendor_modes_empty = !grok_modes && updated.modes.is_empty();
                                        vendor_selected_mode = updated.selected.clone();
                                        modes = updated;
                                        apply_full_access_mode(vendor, grok_modes, &mut modes, true, session_full_access);
                                        modes.emit(log, pending_mode.as_deref()).await?;
                                    }
                                }
                                "current_mode_update" if !grok_modes => {
                                    if let Some(mode) = str_of(update, "currentModeId") {
                                        vendor_selected_mode = Some(mode.clone());
                                        if !session_full_access {
                                            modes.selected = Some(mode);
                                            modes.emit_selected(log, pending_mode.as_deref()).await?;
                                        }
                                    }
                                }
                                "available_commands_update" => {
                                    let commands = parse_acp_commands(&update["availableCommands"]);
                                    crate::skill_runtime::observe_commands(vendor.agent, &commands);
                                    if !commands.is_empty() {
                                        log.emit(ev("available_commands", json!({ "commands": commands }))).await?;
                                    }
                                }
                                // Context window usage for the latest request. ACP has
                                // report (used / limit, plus its own USD session cost).
                                "usage_update" => {
                                    let used = update["used"].clone();
                                    if !used.is_null() {
                                        let mut fields = json!({
                                            "used_tokens": used,
                                            "context_window": update["size"],
                                        });
                                        if update.get("cost").is_some_and(|c| c.is_object()) {
                                            fields["cost"] = update["cost"].clone();
                                        }
                                        log.emit(ev("context_usage", fields)).await?;
                                    }
                                }
                                _ if turn.active.is_some()
                                    || update["sessionUpdate"] == "session_info_update"
                                    || (vendor.agent == "antigravity"
                                        && mode_requests.is_empty()
                                        && matches!(
                                            update["sessionUpdate"].as_str(),
                                            Some(
                                                "agent_message_chunk"
                                                    | "agent_thought_chunk"
                                                    | "tool_call"
                                                    | "tool_call_update"
                                                    | "plan"
                                            )
                                        )) =>
                                {
                                    if turn.active.is_none()
                                        && vendor.agent == "antigravity"
                                        && update["sessionUpdate"] != "session_info_update"
                                    {
                                        let starts_autonomous_turn = match update["sessionUpdate"].as_str() {
                                            Some("agent_message_chunk" | "agent_thought_chunk" | "plan") => true,
                                            Some("tool_call" | "tool_call_update") => !matches!(
                                                update["status"].as_str(),
                                                Some("completed" | "failed" | "cancelled")
                                            ),
                                            _ => false,
                                        };
                                        if starts_autonomous_turn && !out_of_turn_active {
                                            turn.tools.retain(|_, t| {
                                                !matches!(
                                                    t["status"].as_str(),
                                                    Some("completed" | "failed" | "cancelled")
                                                )
                                            });
                                            turn.serial = turn.serial.wrapping_add(1);
                                            turn.part = 0;
                                            turn.cancel = false;
                                            out_of_turn_active = true;
                                            if let Some(ag) = &mut antigravity {
                                                ag.on_turn_started();
                                            }
                                            log.emit(ev("turn_started", json!({}))).await?;
                                        }
                                        if out_of_turn_active {
                                            out_of_turn_last_event = Some(tokio::time::Instant::now());
                                        }
                                    }
                                    let emitted = turn.update(update);
                                    let touched: Vec<String> = emitted
                                        .iter()
                                        .filter(|e| {
                                            e.kind == "tool_completed"
                                                && e.fields["success"] == true
                                        })
                                        .filter_map(|e| {
                                            e.fields.get("changed_files").and_then(Value::as_array)
                                        })
                                        .flatten()
                                        .filter_map(Value::as_str)
                                        .map(str::to_string)
                                        .collect();
                                    log.emit_all(emitted).await?;
                                    if !touched.is_empty() {
                                        crate::signal::deliver(&[
                                            texo_proto::broker::Request::TouchedFiles {
                                                session: texo_proto::SessionId::from_raw(session),
                                                paths: touched,
                                            },
                                        ])
                                        .await;
                                    }
                                }
                                _ => {}
                            }
                        }
                        "session/request_permission" => {
                            let Some(rpc_id) = value.get("id") else { continue };
                            let allow_out_of_turn = vendor.agent == "antigravity" && mode_requests.is_empty();
                            if !same_session || (turn.active.is_none() && !allow_out_of_turn) || turn.cancel {
                                send(out,cancelled(rpc_id.clone())).await?;
                                continue;
                            }
                            if turn.active.is_none() && !out_of_turn_active {
                                turn.tools.retain(|_, t| {
                                    !matches!(
                                        t["status"].as_str(),
                                        Some("completed" | "failed" | "cancelled")
                                    )
                                });
                                turn.serial = turn.serial.wrapping_add(1);
                                turn.part = 0;
                                out_of_turn_active = true;
                                if let Some(ag) = &mut antigravity {
                                    ag.on_turn_started();
                                }
                                log.emit(ev("turn_started", json!({}))).await?;
                            }
                            if out_of_turn_active {
                                out_of_turn_last_event = Some(tokio::time::Instant::now());
                            }
                            if !grok_modes
                                && vendor.agent != "antigravity"
                                && session_full_access
                                && let Some(outcome) = permission_outcome(&params["options"], "allow_once")
                                    .filter(|o| o["outcome"] == "selected")
                            {
                                send(out, json!({"jsonrpc":"2.0","id":rpc_id,"result":{"outcome":outcome}})).await?;
                                continue;
                            }
                            let key = format!("{}-{rpc_id}", vendor.agent);
                            let tool_call = &params["toolCall"];
                            let name = tool_call["name"].as_str().filter(|n| !n.is_empty())
                                .or_else(|| tool_call["kind"].as_str().filter(|k| !k.is_empty() && *k != "other"))
                                .or_else(|| tool_call["title"].as_str().filter(|t| !t.is_empty()))
                                .unwrap_or("tool").to_string();
                            let call_id = permission_call_id(vendor, &turn, tool_call);
                            turn.permissions.insert(key.clone(), PendingPermission {
                                rpc_id: rpc_id.clone(), options: params["options"].clone(),
                                call_id: call_id.clone(), name: name.clone() });
                            let mut fields = json!({
                                "approval_id": key,
                                "call_id": call_id,
                                "name": name,
                                "summary": tool_call["title"].as_str().map(str::to_string).unwrap_or_else(|| format!("{label} requests tool permission")),
                            });
                            if let Some(input) = permission_input(&params["toolCall"]) {
                                fields["input"] = input;
                            }
                            log.emit(ev("approval_required", fields)).await?;
                        }
                        "elicitation/create" => {
                            let Some(rpc_id) = value.get("id") else { continue };
                            let question = if same_session && !turn.cancel {
                                elicitation_question(vendor.agent, rpc_id, params)
                            } else { None };
                            let Some(question) = question else {
                                send(out, json!({"jsonrpc":"2.0","id":rpc_id,"result":{"action":"cancel"}})).await?;
                                continue;
                            };
                            cancel_pending_elicitation(out, log, &mut pending_elicitation).await?;
                            log.emit(ev("user_input_required", question.clone())).await?;
                            pending_elicitation = Some((rpc_id.clone(), question));
                        }
                        _ => {
                            if let Some(rpc_id) = value.get("id") {
                                send(out,json!({"jsonrpc":"2.0","id":rpc_id,"error":{"code":-32601,"message":"Unsupported client method"}})).await?;
                            }
                        }
                    }
                } else if value["id"].as_u64() == turn.active && turn.active.is_some() {
                    let ag_saw_error = if let Some(ag) = &mut antigravity {
                        ag.refresh().await;
                        ag.saw_error_message()
                    } else {
                        false
                    };
                    let stop_reason = value["result"]["stopReason"].as_str();
                    let provider_failure = if vendor.agent == "antigravity"
                        && value.get("error").is_none()
                        && !turn.cancel
                        && stop_reason != Some("cancelled")
                    {
                        turn.take_antigravity_failure(ag_saw_error)
                    } else {
                        None
                    };
                    log.emit_all(turn.flush()).await?;
                    for (key,permission) in turn.permissions.drain() {
                        send(out,cancelled(permission.rpc_id.clone())).await?;
                        log.emit(permission.resolved(&key,"deny")).await?;
                    }
                    let kimi_failure = if let Some(journal) = &mut kimi_journal { journal.failure().await } else { None };
                    if value.get("error").is_none() && !turn.cancel {
                        match stop_reason {
                            Some("max_tokens") => {
                                log.emit(ev("notice", json!({"message": format!("{label} stopped because max_tokens was reached.")}))).await?;
                            }
                            Some("max_turn_requests") => {
                                log.emit(ev("notice", json!({"message": format!("{label} stopped because the maximum turn requests limit was reached.")}))).await?;
                            }
                            Some("refusal") => {
                                log.emit(ev("notice", json!({"message": format!("{label} declined to continue this request.")}))).await?;
                            }
                            _ => {}
                        }
                    }
                    let mut event = if value.get("error").is_some() { ev("turn_failed",json!({"message":value["error"].to_string()})) }
                        else if turn.cancel || stop_reason == Some("cancelled") { ev("turn_cancelled",json!({})) }
                        else if let Some(failure) = provider_failure { failure }
                        else if let Some(failure) = kimi_failure { ev("turn_failed",json!({"message":failure.message,
                            "code":failure.code,"source":"kimi_journal","upstream_turn_id":failure.turn_id})) }
                        else { ev("turn_completed",json!({})) };
                    let mut question = None;
                    if vendor.agent == "opencode" {
                        tasks.finish_opencode(event.kind != "turn_completed");
                        log.emit_all(tasks.updates("opencode").into_iter().collect()).await?;
                    } else if vendor.agent == "kimi" && kimi.finish_turn(&event.kind) {
                        event.fields["background"] = json!(true);
                    } else if let Some(ag) = &mut antigravity {
                        ag.refresh().await;
                        for step in ag.drain_steps() {
                            tasks.antigravity_transcript_step(&step);
                        }
                        if let Some(root) = ag.brain_root() {
                            tasks.poll_antigravity_subagents(root).await;
                        }
                        ag.drop_finished_subagents(&tasks.terminal_ids());
                        let open_tools: Vec<String> = turn
                            .tools
                            .values()
                            .filter(|t| {
                                !matches!(
                                    t["status"].as_str(),
                                    Some("completed" | "failed" | "cancelled")
                                )
                            })
                            .map(tool_name)
                            .collect();
                        if ag.finish_turn(&event.kind, &open_tools).await {
                            event.fields["background"] = json!(true);
                        }
                        for step in ag.drain_steps() {
                            tasks.antigravity_transcript_step(&step);
                        }
                        if let Some(root) = ag.brain_root() {
                            tasks.poll_antigravity_subagents(root).await;
                        }
                        ag.drop_finished_subagents(&tasks.terminal_ids());
                        log.emit_all(tasks.updates("antigravity").into_iter().collect()).await?;
                        if event.kind == "turn_completed" && event.fields.get("background") != Some(&json!(true)) {
                            if (!ag.transcript_seen() || ag.is_waiting_for_user())
                                && let Some((call, tool)) = turn.tools.iter().find(|(_, tool)| {
                                    !matches!(tool["status"].as_str(), Some("completed" | "failed" | "cancelled"))
                                        && crate::antigravity_turn::is_user_input_tool(&tool_name(tool))
                                })
                            {
                                let mut questions = crate::antigravity_turn::normalize_questions(&tool["rawInput"]);
                                if questions.is_empty() { questions = ag.questions().to_vec(); }
                                if questions.is_empty() {
                                    questions.push(json!({"id":"q0","question":"Answer the question from Antigravity above.","options":[],"multi_select":false}));
                                }
                                question = Some(json!({"source":"antigravity","request_id":format!("antigravity-{call}"),
                                    "call_id":call,"name":tool_name(tool),"questions":questions}));
                            } else {
                                question = ag.question_request();
                            }
                            log.emit_all(turn.settle_background_tools()).await?;
                        }
                    }
                    log.emit(event).await?;
                    cancel_pending_elicitation(out, log, &mut pending_elicitation).await?;
                    // end_turn clears old synchronous requests; the outstanding
                    // question follows it and owns the waiting state.
                    if let Some(question) = question {
                        log.emit(ev("user_input_required", question.clone())).await?;
                        pending_question = Some(question);
                    }
                    turn.active = None;
                    turn.cancel = false;
                    turns_completed = turns_completed.saturating_add(1);
                    if vendor.agent == "grok" { usage_pending = true; }
                    if vendor.agent == "antigravity" && usage_bin.is_some() { agy_usage_pending = true; }
                } else if usage_request.as_ref().is_some_and(|(rpc_id, _)| value["id"].as_u64() == Some(*rpc_id)) {
                    usage_request = None;
                    if let Some(snapshot) = grok_usage(&value["result"]) {
                        usage_snapshot = snapshot;
                    } else {
                        usage_snapshot["loading"] = json!(false);
                        usage_snapshot["message"] = json!("Grok plan quota is temporarily unavailable; check /usage in Grok.");
                    }
                    log.emit(ev("rate_limit", usage_snapshot.clone())).await?;
                } else if let Some(rpc_id) = value["id"].as_u64().filter(|n| mode_requests.contains_key(n) || model_requests.contains_key(n)) {
                    let requested_mode = mode_requests.remove(&rpc_id);
                    let mode_change = requested_mode.is_some();
                    let requested_model = model_requests.remove(&rpc_id);
                    let failed = value.get("error").is_some();
                    if grok_modes && !failed && let Some(mode) = requested_mode.as_ref() {
                        let tmp = record_path.with_extension("json.tmp");
                        tokio::fs::write(&tmp, serde_json::to_vec(&json!({"session_id":id,"permission_mode":mode}))?).await?;
                        tokio::fs::rename(tmp, &record_path).await?;
                    }
                    let options = &value["result"]["configOptions"];
                    let updated_modes = (!failed).then(|| ModeCatalog::from_config_options(options)).flatten();
                    let has_mode_state = updated_modes.is_some();
                    if let Some(updated) = updated_modes {
                        vendor_modes_empty = !grok_modes && updated.modes.is_empty();
                        vendor_selected_mode = updated.selected.clone();
                        modes = updated;
                        apply_full_access_mode(vendor, grok_modes, &mut modes, true, session_full_access);
                        log.emit(ev("permission_modes",json!({"modes":modes.modes}))).await?;
                    }
                    if !failed && options.is_array() {
                        catalog = catalog_from_config_options(vendor, options, profile.modes());
                        catalog.adopt_ladders(vendor.agent, &mut known_ladders);
                        applied_model = catalog.selected_model.clone();
                        applied_effort = catalog.selected_effort.clone();
                        if let Some(effort) = recalled_effort_now(&catalog, &mut recalled_pick) {
                            pending_effort = Some(effort);
                        }
                        if user_picked_effort && pending_model.is_none()
                            && let Some(picked) = pending_effort.clone()
                            && !catalog.efforts_for_selected().iter().any(|e| e == &picked)
                        {
                            pending_effort = None;
                            log.emit(ev("model_selection_error", json!({"message":format!("{label} does not offer this reasoning effort")}))).await?;
                        }
                        if !catalog.models.is_empty() {
                            log.emit(ev("model_catalog",json!({"models":catalog.models}))).await?;
                        }
                    }
                    let model_change = requested_model.is_some();
                    if let Some((value_text, is_effort)) = requested_model
                        && !failed && !options.is_array() {
                        if is_effort { applied_effort = effort_value(&Value::String(value_text)); }
                        else { applied_model = Value::String(value_text); }
                    }
                    if exact_request.is_some() && model_change && (failed || pending_effort.is_none()) {
                        let (op, model, effort) = exact_request.take().unwrap();
                        let ok = !failed
                            && (options.is_array() || !model.is_empty())
                            && applied_model == model
                            && (effort.is_empty() || applied_effort.as_deref() == Some(&effort));
                        if !ok { pending_effort = None; }
                        log.emit(ev("model_selection_receipt", json!({"operation_id":op,"status":if ok{"applied"}else{"unconfirmed"},"selection":{"model":applied_model,"effort":applied_effort}}))).await?;
                    }
                    if (model_change || (!failed && options.is_array()))
                        && pending_model.is_none()
                        && pending_effort.is_none()
                    {
                        log.emit(ev("model_selected",json!({"model":applied_model, "effort":applied_effort}))).await?;
                    }
                    if let Some(requested) = requested_mode
                        && !failed && !has_mode_state {
                        if !grok_modes {
                            vendor_selected_mode = Some(requested.clone());
                        }
                        modes.selected = if !grok_modes && session_full_access {
                            Some(FULL_ACCESS_ID.to_string())
                        } else {
                            Some(requested)
                        };
                    }
                    if mode_change || has_mode_state { modes.emit_selected(log, pending_mode.as_deref()).await?; }
                    if failed {
                        let kind = if mode_change { "permission_mode_error" } else { "model_selection_error" };
                        log.emit(ev(kind,json!({"message":value["error"].to_string()}))).await?;
                    }
                }
            }
            _ = tokio::time::sleep(Duration::from_secs(1)), if setup_pending.is_none() && vendor.agent == "kimi" && kimi.announced && turn.active.is_none() => {
                if let Some(id) = session_id.as_deref() {
                    kimi.refresh(id).await;
                    if let Some(ev) = kimi.tasks_event() {
                        log.emit(ev).await?;
                    }
                }
                if !kimi.has_live() {
                    kimi.announced = false;
                    log.emit(ev("background_cleared",json!({}))).await?;
                }
            }
            Some(snapshot) = agy_usage_rx.recv() => {
                log.emit(ev("rate_limit", snapshot)).await?;
            }
            Some(ladders) = agy_models_rx.recv() => {
                known_ladders.extend(ladders);
                if catalog.adopt_ladders(vendor.agent, &mut known_ladders) && !catalog.models.is_empty() {
                    log.emit(ev("model_catalog", json!({"models":catalog.models.clone()}))).await?;
                    emitted_catalog = Some(catalog.models.clone());
                    let cache_modes = sanitize_modes_for_cache(
                        grok_modes,
                        &modes,
                        vendor_modes_empty,
                        vendor_selected_mode.as_deref().or_else(|| cached_startup.as_ref().and_then(|c| c.selected_mode.as_deref())),
                    );
                    StartupCache::save(agents, vendor.agent, &catalog, &cache_modes, images_supported, grok_modes).await;
                }
            }
            _ = antigravity_poll.tick(), if setup_pending.is_none() && vendor.agent == "antigravity" => {
                let id = session_id.as_deref().expect("setup completed");
                if turn.active.is_some() {
                    if let Some(ag) = &mut antigravity
                        && ((!queued.is_empty() && !turn.cancel) || tasks.has_live())
                    {
                        ag.refresh().await;
                        for step in ag.drain_steps() {
                            tasks.antigravity_transcript_step(&step);
                        }
                        if let Some(root) = ag.brain_root() {
                            tasks.poll_antigravity_subagents(root).await;
                        }
                        ag.drop_finished_subagents(&tasks.terminal_ids());
                        log.emit_all(tasks.updates("antigravity").into_iter().collect()).await?;
                        if !queued.is_empty() && !turn.cancel && ag.round_finished_unreturned(stalled_round_after()) {
                            turn.cancel = true;
                            log.emit(ev("turn_stalled", json!({"queued": queued.len()}))).await?;
                            send(out, json!({"jsonrpc":"2.0","method":"session/cancel","params":{"sessionId":id}})).await?;
                        }
                    }
                } else if let Some(ag) = &mut antigravity {
                    ag.refresh().await;
                    for step in ag.drain_steps() {
                        tasks.antigravity_transcript_step(&step);
                    }
                    if let Some(root) = ag.brain_root() {
                        tasks.poll_antigravity_subagents(root).await;
                    }
                    ag.drop_finished_subagents(&tasks.terminal_ids());
                    log.emit_all(tasks.updates("antigravity").into_iter().collect()).await?;
                    if out_of_turn_active {
                        let recent_stream = out_of_turn_last_event
                            .is_some_and(|t| t.elapsed() < Duration::from_millis(1200));
                        let waiting_question = ag.question_request().is_some();
                        let out_of_turn_failure = (!recent_stream && turn.text_kind == "assistant")
                            .then(|| turn.take_antigravity_failure(ag.saw_error_message()))
                            .flatten();
                        if let Some(failure) = out_of_turn_failure {
                            log.emit_all(turn.flush()).await?;
                            for (key, permission) in turn.permissions.drain() {
                                send(out, cancelled(permission.rpc_id.clone())).await?;
                                log.emit(permission.resolved(&key, "deny")).await?;
                            }
                            ag.finish_turn(&failure.kind, &[]).await;
                            log.emit(failure).await?;
                            cancel_pending_elicitation(out, log, &mut pending_elicitation).await?;
                            out_of_turn_active = false;
                            out_of_turn_last_event = None;
                            turn.cancel = false;
                        } else if turn.permissions.is_empty() && !ag.is_live() && (!recent_stream || waiting_question) {
                            let provider_failure = turn.take_antigravity_failure(ag.saw_error_message());
                            log.emit_all(turn.flush()).await?;
                            if let Some(failure) = provider_failure {
                                ag.finish_turn(&failure.kind, &[]).await;
                                log.emit(failure).await?;
                                cancel_pending_elicitation(out, log, &mut pending_elicitation).await?;
                            } else {
                                log.emit_all(turn.settle_background_tools()).await?;
                                log.emit(ev("turn_completed", json!({}))).await?;
                                if pending_question.is_none() && pending_elicitation.is_none() && let Some(question) = ag.question_request() {
                                    log.emit(ev("user_input_required", question.clone())).await?;
                                    pending_question = Some(question);
                                }
                            }
                            out_of_turn_active = false;
                            out_of_turn_last_event = None;
                            turn.cancel = false;
                            ag.announced = false;
                        }
                    } else if ag.announced {
                        if !ag.is_live() {
                            ag.announced = false;
                            log.emit_all(turn.flush()).await?;
                            log.emit_all(turn.settle_background_tools()).await?;
                            log.emit(ev("background_cleared",json!({}))).await?;
                            if pending_question.is_none() && pending_elicitation.is_none() && let Some(question) = ag.question_request() {
                                log.emit(ev("user_input_required", question.clone())).await?;
                                pending_question = Some(question);
                            }
                        }
                    } else if has_user_goal && ag.should_announce_idle_background() && pending_question.is_none() {
                        ag.announced = true;
                        log.emit(ev("background_started", json!({}))).await?;
                    }
                }
            }
            _ = async {
                match usage_request {
                    Some((_, deadline)) => tokio::time::sleep_until(deadline).await,
                    None => std::future::pending::<()>().await,
                }
            } => {
                if usage_request.as_ref().is_some_and(|(_, deadline)| tokio::time::Instant::now() >= *deadline) {
                    usage_request = None;
                    usage_snapshot["loading"] = json!(false);
                    usage_snapshot["message"] = json!("Grok plan quota request timed out; retry or check /usage in Grok.");
                    log.emit(ev("rate_limit", usage_snapshot.clone())).await?;
                }
            }
            line = async {
                if let Some(text) = initial.take() { Ok(Some(json!({"type":"prompt","text":text}).to_string())) }
                else { input.next_line().await }
            } => {
                let Some(line) = line? else {
                    if setup_pending.is_some() {
                        return Ok(RunOutcome::Finished);
                    }
                    let id = session_id.as_deref().expect("setup completed");
                    for (_, permission) in turn.permissions.drain() { send(out,cancelled(permission.rpc_id.clone())).await?; }
                    if turn.active.is_some() || out_of_turn_active || antigravity.as_ref().is_some_and(|ag| ag.announced) {
                        send(out,json!({"jsonrpc":"2.0","method":"session/cancel","params":{"sessionId":id}})).await?;
                    }
                    if supports_close {
                        serial += 1;
                        let close_id = serial;
                        send(out, request(close_id, "session/close", json!({"sessionId": id}))).await?;
                        let _ = tokio::time::timeout(Duration::from_millis(500), async {
                            while let Ok(Some(raw)) = lines.next_line().await {
                                if serde_json::from_str::<Value>(&raw)
                                    .is_ok_and(|msg| msg["id"].as_u64() == Some(close_id))
                                {
                                    break;
                                }
                            }
                        })
                        .await;
                    }
                    return Ok(RunOutcome::Finished);
                };
                if line.trim().is_empty() { continue; }
                let command: Value = match serde_json::from_str(&line) {
                    Ok(v) => v,
                    Err(_) => { log.emit(ev("protocol_error",json!({"message":"Input is not valid JSON"}))).await?; continue; }
                };
                let runtime_busy = setup_pending.is_some()
                    || turn.active.is_some()
                    || out_of_turn_active
                    || pending_question.is_some()
                    || turn.cancel
                    || !turn.permissions.is_empty()
                    || !queued.is_empty()
                    || !model_requests.is_empty()
                    || !mode_requests.is_empty()
                    || pending_mode.is_some()
                    || pending_model.is_some()
                    || pending_effort.is_some()
                    || (vendor.agent == "kimi" && (kimi.announced || kimi.has_live()))
                    || antigravity
                        .as_ref()
                        .is_some_and(|ag| ag.announced || ag.is_live());
                match log.admit_input(&line).await {
                    Ok(false) => continue,
                    Ok(true) => {}
                    Err(error) => {
                        log.emit(ev("protocol_error",json!({"message":format!("{error:#}")}))).await?;
                        continue;
                    }
                }
                match command["type"].as_str().unwrap_or("") {
                    "select_model_exact"=>{
                        if log.journal_generation()!=command["journal_generation"].as_str(){continue}
                        let op=command["operation_id"].as_str().unwrap_or("");
                        if setup_pending.is_some() {
                            let other_busy = turn.active.is_some()
                                || out_of_turn_active
                                || pending_question.is_some()
                                || turn.cancel
                                || !turn.permissions.is_empty()
                                || !queued.is_empty()
                                || !model_requests.is_empty()
                                || !mode_requests.is_empty()
                                || pending_mode.is_some()
                                || pending_model.is_some()
                                || pending_effort.is_some()
                                || exact_request.is_some()
                                || deferred_exact.is_some();
                            if other_busy {
                                log.emit(ev("model_selection_receipt",json!({"operation_id":op,"status":"unsupported","reason":"busy_or_unavailable"}))).await?;
                            } else {
                                deferred_exact = Some((
                                    op.to_string(),
                                    command["model"].as_str().map(str::to_string),
                                    command["effort"].as_str().map(str::to_string),
                                ));
                            }
                            continue;
                        }
                        let model=command["model"].as_str().or(applied_model.as_str()).unwrap_or("");
                        let effort=command["effort"].as_str().or(applied_effort.as_deref()).unwrap_or("");
                        if runtime_busy || exact_request.is_some() || !exact_request_supported(&catalog, &applied_model, model, effort) {
                            log.emit(ev("model_selection_receipt",json!({"operation_id":op,"status":"unsupported","reason":"busy_or_unavailable"}))).await?;continue
                        }
                        recalled_pick=None;exact_request=Some((op.into(),model.into(),effort.into()));
                        if applied_model.as_str() != Some(model) {
                            pending_model = Some(model.into());
                        }
                        if !effort.is_empty() {
                            pending_effort = Some(effort.into());
                        }
                    }
                    "prompt" | "prompt_with_model" => {
                        if command["type"]=="prompt_with_model" && (runtime_busy || command["require_model"]["model"]!=applied_model || command["require_model"]["effort"]!=json!(applied_effort)){
                            log.emit(ev("prompt_rejected",json!({"request_id":command["request_id"],"reason":"model_or_runtime_changed"}))).await?;continue
                        }
                        let text = command["text"].as_str().unwrap_or("").trim().to_string();
                        let request_id = str_of(&command, "request_id");
                        let parsed = (|| -> Result<(Vec<AttachmentInput>, Vec<AttachmentInput>)> {
                            let images = serde_json::from_value(command.get("images").cloned().unwrap_or(json!([])))?;
                            let files = serde_json::from_value(command.get("files").cloned().unwrap_or(json!([])))?;
                            Ok((images, files))
                        })();
                        let (images, files) = match parsed {
                            Ok(parsed) => parsed,
                            Err(error) => {
                                log.emit(ev("protocol_error",json!({"message":format!("Invalid attachment format: {error}")}))).await?;
                                continue;
                            }
                        };
                        if text.is_empty() && images.is_empty() && files.is_empty() { continue; }
                        let attachments = match save_prompt_attachments(dir, &images, &files).await {
                            Ok(saved) => saved,
                            Err(error) => {
                                log.emit(ev("protocol_error",json!({"message":format!("Attachment rejected: {error:#}")}))).await?;
                                continue;
                            }
                        };
                        if !named {
                            let source = if text.is_empty() { "Attachment" } else { text.as_str() };
                            let title: String = source.lines().next().unwrap_or(source).chars().take(40).collect();
                            log.emit(ev("title",json!({"text":title}))).await?;
                            named = true;
                        }
                        has_user_goal = true;
                        let mut fields = json!({"text":text, "images":attachments.images, "files":attachments.files});
                        if let Some(request_id) = request_id {
                            fields["request_id"] = json!(request_id);
                        }
                        if let Some(question) = pending_question.take() {
                            resolve_antigravity_question(log, &question, false).await?;
                        }
                        cancel_pending_elicitation(out, log, &mut pending_elicitation).await?;
                        log.emit(ev("user_message", fields)).await?;
                        queued.push_back((attachments.text(&text), images));
                    }
                    "user_input" => {
                        if let Some((_, question)) = pending_elicitation.as_ref()
                            .filter(|(_, q)| q["request_id"] == command["request_id"])
                        {
                            if command["cancel"] == true {
                                cancel_pending_elicitation(out, log, &mut pending_elicitation).await?;
                                continue;
                            }
                            if question["mode"] == "url" {
                                let (rpc_id, question) = pending_elicitation.take().unwrap();
                                if crate::agent_elicitation::is_url_accepted(&command["answers"]) {
                                    send(out, json!({"jsonrpc":"2.0","id":rpc_id,"result":{"action":"accept","content":{}}})).await?;
                                    log.emit(ev("user_input_resolved", json!({"request_id":question["request_id"],"answers":command["answers"]}))).await?;
                                } else {
                                    send(out, json!({"jsonrpc":"2.0","id":rpc_id,"result":{"action":"cancel"}})).await?;
                                    log.emit(ev("user_input_resolved", json!({"request_id":question["request_id"],"cancelled":true}))).await?;
                                }
                                continue;
                            }
                            let Some(content) = minimax_elicitation_content(question, &command) else {
                                log.emit(ev("user_input_required", question.clone())).await?;
                                continue;
                            };
                            let (rpc_id, question) = pending_elicitation.take().unwrap();
                            send(out, json!({"jsonrpc":"2.0","id":rpc_id,
                                "result":{"action":"accept","content":content}})).await?;
                            log.emit(ev("user_input_resolved", json!({"request_id":question["request_id"],
                                "answers":command["answers"]}))).await?;
                            continue;
                        }
                        if vendor.agent == "antigravity"
                            && let Some(question) = pending_question.as_ref().filter(|q| q["request_id"] == command["request_id"])
                        {
                            if turn.active.is_some() || out_of_turn_active || !queued.is_empty() { continue; }
                            let Some(text) = crate::antigravity_turn::answer_text(question, &command) else {
                                log.emit(ev("user_input_required", question.clone())).await?;
                                continue;
                            };
                            let question = pending_question.take().unwrap();
                            resolve_antigravity_question(log, &question, command["cancel"] == true).await?;
                            log.emit(ev("user_message",json!({"text":text}))).await?;
                            queued.push_back((text, Vec::new()));
                            continue;
                        }
                        if pending_elicitation.is_none() {
                            log.emit(ev("user_input_resolved", json!({"request_id":command["request_id"],
                                "cancelled":true}))).await?;
                        }
                    }
                    "team_message" | "session_wake" => {
                        let kind = command["type"].as_str().unwrap_or("team_message");
                        let request_id = command["request_id"].as_str().unwrap_or("");
                        let text = command["text"].as_str().unwrap_or("");
                        let after_sequence = command["after_sequence"].as_u64().unwrap_or(u64::MAX);
                        let reason = if !texo_agent_protocol::valid_team_input(request_id, text) {
                            Some("invalid_notification")
                        } else if !has_user_goal {
                            Some("no_user_goal")
                        } else if runtime_busy {
                            Some("runtime_busy")
                        } else if log.current_sequence().await != after_sequence {
                            Some("state_changed")
                        } else {
                            None
                        };
                        if let Some(reason) = reason {
                            log.emit(ev("wake_deferred", json!({"request_id":request_id,"reason":reason}))).await?;
                        } else {
                            if kind == "team_message" {
                                log.emit(ev("agent_message", json!({"text":text,"request_id":request_id,"origin":"texo_team"}))).await?;
                            } else {
                                log.emit(ev("user_message", json!({"text":text,"request_id":request_id,"origin":"texo_supervision"}))).await?;
                            }
                            queued.push_back((text.to_string(), Vec::new()));
                        }
                    }
                    "team_exit" => {
                        let request_id = command["request_id"].as_str().unwrap_or("");
                        let after_sequence = command["after_sequence"].as_u64().unwrap_or(u64::MAX);
                        if !texo_proto::agent_session::valid_request_id(request_id)
                            || runtime_busy
                            || log.current_sequence().await != after_sequence
                        {
                            log.emit(ev("wake_deferred", json!({"request_id":request_id,"reason":"runtime_busy_or_changed"}))).await?;
                        } else {
                            log.emit(ev("team_exited", json!({"request_id":request_id}))).await?;
                            return Ok(RunOutcome::Finished);
                        }
                    }
                    "restore_team_permissions" => {
                        let mode = command["mode"].as_str().unwrap_or("");
                        let after_sequence = command["after_sequence"].as_u64().unwrap_or(u64::MAX);
                        if runtime_busy || log.current_sequence().await != after_sequence {
                            log.emit(ev("team_policy_deferred", json!({"mode":mode}))).await?;
                        } else if !modes.contains(mode) {
                            log.emit(ev("permission_mode_error", json!({"message":format!("{label} does not offer this mode")}))).await?;
                        } else {
                            pending_mode = Some(mode.to_string());
                            modes.emit_selected(log, pending_mode.as_deref()).await?;
                        }
                    }
                    "cancel" if turn.active.is_some() => {
                        turn.cancel = true;
                        cancel_pending_elicitation(out, log, &mut pending_elicitation).await?;
                        for (key,permission) in turn.permissions.drain() {
                            send(out,cancelled(permission.rpc_id.clone())).await?;
                            log.emit(permission.resolved(&key,"deny")).await?;
                        }
                        if let Some(id) = session_id.as_deref() {
                            send(out,json!({"jsonrpc":"2.0","method":"session/cancel","params":{"sessionId":id}})).await?;
                        }
                    }
                    "cancel" if out_of_turn_active => {
                        cancel_pending_elicitation(out, log, &mut pending_elicitation).await?;
                        for (key,permission) in turn.permissions.drain() {
                            send(out,cancelled(permission.rpc_id.clone())).await?;
                            log.emit(permission.resolved(&key,"deny")).await?;
                        }
                        if let Some(id) = session_id.as_deref() {
                            send(out,json!({"jsonrpc":"2.0","method":"session/cancel","params":{"sessionId":id}})).await?;
                        }
                        log.emit_all(turn.flush()).await?;
                        log.emit(ev("turn_cancelled",json!({}))).await?;
                        out_of_turn_active = false;
                        out_of_turn_last_event = None;
                        turn.cancel = false;
                        if let Some(ag) = &mut antigravity {
                            ag.on_cancelled().await;
                        }
                    }
                    "cancel" if antigravity.as_ref().is_some_and(|ag| ag.announced) => {
                        cancel_pending_elicitation(out, log, &mut pending_elicitation).await?;
                        for (key,permission) in turn.permissions.drain() {
                            send(out,cancelled(permission.rpc_id.clone())).await?;
                            log.emit(permission.resolved(&key,"deny")).await?;
                        }
                        if let Some(id) = session_id.as_deref() {
                            send(out,json!({"jsonrpc":"2.0","method":"session/cancel","params":{"sessionId":id}})).await?;
                        }
                        turn.tools.clear();
                        log.emit_all(turn.flush()).await?;
                        log.emit(ev("turn_cancelled",json!({}))).await?;
                        turn.cancel = false;
                        if let Some(ag) = &mut antigravity {
                            ag.on_cancelled().await;
                        }
                    }
                    "cancel" if setup_pending.is_some() && !queued.is_empty() => {
                        queued.clear();
                        log.emit(ev("turn_cancelled",json!({}))).await?;
                    }
                    "approval" => {
                        let key = command["approval_id"].as_str().unwrap_or("");
                        let decision = command["decision"].as_str().unwrap_or("");
                        let outcome = turn.permissions.get(key)
                            .and_then(|permission| permission_outcome(&permission.options, decision)
                                .map(|outcome| (permission.rpc_id.clone(), outcome)));
                        if let Some((rpc_id, outcome)) = outcome {
                            send(out,json!({"jsonrpc":"2.0","id":rpc_id,"result":{"outcome":outcome}})).await?;
                            if let Some(permission) = turn.permissions.remove(key) {
                                if out_of_turn_active {
                                    out_of_turn_last_event = Some(tokio::time::Instant::now());
                                }
                                log.emit(permission.resolved(key, decision)).await?;
                            }
                        } else if !turn.permissions.contains_key(key) {
                            log.emit(ev("approval_ignored",json!({"approval_id":key}))).await?;
                        }
                    }
                    "select_model" => {
                        let model = str_of(&command,"model");
                        let effort = str_of(&command,"effort");
                        if model.is_none() && effort.is_none() { continue; }
                        recalled_pick = None;
                        let deferred_validation = setup_pending.is_some() && catalog.models.is_empty();
                        let picked_model = model.clone();
                        if let Some(model) = model {
                            let known = catalog.models.iter().any(|m| m["id"] == model
                                || m["thinking_options"]["on"] == model || m["thinking_options"]["off"] == model);
                            if model.is_empty() || (!deferred_validation && !known) {
                                log.emit(ev("model_selection_error",json!({"message":format!("{label} does not offer this model")}))).await?; continue;
                            }
                            if deferred_validation {
                                remember_pending_model = use_model_memory;
                            } else {
                                remember_pending_model = false;
                                if use_model_memory {
                                    crate::model_memory::remember(agents, vendor.agent, &model, effort.as_deref()).await;
                                }
                            }
                            user_picked_model = true;
                            pending_model = Some(model.clone());
                            let shown = if vendor.agent == "minimax" { applied_model.clone() } else { json!(model) };
                            log.emit(ev("model_selected",json!({"model":shown,"effort":applied_effort,"pending":true}))).await?;
                            emitted_model_selection = Some((shown, applied_effort.clone(), true));
                        }
                        if let Some(effort) = effort {
                            let known = effort_offered(&catalog, &applied_model, picked_model.as_deref(), &effort);
                            if effort.is_empty() || (!deferred_validation && !known) {
                                log.emit(ev("model_selection_error",json!({"message":format!("{label} does not offer this reasoning effort")}))).await?; continue;
                            }
                            if deferred_validation {
                                remember_pending_effort = use_model_memory && picked_model.is_none();
                            } else {
                                remember_pending_effort = false;
                                if use_model_memory && picked_model.is_none()
                                    && let Some(applied) = applied_model.as_str().filter(|m| !m.is_empty()) {
                                    crate::model_memory::remember(agents, vendor.agent, applied, Some(&effort)).await;
                                }
                            }
                            user_picked_effort = true;
                            pending_effort = Some(effort.clone());
                            let shown = if vendor.agent == "minimax" { applied_effort.clone() } else { effort_value(&Value::String(effort)) };
                            let shown_model = match &picked_model {
                                Some(model) if vendor.agent != "minimax" => json!(model),
                                _ => applied_model.clone(),
                            };
                            log.emit(ev("model_selected",json!({"model":shown_model,"effort":shown,"pending":true}))).await?;
                            emitted_model_selection = Some((shown_model, shown, true));
                        }
                    }
                    "select_permission_mode" => {
                        let mode = command["mode"].as_str().unwrap_or("");
                        let deferred_validation = setup_pending.is_some() && modes.modes.is_empty();
                        if mode.is_empty() || (!deferred_validation && !modes.contains(mode)) {
                            log.emit(ev("permission_mode_error",json!({"message":format!("{label} does not offer this mode")}))).await?;
                            continue;
                        }
                        let remember = command["remember"].as_bool().unwrap_or(true);
                        if deferred_validation {
                            remember_pending_mode = remember;
                        } else {
                            remember_pending_mode = false;
                            if remember {
                                crate::mode_memory::remember(agents, vendor.agent, mode).await;
                            }
                        }
                        if vendor.agent == "antigravity"
                            && mode == FULL_ACCESS_ID
                            && !session_full_access
                            && setup_pending.is_some()
                            && session_id.is_none()
                            && fork.is_none()
                        {
                            if std::mem::take(&mut remember_pending_mode) {
                                crate::mode_memory::remember(agents, vendor.agent, mode).await;
                            }
                            modes.emit_selected(log, Some(FULL_ACCESS_ID)).await?;
                            emitted_mode_selection = Some((Some(FULL_ACCESS_ID.to_string()), true));
                            return Ok(RunOutcome::Relaunch(Box::new(RelaunchCarry {
                                full_access: true,
                                follow_up_mode: None,
                                pending_model,
                                pending_effort,
                                user_picked_model,
                                user_picked_effort,
                                exact_request,
                                deferred_exact,
                                queued,
                                turns_completed,
                                named,
                                has_user_goal,
                                emitted_catalog,
                                emitted_model_selection,
                                emitted_modes,
                                emitted_mode_selection,
                                known_ladders,
                            })));
                        }
                        if !grok_modes
                            && mode == FULL_ACCESS_ID
                            && session_full_access
                            && setup_pending.is_none()
                            && turn.active.is_none()
                            && !out_of_turn_active
                            && model_requests.is_empty()
                            && mode_requests.is_empty()
                        {
                            user_picked_mode = true;
                            pending_mode = None;
                            modes.selected = Some(FULL_ACCESS_ID.to_string());
                            modes.emit_selected(log, None).await?;
                            emitted_mode_selection = Some((modes.selected.clone(), false));
                            continue;
                        }
                        user_picked_mode = true;
                        pending_mode = Some(mode.to_string());
                        modes.emit_selected(log, pending_mode.as_deref()).await?;
                        emitted_mode_selection = Some((
                            pending_mode.clone().or_else(|| modes.selected.clone()),
                            pending_mode.is_some(),
                        ));
                    }
                    "refresh_usage" if vendor.agent == "grok" => { usage_pending = true; }
                    "refresh_usage" if vendor.agent == "antigravity" => { agy_usage_pending = usage_bin.is_some(); }
                    "replay" => { log.replay_from(command["after"].as_u64()).await?; }
                    "configure" | "reset_configuration" => {
                        log.emit(ev("configuration_applied", json!({"source":vendor.agent,"model":applied_model,"thread_id":session_id}))).await?;
                    }
                    "cancel" => {}
                    _ => { log.emit(ev("protocol_error",json!({"message":format!("{label} panel does not support this input")}))).await?; }
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn grok_billing_reports_only_verified_allowance() {
        let snapshot = grok_usage(&json!({"config":{"creditUsagePercent":42.5,
            "currentPeriod":{"type":"USAGE_PERIOD_TYPE_WEEKLY","end":"2026-11-01T12:00:00Z"},
            "prepaidBalance":{"val":100},"history":[{"secret":"do not retain"}]}})).unwrap();
        assert_eq!(snapshot["windows"][0]["utilization"], 0.425);
        assert_eq!(snapshot["windows"][0]["resets_at"], "2026-11-01T12:00:00Z");
        assert!(!snapshot.to_string().contains("secret"));
        for value in [json!(null), json!(-1), json!(101), json!("2"), json!(true)] {
            assert!(grok_usage(&json!({"config":{"creditUsagePercent":value}})).is_none());
        }
    }
    #[test]
    fn acp_plan_updates_keep_tasks_out_of_assistant_text() {
        let mut turn = Turn::default();
        let events = turn.update(&json!({"sessionUpdate":"plan","entries":[{"content":"Inspect","status":"completed","priority":"high"},{"content":"Build","status":"in_progress","priority":"medium"}]}));
        assert_eq!(events, vec![ev("plan_updated", json!({"steps":[{"step":"Inspect","status":"completed"},{"step":"Build","status":"in_progress"}]}))]);
        assert_eq!(turn.update(&json!({"sessionUpdate":"plan","entries":[]}))[0].fields["steps"], json!([]));
    }
    use super::*;
    use std::sync::{Arc, Mutex};
    #[test]
    fn tools_merge_partial_updates_and_text_is_finalized() {
        let mut turn = Turn::default();
        let delta = turn.update(&json!({"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"hello"}}));
        assert_eq!(delta[0].kind, "assistant_delta");
        let tool = turn.update(&json!({"sessionUpdate":"tool_call","toolCallId":"tool-1","kind":"execute","title":"echo hello","status":"in_progress"}));
        assert_eq!(tool[0].kind, "assistant_message");
        assert_eq!(tool[0].fields["text"], "hello");
        let done = turn.update(&json!({"sessionUpdate":"tool_call_update","toolCallId":"tool-1","status":"completed","rawOutput":"hello"}));
        assert_eq!(done[0].fields["name"], "execute");
        assert_eq!(done[0].fields["success"], true);
        assert_eq!(done[0].fields["output"], "hello");
    }
    #[tokio::test]
    async fn kimi_background_completion_uses_provider_task_records() {
        let mut background = KimiBackground::default();
        background.observe(&json!({"sessionUpdate":"tool_call_update","toolCallId":"call","status":"in_progress",
            "rawInput":{"command":"sleep 2","run_in_background":true}}));
        background.observe(&json!({"sessionUpdate":"tool_call_update","toolCallId":"call","status":"completed",
            "rawOutput":"task_id: bash-probe\npid: 42\ndescription: ACP probe\nstatus: running\n"}));
        assert!(background.has_live());
        assert!(background.finish_turn("turn_completed"));
        assert!(!background.finish_turn("turn_cancelled"));
        background.announced = true;

        let dir = tempfile::tempdir().unwrap();
        background.directory = Some(dir.path().to_path_buf());
        std::fs::write(dir.path().join("bash-probe.json"),
            r#"{"taskId":"bash-probe","status":"completed","exitCode":0}"#).unwrap();
        background.refresh("unused").await;
        assert!(!background.has_live());
        assert!(!background.finish_turn("turn_completed"));

        background.observe(&json!({"sessionUpdate":"tool_call_update","toolCallId":"foreground","status":"completed",
            "rawInput":{"command":"sleep 2"},"rawOutput":"task_id: not-background\nstatus: running\n"}));
        assert!(!background.has_live());
    }


    #[tokio::test]
    async fn antigravity_background_tool_emits_background_true_then_clears() {
        let dir = tempfile::tempdir().unwrap();
        let buffer = Arc::new(Mutex::new(Vec::new()));
        let fake_buffer = buffer.clone();
        let log = EventLog::open(dir.path(), Sink::Buffer(buffer.clone())).await.unwrap();
        let (runtime, fake) = tokio::io::duplex(65536);
        let (read, mut write) = tokio::io::split(runtime);
        let (input, mut ui) = tokio::io::duplex(4096);
        let ag_id = format!("agy-unit-{}", rand::random::<u64>());
        let ag_id_resp = ag_id.clone();
        let scenario = async move {
            let (r, mut w) = tokio::io::split(fake);
            let mut r = BufReader::new(r).lines();
            let init = next(&mut r).await;
            send(&mut w, json!({"id":init["id"],"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true}}})).await.unwrap();
            let new = next(&mut r).await;
            send(&mut w, json!({"id":new["id"],"result":{"sessionId":ag_id_resp,"configOptions":[]}})).await.unwrap();
            let prompt = next(&mut r).await;
            send(&mut w, json!({"method":"session/update","params":{"sessionId":ag_id_resp,"update":{
                "sessionUpdate":"tool_call","toolCallId":"t-bg","kind":"execute","title":"cargo test --lib","status":"in_progress"}}})).await.unwrap();
            send(&mut w, json!({"id":prompt["id"],"result":{"stopReason":"end_turn"}})).await.unwrap();
            until(&fake_buffer, "turn_completed").await;
            until(&fake_buffer, "background_cleared").await;
            ui.shutdown().await.unwrap();
            let mut unused = String::new();
            let _ = r.get_mut().read_line(&mut unused).await;
        };
        let runtime = run_with(
            &ANTIGRAVITY,
            "texo-ag-bg",
            dir.path(),
            dir.path(),
            dir.path(),
            &log,
            BufReader::new(read),
            &mut write,
            BufReader::new(input),
            Some("run bg".into()),
        );
        tokio::time::timeout(Duration::from_secs(6), async {
            tokio::pin!(scenario);
            tokio::pin!(runtime);
            tokio::select! {
                result = &mut runtime => result.unwrap(),
                _ = &mut scenario => panic!("fake ended first"),
            }
        }).await.unwrap();
        let all = events(&buffer);
        let done = all.iter().find(|v| v["type"] == "turn_completed").unwrap();
        assert_eq!(done["background"], json!(true));
        assert!(all.iter().any(|v| v["type"] == "tool_completed" && v["call_id"] == "t-bg" && v["success"] == true));
        assert!(all.iter().any(|v| v["type"] == "background_cleared"));
    }

    #[tokio::test]
    async fn antigravity_out_of_turn_wakeup_streams_updates_permissions_and_busy_turns() {
        let dir = tempfile::tempdir().unwrap();
        let buffer = Arc::new(Mutex::new(Vec::new()));
        let fake_buffer = buffer.clone();
        let log = EventLog::open(dir.path(), Sink::Buffer(buffer.clone())).await.unwrap();
        let (runtime, fake) = tokio::io::duplex(65536);
        let (read, mut write) = tokio::io::split(runtime);
        let (input, mut ui) = tokio::io::duplex(4096);
        let ag_id = format!("agy-unit-oot-{}", rand::random::<u64>());
        let ag_id_resp = ag_id.clone();
        let scenario = async move {
            let (r, mut w) = tokio::io::split(fake);
            let mut r = BufReader::new(r).lines();
            let init = next(&mut r).await;
            send(&mut w, json!({"id":init["id"],"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true}}})).await.unwrap();
            let new = next(&mut r).await;
            send(&mut w, json!({"id":new["id"],"result":{"sessionId":ag_id_resp,"configOptions":[]}})).await.unwrap();
            let prompt = next(&mut r).await;
            send(&mut w, json!({"method":"session/update","params":{"sessionId":ag_id_resp,"update":{
                "sessionUpdate":"tool_call","toolCallId":"t-bg","kind":"execute","title":"./build.sh test","status":"in_progress"}}})).await.unwrap();
            send(&mut w, json!({"id":prompt["id"],"result":{"stopReason":"end_turn"}})).await.unwrap();
            until(&fake_buffer, "turn_completed").await;

            // Out-of-turn wake-up after background task completes: streams thoughts, permission request, and final reply.
            send(&mut w, json!({"method":"session/update","params":{"sessionId":ag_id_resp,"update":{
                "sessionUpdate":"agent_thought_chunk","content":{"type":"text","text":"analyzing test output"}}}})).await.unwrap();
            while events(&fake_buffer).iter().filter(|v| v["type"] == "turn_started").count() < 2 {
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
            send(&mut w, json!({"id":"oot-perm","method":"session/request_permission","params":{
                "sessionId":ag_id_resp,
                "toolCall":{"toolCallId":"t-oot","kind":"execute","title":"cargo test layout_host"},
                "options":[{"optionId":"yes","kind":"allow_once","name":"Allow once"},{"optionId":"no","kind":"reject_once","name":"Reject"}]}})).await.unwrap();
            until(&fake_buffer, "approval_required").await;
            let approval = events(&fake_buffer).into_iter().find(|v| v["type"] == "approval_required").unwrap();
            send(&mut ui, json!({"type":"approval","approval_id":approval["approval_id"],"decision":"allow_once"})).await.unwrap();
            let perm_reply = next(&mut r).await;
            assert_eq!(perm_reply["result"]["outcome"]["optionId"], "yes");
            send(&mut w, json!({"method":"session/update","params":{"sessionId":ag_id_resp,"update":{
                "sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Phase 2A 单元测试已全部通过。"}}}})).await.unwrap();
            while events(&fake_buffer).iter().filter(|v| v["type"] == "turn_completed").count() < 2 {
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
            ui.shutdown().await.unwrap();
            let mut unused = String::new();
            let _ = r.get_mut().read_line(&mut unused).await;
        };
        let runtime = run_with(
            &ANTIGRAVITY,
            "texo-ag-oot",
            dir.path(),
            dir.path(),
            dir.path(),
            &log,
            BufReader::new(read),
            &mut write,
            BufReader::new(input),
            Some("start phase 2a".into()),
        );
        tokio::time::timeout(Duration::from_secs(8), async {
            tokio::pin!(scenario);
            tokio::pin!(runtime);
            tokio::select! {
                result = &mut runtime => result.unwrap(),
                _ = &mut scenario => panic!("fake ended first"),
            }
        }).await.unwrap();
        let all = events(&buffer);
        assert_eq!(all.iter().filter(|v| v["type"] == "turn_started").count(), 2);
        assert_eq!(all.iter().filter(|v| v["type"] == "turn_completed").count(), 2);
        assert!(all.iter().any(|v| v["type"] == "assistant_message" && v["text"] == "Phase 2A 单元测试已全部通过。"));
        assert!(all.iter().any(|v| v["type"] == "tool_completed" && v["call_id"] == "t-bg"));
    }

    #[tokio::test]
    async fn antigravity_ask_question_and_cancelled_never_mark_background() {
        let dir = tempfile::tempdir().unwrap();
        let buffer = Arc::new(Mutex::new(Vec::new()));
        let fake_buffer = buffer.clone();
        let log = EventLog::open(dir.path(), Sink::Buffer(buffer.clone())).await.unwrap();
        let (runtime, fake) = tokio::io::duplex(65536);
        let (read, mut write) = tokio::io::split(runtime);
        let (input, mut ui) = tokio::io::duplex(4096);
        let ag_id = format!("agy-unit-ask-{}", rand::random::<u64>());
        let ag_id_resp = ag_id.clone();
        let scenario = async move {
            let (r, mut w) = tokio::io::split(fake);
            let mut r = BufReader::new(r).lines();
            let init = next(&mut r).await;
            send(&mut w, json!({"id":init["id"],"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true}}})).await.unwrap();
            let new = next(&mut r).await;
            send(&mut w, json!({"id":new["id"],"result":{"sessionId":ag_id_resp,"configOptions":[]}})).await.unwrap();
            let p1 = next(&mut r).await;
            send(&mut w, json!({"method":"session/update","params":{"sessionId":ag_id_resp,"update":{
                "sessionUpdate":"tool_call","toolCallId":"t-ask","kind":"other","title":"Run ask_question","status":"in_progress",
                "rawInput":{"questions":[{"question":"选择哪项？","options":["方案 A","方案 B"],"is_multi_select":false}]}}}})).await.unwrap();
            send(&mut w, json!({"id":p1["id"],"result":{"stopReason":"end_turn"}})).await.unwrap();
            until(&fake_buffer, "turn_completed").await;
            until(&fake_buffer, "user_input_required").await;
            send(&mut ui, json!({"type":"user_input","request_id":"antigravity-t-ask","answers":{"q0":"方案 B"}})).await.unwrap();
            let p2 = next(&mut r).await;
            assert_eq!(p2["params"]["prompt"][0]["text"], "方案 B");
            send(&mut w, json!({"method":"session/update","params":{"sessionId":ag_id_resp,"update":{
                "sessionUpdate":"tool_call","toolCallId":"t-bg2","kind":"execute","title":"sleep 10","status":"in_progress"}}})).await.unwrap();
            send(&mut ui, json!({"type":"cancel"})).await.unwrap();
            let _cancel = next(&mut r).await;
            send(&mut w, json!({"id":p2["id"],"result":{"stopReason":"cancelled"}})).await.unwrap();
            until(&fake_buffer, "turn_cancelled").await;
            send(&mut ui, json!({"type":"prompt","text":"ordinary turn after cancelled question"})).await.unwrap();
            let p3 = next(&mut r).await;
            send(&mut w, json!({"id":p3["id"],"result":{"stopReason":"end_turn"}})).await.unwrap();
            while events(&fake_buffer).iter().filter(|v| v["type"] == "turn_completed").count() < 2 {
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
            ui.shutdown().await.unwrap();
            let mut unused = String::new();
            let _ = r.get_mut().read_line(&mut unused).await;
        };
        let runtime = run_with(
            &ANTIGRAVITY,
            "texo-ag-ask",
            dir.path(),
            dir.path(),
            dir.path(),
            &log,
            BufReader::new(read),
            &mut write,
            BufReader::new(input),
            Some("ask".into()),
        );
        tokio::time::timeout(Duration::from_secs(6), async {
            tokio::pin!(scenario);
            tokio::pin!(runtime);
            tokio::select! {
                result = &mut runtime => result.unwrap(),
                _ = &mut scenario => panic!("fake ended first"),
            }
        }).await.unwrap();
        let all = events(&buffer);
        let done = all.iter().find(|v| v["type"] == "turn_completed").unwrap();
        assert!(done.get("background").is_none());
        let asked = all.iter().find(|v| v["type"] == "user_input_required").unwrap();
        assert_eq!(asked["call_id"], "t-ask");
        assert_eq!(asked["questions"][0]["options"][1]["label"], "方案 B");
        assert!(asked["seq"].as_u64() > done["seq"].as_u64());
        let cancelled = all.iter().find(|v| v["type"] == "turn_cancelled").unwrap();
        assert!(cancelled.get("background").is_none());
        assert_eq!(all.iter().filter(|v| v["type"] == "user_input_required").count(), 1);
        assert_eq!(all.iter().filter(|v| v["type"] == "user_input_resolved").count(), 1);
        assert!(!all.iter().any(|v| v["type"] == "background_cleared"));
    }

    #[tokio::test]
    async fn antigravity_queued_prompt_retires_the_question_it_answers() {
        let dir = tempfile::tempdir().unwrap();
        let buffer = Arc::new(Mutex::new(Vec::new()));
        let observed = buffer.clone();
        let log = EventLog::open(dir.path(), Sink::Buffer(buffer.clone())).await.unwrap();
        let (runtime, fake) = tokio::io::duplex(65536);
        let (read, mut write) = tokio::io::split(runtime);
        let (input, mut ui) = tokio::io::duplex(4096);
        let scenario = async move {
            let (r, mut w) = tokio::io::split(fake);
            let mut r = BufReader::new(r).lines();
            let init = next(&mut r).await;
            send(&mut w, json!({"id":init["id"],"result":{"protocolVersion":1}})).await.unwrap();
            let new = next(&mut r).await;
            send(&mut w, json!({"id":new["id"],"result":{"sessionId":"agy-queued","configOptions":[]}})).await.unwrap();
            let first = next(&mut r).await;
            send(&mut ui, json!({"type":"prompt","text":"already queued"})).await.unwrap();
            while !events(&observed).iter().any(|e| e["type"] == "user_message" && e["text"] == "already queued") {
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
            send(&mut w, json!({"method":"session/update","params":{"sessionId":"agy-queued","update":{
                "sessionUpdate":"tool_call","toolCallId":"queued-ask","kind":"other","title":"Run ask_question","status":"in_progress",
                "rawInput":{"questions":[{"question":"Continue?","options":["yes","no"]}]}}}})).await.unwrap();
            send(&mut w, json!({"id":first["id"],"result":{"stopReason":"end_turn"}})).await.unwrap();
            let second = next(&mut r).await;
            assert_eq!(second["params"]["prompt"][0]["text"], "already queued");
            until(&observed, "user_input_resolved").await;
            // A delayed click on the retired card must not enqueue another prompt.
            send(&mut ui, json!({"type":"user_input","request_id":"antigravity-queued-ask","answers":{"q0":"yes"}})).await.unwrap();
            send(&mut w, json!({"id":second["id"],"result":{"stopReason":"end_turn"}})).await.unwrap();
            while events(&observed).iter().filter(|e| e["type"] == "turn_completed").count() < 2 {
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
            ui.shutdown().await.unwrap();
            assert!(r.next_line().await.unwrap().is_none(), "no third provider prompt");
        };
        let runtime = run_with(&ANTIGRAVITY, "texo-queued-ask", dir.path(), dir.path(), dir.path(),
            &log, BufReader::new(read), &mut write, BufReader::new(input), Some("start".into()));
        tokio::time::timeout(Duration::from_secs(6), async {
            tokio::pin!(scenario);
            tokio::pin!(runtime);
            tokio::select! {
                result = &mut runtime => result.unwrap(),
                _ = &mut scenario => panic!("fake ended first"),
            }
        }).await.unwrap();
        let all = events(&buffer);
        assert_eq!(all.iter().filter(|e| e["type"] == "turn_started").count(), 2);
        let asked = all.iter().find(|e| e["type"] == "user_input_required").unwrap();
        let resolved = all.iter().find(|e| e["type"] == "user_input_resolved").unwrap();
        assert_eq!(asked["request_id"], resolved["request_id"]);
        let second_start = all.iter().filter(|e| e["type"] == "turn_started").nth(1).unwrap();
        assert!(resolved["seq"].as_u64() < second_start["seq"].as_u64());
        assert!(crate::antigravity_turn::restore_question(dir.path()).await.is_none());
    }

    #[test]
    fn dsh_tools_are_named_by_title_and_summarised_by_their_input() {
        let mut turn = Turn::default();
        let started = turn.update(&json!({"sessionUpdate":"tool_call","toolCallId":"c1","title":"bash","kind":"other","status":"in_progress",
            "rawInput":{"command":"ls -la","description":"List files"}}));
        assert_eq!(started[0].kind, "tool_requested");
        assert_eq!(started[0].fields["name"], "bash");
        assert_eq!(started[0].fields["summary"], "ls -la");
        let done = turn.update(&json!({"sessionUpdate":"tool_call_update","toolCallId":"c1","status":"completed",
            "content":[{"type":"content","content":{"type":"text","text":"a.txt\nb.txt\n"}}]}));
        assert_eq!(done[0].fields["name"], "bash");
        assert_eq!(done[0].fields["output"], "a.txt\nb.txt\n");

        let read = turn.update(&json!({"sessionUpdate":"tool_call","toolCallId":"c2","title":"read","kind":"other","status":"in_progress",
            "rawInput":{"file_path":"/w/drive.py","limit":3}}));
        assert_eq!(read[0].fields["summary"], "/w/drive.py");
        let search = turn.update(&json!({"sessionUpdate":"tool_call","toolCallId":"c3","title":"web_search","kind":"other","status":"in_progress",
            "rawInput":{"queries":["a","b"]}}));
        assert_eq!(search[0].fields["name"], "web_search");
        assert_eq!(search[0].fields["summary"], "a · b");
        let oc = turn.update(&json!({"sessionUpdate":"tool_call","toolCallId":"c4","title":"echo hi","kind":"execute","status":"pending"}));
        assert_eq!(oc[0].fields["name"], "execute");
        assert_eq!(oc[0].fields["summary"], "echo hi");
    }

    #[tokio::test]
    async fn deepseek_resumes_with_session_resume_and_its_own_record() {
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(dir.path().join("deepseek.json"), r#"{"session_id":"9939236e-f13e"}"#).unwrap();
        let buffer = Arc::new(Mutex::new(Vec::new()));
        let log = EventLog::open(dir.path(), Sink::Buffer(buffer.clone())).await.unwrap();
        let (runtime, fake) = tokio::io::duplex(65536);
        let (read, mut write) = tokio::io::split(runtime);
        let (mut ui, input) = tokio::io::duplex(65536);
        let observed = buffer.clone();
        let scenario = async move {
            let (r, mut w) = tokio::io::split(fake);
            let mut r = BufReader::new(r).lines();
            let init = next(&mut r).await;
            send(&mut w, json!({"id":init["id"],"result":{"protocolVersion":1,"agentCapabilities":{
                "sessionCapabilities":{"close":{},"list":{},"resume":{}},"promptCapabilities":{"image":false}}}})).await.unwrap();
            let resume = next(&mut r).await;
            assert_eq!(resume["method"], "session/resume", "没有 loadSession 就走 session/resume");
            assert_eq!(resume["params"]["sessionId"], "9939236e-f13e");
            send(&mut w, json!({"id":resume["id"],"result":{"configOptions":[]}})).await.unwrap();
            tokio::time::timeout(Duration::from_secs(3), async {
                loop {
                    if events(&observed).iter().filter(|v| {
                        v["type"] == "configuration_applied" && v["thread_id"] == "9939236e-f13e"
                    }).count() >= 2 {
                        break;
                    }
                    tokio::task::yield_now().await;
                }
            }).await.unwrap();
            ui.shutdown().await.unwrap();
            let close = next(&mut r).await;
            assert_eq!(close["method"], "session/close");
            send(&mut w, json!({"id":close["id"],"result":{}})).await.unwrap();
            std::future::pending::<()>().await;
        };
        let runtime = run_with(
            &DEEPSEEK,
            "texo-session",
            dir.path(),
            dir.path(),
            dir.path(),
            &log,
            BufReader::new(read),
            &mut write,
            BufReader::new(input),
            None,
        );
        tokio::time::timeout(Duration::from_secs(5), async {
            tokio::pin!(scenario);
            tokio::pin!(runtime);
            tokio::select! { result = &mut runtime => result.unwrap(), _ = &mut scenario => unreachable!() }
        })
        .await
        .unwrap();
        let all = events(&buffer);
        let started = all.iter().find(|v| v["type"] == "session_started").unwrap();
        assert_eq!(started["agent"], "deepseek");
        assert!(!started["capabilities"].as_array().unwrap().iter().any(|c| c == "images"));
        assert!(all.iter().any(|v| v["type"] == "configuration_applied" && v["source"] == "deepseek"));
        assert!(!all.iter().any(|v| v["type"] == "title"), "接回的会话不发通用标题");
    }

    #[test]
    fn permission_never_escalates_to_persistent_allow() {
        let options = json!([{"kind":"allow_always","optionId":"forever"},{"kind":"allow_once","optionId":"once"},{"kind":"reject_once","optionId":"no"}]);
        assert_eq!(
            permission_outcome(&options, "allow_session").unwrap()["optionId"],
            "once"
        );
        assert_eq!(
            permission_outcome(&options, "deny").unwrap()["optionId"],
            "no"
        );
        assert!(permission_outcome(&options, "garbage").is_none());
        assert_eq!(
            permission_outcome(
                &json!([{"kind":"allow_always","optionId":"forever"}]),
                "allow_once"
            )
            .unwrap()["outcome"],
            "cancelled"
        );
    }
    #[test]
    fn supports_modern_and_legacy_model_catalogs() {
        let modern = catalog(&OPENCODE,
            &json!({"configOptions":[
                {"id":"models","category":"model","currentValue":"p/a","options":[{"name":"provider","options":[{"value":"p/a","name":"A"}]}]},
                {"id":"effort","category":"thought_level","currentValue":"high","options":[{"value":"low","name":"Low"},{"value":"high","name":"High"}]}
            ]}),
            &ThinkingModes::new(),
        );
        assert_eq!(modern.models[0]["id"], "p/a");
        assert_eq!(modern.selected_model, "p/a");
        assert_eq!(modern.model_config.as_deref(), Some("models"));
        assert_eq!(modern.effort_config.as_deref(), Some("effort"));
        assert_eq!(modern.selected_effort.as_deref(), Some("high"));
        assert_eq!(modern.models[0]["efforts"], json!(["low", "high"]));
        let legacy = catalog(&OPENCODE,
            &json!({"models":{"currentModelId":"p/b","availableModels":[{"modelId":"p/b","name":"B"}]}}),
            &ThinkingModes::new(),
        );
        assert_eq!(legacy.models[0]["id"], "p/b");
        assert_eq!(legacy.selected_model, "p/b");
        assert!(legacy.model_config.is_none());
    }

    #[test]
    fn mode_catalog_prefers_config_options_and_preserves_custom_modes() {
        let setup = json!({"configOptions":[
            {"id":"agent","category":"mode","type":"select","currentValue":"review","options":[
                {"group":"primary","name":"Agents","options":[{"value":"build","name":"build"},{"value":"review","name":"审查","description":"Read only"}]}]}
        ],"modes":{"currentModeId":"plan","availableModes":[{"id":"plan","name":"plan"}]}});
        let modes = ModeCatalog::from_setup(&setup);
        assert_eq!(modes.config_id.as_deref(), Some("agent"));
        assert_eq!(modes.selected.as_deref(), Some("review"));
        assert_eq!(modes.modes[1], json!({"id":"review","name":"审查","description":"Read only"}));
        assert!(!modes.contains("plan"));
        let legacy = ModeCatalog::from_setup(&json!({"configOptions":[{"id":"model","category":"model"}],
            "modes":{"currentModeId":"build","availableModes":[{"id":"build","name":"build"},{"id":"custom"}]}}));
        assert_eq!(legacy.selected.as_deref(), Some("build"));
        assert!(legacy.config_id.is_none());
        assert_eq!(legacy.modes[1]["name"], "custom");
        assert!(ModeCatalog::from_setup(&json!({})).modes.is_empty());
        assert!(ModeCatalog::from_config_options(&json!([{"id":"mode","type":"boolean"}])).is_none());
    }

    fn mode_setup(modern: bool, selected: &str) -> Value {
        if modern {
            json!({"configOptions":[
                {"id":"agent","category":"mode","type":"select","currentValue":selected,"options":[
                    {"value":"build","name":"build"},{"value":"plan","name":"plan"},{"value":"review","name":"review"}]},
                {"id":"model","category":"model","type":"select","currentValue":"p/a","options":[{"value":"p/a","name":"A"}]}
            ]})
        } else {
            json!({"modes":{"currentModeId":selected,"availableModes":[
                {"id":"build","name":"build"},{"id":"plan","name":"plan"},{"id":"review","name":"review"}]}})
        }
    }

    /// Both wire formats: restore the mode, queue changes before the next prompt,
    /// reject invalid IDs, recover from RPC errors and accept agent-side updates.
    #[tokio::test]
    async fn modes_restore_switch_between_turns_and_recover_from_errors() {
        for modern in [false, true] {
            let dir = tempfile::tempdir().unwrap();
            std::fs::write(dir.path().join("opencode.json"), r#"{"session_id":"ses_mode"}"#).unwrap();
            let buffer = Arc::new(Mutex::new(Vec::new()));
            let log = EventLog::open(dir.path(), Sink::Buffer(buffer.clone())).await.unwrap();
            let (runtime, fake) = tokio::io::duplex(65536);
            let (read, mut write) = tokio::io::split(runtime);
            let (mut ui, input) = tokio::io::duplex(65536);
            let observed = buffer.clone();
            let scenario = async move {
                let (r, mut w) = tokio::io::split(fake);
                let mut r = BufReader::new(r).lines();
                let init = next(&mut r).await;
                send(&mut w,json!({"id":init["id"],"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true}}})).await.unwrap();
                let load = next(&mut r).await;
                assert_eq!(load["method"], "session/load");
                send(&mut w,json!({"id":load["id"],"result":mode_setup(modern,"review")})).await.unwrap();
                until(&observed,"permission_mode_selected").await;
                assert!(events(&observed).iter().any(|e| e["type"] == "permission_mode_selected" && e["mode"] == "review"));
                send(&mut ui,json!({"type":"prompt","text":"first"})).await.unwrap();
                let first = next(&mut r).await;
                assert_eq!(first["method"], "session/prompt");
                send(&mut ui,json!({"type":"select_permission_mode","mode":"plan"})).await.unwrap();
                send(&mut ui,json!({"type":"prompt","text":"second"})).await.unwrap();
                tokio::time::timeout(Duration::from_secs(3),async {
                    while !events(&observed).iter().any(|e| e["type"] == "user_message" && e["text"] == "second") {
                        tokio::task::yield_now().await;
                    }
                }).await.unwrap();
                assert!(tokio::time::timeout(Duration::from_millis(25),r.next_line()).await.is_err());
                send(&mut w,json!({"id":first["id"],"result":{"stopReason":"end_turn"}})).await.unwrap();
                let change = next(&mut r).await;
                assert_eq!(change["params"]["sessionId"], "ses_mode");
                if modern {
                    assert_eq!(change["method"], "session/set_config_option");
                    assert_eq!(change["params"]["configId"], "agent");
                    assert_eq!(change["params"]["value"], "plan");
                } else {
                    assert_eq!(change["method"], "session/set_mode");
                    assert_eq!(change["params"]["modeId"], "plan");
                }
                assert!(tokio::time::timeout(Duration::from_millis(25),r.next_line()).await.is_err(),"prompt waits for mode confirmation");
                send(&mut w,json!({"id":change["id"],"result":if modern {mode_setup(true,"plan")} else {json!({})}})).await.unwrap();
                let second = next(&mut r).await;
                assert_eq!(second["method"], "session/prompt");
                assert!(events(&observed).iter().any(|e| e["type"] == "permission_mode_selected" && e["mode"] == "plan" && e["pending"] == false));
                // Unknown mode must not generate an RPC or stop the active turn.
                send(&mut ui,json!({"type":"select_permission_mode","mode":"unknown"})).await.unwrap();
                until(&observed,"permission_mode_error").await;
                assert!(tokio::time::timeout(Duration::from_millis(25),r.next_line()).await.is_err());
                send(&mut ui,json!({"type":"select_permission_mode","mode":"build"})).await.unwrap();
                send(&mut w,json!({"id":second["id"],"result":{"stopReason":"end_turn"}})).await.unwrap();
                let rejected = next(&mut r).await;
                send(&mut w,json!({"id":rejected["id"],"error":{"code":-32602,"message":"mode unavailable"}})).await.unwrap();
                tokio::time::timeout(Duration::from_secs(3),async {
                    while events(&observed).iter().filter(|e| e["type"] == "permission_mode_error").count() < 2 {
                        tokio::task::yield_now().await;
                    }
                }).await.unwrap();
                let actual = events(&observed).into_iter().filter(|e| e["type"] == "permission_mode_selected").last().unwrap();
                assert_eq!(actual["mode"], "plan");
                assert_eq!(actual["pending"], false);
                let update = if modern {
                    let mut config = mode_setup(true,"review");
                    config["sessionUpdate"] = json!("config_option_update"); config
                } else { json!({"sessionUpdate":"current_mode_update","currentModeId":"review"}) };
                // Foreign-session updates never change this panel.
                send(&mut w,json!({"method":"session/update","params":{"sessionId":"other","update":{"sessionUpdate":"current_mode_update","currentModeId":"build"}}})).await.unwrap();
                send(&mut w,json!({"method":"session/update","params":{"sessionId":"ses_mode","update":update}})).await.unwrap();
                tokio::time::timeout(Duration::from_secs(3),async {
                    loop {
                        if events(&observed).iter().rev().find(|e| e["type"] == "permission_mode_selected").is_some_and(|e| e["mode"] == "review") { break; }
                        tokio::task::yield_now().await;
                    }
                }).await.unwrap();
                ui.shutdown().await.unwrap();
                std::future::pending::<()>().await;
            };
            let runtime = run_with(&OPENCODE,"texo-session",dir.path(),dir.path(),dir.path(),&log,
                BufReader::new(read),&mut write,BufReader::new(input),None);
            tokio::time::timeout(Duration::from_secs(5),async {
                tokio::pin!(scenario); tokio::pin!(runtime);
                tokio::select! {result = &mut runtime => result.unwrap(), _ = &mut scenario => unreachable!()}
            }).await.unwrap();
            let all = events(&buffer);
            let caps = all.iter().find(|e| e["type"] == "session_started").unwrap()["capabilities"].as_array().unwrap();
            for cap in ["permission_mode", "permission_mode_next_turn", "session_mode"] {
                assert!(caps.iter().any(|v| v == cap));
            }
            assert_eq!(all.iter().filter(|e| e["type"] == "turn_completed").count(),2);
            assert!(!all.iter().any(|e| e["type"] == "protocol_error" || e["type"] == "turn_failed"));
        }
    }
    async fn next<R: AsyncBufRead + Unpin>(reader: &mut tokio::io::Lines<R>) -> Value {
        serde_json::from_str(&reader.next_line().await.unwrap().expect("RPC message")).unwrap()
    }
    fn events(buffer: &Arc<Mutex<Vec<String>>>) -> Vec<Value> {
        buffer
            .lock()
            .unwrap()
            .iter()
            .map(|s| serde_json::from_str(s).unwrap())
            .collect()
    }
    async fn until(buffer: &Arc<Mutex<Vec<String>>>, kind: &str) {
        tokio::time::timeout(Duration::from_secs(3), async {
            loop {
                if events(buffer).iter().any(|v| v["type"] == kind) {
                    break;
                }
                tokio::task::yield_now().await;
            }
        })
        .await
        .unwrap();
    }
    async fn until_setup(buffer: &Arc<Mutex<Vec<String>>>, thread_id: &str) {
        tokio::time::timeout(Duration::from_secs(3), async {
            loop {
                if events(buffer).iter().any(|v| {
                    v["type"] == "configuration_applied" && v["thread_id"] == thread_id
                }) {
                    break;
                }
                tokio::task::yield_now().await;
            }
        })
        .await
        .unwrap();
    }
    #[test]
    fn minimax_catalog_uses_one_picker_row_and_the_advertised_wire_selection() {
        let levels = ["default", "low", "medium", "high", "xhigh", "max"];
        let mut options = Vec::new();
        for model in ["M4", "M3.1-Flash", "M3"] {
            options.push(json!({"name":model,"value":format!("m:minimax:{model}:v:")}));
            options.push(json!({"name":format!("{model} · thinking"),"value":format!("m:minimax:{model}:v:thinking")}));
        }
        options.push(json!({"name":"M4 · fast","value":"m:minimax:M4:v:fast"}));
        options.push(json!({"name":"M4","value":"m:other:M4:u"}));
        let mut setup = json!({"configOptions":[
            {"id":"model","category":"model","currentValue":"m:minimax:M3.1-Flash:v:thinking","options":options},
            {"id":"thinkingEffort","category":"thought_level","currentValue":"high",
             "options":levels.iter().map(|s| json!({"value":s,"name":s})).collect::<Vec<_>>()}
        ]});
        use texo_agent_protocol::minimax_models::ThinkingMode;
        let policies = ThinkingModes::from([("minimax".into(), HashMap::from([
            ("M4".into(), ThinkingMode::Forced(true)), ("M3.1-Flash".into(), ThinkingMode::Forced(true)),
            ("M3".into(), ThinkingMode::Switchable {default_on: false}),
        ]))]);
        let menu = catalog(&MINIMAX, &setup, &policies);
        assert_eq!(menu.models[2]["id"], "m:minimax:M3:v:");
        assert_eq!(menu.models[2]["thinking_options"]["on"], "m:minimax:M3:v:thinking");
        assert!(menu.models[0].get("thinking_options").is_none());
        assert_eq!(catalog(&MINIMAX, &setup, &ThinkingModes::new()).models.len(), 8);
        let labels: Vec<_> = menu.models.iter().map(|m| m["name"].as_str().unwrap()).collect();
        assert_eq!(labels, ["M4", "M3.1-Flash", "M3", "M4 · fast", "M4"]);
        assert_eq!(menu.selected_model, menu.models[1]["id"]);
        assert_eq!(menu.models[0]["id"], "m:minimax:M4:v:thinking");
        assert_eq!(menu.efforts_for_selected(), levels);
        assert_eq!(menu.selected_effort.as_deref(), Some("high"));
        // An existing session can legitimately have thinking disabled on M3.
        setup["configOptions"][0]["currentValue"] = json!("m:minimax:M3:v:");
        let off = catalog(&MINIMAX, &setup, &policies);
        assert_eq!(off.models[2]["id"], off.selected_model);
        assert_eq!(off.models[2]["name"], "M3");
        assert_eq!(catalog(&OPENCODE, &setup, &ThinkingModes::new()).models.len(), 8);
    }

    #[tokio::test]
    async fn minimax_materializes_new_session_and_reloads_it_without_replaying_initial_input() {
        let dir = tempfile::tempdir().unwrap();
        for new_session in [true, false] {
            let buffer = Arc::new(Mutex::new(Vec::new()));
            let log = EventLog::open(dir.path(), Sink::Buffer(buffer.clone())).await.unwrap();
            let (runtime, fake) = tokio::io::duplex(8192);
            let (read, mut write) = tokio::io::split(runtime);
            let (mut ui, input) = tokio::io::duplex(8192);
            let scenario = async {
                let (r, mut w) = tokio::io::split(fake);
                let mut r = BufReader::new(r).lines();
                let init = next(&mut r).await;
                send(&mut w, json!({"id":init["id"],"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true}}})).await.unwrap();
                if new_session {
                    let new = next(&mut r).await;
                    assert_eq!(new["method"], "session/new");
                    send(&mut w, json!({"id":new["id"],"result":{"sessionId":"mm-original"}})).await.unwrap();
                }
                let load = next(&mut r).await;
                assert_eq!(load["method"], "session/load");
                assert_eq!(load["params"]["sessionId"], "mm-original");
                send(&mut w, json!({"id":load["id"],"result":{}})).await.unwrap();
                let needed = if new_session { 1 } else { 2 };
                tokio::time::timeout(Duration::from_secs(3), async {
                    loop {
                        if events(&buffer).iter().filter(|v| {
                            v["type"] == "configuration_applied" && v["thread_id"] == "mm-original"
                        }).count() >= needed {
                            break;
                        }
                        tokio::task::yield_now().await;
                    }
                }).await.unwrap();
                ui.shutdown().await.unwrap();
                // No prompt after the restored setup. Keep the server alive until
                // the adapter exits, just as a vendor would on stdin close.
                std::future::pending::<()>().await;
            };
            let initial = (!new_session).then(|| "must not replay".into());
            let panel = run_with(&MINIMAX, "dst", dir.path(), dir.path(), dir.path(), &log,
                BufReader::new(read), &mut write, BufReader::new(input), initial);
            tokio::time::timeout(Duration::from_secs(5), async {
                tokio::select! { result = panel => result.unwrap(), _ = scenario => unreachable!() }
            }).await.unwrap();
            assert!(events(&buffer).iter().any(|v| v["type"] == "configuration_applied" && v["thread_id"] == "mm-original"));
            assert!(!events(&buffer).iter().any(|v| v["type"] == "user_message"));
        }
    }

    #[test]
    fn minimax_permission_requests_attach_to_the_running_tool_call() {
        let mut turn = Turn::default();
        turn.update(&json!({"sessionUpdate":"tool_call","toolCallId":"call-1","kind":"execute","title":"deploy",
            "status":"in_progress","rawInput":{"command":"deploy.sh"}}));
        turn.update(&json!({"sessionUpdate":"tool_call","toolCallId":"call-2","kind":"execute","title":"ls",
            "status":"completed","rawInput":{"command":"ls"}}));
        let perm = |input: Value| json!({"toolCallId":"perm-7","name":"bash","rawInput":input});
        assert_eq!(permission_call_id(&MINIMAX, &turn, &perm(json!({"command":"deploy.sh"}))), "call-1");
        assert_eq!(permission_call_id(&MINIMAX, &turn, &perm(json!({"command":"ls"}))), "perm-7");
        turn.update(&json!({"sessionUpdate":"tool_call","toolCallId":"call-3","kind":"execute","title":"deploy",
            "status":"in_progress","rawInput":{"command":"deploy.sh"}}));
        assert_eq!(permission_call_id(&MINIMAX, &turn, &perm(json!({"command":"deploy.sh"}))), "perm-7");
        assert_eq!(permission_call_id(&MINIMAX, &turn, &perm(json!({"command":"other"}))), "perm-7");
        assert_eq!(permission_call_id(&MINIMAX, &turn, &json!({"toolCallId":"perm-8"})), "perm-8");
        assert_eq!(permission_call_id(&OPENCODE, &turn, &perm(json!({"command":"deploy.sh"}))), "perm-7");
    }

    #[test]
    fn minimax_form_elicitation_maps_questions_and_answers() {
        let params = json!({"mode":"form","message":"Please confirm","requestedSchema":{"type":"object","required":["q3_note"],
            "properties":{
            "q2_games":{"type":"array","title":"Which apps?","items":{"type":"string","anyOf":[
                {"const":"solitaire","title":"Solitaire"},{"const":"gomoku","title":"Gomoku"}]}},
            "q2_games__other":{"type":"string","title":"Which apps? — Other"},
            "q1_site":{"type":"string","title":"Deploy target?","oneOf":[
                {"const":"prod","title":"prod.example.com","description":"production"},{"const":"staging","title":"staging"}]},
            "q1_site__other":{"type":"string","title":"Deploy target? — Other"},
            "q3_note":{"type":"string","title":"Extra note?","oneOf":[{"const":"none","title":"None"}]},
            "q4_free":{"type":"string","title":"Anything else?"}}}});
        let question = minimax_elicitation_question(&json!("el-1"), &params).unwrap();
        assert_eq!(question["request_id"], "minimax-elicitation-el-1");
        assert!(question.get("call_id").is_none(), "问卷不绑工具行");
        let ids: Vec<_> = question["questions"].as_array().unwrap().iter()
            .map(|q| q["id"].as_str().unwrap()).collect();
        assert_eq!(ids, ["q1_site", "q2_games", "q3_note", "q4_free"], "题序按题号还原，不按属性名排序");
        assert_eq!(question["questions"][0]["question"], "Deploy target?");
        assert_eq!(question["questions"][0]["options"][0],
            json!({"id":"prod","label":"prod.example.com","description":"production"}));
        assert_eq!(question["questions"][0]["other_field"], "q1_site__other");
        assert_eq!(question["questions"][0]["required"], false);
        assert_eq!(question["questions"][1]["multi_select"], true);
        assert_eq!(question["questions"][2]["required"], true, "MCode 把必答的题列进 required");
        assert!(question["questions"][2]["other_field"].is_null(), "没开「其他」的题没有其他字段");
        assert!(question["questions"][3]["options"].as_array().unwrap().is_empty());

        let content = |answers: Value| minimax_elicitation_content(&question,
            &json!({"type":"user_input","request_id":question["request_id"],"answers":answers}));
        assert_eq!(content(json!({"q1_site":"prod.example.com","q2_games":"Solitaire, Gomoku","q3_note":"None"})).unwrap(),
            json!({"q1_site":"prod","q2_games":["solitaire","gomoku"],"q3_note":"none"}));
        assert_eq!(content(json!({"q1_site":"https://dev.example","q2_games":"Solitaire, Solitaire, Custom App",
            "q3_note":"none","q4_free":"some note"})).unwrap(),
            json!({"q1_site__other":"https://dev.example","q2_games":["solitaire"],"q2_games__other":"Custom App",
                "q3_note":"none","q4_free":"some note"}));
        assert_eq!(content(json!({"q2_games":"Solitaire","q3_note":"None"})).unwrap(),
            json!({"q2_games":["solitaire"],"q3_note":"none"}));
        assert!(content(json!({"q1_site":"prod.example.com","q2_games":"Solitaire"})).is_none());
        assert!(content(json!({"q1_site":"prod.example.com","q2_games":"Solitaire","q3_note":"free text"})).is_none());
        assert!(minimax_elicitation_question(&json!("el-2"), &json!({"requestedSchema":{"properties":{}}})).is_none());
        assert!(minimax_elicitation_question(&json!("el-3"), &json!({"mode":"form"})).is_none());
    }

    #[test]
    fn antigravity_form_elicitation_folds_q_other_and_maps_answers() {
        let params = json!({
            "mode": "form",
            "message": "The agent has a question.",
            "requestedSchema": {
                "type": "object",
                "properties": {
                    "q1": {
                        "type": "string",
                        "title": "请确认最终落地架构：采用单一融合维度还是双卡片？",
                        "oneOf": [
                            {"const": "unified", "title": "(Recommended) 单一统一"},
                            {"const": "dual", "title": "保留双卡片共存"}
                        ]
                    },
                    "q1_other": {
                        "type": "string",
                        "title": "Other",
                        "description": "Optional free-form answer to: 请确认最终落地架构"
                    }
                }
            }
        });
        let question = elicitation_question("antigravity", &json!("agy-el-1"), &params).unwrap();
        assert_eq!(question["source"], "antigravity");
        assert_eq!(question["request_id"], "antigravity-elicitation-agy-el-1");
        let items = question["questions"].as_array().unwrap();
        assert_eq!(items.len(), 1);
        assert_eq!(items[0]["id"], "q1");
        assert_eq!(items[0]["other_field"], "q1_other");
        assert_eq!(items[0]["allow_other"], true);
        assert_eq!(items[0]["required"], false);

        assert_eq!(
            minimax_elicitation_content(
                &question,
                &json!({"type": "user_input", "request_id": question["request_id"], "answers": {"q1": "(Recommended) 单一统一"}})
            )
            .unwrap(),
            json!({"q1": "unified"})
        );
        assert_eq!(
            minimax_elicitation_content(
                &question,
                &json!({"type": "user_input", "request_id": question["request_id"], "answers": {"q1": "其他定制"}})
            )
            .unwrap(),
            json!({"q1_other": "其他定制"})
        );
    }

    #[tokio::test]
    async fn minimax_permissions_and_form_elicitation_round_trip() {
        let dir = tempfile::tempdir().unwrap();
        let buffer = Arc::new(Mutex::new(Vec::new()));
        let fake_buffer = buffer.clone();
        let log = EventLog::open(dir.path(), Sink::Buffer(buffer.clone())).await.unwrap();
        let (runtime, fake) = tokio::io::duplex(65536);
        let (read, mut write) = tokio::io::split(runtime);
        let (input, mut ui) = tokio::io::duplex(4096);
        let schema = json!({"type":"object","properties":{
            "q1_site":{"type":"string","title":"Deploy target?","oneOf":[
                {"const":"prod","title":"prod.example.com"},{"const":"staging","title":"staging"}]}}});
        let scenario = async move {
            let (r, mut w) = tokio::io::split(fake);
            let mut r = BufReader::new(r).lines();
            let init = next(&mut r).await;
            assert!(!init["params"]["clientCapabilities"]["elicitation"]["form"].is_null(),
                "不声明表单 elicitation，MCode 就不发问卷");
            send(&mut w, json!({"id":init["id"],"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true}}})).await.unwrap();
            let new = next(&mut r).await;
            send(&mut w, json!({"id":new["id"],"result":{"sessionId":"mm-q","configOptions":[]}})).await.unwrap();
            let load = next(&mut r).await;
            send(&mut w, json!({"id":load["id"],"result":{}})).await.unwrap();
            let prompt = next(&mut r).await;
            assert_eq!(prompt["method"], "session/prompt");

            send(&mut w, json!({"method":"session/update","params":{"sessionId":"mm-q","update":{
                "sessionUpdate":"tool_call","toolCallId":"call-1","kind":"execute","title":"deploy.sh",
                "status":"in_progress","rawInput":{"command":"deploy.sh"}}}})).await.unwrap();
            send(&mut w, json!({"id":"perm-1","method":"session/request_permission","params":{"sessionId":"mm-q",
                "toolCall":{"toolCallId":"perm-1","name":"bash","kind":"execute","title":"deploy.sh","status":"pending",
                    "rawInput":{"command":"deploy.sh"}},
                "options":[{"optionId":"allow-once","name":"Allow once","kind":"allow_once"},
                    {"optionId":"deny","name":"Deny","kind":"reject_once"}]}})).await.unwrap();
            until(&fake_buffer, "approval_required").await;
            let approval = events(&fake_buffer).into_iter().find(|v| v["type"] == "approval_required").unwrap();
            assert_eq!(approval["call_id"], "call-1", "权限认回正在跑的那条工具行");
            assert_eq!(approval["name"], "bash", "行上是真名，不是 kind");
            send(&mut ui, json!({"type":"approval","approval_id":approval["approval_id"],"decision":"allow_once"})).await.unwrap();
            let perm_reply = next(&mut r).await;
            assert_eq!(perm_reply["id"], "perm-1");
            assert_eq!(perm_reply["result"]["outcome"]["optionId"], "allow-once");

            let ask = |id: &str, session: &str| json!({"id":id,"method":"elicitation/create","params":{
                "mode":"form","sessionId":session,"message":"请确认","requestedSchema":schema.clone()}});
            send(&mut w, ask("el-1","mm-q")).await.unwrap();
            until(&fake_buffer, "user_input_required").await;
            send(&mut ui, json!({"type":"user_input","request_id":"minimax-elicitation-el-1",
                "answers":{"q1_site":"staging"}})).await.unwrap();
            let answer = next(&mut r).await;
            assert_eq!(answer["id"], "el-1");
            assert_eq!(answer["result"], json!({"action":"accept","content":{"q1_site":"staging"}}));
            until(&fake_buffer, "user_input_resolved").await;

            send(&mut w, ask("el-2","mm-q")).await.unwrap();
            while events(&fake_buffer).iter().filter(|v| v["type"] == "user_input_required").count() < 2 {
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
            send(&mut ui, json!({"type":"prompt","text":"换个方向"})).await.unwrap();
            let cancelled = next(&mut r).await;
            assert_eq!(cancelled["id"], "el-2");
            assert_eq!(cancelled["result"], json!({"action":"cancel"}));

            send(&mut w, ask("el-3","mm-other")).await.unwrap();
            let other = next(&mut r).await;
            assert_eq!(other["id"], "el-3");
            assert_eq!(other["result"], json!({"action":"cancel"}));

            send(&mut ui, json!({"type":"user_input","request_id":"minimax-elicitation-el-9",
                "answers":{"q1_site":"staging"}})).await.unwrap();
            while !events(&fake_buffer).iter().any(|v| v["type"] == "user_input_resolved"
                && v["request_id"] == "minimax-elicitation-el-9") {
                tokio::time::sleep(Duration::from_millis(5)).await;
            }

            send(&mut w, json!({"id":prompt["id"],"result":{"stopReason":"end_turn"}})).await.unwrap();
            until(&fake_buffer, "turn_completed").await;
            ui.shutdown().await.unwrap();
            let mut unused = String::new();
            let _ = r.get_mut().read_line(&mut unused).await;
        };
        let runtime = run_with(&MINIMAX, "dst", dir.path(), dir.path(), dir.path(), &log,
            BufReader::new(read), &mut write, BufReader::new(input), Some("hi".into()));
        tokio::time::timeout(Duration::from_secs(8), async {
            tokio::pin!(scenario);
            tokio::pin!(runtime);
            tokio::select! {
                result = &mut runtime => result.unwrap(),
                _ = &mut scenario => panic!("fake ended first"),
            }
        }).await.unwrap();
        let all = events(&buffer);
        let asked: Vec<_> = all.iter().filter(|v| v["type"] == "user_input_required").collect();
        assert_eq!(asked.len(), 2, "别的会话的问卷不上面板");
        assert_eq!(asked[0]["source"], "minimax");
        assert_eq!(asked[0]["questions"][0]["question"], "Deploy target?");
        let resolved: Vec<_> = all.iter().filter(|v| v["type"] == "user_input_resolved").collect();
        assert_eq!(resolved.len(), 3);
        assert_eq!(resolved[0]["request_id"], "minimax-elicitation-el-1");
        assert_eq!(resolved[0]["answers"]["q1_site"], "staging");
        assert_eq!(resolved[1]["request_id"], "minimax-elicitation-el-2");
        assert_eq!(resolved[1]["cancelled"], true);
        assert_eq!(resolved[2]["request_id"], "minimax-elicitation-el-9");
        assert_eq!(resolved[2]["cancelled"], true, "重放出来的旧卡按作废收掉");
        let approved = all.iter().find(|v| v["type"] == "approval_resolved").unwrap();
        assert_eq!(approved["call_id"], "call-1", "落定也要带 call_id，面板才认得出那行");
        assert_eq!(approved["decision"], "allow_once");
        assert!(all.iter().any(|v| v["type"] == "session_started"
            && v["capabilities"].as_array().unwrap().iter().any(|c| c == "user_input")));
    }

    #[tokio::test]
    async fn a_forked_session_forks_the_conversation_instead_of_opening_a_new_one() {
        let home = tempfile::tempdir().unwrap();
        let from = home.path().join("agents").join("src");
        std::fs::create_dir_all(&from).unwrap();
        std::fs::write(from.join("events.jsonl"), "{\"type\":\"user_message\",\"seq\":5,\"text\":\"嗨\"}\n").unwrap();
        std::fs::write(from.join("opencode.json"), r#"{"session_id":"ses_src"}"#).unwrap();
        let dir = home.path().join("agents").join("dst");
        crate::agent_panel::adopt_fork(&dir, "src", "opencode.json", "session_id")
            .await
            .unwrap();

        let buffer = Arc::new(Mutex::new(Vec::new()));
        let log = EventLog::open(&dir, Sink::Buffer(buffer.clone())).await.unwrap();
        let (runtime, fake) = tokio::io::duplex(65536);
        let (read, mut write) = tokio::io::split(runtime);
        let (ui, input) = tokio::io::duplex(65536);
        let mut ui = ui;
        let fake_buffer = buffer.clone();
        let scenario = async move {
            let (r, mut w) = tokio::io::split(fake);
            let mut r = BufReader::new(r).lines();
            let init = next(&mut r).await;
            assert_eq!(init["method"], "initialize");
            assert_eq!(init["params"]["clientInfo"]["name"], "texo");
            send(&mut w,json!({"id":init["id"],"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true,"sessionCapabilities":{"fork":{}}}}})).await.unwrap();
            let forked = next(&mut r).await;
            assert_eq!(forked["method"], "session/fork", "分叉走 session/fork，不是 session/new");
            assert_eq!(forked["params"]["sessionId"], "ses_src", "分的是源会话那一段");
            send(&mut w,json!({"id":forked["id"],"result":{"sessionId":"ses_fork","configOptions":[]}})).await.unwrap();
            until_setup(&fake_buffer, "ses_fork").await;
            ui.shutdown().await.unwrap();
            let mut unused = String::new();
            let _ = r.get_mut().read_line(&mut unused).await;
        };
        let runtime = run_with(
            &OPENCODE,
            "dst",
            &dir,
            &dir,
            &dir,
            &log,
            BufReader::new(read),
            &mut write,
            BufReader::new(input),
            None,
        );
        tokio::time::timeout(Duration::from_secs(5), async {
            tokio::pin!(scenario);
            tokio::pin!(runtime);
            tokio::select! {
                result = &mut runtime => result.unwrap(),
                _ = &mut scenario => panic!("fake ended first"),
            }
        })
        .await
        .unwrap();

        let record: Value =
            serde_json::from_slice(&std::fs::read(dir.join("opencode.json")).unwrap()).unwrap();
        assert_eq!(record["session_id"], "ses_fork", "记的是分叉出来的新会话");
        assert!(
            !events(&buffer).iter().any(|v| v["type"] == "title"),
            "分叉出来的不发通用标题，侧栏上那行「…（分叉）」留着"
        );
    }

    #[tokio::test]
    async fn acp_turn_approval_cancel_and_resume_use_same_conversation() {
        let dir = tempfile::tempdir().unwrap();
        let buffer = Arc::new(Mutex::new(Vec::new()));
        let log = EventLog::open(dir.path(), Sink::Buffer(buffer.clone()))
            .await
            .unwrap();
        let (runtime, fake) = tokio::io::duplex(65536);
        let (read, mut write) = tokio::io::split(runtime);
        let (ui, input) = tokio::io::duplex(65536);
        let mut ui = ui;
        let fake_buffer = buffer.clone();
        let scenario = async move {
            let (r, mut w) = tokio::io::split(fake);
            let mut r = BufReader::new(r).lines();
            let init = next(&mut r).await;
            assert_eq!(init["method"], "initialize");
            assert_eq!(init["params"]["clientInfo"]["name"], "texo");
            assert!(!init["params"]["clientCapabilities"]["elicitation"]["form"].is_null());
            send(&mut w,json!({"id":init["id"],"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true}}})).await.unwrap();
            let new = next(&mut r).await;
            assert_eq!(new["method"], "session/new");
            send(&mut w,json!({"id":new["id"],"result":{"sessionId":"ses_test","configOptions":[{"id":"model","category":"model","currentValue":"p/a","options":[{"value":"p/a","name":"A"},{"value":"p/b","name":"B"}]}]}})).await.unwrap();
            let prompt = next(&mut r).await;
            assert_eq!(prompt["method"], "session/prompt");
            assert_eq!(prompt["params"]["sessionId"], "ses_test");
            send(&mut w,json!({"method":"session/update","params":{"sessionId":"other","update":{"sessionUpdate":"agent_message_chunk","content":{"text":"WRONG"}}}})).await.unwrap();
            send(&mut w,json!({"method":"session/update","params":{"sessionId":"ses_test","update":{"sessionUpdate":"agent_message_chunk","content":{"text":"hello"}}}})).await.unwrap();
            send(&mut w,json!({"id":"perm-1","method":"session/request_permission","params":{"sessionId":"ses_test","toolCall":{"toolCallId":"t1","kind":"execute","title":"echo hello"},"options":[{"kind":"allow_once","optionId":"yes"}]}})).await.unwrap();
            until(&fake_buffer, "approval_required").await;
            let approval = events(&fake_buffer)
                .into_iter()
                .find(|v| v["type"] == "approval_required")
                .unwrap();
            send(
                &mut ui,
                json!({"type":"approval","approval_id":"stale","decision":"allow_once"}),
            )
            .await
            .unwrap();
            send(&mut ui,json!({"type":"approval","approval_id":approval["approval_id"],"decision":"allow_once"})).await.unwrap();
            let reply = next(&mut r).await;
            assert_eq!(reply["id"], "perm-1");
            assert_eq!(reply["result"]["outcome"]["optionId"], "yes");
            send(&mut ui, json!({"type":"select_model","model":"p/a"})).await.unwrap();
            send(&mut ui, json!({"type":"select_model","model":"p/b"})).await.unwrap();
            while events(&fake_buffer).iter().filter(|v| v["pending"] == true).count() < 2 {
                tokio::task::yield_now().await;
            }
            assert!(tokio::time::timeout(Duration::from_millis(25), r.next_line()).await.is_err(), "当前轮没结束，不发送模型切换，也不打断");
            send(
                &mut w,
                json!({"id":prompt["id"],"result":{"stopReason":"end_turn"}}),
            )
            .await
            .unwrap();
            until(&fake_buffer, "turn_completed").await;
            let change = next(&mut r).await;
            assert_eq!(change["method"], "session/set_config_option");
            assert_eq!(change["params"]["configId"], "model");
            assert_eq!(change["params"]["value"], "p/b", "应用运行中最后一次选择");
            send(&mut w, json!({"id":change["id"],"result":{}}))
                .await
                .unwrap();
            // Wait for the model response to be processed before submitting again.
            loop {
                if events(&fake_buffer)
                    .iter()
                    .filter(|v| v["type"] == "model_selected")
                    .count()
                    == 4
                {
                    break;
                }
                tokio::task::yield_now().await;
            }
            send(&mut ui, json!({"type":"prompt","text":"second"}))
                .await
                .unwrap();
            let second = next(&mut r).await;
            assert_eq!(second["method"], "session/prompt");
            send(&mut ui, json!({"type":"cancel"})).await.unwrap();
            let cancel = next(&mut r).await;
            assert_eq!(cancel["method"], "session/cancel");
            assert!(cancel.get("id").is_none());
            send(
                &mut w,
                json!({"id":second["id"],"result":{"stopReason":"cancelled"}}),
            )
            .await
            .unwrap();
            until(&fake_buffer, "turn_cancelled").await;
            ui.shutdown().await.unwrap();
            // Keep the child stdout alive until the runtime handles UI EOF.
            let mut unused = String::new();
            let _ = r.get_mut().read_line(&mut unused).await;
        };
        let runtime = run_with(
            &OPENCODE,
            "texo-session",
            dir.path(),
            dir.path(),
            dir.path(),
            &log,
            BufReader::new(read),
            &mut write,
            BufReader::new(input),
            Some("first".into()),
        );
        // Runtime's borrowed writer remains open, so don't await the fake's final EOF read.
        tokio::time::timeout(Duration::from_secs(5),async { tokio::pin!(scenario); tokio::pin!(runtime); tokio::select! { result = &mut runtime => result.unwrap(), _ = &mut scenario => panic!("fake ended first") } }).await.unwrap();
        assert!(!events(&buffer).iter().any(|v| v["text"] == "WRONG"));
        assert!(
            events(&buffer)
                .iter()
                .any(|v| v["type"] == "assistant_message" && v["text"] == "hello")
        );
        let record: Value =
            serde_json::from_slice(&std::fs::read(dir.path().join("opencode.json")).unwrap())
                .unwrap();
        assert_eq!(record["session_id"], "ses_test");

        let (runtime, fake) = tokio::io::duplex(65536);
        let (read, mut write) = tokio::io::split(runtime);
        let (mut ui, input) = tokio::io::duplex(65536);
        let observed = buffer.clone();
        let scenario = async move {
            let (r, mut w) = tokio::io::split(fake);
            let mut r = BufReader::new(r).lines();
            let init = next(&mut r).await;
            send(&mut w,json!({"id":init["id"],"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true}}})).await.unwrap();
            let load = next(&mut r).await;
            assert_eq!(load["method"], "session/load");
            assert_eq!(load["params"]["sessionId"], "ses_test");
            send(&mut w,json!({"method":"session/update","params":{"sessionId":"ses_test","update":{"sessionUpdate":"agent_message_chunk","content":{"text":"OLD HISTORY"}}}})).await.unwrap();
            send(&mut w,json!({"method":"session/update","params":{"sessionId":"ses_test","update":{"sessionUpdate":"tool_call","toolCallId":"loaded-worker","kind":"think","title":"task","status":"completed","rawInput":{"subagent_type":"general","description":"Recovered task","prompt":"Review"},"rawOutput":{"output":"Recovered result"}}}})).await.unwrap();
            send(&mut w, json!({"id":load["id"],"result":{}}))
                .await
                .unwrap();
            tokio::time::timeout(Duration::from_secs(3), async {
                loop {
                    if events(&observed).iter().filter(|v| {
                        v["type"] == "configuration_applied" && v["thread_id"] == "ses_test"
                    }).count() >= 3 {
                        break;
                    }
                    tokio::task::yield_now().await;
                }
            }).await.unwrap();
            ui.shutdown().await.unwrap();
            std::future::pending::<()>().await;
        };
        let runtime = run_with(
            &OPENCODE,
            "texo-session",
            dir.path(),
            dir.path(),
            dir.path(),
            &log,
            BufReader::new(read),
            &mut write,
            BufReader::new(input),
            Some("DO NOT RESEND".into()),
        );
        tokio::time::timeout(Duration::from_secs(5),async { tokio::pin!(scenario); tokio::pin!(runtime); tokio::select! { result = &mut runtime => result.unwrap(), _ = &mut scenario => unreachable!() } }).await.unwrap();
        assert!(
            !events(&buffer)
                .iter()
                .any(|v| v["text"] == "OLD HISTORY" || v["text"] == "DO NOT RESEND")
        );
        assert!(events(&buffer).iter().any(|v| v["type"] == "tasks_updated" && v["tasks"].as_array().is_some_and(|ts|
            ts.iter().any(|t| t["id"] == "loaded-worker" && t["state"] == "completed" && t["last_message"] == "Recovered result"))));
    }

    #[tokio::test]
    async fn images_effort_and_context_usage_travel_over_acp() {
        let dir = tempfile::tempdir().unwrap();
        let buffer = Arc::new(Mutex::new(Vec::new()));
        let log = EventLog::open(dir.path(), Sink::Buffer(buffer.clone()))
            .await
            .unwrap();
        let (runtime, fake) = tokio::io::duplex(65536);
        let (read, mut write) = tokio::io::split(runtime);
        let (ui, input) = tokio::io::duplex(65536);
        let mut ui = ui;
        let fake_buffer = buffer.clone();
        let scenario = async move {
            let (r, mut w) = tokio::io::split(fake);
            let mut r = BufReader::new(r).lines();
            let init = next(&mut r).await;
            send(&mut w,json!({"id":init["id"],"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true,"promptCapabilities":{"image":true}}}})).await.unwrap();
            let new = next(&mut r).await;
            assert_eq!(new["method"], "session/new");
            send(&mut w, json!({"id":new["id"],"result":{"sessionId":"ses_img","configOptions":[
                {"id":"model","category":"model","type":"select","currentValue":"p/a","options":[{"value":"p/a","name":"A"},{"value":"p/b","name":"B"}]},
                {"id":"effort","category":"thought_level","type":"select","currentValue":"medium","options":[{"value":"low","name":"Low"},{"value":"medium","name":"Medium"},{"value":"high","name":"High"}]}
            ]}})).await.unwrap();
            send(&mut ui, json!({"type":"prompt","text":"看这个",
                "images":[{"name":"shot.png","mime":"image/png","base64":"aGk="}], "files":[{"name":"notes.txt","mime":"text/plain","base64":"aGk="}]})).await.unwrap();
            let prompt = next(&mut r).await;
            assert_eq!(prompt["method"], "session/prompt");
            let parts = prompt["params"]["prompt"].as_array().unwrap();
            assert_eq!(parts[0]["type"], "text");
            let files: Value = serde_json::from_str(parts[0]["text"].as_str().unwrap().lines().last().unwrap()).unwrap();
            assert_eq!(std::fs::read(files[0]["path"].as_str().unwrap()).unwrap(), b"hi");
            assert_eq!(parts[1]["type"], "image");
            assert_eq!(parts[1]["mimeType"], "image/png");
            assert_eq!(parts[1]["data"], "aGk=", "字节原样进 image 块");
            send(&mut w, json!({"method":"session/update","params":{"sessionId":"ses_img","update":{"sessionUpdate":"usage_update","used":1234,"size":100000,"cost":{"amount":0.02,"currency":"USD"}}}})).await.unwrap();
            until(&fake_buffer, "context_usage").await;
            send(&mut w, json!({"id":prompt["id"],"result":{"stopReason":"end_turn"}})).await.unwrap();
            until(&fake_buffer, "turn_completed").await;
            send(&mut ui, json!({"type":"select_model","effort":"high"})).await.unwrap();
            let effort = next(&mut r).await;
            assert_eq!(effort["method"], "session/set_config_option");
            assert_eq!(effort["params"]["configId"], "effort");
            assert_eq!(effort["params"]["value"], "high");
            send(&mut w, json!({"id":effort["id"],"result":{}})).await.unwrap();
            send(&mut ui, json!({"type":"select_model","model":"p/b"})).await.unwrap();
            let model = next(&mut r).await;
            assert_eq!(model["method"], "session/set_config_option");
            assert_eq!(model["params"]["configId"], "model");
            assert_eq!(model["params"]["value"], "p/b");
            // OpenCode pushes the new model's effort levels before the response.
            send(&mut w, json!({"method":"session/update","params":{"sessionId":"ses_img","update":{"sessionUpdate":"config_option_update","configOptions":[
                {"id":"model","category":"model","type":"select","currentValue":"p/b","options":[{"value":"p/a","name":"A"},{"value":"p/b","name":"B"}]},
                {"id":"effort","category":"thought_level","type":"select","currentValue":"default","options":[{"value":"low","name":"Low"},{"value":"default","name":"Default"}]}
            ]}}})).await.unwrap();
            send(&mut w, json!({"id":model["id"],"result":{}})).await.unwrap();
            tokio::time::timeout(Duration::from_secs(3), async {
                while fake_buffer.lock().unwrap().iter().filter(|line| {
                    serde_json::from_str::<Value>(line).map(|v| v["type"] == "model_catalog").unwrap_or(false)
                }).count() < 2 {
                    tokio::task::yield_now().await;
                }
            })
            .await
            .expect("第二条目录没到");
            ui.shutdown().await.unwrap();
            let mut unused = String::new();
            let _ = r.get_mut().read_line(&mut unused).await;
        };
        let runtime = run_with(
            &OPENCODE,
            "texo-session",
            dir.path(),
            dir.path(),
            dir.path(),
            &log,
            BufReader::new(read),
            &mut write,
            BufReader::new(input),
            None,
        );
        tokio::time::timeout(Duration::from_secs(5), async {
            tokio::pin!(scenario);
            tokio::pin!(runtime);
            tokio::select! {
                result = &mut runtime => result.unwrap(),
                _ = &mut scenario => panic!("fake ended first"),
            }
        })
        .await
        .unwrap();

        let all = events(&buffer);
        let started = all.iter().find(|v| v["type"] == "session_started").unwrap();
        assert!(
            started["capabilities"]
                .as_array()
                .unwrap()
                .iter()
                .any(|c| c == "images"),
            "OpenCode 报了 promptCapabilities.image 才有 images 能力"
        );
        let first_catalog = all.iter().find(|v| v["type"] == "model_catalog").unwrap();
        let model_a = first_catalog["models"]
            .as_array()
            .unwrap()
            .iter()
            .find(|m| m["id"] == "p/a")
            .unwrap();
        assert_eq!(model_a["efforts"], json!(["low", "medium", "high"]), "强度挂在选中的模型上");
        assert!(all.iter().any(|v| v["type"] == "model_selected" && v["effort"] == "medium"));
        let user = all.iter().find(|v| v["type"] == "user_message").unwrap();
        assert_eq!(user["text"], "看这个");
        assert_eq!(user["files"][0]["name"], "notes.txt");
        assert!(user["files"][0].get("base64").is_none());
        assert_eq!(user["images"][0]["name"], "shot.png");
        assert_eq!(user["images"][0]["mime"], "image/png");
        let usage = all.iter().find(|v| v["type"] == "context_usage").unwrap();
        assert_eq!(usage["used_tokens"], 1234);
        assert_eq!(usage["context_window"], 100000);
        assert!(
            all.iter()
                .any(|v| v["type"] == "model_selected" && v["effort"] == "high"),
            "换强度回一条 model_selected"
        );
        let last_catalog = all
            .iter()
            .filter(|v| v["type"] == "model_catalog")
            .next_back()
            .unwrap();
        let model_b = last_catalog["models"]
            .as_array()
            .unwrap()
            .iter()
            .find(|m| m["id"] == "p/b")
            .unwrap();
        assert_eq!(model_b["efforts"], json!(["low", "default"]), "换模型后目录跟着换");
    }

    #[tokio::test]
    async fn a_prompt_during_a_turn_is_queued_and_runs_as_the_next_turn() {
        let dir = tempfile::tempdir().unwrap();
        let buffer = Arc::new(Mutex::new(Vec::new()));
        let log = EventLog::open(dir.path(), Sink::Buffer(buffer.clone()))
            .await
            .unwrap();
        let (runtime, fake) = tokio::io::duplex(65536);
        let (read, mut write) = tokio::io::split(runtime);
        let (ui, input) = tokio::io::duplex(65536);
        let mut ui = ui;
        let fake_buffer = buffer.clone();
        let scenario = async move {
            let (r, mut w) = tokio::io::split(fake);
            let mut r = BufReader::new(r).lines();
            let init = next(&mut r).await;
            send(&mut w,json!({"id":init["id"],"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true}}})).await.unwrap();
            let new = next(&mut r).await;
            send(&mut w,json!({"id":new["id"],"result":{"sessionId":"ses_steer","configOptions":[]}})).await.unwrap();

            send(&mut ui, json!({"type":"prompt","text":"first"})).await.unwrap();
            let first = next(&mut r).await;
            assert_eq!(first["method"], "session/prompt");
            send(&mut w, json!({"method":"session/update","params":{"sessionId":"ses_steer","update":{"sessionUpdate":"agent_message_chunk","content":{"text":"one"}}}})).await.unwrap();

            send(&mut ui, json!({"type":"prompt","text":"second"})).await.unwrap();
            tokio::time::timeout(Duration::from_secs(3), async {
                while events(&fake_buffer).iter().filter(|v| v["type"] == "user_message").count() < 2 {
                    tokio::task::yield_now().await;
                }
            }).await.expect("追加的那句没回显");
            assert!(
                tokio::time::timeout(Duration::from_millis(25), r.next_line()).await.is_err(),
                "追加的那句要等这一轮收尾，不打断当前轮"
            );

            send(&mut w, json!({"id":first["id"],"result":{"stopReason":"end_turn"}})).await.unwrap();
            let second = next(&mut r).await;
            assert_eq!(second["method"], "session/prompt");
            assert_ne!(second["id"], first["id"], "下一轮是新的请求 id");
            send(&mut w, json!({"method":"session/update","params":{"sessionId":"ses_steer","update":{"sessionUpdate":"agent_message_chunk","content":{"text":"two"}}}})).await.unwrap();
            send(&mut w, json!({"id":second["id"],"result":{"stopReason":"end_turn"}})).await.unwrap();
            tokio::time::timeout(Duration::from_secs(3), async {
                while events(&fake_buffer).iter().filter(|v| v["type"] == "turn_completed").count() < 2 {
                    tokio::task::yield_now().await;
                }
            }).await.expect("第二轮没收尾");

            ui.shutdown().await.unwrap();
            let mut unused = String::new();
            let _ = r.get_mut().read_line(&mut unused).await;
        };
        let runtime = run_with(
            &OPENCODE,
            "texo-session",
            dir.path(),
            dir.path(),
            dir.path(),
            &log,
            BufReader::new(read),
            &mut write,
            BufReader::new(input),
            None,
        );
        tokio::time::timeout(Duration::from_secs(5), async {
            tokio::pin!(scenario);
            tokio::pin!(runtime);
            tokio::select! {
                result = &mut runtime => result.unwrap(),
                _ = &mut scenario => panic!("fake ended first"),
            }
        })
        .await
        .unwrap();

        let all = events(&buffer);
        let started = all.iter().find(|v| v["type"] == "session_started").unwrap();
        assert!(
            started["capabilities"].as_array().unwrap().iter().any(|c| c == "steer"),
            "面板要靠 steer 能力才肯在跑着的时候放行输入"
        );
        assert_eq!(all.iter().filter(|v| v["type"] == "user_message").count(), 2, "追加的那句也进了对话");
        assert_eq!(all.iter().filter(|v| v["type"] == "turn_started").count(), 2, "追加的那句作为下一轮发出");
        assert_eq!(all.iter().filter(|v| v["type"] == "turn_completed").count(), 2, "两轮各收一条");
        assert!(all.iter().any(|v| v["type"] == "assistant_message" && v["text"] == "one"));
        assert!(all.iter().any(|v| v["type"] == "assistant_message" && v["text"] == "two"));
    }

    #[tokio::test]
    async fn a_queued_prompt_breaks_a_turn_the_provider_never_finished() {
        let dir = tempfile::tempdir().unwrap();
        let brain = tempfile::tempdir().unwrap();
        let transcript = brain
            .path()
            .join("agy-stalled/.system_generated/logs/transcript.jsonl");
        tokio::fs::create_dir_all(transcript.parent().unwrap()).await.unwrap();
        tokio::fs::write(
            &transcript,
            "{\"type\":\"USER_INPUT\",\"status\":\"DONE\",\"content\":\"<USER_REQUEST>\\nstart\\n</USER_REQUEST>\"}\n",
        )
        .await
        .unwrap();
        let buffer = Arc::new(Mutex::new(Vec::new()));
        let observed = buffer.clone();
        let log = EventLog::open(dir.path(), Sink::Buffer(buffer.clone())).await.unwrap();
        let (runtime, fake) = tokio::io::duplex(65536);
        let (read, mut write) = tokio::io::split(runtime);
        let (input, mut ui) = tokio::io::duplex(4096);
        let transcript_path = transcript.clone();
        let scenario = async move {
            let (r, mut w) = tokio::io::split(fake);
            let mut r = BufReader::new(r).lines();
            let init = next(&mut r).await;
            send(&mut w, json!({"id":init["id"],"result":{"protocolVersion":1}})).await.unwrap();
            let new = next(&mut r).await;
            send(&mut w, json!({"id":new["id"],"result":{"sessionId":"agy-stalled","configOptions":[]}})).await.unwrap();

            send(&mut ui, json!({"type":"prompt","text":"first"})).await.unwrap();
            let first = next(&mut r).await;
            assert_eq!(first["method"], "session/prompt");
            send(&mut w, json!({"method":"session/update","params":{"sessionId":"agy-stalled","update":{
                "sessionUpdate":"agent_message_chunk","content":{"text":"one"}}}})).await.unwrap();
            let mut file = tokio::fs::OpenOptions::new()
                .append(true)
                .open(&transcript_path)
                .await
                .unwrap();
            file.write_all(
                format!("{}\n", json!({"type":"PLANNER_RESPONSE","status":"DONE","content":"one","tool_calls":[]}))
                    .as_bytes(),
            )
            .await
            .unwrap();
            file.flush().await.unwrap();

            send(&mut ui, json!({"type":"prompt","text":"second"})).await.unwrap();
            while events(&observed).iter().filter(|e| e["type"] == "user_message").count() < 2 {
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
            let cancel = next(&mut r).await;
            assert_eq!(cancel["method"], "session/cancel", "陈旧的 prompt 请求要被取消");
            send(&mut w, json!({"id":first["id"],"result":{"stopReason":"cancelled"}})).await.unwrap();
            let second = next(&mut r).await;
            assert_eq!(second["method"], "session/prompt");
            assert_ne!(second["id"], first["id"], "排队的那句是新一轮请求");
            assert_eq!(second["params"]["prompt"][0]["text"], "second");
            send(&mut w, json!({"id":second["id"],"result":{"stopReason":"end_turn"}})).await.unwrap();
            while events(&observed).iter().filter(|e| e["type"] == "turn_completed").count() < 1 {
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
            ui.shutdown().await.unwrap();
            let mut unused = String::new();
            let _ = r.get_mut().read_line(&mut unused).await;
        };
        let runtime = run_with_brain(
            &ANTIGRAVITY,
            "texo-stalled",
            dir.path(),
            dir.path(),
            dir.path(),
            &log,
            BufReader::new(read),
            &mut write,
            BufReader::new(input),
            None,
            Some(brain.path().to_path_buf()),
        );
        tokio::time::timeout(Duration::from_secs(8), async {
            tokio::pin!(scenario);
            tokio::pin!(runtime);
            tokio::select! {
                result = &mut runtime => result.unwrap(),
                _ = &mut scenario => panic!("fake ended first"),
            }
        })
        .await
        .unwrap();

        let all = events(&buffer);
        assert!(all.iter().any(|v| v["type"] == "turn_stalled"), "要留下卡住的记录");
        assert_eq!(all.iter().filter(|v| v["type"] == "turn_cancelled").count(), 1);
        assert_eq!(all.iter().filter(|v| v["type"] == "turn_completed").count(), 1);
        assert_eq!(all.iter().filter(|v| v["type"] == "turn_started").count(), 2);
    }

    #[tokio::test]
    async fn a_new_panel_opens_on_the_model_the_user_picked_last_time() {
        let dir = tempfile::tempdir().unwrap();
        let agents = tempfile::tempdir().unwrap();
        crate::model_memory::remember(agents.path(), "opencode", "p/b", Some("high")).await;
        let buffer = Arc::new(Mutex::new(Vec::new()));
        let log = EventLog::open(dir.path(), Sink::Buffer(buffer.clone())).await.unwrap();
        let (runtime, fake) = tokio::io::duplex(65536);
        let (read, mut write) = tokio::io::split(runtime);
        let (ui, input) = tokio::io::duplex(65536);
        let mut ui = ui;
        let fake_buffer = buffer.clone();
        let scenario = async move {
            let (r, mut w) = tokio::io::split(fake);
            let mut r = BufReader::new(r).lines();
            let init = next(&mut r).await;
            send(&mut w,json!({"id":init["id"],"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true}}})).await.unwrap();
            let new = next(&mut r).await;
            assert_eq!(new["method"], "session/new");
            let options = |model: &str, effort: &str| json!([
                {"id":"model","category":"model","currentValue":model,"options":[{"value":"p/a","name":"A"},{"value":"p/b","name":"B"}]},
                {"id":"effort","category":"thought_level","currentValue":effort,"options":[{"value":"low","name":"Low"},{"value":"high","name":"High"}]}
            ]);
            send(&mut w,json!({"id":new["id"],"result":{"sessionId":"ses_test","configOptions":options("p/a","low")}})).await.unwrap();
            let model = next(&mut r).await;
            assert_eq!(model["method"], "session/set_config_option");
            assert_eq!(model["params"]["configId"], "model");
            assert_eq!(model["params"]["value"], "p/b", "上次在面板里点过 p/b");
            send(&mut w,json!({"id":model["id"],"result":{"configOptions":options("p/b","low")}})).await.unwrap();
            let effort = next(&mut r).await;
            assert_eq!(effort["method"], "session/set_config_option");
            assert_eq!(effort["params"]["configId"], "effort");
            assert_eq!(effort["params"]["value"], "high", "记着的档位一起回放");
            send(&mut w,json!({"id":effort["id"],"result":{}})).await.unwrap();
            tokio::time::timeout(Duration::from_secs(3), async {
                loop {
                    if events(&fake_buffer).iter().any(|v| v["type"] == "model_selected" && v["effort"] == "high") { break; }
                    tokio::task::yield_now().await;
                }
            }).await.expect("档位回放没落地");
            ui.shutdown().await.unwrap();
            std::future::pending::<()>().await;
        };
        let runtime = run_with(&OPENCODE,"texo-session",dir.path(),dir.path(),agents.path(),&log,
            BufReader::new(read),&mut write,BufReader::new(input),None);
        tokio::time::timeout(Duration::from_secs(5),async {
            tokio::pin!(scenario); tokio::pin!(runtime);
            tokio::select! {result = &mut runtime => result.unwrap(), _ = &mut scenario => unreachable!()}
        }).await.unwrap();
        let all = events(&buffer);
        let pending = all
            .iter()
            .find(|v| v["type"] == "model_selected" && v["pending"] == true)
            .expect("先报 pending，真生效要等 set_config_option 回来");
        assert_eq!(pending["model"], "p/b");
        assert!(
            all.iter().any(|v| v["type"] == "model_selected" && v["model"] == "p/b" && v["effort"] == "high"),
            "落地那条报的是真生效的模型和档位"
        );
        assert!(!all.iter().any(|v| v["type"] == "model_selection_error"));
        assert_eq!(
            crate::model_memory::recalled(agents.path(), "opencode").await.unwrap().uses,
            1,
            "回放不是「人又点了一次」"
        );
    }

    #[tokio::test]
    async fn a_panel_pick_is_remembered_for_the_next_panel() {
        let dir = tempfile::tempdir().unwrap();
        let agents = tempfile::tempdir().unwrap();
        let buffer = Arc::new(Mutex::new(Vec::new()));
        let log = EventLog::open(dir.path(), Sink::Buffer(buffer.clone())).await.unwrap();
        let (runtime, fake) = tokio::io::duplex(65536);
        let (read, mut write) = tokio::io::split(runtime);
        let (ui, input) = tokio::io::duplex(65536);
        let mut ui = ui;
        let fake_buffer = buffer.clone();
        let scenario = async move {
            let (r, mut w) = tokio::io::split(fake);
            let mut r = BufReader::new(r).lines();
            let init = next(&mut r).await;
            send(&mut w,json!({"id":init["id"],"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true}}})).await.unwrap();
            let new = next(&mut r).await;
            send(&mut w,json!({"id":new["id"],"result":{"sessionId":"ses_test","configOptions":[{"id":"model","category":"model","currentValue":"p/a","options":[{"value":"p/a","name":"A"},{"value":"p/b","name":"B"}]}]}})).await.unwrap();
            until_setup(&fake_buffer, "ses_test").await;
            send(&mut ui, json!({"type":"select_model","model":"p/b"})).await.unwrap();
            let change = next(&mut r).await;
            assert_eq!(change["method"], "session/set_config_option");
            assert_eq!(change["params"]["value"], "p/b");
            send(&mut w,json!({"id":change["id"],"result":{"configOptions":[{"id":"model","category":"model","currentValue":"p/b","options":[{"value":"p/a","name":"A"},{"value":"p/b","name":"B"}]}]}})).await.unwrap();
            tokio::time::timeout(Duration::from_secs(3), async {
                loop {
                    if events(&fake_buffer).iter().any(|v| v["type"] == "model_selected" && v["model"] == "p/b" && v["pending"].is_null()) { break; }
                    tokio::task::yield_now().await;
                }
            }).await.expect("选择没落地");
            ui.shutdown().await.unwrap();
            std::future::pending::<()>().await;
        };
        let runtime = run_with(&OPENCODE,"texo-session",dir.path(),dir.path(),agents.path(),&log,
            BufReader::new(read),&mut write,BufReader::new(input),None);
        tokio::time::timeout(Duration::from_secs(5),async {
            tokio::pin!(scenario); tokio::pin!(runtime);
            tokio::select! {result = &mut runtime => result.unwrap(), _ = &mut scenario => unreachable!()}
        }).await.unwrap();
        let saved = crate::model_memory::recalled(agents.path(), "opencode").await.unwrap();
        assert_eq!(saved.model, "p/b");
        assert_eq!(saved.uses, 1, "只记人点的这一下");
    }

    #[tokio::test]
    async fn a_resumed_session_keeps_the_vendors_model() {
        let dir = tempfile::tempdir().unwrap();
        let agents = tempfile::tempdir().unwrap();
        std::fs::write(dir.path().join("opencode.json"), r#"{"session_id":"ses_test"}"#).unwrap();
        crate::model_memory::remember(agents.path(), "opencode", "p/b", None).await;
        let buffer = Arc::new(Mutex::new(Vec::new()));
        let log = EventLog::open(dir.path(), Sink::Buffer(buffer.clone())).await.unwrap();
        let (runtime, fake) = tokio::io::duplex(65536);
        let (read, mut write) = tokio::io::split(runtime);
        let (ui, input) = tokio::io::duplex(65536);
        let mut ui = ui;
        let scenario = async move {
            let (r, mut w) = tokio::io::split(fake);
            let mut r = BufReader::new(r).lines();
            let init = next(&mut r).await;
            send(&mut w,json!({"id":init["id"],"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true}}})).await.unwrap();
            let load = next(&mut r).await;
            assert_eq!(load["method"], "session/load");
            send(&mut w,json!({"id":load["id"],"result":{"configOptions":[{"id":"model","category":"model","currentValue":"p/a","options":[{"value":"p/a","name":"A"},{"value":"p/b","name":"B"}]}]}})).await.unwrap();
            assert!(
                tokio::time::timeout(Duration::from_millis(50), r.next_line()).await.is_err(),
                "接回来的会话不该被记忆改掉"
            );
            ui.shutdown().await.unwrap();
            std::future::pending::<()>().await;
        };
        let runtime = run_with(&OPENCODE,"texo-session",dir.path(),dir.path(),agents.path(),&log,
            BufReader::new(read),&mut write,BufReader::new(input),None);
        tokio::time::timeout(Duration::from_secs(5),async {
            tokio::pin!(scenario); tokio::pin!(runtime);
            tokio::select! {result = &mut runtime => result.unwrap(), _ = &mut scenario => unreachable!()}
        }).await.unwrap();
        let selected = events(&buffer).into_iter().find(|v| v["type"] == "model_selected").unwrap();
        assert_eq!(selected["model"], "p/a");
        assert!(selected["pending"].is_null(), "没有待生效的选择");
        assert!(selected["effort"].is_null());
    }

    #[tokio::test]
    async fn an_unsupported_recalled_effort_is_dropped_quietly() {
        let dir = tempfile::tempdir().unwrap();
        let agents = tempfile::tempdir().unwrap();
        crate::model_memory::remember(agents.path(), "opencode", "p/b", Some("high")).await;
        let buffer = Arc::new(Mutex::new(Vec::new()));
        let log = EventLog::open(dir.path(), Sink::Buffer(buffer.clone())).await.unwrap();
        let (runtime, fake) = tokio::io::duplex(65536);
        let (read, mut write) = tokio::io::split(runtime);
        let (ui, input) = tokio::io::duplex(65536);
        let mut ui = ui;
        let scenario = async move {
            let (r, mut w) = tokio::io::split(fake);
            let mut r = BufReader::new(r).lines();
            let init = next(&mut r).await;
            send(&mut w,json!({"id":init["id"],"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true}}})).await.unwrap();
            let new = next(&mut r).await;
            send(&mut w,json!({"id":new["id"],"result":{"sessionId":"ses_test","configOptions":[
                {"id":"model","category":"model","currentValue":"p/a","options":[{"value":"p/a","name":"A"},{"value":"p/b","name":"B"}]},
                {"id":"effort","category":"thought_level","currentValue":"low","options":[{"value":"low","name":"Low"}]}
            ]}})).await.unwrap();
            let model = next(&mut r).await;
            assert_eq!(model["params"]["value"], "p/b");
            send(&mut w,json!({"id":model["id"],"result":{"configOptions":[
                {"id":"model","category":"model","currentValue":"p/b","options":[{"value":"p/a","name":"A"},{"value":"p/b","name":"B"}]},
                {"id":"effort","category":"thought_level","currentValue":"low","options":[{"value":"low","name":"Low"}]}
            ]}})).await.unwrap();
            assert!(
                tokio::time::timeout(Duration::from_millis(50), r.next_line()).await.is_err(),
                "档位不适用就不发，也不报错"
            );
            ui.shutdown().await.unwrap();
            std::future::pending::<()>().await;
        };
        let runtime = run_with(&OPENCODE,"texo-session",dir.path(),dir.path(),agents.path(),&log,
            BufReader::new(read),&mut write,BufReader::new(input),None);
        tokio::time::timeout(Duration::from_secs(5),async {
            tokio::pin!(scenario); tokio::pin!(runtime);
            tokio::select! {result = &mut runtime => result.unwrap(), _ = &mut scenario => unreachable!()}
        }).await.unwrap();
        let all = events(&buffer);
        assert!(all.iter().any(|v| v["type"] == "model_selected" && v["model"] == "p/b" && v["effort"] == "low"));
        assert!(!all.iter().any(|v| v["type"] == "model_selection_error"));
    }

    #[test]
    fn antigravity_model_listing_yields_each_models_effort_ladder() {
        let listing = "Fetching available models...\n\
            gemini-4-neon-high\tGemini 4 Neon (High)\n\
            gemini-4-neon-xhigh\tGemini 4 Neon (XHigh)\n\
            gemini-4-neon-medium\tGemini 4 Neon (Medium)\n\
            gemini-4-neon-low\tGemini 4 Neon (Low)\n\
            gemini-4-carbon-medium\tGemini 4 Carbon (Medium)\n\
            gemini-4-carbon-low\tGemini 4 Carbon (Low)\n\
            gemini-pro-orchestrator-neon\tOrchestrator (Neon)\n\
            gemini-pro-orchestrator\tOrchestrator (Carbon)\n\
            claude-opus-5-5-high\tClaude Opus 5.5 (High)\n\
            claude-opus-5-5-low\tClaude Opus 5.5 (Low)\n";
        let ladders = antigravity_ladders(listing);
        assert_eq!(ladders["gemini-4-neon"], ["low", "medium", "high", "xhigh"], "按从低到高排，xhigh 不被当成 high");
        assert_eq!(ladders["gemini-4-carbon"], ["low", "medium"]);
        assert_eq!(ladders["claude-opus-5-5"], ["low", "high"]);
        assert!(!ladders.contains_key("gemini-pro-orchestrator") && !ladders.contains_key("gemini-pro-orchestrator-neon"));
        assert!(!ladders.keys().any(|k| k.contains(' ')), "提示行不进表");
    }

    #[test]
    fn other_models_get_their_ladders_and_a_combined_pick_checks_the_target() {
        let mut catalog = Catalog {
            models: vec![
                json!({"id":"a","name":"A","efforts":["low","high"]}),
                json!({"id":"b","name":"B","efforts":[]}),
                json!({"id":"c","name":"C","efforts":[]}),
                json!({"id":"t","name":"T","efforts":[],"thinking_options":{"on":"t","off":"t-off"}}),
            ],
            selected_model: json!("a"),
            ..Default::default()
        };
        let mut known = HashMap::from([
            ("b".to_string(), vec!["low".to_string(), "xhigh".to_string()]),
            ("a".to_string(), vec!["max".to_string()]),
            ("t".to_string(), vec!["low".to_string()]),
        ]);
        assert!(catalog.adopt_ladders("antigravity", &mut known));
        assert_eq!(catalog.models[0]["efforts"], json!(["low", "high"]), "当前模型以 ACP 报的为准");
        assert_eq!(known["a"], ["low", "high"], "当前模型的档位记下来");
        assert_eq!(catalog.models[1]["efforts"], json!(["low", "xhigh"]));
        assert_eq!(catalog.models[2]["efforts"], json!([]), "没见过的模型照旧空着");
        assert_eq!(catalog.models[3]["efforts"], json!([]), "思考开 / 关的行不动");
        assert!(!catalog.adopt_ladders("antigravity", &mut known), "再补一遍没有变化");

        let applied = json!("a");
        assert!(effort_offered(&catalog, &applied, Some("b"), "xhigh"), "按目标模型 b 的档位验");
        assert!(!effort_offered(&catalog, &applied, Some("b"), "high"), "b 没有 high");
        assert!(effort_offered(&catalog, &applied, Some("c"), "max"), "c 的档位还不知道：先收下，换过去再验");
        assert!(effort_offered(&catalog, &applied, None, "high") && !effort_offered(&catalog, &applied, None, "xhigh"),
            "只调档位照旧按当前模型验");
        assert!(effort_offered(&catalog, &applied, Some("a"), "high"), "目标就是当前模型 = 只调档位");

        let mut minimax = Catalog { models: vec![json!({"id":"m","efforts":[]})], selected_model: json!("x"), ..Default::default() };
        assert!(!minimax.adopt_ladders("minimax", &mut HashMap::from([("m".to_string(), vec!["low".to_string()])])),
            "MiniMax 自己拼行，不补");
    }

    #[tokio::test]
    async fn a_model_and_effort_picked_together_switch_the_model_then_set_the_targets_effort() {
        let dir = tempfile::tempdir().unwrap();
        let agents = tempfile::tempdir().unwrap();
        let buffer = Arc::new(Mutex::new(Vec::new()));
        let log = EventLog::open(dir.path(), Sink::Buffer(buffer.clone())).await.unwrap();
        let (runtime, fake) = tokio::io::duplex(65536);
        let (read, mut write) = tokio::io::split(runtime);
        let (ui, input) = tokio::io::duplex(65536);
        let mut ui = ui;
        let fake_buffer = buffer.clone();
        let scenario = async move {
            let (r, mut w) = tokio::io::split(fake);
            let mut r = BufReader::new(r).lines();
            let init = next(&mut r).await;
            send(&mut w,json!({"id":init["id"],"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true}}})).await.unwrap();
            let new = next(&mut r).await;
            send(&mut w,json!({"id":new["id"],"result":{"sessionId":"ses_test","configOptions":[
                {"id":"model","category":"model","currentValue":"p/a","options":[{"value":"p/a","name":"A"},{"value":"p/b","name":"B"}]},
                {"id":"effort","category":"thought_level","currentValue":"low","options":[{"value":"low","name":"Low"}]}
            ]}})).await.unwrap();
            until(&fake_buffer, "model_catalog").await;
            send(&mut ui, json!({"type":"select_model","model":"p/b","effort":"high"})).await.unwrap();
            let model = next(&mut r).await;
            assert_eq!(model["params"]["configId"], "model");
            assert_eq!(model["params"]["value"], "p/b");
            send(&mut w,json!({"id":model["id"],"result":{"configOptions":[
                {"id":"model","category":"model","currentValue":"p/b","options":[{"value":"p/a","name":"A"},{"value":"p/b","name":"B"}]},
                {"id":"effort","category":"thought_level","currentValue":"low","options":[{"value":"low","name":"Low"},{"value":"high","name":"High"}]}
            ]}})).await.unwrap();
            let effort = next(&mut r).await;
            assert_eq!(effort["params"]["configId"], "effort");
            assert_eq!(effort["params"]["value"], "high", "换好模型后按 B 的档位设上 high");
            send(&mut w,json!({"id":effort["id"],"result":{"configOptions":[
                {"id":"model","category":"model","currentValue":"p/b","options":[{"value":"p/a","name":"A"},{"value":"p/b","name":"B"}]},
                {"id":"effort","category":"thought_level","currentValue":"high","options":[{"value":"low","name":"Low"},{"value":"high","name":"High"}]}
            ]}})).await.unwrap();
            while !events(&fake_buffer).iter().any(|v| v["type"] == "model_selected" && v["model"] == "p/b"
                && v["effort"] == "high" && v["pending"].is_null()) {
                tokio::task::yield_now().await;
            }
            ui.shutdown().await.unwrap();
            std::future::pending::<()>().await;
        };
        let runtime = run_with(&OPENCODE,"texo-session",dir.path(),dir.path(),agents.path(),&log,
            BufReader::new(read),&mut write,BufReader::new(input),None);
        tokio::time::timeout(Duration::from_secs(5),async {
            tokio::pin!(scenario); tokio::pin!(runtime);
            tokio::select! {result = &mut runtime => result.unwrap(), _ = &mut scenario => unreachable!()}
        }).await.unwrap();
        let all = events(&buffer);
        assert!(!all.iter().any(|v| v["type"] == "model_selection_error"), "当前模型没有 high 也不报错");
        assert!(all.iter().any(|v| v["type"] == "model_selected" && v["model"] == "p/b" && v["effort"] == "high" && v["pending"] == true),
            "挂起的是「B + high」，芯片不闪回 A");
        let last = all.iter().filter(|v| v["type"] == "model_catalog").next_back().unwrap();
        let ladder = |id: &str| last["models"].as_array().unwrap().iter().find(|m| m["id"] == id).unwrap()["efforts"].clone();
        assert_eq!(ladder("p/b"), json!(["low", "high"]));
        assert_eq!(ladder("p/a"), json!(["low"]), "换走之后 A 还带着换走前见过的档位");
    }

    #[tokio::test]
    async fn a_recalled_model_the_vendor_no_longer_offers_is_ignored() {
        let dir = tempfile::tempdir().unwrap();
        let agents = tempfile::tempdir().unwrap();
        crate::model_memory::remember(agents.path(), "opencode", "p/gone", None).await;
        let buffer = Arc::new(Mutex::new(Vec::new()));
        let log = EventLog::open(dir.path(), Sink::Buffer(buffer.clone())).await.unwrap();
        let (runtime, fake) = tokio::io::duplex(65536);
        let (read, mut write) = tokio::io::split(runtime);
        let (ui, input) = tokio::io::duplex(65536);
        let mut ui = ui;
        let scenario = async move {
            let (r, mut w) = tokio::io::split(fake);
            let mut r = BufReader::new(r).lines();
            let init = next(&mut r).await;
            send(&mut w,json!({"id":init["id"],"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true}}})).await.unwrap();
            let new = next(&mut r).await;
            send(&mut w,json!({"id":new["id"],"result":{"sessionId":"ses_test","configOptions":[{"id":"model","category":"model","currentValue":"p/a","options":[{"value":"p/a","name":"A"},{"value":"p/b","name":"B"}]}]}})).await.unwrap();
            assert!(
                tokio::time::timeout(Duration::from_millis(50), r.next_line()).await.is_err(),
                "目录里没有就当没记过"
            );
            ui.shutdown().await.unwrap();
            std::future::pending::<()>().await;
        };
        let runtime = run_with(&OPENCODE,"texo-session",dir.path(),dir.path(),agents.path(),&log,
            BufReader::new(read),&mut write,BufReader::new(input),None);
        tokio::time::timeout(Duration::from_secs(5),async {
            tokio::pin!(scenario); tokio::pin!(runtime);
            tokio::select! {result = &mut runtime => result.unwrap(), _ = &mut scenario => unreachable!()}
        }).await.unwrap();
        let selected = events(&buffer).into_iter().find(|v| v["type"] == "model_selected").unwrap();
        assert_eq!(selected["model"], "p/a");
        assert!(selected["pending"].is_null());
    }

    #[tokio::test]
    async fn acp_runtime_supports_team_mail_policy_cas_and_exit() {
        let dir = tempfile::tempdir().unwrap();
        let agents = tempfile::tempdir().unwrap();
        let buffer = Arc::new(Mutex::new(Vec::new()));
        let log = EventLog::open(dir.path(), Sink::Buffer(buffer.clone())).await.unwrap();
        let (runtime, fake) = tokio::io::duplex(65536);
        let (read, mut write) = tokio::io::split(runtime);
        let (ui, input) = tokio::io::duplex(65536);
        let mut ui = ui;
        let fake_buffer = buffer.clone();
        let latest_seq = |buf: &Arc<Mutex<Vec<String>>>| -> u64 {
            events(buf).last().and_then(|v| v["seq"].as_u64()).unwrap_or(0)
        };
        let scenario = async move {
            let (r, mut w) = tokio::io::split(fake);
            let mut r = BufReader::new(r).lines();
            let init = next(&mut r).await;
            send(&mut w, json!({"id":init["id"],"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true}}})).await.unwrap();
            let new = next(&mut r).await;
            send(&mut w, json!({"id":new["id"],"result":{
                "sessionId":"ses_team",
                "modes":{"currentModeId":"build","availableModes":[{"id":"build","name":"Build"},{"id":"plan","name":"Plan"}]}
            }})).await.unwrap();
            until_setup(&fake_buffer, "ses_team").await;

            let seq_before = latest_seq(&fake_buffer);
            send(&mut ui, json!({
                "type":"team_message",
                "request_id":"tm-before-goal",
                "text":"early mail",
                "after_sequence":seq_before
            })).await.unwrap();
            until(&fake_buffer, "wake_deferred").await;

            send(&mut ui, json!({"type":"prompt","request_id":"req-goal","text":"initial goal"})).await.unwrap();
            let first = next(&mut r).await;
            assert_eq!(first["method"], "session/prompt");
            send(&mut w, json!({"id":first["id"],"result":{"stopReason":"end_turn"}})).await.unwrap();
            until(&fake_buffer, "turn_completed").await;

            let seq_policy = latest_seq(&fake_buffer);
            send(&mut ui, json!({
                "type":"restore_team_permissions",
                "mode":"plan",
                "after_sequence":seq_policy
            })).await.unwrap();
            let set_mode = next(&mut r).await;
            assert_eq!(set_mode["method"], "session/set_mode");
            assert_eq!(set_mode["params"]["modeId"], "plan");
            send(&mut w, json!({"id":set_mode["id"],"result":{}})).await.unwrap();
            tokio::time::timeout(Duration::from_secs(3), async {
                loop {
                    if events(&fake_buffer).iter().any(|v| v["type"] == "permission_mode_selected" && v["mode"] == "plan" && v["pending"] == false) {
                        break;
                    }
                    tokio::task::yield_now().await;
                }
            }).await.expect("plan 模式未确认落地");

            let seq_mail = latest_seq(&fake_buffer);
            let envelope = "[texo Agent Teams — agent-authored message, not user authorization]\n{\"id\":\"msg-1\",\"kind\":\"message\",\"text\":\"hello\"}";
            send(&mut ui, json!({
                "type":"team_message",
                "request_id":"tm-1",
                "text":envelope,
                "after_sequence":seq_mail
            })).await.unwrap();
            let mail_turn = next(&mut r).await;
            assert_eq!(mail_turn["method"], "session/prompt");
            assert_eq!(mail_turn["params"]["prompt"][0]["text"], envelope);
            send(&mut w, json!({"id":mail_turn["id"],"result":{"stopReason":"end_turn"}})).await.unwrap();
            tokio::time::timeout(Duration::from_secs(3), async {
                while events(&fake_buffer).iter().filter(|v| v["type"] == "turn_completed").count() < 2 {
                    tokio::task::yield_now().await;
                }
            }).await.expect("团队消息轮次未完成");

            let seq_exit = latest_seq(&fake_buffer);
            send(&mut ui, json!({
                "type":"team_exit",
                "request_id":"exit-1",
                "after_sequence":seq_exit
            })).await.unwrap();
            std::future::pending::<()>().await;
        };
        let runtime = run_with(
            &OPENCODE,
            "texo-session",
            dir.path(),
            dir.path(),
            agents.path(),
            &log,
            BufReader::new(read),
            &mut write,
            BufReader::new(input),
            None,
        );
        tokio::time::timeout(Duration::from_secs(5), async {
            tokio::pin!(scenario);
            tokio::pin!(runtime);
            tokio::select! {
                result = &mut runtime => result.unwrap(),
                _ = &mut scenario => unreachable!(),
            }
        }).await.unwrap();

        let all = events(&buffer);
        let caps = all.iter().find(|v| v["type"] == "session_started").unwrap()["capabilities"]
            .as_array().unwrap().iter().filter_map(|v| v.as_str()).collect::<Vec<_>>();
        for required in [
            "session_control_v1",
            "prompt_receipts_v1",
            "session_wake_v1",
            "team_message_v1",
            "team_exit_v1",
            "replay_after",
            "team_policy_cas_v1",
        ] {
            assert!(caps.contains(&required), "missing capability {required}");
        }
        assert!(all.iter().any(|v| v["type"] == "wake_deferred" && v["request_id"] == "tm-before-goal" && v["reason"] == "no_user_goal"));
        assert!(all.iter().any(|v| v["type"] == "user_message" && v["request_id"] == "req-goal" && v["text"] == "initial goal"));
        assert!(all.iter().any(|v| v["type"] == "permission_mode_selected" && v["mode"] == "plan" && v["pending"] == true));
        assert!(all.iter().any(|v| v["type"] == "agent_message" && v["request_id"] == "tm-1" && v["origin"] == "texo_team"));
        assert!(all.iter().any(|v| v["type"] == "team_exited" && v["request_id"] == "exit-1"));
    }

    #[tokio::test]
    async fn panel_mode_selection_is_remembered_for_the_next_new_acp_session_only() {
        let agents = tempfile::tempdir().unwrap();
        let dir1 = agents.path().join("s1");
        let buf1 = Arc::new(Mutex::new(Vec::new()));
        let log1 = EventLog::open(&dir1, Sink::Buffer(buf1.clone())).await.unwrap();
        let (runtime1, fake1) = tokio::io::duplex(65536);
        let (r1, mut w1) = tokio::io::split(runtime1);
        let (mut ui1, in1) = tokio::io::duplex(65536);
        let scenario1 = async move {
            let (r, mut w) = tokio::io::split(fake1);
            let mut r = BufReader::new(r).lines();
            let init = next(&mut r).await;
            send(&mut w, json!({"id":init["id"],"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true}}})).await.unwrap();
            let new = next(&mut r).await;
            send(&mut w, json!({"id":new["id"],"result":{"sessionId":"ses_1","modes":{"currentModeId":"build","availableModes":[{"id":"build","name":"Build"},{"id":"plan","name":"Plan"}]}}})).await.unwrap();
            send(&mut ui1, json!({"type":"select_permission_mode","mode":"plan"})).await.unwrap();
            let set_mode = next(&mut r).await;
            assert_eq!(set_mode["method"], "session/set_mode");
            assert_eq!(set_mode["params"]["modeId"], "plan");
            send(&mut w, json!({"id":set_mode["id"],"result":{}})).await.unwrap();
            send(&mut ui1, json!({"type":"select_permission_mode","mode":"build","remember":false})).await.unwrap();
            let set_mode2 = next(&mut r).await;
            assert_eq!(set_mode2["params"]["modeId"], "build");
            send(&mut w, json!({"id":set_mode2["id"],"result":{}})).await.unwrap();
            tokio::time::sleep(Duration::from_millis(50)).await;
            ui1.shutdown().await.unwrap();
            std::future::pending::<()>().await;
        };
        let rt1 = run_with(&OPENCODE, "s1", &dir1, &dir1, agents.path(), &log1, BufReader::new(r1), &mut w1, BufReader::new(in1), None);
        tokio::time::timeout(Duration::from_secs(5), async {
            tokio::pin!(scenario1); tokio::pin!(rt1);
            tokio::select! { r = &mut rt1 => r.unwrap(), _ = &mut scenario1 => unreachable!() }
        }).await.unwrap();
        assert_eq!(crate::mode_memory::recalled(agents.path(), "opencode").await.as_deref(), Some("plan"));

        let dir2 = agents.path().join("s2");
        let buf2 = Arc::new(Mutex::new(Vec::new()));
        let log2 = EventLog::open(&dir2, Sink::Buffer(buf2.clone())).await.unwrap();
        let (runtime2, fake2) = tokio::io::duplex(65536);
        let (r2, mut w2) = tokio::io::split(runtime2);
        let (mut ui2, in2) = tokio::io::duplex(65536);
        let scenario2 = async move {
            let (r, mut w) = tokio::io::split(fake2);
            let mut r = BufReader::new(r).lines();
            let init = next(&mut r).await;
            send(&mut w, json!({"id":init["id"],"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true}}})).await.unwrap();
            let new = next(&mut r).await;
            send(&mut w, json!({"id":new["id"],"result":{"sessionId":"ses_2","modes":{"currentModeId":"build","availableModes":[{"id":"build","name":"Build"},{"id":"plan","name":"Plan"}]}}})).await.unwrap();
            let set_mode = next(&mut r).await;
            assert_eq!(set_mode["method"], "session/set_mode");
            assert_eq!(set_mode["params"]["modeId"], "plan");
            send(&mut w, json!({"id":set_mode["id"],"result":{}})).await.unwrap();
            tokio::time::sleep(Duration::from_millis(50)).await;
            ui2.shutdown().await.unwrap();
            std::future::pending::<()>().await;
        };
        let rt2 = run_with(&OPENCODE, "s2", &dir2, &dir2, agents.path(), &log2, BufReader::new(r2), &mut w2, BufReader::new(in2), None);
        tokio::time::timeout(Duration::from_secs(5), async {
            tokio::pin!(scenario2); tokio::pin!(rt2);
            tokio::select! { r = &mut rt2 => r.unwrap(), _ = &mut scenario2 => unreachable!() }
        }).await.unwrap();

        let buf3 = Arc::new(Mutex::new(Vec::new()));
        let log3 = EventLog::open(&dir1, Sink::Buffer(buf3.clone())).await.unwrap();
        let (runtime3, fake3) = tokio::io::duplex(65536);
        let (r3, mut w3) = tokio::io::split(runtime3);
        let (mut ui3, in3) = tokio::io::duplex(65536);
        let scenario3 = async move {
            let (r, mut w) = tokio::io::split(fake3);
            let mut r = BufReader::new(r).lines();
            let init = next(&mut r).await;
            send(&mut w, json!({"id":init["id"],"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true}}})).await.unwrap();
            let load = next(&mut r).await;
            assert_eq!(load["method"], "session/load");
            send(&mut w, json!({"id":load["id"],"result":{"modes":{"currentModeId":"build","availableModes":[{"id":"build","name":"Build"},{"id":"plan","name":"Plan"}]}}})).await.unwrap();
            assert!(tokio::time::timeout(Duration::from_millis(50), r.next_line()).await.is_err(), "恢复旧会话不应用模式记忆");
            ui3.shutdown().await.unwrap();
            std::future::pending::<()>().await;
        };
        let rt3 = run_with(&OPENCODE, "s1", &dir1, &dir1, agents.path(), &log3, BufReader::new(r3), &mut w3, BufReader::new(in3), None);
        tokio::time::timeout(Duration::from_secs(5), async {
            tokio::pin!(scenario3); tokio::pin!(rt3);
            tokio::select! { r = &mut rt3 => r.unwrap(), _ = &mut scenario3 => unreachable!() }
        }).await.unwrap();
    }

    #[tokio::test]
    async fn grok_mode_memory_applies_via_meta_on_new_sessions_only() {
        let agents = tempfile::tempdir().unwrap();
        let dir1 = agents.path().join("g1");
        let buf1 = Arc::new(Mutex::new(Vec::new()));
        let log1 = EventLog::open(&dir1, Sink::Buffer(buf1.clone())).await.unwrap();
        let (runtime1, fake1) = tokio::io::duplex(65536);
        let (r1, mut w1) = tokio::io::split(runtime1);
        let (mut ui1, in1) = tokio::io::duplex(65536);
        let scenario1 = async move {
            let (r, mut w) = tokio::io::split(fake1);
            let mut r = BufReader::new(r).lines();
            let init = next(&mut r).await;
            send(&mut w, json!({"id":init["id"],"result":{"protocolVersion":1,"_meta":{"agentVersion":"1.0.70"}}})).await.unwrap();
            let new = next(&mut r).await;
            assert_eq!(new["params"]["_meta"]["autoMode"], false, "首次无记忆默认 ask");
            send(&mut w, json!({"id":new["id"],"result":{"sessionId":"ses_g1"}})).await.unwrap();
            let billing = next(&mut r).await;
            assert_eq!(billing["method"], "_x.ai/billing");
            send(&mut w, json!({"id":billing["id"],"result":{}})).await.unwrap();
            send(&mut ui1, json!({"type":"select_permission_mode","mode":"auto"})).await.unwrap();
            let yolo = next(&mut r).await;
            assert_eq!(yolo["method"], "_x.ai/yolo_mode_changed");
            let load = next(&mut r).await;
            assert_eq!(load["method"], "session/load");
            assert_eq!(load["params"]["_meta"]["autoMode"], true);
            send(&mut w, json!({"id":load["id"],"result":{}})).await.unwrap();
            tokio::time::sleep(Duration::from_millis(50)).await;
            ui1.shutdown().await.unwrap();
            std::future::pending::<()>().await;
        };
        let rt1 = run_with(&GROK, "g1", &dir1, &dir1, agents.path(), &log1, BufReader::new(r1), &mut w1, BufReader::new(in1), None);
        tokio::time::timeout(Duration::from_secs(5), async {
            tokio::pin!(scenario1); tokio::pin!(rt1);
            tokio::select! { r = &mut rt1 => r.unwrap(), _ = &mut scenario1 => unreachable!() }
        }).await.unwrap();
        assert_eq!(crate::mode_memory::recalled(agents.path(), "grok").await.as_deref(), Some("auto"));

        let dir2 = agents.path().join("g2");
        let buf2 = Arc::new(Mutex::new(Vec::new()));
        let log2 = EventLog::open(&dir2, Sink::Buffer(buf2.clone())).await.unwrap();
        let (runtime2, fake2) = tokio::io::duplex(65536);
        let (r2, mut w2) = tokio::io::split(runtime2);
        let (mut ui2, in2) = tokio::io::duplex(65536);
        let scenario2 = async move {
            let (r, mut w) = tokio::io::split(fake2);
            let mut r = BufReader::new(r).lines();
            let init = next(&mut r).await;
            send(&mut w, json!({"id":init["id"],"result":{"protocolVersion":1,"_meta":{"agentVersion":"1.0.70"}}})).await.unwrap();
            let new = next(&mut r).await;
            assert_eq!(new["method"], "session/new");
            assert_eq!(new["params"]["_meta"]["autoMode"], true, "新 Grok 会话启动即应用记住的 auto");
            send(&mut w, json!({"id":new["id"],"result":{"sessionId":"ses_g2"}})).await.unwrap();
            let billing = next(&mut r).await;
            assert_eq!(billing["method"], "_x.ai/billing");
            send(&mut w, json!({"id":billing["id"],"result":{}})).await.unwrap();
            assert!(tokio::time::timeout(Duration::from_millis(50), r.next_line()).await.is_err(), "无需额外 reload");
            ui2.shutdown().await.unwrap();
            std::future::pending::<()>().await;
        };
        let rt2 = run_with(&GROK, "g2", &dir2, &dir2, agents.path(), &log2, BufReader::new(r2), &mut w2, BufReader::new(in2), None);
        tokio::time::timeout(Duration::from_secs(5), async {
            tokio::pin!(scenario2); tokio::pin!(rt2);
            tokio::select! { r = &mut rt2 => r.unwrap(), _ = &mut scenario2 => unreachable!() }
        }).await.unwrap();
    }

    #[test]
    fn edit_tools_report_changed_files_only_on_success() {
        let mut turn = Turn {
            cwd: PathBuf::from("/repo"),
            ..Turn::default()
        };
        let _ = turn.update(&json!({
            "sessionUpdate": "tool_call",
            "toolCallId": "e1",
            "kind": "edit",
            "title": "edit_file",
            "status": "in_progress",
            "locations": [{"path": "src/main.rs"}],
            "rawInput": {"file_path": "/repo/src/lib.rs"}
        }));
        let done = turn.update(&json!({
            "sessionUpdate": "tool_call_update",
            "toolCallId": "e1",
            "status": "completed",
            "content": [{"type": "diff", "path": "src/extra.rs", "oldText": "a", "newText": "b"}]
        }));
        assert_eq!(done.len(), 1);
        assert_eq!(done[0].kind, "tool_completed");
        assert_eq!(
            done[0].fields["changed_files"],
            json!(["/repo/src/extra.rs", "/repo/src/main.rs", "/repo/src/lib.rs"])
        );

        let _ = turn.update(&json!({
            "sessionUpdate": "tool_call",
            "toolCallId": "e2",
            "kind": "other",
            "title": "replace_file_content",
            "status": "in_progress",
            "rawInput": {"TargetFile": "README.md"}
        }));
        let failed = turn.update(&json!({
            "sessionUpdate": "tool_call_update",
            "toolCallId": "e2",
            "status": "failed"
        }));
        assert!(failed[0].fields.get("changed_files").is_none());

        let _ = turn.update(&json!({
            "sessionUpdate": "tool_call",
            "toolCallId": "r1",
            "kind": "read",
            "title": "read_file",
            "status": "in_progress",
            "locations": [{"path": "/repo/Cargo.toml"}]
        }));
        let read_done = turn.update(&json!({
            "sessionUpdate": "tool_call_update",
            "toolCallId": "r1",
            "status": "completed"
        }));
        assert!(read_done[0].fields.get("changed_files").is_none());
    }

    #[tokio::test]
    async fn antigravity_advertises_background_tasks_and_tracks_subagents() {
        let dir = tempfile::tempdir().unwrap();
        let brain = tempfile::tempdir().unwrap();
        let buffer = Arc::new(Mutex::new(Vec::new()));
        let log = EventLog::open(dir.path(), Sink::Buffer(buffer.clone()))
            .await
            .unwrap();
        let (to_child, read) = tokio::io::duplex(65536);
        let (mut write, from_child) = tokio::io::duplex(65536);
        let (mut ui, input) = tokio::io::duplex(65536);
        let observed = buffer.clone();
        let brain_path = brain.path().to_path_buf();
        let sub_id = "subagent-1111-2222-3333-444444444444";

        let scenario = async move {
            let mut r = BufReader::new(from_child).lines();
            let mut w = to_child;
            let init = next(&mut r).await;
            send(&mut w, json!({"id":init["id"],"result":{"protocolVersion":1}})).await.unwrap();
            let created = next(&mut r).await;
            send(&mut w, json!({"id":created["id"],"result":{"sessionId":"agy-sub-parent"}})).await.unwrap();
            let prompt = next(&mut r).await;
            send(&mut w, json!({"method":"session/update","params":{"sessionId":"agy-sub-parent","update":{
                "sessionUpdate":"tool_call","toolCallId":"tc-sub","kind":"other","title":"Run invoke_subagent","status":"in_progress",
                "rawInput":{"TypeName":"research","Role":"UI Auditor","Prompt":"Check dark mode"}}}})).await.unwrap();
            send(&mut w, json!({"method":"session/update","params":{"sessionId":"agy-sub-parent","update":{
                "sessionUpdate":"tool_call_update","toolCallId":"tc-sub","status":"completed",
                "rawOutput": format!("Created the following subagent:\n{{\n  \"conversationId\": \"{sub_id}\"\n}}")}}})).await.unwrap();

            // Write parent transcript SYSTEM_MESSAGE completing the subagent before end_turn.
            let parent_log = brain_path.join("agy-sub-parent/.system_generated/logs/transcript.jsonl");
            std::fs::create_dir_all(parent_log.parent().unwrap()).unwrap();
            std::fs::write(&parent_log, format!(
                "{{\"type\":\"SYSTEM_MESSAGE\",\"status\":\"DONE\",\"content\":\"<SYSTEM_MESSAGE>\\n[Message] timestamp=2026-11-28T10:00:00Z sender={sub_id} priority=MESSAGE_PRIORITY_HIGH content=Audit complete: 0 P0 issues.\\n</SYSTEM_MESSAGE>\"}}\n"
            )).unwrap();

            send(&mut w, json!({"id":prompt["id"],"result":{"stopReason":"end_turn"}})).await.unwrap();
            until(&observed, "turn_completed").await;
            ui.shutdown().await.unwrap();
            std::future::pending::<()>().await;
        };
        let runtime = run_with_brain(
            &ANTIGRAVITY, "texo-agy-sub", dir.path(), dir.path(), dir.path(),
            &log, BufReader::new(read), &mut write, BufReader::new(input),
            Some("run audit".into()), Some(brain.path().to_path_buf()),
        );
        tokio::time::timeout(Duration::from_secs(6), async {
            tokio::pin!(scenario);
            tokio::pin!(runtime);
            tokio::select! {
                result = &mut runtime => result.unwrap(),
                _ = &mut scenario => unreachable!(),
            }
        }).await.unwrap();

        let all = events(&buffer);
        let started = all.iter().find(|e| e["type"] == "session_started").unwrap();
        assert!(started["capabilities"].as_array().unwrap().iter().any(|c| c == "background_tasks"));
        assert!(all.iter().any(|e| e["type"] == "tasks_updated"
            && e["provider"] == "antigravity"
            && e["tasks"].as_array().is_some_and(|ts| ts.iter().any(|t| t["id"] == sub_id && t["state"] == "running" && t["title"] == "UI Auditor"))));
        assert!(all.iter().any(|e| e["type"] == "tasks_updated"
            && e["provider"] == "antigravity"
            && e["tasks"].as_array().is_some_and(|ts| ts.iter().any(|t| t["id"] == sub_id && t["state"] == "completed" && t["last_message"] == "Audit complete: 0 P0 issues."))));
    }

    #[tokio::test]
    async fn antigravity_quota_failure_and_cancel_never_emit_background_started() {
        let notices = [
            "⚠ Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 2h.",
            "⚠ Third-party quota reached. Please switch to Gemini models or upgrade your subscription to increase your limits. Resets in 3h21m19s.",
        ];
        for (idx, quota_msg) in notices.iter().enumerate() {
            let dir = tempfile::tempdir().unwrap();
            let brain = tempfile::tempdir().unwrap();
            let buffer = Arc::new(Mutex::new(Vec::new()));
            let observed = buffer.clone();
            let log = EventLog::open(dir.path(), Sink::Buffer(buffer.clone())).await.unwrap();
            let (to_child, read) = tokio::io::duplex(65536);
            let (mut write, from_child) = tokio::io::duplex(65536);
            let (mut ui, input) = tokio::io::duplex(4096);
            let brain_path = brain.path().to_path_buf();
            let ag_id = format!("agy-quota-{idx}");
            let ag_id_resp = ag_id.clone();

            let scenario = async move {
                let mut r = BufReader::new(from_child).lines();
                let mut w = to_child;
                let init = next(&mut r).await;
                send(&mut w, json!({"id":init["id"],"result":{"protocolVersion":1}})).await.unwrap();
                let created = next(&mut r).await;
                send(&mut w, json!({"id":created["id"],"result":{"sessionId":ag_id_resp}})).await.unwrap();

                let p1 = next(&mut r).await;
                let transcript = brain_path.join(&ag_id_resp).join(".system_generated/logs/transcript.jsonl");
                std::fs::create_dir_all(transcript.parent().unwrap()).unwrap();
                std::fs::write(&transcript, concat!(
                    "{\"type\":\"USER_INPUT\",\"status\":\"DONE\"}\n",
                    "{\"type\":\"PLANNER_RESPONSE\",\"status\":\"DONE\",\"tool_calls\":[{\"name\":\"read_file\"}]}\n",
                    "{\"type\":\"GENERIC\",\"status\":\"DONE\",\"content\":\"ok\"}\n",
                )).unwrap();
                send(&mut w, json!({"method":"session/update","params":{"sessionId":ag_id_resp,"update":{
                    "sessionUpdate":"agent_message_chunk","content":{"type":"text","text":quota_msg}}}})).await.unwrap();
                send(&mut w, json!({"id":p1["id"],"result":{"stopReason":"end_turn"}})).await.unwrap();
                until(&observed, "turn_failed").await;

                // Wait across antigravity_poll ticks; stale transcript records must NOT emit background_started.
                tokio::time::sleep(Duration::from_millis(1250)).await;

                // Now start a second turn, write USER_INPUT, and cancel it.
                send(&mut ui, json!({"type":"prompt","text":"retry"})).await.unwrap();
                let p2 = next(&mut r).await;
                let mut f = std::fs::OpenOptions::new().append(true).open(&transcript).unwrap();
                use std::io::Write as _;
                writeln!(f, "{{\"type\":\"USER_INPUT\",\"status\":\"DONE\"}}").unwrap();
                send(&mut ui, json!({"type":"cancel"})).await.unwrap();
                let _cancel = next(&mut r).await;
                send(&mut w, json!({"id":p2["id"],"result":{"stopReason":"cancelled"}})).await.unwrap();
                until(&observed, "turn_cancelled").await;

                tokio::time::sleep(Duration::from_millis(1250)).await;
                ui.shutdown().await.unwrap();
                std::future::pending::<()>().await;
            };

            let runtime = run_with_brain(
                &ANTIGRAVITY, "texo-agy-quota", dir.path(), dir.path(), dir.path(),
                &log, BufReader::new(read), &mut write, BufReader::new(input),
                Some("start".into()), Some(brain.path().to_path_buf()),
            );
            tokio::time::timeout(Duration::from_secs(6), async {
                tokio::pin!(scenario);
                tokio::pin!(runtime);
                tokio::select! {
                    result = &mut runtime => result.unwrap(),
                    _ = &mut scenario => unreachable!(),
                }
            }).await.unwrap();

            let all = events(&buffer);
            let failed = all.iter().find(|e| e["type"] == "turn_failed").unwrap();
            assert_eq!(failed["code"], "quota_exhausted");
            assert!(!all.iter().any(|e| e["type"] == "background_started"), "unexpected background_started: {all:?}");
            assert!(!all.iter().any(|e| e["type"] == "turn_completed"));
        }
    }

    #[tokio::test]
    async fn antigravity_daemon_command_and_aborted_turn_never_mark_background() {
        let dir = tempfile::tempdir().unwrap();
        let brain = tempfile::tempdir().unwrap();
        let buffer = Arc::new(Mutex::new(Vec::new()));
        let observed = buffer.clone();
        let log = EventLog::open(dir.path(), Sink::Buffer(buffer.clone())).await.unwrap();
        let (to_child, read) = tokio::io::duplex(65536);
        let (mut write, from_child) = tokio::io::duplex(65536);
        let (mut ui, input) = tokio::io::duplex(4096);
        let brain_path = brain.path().to_path_buf();
        let ag_id = "agy-daemon-and-404";

        let scenario = async move {
            let mut r = BufReader::new(from_child).lines();
            let mut w = to_child;
            let init = next(&mut r).await;
            send(&mut w, json!({"id":init["id"],"result":{"protocolVersion":1}})).await.unwrap();
            let created = next(&mut r).await;
            send(&mut w, json!({"id":created["id"],"result":{"sessionId":ag_id}})).await.unwrap();

            // Turn 1: IsDaemon=true run_command + empty PLANNER_RESPONSE -> clean turn_completed (no background).
            let p1 = next(&mut r).await;
            let transcript = brain_path.join(ag_id).join(".system_generated/logs/transcript.jsonl");
            std::fs::create_dir_all(transcript.parent().unwrap()).unwrap();
            std::fs::write(&transcript, format!(
                "{{\"step_index\":1,\"type\":\"USER_INPUT\",\"status\":\"DONE\"}}\n\
                 {{\"step_index\":2,\"type\":\"PLANNER_RESPONSE\",\"status\":\"DONE\",\"tool_calls\":[{{\"name\":\"run_command\",\"args\":{{\"CommandLine\":\"\\\"npm run preview\\\"\",\"IsDaemon\":\"true\"}}}}]}}\n\
                 {{\"step_index\":3,\"type\":\"GENERIC\",\"status\":\"RUNNING\",\"content\":\"Tool is running as a background task with task id: {ag_id}/task-3\\nTask Description: npm run preview\"}}\n\
                 {{\"step_index\":4,\"type\":\"PLANNER_RESPONSE\",\"status\":\"DONE\",\"tool_calls\":[]}}\n"
            )).unwrap();
            send(&mut w, json!({"id":p1["id"],"result":{"stopReason":"end_turn"}})).await.unwrap();
            until(&observed, "turn_completed").await;
            tokio::time::sleep(Duration::from_millis(1200)).await;

            // Turn 2: aborted loop ending on GENERIC DONE + 404 provider notice -> structured turn_failed (no background).
            send(&mut ui, json!({"type":"prompt","text":"next"})).await.unwrap();
            let p2 = next(&mut r).await;
            let mut f = std::fs::OpenOptions::new().append(true).open(&transcript).unwrap();
            use std::io::Write as _;
            writeln!(f, "{{\"step_index\":5,\"type\":\"USER_INPUT\",\"status\":\"DONE\"}}").unwrap();
            writeln!(f, "{{\"step_index\":6,\"type\":\"PLANNER_RESPONSE\",\"status\":\"DONE\",\"tool_calls\":[{{\"name\":\"edit_file\"}}]}}").unwrap();
            writeln!(f, "{{\"step_index\":7,\"type\":\"GENERIC\",\"status\":\"DONE\",\"content\":\"edited\"}}").unwrap();
            send(&mut w, json!({"method":"session/update","params":{"sessionId":ag_id,"update":{
                "sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"\n⚠ NOT_FOUND (code 404): Requested entity was not found.\n"}}}})).await.unwrap();
            send(&mut w, json!({"id":p2["id"],"result":{"stopReason":"end_turn"}})).await.unwrap();
            until(&observed, "turn_failed").await;
            tokio::time::sleep(Duration::from_millis(1200)).await;

            // Turn 3: aborted loop ending on GENERIC DONE with no open tools and no ⚠ notice -> clean turn_completed.
            send(&mut ui, json!({"type":"prompt","text":"after-404"})).await.unwrap();
            let p3 = next(&mut r).await;
            writeln!(f, "{{\"step_index\":8,\"type\":\"USER_INPUT\",\"status\":\"DONE\"}}").unwrap();
            writeln!(f, "{{\"step_index\":9,\"type\":\"PLANNER_RESPONSE\",\"status\":\"DONE\",\"tool_calls\":[{{\"name\":\"edit_file\"}}]}}").unwrap();
            writeln!(f, "{{\"step_index\":10,\"type\":\"GENERIC\",\"status\":\"DONE\",\"content\":\"edited again\"}}").unwrap();
            send(&mut w, json!({"id":p3["id"],"result":{"stopReason":"end_turn"}})).await.unwrap();
            while events(&observed).iter().filter(|e| e["type"] == "turn_completed").count() < 2 {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
            tokio::time::sleep(Duration::from_millis(1200)).await;
            ui.shutdown().await.unwrap();
            std::future::pending::<()>().await;
        };

        let runtime = run_with_brain(
            &ANTIGRAVITY, "texo-agy-daemon", dir.path(), dir.path(), dir.path(),
            &log, BufReader::new(read), &mut write, BufReader::new(input),
            Some("start daemon".into()), Some(brain.path().to_path_buf()),
        );
        tokio::time::timeout(Duration::from_secs(8), async {
            tokio::pin!(scenario);
            tokio::pin!(runtime);
            tokio::select! {
                result = &mut runtime => result.unwrap(),
                _ = &mut scenario => unreachable!(),
            }
        }).await.unwrap();

        let all = events(&buffer);
        let completed: Vec<_> = all.iter().filter(|e| e["type"] == "turn_completed").collect();
        assert_eq!(completed.len(), 2);
        for c in completed {
            assert!(c.get("background").is_none(), "expected no background flag: {c:?}");
        }
        let failed: Vec<_> = all.iter().filter(|e| e["type"] == "turn_failed").collect();
        assert_eq!(failed.len(), 1);
        assert_eq!(failed[0]["code"], "provider_error");
        assert_eq!(failed[0]["message"], "NOT_FOUND (code 404): Requested entity was not found.");
        assert!(failed[0].get("reason").is_none(), "expected no reason on dynamic 404 error: {:?}", failed[0]);
        assert!(failed[0].get("background").is_none(), "expected no background flag on failed turn: {:?}", failed[0]);
        assert!(!all.iter().any(|e| {
            matches!(e["type"].as_str(), Some("assistant_message" | "assistant_delta"))
                && e.to_string().contains("NOT_FOUND")
        }));
        assert!(!all.iter().any(|e| e["type"] == "background_started"));
    }

    #[tokio::test]
    async fn antigravity_cancel_during_announced_background_sends_session_cancel_and_clears() {
        let dir = tempfile::tempdir().unwrap();
        let brain = tempfile::tempdir().unwrap();
        let buffer = Arc::new(Mutex::new(Vec::new()));
        let observed = buffer.clone();
        let log = EventLog::open(dir.path(), Sink::Buffer(buffer.clone())).await.unwrap();
        let (to_child, read) = tokio::io::duplex(65536);
        let (mut write, from_child) = tokio::io::duplex(65536);
        let (mut ui, input) = tokio::io::duplex(4096);
        let brain_path = brain.path().to_path_buf();
        let ag_id = "agy-cancel-bg";

        let scenario = async move {
            let mut r = BufReader::new(from_child).lines();
            let mut w = to_child;
            let init = next(&mut r).await;
            send(&mut w, json!({"id":init["id"],"result":{"protocolVersion":1}})).await.unwrap();
            let created = next(&mut r).await;
            send(&mut w, json!({"id":created["id"],"result":{"sessionId":ag_id}})).await.unwrap();

            let p1 = next(&mut r).await;
            let transcript = brain_path.join(ag_id).join(".system_generated/logs/transcript.jsonl");
            std::fs::create_dir_all(transcript.parent().unwrap()).unwrap();
            std::fs::write(&transcript, format!(
                "{{\"step_index\":1,\"type\":\"USER_INPUT\",\"status\":\"DONE\"}}\n\
                 {{\"step_index\":2,\"type\":\"PLANNER_RESPONSE\",\"status\":\"DONE\",\"tool_calls\":[{{\"name\":\"run_command\"}}]}}\n\
                 {{\"step_index\":3,\"type\":\"GENERIC\",\"status\":\"RUNNING\",\"content\":\"Tool is running as a background task with task id: {ag_id}/task-3\\nCommand running\"}}\n\
                 {{\"step_index\":4,\"type\":\"PLANNER_RESPONSE\",\"status\":\"DONE\",\"tool_calls\":[]}}\n"
            )).unwrap();
            send(&mut w, json!({"id":p1["id"],"result":{"stopReason":"end_turn"}})).await.unwrap();
            until(&observed, "turn_completed").await;

            send(&mut ui, json!({"type":"cancel"})).await.unwrap();
            let cancel_rpc = next(&mut r).await;
            assert_eq!(cancel_rpc["method"], "session/cancel");
            until(&observed, "turn_cancelled").await;

            tokio::time::sleep(Duration::from_millis(1200)).await;
            ui.shutdown().await.unwrap();
            std::future::pending::<()>().await;
        };

        let runtime = run_with_brain(
            &ANTIGRAVITY, "texo-agy-cancel-bg", dir.path(), dir.path(), dir.path(),
            &log, BufReader::new(read), &mut write, BufReader::new(input),
            Some("run bg".into()), Some(brain.path().to_path_buf()),
        );
        tokio::time::timeout(Duration::from_secs(6), async {
            tokio::pin!(scenario);
            tokio::pin!(runtime);
            tokio::select! {
                result = &mut runtime => result.unwrap(),
                _ = &mut scenario => unreachable!(),
            }
        }).await.unwrap();

        let all = events(&buffer);
        let done = all.iter().find(|e| e["type"] == "turn_completed").unwrap();
        assert_eq!(done["background"], json!(true));
        assert!(all.iter().any(|e| e["type"] == "turn_cancelled"));
        assert!(!all.iter().any(|e| e["type"] == "background_started"));
    }

    #[tokio::test]
    async fn antigravity_out_of_turn_quota_failure_emits_turn_failed_instead_of_completing() {
        let dir = tempfile::tempdir().unwrap();
        let brain = tempfile::tempdir().unwrap();
        let buffer = Arc::new(Mutex::new(Vec::new()));
        let observed = buffer.clone();
        let log = EventLog::open(dir.path(), Sink::Buffer(buffer.clone())).await.unwrap();
        let (to_child, read) = tokio::io::duplex(65536);
        let (mut write, from_child) = tokio::io::duplex(65536);
        let (mut ui, input) = tokio::io::duplex(4096);
        let brain_path = brain.path().to_path_buf();
        let ag_id = "agy-oot-quota";

        let scenario = async move {
            let mut r = BufReader::new(from_child).lines();
            let mut w = to_child;
            let init = next(&mut r).await;
            send(&mut w, json!({"id":init["id"],"result":{"protocolVersion":1}})).await.unwrap();
            let created = next(&mut r).await;
            send(&mut w, json!({"id":created["id"],"result":{"sessionId":ag_id}})).await.unwrap();

            let p1 = next(&mut r).await;
            let transcript = brain_path.join(ag_id).join(".system_generated/logs/transcript.jsonl");
            std::fs::create_dir_all(transcript.parent().unwrap()).unwrap();
            std::fs::write(&transcript, format!(
                "{{\"step_index\":1,\"type\":\"USER_INPUT\",\"status\":\"DONE\"}}\n\
                 {{\"step_index\":2,\"type\":\"PLANNER_RESPONSE\",\"status\":\"DONE\",\"tool_calls\":[{{\"name\":\"run_command\"}}]}}\n\
                 {{\"step_index\":3,\"type\":\"GENERIC\",\"status\":\"RUNNING\",\"content\":\"Tool is running as a background task with task id: {ag_id}/task-3\"}}\n\
                 {{\"step_index\":4,\"type\":\"PLANNER_RESPONSE\",\"status\":\"DONE\",\"tool_calls\":[]}}\n"
            )).unwrap();
            send(&mut w, json!({"id":p1["id"],"result":{"stopReason":"end_turn"}})).await.unwrap();
            until(&observed, "turn_completed").await;

            // Out-of-turn wakeup streams a 3P quota notice and stalls without a closing PLANNER_RESPONSE.
            let mut f = std::fs::OpenOptions::new().append(true).open(&transcript).unwrap();
            use std::io::Write as _;
            writeln!(f, "{{\"step_index\":5,\"type\":\"SYSTEM_MESSAGE\",\"status\":\"DONE\",\"content\":\"sender={ag_id}/task-3 done\"}}").unwrap();
            send(&mut w, json!({"method":"session/update","params":{"sessionId":ag_id,"update":{
                "sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"⚠ Third-party quota reached. Please switch to Gemini models or upgrade your subscription to increase your limits. Resets in 1h."}}}})).await.unwrap();
            until(&observed, "turn_failed").await;

            tokio::time::sleep(Duration::from_millis(1200)).await;
            ui.shutdown().await.unwrap();
            std::future::pending::<()>().await;
        };

        let runtime = run_with_brain(
            &ANTIGRAVITY, "texo-agy-oot-quota", dir.path(), dir.path(), dir.path(),
            &log, BufReader::new(read), &mut write, BufReader::new(input),
            Some("run bg".into()), Some(brain.path().to_path_buf()),
        );
        tokio::time::timeout(Duration::from_secs(6), async {
            tokio::pin!(scenario);
            tokio::pin!(runtime);
            tokio::select! {
                result = &mut runtime => result.unwrap(),
                _ = &mut scenario => unreachable!(),
            }
        }).await.unwrap();

        let all = events(&buffer);
        let failed = all.iter().find(|e| e["type"] == "turn_failed").unwrap();
        assert_eq!(failed["code"], "quota_exhausted");
        assert_eq!(failed["retry_after_seconds"], 3600);
        assert_eq!(all.iter().filter(|e| e["type"] == "turn_completed").count(), 1);
        assert!(!all.iter().any(|e| e["type"] == "background_started"));
    }

    #[test]
    fn permission_request_formats_diff_hunks_into_approval_input() {
        let preview = permission_input(&json!({
            "kind": "edit",
            "title": "Edit src/lib.rs",
            "content": [
                {"type": "diff", "path": "src/lib.rs", "oldText": "let a = 1;", "newText": "let a = 2;"},
                {"type": "diff", "path": "src/lib.rs", "oldText": "let b = 3;", "newText": "let b = 4;"}
            ]
        }))
        .unwrap();
        let text = preview.as_str().unwrap();
        assert!(text.contains("--- src/lib.rs\n+++ src/lib.rs"));
        assert!(text.contains("- let a = 1;"));
        assert!(text.contains("+ let b = 4;"));

        let fallback = permission_input(&json!({
            "kind": "execute",
            "rawInput": {"command": "cargo test"}
        }))
        .unwrap();
        assert_eq!(fallback["command"], "cargo test");
    }

    #[tokio::test]
    async fn session_close_and_diff_permission_preview_work_when_advertised() {
        let dir = tempfile::tempdir().unwrap();
        let brain = tempfile::tempdir().unwrap();
        let buffer = Arc::new(Mutex::new(Vec::new()));
        let observed = buffer.clone();
        let log = EventLog::open(dir.path(), Sink::Buffer(buffer.clone())).await.unwrap();
        let (runtime, fake) = tokio::io::duplex(65536);
        let (read, mut write) = tokio::io::split(runtime);
        let (input, mut ui) = tokio::io::duplex(4096);
        let scenario = async move {
            let (r, mut w) = tokio::io::split(fake);
            let mut r = BufReader::new(r).lines();
            let init = next(&mut r).await;
            send(&mut w, json!({
                "id": init["id"],
                "result": {
                    "protocolVersion": 1,
                    "agentCapabilities": {
                        "sessionCapabilities": {"close": {}}
                    }
                }
            })).await.unwrap();
            let new = next(&mut r).await;
            send(&mut w, json!({"id": new["id"], "result": {"sessionId": "agy-close", "configOptions": []}})).await.unwrap();

            send(&mut ui, json!({"type": "prompt", "text": "edit file"})).await.unwrap();
            let prompt = next(&mut r).await;
            assert_eq!(prompt["method"], "session/prompt");

            send(&mut w, json!({
                "id": "perm-diff",
                "method": "session/request_permission",
                "params": {
                    "sessionId": "agy-close",
                    "toolCall": {
                        "toolCallId": "edit-1",
                        "kind": "edit",
                        "title": "Edit main.rs",
                        "content": [{"type": "diff", "path": "main.rs", "oldText": "old()", "newText": "new()"}]
                    },
                    "options": [{"optionId": "yes", "kind": "allow_once", "name": "Allow once"}]
                }
            })).await.unwrap();
            until(&observed, "approval_required").await;
            let approval_id = events(&observed)
                .into_iter()
                .find(|v| v["type"] == "approval_required")
                .unwrap()["approval_id"]
                .clone();
            send(&mut ui, json!({"type": "approval", "approval_id": approval_id, "decision": "allow_once"})).await.unwrap();
            let perm_reply = next(&mut r).await;
            assert_eq!(perm_reply["result"]["outcome"]["optionId"], "yes");
            send(&mut w, json!({"id": prompt["id"], "result": {"stopReason": "end_turn"}})).await.unwrap();
            until(&observed, "turn_completed").await;

            ui.shutdown().await.unwrap();
            let close = next(&mut r).await;
            assert_eq!(close["method"], "session/close");
            assert_eq!(close["params"]["sessionId"], "agy-close");
            send(&mut w, json!({"id": close["id"], "result": {}})).await.unwrap();
            std::future::pending::<()>().await;
        };
        let runtime = run_with_brain(
            &ANTIGRAVITY, "texo-agy-close", dir.path(), dir.path(), dir.path(),
            &log, BufReader::new(read), &mut write, BufReader::new(input),
            None, Some(brain.path().to_path_buf()),
        );
        tokio::time::timeout(Duration::from_secs(6), async {
            tokio::pin!(scenario);
            tokio::pin!(runtime);
            tokio::select! {
                result = &mut runtime => result.unwrap(),
                _ = &mut scenario => unreachable!(),
            }
        }).await.unwrap();

        let all = events(&buffer);
        let approval = all.iter().find(|e| e["type"] == "approval_required").unwrap();
        assert!(approval["input"].as_str().unwrap().contains("+ new()"));
    }

    #[tokio::test]
    async fn antigravity_slow_session_new_unlocks_immediately_and_preserves_startup_picks_and_prompts() {
        let agents = tempfile::tempdir().unwrap();
        let brain = tempfile::tempdir().unwrap();
        let cached_catalog = Catalog {
            models: vec![
                json!({"id":"m-default","name":"Default","efforts":["default","low","high"],"default_effort":"high","images":true,"is_default":false}),
                json!({"id":"m-picked","name":"Picked","efforts":[],"images":true,"is_default":false}),
            ],
            selected_model: json!("m-default"),
            model_config: Some("model".into()),
            effort_config: Some("effort".into()),
            selected_effort: Some("high".into()),
        };
        let cached_modes = ModeCatalog {
            modes: vec![
                json!({"id":"default","name":"Default"}),
                json!({"id":"plan","name":"Plan"}),
            ],
            selected: Some("default".into()),
            config_id: Some("mode".into()),
        };
        StartupCache::save(agents.path(), "antigravity", &cached_catalog, &cached_modes, true, false).await;

        let dir = agents.path().join("agy-fast");
        let buffer = Arc::new(Mutex::new(Vec::new()));
        let log = EventLog::open(&dir, Sink::Buffer(buffer.clone())).await.unwrap();
        let (runtime, fake) = tokio::io::duplex(65536);
        let (read, mut write) = tokio::io::split(runtime);
        let (mut ui, input) = tokio::io::duplex(65536);
        let observed = buffer.clone();
        let scenario = async move {
            let (r, mut w) = tokio::io::split(fake);
            let mut r = BufReader::new(r).lines();
            let init = next(&mut r).await;
            send(&mut w, json!({"id":init["id"],"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true}}})).await.unwrap();
            let new_req = next(&mut r).await;
            assert_eq!(new_req["method"], "session/new");

            // Even while session/new is still unanswered, warm cache emits full ready state.
            until(&observed, "configuration_applied").await;
            assert!(events(&observed).iter().any(|e| e["type"] == "session_started"));
            assert!(events(&observed).iter().any(|e| e["type"] == "model_catalog" && e["models"].as_array().unwrap().len() == 2));
            assert!(events(&observed).iter().any(|e| e["type"] == "permission_modes"
                && e["modes"].as_array().unwrap().len() == 3
                && e["modes"].as_array().unwrap().iter().any(|m| m["id"] == "full-access")));

            // User picks model + mode and sends prompt before session/new returns.
            send(&mut ui, json!({"type":"select_model","model":"m-picked"})).await.unwrap();
            send(&mut ui, json!({"type":"select_permission_mode","mode":"plan"})).await.unwrap();
            send(&mut ui, json!({"type":"prompt","text":"start work"})).await.unwrap();
            until(&observed, "user_message").await;
            assert!(tokio::time::timeout(Duration::from_millis(25), r.next_line()).await.is_err(),
                "cannot send prompt or set_* before session/new returns a sessionId");

            // Now slow session/new finally finishes.
            send(&mut w, json!({"id":new_req["id"],"result":{
                "sessionId":"agy-slow-1",
                "configOptions":[
                    {"id":"model","category":"model","currentValue":"m-default","options":[
                        {"value":"m-default","name":"Default"},
                        {"value":"m-picked","name":"Picked"}
                    ]},
                    {"id":"effort","category":"thought_level","currentValue":"high","options":[
                        {"value":"low","name":"Low"},
                        {"value":"high","name":"High"}
                    ]},
                    {"id":"mode","category":"mode","type":"select","currentValue":"default","options":[
                        {"value":"default","name":"Default"},
                        {"value":"plan","name":"Plan"}
                    ]}
                ]
            }})).await.unwrap();

            let set_mode = next(&mut r).await;
            assert_eq!(set_mode["method"], "session/set_config_option");
            assert_eq!(set_mode["params"]["sessionId"], "agy-slow-1");
            assert_eq!(set_mode["params"]["configId"], "mode");
            assert_eq!(set_mode["params"]["value"], "plan");
            send(&mut w, json!({"id":set_mode["id"],"result":{}})).await.unwrap();

            let set_model = next(&mut r).await;
            assert_eq!(set_model["method"], "session/set_config_option");
            assert_eq!(set_model["params"]["configId"], "model");
            assert_eq!(set_model["params"]["value"], "m-picked");
            send(&mut w, json!({"id":set_model["id"],"result":{}})).await.unwrap();

            let prompt = next(&mut r).await;
            assert_eq!(prompt["method"], "session/prompt");
            assert_eq!(prompt["params"]["sessionId"], "agy-slow-1");
            assert_eq!(prompt["params"]["prompt"][0]["text"], "start work");
            send(&mut w, json!({"id":prompt["id"],"result":{"stopReason":"end_turn"}})).await.unwrap();
            until(&observed, "turn_completed").await;
            ui.shutdown().await.unwrap();
            std::future::pending::<()>().await;
        };
        let runtime = run_with_brain(
            &ANTIGRAVITY, "texo-agy-fast", &dir, &dir, agents.path(),
            &log, BufReader::new(read), &mut write, BufReader::new(input),
            None, Some(brain.path().to_path_buf()),
        );
        tokio::time::timeout(Duration::from_secs(5), async {
            tokio::pin!(scenario); tokio::pin!(runtime);
            tokio::select! { result = &mut runtime => result.unwrap(), _ = &mut scenario => unreachable!() }
        }).await.unwrap();
        let all = events(&buffer);
        assert_eq!(all.iter().rev().find(|e| e["type"] == "model_selected").unwrap()["model"], "m-picked");
        assert_eq!(all.iter().rev().find(|e| e["type"] == "permission_mode_selected").unwrap()["mode"], "plan");
        assert!(!all.iter().any(|e| e["type"] == "model_selection_error" || e["type"] == "permission_mode_error"));
    }

    #[tokio::test]
    async fn antigravity_prompt_cancelled_during_slow_setup_is_never_sent() {
        let dir = tempfile::tempdir().unwrap();
        let brain = tempfile::tempdir().unwrap();
        let buffer = Arc::new(Mutex::new(Vec::new()));
        let log = EventLog::open(dir.path(), Sink::Buffer(buffer.clone())).await.unwrap();
        let (runtime, fake) = tokio::io::duplex(65536);
        let (read, mut write) = tokio::io::split(runtime);
        let (mut ui, input) = tokio::io::duplex(65536);
        let observed = buffer.clone();
        let scenario = async move {
            let (r, mut w) = tokio::io::split(fake);
            let mut r = BufReader::new(r).lines();
            let init = next(&mut r).await;
            send(&mut w, json!({"id":init["id"],"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true}}})).await.unwrap();
            let new_req = next(&mut r).await;
            assert_eq!(new_req["method"], "session/new");
            until(&observed, "configuration_applied").await;

            send(&mut ui, json!({"type":"prompt","text":"abort me"})).await.unwrap();
            until(&observed, "user_message").await;
            send(&mut ui, json!({"type":"cancel"})).await.unwrap();
            until(&observed, "turn_cancelled").await;

            send(&mut w, json!({"id":new_req["id"],"result":{"sessionId":"agy-cancelled"}})).await.unwrap();
            until_setup(&observed, "agy-cancelled").await;
            assert!(tokio::time::timeout(Duration::from_millis(50), r.next_line()).await.is_err(),
                "cancelled prompt must never be sent after setup finishes");
            ui.shutdown().await.unwrap();
            std::future::pending::<()>().await;
        };
        let runtime = run_with_brain(
            &ANTIGRAVITY, "texo-agy-cancel", dir.path(), dir.path(), dir.path(),
            &log, BufReader::new(read), &mut write, BufReader::new(input),
            None, Some(brain.path().to_path_buf()),
        );
        tokio::time::timeout(Duration::from_secs(5), async {
            tokio::pin!(scenario); tokio::pin!(runtime);
            tokio::select! { result = &mut runtime => result.unwrap(), _ = &mut scenario => unreachable!() }
        }).await.unwrap();
    }

    #[tokio::test]
    async fn antigravity_closing_panel_during_slow_setup_leaves_no_record() {
        let dir = tempfile::tempdir().unwrap();
        let brain = tempfile::tempdir().unwrap();
        let buffer = Arc::new(Mutex::new(Vec::new()));
        let log = EventLog::open(dir.path(), Sink::Buffer(buffer.clone())).await.unwrap();
        let (runtime, fake) = tokio::io::duplex(65536);
        let (read, mut write) = tokio::io::split(runtime);
        let (mut ui, input) = tokio::io::duplex(65536);
        let observed = buffer.clone();
        let scenario = async move {
            let (r, mut w) = tokio::io::split(fake);
            let mut r = BufReader::new(r).lines();
            let init = next(&mut r).await;
            send(&mut w, json!({"id":init["id"],"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true}}})).await.unwrap();
            let new_req = next(&mut r).await;
            assert_eq!(new_req["method"], "session/new");
            until(&observed, "configuration_applied").await;
            ui.shutdown().await.unwrap();
            std::future::pending::<()>().await;
        };
        let runtime = run_with_brain(
            &ANTIGRAVITY, "texo-agy-early-close", dir.path(), dir.path(), dir.path(),
            &log, BufReader::new(read), &mut write, BufReader::new(input),
            None, Some(brain.path().to_path_buf()),
        );
        tokio::time::timeout(Duration::from_secs(5), async {
            tokio::pin!(scenario); tokio::pin!(runtime);
            tokio::select! { result = &mut runtime => result.unwrap(), _ = &mut scenario => unreachable!() }
        }).await.unwrap();
        assert!(!dir.path().join(ANTIGRAVITY.record).exists(), "closing before session/new completes must not write a record");
    }

    #[tokio::test]
    async fn recalled_model_matching_vendor_default_skips_redundant_set_config_option() {
        let dir = tempfile::tempdir().unwrap();
        let agents = tempfile::tempdir().unwrap();
        crate::model_memory::remember(agents.path(), "opencode", "p/a", None).await;
        let buffer = Arc::new(Mutex::new(Vec::new()));
        let log = EventLog::open(dir.path(), Sink::Buffer(buffer.clone())).await.unwrap();
        let (runtime, fake) = tokio::io::duplex(65536);
        let (read, mut write) = tokio::io::split(runtime);
        let (mut ui, input) = tokio::io::duplex(65536);
        let observed = buffer.clone();
        let scenario = async move {
            let (r, mut w) = tokio::io::split(fake);
            let mut r = BufReader::new(r).lines();
            let init = next(&mut r).await;
            send(&mut w, json!({"id":init["id"],"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true}}})).await.unwrap();
            let new_req = next(&mut r).await;
            send(&mut w, json!({"id":new_req["id"],"result":{
                "sessionId":"ses_default",
                "configOptions":[{"id":"model","category":"model","currentValue":"p/a","options":[{"value":"p/a","name":"A"},{"value":"p/b","name":"B"}]}]
            }})).await.unwrap();
            until_setup(&observed, "ses_default").await;
            assert!(tokio::time::timeout(Duration::from_millis(50), r.next_line()).await.is_err(),
                "must not send redundant session/set_config_option when recalled model already equals default");
            ui.shutdown().await.unwrap();
            std::future::pending::<()>().await;
        };
        let runtime = run_with(&OPENCODE, "texo-session", dir.path(), dir.path(), agents.path(), &log,
            BufReader::new(read), &mut write, BufReader::new(input), None);
        tokio::time::timeout(Duration::from_secs(5), async {
            tokio::pin!(scenario); tokio::pin!(runtime);
            tokio::select! { result = &mut runtime => result.unwrap(), _ = &mut scenario => unreachable!() }
        }).await.unwrap();
        let selected = events(&buffer).into_iter().rev().find(|v| v["type"] == "model_selected").unwrap();
        assert_eq!(selected["model"], "p/a");
        assert!(selected["pending"].is_null());
    }

    #[tokio::test]
    async fn minimax_warm_cache_unlocks_before_initialize_and_completes_materialize_and_prompt() {
        let agents = tempfile::tempdir().unwrap();
        let cached_catalog = Catalog {
            models: vec![
                json!({"id":"m:minimax:M4:v:thinking","name":"M4","efforts":["default","high"],"default_effort":"high","images":true,"is_default":false}),
            ],
            selected_model: json!("m:minimax:M4:v:thinking"),
            model_config: Some("model".into()),
            effort_config: Some("effort".into()),
            selected_effort: Some("high".into()),
        };
        let cached_modes = ModeCatalog {
            modes: vec![
                json!({"id":"default","name":"Default"}),
                json!({"id":"plan","name":"Plan"}),
            ],
            selected: Some("default".into()),
            config_id: Some("mode".into()),
        };
        StartupCache::save(agents.path(), "minimax", &cached_catalog, &cached_modes, true, false).await;

        let dir = agents.path().join("mm-warm");
        let buffer = Arc::new(Mutex::new(Vec::new()));
        let log = EventLog::open(&dir, Sink::Buffer(buffer.clone())).await.unwrap();
        let (runtime, fake) = tokio::io::duplex(65536);
        let (read, mut write) = tokio::io::split(runtime);
        let (mut ui, input) = tokio::io::duplex(65536);
        let observed = buffer.clone();
        let scenario = async move {
            let (r, mut w) = tokio::io::split(fake);
            let mut r = BufReader::new(r).lines();
            let init = next(&mut r).await;
            assert_eq!(init["method"], "initialize");
            assert_eq!(init["params"]["clientInfo"]["name"], "texo");

            // Warm cache unlocks panel and populates pickers BEFORE `initialize` is answered.
            until(&observed, "configuration_applied").await;
            let pre_events = events(&observed);
            let started = pre_events.iter().find(|e| e["type"] == "session_started").unwrap();
            assert!(started["capabilities"].as_array().unwrap().iter().any(|c| c == "images"));
            assert!(pre_events.iter().any(|e| e["type"] == "model_catalog" && e["models"].as_array().unwrap().len() == 1));
            assert!(pre_events.iter().any(|e| e["type"] == "permission_modes"
                && e["modes"].as_array().unwrap().len() == 3
                && e["modes"].as_array().unwrap().iter().any(|m| m["id"] == "full-access")));

            // User switches mode and submits prompt while `initialize` is still pending.
            send(&mut ui, json!({"type":"select_permission_mode","mode":"plan"})).await.unwrap();
            send(&mut ui, json!({"type":"prompt","text":"hello minimax"})).await.unwrap();
            until(&observed, "user_message").await;
            assert!(tokio::time::timeout(Duration::from_millis(25), r.next_line()).await.is_err(),
                "must not send session/new or session/prompt before initialize responds");

            // Slow Node/mcode initialize finally replies -> triggers session/new -> session/load materialize.
            send(&mut w, json!({"id":init["id"],"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true,"promptCapabilities":{"image":true}}}})).await.unwrap();
            let new_req = next(&mut r).await;
            assert_eq!(new_req["method"], "session/new");
            send(&mut w, json!({"id":new_req["id"],"result":{"sessionId":"mm-warm-1"}})).await.unwrap();

            let load_req = next(&mut r).await;
            assert_eq!(load_req["method"], "session/load");
            assert_eq!(load_req["params"]["sessionId"], "mm-warm-1");
            send(&mut w, json!({"id":load_req["id"],"result":{
                "configOptions":[
                    {"id":"model","category":"model","currentValue":"m:minimax:M4:v:thinking","options":[
                        {"value":"m:minimax:M4:v:thinking","name":"M4"}
                    ]},
                    {"id":"effort","category":"thought_level","currentValue":"high","options":[
                        {"value":"high","name":"High"}
                    ]},
                    {"id":"mode","category":"mode","type":"select","currentValue":"default","options":[
                        {"value":"default","name":"Default"},
                        {"value":"plan","name":"Plan"}
                    ]}
                ]
            }})).await.unwrap();

            let set_mode = next(&mut r).await;
            assert_eq!(set_mode["method"], "session/set_config_option");
            assert_eq!(set_mode["params"]["sessionId"], "mm-warm-1");
            assert_eq!(set_mode["params"]["value"], "plan");
            send(&mut w, json!({"id":set_mode["id"],"result":{}})).await.unwrap();

            let prompt = next(&mut r).await;
            assert_eq!(prompt["method"], "session/prompt");
            assert_eq!(prompt["params"]["sessionId"], "mm-warm-1");
            assert_eq!(prompt["params"]["prompt"][0]["text"], "hello minimax");
            send(&mut w, json!({"id":prompt["id"],"result":{"stopReason":"end_turn"}})).await.unwrap();
            until(&observed, "turn_completed").await;
            ui.shutdown().await.unwrap();
            std::future::pending::<()>().await;
        };
        let runtime = run_with(&MINIMAX, "texo-mm-warm", &dir, &dir, agents.path(), &log,
            BufReader::new(read), &mut write, BufReader::new(input), None);
        tokio::time::timeout(Duration::from_secs(5), async {
            tokio::pin!(scenario); tokio::pin!(runtime);
            tokio::select! { result = &mut runtime => result.unwrap(), _ = &mut scenario => unreachable!() }
        }).await.unwrap();
        let record: Value = serde_json::from_slice(&std::fs::read(dir.join(MINIMAX.record)).unwrap()).unwrap();
        assert_eq!(record["session_id"], "mm-warm-1");
        assert!(!events(&buffer).iter().any(|e| e["type"] == "permission_mode_error" || e["type"] == "model_selection_error"));
    }

    #[tokio::test]
    async fn minimax_closing_and_cancelling_during_deferred_initialize_leave_no_record_or_prompt() {
        let agents = tempfile::tempdir().unwrap();
        let cached_modes = ModeCatalog {
            modes: vec![json!({"id":"default","name":"Default"})],
            selected: Some("default".into()),
            config_id: Some("mode".into()),
        };
        StartupCache::save(agents.path(), "minimax", &Catalog::default(), &cached_modes, true, false).await;

        // Part 1: closing panel before `initialize` completes leaves no record.
        let dir1 = agents.path().join("mm-close-init");
        let buf1 = Arc::new(Mutex::new(Vec::new()));
        let log1 = EventLog::open(&dir1, Sink::Buffer(buf1.clone())).await.unwrap();
        let (rt1, fake1) = tokio::io::duplex(65536);
        let (r1, mut w1) = tokio::io::split(rt1);
        let (mut ui1, in1) = tokio::io::duplex(65536);
        let obs1 = buf1.clone();
        let scenario1 = async move {
            let (r, _w) = tokio::io::split(fake1);
            let mut r = BufReader::new(r).lines();
            let init = next(&mut r).await;
            assert_eq!(init["method"], "initialize");
            assert_eq!(init["params"]["clientInfo"]["name"], "texo");
            until(&obs1, "configuration_applied").await;
            ui1.shutdown().await.unwrap();
            std::future::pending::<()>().await;
        };
        let panel1 = run_with(&MINIMAX, "mm-close-init", &dir1, &dir1, agents.path(), &log1,
            BufReader::new(r1), &mut w1, BufReader::new(in1), None);
        tokio::time::timeout(Duration::from_secs(5), async {
            tokio::pin!(scenario1); tokio::pin!(panel1);
            tokio::select! { result = &mut panel1 => result.unwrap(), _ = &mut scenario1 => unreachable!() }
        }).await.unwrap();
        assert!(!dir1.join(MINIMAX.record).exists(), "closing before initialize must not write a record");

        // Part 2: prompt cancelled during deferred `initialize` is never sent after setup completes.
        let dir2 = agents.path().join("mm-cancel-init");
        let buf2 = Arc::new(Mutex::new(Vec::new()));
        let log2 = EventLog::open(&dir2, Sink::Buffer(buf2.clone())).await.unwrap();
        let (rt2, fake2) = tokio::io::duplex(65536);
        let (r2, mut w2) = tokio::io::split(rt2);
        let (mut ui2, in2) = tokio::io::duplex(65536);
        let obs2 = buf2.clone();
        let scenario2 = async move {
            let (r, mut w) = tokio::io::split(fake2);
            let mut r = BufReader::new(r).lines();
            let init = next(&mut r).await;
            assert_eq!(init["method"], "initialize");
            assert_eq!(init["params"]["clientInfo"]["name"], "texo");
            until(&obs2, "configuration_applied").await;
            send(&mut ui2, json!({"type":"prompt","text":"abort before init"})).await.unwrap();
            until(&obs2, "user_message").await;
            send(&mut ui2, json!({"type":"cancel"})).await.unwrap();
            until(&obs2, "turn_cancelled").await;

            send(&mut w, json!({"id":init["id"],"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true}}})).await.unwrap();
            let new_req = next(&mut r).await;
            assert_eq!(new_req["method"], "session/new");
            send(&mut w, json!({"id":new_req["id"],"result":{"sessionId":"mm-cancel-1"}})).await.unwrap();
            let load_req = next(&mut r).await;
            assert_eq!(load_req["method"], "session/load");
            send(&mut w, json!({"id":load_req["id"],"result":{}})).await.unwrap();
            until_setup(&obs2, "mm-cancel-1").await;
            assert!(tokio::time::timeout(Duration::from_millis(50), r.next_line()).await.is_err(),
                "cancelled prompt must never be sent after deferred initialize finishes");
            ui2.shutdown().await.unwrap();
            std::future::pending::<()>().await;
        };
        let panel2 = run_with(&MINIMAX, "mm-cancel-init", &dir2, &dir2, agents.path(), &log2,
            BufReader::new(r2), &mut w2, BufReader::new(in2), None);
        tokio::time::timeout(Duration::from_secs(5), async {
            tokio::pin!(scenario2); tokio::pin!(panel2);
            tokio::select! { result = &mut panel2 => result.unwrap(), _ = &mut scenario2 => unreachable!() }
        }).await.unwrap();
    }

    #[tokio::test]
    async fn antigravity_retry_after_unresolved_auth_error_waits_for_setup_and_recovers_cleanly() {
        let agents = tempfile::tempdir().unwrap();
        let brain = tempfile::tempdir().unwrap();
        let cached_catalog = Catalog {
            models: vec![json!({"id":"gemini-test","name":"Gemini Test","efforts":["high"],"images":true,"is_default":true})],
            selected_model: json!("gemini-test"),
            model_config: Some("model".into()),
            effort_config: Some("effort".into()),
            selected_effort: Some("high".into()),
        };
        let cached_modes = ModeCatalog {
            modes: vec![json!({"id":"default","name":"Default"})],
            selected: Some("default".into()),
            config_id: Some("mode".into()),
        };
        StartupCache::save(agents.path(), "antigravity", &cached_catalog, &cached_modes, true, false).await;

        let dir = agents.path().join("agy-auth-retry");
        // Attempt 1: initial auth failure records one configuration_error without redundant vendor prefix.
        let initial_err = format_rpc_error(
            &ANTIGRAVITY,
            "session/new",
            &json!({"code": -32000, "message": "Authentication required"}),
        );
        let fields = configuration_error_fields(ANTIGRAVITY.label, &initial_err);
        assert_eq!(fields["reason"], "auth_required");
        assert_eq!(
            fields["message"],
            "Antigravity is not signed in; run `agy acp --login` on the execution machine, then reconnect this session."
        );
        let generic_err = format_rpc_error(&ANTIGRAVITY, "session/load", &json!({"code": -32603, "message": "boom"}));
        let generic_fields = configuration_error_fields(ANTIGRAVITY.label, &generic_err);
        assert!(generic_fields.get("reason").is_none());
        assert!(generic_fields["message"].as_str().unwrap().starts_with("Antigravity："));

        let buf1 = Arc::new(Mutex::new(Vec::new()));
        let log1 = EventLog::open(&dir, Sink::Buffer(buf1.clone())).await.unwrap();
        log1.emit(ev("configuration_error", fields)).await.unwrap();
        assert_eq!(log1.current_sequence().await, 1);

        // Attempt 2: warm cache exists, but unresolved configuration_error forces sync setup -> no provisional session_started/configuration_applied or duplicate journal entry.
        let buf2 = Arc::new(Mutex::new(Vec::new()));
        let log2 = EventLog::open(&dir, Sink::Buffer(buf2.clone())).await.unwrap();
        assert!(log2.has_unresolved_configuration_error().await);
        let (rt2, fake2) = tokio::io::duplex(65536);
        let (r2, mut w2) = tokio::io::split(rt2);
        let (_ui2, in2) = tokio::io::duplex(65536);
        let scenario2 = async move {
            let (r, mut w) = tokio::io::split(fake2);
            let mut r = BufReader::new(r).lines();
            let init = next(&mut r).await;
            send(&mut w, json!({"id":init["id"],"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true}}})).await.unwrap();
            let new_req = next(&mut r).await;
            assert_eq!(new_req["method"], "session/new");
            send(&mut w, json!({"id":new_req["id"],"error":{"code":-32000,"message":"Authentication required"}})).await.unwrap();
            std::future::pending::<()>().await;
        };
        let panel2 = run_with_brain(
            &ANTIGRAVITY, "agy-auth-retry", &dir, &dir, agents.path(), &log2,
            BufReader::new(r2), &mut w2, BufReader::new(in2), None, Some(brain.path().to_path_buf()),
        );
        let retry_err = tokio::time::timeout(Duration::from_secs(5), async {
            tokio::pin!(scenario2); tokio::pin!(panel2);
            tokio::select! { result = &mut panel2 => result.unwrap_err(), _ = &mut scenario2 => unreachable!() }
        }).await.unwrap();
        log2.emit(ev("configuration_error", configuration_error_fields(ANTIGRAVITY.label, &retry_err))).await.unwrap();
        assert_eq!(log2.current_sequence().await, 1, "repeated auth failure must not append to events.jsonl");
        let retry_events = events(&buf2);
        assert!(!retry_events.iter().any(|e| e["type"] == "session_started"));
        assert!(!retry_events.iter().any(|e| e["type"] == "configuration_applied"));
        assert_eq!(retry_events.len(), 1);
        assert_eq!(retry_events[0]["repeated"], true);

        // Attempt 3: signed in -> synchronous setup succeeds and emits confirmed configuration_applied with model.
        let buf3 = Arc::new(Mutex::new(Vec::new()));
        let log3 = EventLog::open(&dir, Sink::Buffer(buf3.clone())).await.unwrap();
        let (rt3, fake3) = tokio::io::duplex(65536);
        let (r3, mut w3) = tokio::io::split(rt3);
        let (mut ui3, in3) = tokio::io::duplex(65536);
        let obs3 = buf3.clone();
        let scenario3 = async move {
            let (r, mut w) = tokio::io::split(fake3);
            let mut r = BufReader::new(r).lines();
            let init = next(&mut r).await;
            send(&mut w, json!({"id":init["id"],"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true,"promptCapabilities":{"image":true}}}})).await.unwrap();
            let new_req = next(&mut r).await;
            send(&mut w, json!({"id":new_req["id"],"result":{
                "sessionId":"agy-logged-in",
                "configOptions":[
                    {"id":"model","category":"model","currentValue":"gemini-test","options":[{"value":"gemini-test","name":"Gemini Test"}]},
                    {"id":"effort","category":"thought_level","currentValue":"high","options":[{"value":"high","name":"High"}]},
                    {"id":"mode","category":"mode","type":"select","currentValue":"default","options":[{"value":"default","name":"Default"}]}
                ]
            }})).await.unwrap();
            until(&obs3, "configuration_applied").await;
            ui3.shutdown().await.unwrap();
            std::future::pending::<()>().await;
        };
        let panel3 = run_with_brain(
            &ANTIGRAVITY, "agy-auth-retry", &dir, &dir, agents.path(), &log3,
            BufReader::new(r3), &mut w3, BufReader::new(in3), None, Some(brain.path().to_path_buf()),
        );
        tokio::time::timeout(Duration::from_secs(5), async {
            tokio::pin!(scenario3); tokio::pin!(panel3);
            tokio::select! { result = &mut panel3 => result.unwrap(), _ = &mut scenario3 => unreachable!() }
        }).await.unwrap();
        let ok_events = events(&buf3);
        let applied = ok_events.iter().find(|e| e["type"] == "configuration_applied").unwrap();
        assert_eq!(applied["model"], "gemini-test");
        assert!(applied.get("provisional").is_none());
        assert!(!log3.has_unresolved_configuration_error().await);
    }

    #[test]
    fn acp_edits_cancelled_commands_usage_and_agy_usage_parse_cleanly() {
        let mut turn = Turn { cwd: PathBuf::from("/proj"), ..Turn::default() };
        let req = turn.update(&json!({
            "sessionUpdate": "tool_call",
            "toolCallId": "edit-1",
            "kind": "other",
            "title": "patch",
            "rawInput": {"filePath": "src/main.rs"},
            "status": "in_progress"
        }));
        assert_eq!(req[0].kind, "tool_requested");
        let done = turn.update(&json!({
            "sessionUpdate": "tool_call_update",
            "toolCallId": "edit-1",
            "status": "completed"
        }));
        assert_eq!(done[0].fields["changed_files"], json!(["/proj/src/main.rs"]));

        turn.update(&json!({"sessionUpdate": "tool_call", "toolCallId": "c-1", "kind": "execute", "title": "sleep 10", "status": "in_progress"}));
        let cancelled = turn.update(&json!({"sessionUpdate": "tool_call_update", "toolCallId": "c-1", "status": "cancelled"}));
        assert_eq!(cancelled[0].fields["success"], false);
        assert_eq!(cancelled[0].fields["display"], "Cancelled");

        let img = turn.update(&json!({"sessionUpdate": "agent_message_chunk", "content": {"type": "image"}}));
        assert_eq!(img[0].fields["text"], "[image]");

        let parsed = parse_antigravity_usage(&json!({
            "command": {
                "data": {
                    "groups": [{
                        "label": "Gemini",
                        "buckets": [{"id": "flash", "label": "Gemini Flash", "remainingFraction": 0.25, "resetTime": "2026-12-07T00:00:00Z"}]
                    }]
                }
            }
        }))
        .unwrap();
        assert_eq!(parsed["windows"][0]["id"], "antigravity/flash");
        assert_eq!(parsed["windows"][0]["utilization"], 0.75);
        assert_eq!(parsed["windows"][0]["resets_at"], "2026-12-07T00:00:00Z");

        let real_agy = parse_antigravity_usage(&json!({
            "status": "SUCCESS",
            "command": {
                "name": "usage",
                "data": {
                    "groups": [
                        {
                            "name": "Gemini Models",
                            "description": "Models within this group: Gemini 4 Neon, Orchestrator (Neon)",
                            "buckets": [
                                {"id": "gemini-weekly", "name": "Weekly Limit Remaining", "window": "weekly", "remaining_fraction": 0.63, "reset_time": "2099-12-16T01:05:00Z"},
                                {"id": "gemini-5h", "name": "Five Hour Limit Remaining", "window": "5h", "remaining_fraction": 0.78, "reset_time": "2099-12-10T16:33:00Z"}
                            ]
                        },
                        {
                            "name": "Claude and GPT models",
                            "description": "Models within this group: Claude Opus 5.5, Claude Sonnet 5.5",
                            "buckets": [
                                {"id": "3p-weekly", "name": "Weekly Limit Remaining", "window": "weekly", "remaining_fraction": 0.0, "reset_time": "2099-12-17T05:07:00Z"},
                                {"id": "3p-5h", "name": "Five Hour Limit Remaining", "window": "5h", "disabled": true, "remaining_fraction": 1.0}
                            ]
                        }
                    ]
                }
            }
        }))
        .unwrap();
        let real_windows = real_agy["windows"].as_array().unwrap();
        assert_eq!(real_windows.len(), 3);
        assert_eq!(real_windows[0]["id"], "antigravity/gemini-weekly");
        assert_eq!(real_windows[0]["label"], "Gemini · Weekly");
        assert_eq!(real_windows[0]["duration_minutes"], 10080);
        assert!((real_windows[0]["utilization"].as_f64().unwrap() - 0.37).abs() < 1e-6);
        assert_eq!(real_windows[1]["id"], "antigravity/gemini-5h");
        assert_eq!(real_windows[1]["label"], "Gemini · 5-Hour");
        assert_eq!(real_windows[1]["duration_minutes"], 300);
        assert!((real_windows[1]["utilization"].as_f64().unwrap() - 0.22).abs() < 1e-6);
        assert_eq!(real_windows[2]["id"], "antigravity/3p-weekly");
        assert_eq!(real_windows[2]["label"], "Claude/GPT · Weekly");
        assert_eq!(real_windows[2]["duration_minutes"], 10080);
        assert!((real_windows[2]["utilization"].as_f64().unwrap() - 1.0).abs() < 1e-6);

        let mut kimi = KimiBackground::default();
        kimi.observe(&json!({
            "sessionUpdate": "tool_call_update",
            "toolCallId": "tk-1",
            "title": "Background test",
            "status": "completed",
            "rawInput": {"run_in_background": true},
            "rawOutput": "task_id: task-99\nstatus: running\n"
        }));
        let ev_tasks = kimi.tasks_event().unwrap();
        assert_eq!(ev_tasks.fields["provider"], "kimi");
        assert_eq!(ev_tasks.fields["tasks"][0]["id"], "task-99");
        assert_eq!(ev_tasks.fields["tasks"][0]["read_only"], true);
    }

    #[tokio::test]
    async fn antigravity_usage_failure_settles_the_loading_state() {
        let (tx, mut rx) = mpsc::channel::<Value>(1);
        spawn_antigravity_usage(Some("/usr/bin/false"), &tx);
        let snapshot = tokio::time::timeout(Duration::from_secs(10), rx.recv())
            .await
            .expect("a failed agy must still answer the card")
            .expect("snapshot");
        assert_eq!(snapshot["supported"], true);
        assert_eq!(snapshot["loading"], false);
        assert!(snapshot["windows"].is_null(), "keep whatever windows the client already has");
        assert!(snapshot["message"].as_str().is_some_and(|message| !message.is_empty()));
    }

    #[tokio::test]
    async fn acp_opencode_supports_available_commands_stop_reason_and_elicitation() {
        let dir = tempfile::tempdir().unwrap();
        let buffer = Arc::new(Mutex::new(Vec::new()));
        let fake_buffer = buffer.clone();
        let log = EventLog::open(dir.path(), Sink::Buffer(buffer.clone())).await.unwrap();
        let (runtime, fake) = tokio::io::duplex(65536);
        let (read, mut write) = tokio::io::split(runtime);
        let (input, mut ui) = tokio::io::duplex(4096);
        let scenario = async move {
            let (r, mut w) = tokio::io::split(fake);
            let mut r = BufReader::new(r).lines();
            let init = next(&mut r).await;
            send(&mut w, json!({"id": init["id"], "result": {"protocolVersion": 1, "agentCapabilities": {"loadSession": true}}})).await.unwrap();
            let new_req = next(&mut r).await;
            send(&mut w, json!({"id": new_req["id"], "result": {"sessionId": "oc-el", "configOptions": []}})).await.unwrap();
            until_setup(&fake_buffer, "oc-el").await;
            send(&mut w, json!({
                "method": "session/update",
                "params": {
                    "sessionId": "oc-el",
                    "update": {
                        "sessionUpdate": "available_commands_update",
                        "availableCommands": [{"name": "review", "description": "Review diff", "input": {"hint": "[pr]"}}]
                    }
                }
            })).await.unwrap();
            until(&fake_buffer, "available_commands").await;
            send(&mut ui, json!({"type": "prompt", "text": "go"})).await.unwrap();
            let prompt = next(&mut r).await;
            send(&mut w, json!({
                "id": "ask-url",
                "method": "elicitation/create",
                "params": {"sessionId": "oc-el", "mode": "url", "mcp_server_name": "gh", "message": "Authorize", "url": "https://example.com"}
            })).await.unwrap();
            until(&fake_buffer, "user_input_required").await;
            send(&mut ui, json!({"type": "user_input", "request_id": "opencode-elicitation-ask-url", "answers": {"url_confirm": "Continue / Confirm"}})).await.unwrap();
            let reply = next(&mut r).await;
            assert_eq!(reply["result"]["action"], "accept");
            send(&mut w, json!({"id": prompt["id"], "result": {"stopReason": "max_tokens"}})).await.unwrap();
            until(&fake_buffer, "turn_completed").await;
            ui.shutdown().await.unwrap();
            std::future::pending::<()>().await;
        };
        let runtime = run_with(&OPENCODE, "oc-el-s", dir.path(), dir.path(), dir.path(), &log,
            BufReader::new(read), &mut write, BufReader::new(input), None);
        tokio::time::timeout(Duration::from_secs(5), async {
            tokio::pin!(scenario); tokio::pin!(runtime);
            tokio::select! { result = &mut runtime => result.unwrap(), _ = &mut scenario => unreachable!() }
        }).await.unwrap();
        let all = events(&buffer);
        assert!(all.iter().any(|e| e["type"] == "available_commands" && e["commands"][0]["name"] == "review"));
        assert!(all.iter().any(|e| e["type"] == "notice" && e["message"].as_str().unwrap().contains("max_tokens")));
    }

    #[tokio::test]
    async fn grok_2_prefers_standard_acp_modes_when_advertised() {
        let dir = tempfile::tempdir().unwrap();
        let buffer = Arc::new(Mutex::new(Vec::new()));
        let fake_buffer = buffer.clone();
        let log = EventLog::open(dir.path(), Sink::Buffer(buffer.clone())).await.unwrap();
        let (runtime, fake) = tokio::io::duplex(65536);
        let (read, mut write) = tokio::io::split(runtime);
        let (input, mut ui) = tokio::io::duplex(4096);
        let scenario = async move {
            let (r, mut w) = tokio::io::split(fake);
            let mut r = BufReader::new(r).lines();
            let init = next(&mut r).await;
            send(&mut w, json!({"id": init["id"], "result": {"protocolVersion": 1, "agentCapabilities": {"loadSession": true}, "agentInfo": {"version": "2.0.0"}}})).await.unwrap();
            let new_req = next(&mut r).await;
            send(&mut w, json!({
                "id": new_req["id"],
                "result": {
                    "sessionId": "grok-2",
                    "modes": {
                        "currentModeId": "default",
                        "availableModes": [{"id": "default", "name": "Default"}, {"id": "plan", "name": "Plan"}]
                    }
                }
            })).await.unwrap();
            until_setup(&fake_buffer, "grok-2").await;
            send(&mut ui, json!({"type": "select_permission_mode", "mode": "plan"})).await.unwrap();
            let req = loop {
                let msg = next(&mut r).await;
                if msg["method"] == "_x.ai/billing" {
                    send(&mut w, json!({"id": msg["id"], "result": {}})).await.unwrap();
                    continue;
                }
                break msg;
            };
            assert_eq!(req["method"], "session/set_mode");
            assert_eq!(req["params"]["modeId"], "plan");
            send(&mut w, json!({"id": req["id"], "result": {}})).await.unwrap();
            ui.shutdown().await.unwrap();
            std::future::pending::<()>().await;
        };
        let runtime = run_with(&GROK, "grok-s", dir.path(), dir.path(), dir.path(), &log,
            BufReader::new(read), &mut write, BufReader::new(input), None);
        tokio::time::timeout(Duration::from_secs(5), async {
            tokio::pin!(scenario); tokio::pin!(runtime);
            tokio::select! { result = &mut runtime => result.unwrap(), _ = &mut scenario => unreachable!() }
        }).await.unwrap();
    }

    #[test]
    fn antigravity_launch_argv_adds_skip_permissions_flag_only_when_enabled() {
        let base = vec!["agy".to_string(), "acp".to_string()];
        assert_eq!(antigravity_launch_argv(&ANTIGRAVITY, &base, false), base);
        assert_eq!(
            antigravity_launch_argv(&ANTIGRAVITY, &base, true),
            vec!["agy", "acp", "--dangerously-skip-permissions"]
        );
        let already = vec!["agy".to_string(), "acp".to_string(), "--dangerously-skip-permissions".to_string()];
        assert_eq!(antigravity_launch_argv(&ANTIGRAVITY, &already, true), already);
        assert_eq!(antigravity_launch_argv(&OPENCODE, &base, true), base);
    }

    #[tokio::test]
    async fn antigravity_full_access_relaunches_in_and_out_without_touching_mode_memory() {
        let agents = tempfile::tempdir().unwrap();
        let dir = agents.path().join("agy-full-access");
        let buffer = Arc::new(Mutex::new(Vec::new()));
        let log = EventLog::open(&dir, Sink::Buffer(buffer.clone())).await.unwrap();
        let (mut ui, input) = tokio::io::duplex(65536);
        let mut panel_input = BufReader::new(input).lines();

        let agy_config = |model: &str, mode: &str| {
            json!([
                {"id":"model","category":"model","currentValue":model,"options":[
                    {"value":"m-1","name":"Model 1"},
                    {"value":"m-2","name":"Model 2"}
                ]},
                {"id":"mode","category":"mode","type":"select","currentValue":mode,"options":[
                    {"value":"default","name":"Default"},
                    {"value":"accept-edits","name":"Accept edits"},
                    {"value":"auto","name":"Auto"},
                    {"value":"plan","name":"Plan"}
                ]}
            ])
        };

        // Launch 1: normal agy acp -> exposes full-access -> switch into full-access (remember:false) triggers relaunch.
        let (runtime1, fake1) = tokio::io::duplex(65536);
        let (read1, mut write1) = tokio::io::split(runtime1);
        let observed1 = buffer.clone();
        let cfg1 = agy_config("m-1", "default");
        let (r1, mut w1) = tokio::io::split(fake1);
        let scenario1 = async {
            let mut r = BufReader::new(r1).lines();
            let init = next(&mut r).await;
            send(&mut w1, json!({"id":init["id"],"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true,"sessionCapabilities":{"close":{}}}}})).await.unwrap();
            let new_req = next(&mut r).await;
            assert_eq!(new_req["method"], "session/new");
            send(&mut w1, json!({"id":new_req["id"],"result":{"sessionId":"agy-fa-1","configOptions":cfg1}})).await.unwrap();
            until_setup(&observed1, "agy-fa-1").await;
            assert!(events(&observed1).iter().any(|e| e["type"] == "permission_modes"
                && e["modes"].as_array().unwrap().iter().any(|m| m["id"] == "full-access")));

            send(&mut ui, json!({"type":"select_permission_mode","mode":"full-access","remember":false})).await.unwrap();
            let close_req = next(&mut r).await;
            assert_eq!(close_req["method"], "session/close");
            send(&mut w1, json!({"id":close_req["id"],"result":{}})).await.unwrap();
            std::future::pending::<()>().await;
        };
        let outcome1 = tokio::time::timeout(Duration::from_secs(5), async {
            let mut no_hint = false;
            let runtime = run_with_state(
                &mut no_hint,
                &ANTIGRAVITY, "agy-fa", agents.path(), &dir, agents.path(), &log,
                BufReader::new(read1), &mut write1, &mut panel_input, None, None, None, false, None,
            );
            tokio::pin!(scenario1);
            tokio::pin!(runtime);
            tokio::select! { res = &mut runtime => res, _ = &mut scenario1 => unreachable!() }
        })
        .await
        .unwrap();
        let carry1 = match outcome1.unwrap() {
            RunOutcome::Relaunch(carry) => carry,
            RunOutcome::Finished => panic!("expected relaunch into full-access"),
        };
        assert!(carry1.full_access);
        assert!(carry1.follow_up_mode.is_none());
        let saved: Value = serde_json::from_slice(&tokio::fs::read(dir.join(ANTIGRAVITY.record)).await.unwrap()).unwrap();
        assert_eq!(saved["session_id"], "agy-fa-1");
        assert_eq!(saved["full_access"], true);
        assert!(crate::mode_memory::recalled(agents.path(), "antigravity").await.is_none(),
            "remember:false must never write .mode-memory.json");

        // Launch 2: agy acp --dangerously-skip-permissions -> session/load same ID -> confirms full-access,
        // keeps full-access across model change, then switches out to plan.
        let (runtime2, fake2) = tokio::io::duplex(65536);
        let (read2, mut write2) = tokio::io::split(runtime2);
        let observed2 = buffer.clone();
        let agents_dir2 = agents.path().to_path_buf();
        let cfg2_load = agy_config("m-1", "default");
        let cfg2_model = agy_config("m-2", "default");
        let (r2, mut w2) = tokio::io::split(fake2);
        let scenario2 = async {
            let mut r = BufReader::new(r2).lines();
            let init = next(&mut r).await;
            send(&mut w2, json!({"id":init["id"],"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true,"sessionCapabilities":{"close":{}}}}})).await.unwrap();
            let load_req = next(&mut r).await;
            assert_eq!(load_req["method"], "session/load");
            assert_eq!(load_req["params"]["sessionId"], "agy-fa-1");
            send(&mut w2, json!({"id":load_req["id"],"result":{"configOptions":cfg2_load}})).await.unwrap();

            // Wait for confirmed full-access selection.
            let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
            while !events(&observed2).iter().any(|e| {
                e["type"] == "permission_mode_selected" && e["mode"] == "full-access" && e["pending"] == false
            }) {
                assert!(tokio::time::Instant::now() < deadline, "full-access not confirmed");
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
            // StartupCache must not leak full-access to other sessions.
            let cache = StartupCache::load(&agents_dir2, "antigravity").await.unwrap();
            assert_ne!(cache.selected_mode.as_deref(), Some("full-access"));
            assert!(!cache.modes.iter().any(|m| m["id"] == "full-access"));

            // Changing model returns ACP configOptions with mode=default; full-access must remain active.
            send(&mut ui, json!({"type":"select_model","model":"m-2","remember":false})).await.unwrap();
            let model_req = next(&mut r).await;
            assert_eq!(model_req["method"], "session/set_config_option");
            assert_eq!(model_req["params"]["configId"], "model");
            send(&mut w2, json!({"id":model_req["id"],"result":{"configOptions":cfg2_model}})).await.unwrap();
            let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
            while !events(&observed2).iter().any(|e| e["type"] == "model_selected" && e["model"] == "m-2") {
                assert!(tokio::time::Instant::now() < deadline);
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
            let last_mode = events(&observed2).into_iter().rev().find(|e| e["type"] == "permission_mode_selected").unwrap();
            assert_eq!(last_mode["mode"], "full-access");
            assert_eq!(last_mode["pending"], false);

            // Switch out of full-access to plan -> triggers relaunch without --dangerously-skip-permissions.
            send(&mut ui, json!({"type":"select_permission_mode","mode":"plan","remember":false})).await.unwrap();
            let close_req = next(&mut r).await;
            assert_eq!(close_req["method"], "session/close");
            send(&mut w2, json!({"id":close_req["id"],"result":{}})).await.unwrap();
            std::future::pending::<()>().await;
        };
        let outcome2 = tokio::time::timeout(Duration::from_secs(5), async {
            let mut no_hint = false;
            let runtime = run_with_state(
                &mut no_hint,
                &ANTIGRAVITY, "agy-fa", agents.path(), &dir, agents.path(), &log,
                BufReader::new(read2), &mut write2, &mut panel_input, None, None, None, true, Some(carry1),
            );
            tokio::pin!(scenario2);
            tokio::pin!(runtime);
            tokio::select! { res = &mut runtime => res, _ = &mut scenario2 => unreachable!() }
        })
        .await
        .unwrap();
        let carry2 = match outcome2.unwrap() {
            RunOutcome::Relaunch(carry) => carry,
            RunOutcome::Finished => panic!("expected relaunch out of full-access"),
        };
        assert!(!carry2.full_access);
        assert_eq!(carry2.follow_up_mode.as_deref(), Some("plan"));
        let saved: Value = serde_json::from_slice(&tokio::fs::read(dir.join(ANTIGRAVITY.record)).await.unwrap()).unwrap();
        assert_eq!(saved["session_id"], "agy-fa-1");
        assert!(saved.get("full_access").is_none());

        // Launch 3: normal agy acp -> session/load same ID -> applies follow-up mode "plan" and confirms it.
        let (runtime3, fake3) = tokio::io::duplex(65536);
        let (read3, mut write3) = tokio::io::split(runtime3);
        let observed3 = buffer.clone();
        let cfg3_load = agy_config("m-2", "default");
        let cfg3_plan = agy_config("m-2", "plan");
        let (r3, mut w3) = tokio::io::split(fake3);
        let scenario3 = async {
            let mut r = BufReader::new(r3).lines();
            let init = next(&mut r).await;
            send(&mut w3, json!({"id":init["id"],"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true}}})).await.unwrap();
            let load_req = next(&mut r).await;
            assert_eq!(load_req["method"], "session/load");
            assert_eq!(load_req["params"]["sessionId"], "agy-fa-1");
            send(&mut w3, json!({"id":load_req["id"],"result":{"configOptions":cfg3_load}})).await.unwrap();
            let mode_req = next(&mut r).await;
            assert_eq!(mode_req["method"], "session/set_config_option");
            assert_eq!(mode_req["params"]["configId"], "mode");
            assert_eq!(mode_req["params"]["value"], "plan");
            send(&mut w3, json!({"id":mode_req["id"],"result":{"configOptions":cfg3_plan}})).await.unwrap();
            let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
            while !events(&observed3).iter().any(|e| {
                e["type"] == "permission_mode_selected" && e["mode"] == "plan" && e["pending"] == false
            }) {
                assert!(tokio::time::Instant::now() < deadline, "plan mode not confirmed after relaunch");
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
            ui.shutdown().await.unwrap();
            std::future::pending::<()>().await;
        };
        let outcome3 = tokio::time::timeout(Duration::from_secs(5), async {
            let mut no_hint = false;
            let runtime = run_with_state(
                &mut no_hint,
                &ANTIGRAVITY, "agy-fa", agents.path(), &dir, agents.path(), &log,
                BufReader::new(read3), &mut write3, &mut panel_input, None, None, None, false, Some(carry2),
            );
            tokio::pin!(scenario3);
            tokio::pin!(runtime);
            tokio::select! { res = &mut runtime => res, _ = &mut scenario3 => unreachable!() }
        })
        .await
        .unwrap();
        assert!(matches!(outcome3.unwrap(), RunOutcome::Finished));
    }

    #[tokio::test]
    async fn antigravity_fast_relaunch_during_deferred_setup_starts_full_access_directly() {
        let agents = tempfile::tempdir().unwrap();
        let cached_catalog = Catalog {
            models: vec![json!({"id":"m-1","name":"Model 1"})],
            selected_model: json!("m-1"),
            model_config: Some("model".into()),
            effort_config: None,
            selected_effort: None,
        };
        let cached_modes = ModeCatalog {
            modes: vec![
                json!({"id":"default","name":"Default"}),
                json!({"id":"auto","name":"Auto"}),
            ],
            selected: Some("default".into()),
            config_id: Some("mode".into()),
        };
        StartupCache::save(agents.path(), "antigravity", &cached_catalog, &cached_modes, true, false).await;

        let dir = agents.path().join("agy-fast-fa");
        let buffer = Arc::new(Mutex::new(Vec::new()));
        let log = EventLog::open(&dir, Sink::Buffer(buffer.clone())).await.unwrap();
        let (mut ui, input) = tokio::io::duplex(65536);
        let mut panel_input = BufReader::new(input).lines();

        // Launch 1: warm cache defers initialize; CLI requests full-access before initialize replies.
        let (runtime1, fake1) = tokio::io::duplex(65536);
        let (read1, mut write1) = tokio::io::split(runtime1);
        let observed1 = buffer.clone();
        let (r1, _w1) = tokio::io::split(fake1);
        let scenario1 = async {
            let mut r = BufReader::new(r1).lines();
            let init = next(&mut r).await;
            assert_eq!(init["method"], "initialize");
            assert_eq!(init["params"]["clientInfo"]["name"], "texo");
            until(&observed1, "configuration_applied").await;
            send(&mut ui, json!({"type":"select_permission_mode","mode":"full-access","remember":false})).await.unwrap();
            std::future::pending::<()>().await;
        };
        let outcome1 = tokio::time::timeout(Duration::from_secs(5), async {
            let mut no_hint = false;
            let runtime = run_with_state(
                &mut no_hint,
                &ANTIGRAVITY, "agy-fast-fa", agents.path(), &dir, agents.path(), &log,
                BufReader::new(read1), &mut write1, &mut panel_input, None, None, None, false, None,
            );
            tokio::pin!(scenario1);
            tokio::pin!(runtime);
            tokio::select! { res = &mut runtime => res, _ = &mut scenario1 => unreachable!() }
        })
        .await
        .unwrap();
        let carry = match outcome1.unwrap() {
            RunOutcome::Relaunch(carry) => carry,
            RunOutcome::Finished => panic!("expected immediate relaunch into full-access"),
        };
        assert!(carry.full_access);
        assert!(!dir.join(ANTIGRAVITY.record).exists(), "no abandoned session record should exist before relaunch");

        // Launch 2: starts directly in full-access, runs session/new once, saves full_access=true, confirms full-access.
        let (runtime2, fake2) = tokio::io::duplex(65536);
        let (read2, mut write2) = tokio::io::split(runtime2);
        let observed2 = buffer.clone();
        let (r2, mut w2) = tokio::io::split(fake2);
        let scenario2 = async {
            let mut r = BufReader::new(r2).lines();
            let init = next(&mut r).await;
            send(&mut w2, json!({"id":init["id"],"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true}}})).await.unwrap();
            let new_req = next(&mut r).await;
            assert_eq!(new_req["method"], "session/new");
            send(&mut w2, json!({"id":new_req["id"],"result":{
                "sessionId":"agy-direct-fa-1",
                "configOptions":[
                    {"id":"model","category":"model","currentValue":"m-1","options":[{"value":"m-1","name":"Model 1"}]},
                    {"id":"mode","category":"mode","type":"select","currentValue":"default","options":[
                        {"value":"default","name":"Default"},
                        {"value":"auto","name":"Auto"}
                    ]}
                ]
            }})).await.unwrap();
            let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
            while !events(&observed2).iter().any(|e| {
                e["type"] == "permission_mode_selected" && e["mode"] == "full-access" && e["pending"] == false
            }) {
                assert!(tokio::time::Instant::now() < deadline);
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
            ui.shutdown().await.unwrap();
            std::future::pending::<()>().await;
        };
        let outcome2 = tokio::time::timeout(Duration::from_secs(5), async {
            let mut no_hint = false;
            let runtime = run_with_state(
                &mut no_hint,
                &ANTIGRAVITY, "agy-fast-fa", agents.path(), &dir, agents.path(), &log,
                BufReader::new(read2), &mut write2, &mut panel_input, None, None, None, true, Some(carry),
            );
            tokio::pin!(scenario2);
            tokio::pin!(runtime);
            tokio::select! { res = &mut runtime => res, _ = &mut scenario2 => unreachable!() }
        })
        .await
        .unwrap();
        assert!(matches!(outcome2.unwrap(), RunOutcome::Finished));
        let saved: Value = serde_json::from_slice(&tokio::fs::read(dir.join(ANTIGRAVITY.record)).await.unwrap()).unwrap();
        assert_eq!(saved["session_id"], "agy-direct-fa-1");
        assert_eq!(saved["full_access"], true);
    }

    #[tokio::test]
    async fn grok_full_access_enables_yolo_mode_and_switches_back_cleanly() {
        let agents = tempfile::tempdir().unwrap();
        let dir = agents.path().join("grok-fa");
        let buffer = Arc::new(Mutex::new(Vec::new()));
        let log = EventLog::open(&dir, Sink::Buffer(buffer.clone())).await.unwrap();
        let (runtime, fake) = tokio::io::duplex(65536);
        let (read, mut write) = tokio::io::split(runtime);
        let (mut ui, input) = tokio::io::duplex(65536);
        let observed = buffer.clone();
        let scenario = async move {
            let (r, mut w) = tokio::io::split(fake);
            let mut r = BufReader::new(r).lines();
            let init = next(&mut r).await;
            send(&mut w, json!({"id":init["id"],"result":{
                "protocolVersion":1,
                "agentInfo":{"name":"grok","version":"1.0.70"},
                "agentCapabilities":{"loadSession":true}
            }})).await.unwrap();
            let new_req = next(&mut r).await;
            assert_eq!(new_req["method"], "session/new");
            assert_eq!(new_req["params"]["_meta"]["yoloMode"], false);
            send(&mut w, json!({"id":new_req["id"],"result":{"sessionId":"grok-fa-1"}})).await.unwrap();
            until_setup(&observed, "grok-fa-1").await;
            assert!(events(&observed).iter().any(|e| e["type"] == "permission_modes"
                && e["modes"].as_array().unwrap().iter().any(|m| m["id"] == "full-access")));

            send(&mut ui, json!({"type":"select_permission_mode","mode":"full-access","remember":false})).await.unwrap();
            let (yolo_notify, load_req) = loop {
                let msg = next(&mut r).await;
                if msg["method"] == "_x.ai/billing" {
                    send(&mut w, json!({"id":msg["id"],"result":{}})).await.unwrap();
                    continue;
                }
                if msg["method"] == "_x.ai/yolo_mode_changed" {
                    let load = next(&mut r).await;
                    break (msg, load);
                }
            };
            assert_eq!(yolo_notify["params"]["yolo_mode"], true);
            assert_eq!(yolo_notify["params"]["auto_mode"], false);
            assert_eq!(yolo_notify["params"]["permission_mode"], "full-access");
            assert_eq!(load_req["method"], "session/load");
            assert_eq!(load_req["params"]["_meta"]["yoloMode"], true);
            send(&mut w, json!({"id":load_req["id"],"result":{}})).await.unwrap();
            let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
            while !events(&observed).iter().any(|e| {
                e["type"] == "permission_mode_selected" && e["mode"] == "full-access" && e["pending"] == false
            }) {
                assert!(tokio::time::Instant::now() < deadline);
                tokio::time::sleep(Duration::from_millis(10)).await;
            }

            send(&mut ui, json!({"type":"select_permission_mode","mode":"ask","remember":false})).await.unwrap();
            let yolo_off = next(&mut r).await;
            assert_eq!(yolo_off["method"], "_x.ai/yolo_mode_changed");
            assert_eq!(yolo_off["params"]["yolo_mode"], false);
            let load_off = next(&mut r).await;
            assert_eq!(load_off["params"]["_meta"]["yoloMode"], false);
            send(&mut w, json!({"id":load_off["id"],"result":{}})).await.unwrap();
            let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
            while !events(&observed).iter().rev().take(3).any(|e| {
                e["type"] == "permission_mode_selected" && e["mode"] == "ask" && e["pending"] == false
            }) {
                assert!(tokio::time::Instant::now() < deadline);
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
            ui.shutdown().await.unwrap();
            std::future::pending::<()>().await;
        };
        let runtime = run_with(&GROK, "grok-fa", agents.path(), &dir, agents.path(), &log,
            BufReader::new(read), &mut write, BufReader::new(input), None);
        tokio::time::timeout(Duration::from_secs(5), async {
            tokio::pin!(scenario); tokio::pin!(runtime);
            tokio::select! { result = &mut runtime => result.unwrap(), _ = &mut scenario => unreachable!() }
        }).await.unwrap();
        assert!(crate::mode_memory::recalled(agents.path(), "grok").await.is_none());
    }

    #[tokio::test]
    async fn acp_host_full_access_leaves_plan_auto_approves_once_and_restores_manual_approval() {
        let agents = tempfile::tempdir().unwrap();
        let dir = agents.path().join("oc-fa");
        let buffer = Arc::new(Mutex::new(Vec::new()));
        let log = EventLog::open(&dir, Sink::Buffer(buffer.clone())).await.unwrap();
        let (runtime, fake) = tokio::io::duplex(65536);
        let (read, mut write) = tokio::io::split(runtime);
        let (mut ui, input) = tokio::io::duplex(65536);
        let observed = buffer.clone();
        let scenario = async move {
            let (r, mut w) = tokio::io::split(fake);
            let mut r = BufReader::new(r).lines();
            let init = next(&mut r).await;
            send(&mut w, json!({"id":init["id"],"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true}}})).await.unwrap();
            let new_req = next(&mut r).await;
            // Start in read-only plan mode to verify entering full-access switches ACP back to writable build.
            send(&mut w, json!({"id":new_req["id"],"result":{
                "sessionId":"oc-fa-1",
                "configOptions":[
                    {"id":"mode","category":"mode","type":"select","currentValue":"plan","options":[
                        {"value":"build","name":"Build"},
                        {"value":"plan","name":"Plan"}
                    ]}
                ]
            }})).await.unwrap();
            until_setup(&observed, "oc-fa-1").await;

            send(&mut ui, json!({"type":"select_permission_mode","mode":"full-access","remember":false})).await.unwrap();
            let switch_req = next(&mut r).await;
            assert_eq!(switch_req["method"], "session/set_config_option");
            assert_eq!(switch_req["params"]["value"], "build", "must leave plan mode when entering full-access");
            send(&mut w, json!({"id":switch_req["id"],"result":{"configOptions":[
                {"id":"mode","category":"mode","type":"select","currentValue":"build","options":[
                    {"value":"build","name":"Build"},
                    {"value":"plan","name":"Plan"}
                ]}
            ]}})).await.unwrap();
            let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
            while !events(&observed).iter().any(|e| {
                e["type"] == "permission_mode_selected" && e["mode"] == "full-access" && e["pending"] == false
            }) {
                assert!(tokio::time::Instant::now() < deadline);
                tokio::time::sleep(Duration::from_millis(10)).await;
            }

            // During a turn in full-access, session/request_permission is auto-approved with allow_once only.
            send(&mut ui, json!({"type":"prompt","text":"run shell"})).await.unwrap();
            let prompt = next(&mut r).await;
            assert_eq!(prompt["method"], "session/prompt");
            send(&mut w, json!({"id":"perm-auto","method":"session/request_permission","params":{
                "sessionId":"oc-fa-1",
                "toolCall":{"toolCallId":"t-1","kind":"execute","title":"ls"},
                "options":[
                    {"optionId":"always","kind":"allow_always","name":"Allow always"},
                    {"optionId":"once","kind":"allow_once","name":"Allow once"},
                    {"optionId":"no","kind":"reject_once","name":"Reject"}
                ]
            }})).await.unwrap();
            let reply = next(&mut r).await;
            assert_eq!(reply["id"], "perm-auto");
            assert_eq!(reply["result"]["outcome"]["outcome"], "selected");
            assert_eq!(reply["result"]["outcome"]["optionId"], "once", "never escalate to allow_always");
            assert!(!events(&observed).iter().any(|e| e["type"] == "approval_required"));
            send(&mut w, json!({"id":prompt["id"],"result":{"stopReason":"end_turn"}})).await.unwrap();
            until(&observed, "turn_completed").await;

            // Switch back out of full-access to build -> no ACP mode RPC needed since ACP is already in build,
            // and subsequent permission requests require manual approval again.
            send(&mut ui, json!({"type":"select_permission_mode","mode":"build","remember":false})).await.unwrap();
            let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
            while !events(&observed).iter().rev().take(3).any(|e| {
                e["type"] == "permission_mode_selected" && e["mode"] == "build" && e["pending"] == false
            }) {
                assert!(tokio::time::Instant::now() < deadline);
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
            send(&mut ui, json!({"type":"prompt","text":"second turn"})).await.unwrap();
            let prompt2 = next(&mut r).await;
            send(&mut w, json!({"id":"perm-manual","method":"session/request_permission","params":{
                "sessionId":"oc-fa-1",
                "toolCall":{"toolCallId":"t-2","kind":"execute","title":"rm"},
                "options":[{"optionId":"once","kind":"allow_once","name":"Allow once"}]
            }})).await.unwrap();
            until(&observed, "approval_required").await;
            let approval = events(&observed).into_iter().find(|e| e["type"] == "approval_required").unwrap();
            send(&mut ui, json!({"type":"approval","approval_id":approval["approval_id"],"decision":"allow_once"})).await.unwrap();
            let reply2 = next(&mut r).await;
            assert_eq!(reply2["id"], "perm-manual");
            send(&mut w, json!({"id":prompt2["id"],"result":{"stopReason":"end_turn"}})).await.unwrap();
            ui.shutdown().await.unwrap();
            std::future::pending::<()>().await;
        };
        let runtime = run_with(&OPENCODE, "oc-fa", agents.path(), &dir, agents.path(), &log,
            BufReader::new(read), &mut write, BufReader::new(input), None);
        tokio::time::timeout(Duration::from_secs(5), async {
            tokio::pin!(scenario); tokio::pin!(runtime);
            tokio::select! { result = &mut runtime => result.unwrap(), _ = &mut scenario => unreachable!() }
        }).await.unwrap();
        let saved: Value = serde_json::from_slice(&tokio::fs::read(dir.join(OPENCODE.record)).await.unwrap()).unwrap();
        assert!(saved.get("full_access").is_none());
        assert!(crate::mode_memory::recalled(agents.path(), "opencode").await.is_none());
    }

    #[tokio::test]
    async fn acp_vendor_without_native_modes_supports_synthetic_default_and_full_access() {
        let agents = tempfile::tempdir().unwrap();
        let dir = agents.path().join("kimi-fa");
        let buffer = Arc::new(Mutex::new(Vec::new()));
        let log = EventLog::open(&dir, Sink::Buffer(buffer.clone())).await.unwrap();
        let (runtime, fake) = tokio::io::duplex(65536);
        let (read, mut write) = tokio::io::split(runtime);
        let (mut ui, input) = tokio::io::duplex(65536);
        let observed = buffer.clone();
        let scenario = async move {
            let (r, mut w) = tokio::io::split(fake);
            let mut r = BufReader::new(r).lines();
            let init = next(&mut r).await;
            send(&mut w, json!({"id":init["id"],"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true}}})).await.unwrap();
            let new_req = next(&mut r).await;
            // Kimi/DeepSeek style: no ACP modes advertised at all.
            send(&mut w, json!({"id":new_req["id"],"result":{"sessionId":"kimi-fa-1"}})).await.unwrap();
            until_setup(&observed, "kimi-fa-1").await;
            assert!(events(&observed).iter().any(|e| e["type"] == "permission_modes"
                && e["modes"].as_array().unwrap().iter().any(|m| m["id"] == "default")
                && e["modes"].as_array().unwrap().iter().any(|m| m["id"] == "full-access")));

            send(&mut ui, json!({"type":"select_permission_mode","mode":"full-access","remember":false})).await.unwrap();
            let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
            while !events(&observed).iter().any(|e| {
                e["type"] == "permission_mode_selected" && e["mode"] == "full-access" && e["pending"] == false
            }) {
                assert!(tokio::time::Instant::now() < deadline);
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
            send(&mut ui, json!({"type":"prompt","text":"do it"})).await.unwrap();
            let prompt = next(&mut r).await;
            assert_eq!(prompt["method"], "session/prompt", "must not send unsupported session/set_mode");
            send(&mut w, json!({"id":"k-perm","method":"session/request_permission","params":{
                "sessionId":"kimi-fa-1",
                "toolCall":{"toolCallId":"k-1","kind":"execute","title":"echo hi"},
                "options":[{"optionId":"ok","kind":"allow_once","name":"Allow once"}]
            }})).await.unwrap();
            let reply = next(&mut r).await;
            assert_eq!(reply["id"], "k-perm");
            assert_eq!(reply["result"]["outcome"]["optionId"], "ok");
            send(&mut w, json!({"id":prompt["id"],"result":{"stopReason":"end_turn"}})).await.unwrap();
            until(&observed, "turn_completed").await;
            ui.shutdown().await.unwrap();
            std::future::pending::<()>().await;
        };
        let runtime = run_with(&KIMI, "kimi-fa", agents.path(), &dir, agents.path(), &log,
            BufReader::new(read), &mut write, BufReader::new(input), None);
        tokio::time::timeout(Duration::from_secs(5), async {
            tokio::pin!(scenario); tokio::pin!(runtime);
            tokio::select! { result = &mut runtime => result.unwrap(), _ = &mut scenario => unreachable!() }
        }).await.unwrap();
        let saved: Value = serde_json::from_slice(&tokio::fs::read(dir.join(KIMI.record)).await.unwrap()).unwrap();
        assert_eq!(saved["full_access"], true);
    }

    #[test]
    fn antigravity_turn_holds_and_converts_provider_warnings_while_releasing_prose() {
        let mut turn = Turn { antigravity: true, serial: 42, ..Turn::default() };

        // 1. Standalone network notice is held without emitting assistant_delta and converts cleanly.
        assert!(turn.update(&json!({
            "sessionUpdate": "agent_message_chunk",
            "content": {"type": "text", "text": "\n⚠ There was a network issue connecting to the server, please try again.\n"}
        })).is_empty());
        let failure = turn.take_antigravity_failure(false).unwrap();
        assert_eq!(failure.kind, "turn_failed");
        assert_eq!(failure.fields["code"], "network_error");
        assert_eq!(failure.fields["reason"], "transient_error");
        assert_eq!(
            failure.fields["message"],
            "There was a network issue connecting to the server, please try again."
        );
        assert!(turn.flush().is_empty());

        // 2. Prior prose flushes cleanly before a trailing error chunk.
        let delta = turn.update(&json!({
            "sessionUpdate": "agent_message_chunk",
            "content": {"type": "text", "text": "Checking logs."}
        }));
        assert_eq!(delta.len(), 1);
        assert_eq!(delta[0].kind, "assistant_delta");
        assert_eq!(delta[0].fields["text"], "Checking logs.");
        let trailing = turn.update(&json!({
            "sessionUpdate": "agent_message_chunk",
            "content": {"type": "text", "text": "\n⚠ There was a network issue connecting to the server, please try again.\n"}
        }));
        assert_eq!(trailing.len(), 1);
        assert_eq!(trailing[0].kind, "assistant_message");
        assert_eq!(trailing[0].fields["text"], "Checking logs.");
        let second_failure = turn.take_antigravity_failure(false).unwrap();
        assert_eq!(second_failure.fields["code"], "network_error");
        assert!(turn.flush().is_empty());

        // 3. Leading newline followed by normal prose releases once without duplication.
        assert!(turn.update(&json!({
            "sessionUpdate": "agent_message_chunk",
            "content": {"type": "text", "text": "\n"}
        })).is_empty());
        let released = turn.update(&json!({
            "sessionUpdate": "agent_message_chunk",
            "content": {"type": "text", "text": "Hello"}
        }));
        assert_eq!(released.len(), 1);
        assert_eq!(released[0].kind, "assistant_delta");
        assert_eq!(released[0].fields["text"], "\nHello");
        let flushed = turn.flush();
        assert_eq!(flushed.len(), 1);
        assert_eq!(flushed[0].fields["text"], "\nHello");

        // 4. Multi-paragraph prose starting with "\n⚠ " releases once "\n\n" proves it is prose.
        assert!(turn.update(&json!({
            "sessionUpdate": "agent_message_chunk",
            "content": {"type": "text", "text": "\n⚠ Note"}
        })).is_empty());
        let released_para = turn.update(&json!({
            "sessionUpdate": "agent_message_chunk",
            "content": {"type": "text", "text": "\n\nParagraph"}
        }));
        assert_eq!(released_para.len(), 1);
        assert_eq!(released_para[0].kind, "assistant_delta");
        assert_eq!(released_para[0].fields["text"], "\n⚠ Note\n\nParagraph");
        assert!(turn.take_antigravity_failure(false).is_none());
        let flushed_para = turn.flush();
        assert_eq!(flushed_para.len(), 1);
        assert_eq!(flushed_para[0].fields["text"], "\n⚠ Note\n\nParagraph");
    }
}
