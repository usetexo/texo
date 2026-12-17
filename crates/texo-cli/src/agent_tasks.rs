//! Provider task lifecycles, normalized for the native task popover. Tool-call
//! completion is not worker completion (notably Codex spawn and Claude background).
use crate::agent_panel::{Event, ev};
use indexmap::IndexMap;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    collections::{HashMap, HashSet, VecDeque},
    path::Path,
};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncSeekExt, BufReader};

#[derive(Clone, Default, Deserialize, Serialize)]
#[serde(default)]
struct Task {
    id: String,
    title: String,
    prompt: String,
    state: String,
    last_message: String,
    tool_id: String,
    run_id: String,
    background: bool,
}

fn text(v: &Value, key: &str) -> String {
    v[key].as_str().unwrap_or("").to_owned()
}
fn keep(dst: &mut String, src: &str) {
    if !src.trim().is_empty() {
        *dst = src.chars().take(12_000).collect();
        if src.chars().nth(12_000).is_some() {
            dst.push_str("… (content truncated)");
        }
    }
}
fn content(v: &Value) -> String {
    if let Some(s) = v.as_str() {
        return s.to_owned();
    }
    v.as_array()
        .into_iter()
        .flatten()
        .filter_map(|b| {
            b["text"]
                .as_str()
                .or_else(|| b.pointer("/content/text").and_then(Value::as_str))
        })
        .collect::<Vec<_>>()
        .join("\n")
}
fn live(state: &str) -> bool {
    matches!(state, "starting" | "running" | "waiting" | "idle")
}
fn status(raw: &str) -> &'static str {
    match raw {
        "pending" | "pendingInit" => "starting",
        "running" | "in_progress" | "active" => "running",
        "paused" | "idle" => "idle",
        "completed" => "completed",
        "failed" | "errored" | "systemError" => "failed",
        "killed" | "stopped" | "shutdown" => "stopped",
        "interrupted" | "cancelled" => "interrupted",
        _ => "unknown",
    }
}

fn codex_thread_status(v: &Value) -> &'static str {
    if v["type"] == "active"
        && v["activeFlags"].as_array().is_some_and(|flags| {
            flags
                .iter()
                .any(|f| f == "waitingOnApproval" || f == "waitingOnUserInput")
        })
    {
        "waiting"
    } else {
        status(&text(v, "type"))
    }
}

#[derive(Default)]
pub(crate) struct Tasks {
    tasks: IndexMap<String, Task>,
    calls: HashMap<String, Value>,
    background: HashSet<String>,
    pending_antigravity_specs: VecDeque<(String, String)>,
    subagent_file_sizes: HashMap<String, u64>,
    last: Option<Value>,
    dirty: bool,
}

impl Tasks {
    /// Runtime restart is different from reconnecting a panel: historical live
    /// states need fresh provider evidence. Terminal results remain useful.
    pub(crate) async fn restore(dir: &Path, provider: &str) -> Self {
        let mut result = Self::default();
        let Ok(file) = tokio::fs::File::open(dir.join("events.jsonl")).await else {
            return result;
        };
        let mut lines = BufReader::new(file).lines();
        while let Ok(Some(line)) = lines.next_line().await {
            let Ok(v) = serde_json::from_str::<Value>(&line) else {
                continue;
            };
            if v["type"] == "tasks_updated" && v["provider"] == provider {
                if let Ok(tasks) = serde_json::from_value::<Vec<Task>>(v["tasks"].clone()) {
                    result.tasks = tasks
                        .into_iter()
                        .map(|task| (task.id.clone(), task))
                        .collect();
                }
            }
        }
        result.unconfirmed();
        result
    }

    pub(crate) fn has_live(&self) -> bool {
        self.tasks.values().any(|t| live(&t.state))
    }

    pub(crate) fn terminal_ids(&self) -> Vec<String> {
        self.tasks
            .iter()
            .filter(|(_, t)| !live(&t.state) && t.state != "unknown")
            .map(|(id, _)| id.clone())
            .collect()
    }

    pub(crate) fn unconfirmed(&mut self) {
        for task in self.tasks.values_mut().filter(|t| live(&t.state)) {
            task.state = "unknown".into();
            self.dirty = true;
        }
    }

    pub(crate) fn snapshot(&mut self, provider: &str) -> Option<Event> {
        self.dirty = false;
        // Keep every live worker, plus the latest 100 finished/unknown tasks.
        let old: Vec<String> = self
            .tasks
            .values()
            .rev()
            .filter(|t| !live(&t.state))
            .skip(100)
            .map(|t| t.id.clone())
            .collect();
        for id in old {
            self.tasks.shift_remove(&id);
        }
        let tasks: Vec<Value> = self
            .tasks
            .values()
            .map(|t| {
                let mut v = serde_json::to_value(t).expect("task serializes");
                v["read_only"] = json!(true);
                if provider == "claude" && live(&t.state) {
                    v["can_stop"] = json!(true);
                }
                v
            })
            .collect();
        let fields = json!({"provider":provider,"tasks":tasks});
        if self.last.as_ref() == Some(&fields) {
            return None;
        }
        self.last = Some(fields.clone());
        Some(ev("tasks_updated", fields))
    }

    pub(crate) fn updates(&mut self, provider: &str) -> Option<Event> {
        if !self.dirty {
            return None;
        }
        self.snapshot(provider)
    }

    fn task(&mut self, id: &str) -> &mut Task {
        self.dirty = true;
        self.tasks.entry(id.to_owned()).or_insert_with(|| Task {
            id: id.into(),
            state: "unknown".into(),
            ..Task::default()
        })
    }

    /// Claude stream-json task_* events are the authority. Agent tool input only
    /// enriches an identified task; TaskCreate (the model's todo list) is unrelated.
    pub(crate) fn claude(&mut self, line: &Value) {
        if line["type"] == "system" {
            let subtype = text(line, "subtype");
            if subtype == "background_tasks_changed" {
                let Some(entries) = line["tasks"].as_array() else {
                    return;
                };
                let mut current = HashSet::new();
                for entry in entries {
                    let id = text(entry, "task_id");
                    if id.is_empty() {
                        continue;
                    }
                    current.insert(id.clone());
                    self.claude_task(entry, "background");
                }
                // Absence proves only that it left the background set. Wait for
                // the terminal event to distinguish success, failure and stop.
                for id in self.background.difference(&current) {
                    if let Some(task) = self.tasks.get_mut(id).filter(|t| live(&t.state)) {
                        task.state = "unknown".into();
                        self.dirty = true;
                    }
                }
                self.background = current;
            } else if matches!(
                subtype.as_str(),
                "task_started" | "task_progress" | "task_updated" | "task_notification"
            ) {
                self.claude_task(line, &subtype);
            }
            return;
        }
        let parent = text(line, "parent_tool_use_id");
        if !parent.is_empty() {
            if line["type"] == "assistant" {
                if let Some(task) = self.tasks.values_mut().find(|t| t.tool_id == parent) {
                    keep(
                        &mut task.last_message,
                        &content(&line["message"]["content"]),
                    );
                    self.dirty = true;
                }
            }
            return;
        }
        for block in line["message"]["content"].as_array().into_iter().flatten() {
            if block["type"] == "tool_use"
                && matches!(block["name"].as_str(), Some("Agent" | "Task"))
            {
                let id = text(block, "id");
                self.calls.insert(id.clone(), block["input"].clone());
                if let Some(task) = self.tasks.values_mut().find(|t| t.tool_id == id) {
                    keep(&mut task.prompt, &text(&block["input"], "prompt"));
                    keep(&mut task.title, &text(&block["input"], "description"));
                    self.dirty = true;
                }
            } else if block["type"] == "tool_result" {
                let id = text(block, "tool_use_id");
                if let Some(task) = self.tasks.values_mut().find(|t| t.tool_id == id) {
                    // Background launch acknowledgements are not the result.
                    if !task.background && live(&task.state) {
                        task.state = if block["is_error"] == true {
                            "failed"
                        } else {
                            "completed"
                        }
                        .into();
                        keep(&mut task.last_message, &content(&block["content"]));
                        self.dirty = true;
                    }
                }
                self.calls.remove(&id);
            }
        }
    }

    fn claude_task(&mut self, v: &Value, kind: &str) {
        let id = text(v, "task_id");
        if id.is_empty() {
            return;
        }
        let call = self
            .calls
            .get(&text(v, "tool_use_id"))
            .cloned()
            .unwrap_or(Value::Null);
        let task = self.task(&id);
        let run = text(v, "run_id");
        if !run.is_empty() && !task.run_id.is_empty() && run < task.run_id {
            return;
        }
        let new_run = !run.is_empty() && run != task.run_id;
        if new_run {
            task.last_message.clear();
        }
        keep(&mut task.run_id, &run);
        keep(&mut task.tool_id, &text(v, "tool_use_id"));
        keep(&mut task.prompt, &text(&call, "prompt"));
        keep(&mut task.prompt, &text(v, "prompt"));
        if kind != "task_progress" {
            keep(&mut task.title, &text(v, "description"));
        }
        if task.title.is_empty() {
            keep(&mut task.title, &text(&call, "description"));
        }
        match kind {
            "task_started" | "background" => {
                if new_run
                    || (kind == "task_started" && run.is_empty())
                    || matches!(task.state.as_str(), "unknown" | "starting")
                {
                    task.state = "running".into();
                }
                task.background = kind == "background"
                    || v["is_backgrounded"] == true
                    || call["run_in_background"] == true;
            }
            "task_progress" => {
                if new_run || matches!(task.state.as_str(), "unknown" | "starting") {
                    task.state = "running".into();
                }
                let summary = text(v, "summary");
                let tool = text(v, "last_tool_name");
                let message = if !summary.is_empty() {
                    summary
                } else if !tool.is_empty() {
                    format!("Using {tool}")
                } else {
                    text(v, "description")
                };
                keep(&mut task.last_message, &message);
            }
            "task_updated" => {
                let patch = &v["patch"];
                if patch["status"].is_string() {
                    task.state = status(&text(patch, "status")).into();
                }
                keep(&mut task.title, &text(patch, "description"));
                keep(&mut task.last_message, &text(patch, "error"));
                if let Some(b) = patch["is_backgrounded"].as_bool() {
                    task.background = b;
                }
            }
            "task_notification" => {
                task.state = status(&text(v, "status")).into();
                keep(&mut task.last_message, &text(v, "summary"));
            }
            _ => {}
        }
    }

    pub(crate) fn codex_history(&mut self, thread: &Value) {
        if thread["turns"].as_array().is_none_or(Vec::is_empty) {
            return;
        }
        for turn in thread["turns"].as_array().into_iter().flatten() {
            for item in turn["items"].as_array().into_iter().flatten() {
                self.codex_call(item);
            }
        }
        self.unconfirmed();
    }

    pub(crate) fn codex(&mut self, root: Option<&str>, method: &str, p: &Value) {
        if method == "thread/started" {
            let t = &p["thread"];
            let parent = t["parentThreadId"].as_str().or_else(|| {
                t.pointer("/source/subAgent/thread_spawn/parent_thread_id")
                    .and_then(Value::as_str)
            });
            if parent.is_some_and(|id| Some(id) == root || self.tasks.contains_key(id)) {
                let id = text(t, "id");
                if id.is_empty() {
                    return;
                }
                let task = self.task(&id);
                keep(&mut task.title, &text(t, "agentRole"));
                keep(&mut task.title, &text(t, "agentNickname"));
                keep(&mut task.prompt, &text(t, "preview"));
                task.state = codex_thread_status(&t["status"]).into();
            }
            return;
        }
        let id = text(p, "threadId");
        let own = id.is_empty() || Some(id.as_str()) == root;
        let child = self.tasks.contains_key(&id);
        if !own && !child {
            return;
        }
        if matches!(method, "item/started" | "item/completed") {
            self.codex_call(&p["item"]);
        }
        if !child
            || !matches!(
                method,
                "thread/name/updated"
                    | "thread/status/changed"
                    | "turn/started"
                    | "turn/completed"
                    | "item/completed"
            )
        {
            return;
        }
        let task = self.task(&id);
        match method {
            "thread/name/updated" => keep(&mut task.title, &text(p, "name")),
            "thread/status/changed" => {
                let state = codex_thread_status(&p["status"]);
                // A terminal child often also becomes idle/notLoaded; don't lose its result.
                if live(&task.state) || task.state == "unknown" || state == "running" {
                    task.state = state.into();
                }
            }
            "turn/started" => task.state = "running".into(),
            "turn/completed" => {
                task.state = status(&text(&p["turn"], "status")).into();
                keep(
                    &mut task.last_message,
                    &text(&p["turn"]["error"], "message"),
                );
            }
            "item/completed" if p["item"]["type"] == "agentMessage" => {
                keep(&mut task.last_message, &text(&p["item"], "text"))
            }
            _ => {}
        }
    }

    fn codex_call(&mut self, item: &Value) {
        if item["type"] != "collabAgentToolCall" {
            return;
        }
        let spawn = item["tool"] == "spawnAgent";
        for id in item["receiverThreadIds"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(Value::as_str)
        {
            if !spawn {
                continue;
            }
            let task = self.task(id);
            keep(&mut task.prompt, &text(item, "prompt"));
            // item.status describes dispatch, not the spawned agent.
        }
        if let Some(states) = item["agentsStates"].as_object() {
            for (id, state) in states {
                // sendMessage can target the parent; only spawn introduces workers.
                if !spawn && !self.tasks.contains_key(id) {
                    continue;
                }
                let task = self.task(id);
                task.state = status(&text(state, "status")).into();
                keep(&mut task.last_message, &text(state, "message"));
            }
        }
    }

    /// OpenCode ACP task tools are synchronous: their tool result is the child
    /// result. Kind alone (think) is not sufficient to identify a task.
    pub(crate) fn opencode(&mut self, update: &Value) {
        if !matches!(
            update["sessionUpdate"].as_str(),
            Some("tool_call" | "tool_call_update")
        ) {
            return;
        }
        let id = text(update, "toolCallId");
        if id.is_empty() {
            return;
        }
        let call = self.calls.entry(id.clone()).or_insert_with(|| json!({}));
        for (key, value) in update.as_object().into_iter().flatten() {
            if !value.is_null() {
                call[key] = value.clone();
            }
        }
        let task_call = call["title"] == "task"
            || (call["kind"] == "think" && call["rawInput"]["subagent_type"].is_string());
        if task_call || self.tasks.contains_key(&id) {
            let call = call.clone();
            let task = self.task(&id);
            keep(&mut task.prompt, &text(&call["rawInput"], "prompt"));
            keep(&mut task.title, &text(&call["rawInput"], "description"));
            if task.title.is_empty() && call["title"] != "task" {
                keep(&mut task.title, &text(&call, "title"));
            }
            task.state = status(&text(&call, "status")).into();
            let output = call["rawOutput"]
                .as_str()
                .map(str::to_owned)
                .or_else(|| call["rawOutput"]["output"].as_str().map(str::to_owned))
                .unwrap_or_else(|| content(&call["content"]));
            keep(&mut task.last_message, &output);
        }
        if matches!(update["status"].as_str(), Some("completed" | "failed")) {
            self.calls.remove(&id);
        }
    }

    pub(crate) fn finish_opencode(&mut self, interrupted: bool) {
        for task in self.tasks.values_mut().filter(|t| live(&t.state)) {
            task.state = if interrupted {
                "interrupted"
            } else {
                "unknown"
            }
            .into();
            self.dirty = true;
        }
        self.calls.clear();
    }

    /// Antigravity ACP `tool_call` / `tool_call_update` tracking for `invoke_subagent`,
    /// `send_message`, and `manage_subagents`. Tool completion of `invoke_subagent`
    /// means the subagent was launched in the background (`running`), not completed.
    pub(crate) fn antigravity_acp(&mut self, update: &Value) {
        if !matches!(
            update["sessionUpdate"].as_str(),
            Some("tool_call" | "tool_call_update")
        ) {
            return;
        }
        let id = text(update, "toolCallId");
        if id.is_empty() {
            return;
        }
        let call = self.calls.entry(id.clone()).or_insert_with(|| json!({}));
        for (key, value) in update.as_object().into_iter().flatten() {
            if !value.is_null() {
                call[key] = value.clone();
            }
        }
        let call = call.clone();
        let raw_title = text(&call, "title");
        let name = raw_title.strip_prefix("Run ").unwrap_or(&raw_title);
        let input = &call["rawInput"];
        let st = text(&call, "status");

        let is_invoke = name == "invoke_subagent"
            || (input["TypeName"].is_string() && input["Prompt"].is_string());
        if is_invoke {
            let role = ag_str(&input["Role"]);
            let kind = ag_str(&input["TypeName"]);
            let title = if !role.is_empty() { role } else { kind };
            let prompt = ag_str(&input["Prompt"]);
            match st.as_str() {
                "completed" => {
                    let output_text = acp_output_text(&call);
                    if let Some(cid) = extract_subagent_conversation_id(&call["rawOutput"])
                        .or_else(|| extract_subagent_conversation_id(&Value::String(output_text.clone())))
                    {
                        self.promote_antigravity_subagent(&id, &cid, &title, &prompt);
                    } else if let Some(promoted_id) = self
                        .tasks
                        .iter()
                        .find(|(k, t)| *k != &id && t.tool_id == id)
                        .map(|(k, _)| k.clone())
                    {
                        let task = self.task(&promoted_id);
                        keep(&mut task.title, &title);
                        keep(&mut task.prompt, &prompt);
                    } else if let Some(task) = self.tasks.get_mut(&id) {
                        task.state = "running".into();
                        task.background = true;
                        keep(&mut task.title, &title);
                        keep(&mut task.prompt, &prompt);
                        if task.last_message.is_empty() {
                            keep(&mut task.last_message, "Subagent started; running…");
                        }
                        self.dirty = true;
                    }
                    self.calls.remove(&id);
                }
                "failed" | "cancelled" => {
                    if let Some(task) = self.tasks.get_mut(&id) {
                        task.state = status(&st).into();
                        keep(&mut task.last_message, &acp_output_text(&call));
                        self.dirty = true;
                    }
                    self.calls.remove(&id);
                }
                _ => {
                    if let Some(promoted_id) = self
                        .tasks
                        .iter()
                        .find(|(k, t)| *k != &id && t.tool_id == id)
                        .map(|(k, _)| k.clone())
                    {
                        let task = self.task(&promoted_id);
                        keep(&mut task.title, &title);
                        keep(&mut task.prompt, &prompt);
                    } else {
                        let task = self.task(&id);
                        task.tool_id = id.clone();
                        task.background = true;
                        keep(&mut task.title, &title);
                        keep(&mut task.prompt, &prompt);
                        if matches!(task.state.as_str(), "unknown" | "") {
                            task.state = "starting".into();
                        }
                        if task.last_message.is_empty() {
                            keep(&mut task.last_message, "Starting subagent…");
                        }
                    }
                }
            }
            return;
        }

        if name == "send_message" {
            let recipient = ag_str(&input["Recipient"]);
            if !recipient.is_empty() && self.tasks.contains_key(&recipient) {
                let task = self.task(&recipient);
                task.state = "running".into();
                keep(&mut task.last_message, "Follow-up message sent; continuing…");
            }
            if matches!(st.as_str(), "completed" | "failed" | "cancelled") {
                self.calls.remove(&id);
            }
            return;
        }

        if name == "manage_subagents" {
            let action = ag_str(&input["Action"]);
            if action == "kill_all" && st == "completed" {
                self.stop_all_live_antigravity();
            } else if action == "kill" && st == "completed" {
                for cid in ag_string_list(&input["ConversationIds"]) {
                    self.stop_antigravity_subagent(&cid);
                }
            } else if action == "list" && st == "completed" {
                self.reconcile_antigravity_subagent_list(&acp_output_text(&call));
            }
            if matches!(st.as_str(), "completed" | "failed" | "cancelled") {
                self.calls.remove(&id);
            }
            return;
        }

        if matches!(st.as_str(), "completed" | "failed" | "cancelled") {
            self.calls.remove(&id);
        }
    }

    /// Observe parent `transcript.jsonl` steps so Antigravity subagents stay accurate
    /// across autonomous wake-ups (where ACP stops emitting `session/update`) and reconnects.
    pub(crate) fn antigravity_transcript_step(&mut self, step: &Value) {
        let step_type = step["type"].as_str().unwrap_or("");
        let step_status = step["status"].as_str().unwrap_or("");
        let body = step["content"].as_str().unwrap_or("");

        match step_type {
            "PLANNER_RESPONSE" => {
                for tc in step["tool_calls"].as_array().into_iter().flatten() {
                    let name = tc["name"].as_str().unwrap_or("");
                    let args = &tc["args"];
                    if name == "invoke_subagent" {
                        let role = ag_str(&args["Role"]);
                        let kind = ag_str(&args["TypeName"]);
                        let title = if !role.is_empty() { role } else { kind };
                        let prompt = ag_str(&args["Prompt"]);
                        self.pending_antigravity_specs.push_back((title, prompt));
                    } else if name == "send_message" {
                        let recipient = ag_str(&args["Recipient"]);
                        if !recipient.is_empty() && self.tasks.contains_key(&recipient) {
                            let task = self.task(&recipient);
                            task.state = "running".into();
                            keep(&mut task.last_message, "Follow-up message sent; continuing…");
                        }
                    } else if name == "manage_subagents" {
                        let action = ag_str(&args["Action"]);
                        if action == "kill_all" {
                            self.stop_all_live_antigravity();
                        } else if action == "kill" {
                            for cid in ag_string_list(&args["ConversationIds"]) {
                                self.stop_antigravity_subagent(&cid);
                            }
                        }
                    }
                }
            }
            "GENERIC" if step_status == "DONE" => {
                if body.contains("Created the following subagent:")
                    && let Some(cid) = extract_subagent_conversation_id(&step["content"])
                {
                    let (title, prompt) = self
                        .pending_antigravity_specs
                        .pop_front()
                        .unwrap_or_default();
                    let provisional = self
                        .tasks
                        .iter()
                        .find(|(k, t)| {
                            *k != &cid
                                && ((t.tool_id == **k
                                    && matches!(t.state.as_str(), "starting" | "running"))
                                    || t.state == "starting")
                                && (title.is_empty() || t.title == title || t.title.is_empty())
                        })
                        .map(|(k, _)| k.clone());
                    if let Some(old_id) = provisional {
                        self.promote_antigravity_subagent(&old_id, &cid, &title, &prompt);
                    } else {
                        let task = self.task(&cid);
                        task.background = true;
                        keep(&mut task.title, &title);
                        keep(&mut task.prompt, &prompt);
                        if matches!(task.state.as_str(), "unknown" | "starting" | "") {
                            task.state = "running".into();
                        }
                        if task.last_message.is_empty() {
                            keep(&mut task.last_message, "Subagent started; running…");
                        }
                    }
                } else if body.contains("conversationId") {
                    self.reconcile_antigravity_subagent_list(body);
                }
            }
            "SYSTEM_MESSAGE" => {
                if let Some(sender) = extract_sender(body)
                    && self.tasks.contains_key(sender)
                {
                    let reply = extract_system_message_content(body);
                    let task = self.task(sender);
                    task.state = "completed".into();
                    if !reply.is_empty() {
                        keep(&mut task.last_message, &reply);
                    }
                }
            }
            _ => {}
        }
    }

    /// Read the tail of each live Antigravity subagent's own local `transcript.jsonl`
    /// to show real-time tool/progress activity inside the subagent popover.
    pub(crate) async fn poll_antigravity_subagents(&mut self, brain_root: &Path) {
        let live_ids: Vec<String> = self
            .tasks
            .values()
            .filter(|t| {
                live(&t.state)
                    && texo_proto::model::valid_agent_id(&t.id)
                    && !t.id.contains("..")
            })
            .map(|t| t.id.clone())
            .collect();

        for id in live_ids {
            let path = brain_root
                .join(&id)
                .join(".system_generated/logs/transcript.jsonl");
            let Ok(meta) = tokio::fs::metadata(&path).await else {
                continue;
            };
            let len = meta.len();
            if len == 0 || self.subagent_file_sizes.get(&id).copied() == Some(len) {
                continue;
            }
            let Ok(mut file) = tokio::fs::File::open(&path).await else {
                continue;
            };
            let start = len.saturating_sub(64 * 1024);
            if file.seek(std::io::SeekFrom::Start(start)).await.is_err() {
                continue;
            }
            let mut bytes = Vec::new();
            if file.take(len - start).read_to_end(&mut bytes).await.is_err() {
                continue;
            }
            self.subagent_file_sizes.insert(id.clone(), len);
            let raw = String::from_utf8_lossy(&bytes);
            let lines = if start > 0 {
                raw.split_once('\n').map(|(_, rest)| rest).unwrap_or("")
            } else {
                raw.as_ref()
            };
            let mut latest_activity: Option<(&'static str, String)> = None;
            for line in lines.lines() {
                let trimmed = line.trim();
                if trimmed.is_empty() {
                    continue;
                }
                let Ok(step) = serde_json::from_str::<Value>(trimmed) else {
                    continue;
                };
                match step["type"].as_str().unwrap_or("") {
                    "ERROR_MESSAGE" => {
                        let msg = step["content"]
                            .as_str()
                            .or_else(|| step["error"].as_str())
                            .unwrap_or("Subagent execution failed")
                            .trim()
                            .to_owned();
                        latest_activity = Some(("failed", msg));
                    }
                    "PLANNER_RESPONSE" => {
                        if let Some(calls) = step["tool_calls"].as_array()
                            && !calls.is_empty()
                        {
                            let mut names: Vec<&str> = Vec::new();
                            for c in calls {
                                if let Some(n) = c["name"].as_str()
                                    && !names.contains(&n)
                                {
                                    names.push(n);
                                    if names.len() == 3 {
                                        break;
                                    }
                                }
                            }
                            if !names.is_empty() {
                                latest_activity =
                                    Some(("running", format!("Using {}", names.join(", "))));
                            }
                        } else if let Some(text) = step["content"].as_str()
                            && !text.trim().is_empty()
                        {
                            latest_activity = Some(("running", text.trim().to_owned()));
                        }
                    }
                    _ => {}
                }
            }
            if let Some((new_state, msg)) = latest_activity
                && let Some(task) = self.tasks.get_mut(&id)
                && live(&task.state)
            {
                if task.state != new_state {
                    task.state = new_state.into();
                    self.dirty = true;
                }
                if !msg.is_empty() && task.last_message != msg {
                    keep(&mut task.last_message, &msg);
                    self.dirty = true;
                }
            }
        }
    }

    fn promote_antigravity_subagent(
        &mut self,
        provisional_id: &str,
        cid: &str,
        title: &str,
        prompt: &str,
    ) {
        let existing = if provisional_id != cid {
            self.tasks.shift_remove(provisional_id)
        } else {
            None
        };
        if existing.is_some() {
            self.dirty = true;
        }
        let task = self.task(cid);
        if let Some(prev) = existing {
            if task.title.is_empty() {
                task.title = prev.title;
            }
            if task.prompt.is_empty() {
                task.prompt = prev.prompt;
            }
            if task.tool_id.is_empty() {
                task.tool_id = prev.tool_id;
            }
        }
        task.background = true;
        if task.tool_id.is_empty() {
            task.tool_id = provisional_id.to_owned();
        }
        keep(&mut task.title, title);
        keep(&mut task.prompt, prompt);
        if matches!(task.state.as_str(), "unknown" | "starting" | "") {
            task.state = "running".into();
        }
        if task.last_message.is_empty() || matches!(task.last_message.as_str(), "Starting subagent…" | "正在启动子 Agent…") {
            keep(&mut task.last_message, "Subagent started; running…");
        }
    }

    fn stop_antigravity_subagent(&mut self, cid: &str) {
        if let Some(task) = self.tasks.get_mut(cid)
            && live(&task.state)
        {
            task.state = "stopped".into();
            self.dirty = true;
        }
    }

    fn stop_all_live_antigravity(&mut self) {
        for task in self.tasks.values_mut().filter(|t| live(&t.state)) {
            task.state = "stopped".into();
            self.dirty = true;
        }
    }

    fn reconcile_antigravity_subagent_list(&mut self, body: &str) {
        let Some(start) = body.find('[') else { return };
        let Some(end) = body.rfind(']') else { return };
        if end <= start {
            return;
        }
        let Ok(items) = serde_json::from_str::<Vec<Value>>(&body[start..=end]) else {
            return;
        };
        for item in items {
            let cid = text(&item, "conversationId");
            if cid.is_empty() {
                continue;
            }
            let raw_state = text(&item, "state");
            let mapped = match raw_state.to_ascii_lowercase().as_str() {
                "working" | "running" | "active" => "running",
                "waiting" | "idle" => "idle",
                "completed" | "done" => "completed",
                "failed" | "error" => "failed",
                "killed" | "stopped" => "stopped",
                _ => continue,
            };
            let task = self.task(&cid);
            task.background = true;
            keep(&mut task.title, &text(&item, "role"));
            if live(&task.state) || task.state == "unknown" || mapped == "running" {
                task.state = mapped.into();
            }
        }
    }
}

fn ag_str(v: &Value) -> String {
    let Some(raw) = v.as_str() else {
        return String::new();
    };
    let trimmed = raw.trim();
    if trimmed.starts_with('"') && trimmed.ends_with('"') && trimmed.len() >= 2 {
        serde_json::from_str::<String>(trimmed).unwrap_or_else(|_| trimmed[1..trimmed.len() - 1].to_owned())
    } else {
        trimmed.to_owned()
    }
}

fn ag_string_list(v: &Value) -> Vec<String> {
    if let Some(arr) = v.as_array() {
        return arr.iter().map(ag_str).filter(|s| !s.is_empty()).collect();
    }
    let s = ag_str(v);
    if s.starts_with('[')
        && let Ok(arr) = serde_json::from_str::<Vec<Value>>(&s)
    {
        return arr.iter().map(ag_str).filter(|s| !s.is_empty()).collect();
    }
    Vec::new()
}

fn acp_output_text(call: &Value) -> String {
    call["rawOutput"]
        .as_str()
        .map(str::to_owned)
        .or_else(|| call["rawOutput"]["output"].as_str().map(str::to_owned))
        .unwrap_or_else(|| content(&call["content"]))
}

pub(crate) fn extract_subagent_conversation_id(v: &Value) -> Option<String> {
    if let Some(cid) = v["conversationId"].as_str().filter(|s| !s.trim().is_empty()) {
        return Some(cid.trim().to_owned());
    }
    let raw = v.as_str()?;
    let start = raw.find('{')?;
    let end = raw.rfind('}')?;
    if end <= start {
        return None;
    }
    let parsed: Value = serde_json::from_str(&raw[start..=end]).ok()?;
    parsed["conversationId"]
        .as_str()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
}

fn extract_sender(body: &str) -> Option<&str> {
    let start = body.find("sender=")? + "sender=".len();
    body[start..].split_whitespace().next()
}

fn extract_system_message_content(body: &str) -> String {
    let Some(pos) = body.find(" content=") else {
        return String::new();
    };
    let rest = &body[pos + " content=".len()..];
    rest.split("</SYSTEM_MESSAGE>")
        .next()
        .unwrap_or(rest)
        .trim()
        .to_owned()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn claude_background_ack_and_late_run_cannot_finish_current_worker() {
        let mut tasks = Tasks::default();
        tasks.claude(&json!({"type":"assistant","message":{"content":[{"type":"tool_use","id":"call","name":"Agent","input":{"prompt":"Read the renderer","description":"Renderer","run_in_background":true}}]}}));
        tasks.claude(&json!({"type":"system","subtype":"task_started","task_id":"worker","tool_use_id":"call","run_id":"02","description":"Renderer"}));
        tasks.claude(&json!({"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"call","content":"Launched"}]}}));
        assert_eq!(tasks.tasks["worker"].state, "running");
        assert_eq!(tasks.tasks["worker"].prompt, "Read the renderer");
        tasks.claude(&json!({"type":"system","subtype":"task_notification","task_id":"worker","run_id":"01","status":"completed","summary":"old result"}));
        assert_eq!(tasks.tasks["worker"].state, "running");
        tasks.claude(&json!({"type":"assistant","parent_tool_use_id":"call","message":{"content":[{"type":"text","text":"Checking collisions"}]}}));
        assert_eq!(tasks.tasks["worker"].last_message, "Checking collisions");
        tasks.claude(&json!({"type":"system","subtype":"task_updated","task_id":"worker","run_id":"02","patch":{"status":"failed","error":"broken renderer"}}));
        assert_eq!(tasks.tasks["worker"].state, "failed");
        assert_eq!(tasks.tasks["worker"].last_message, "broken renderer");
        assert_eq!(tasks.tasks.len(), 1);
    }

    #[test]
    fn claude_background_removal_needs_terminal_evidence() {
        let mut tasks = Tasks::default();
        tasks.claude(&json!({"type":"system","subtype":"background_tasks_changed","tasks":[{"task_id":"bash","description":"Build app"}]}));
        assert_eq!(tasks.tasks["bash"].state, "running");
        tasks.claude(&json!({"type":"system","subtype":"background_tasks_changed","tasks":[]}));
        assert_eq!(tasks.tasks["bash"].state, "unknown");
        tasks.claude(&json!({"type":"system","subtype":"task_notification","task_id":"bash","status":"stopped","summary":"Cancelled"}));
        assert_eq!(tasks.tasks["bash"].state, "stopped");
        let snapshot = tasks.snapshot("claude").unwrap();
        assert_eq!(snapshot.fields["tasks"][0]["read_only"], true);
        assert!(tasks.snapshot("claude").is_none());
    }

    #[test]
    fn codex_dispatch_wait_and_child_updates_share_one_task() {
        let mut tasks = Tasks::default();
        tasks.codex(Some("root"), "item/completed", &json!({"threadId":"root","item":{
            "type":"collabAgentToolCall","tool":"spawnAgent","status":"completed","prompt":"Review code",
            "receiverThreadIds":["child"],"agentsStates":{"child":{"status":"running"}}}}));
        assert_eq!(tasks.tasks["child"].state, "running");
        tasks.codex(Some("root"), "thread/started", &json!({"thread":{"id":"child","parentThreadId":"root","agentNickname":"Reviewer","status":{"type":"active"}}}));
        tasks.codex(
            Some("root"),
            "item/completed",
            &json!({"threadId":"child","item":{"type":"agentMessage","text":"Found a race"}}),
        );
        assert_eq!(tasks.tasks["child"].title, "Reviewer");
        assert_eq!(tasks.tasks["child"].last_message, "Found a race");
        tasks.codex(Some("root"), "item/completed", &json!({"threadId":"root","item":{
            "type":"collabAgentToolCall","tool":"wait","status":"completed","receiverThreadIds":["child"],
            "agentsStates":{"child":{"status":"completed","message":"Review done"}}}}));
        tasks.codex(
            Some("root"),
            "thread/status/changed",
            &json!({"threadId":"child","status":{"type":"idle"}}),
        );
        assert_eq!(tasks.tasks["child"].state, "completed");
        assert_eq!(tasks.tasks.len(), 1);
        tasks.codex(Some("root"), "item/completed", &json!({"threadId":"child","item":{
            "type":"collabAgentToolCall","tool":"sendMessage","agentsStates":{"root":{"status":"running"}}}}));
        assert!(!tasks.tasks.contains_key("root"));
    }

    #[test]
    fn opencode_sparse_updates_ignore_non_task_thinking_and_keep_result() {
        let mut tasks = Tasks::default();
        tasks.opencode(&json!({"sessionUpdate":"tool_call","toolCallId":"normal","kind":"think","title":"Reason","status":"in_progress"}));
        assert!(tasks.tasks.is_empty());
        tasks.opencode(&json!({"sessionUpdate":"tool_call","toolCallId":"child","kind":"think","title":"task","status":"pending"}));
        tasks.opencode(&json!({"sessionUpdate":"tool_call_update","toolCallId":"child","status":"in_progress","rawInput":{"description":"Renderer","prompt":"Implement renderer","subagent_type":"general"}}));
        tasks.opencode(&json!({"sessionUpdate":"tool_call_update","toolCallId":"child","status":"completed","rawOutput":{"output":"Done","metadata":{"sessionId":"session-child"}}}));
        assert_eq!(tasks.tasks["child"].prompt, "Implement renderer");
        assert_eq!(tasks.tasks["child"].state, "completed");
        assert_eq!(tasks.tasks["child"].last_message, "Done");
        tasks.finish_opencode(true);
        assert_eq!(tasks.tasks["child"].state, "completed");
        tasks.opencode(&json!({"sessionUpdate":"tool_call","toolCallId":"other","title":"task","status":"in_progress"}));
        tasks.finish_opencode(true);
        assert_eq!(tasks.tasks["other"].state, "interrupted");
    }

    #[tokio::test]
    async fn restart_retains_results_but_live_states_need_confirmation() {
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(dir.path().join("events.jsonl"), concat!(
            "{\"type\":\"tasks_updated\",\"provider\":\"codex\",\"tasks\":[{\"id\":\"a\",\"state\":\"running\"},{\"id\":\"b\",\"state\":\"completed\",\"last_message\":\"result\"}]}\n",
            "{\"type\":\"session_started\"}\n")).unwrap();
        let tasks = Tasks::restore(dir.path(), "codex").await;
        assert_eq!(tasks.tasks["a"].state, "unknown");
        assert_eq!(tasks.tasks["b"].state, "completed");
        assert_eq!(tasks.tasks["b"].last_message, "result");
        assert!(Tasks::restore(dir.path(), "claude").await.tasks.is_empty());
    }

    #[tokio::test]
    async fn antigravity_acp_transcript_and_live_subagent_polling_roundtrip() {
        let brain = tempfile::tempdir().unwrap();
        let cid = "13b31085-18bb-4216-b62d-6ab28ce0dfda";
        let mut tasks = Tasks::default();

        // 1. ACP invoke_subagent pending -> starting
        tasks.antigravity_acp(&json!({
            "sessionUpdate": "tool_call",
            "toolCallId": "call-sub-1",
            "title": "Run invoke_subagent",
            "status": "in_progress",
            "rawInput": {
                "TypeName": "research",
                "Role": "Codebase Researcher",
                "Prompt": "Audit UI tokens"
            }
        }));
        assert_eq!(tasks.tasks["call-sub-1"].state, "starting");
        assert_eq!(tasks.tasks["call-sub-1"].title, "Codebase Researcher");
        assert_eq!(tasks.tasks["call-sub-1"].prompt, "Audit UI tokens");

        // 2. ACP invoke_subagent completed -> promoted to conversationId & still running!
        tasks.antigravity_acp(&json!({
            "sessionUpdate": "tool_call_update",
            "toolCallId": "call-sub-1",
            "status": "completed",
            "rawOutput": format!("Created the following subagent:\n{{\n  \"conversationId\": \"{cid}\"\n}}")
        }));
        assert!(!tasks.tasks.contains_key("call-sub-1"));
        assert_eq!(tasks.tasks[cid].state, "running");
        assert_eq!(tasks.tasks[cid].title, "Codebase Researcher");
        assert!(tasks.has_live());

        // 3. Live subagent transcript polling shows current tool activity
        let sub_log = brain
            .path()
            .join(cid)
            .join(".system_generated/logs/transcript.jsonl");
        std::fs::create_dir_all(sub_log.parent().unwrap()).unwrap();
        std::fs::write(
            &sub_log,
            "{\"type\":\"PLANNER_RESPONSE\",\"tool_calls\":[{\"name\":\"read_file\"},{\"name\":\"run_command\"}]}\n",
        )
        .unwrap();
        tasks.poll_antigravity_subagents(brain.path()).await;
        assert_eq!(tasks.tasks[cid].state, "running");
        assert_eq!(tasks.tasks[cid].last_message, "Using read_file, run_command");

        // 4. Parent SYSTEM_MESSAGE from subagent marks completed with reply body
        tasks.antigravity_transcript_step(&json!({
            "type": "SYSTEM_MESSAGE",
            "status": "DONE",
            "content": format!("<SYSTEM_MESSAGE>\n[Message] timestamp=2026-11-28T10:00:00Z sender={cid} priority=MESSAGE_PRIORITY_HIGH content=Found 4 token mismatches.\n</SYSTEM_MESSAGE>")
        }));
        assert_eq!(tasks.tasks[cid].state, "completed");
        assert_eq!(tasks.tasks[cid].last_message, "Found 4 token mismatches.");

        // 5. send_message wakes subagent back up -> running; manage_subagents kill -> stopped
        tasks.antigravity_acp(&json!({
            "sessionUpdate": "tool_call",
            "toolCallId": "call-msg-1",
            "title": "Run send_message",
            "status": "completed",
            "rawInput": {"Recipient": cid, "Message": "Double check Android"}
        }));
        assert_eq!(tasks.tasks[cid].state, "running");

        tasks.antigravity_acp(&json!({
            "sessionUpdate": "tool_call",
            "toolCallId": "call-kill-1",
            "title": "Run manage_subagents",
            "status": "completed",
            "rawInput": {"Action": "kill", "ConversationIds": [cid]}
        }));
        assert_eq!(tasks.tasks[cid].state, "stopped");
        assert!(!tasks.has_live());
    }

    #[test]
    fn antigravity_transcript_only_quoted_args_launch_and_complete() {
        let mut tasks = Tasks::default();
        let cid = "abcd1234-5678-90ab-cdef-1234567890ab";
        tasks.antigravity_transcript_step(&json!({
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "tool_calls": [{
                "name": "invoke_subagent",
                "args": {
                    "Role": "\"Texo Brand Icon Designer\"",
                    "TypeName": "\"image-generator\"",
                    "Prompt": "\"Generate 3 icons\""
                }
            }]
        }));
        tasks.antigravity_transcript_step(&json!({
            "type": "GENERIC",
            "status": "DONE",
            "content": format!("Created the following subagent:\n{{\n  \"conversationId\": \"{cid}\"\n}}")
        }));
        assert_eq!(tasks.tasks[cid].title, "Texo Brand Icon Designer");
        assert_eq!(tasks.tasks[cid].prompt, "Generate 3 icons");
        assert_eq!(tasks.tasks[cid].state, "running");
        let snap = tasks.snapshot("antigravity").unwrap();
        assert_eq!(snap.fields["provider"], "antigravity");
        assert_eq!(snap.fields["tasks"][0]["id"], cid);
        assert_eq!(snap.fields["tasks"][0]["read_only"], true);
    }

    #[test]
    fn acp_empty_completed_invoke_subagent_promotes_to_uuid_without_duplicate() {
        let mut tasks = Tasks::default();
        let cid = "0d65af5d-1fb5-4a71-93c8-cf5f4d37ad7b";

        // 1. ACP starts provisional call_* task and completes with empty rawOutput (yskbza scenario).
        tasks.antigravity_acp(&json!({
            "sessionUpdate": "tool_call",
            "toolCallId": "call_16010962153892877512",
            "title": "Run invoke_subagent",
            "status": "in_progress",
            "rawInput": {
                "TypeName": "research",
                "Role": "Swift Client Tracer",
                "Prompt": "Trace cold open"
            }
        }));
        tasks.antigravity_acp(&json!({
            "sessionUpdate": "tool_call_update",
            "toolCallId": "call_16010962153892877512",
            "status": "completed",
            "rawOutput": ""
        }));
        assert_eq!(tasks.tasks["call_16010962153892877512"].state, "running");

        // 2. Transcript step creates the subagent UUID: provisional call_* must be promoted and removed.
        tasks.antigravity_transcript_step(&json!({
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "tool_calls": [{
                "name": "invoke_subagent",
                "args": {
                    "Role": "\"Swift Client Tracer\"",
                    "TypeName": "\"research\"",
                    "Prompt": "\"Trace cold open\""
                }
            }]
        }));
        tasks.antigravity_transcript_step(&json!({
            "type": "GENERIC",
            "status": "DONE",
            "content": format!("Created the following subagent:\n{{\n  \"conversationId\": \"{cid}\"\n}}")
        }));
        assert!(!tasks.tasks.contains_key("call_16010962153892877512"));
        assert_eq!(tasks.tasks.len(), 1);
        assert_eq!(tasks.tasks[cid].state, "running");
        assert_eq!(tasks.tasks[cid].tool_id, "call_16010962153892877512");
        assert!(tasks.updates("antigravity").is_some());

        // 3. SYSTEM_MESSAGE completes the UUID task -> zero live tasks remain.
        tasks.antigravity_transcript_step(&json!({
            "type": "SYSTEM_MESSAGE",
            "status": "DONE",
            "content": format!("<SYSTEM_MESSAGE>\n[Message] timestamp=2026-12-10T02:51:00Z sender={cid} content=Done.\n</SYSTEM_MESSAGE>")
        }));
        assert!(!tasks.has_live());
        assert_eq!(tasks.terminal_ids(), vec![cid.to_owned()]);
    }
}
