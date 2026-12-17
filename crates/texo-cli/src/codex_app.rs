//!
//!
//!
//!
//!
//!
//!
//!
//!

#[cfg(test)]
use crate::agent_panel::Sink;

use std::collections::{BTreeMap, HashMap, HashSet, VecDeque};
use std::future::Future;
use std::path::{Path, PathBuf};
use std::pin::Pin;
use std::process::Stdio;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::Duration;

use anyhow::{Context, Result, bail};
use serde::Deserialize;
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, AsyncRead, AsyncWrite, AsyncWriteExt, BufReader};
use tokio::sync::{Mutex, mpsc, oneshot};

use crate::agent_panel::{
    ApprovalDecision, Event, EventLog, Fork, AttachmentInput, adopt_fork_or_report, clean_title,
    compact_json, derive_title, ev, save_prompt_attachments, str_of, truncate,
};
#[cfg(test)]
use crate::agent_panel::compact_history;

const CLIENT_NAME: &str = "texo";
const HANDSHAKE_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(60);
const CLIENT_TITLE: &str = "Texo";
const THREAD_FILE: &str = "codex.json";
const NAMING_TIMEOUT: Duration = Duration::from_secs(90);
/// `[ephemeral-generation] feature=thread_title model=gpt-5.6-luna reasoningEffort=low`
const NAMING_MODEL: &str = "gpt-5.6-luna";
const NAMING_EXCERPT: usize = 800;

// ---------------------------------------------------------------------------
// ---------------------------------------------------------------------------

#[derive(Debug, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
enum Input {
    Configure {},
    ResetConfiguration,
    TeamExit { request_id: String, after_sequence: u64 },
    TeamMessage { request_id: String, text: String, after_sequence: u64 },
    SessionWake { request_id: String, text: String, after_sequence: u64 },
    PromptWithModel {
        request_id: String,
        text: String,
        require_model: texo_proto::agent_session::RequiredModel,
    },
    Prompt {
        text: String,
        #[serde(default)]
        request_id: Option<String>,
        #[serde(default)]
        images: Vec<AttachmentInput>,
        #[serde(default)]
        files: Vec<AttachmentInput>,
    },
    #[serde(rename = "steer")]
    Steer {
        text: String,
        #[serde(default)]
        images: Vec<AttachmentInput>,
        #[serde(default)]
        files: Vec<AttachmentInput>,
        #[serde(default)]
        request_id: Option<String>,
        #[serde(default)]
        expected_turn_id: Option<String>,
    },
    Compact,
    Cancel,
    Approval {
        approval_id: String,
        decision: ApprovalDecision,
    },
    #[serde(rename = "user_input")]
    AnswerQuestions {
        request_id: String,
        #[serde(default)]
        answers: BTreeMap<String, String>,
        #[serde(default)]
        cancel: bool,
    },
    SelectModel {
        #[serde(default = "remember_model_default")]
        remember: bool,
        #[serde(default)]
        model: Option<String>,
        #[serde(default)]
        effort: Option<String>,
    },
    SelectModelExact {
        operation_id: String,
        journal_generation: String,
        model: Option<String>,
        effort: Option<String>,
    },
    RestoreTeamPermissions {mode:String,after_sequence:u64},
    SelectPermissionMode {
        #[serde(default = "remember_model_default")]
        remember: bool,
        mode: String,
    },
    ///
    Replay {
        #[serde(default)]
        after: Option<u64>,
    },
}

// ---------------------------------------------------------------------------
// ---------------------------------------------------------------------------

#[derive(Clone, Debug, PartialEq)]
pub enum Reply {
    Result { id: Value, result: Value },
    Error { id: Value, code: i64, message: String },
}

#[derive(Clone, Debug, PartialEq)]
pub enum Action {
    Interrupt { thread_id: String, turn_id: String },
}

#[derive(Default)]
pub struct Outcome {
    pub events: Vec<Event>,
    pub replies: Vec<Reply>,
    pub actions: Vec<Action>,
    ///
    pub touched: Vec<String>,
}

impl Outcome {
    fn event(mut self, kind: &'static str, fields: Value) -> Self {
        self.events.push(ev(kind, fields));
        self
    }
}

// ---------------------------------------------------------------------------
// ---------------------------------------------------------------------------

#[derive(Debug)]
enum ItemKind {
    Message,
    Tool,
    Silent,
}

#[derive(Clone, Debug, PartialEq, Eq)]
enum ApprovalFlavor {
    /// v2 `item/commandExecution/requestApproval` / `item/fileChange/requestApproval`
    V2,
    V1,
    /// `item/permissions/requestApproval`: dynamic sandbox/network permission expansion.
    Permissions { requested: Value },
    /// MCP empty-form confirmation. Persistence is scoped by the server's request.
    Mcp { allow_session: bool },
}

#[derive(Debug)]
struct PendingApproval {
    rpc_id: Value,
    call_id: String,
    name: String,
    summary: String,
    flavor: ApprovalFlavor,
}

#[derive(Clone, Debug)]
enum SyncInputKind {
    ToolUserInput { questions: Vec<(String, String)> },
    McpForm { question: Value },
    McpUrl,
}

#[derive(Clone, Debug)]
struct PendingSyncInput {
    rpc_id: Value,
    call_id: Option<String>,
    kind: SyncInputKind,
    fields: Value,
}

impl PendingApproval {
    fn fields(&self, approval_id: &str) -> Value {
        let mut fields = json!({"approval_id":approval_id, "call_id":self.call_id,
            "name":self.name, "summary":self.summary});
        match self.flavor {
            ApprovalFlavor::Mcp { allow_session } => {
                fields["allowed_decisions"] = if allow_session {
                    json!(["allow_once", "allow_session", "deny"])
                } else { json!(["allow_once", "deny"]) };
            }
            ApprovalFlavor::Permissions { .. } => {
                fields["allowed_decisions"] = json!(["allow_once", "allow_session", "deny"]);
            }
            ApprovalFlavor::V1 | ApprovalFlavor::V2 => {}
        }
        fields
    }
}

#[derive(Debug, Default)]
struct Turn {
    id: Option<String>,
    started_emitted: bool,
    interrupting: bool,
}

pub struct Session {
    selected_model: Option<String>,
    effort: Option<String>,
    selected_permission: Option<String>,
    permissions: Option<Permissions>,
    nonce: u32,
    thread_id: Option<String>,
    model: Option<String>,
    turn: Option<Turn>,
    items: HashMap<String, ItemKind>,
    pending: HashMap<String, PendingApproval>,
    /// Async questions are already acknowledged by Codex. Answers are user input,
    /// and remain answerable after the originating turn has finished.
    async_inputs: HashMap<String, Value>,
    async_input_items: HashSet<String>,
    browser_hold: HashMap<String, String>,
    sync_inputs: HashMap<String, PendingSyncInput>,
    supports_plan_mode: bool,
    plan_collaboration: Option<Value>,
    last_error: Option<String>,
    tasks: crate::agent_tasks::Tasks,
}

impl Default for Session {
    fn default() -> Self {
        Self {
            nonce: rand::random(),
            selected_model: None,
            effort: None,
            selected_permission: None,
            permissions: None,
            thread_id: None,
            model: None,
            turn: None,
            items: HashMap::new(),
            pending: HashMap::new(),
            async_inputs: HashMap::new(),
            async_input_items: HashSet::new(),
            browser_hold: HashMap::new(),
            sync_inputs: HashMap::new(),
            supports_plan_mode: false,
            plan_collaboration: None,
            last_error: None,
            tasks: Default::default(),
        }
    }
}

impl Session {
    pub fn thread_id(&self) -> Option<&str> {
        self.thread_id.as_deref()
    }

    pub fn model(&self) -> Option<&str> {
        self.selected_model.as_deref().or(self.model.as_deref())
    }

    pub fn selected_model(&self) -> Option<&str> {
        self.selected_model.as_deref()
    }

    pub fn turn_active(&self) -> bool {
        self.turn.is_some()
    }

    pub fn cancelling(&self) -> bool {
        self.turn.as_ref().is_some_and(|turn| turn.interrupting)
    }

    pub fn effort(&self) -> Option<&str> {
        self.effort.as_deref()
    }

    pub fn set_selection(&mut self, model: Option<String>, effort: Option<String>) {
        if model.is_some() {
            self.selected_model = model;
        }
        if effort.is_some() {
            self.effort = effort;
        }
    }

    pub fn select_permission_mode(&mut self, mode: &str) -> std::result::Result<(), String> {
        let entry = self
            .permission_mode_entry(mode)
            .ok_or_else(|| format!("Permission tier {mode} does not exist"))?;
        self.selected_permission = Some(entry.id.to_string());
        Ok(())
    }

    pub fn enable_plan_mode(&mut self, collaboration: Value) {
        self.supports_plan_mode = true;
        self.plan_collaboration = Some(collaboration);
    }

    fn permission_mode_entry(&self, id: &str) -> Option<&'static PermissionMode> {
        if id == "plan" && self.supports_plan_mode {
            return Some(&PLAN_PERMISSION_MODE);
        }
        permission_mode(id)
    }

    pub fn selected_permission_mode(&self) -> Option<&'static PermissionMode> {
        self.selected_permission
            .as_deref()
            .and_then(|id| self.permission_mode_entry(id))
    }

    pub fn permission_mode(&self) -> Option<String> {
        self.selected_permission_mode()
            .map(|m| m.id.to_string())
            .or_else(|| self.permissions.as_ref().map(Permissions::shown))
    }

    pub fn adopt_permissions(&mut self, response: &Value) {
        if let Some(permissions) = Permissions::from_thread_response(response) {
            self.permissions = Some(permissions);
        }
    }

    pub fn adopt_thread(&mut self, thread: &Value) {
        self.tasks.codex_history(thread);
        if let Some(id) = thread.get("id").and_then(Value::as_str) {
            self.thread_id = Some(id.to_string());
        }
        if let Some(model) = thread.get("model").and_then(Value::as_str) {
            self.model = Some(model.to_string());
        }
    }

    ///
    pub fn turn_accepted(&mut self, response: &Value) -> Outcome {
        let id = response
            .pointer("/turn/id")
            .and_then(Value::as_str)
            .map(str::to_string);
        if let Some(turn) = self.turn.as_mut().filter(|turn| turn.started_emitted) {
            if turn.id.is_none() {
                turn.id = id;
            }
            return Outcome::default();
        }
        self.turn = Some(Turn {
            id,
            started_emitted: true,
            interrupting: false,
        });
        Outcome::default().event(
            "turn_started",
            json!({
                "turn_id": self.turn.as_ref().and_then(|t| t.id.as_deref()),
                "model": self.model,
                "effort": self.effort
            }),
        )
    }

    pub fn turn_rejected(&mut self, message: String) -> Outcome {
        self.turn = None;
        Outcome::default().event("turn_failed", json!({ "message": login_hint(message) }))
    }

    pub fn cancel(&mut self) -> Outcome {
        let Some(turn) = self.turn.as_mut() else {
            return Outcome::default().event("cancel_ignored", json!({ "reason": "not_running" }));
        };
        let (Some(thread_id), Some(turn_id)) = (self.thread_id.clone(), turn.id.clone()) else {
            return Outcome::default()
                .event("cancel_ignored", json!({ "reason": "turn_not_started" }));
        };
        turn.interrupting = true;
        let mut out = self.cancel_elicitations().event("cancel_requested", json!({}));
        out.actions.push(Action::Interrupt { thread_id, turn_id });
        out
    }

    pub fn approve(&mut self, approval_id: &str, decision: ApprovalDecision) -> Outcome {
        let Some(pending) = self.pending.remove(approval_id) else {
            return Outcome::default().event(
                "approval_ignored",
                json!({ "approval_id": approval_id, "reason": "unknown_or_expired" }),
            );
        };
        let result = match pending.flavor {
            ApprovalFlavor::V2 => json!({
                "decision": match decision {
                    ApprovalDecision::AllowOnce => "accept",
                    ApprovalDecision::AllowSession => "acceptForSession",
                    ApprovalDecision::Deny => "decline",
                }
            }),
            ApprovalFlavor::V1 => json!({
                "decision": match decision {
                    ApprovalDecision::AllowOnce => "approved",
                    ApprovalDecision::AllowSession => "approved_for_session",
                    ApprovalDecision::Deny => "denied",
                }
            }),
            ApprovalFlavor::Permissions { ref requested } => match decision {
                ApprovalDecision::AllowOnce => json!({ "permissions": requested, "scope": "turn" }),
                ApprovalDecision::AllowSession => json!({ "permissions": requested, "scope": "session" }),
                ApprovalDecision::Deny => json!({ "permissions": {} }),
            },
            ApprovalFlavor::Mcp { allow_session } => {
                // Never widen a one-off request even if an older client sends allow_session.
                if decision == ApprovalDecision::AllowSession && !allow_session {
                    let fields = pending.fields(approval_id);
                    self.pending.insert(approval_id.to_string(), pending);
                    return Outcome::default().event("protocol_error", json!({
                        "message": "This permission request only supports allowing once or denying; select again."
                    })).event("approval_required", fields);
                }
                json!({
                    "action": if decision == ApprovalDecision::Deny { "decline" } else { "accept" },
                    "content": if decision == ApprovalDecision::Deny { Value::Null } else { json!({}) },
                    "_meta": if decision == ApprovalDecision::AllowSession {
                        json!({"persist":"session"})
                    } else { Value::Null }
                })
            }
        };
        let mut out = Outcome::default().event(
            "approval_resolved",
            json!({
                "approval_id": approval_id,
                "call_id": pending.call_id,
                "name": pending.name,
                "decision": decision.label()
            }),
        );
        if matches!(pending.flavor, ApprovalFlavor::Mcp { .. }) {
            out = out.event("tool_completed", json!({
                "call_id":pending.call_id, "success":decision != ApprovalDecision::Deny,
                "output":"", "display":if decision == ApprovalDecision::Deny { "Denied" } else { "Allowed" }
            }));
        }
        out.replies.push(Reply::Result {
            id: pending.rpc_id,
            result,
        });
        // The panel shows one card. Restore any concurrent request after resolving it.
        if let Some((id, next)) = self.pending.iter().min_by_key(|(id, _)| *id) {
            out = out.event("approval_required", next.fields(id));
        }
        out
    }

    pub fn on_notification(&mut self, method: &str, params: &Value) -> Outcome {
        self.tasks.codex(self.thread_id.as_deref(), method, params);
        let foreign = if method == "thread/started" {
            let thread = &params["thread"];
            self.thread_id.as_deref().is_some_and(|id| thread["id"].as_str().is_some_and(|other| other != id))
                || (self.thread_id.is_none() && (thread["parentThreadId"].is_string()
                    || thread.pointer("/source/subAgent/thread_spawn/parent_thread_id").is_some()))
        } else {
            self.thread_id.as_deref().is_some_and(|id| params["threadId"].as_str().is_some_and(|other| other != id))
        };
        let mut out = if foreign { Outcome::default() } else { self.on_notification_inner(method, params) };
        out.events.extend(self.tasks.updates("codex"));
        out
    }

    fn on_notification_inner(&mut self, method: &str, params: &Value) -> Outcome {
        match method {
            "thread/started" => {
                if let Some(thread) = params.get("thread") {
                    self.adopt_thread(thread);
                }
                Outcome::default()
            }
            "thread/name/updated" => match params.get("name").and_then(Value::as_str) {
                Some(name) if !name.trim().is_empty() => {
                    Outcome::default().event("title", json!({ "text": name.trim() }))
                }
                _ => Outcome::default(),
            },
            "account/rateLimits/updated" => rate_limits(params),
            "thread/tokenUsage/updated" => {
                if params.get("threadId").and_then(Value::as_str) != self.thread_id() {
                    return Outcome::default();
                }
                let Some(usage) = params.get("tokenUsage") else { return Outcome::default() };
                // `total` is lifetime billing; `last` is the current context footprint.
                Outcome::default().event("context_usage", json!({
                    "used_tokens": usage.pointer("/last/totalTokens").and_then(Value::as_u64),
                    "context_window": usage.get("modelContextWindow").and_then(Value::as_u64)
                }))
            }
            "thread/compacted" => Outcome::default().event("context_compacted", json!({})),
            "turn/started" => {
                let id = params
                    .pointer("/turn/id")
                    .and_then(Value::as_str)
                    .map(str::to_string);
                match self.turn.as_mut() {
                    Some(turn) => {
                        if turn.id.is_none() {
                            turn.id = id;
                        }
                        if turn.started_emitted {
                            return Outcome::default();
                        }
                        turn.started_emitted = true;
                    }
                    None => {
                        self.turn = Some(Turn {
                            id,
                            started_emitted: true,
                            interrupting: false,
                        });
                    }
                }
                Outcome::default().event(
                    "turn_started",
                    json!({
                        "turn_id": self.turn.as_ref().and_then(|t| t.id.as_deref()),
                        "model": self.model
                    }),
                )
            }
            "turn/completed" => self.turn_completed(params),
            "turn/plan/updated" => {
                let (Some(thread), Some(turn)) = (params["threadId"].as_str(), params["turnId"].as_str()) else { return Outcome::default(); };
                if Some(thread) != self.thread_id()
                    || Some(turn) != self.turn.as_ref().and_then(|t| t.id.as_deref()) {
                    return Outcome::default();
                }
                match texo_agent_protocol::plan_steps(&params["plan"], "step") {
                    Some(steps) => Outcome::default().event("plan_updated", json!({"steps": steps, "explanation": params["explanation"]})),
                    None => Outcome::default(),
                }
            }
            "error" => {
                if let Some(message) = params.pointer("/error/message").and_then(Value::as_str) {
                    self.last_error = Some(message.to_string());
                }
                Outcome::default()
            }
            "item/started" => match params.get("item") {
                Some(item) => self.item_started(item),
                None => Outcome::default(),
            },
            "item/agentMessage/delta" => {
                let Some(delta) = params.get("delta").and_then(Value::as_str) else {
                    return Outcome::default();
                };
                let item = params.get("itemId").and_then(Value::as_str).map(str::to_string);
                if let Some(id) = item.as_ref() {
                    if matches!(self.items.get(id), Some(ItemKind::Silent)) {
                        return Outcome::default();
                    }
                    self.items.entry(id.clone()).or_insert(ItemKind::Message);
                    if let Some(held) = self.browser_hold.get_mut(id) {
                        held.push_str(delta);
                        if may_be_browser_complete(held) {
                            return Outcome::default();
                        }
                        let text = self.browser_hold.remove(id).unwrap_or_default();
                        return Outcome::default().event("assistant_delta", json!({ "text": text, "item": item }));
                    }
                }
                Outcome::default().event("assistant_delta", json!({ "text": delta, "item": item }))
            }
            // Public summaries only: never expose raw reasoning/textDelta or opaque content.
            "item/reasoning/summaryTextDelta" => {
                if params.get("threadId").and_then(Value::as_str)
                    .is_some_and(|id| Some(id) != self.thread_id()) {
                    return Outcome::default();
                }
                if params.get("turnId").and_then(Value::as_str).is_some_and(|id|
                    self.turn.as_ref().and_then(|t| t.id.as_deref()) != Some(id)) {
                    return Outcome::default();
                }
                let (Some(item), Some(index), Some(text)) = (
                    params["itemId"].as_str(), params["summaryIndex"].as_u64(), params["delta"].as_str()
                ) else { return Outcome::default(); };
                if text.is_empty() { return Outcome::default(); }
                Outcome::default().event("reasoning_delta", json!({
                    "item": format!("codex-reasoning-{item}-{index}"), "text":text
                }))
            }
            "item/completed" => match params.get("item") {
                Some(item) => self.item_completed(item),
                None => Outcome::default(),
            },
            _ => Outcome::default(),
        }
    }

    pub fn on_request(&mut self, id: Value, method: &str, params: &Value) -> Outcome {
        match method {
            "mcpServer/elicitation/request" => self.request_elicitation(id, params),
            "item/commandExecution/requestApproval" => {
                let call_id = str_of(params, "itemId").unwrap_or_else(|| format!("approval-{id}"));
                let mut summary = command_text(params.get("command"));
                if let Some(reason) = str_of(params, "reason") {
                    summary = format!("{summary} —— {reason}");
                }
                self.request_approval(id, call_id, "shell", summary, ApprovalFlavor::V2)
            }
            "item/fileChange/requestApproval" => {
                let call_id = str_of(params, "itemId").unwrap_or_else(|| format!("approval-{id}"));
                let summary = str_of(params, "reason").unwrap_or_else(|| "Modify files".into());
                self.request_approval(id, call_id, "apply_patch", summary, ApprovalFlavor::V2)
            }
            "execCommandApproval" => {
                let call_id = str_of(params, "callId").unwrap_or_else(|| format!("approval-{id}"));
                let mut summary = command_text(params.get("command"));
                if let Some(reason) = str_of(params, "reason") {
                    summary = format!("{summary} —— {reason}");
                }
                self.request_approval(id, call_id, "shell", summary, ApprovalFlavor::V1)
            }
            "applyPatchApproval" => {
                let call_id = str_of(params, "callId").unwrap_or_else(|| format!("approval-{id}"));
                let summary = str_of(params, "reason").unwrap_or_else(|| "Modify files".into());
                self.request_approval(id, call_id, "apply_patch", summary, ApprovalFlavor::V1)
            }
            "item/tool/requestUserInput" => self.request_user_input(id, params),
            "item/permissions/requestApproval" => self.request_permissions(id, params),
            _ => {
                let mut out = Outcome::default();
                out.replies.push(Reply::Error {
                    id,
                    code: -32601,
                    message: format!("{method} is not supported by texo"),
                });
                out
            }
        }
    }

    fn request_approval(
        &mut self,
        rpc_id: Value,
        call_id: String,
        name: &str,
        summary: String,
        flavor: ApprovalFlavor,
    ) -> Outcome {
        let approval_id = format!("codex-{:08x}-{rpc_id}", self.nonce);
        let mut out = Outcome::default();
        if !self.items.contains_key(&call_id) {
            self.items.insert(call_id.clone(), ItemKind::Tool);
            out = out.event(
                "tool_requested",
                json!({ "call_id": call_id, "name": name, "summary": summary }),
            );
        }
        self.pending.insert(
            approval_id.clone(),
            PendingApproval {
                rpc_id,
                call_id: call_id.clone(),
                name: name.to_string(),
                summary: summary.clone(),
                flavor,
            },
        );
        out.event("approval_required", self.pending[&approval_id].fields(&approval_id))
    }

    fn request_user_input(&mut self, id: Value, params: &Value) -> Outcome {
        if self
            .thread_id
            .as_deref()
            .is_some_and(|thread| params["threadId"].as_str() != Some(thread))
            || self.cancelling()
            || params["turnId"]
                .as_str()
                .is_some_and(|turn| self.turn.as_ref().and_then(|current| current.id.as_deref()) != Some(turn))
        {
            let mut out = Outcome::default();
            out.replies.push(Reply::Result { id, result: json!({ "answers": {} }) });
            return out;
        }
        let Some(raw_questions) = params.get("questions").and_then(Value::as_array).filter(|qs| !qs.is_empty()) else {
            let mut out = Outcome::default();
            out.replies.push(Reply::Result { id, result: json!({ "answers": {} }) });
            return out;
        };
        let call_id = str_of(params, "itemId").unwrap_or_else(|| format!("question-{id}"));
        let request_id = format!("codex-input-{:08x}-{id}", self.nonce);
        let mut shaped = Vec::with_capacity(raw_questions.len());
        let mut question_ids = Vec::with_capacity(raw_questions.len());
        let mut summary_parts = Vec::with_capacity(raw_questions.len());
        for (index, q) in raw_questions.iter().enumerate() {
            let qid = str_of(q, "id").unwrap_or_else(|| format!("q{index}"));
            let question = str_of(q, "question").unwrap_or_else(|| qid.clone());
            let header = str_of(q, "header").unwrap_or_default();
            let options: Vec<Value> = q
                .get("options")
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .filter_map(|opt| {
                    let label = str_of(opt, "label")?;
                    let description = str_of(opt, "description").unwrap_or_default();
                    Some(json!({ "id": label, "label": label, "description": description }))
                })
                .collect();
            summary_parts.push(question.clone());
            question_ids.push((qid.clone(), question.clone()));
            let mut item = json!({
                "id": qid,
                "header": header,
                "question": question,
                "options": options,
                "multi_select": false,
            });
            if q["isOther"].as_bool() == Some(true) {
                item["is_other"] = json!(true);
            }
            if q["isSecret"].as_bool() == Some(true) {
                item["is_secret"] = json!(true);
            }
            shaped.push(item);
        }
        let mut out = Outcome::default();
        if !self.items.contains_key(&call_id) {
            self.items.insert(call_id.clone(), ItemKind::Tool);
            out = out.event(
                "tool_requested",
                json!({
                    "call_id": call_id,
                    "name": "request_user_input",
                    "summary": summary_parts.join("；")
                }),
            );
        }
        let fields = json!({
            "source": "codex",
            "request_id": request_id,
            "call_id": call_id,
            "questions": shaped,
        });
        self.sync_inputs.insert(
            request_id,
            PendingSyncInput {
                rpc_id: id,
                call_id: Some(call_id),
                kind: SyncInputKind::ToolUserInput { questions: question_ids },
                fields: fields.clone(),
            },
        );
        out.event("user_input_required", fields)
    }

    fn request_permissions(&mut self, id: Value, params: &Value) -> Outcome {
        let call_id = str_of(params, "itemId").unwrap_or_else(|| format!("permissions-{id}"));
        let requested = params.get("permissions").cloned().unwrap_or_else(|| json!({}));
        let reason = str_of(params, "reason").unwrap_or_else(|| "Request additional permissions".into());
        let detail = summarize_requested_permissions(&requested);
        let summary = if detail.is_empty() {
            reason
        } else {
            format!("{reason} ({detail})")
        };
        self.request_approval(
            id,
            call_id,
            "permissions",
            summary,
            ApprovalFlavor::Permissions { requested },
        )
    }

    fn request_elicitation(&mut self, id: Value, params: &Value) -> Outcome {
        let cancel = || Reply::Result { id: id.clone(), result: json!({
            "action":"cancel", "content":null, "_meta":null
        }) };
        if self.thread_id.as_deref().is_some_and(|thread|
            params["threadId"].as_str() != Some(thread)) || self.cancelling()
            || params["turnId"].as_str().is_some_and(|turn|
                self.turn.as_ref().and_then(|current| current.id.as_deref()) != Some(turn)) {
            let mut out = Outcome::default();
            out.replies.push(cancel());
            return out;
        }
        let schema = &params["requestedSchema"];
        let confirmation = matches!(params["mode"].as_str(), Some("form" | "openai/form" | "openaiForm"))
            && schema["type"] == "object"
            && schema.as_object().is_some_and(|s| s.keys().all(|key| matches!(key.as_str(),
                "$schema" | "type" | "properties" | "required" | "title" | "description" | "additionalProperties")))
            && schema["properties"].as_object().is_some_and(|p| p.is_empty())
            && schema.get("required").is_none_or(|v| v.as_array().is_some_and(|a| a.is_empty()))
            && str_of(params, "message").is_some_and(|m| !m.trim().is_empty());
        if confirmation {
            let meta = &params["_meta"];
            let allow_session = meta["persist"].as_array().is_some_and(|values|
                values.iter().any(|value| value == "session"));
            let name = meta["connector_name"].as_str()
                .or(params["serverName"].as_str()).unwrap_or("MCP");
            let mut summary = params["message"].as_str().unwrap().to_string();
            if let Some(subtitle) = meta["subtitle"].as_str().filter(|s| !s.trim().is_empty()) {
                summary.push_str(&format!("\n{subtitle}"));
            }
            // Each elicitation has its own identity, even when several belong to one tool call.
            let call_id = format!("mcp-elicitation-{:08x}-{id}", self.nonce);
            return self.request_approval(id, call_id, name, summary, ApprovalFlavor::Mcp { allow_session });
        }
        let request_id = format!("codex-mcp-{:08x}-{id}", self.nonce);
        if let Some(fields) = crate::agent_elicitation::form_question(request_id.clone(), "codex", params) {
            self.sync_inputs.insert(
                request_id,
                PendingSyncInput {
                    rpc_id: id,
                    call_id: None,
                    kind: SyncInputKind::McpForm { question: fields.clone() },
                    fields: fields.clone(),
                },
            );
            return Outcome::default().event("user_input_required", fields);
        }
        if let Some(fields) = crate::agent_elicitation::url_question(request_id.clone(), "codex", params) {
            self.sync_inputs.insert(
                request_id,
                PendingSyncInput {
                    rpc_id: id,
                    call_id: None,
                    kind: SyncInputKind::McpUrl,
                    fields: fields.clone(),
                },
            );
            return Outcome::default().event("user_input_required", fields);
        }
        let mut out = Outcome::default().event("notice", json!({
            "message": format!("MCP {} requests unsupported authentication or input; request cancelled.",
                params["serverName"].as_str().unwrap_or("Tool"))
        }));
        out.replies.push(cancel());
        out
    }

    fn answer_sync_input(
        &mut self,
        request_id: &str,
        answers: &BTreeMap<String, String>,
        cancel: bool,
    ) -> Option<Outcome> {
        let pending = self.sync_inputs.remove(request_id)?;
        let mut out = Outcome::default();
        if cancel {
            let reply = match pending.kind {
                SyncInputKind::ToolUserInput { .. } => json!({ "answers": {} }),
                SyncInputKind::McpForm { .. } | SyncInputKind::McpUrl => {
                    json!({ "action": "cancel", "content": null, "_meta": null })
                }
            };
            out.replies.push(Reply::Result { id: pending.rpc_id, result: reply });
            let mut resolved = json!({ "request_id": request_id, "cancelled": true });
            if let Some(call_id) = pending.call_id {
                resolved["call_id"] = json!(call_id);
            }
            return Some(out.event("user_input_resolved", resolved));
        }
        match pending.kind {
            SyncInputKind::ToolUserInput { ref questions } => {
                let mut mapped = serde_json::Map::new();
                for (qid, qtext) in questions {
                    let answer = answers
                        .get(qid)
                        .or_else(|| answers.get(qtext))
                        .map(|s| s.trim())
                        .filter(|s| !s.is_empty());
                    let Some(answer) = answer else {
                        let fields = pending.fields.clone();
                        self.sync_inputs.insert(request_id.to_string(), pending);
                        return Some(
                            Outcome::default()
                                .event("protocol_error", json!({ "message": "Answer every question" }))
                                .event("user_input_required", fields),
                        );
                    };
                    mapped.insert(qid.clone(), json!({ "answers": [answer] }));
                }
                out.replies.push(Reply::Result {
                    id: pending.rpc_id,
                    result: json!({ "answers": Value::Object(mapped) }),
                });
                let mut resolved = json!({ "request_id": request_id, "answers": answers });
                if let Some(call_id) = pending.call_id {
                    resolved["call_id"] = json!(call_id);
                }
                Some(out.event("user_input_resolved", resolved))
            }
            SyncInputKind::McpForm { ref question } => {
                let Some(content) =
                    crate::agent_elicitation::map_form_content(question, &json!({ "answers": answers }))
                else {
                    let fields = pending.fields.clone();
                    self.sync_inputs.insert(request_id.to_string(), pending);
                    return Some(
                        Outcome::default()
                            .event("protocol_error", json!({ "message": "Answer every required field" }))
                            .event("user_input_required", fields),
                    );
                };
                out.replies.push(Reply::Result {
                    id: pending.rpc_id,
                    result: json!({ "action": "accept", "content": content, "_meta": null }),
                });
                Some(out.event(
                    "user_input_resolved",
                    json!({ "request_id": request_id, "answers": answers }),
                ))
            }
            SyncInputKind::McpUrl => {
                let accepted = crate::agent_elicitation::is_url_accepted(&json!(answers));
                let result = if accepted {
                    json!({ "action": "accept", "content": {}, "_meta": null })
                } else {
                    json!({ "action": "cancel", "content": null, "_meta": null })
                };
                out.replies.push(Reply::Result { id: pending.rpc_id, result });
                let resolved = if accepted {
                    json!({ "request_id": request_id, "answers": answers })
                } else {
                    json!({ "request_id": request_id, "cancelled": true })
                };
                Some(out.event("user_input_resolved", resolved))
            }
        }
    }

    fn cancel_elicitations(&mut self) -> Outcome {
        let mut out = Outcome::default();
        let ids: Vec<_> = self
            .pending
            .iter()
            .filter(|(_, p)| matches!(p.flavor, ApprovalFlavor::Mcp { .. } | ApprovalFlavor::Permissions { .. }))
            .map(|(id, _)| id.clone())
            .collect();
        for id in ids {
            let pending = self.pending.remove(&id).unwrap();
            match pending.flavor {
                ApprovalFlavor::Mcp { .. } => {
                    out = out
                        .event(
                            "approval_resolved",
                            json!({
                                "approval_id": id, "call_id": pending.call_id, "name": pending.name,
                                "decision": "deny", "cancelled": true
                            }),
                        )
                        .event(
                            "tool_completed",
                            json!({
                                "call_id": pending.call_id, "success": false, "output": "",
                                "display": "Permission request cancelled"
                            }),
                        );
                    out.replies.push(Reply::Result {
                        id: pending.rpc_id,
                        result: json!({ "action": "cancel", "content": null, "_meta": null }),
                    });
                }
                ApprovalFlavor::Permissions { .. } => {
                    out = out.event(
                        "approval_resolved",
                        json!({
                            "approval_id": id, "call_id": pending.call_id, "name": pending.name,
                            "decision": "deny", "cancelled": true
                        }),
                    );
                    out.replies.push(Reply::Result {
                        id: pending.rpc_id,
                        result: json!({ "permissions": {} }),
                    });
                }
                ApprovalFlavor::V1 | ApprovalFlavor::V2 => {}
            }
        }
        let sync_ids: Vec<String> = self.sync_inputs.keys().cloned().collect();
        for request_id in sync_ids {
            let pending = self.sync_inputs.remove(&request_id).unwrap();
            let reply = match pending.kind {
                SyncInputKind::ToolUserInput { .. } => json!({ "answers": {} }),
                SyncInputKind::McpForm { .. } | SyncInputKind::McpUrl => {
                    json!({ "action": "cancel", "content": null, "_meta": null })
                }
            };
            out.replies.push(Reply::Result { id: pending.rpc_id, result: reply });
            let mut resolved = json!({ "request_id": request_id, "cancelled": true });
            if let Some(call_id) = pending.call_id {
                resolved["call_id"] = json!(call_id);
            }
            out = out.event("user_input_resolved", resolved);
        }
        out
    }

    fn turn_completed(&mut self, params: &Value) -> Outcome {
        let cancelled = self.cancel_elicitations();
        let status = params
            .pointer("/turn/status")
            .and_then(Value::as_str)
            .unwrap_or("completed");
        let message = params
            .pointer("/turn/error/message")
            .and_then(Value::as_str)
            .map(str::to_string)
            .or_else(|| self.last_error.take());
        self.turn = None;
        self.items.clear();
        self.browser_hold.clear();
        self.pending.clear();
        let mut out = match status {
            "interrupted" => Outcome::default().event("turn_cancelled", json!({})),
            "failed" => Outcome::default().event(
                "turn_failed",
                json!({ "message": login_hint(message.unwrap_or_else(|| "Codex turn failed".into())) }),
            ),
            _ => Outcome::default().event("turn_completed", json!({})),
        };
        out.events.splice(0..0, cancelled.events);
        out.replies.extend(cancelled.replies);
        out
    }

    fn item_started(&mut self, item: &Value) -> Outcome {
        let Some(id) = str_of(item, "id") else {
            return Outcome::default();
        };
        let kind = item.get("type").and_then(Value::as_str).unwrap_or("");
        match kind {
            "agentMessage" => {
                let kind = if item["delivery"] == "async" { ItemKind::Silent } else { ItemKind::Message };
                if matches!(kind, ItemKind::Message) && item["phase"] == "commentary" {
                    self.browser_hold.entry(id.clone()).or_default();
                }
                self.items.entry(id).or_insert(kind);
                Outcome::default()
            }
            "contextCompaction" => {
                self.items.insert(id, ItemKind::Silent);
                Outcome::default().event("context_compacted", json!({}))
            }
            _ => match tool_summary(kind, item) {
                Some((name, summary)) => {
                    if self.items.contains_key(&id) {
                        return Outcome::default();
                    }
                    self.items.insert(id.clone(), ItemKind::Tool);
                    Outcome::default().event(
                        "tool_requested",
                        json!({ "call_id": id, "name": name, "summary": summary, "cwd": item["cwd"] }),
                    )
                    .event("tool_started", json!({ "call_id": id }))
                }
                None => {
                    self.items.insert(id, ItemKind::Silent);
                    Outcome::default()
                }
            },
        }
    }

    fn async_input(&mut self, item: &Value, call_id: &str) -> Option<Outcome> {
        if item["delivery"] != "async" {
            return None;
        }
        let raw = item["questions"].as_array().filter(|qs| !qs.is_empty())?;
        let mut questions = Vec::new();
        for (index, question) in raw.iter().enumerate() {
            let title = question["title"].as_str().filter(|s| !s.trim().is_empty())?;
            let options: Vec<Value> = question["options"].as_array().into_iter().flatten()
                .filter_map(Value::as_str).filter(|s| !s.trim().is_empty())
                .map(|label| json!({"label":label,"description":""})).collect();
            questions.push(json!({"id":format!("q{index}"), "header":"Question", "question":title,
                "options":options, "multi_select":false}));
        }
        if !self.async_input_items.insert(call_id.into()) {
            return Some(Outcome::default());
        }
        let request_id = format!("codex-async-{:08x}-{call_id}", self.nonce);
        let fields = json!({"request_id":request_id,"call_id":call_id,
            "delivery":"async","questions":questions});
        self.async_inputs.insert(request_id, fields.clone());
        Some(Outcome::default().event("user_input_required", fields))
    }

    fn async_answer(&self, request_id: &str, answers: &BTreeMap<String, String>) -> Result<String> {
        let input = self.async_inputs.get(request_id).context("This questionnaire has already been handled or expired")?;
        let mut text = String::from("Answering your earlier questions:");
        for question in input["questions"].as_array().unwrap() {
            let answer = answers.get(question["id"].as_str().unwrap())
                .filter(|s| !s.trim().is_empty()).context("Answer every question")?;
            text.push_str(&format!("\n\n{}\nAnswer: {}", question["question"].as_str().unwrap(), answer));
        }
        Ok(text)
    }

    fn resolve_async_input(&mut self, request_id: &str, answers: &BTreeMap<String, String>, cancelled: bool) -> Outcome {
        let Some(mut fields) = self.async_inputs.remove(request_id) else { return Outcome::default(); };
        fields["answers"] = json!(answers);
        fields["cancelled"] = json!(cancelled);
        Outcome::default().event("user_input_resolved", fields)
    }

    fn item_completed(&mut self, item: &Value) -> Outcome {
        let Some(id) = str_of(item, "id") else {
            return Outcome::default();
        };
        let kind = item.get("type").and_then(Value::as_str).unwrap_or("");
        let known = self.items.remove(&id);
        match kind {
            "agentMessage" => {
                self.browser_hold.remove(&id);
                if let Some(out) = self.async_input(item, &id) {
                    return out;
                }
                let text = str_of(item, "text").unwrap_or_default();
                if text.is_empty() {
                    Outcome::default()
                } else {
                    let mut fields = json!({ "item": id, "text": text });
                    if let Some(phase) = item["phase"].as_str() {
                        fields["phase"] = json!(phase);
                    }
                    Outcome::default().event("assistant_message", fields)
                }
            }
            "reasoning" => {
                let mut out = Outcome::default();
                if let Some(parts) = item["summary"].as_array() {
                    for (index, part) in parts.iter().enumerate() {
                        if let Some(text) = part.as_str().filter(|s| !s.is_empty()) {
                            out = out.event("reasoning_message", json!({
                                "item":format!("codex-reasoning-{id}-{index}"), "text":text
                            }));
                        }
                    }
                }
                out
            }
            "contextCompaction" => Outcome::default(),
            _ => {
                let Some((name, summary)) = tool_summary(kind, item) else {
                    return Outcome::default();
                };
                let mut out = Outcome::default();
                if !matches!(known, Some(ItemKind::Tool)) {
                    out = out
                        .event(
                            "tool_requested",
                            json!({ "call_id": id, "name": name, "summary": summary, "cwd": item["cwd"] }),
                        )
                        .event("tool_started", json!({ "call_id": id }));
                }
                let (success, output) = tool_result(kind, item);
                if kind == "fileChange" && success {
                    out.touched = file_change_paths(item);
                }
                let changed_files = (kind == "fileChange" && success).then(|| out.touched.clone());
                out.event(
                    "tool_completed",
                    json!({
                        "call_id": id,
                        "success": success,
                        "output": output,
                        "display": output,
                        "changed_files": changed_files
                    }),
                )
            }
        }
    }
}

///
fn file_change_paths(item: &Value) -> Vec<String> {
    let mut paths: Vec<String> = Vec::new();
    for change in item.get("changes").and_then(Value::as_array).into_iter().flatten() {
        let moved = change.pointer("/kind/move_path").and_then(Value::as_str);
        for path in [str_of(change, "path").as_deref(), moved].into_iter().flatten() {
            if Path::new(path).is_absolute() && !paths.iter().any(|p| p == path) {
                paths.push(path.to_string());
            }
        }
    }
    paths
}

fn may_be_browser_complete(text: &str) -> bool {
    const PREFIX: &str = "::browser-complete{";
    let text = text.trim_start();
    if text.len() < PREFIX.len() { PREFIX.starts_with(text) } else { text.starts_with(PREFIX) }
}

fn tool_summary(kind: &str, item: &Value) -> Option<(String, String)> {
    let summary = match kind {
        "commandExecution" => command_text(item.get("command")),
        "fileChange" => file_change_summary(item),
        "mcpToolCall" => {
            let server = str_of(item, "server").unwrap_or_default();
            let tool = str_of(item, "tool").unwrap_or_default();
            let args = item
                .get("arguments")
                .filter(|v| !v.is_null())
                .map(compact_json)
                .unwrap_or_default();
            return Some((format!("{server}/{tool}"), args));
        }
        "webSearch" => str_of(item, "query").unwrap_or_default(),
        "dynamicToolCall" => {
            let tool = str_of(item, "tool").unwrap_or_else(|| "tool".into());
            let args = item
                .get("arguments")
                .filter(|v| !v.is_null())
                .map(compact_json)
                .unwrap_or_default();
            return Some((tool, args));
        }
        "collabAgentToolCall" => str_of(item, "prompt").unwrap_or_default(),
        "imageView" => str_of(item, "path").unwrap_or_default(),
        "imageGeneration" => str_of(item, "revisedPrompt").unwrap_or_default(),
        _ => return None,
    };
    let name = match kind {
        "commandExecution" => "shell",
        "fileChange" => "apply_patch",
        "webSearch" => "web_search",
        "collabAgentToolCall" => "subagent",
        "imageView" => "view_image",
        "imageGeneration" => "image_generation",
        _ => "tool",
    };
    Some((name.to_string(), summary))
}

fn tool_result(kind: &str, item: &Value) -> (bool, String) {
    let status = str_of(item, "status").unwrap_or_default();
    match kind {
        "commandExecution" => {
            let exit = item.get("exitCode").and_then(Value::as_i64);
            let success = status == "completed" && exit.unwrap_or(0) == 0;
            let mut output = str_of(item, "aggregatedOutput").unwrap_or_default();
            if output.trim().is_empty() {
                output = match exit {
                    Some(code) => format!("(no output; exit code {code})"),
                    None => format!("（{status}）"),
                };
            }
            (success, truncate(output))
        }
        "fileChange" => (status == "completed", file_change_summary(item)),
        "mcpToolCall" => {
            let error = item.get("error").filter(|v| !v.is_null());
            let success = status == "completed" && error.is_none();
            let output = match error {
                Some(e) => compact_json(e),
                None => item
                    .get("result")
                    .filter(|v| !v.is_null())
                    .map(compact_json)
                    .unwrap_or_default(),
            };
            (success, truncate(output))
        }
        "webSearch" => {
            let count = item
                .get("results")
                .and_then(Value::as_array)
                .map(Vec::len)
                .unwrap_or(0);
            (true, format!("{count} results"))
        }
        "dynamicToolCall" => {
            let success = item.get("success").and_then(Value::as_bool).unwrap_or(status == "completed");
            let output = item
                .get("contentItems")
                .filter(|v| !v.is_null())
                .map(compact_json)
                .unwrap_or_default();
            (success, truncate(output))
        }
        _ => (status != "failed", String::new()),
    }
}

fn file_change_summary(item: &Value) -> String {
    let Some(changes) = item.get("changes").and_then(Value::as_array) else {
        return "Modify files".into();
    };
    let lines: Vec<String> = changes
        .iter()
        .map(|change| {
            let path = str_of(change, "path").unwrap_or_default();
            let kind = match change.get("kind") {
                Some(Value::String(s)) => s.clone(),
                Some(Value::Object(o)) => o
                    .get("type")
                    .and_then(Value::as_str)
                    .unwrap_or("update")
                    .to_string(),
                _ => "update".into(),
            };
            let verb = match kind.as_str() {
                "add" => "Create",
                "delete" => "Delete",
                _ => "Modify",
            };
            format!("{verb} {path}")
        })
        .collect();
    if lines.is_empty() {
        "Modify files".into()
    } else {
        lines.join("\n")
    }
}

fn command_text(command: Option<&Value>) -> String {
    match command {
        Some(Value::String(s)) => s.clone(),
        Some(Value::Array(parts)) => parts
            .iter()
            .filter_map(Value::as_str)
            .collect::<Vec<_>>()
            .join(" "),
        _ => String::new(),
    }
}

fn login_hint(message: String) -> String {
    let lower = message.to_ascii_lowercase();
    if ["login", "unauthorized", "401", "not authenticated", "auth"]
        .iter()
        .any(|needle| lower.contains(needle))
    {
        format!("{message} (run `codex login` in a terminal, then retry)")
    } else {
        message
    }
}

// ---------------------------------------------------------------------------
// ---------------------------------------------------------------------------

/// Translate both the initial snapshot and sparse rolling updates without inventing window lengths.
fn rate_limits(response: &Value) -> Outcome {
    let mut buckets = BTreeMap::new();
    if let Some(all) = response.get("rateLimitsByLimitId").and_then(Value::as_object) {
        buckets.extend(all.iter().map(|(id, v)| (id.clone(), v)));
    }
    if let Some(single) = response.get("rateLimits").filter(|v| v.is_object()) {
        let id = str_of(single, "limitId").unwrap_or_else(|| "codex".into());
        buckets.entry(id).or_insert(single);
    }
    let mut windows = Vec::new();
    let mut plan = None;
    for (id, bucket) in buckets {
        if plan.is_none() || id == "codex" { plan = str_of(bucket, "planType").or(plan); }
        for key in ["primary", "secondary"] {
            let Some(w) = bucket.get(key) else { continue };
            let Some(used) = w.get("usedPercent").and_then(Value::as_f64) else { continue };
            let period = match w.get("windowDurationMins").and_then(Value::as_u64) {
                Some(10080) => "Weekly".to_string(),
                Some(n) if n > 0 && n % 1440 == 0 => format!("{} days", n / 1440),
                Some(n) if n > 0 && n % 60 == 0 => format!("{} hours", n / 60),
                Some(n) if n > 0 => format!("{n} minutes"),
                _ => if key == "primary" { "Primary window" } else { "Secondary window" }.into(),
            };
            let label = if id == "codex" { format!("{period} quota") } else {
                format!("{period} · {}", str_of(bucket, "limitName").unwrap_or_else(|| id.clone()))
            };
            windows.push(json!({"id": format!("{id}/{key}"), "label": w.get("windowDurationMins").and_then(Value::as_u64).filter(|n| *n > 0).map(|_| label),
                "utilization": used / 100.0, "resets_at": w.get("resetsAt").and_then(Value::as_i64)}));
        }
    }
    Outcome::default().event("rate_limit", json!({"plan": plan, "windows": windows}))
}

#[derive(Clone, Debug, PartialEq, serde::Serialize, Deserialize)]
pub struct CatalogModel {
    pub id: String,
    pub name: String,
    pub description: String,
    pub efforts: Vec<String>,
    ///
    ///
    pub effort_notes: BTreeMap<String, String>,
    pub default_effort: Option<String>,
    pub images: bool,
    pub is_default: bool,
}

/// Public model catalog and default model/effort cached from the last completed
/// Codex startup so new panels unlock and populate pickers immediately before
/// `initialize`, `config/read`, and `model/list` finish. Contains no credentials,
/// thread IDs, or directory-specific permissions.
#[derive(serde::Serialize, Deserialize)]
struct CodexStartupCache {
    version: u8,
    models: Vec<CatalogModel>,
    default_model: Option<String>,
    default_effort: Option<String>,
}

impl CodexStartupCache {
    fn path(agents: &Path) -> PathBuf {
        agents.join(".codex-startup-cache.json")
    }

    async fn load(agents: &Path) -> Option<Self> {
        let raw = tokio::fs::read(Self::path(agents)).await.ok()?;
        let parsed: Self = serde_json::from_slice(&raw).ok()?;
        (parsed.version == 1 && !parsed.models.is_empty()).then_some(parsed)
    }

    async fn save(agents: &Path, models: &[CatalogModel], saved: &SavedConfig) {
        if models.is_empty() {
            return;
        }
        let cache = Self {
            version: 1,
            models: models.to_vec(),
            default_model: saved.model.clone(),
            default_effort: saved.effort.clone(),
        };
        let Ok(bytes) = serde_json::to_vec(&cache) else { return };
        let path = Self::path(agents);
        let tmp = agents.join(format!(".codex-startup-cache.{:x}.tmp", rand::random::<u64>()));
        if tokio::fs::write(&tmp, bytes).await.is_err()
            || tokio::fs::rename(&tmp, path).await.is_err()
        {
            let _ = tokio::fs::remove_file(&tmp).await;
        }
    }
}

async fn codex_handshake(server: Arc<AppServer>, cwd: PathBuf) -> Result<SavedConfig> {
    let init = tokio::time::timeout(
        HANDSHAKE_TIMEOUT,
        server.request(
            "initialize",
            json!({
                "clientInfo": {
                    "name": CLIENT_NAME,
                    "title": CLIENT_TITLE,
                    "version": texo_proto::version::BUILD_SHA
                },
                "capabilities": { "experimentalApi": true }
            }),
        ),
    )
    .await
    .unwrap_or_else(|_| Err(anyhow::anyhow!("No response within {} seconds", HANDSHAKE_TIMEOUT.as_secs())));
    init?;
    server.notify("initialized", json!({})).await?;
    server.register_skill().await;
    Ok(SavedConfig::read(&server, &cwd).await)
}

fn parse_catalog(response: &Value) -> Vec<CatalogModel> {
    let Some(data) = response.get("data").and_then(Value::as_array) else {
        return Vec::new();
    };
    data.iter()
        .filter(|m| !m.get("hidden").and_then(Value::as_bool).unwrap_or(false))
        .filter_map(|m| {
            let id = str_of(m, "id")?;
            let levels = m.get("supportedReasoningEfforts").and_then(Value::as_array);
            let efforts: Vec<String> = levels
                .map(|xs| xs.iter().filter_map(|x| str_of(x, "reasoningEffort")).collect())
                .unwrap_or_default();
            let effort_notes: BTreeMap<String, String> = levels
                .map(|xs| {
                    xs.iter()
                        .filter_map(|x| Some((str_of(x, "reasoningEffort")?, str_of(x, "description")?)))
                        .collect()
                })
                .unwrap_or_default();
            let images = m
                .get("inputModalities")
                .and_then(Value::as_array)
                .map(|xs| xs.iter().any(|x| x.as_str() == Some("image")))
                .unwrap_or(false);
            Some(CatalogModel {
                name: str_of(m, "displayName").unwrap_or_else(|| id.clone()),
                description: str_of(m, "description").unwrap_or_default(),
                default_effort: str_of(m, "defaultReasoningEffort"),
                is_default: m.get("isDefault").and_then(Value::as_bool).unwrap_or(false),
                efforts,
                effort_notes,
                images,
                id,
            })
        })
        .collect()
}

fn catalog_json(models: &[CatalogModel]) -> Value {
    Value::Array(
        models
            .iter()
            .map(|m| {
                json!({
                    "id": m.id, "name": m.name, "description": m.description,
                    "efforts": m.efforts, "default_effort": m.default_effort,
                    "images": m.images, "is_default": m.is_default
                })
            })
            .collect(),
    )
}

#[derive(Clone, Debug, Default, PartialEq)]
struct SavedConfig {
    model: Option<String>,
    effort: Option<String>,
    approval: Option<Value>,
    /// `sandbox_mode` accepts `read-only`, `workspace-write` or `danger-full-access`.
    sandbox: Option<String>,
    workspace_write: Option<Value>,
}

impl SavedConfig {
    async fn read(server: &AppServer, cwd: &Path) -> Self {
        let Ok(response) = server.request("config/read", json!({ "cwd": cwd })).await else {
            tracing::warn!("config/read failed; inferring the panel default effort from the catalog");
            return Self::default();
        };
        let pick = |key: &str| {
            response
                .pointer(&format!("/config/{key}"))
                .and_then(Value::as_str)
                .map(str::to_string)
        };
        let raw = |key: &str| {
            response
                .pointer(&format!("/config/{key}"))
                .filter(|v| !v.is_null())
                .cloned()
        };
        Self {
            model: pick("model"),
            effort: pick("model_reasoning_effort"),
            approval: raw("approval_policy"),
            sandbox: pick("sandbox_mode"),
            workspace_write: raw("sandbox_workspace_write"),
        }
    }

    fn permissions(&self) -> Option<Permissions> {
        Some(Permissions {
            approval: self.approval.clone()?,
            sandbox: self.sandbox.clone()?,
        })
    }
}

// ---------------------------------------------------------------------------
// ---------------------------------------------------------------------------

#[derive(Debug)]
pub struct PermissionMode {
    id: &'static str,
    name: &'static str,
    description: &'static str,
    approval: &'static str,
    sandbox: &'static str,
}

const PERMISSION_MODES: [PermissionMode; 3] = [
    PermissionMode {
        id: "read-only",
        name: "Read-only",
        description: "View only; file edits and commands outside the sandbox require approval",
        approval: "on-request",
        sandbox: "read-only",
    },
    PermissionMode {
        id: "auto",
        name: "Default",
        description: "Edit files and run commands in the workspace; ask before accessing outside the workspace or the network",
        approval: "on-request",
        sandbox: "workspace-write",
    },
    PermissionMode {
        id: "full-access",
        name: "Full access",
        description: "No sandbox or approval prompts. Use only in a disposable environment",
        approval: "never",
        sandbox: "danger-full-access",
    },
];

const PLAN_PERMISSION_MODE: PermissionMode = PermissionMode {
    id: "plan",
    name: "Plan mode",
    description: "Read-only planning before making changes",
    approval: "on-request",
    sandbox: "read-only",
};

fn permission_modes_json() -> Value {
    permission_modes_json_for(false)
}

fn permission_modes_json_for(supports_plan: bool) -> Value {
    let mut modes: Vec<Value> = PERMISSION_MODES
        .iter()
        .map(|m| json!({ "id": m.id, "name": m.name, "description": m.description }))
        .collect();
    if supports_plan {
        modes.push(json!({
            "id": PLAN_PERMISSION_MODE.id,
            "name": PLAN_PERMISSION_MODE.name,
            "description": PLAN_PERMISSION_MODE.description,
        }));
    }
    Value::Array(modes)
}

/// Mode ids this Codex runtime accepts, for scripted per-session selection
/// (`texo session spawn --permission-mode`). Same table the panel menu shows.
pub(crate) fn permission_mode_ids() -> Vec<&'static str> {
    PERMISSION_MODES.iter().map(|m| m.id).collect()
}

fn permission_mode(id: &str) -> Option<&'static PermissionMode> {
    PERMISSION_MODES.iter().find(|m| m.id == id)
}

fn summarize_requested_permissions(permissions: &Value) -> String {
    let Some(obj) = permissions.as_object() else {
        return String::new();
    };
    let mut parts = Vec::new();
    if obj.get("network").and_then(|v| v.get("enabled")).and_then(Value::as_bool) == Some(true) {
        parts.push("network".to_string());
    }
    if let Some(write) = permissions.pointer("/fileSystem/write").and_then(Value::as_array) {
        let paths: Vec<&str> = write.iter().filter_map(Value::as_str).take(2).collect();
        if !paths.is_empty() {
            parts.push(format!("write {}", paths.join(", ")));
        }
    }
    if let Some(read) = permissions.pointer("/fileSystem/read").and_then(Value::as_array) {
        let paths: Vec<&str> = read.iter().filter_map(Value::as_str).take(2).collect();
        if !paths.is_empty() {
            parts.push(format!("read {}", paths.join(", ")));
        }
    }
    if parts.is_empty() && !obj.is_empty() {
        parts.extend(obj.keys().take(3).cloned());
    }
    parts.join(" · ")
}

fn parse_collaboration_plan(response: &Value) -> Option<Value> {
    response
        .get("data")
        .and_then(Value::as_array)?
        .iter()
        .find(|entry| entry.get("mode").and_then(Value::as_str) == Some("plan"))
        .cloned()
}

fn parse_skills_commands(response: &Value) -> Vec<Value> {
    let mut seen = HashSet::new();
    let mut commands = Vec::new();
    for bucket in response.get("data").and_then(Value::as_array).into_iter().flatten() {
        for skill in bucket.get("skills").and_then(Value::as_array).into_iter().flatten() {
            if skill.get("enabled").and_then(Value::as_bool) == Some(false) {
                continue;
            }
            let Some(name) = str_of(skill, "name").map(|s| s.trim().to_string()).filter(|s| !s.is_empty()) else {
                continue;
            };
            if !seen.insert(name.clone()) {
                continue;
            }
            let description = str_of(skill, "shortDescription")
                .or_else(|| str_of(skill, "description"))
                .unwrap_or_default();
            commands.push(json!({
                "name": name,
                "description": description,
            }));
        }
    }
    commands
}

fn apply_collaboration_mode(
    params: &mut Value,
    state: &Session,
    catalog: &[CatalogModel],
    saved: &SavedConfig,
) {
    if state.selected_permission.as_deref() != Some("plan") || !state.supports_plan_mode {
        return;
    }
    let (shown_model, shown_effort) = shown(catalog, state.model(), state.effort(), saved);
    let fallback_model = state
        .plan_collaboration
        .as_ref()
        .and_then(|c| c.pointer("/settings/model").or_else(|| c.get("model")).and_then(Value::as_str))
        .map(str::to_string);
    let Some(model) = shown_model.or(fallback_model) else {
        return;
    };
    let effort = shown_effort.or_else(|| {
        state
            .plan_collaboration
            .as_ref()
            .and_then(|c| {
                c.pointer("/settings/reasoning_effort")
                    .or_else(|| c.get("reasoningEffort"))
                    .and_then(Value::as_str)
            })
            .map(str::to_string)
    });
    params["collaborationMode"] = json!({
        "mode": "plan",
        "settings": {
            "model": model,
            "reasoning_effort": effort,
            "developer_instructions": Value::Null,
        }
    });
}

impl PermissionMode {
    fn sandbox_policy(&self, workspace_write: Option<&Value>) -> Value {
        match self.sandbox {
            "read-only" => json!({ "type": "readOnly" }),
            "danger-full-access" => json!({ "type": "dangerFullAccess" }),
            _ => {
                let mut policy = json!({ "type": "workspaceWrite" });
                for (from, to) in [
                    ("network_access", "networkAccess"),
                    ("writable_roots", "writableRoots"),
                    ("exclude_slash_tmp", "excludeSlashTmp"),
                    ("exclude_tmpdir_env_var", "excludeTmpdirEnvVar"),
                ] {
                    if let Some(v) = workspace_write.and_then(|w| w.get(from)).filter(|v| !v.is_null()) {
                        policy[to] = v.clone();
                    }
                }
                policy
            }
        }
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct Permissions {
    approval: Value,
    sandbox: String,
}

impl Permissions {
    fn from_thread_response(response: &Value) -> Option<Self> {
        let approval = response.get("approvalPolicy").filter(|v| !v.is_null())?.clone();
        let sandbox = match response.pointer("/sandbox/type").and_then(Value::as_str)? {
            "readOnly" => "read-only",
            "workspaceWrite" => "workspace-write",
            "dangerFullAccess" => "danger-full-access",
            "externalSandbox" => "external-sandbox",
            other => other,
        };
        Some(Self { approval, sandbox: sandbox.to_string() })
    }

    fn shown(&self) -> String {
        let approval = self.approval.as_str();
        if let Some(mode) = PERMISSION_MODES
            .iter()
            .find(|m| Some(m.approval) == approval && m.sandbox == self.sandbox)
        {
            return mode.id.to_string();
        }
        let sandbox = match self.sandbox.as_str() {
            "read-only" => "Read-only sandbox",
            "workspace-write" => "Workspace writable",
            "danger-full-access" => "No sandbox",
            "external-sandbox" => "External sandbox",
            other => other,
        };
        let approval = match approval {
            Some("untrusted") => "Ask for commands outside the allowlist".to_string(),
            Some("on-request") => "Approve on request".to_string(),
            Some("on-failure") => "Ask on failure".to_string(),
            Some("never") => "Never ask".to_string(),
            Some(other) => other.to_string(),
            None if self.approval.get("granular").is_some() => "Granular approvals".to_string(),
            None => compact_json(&self.approval),
        };
        format!("{sandbox} · {approval}")
    }
}

fn supports(entry: Option<&CatalogModel>, effort: &str) -> bool {
    entry.is_none_or(|m| m.efforts.is_empty() || m.efforts.iter().any(|e| e == effort))
}

fn apply_model_memory(state: &mut Session, catalog: &[CatalogModel], pick: &crate::model_memory::Entry) {
    use crate::model_memory::codex_version;

    let newer = codex_version(&pick.model).and_then(|(series, minor)| {
        catalog.iter()
            .filter_map(|model| {
                let (key, version) = codex_version(&model.id)?;
                (key == series && version > minor).then_some((version, model))
            })
            .max_by_key(|(version, _)| *version)
            .map(|(_, model)| model)
    });
    let target = newer.or_else(|| catalog.iter().find(|model| model.id == pick.model));
    state.selected_model = target.map(|model| model.id.clone());
    state.effort = target.and_then(|model| {
        let effort = pick.reasoning_effort.as_ref()?;
        if supports(Some(model), effort) {
            Some(effort.clone())
        } else {
            model.default_effort.clone().filter(|level| supports(Some(model), level))
        }
    });
}

///
fn shown(
    catalog: &[CatalogModel],
    state_model: Option<&str>,
    state_effort: Option<&str>,
    saved: &SavedConfig,
) -> (Option<String>, Option<String>) {
    let model = state_model
        .map(str::to_string)
        .or_else(|| saved.model.clone())
        .or_else(|| catalog.iter().find(|m| m.is_default).map(|m| m.id.clone()));
    let entry = model.as_deref().and_then(|id| catalog.iter().find(|m| m.id == id));
    let effort = state_effort
        .map(str::to_string)
        .or_else(|| saved.effort.clone().filter(|e| supports(entry, e)))
        .or_else(|| entry.and_then(|m| m.default_effort.clone()));
    (model, effort)
}

fn resolve_selection(
    catalog: &[CatalogModel],
    current_model: Option<&str>,
    current_effort: Option<&str>,
    saved: &SavedConfig,
    model: Option<String>,
    effort: Option<String>,
) -> std::result::Result<(Option<String>, Option<String>), String> {
    let target_model = model.clone().or_else(|| current_model.map(str::to_string));
    if catalog.is_empty() {
        return Ok((model, effort));
    }
    let entry = match target_model.as_deref() {
        Some(id) => catalog.iter().find(|m| m.id == id).ok_or_else(|| format!("Model {id} does not exist"))?,
        None => return Ok((model, effort)),
    };
    let effort = match effort {
        Some(e) => {
            if !supports(Some(entry), &e) {
                return Err(format!("{} does not support effort {e}", entry.name));
            }
            Some(e)
        }
        None if model.is_some() => match current_effort.or(saved.effort.as_deref()) {
            Some(e) if supports(Some(entry), e) => current_effort.map(str::to_string),
            Some(_) => entry.default_effort.clone(),
            None => None,
        },
        None => None,
    };
    Ok((model, effort))
}

/// Scripted changes require the live catalog, and never substitute an effort.
fn exact_selection(
    catalog: &[CatalogModel],
    current: &(Option<String>, Option<String>),
    model: Option<String>,
    effort: Option<String>,
) -> std::result::Result<(String, Option<String>), &'static str> {
    if catalog.is_empty() {
        return Err("catalog_unavailable");
    }
    let model = model.or_else(|| current.0.clone()).ok_or("current_model_unknown")?;
    let entry = catalog.iter().find(|m| m.id == model).ok_or("model_not_in_catalog")?;
    let effort = effort.or_else(|| current.1.clone()).or_else(|| entry.default_effort.clone());
    if effort.as_ref().is_some_and(|level| !entry.efforts.contains(level)) {
        return Err("effort_not_supported");
    }
    Ok((model, effort))
}

fn turn_params(
    thread_id: &str,
    text: &str,
    image_paths: &[PathBuf],
    model: Option<&str>,
    effort: Option<&str>,
    permission: Option<(&str, Value)>,
) -> Value {
    let mut input: Vec<Value> = Vec::new();
    if !text.trim().is_empty() {
        input.push(json!({ "type": "text", "text": text }));
    }
    for path in image_paths {
        input.push(json!({ "type": "localImage", "path": path }));
    }
    let mut params = json!({ "threadId": thread_id, "input": input });
    if let Some(model) = model {
        params["model"] = Value::String(model.to_string());
    }
    if let Some(effort) = effort {
        params["effort"] = Value::String(effort.to_string());
    }
    if let Some((approval, sandbox)) = permission {
        params["approvalPolicy"] = Value::String(approval.to_string());
        params["sandboxPolicy"] = sandbox;
    }
    params
}

#[derive(Clone, Debug, Default, Deserialize, serde::Serialize)]
struct ThreadRecord {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    thread_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    cwd: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    effort: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    permission_mode: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    title: Option<String>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    named: bool,
}

impl ThreadRecord {
    fn can_apply_model_memory(&self) -> bool {
        self.thread_id.is_none() && self.model.is_none() && self.effort.is_none()
    }

    async fn load(dir: &Path) -> Self {
        match tokio::fs::read(dir.join(THREAD_FILE)).await {
            Ok(raw) => serde_json::from_slice(&raw).unwrap_or_default(),
            Err(_) => Self::default(),
        }
    }

    async fn save(&self, dir: &Path) -> Result<()> {
        let tmp = dir.join(format!("{THREAD_FILE}.{}.tmp", std::process::id()));
        tokio::fs::write(&tmp, serde_json::to_vec_pretty(self)?).await?;
        tokio::fs::rename(&tmp, dir.join(THREAD_FILE)).await?;
        Ok(())
    }
}

async fn remember_title(
    record: &mut ThreadRecord,
    dir: &Path,
    log: &EventLog,
    title: String,
) -> Result<()> {
    record.title = Some(title.clone());
    if let Err(error) = record.save(dir).await {
        tracing::warn!(error = %format!("{error:#}"), "Failed to save title; reopening will show Codex again");
    }
    log.emit(ev("title", json!({ "text": title }))).await
}

///
fn thread_title(thread: &Value) -> Option<String> {
    ["name", "preview"]
        .iter()
        .find_map(|key| str_of(thread, key).and_then(|text| derive_title(&text)))
}

// ---------------------------------------------------------------------------
// ---------------------------------------------------------------------------

///
///
/// `[ephemeral-generation] feature=thread_title model=gpt-5.6-luna reasoningEffort=low
pub(crate) struct TitleAsk {
    pub(crate) cwd: PathBuf,
    pub(crate) prompt: String,
    pub(crate) reply: String,
    pub(crate) model: Option<String>,
}

/// Only explicit writes from this Codex thread establish session ownership.
#[derive(Clone, Debug, PartialEq)]
pub(crate) enum FileWrites {
    After { thread_id: String, paths: Vec<String> },
    History { thread_id: String, paths: Vec<String> },
    Thread { id: String, cwd: PathBuf },
}

pub(crate) type FileReport =
    Arc<dyn Fn(FileWrites) -> Pin<Box<dyn Future<Output = ()> + Send>> + Send + Sync>;

pub(crate) fn report_to_broker(session: &str) -> FileReport {
    let session = texo_proto::SessionId::from_raw(session.to_string());
    Arc::new(move |writes| {
        let session = session.clone();
        Box::pin(async move {
            match writes {
                FileWrites::Thread { id, cwd } => {
                    let agent = texo_proto::model::AgentSession { tool: texo_proto::AgentTool::Codex, id, cwd };
                    crate::signal::deliver(&[texo_proto::broker::Request::SetSessionAgent { session, agent: Some(agent) }]).await;
                }
                FileWrites::After { thread_id, paths } => {
                    crate::signal::deliver(&[texo_proto::broker::Request::CodexTouchedFiles {
                        session, thread_id, paths, replay: false,
                    }]).await;
                }
                FileWrites::History { thread_id, paths } => {
                    crate::signal::deliver(&[texo_proto::broker::Request::CodexTouchedFiles {
                        session, thread_id, paths, replay: true,
                    }]).await;
                }
            }
        })
    })
}

/// Canonical, completed fileChange items from a resumed thread. Shell commands
/// and another thread's filesystem activity cannot add files to this list.
fn thread_file_paths(thread: &Value) -> Option<Vec<String>> {
    let turns = thread.get("turns")?.as_array()?;
    let mut paths = Vec::new();
    for item in turns.iter().filter_map(|t| t.get("items").and_then(Value::as_array)).flatten() {
        if item["type"] != "fileChange" || item["status"] != "completed" { continue; }
        for path in file_change_paths(item) {
            paths.retain(|p| p != &path);
            paths.push(path);
        }
    }
    Some(paths)
}

async fn announce_thread(report: &FileReport, record: &ThreadRecord, cwd: &Path, announced: &mut Option<String>) {
    let Some(id) = record.thread_id.clone().filter(|id| announced.as_ref() != Some(id)) else { return };
    *announced = Some(id.clone());
    report(FileWrites::Thread { id, cwd: cwd.to_path_buf() }).await;
}

pub(crate) type Namer =
    Arc<dyn Fn(TitleAsk) -> Pin<Box<dyn Future<Output = Option<String>> + Send>> + Send + Sync>;

///
///
pub(crate) fn name_with_codex(ask: TitleAsk) -> Pin<Box<dyn Future<Output = Option<String>> + Send>> {
    Box::pin(async move {
        match tokio::time::timeout(NAMING_TIMEOUT, ask_codex_for_a_name(&ask)).await {
            Ok(Ok(title)) => title,
            Ok(Err(error)) => {
                tracing::warn!(error = %format!("{error:#}"), "Title generation failed; keeping the first message in the sidebar");
                None
            }
            Err(_) => {
                tracing::warn!(secs = NAMING_TIMEOUT.as_secs(), "Title generation timed out; keeping the first message in the sidebar");
                None
            }
        }
    })
}

async fn ask_codex_for_a_name(ask: &TitleAsk) -> Result<Option<String>> {
    let (mut child, server, mut incoming) = side_app_server(&ask.cwd)?;
    let name = name_over(&server, &mut incoming, ask).await;
    let _ = child.start_kill();
    let _ = child.wait().await;
    name
}

///
fn side_app_server(
    cwd: &Path,
) -> Result<(tokio::process::Child, Arc<AppServer>, mpsc::Receiver<Incoming>)> {
    let bin = crate::agent_tools::program(crate::agent_tools::Tool::Codex);
    let mut child = crate::panel_host::spawn(crate::panel_host::command(&bin)
        .arg("app-server")
        .current_dir(cwd)
        .env_remove("TEXO_SESSION")
        .env_remove(texo_proto::runtime::JOURNAL_GENERATION_ENV)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .kill_on_drop(true))
        .with_context(|| format!("Cannot start `{bin} app-server`"))?;
    let stdin_pipe = child.stdin.take().context("Failed to obtain Codex stdin")?;
    let stdout_pipe = child.stdout.take().context("Failed to obtain Codex stdout")?;
    let (server, incoming) = AppServer::connect(stdout_pipe, stdin_pipe);
    Ok((child, server, incoming))
}

///
pub(crate) async fn set_thread_archived(thread_id: &str, cwd: &Path, archived: bool) -> Result<()> {
    let (mut child, server, _incoming) = side_app_server(cwd)?;
    let result = async {
        server
            .request(
                "initialize",
                json!({
                    "clientInfo": { "name": CLIENT_NAME, "title": CLIENT_TITLE, "version": texo_proto::version::BUILD_SHA },
                }),
            )
            .await?;
        server.notify("initialized", json!({})).await?;
        let method = if archived { "thread/archive" } else { "thread/unarchive" };
        match server.request(method, json!({ "threadId": thread_id })).await {
            Ok(_) => Ok(true),
            Err(error) if already_there(&error) => Ok(false),
            Err(error) => Err(error),
        }
    }
    .await;
    let _ = child.start_kill();
    let _ = child.wait().await;
    let changed = result?;
    if !changed {
        eprintln!("Codex thread {thread_id} already has this state; left unchanged");
    }
    Ok(())
}

/// Read-only routing probe. Never starts a thread/turn, configures a model,
/// requests login or copies credentials. Kill the isolated app-server afterward.
pub(crate) async fn routing_probe(cwd: &Path, binary: &Path, environment: &[(String, String)], model: Option<&str>) -> Result<crate::agent_router::Quota> {
    let mut child = crate::panel_host::spawn(crate::panel_host::command(binary).arg("app-server")
        .current_dir(cwd).envs(environment.iter().map(|(k,v)| (k,v)))
        .env_remove("TEXO_SESSION").stdin(Stdio::piped()).stdout(Stdio::piped())
        .stderr(Stdio::null()).kill_on_drop(true))?;
    let (server, _incoming) = AppServer::connect(child.stdout.take().context("missing stdout")?, child.stdin.take().context("missing stdin")?);
    let result = tokio::time::timeout(Duration::from_secs(15), async {
        server.request("initialize", json!({"clientInfo":{"name":CLIENT_NAME,"title":CLIENT_TITLE,"version":texo_proto::BUILD_SHA}})).await?;
        server.notify("initialized", json!({})).await?;
        let account = server.request("account/read", json!({"refreshToken":false})).await?;
        let limits = server.request("account/rateLimits/read", json!({})).await?;
        if let Some(model) = model {
            let models = server.request("model/list", json!({})).await?;
            anyhow::ensure!(models["data"].as_array().is_some_and(|models| models.iter().any(|m| m["id"] == model || m["model"] == model)), "Selected model has not been confirmed available on the execution host");
        }
        crate::agent_router::quota_from_codex(&account, &limits, crate::agent_router::now())
    }).await;
    let _ = child.start_kill();
    let _ = child.wait().await;
    result.context("Codex quota query timed out")?
}

fn already_there(error: &anyhow::Error) -> bool {
    error.chain().any(|cause| {
        cause
            .downcast_ref::<RpcError>()
            .is_some_and(|rpc| rpc.message.starts_with("no rollout found") || rpc.message.starts_with("no archived rollout found"))
    })
}

///
async fn name_over(
    server: &AppServer,
    incoming: &mut mpsc::Receiver<Incoming>,
    ask: &TitleAsk,
) -> Result<Option<String>> {
    server
        .request(
            "initialize",
            json!({
                "clientInfo": { "name": CLIENT_NAME, "title": CLIENT_TITLE, "version": texo_proto::version::BUILD_SHA },
                "capabilities": { "experimentalApi": true }
            }),
        )
        .await?;
    server.notify("initialized", json!({})).await?;
    let mut start = json!({ "cwd": ask.cwd, "ephemeral": true });
    if let Some(model) = &ask.model {
        start["model"] = Value::String(model.clone());
    }
    let started = server.request("thread/start", start).await?;
    let thread_id = started
        .pointer("/thread/id")
        .and_then(Value::as_str)
        .context("thread/start did not return a thread ID")?
        .to_string();
    let mut params = json!({
        "threadId": thread_id,
        "input": [{ "type": "text", "text": naming_prompt(ask) }],
        "effort": "low",
    });
    if let Some(model) = &ask.model {
        params["model"] = Value::String(model.clone());
    }
    server.request("turn/start", params).await?;
    while let Some(message) = incoming.recv().await {
        match message {
            Incoming::Notification { method, params } if method == "turn/completed" => {
                return Ok(params.get("turn").and_then(agent_text).and_then(|t| clean_title(&t)));
            }
            Incoming::Request { id, .. } => {
                let _ = server
                    .reply(Reply::Error { id, code: -32601, message: "Tool calls are not accepted during title generation".into() })
                    .await;
            }
            _ => {}
        }
    }
    Ok(None)
}

fn agent_text(turn: &Value) -> Option<String> {
    turn.get("items")?
        .as_array()?
        .iter()
        .rev()
        .find(|item| item.get("type").and_then(Value::as_str) == Some("agentMessage"))
        .and_then(|item| str_of(item, "text"))
}

fn naming_prompt(ask: &TitleAsk) -> String {
    format!(
        "下面是一段对话的开头。用不超过 12 个汉字概括这段对话在做什么，\
         只输出这个标题本身：不要引号、不要句号、不要任何解释。\n\n用户：{}\n助手：{}",
        truncate_chars(&ask.prompt, NAMING_EXCERPT),
        truncate_chars(&ask.reply, NAMING_EXCERPT),
    )
}

fn truncate_chars(text: &str, max: usize) -> String {
    let text = text.trim();
    if text.chars().count() <= max {
        return text.to_string();
    }
    text.chars().take(max).collect::<String>() + "…"
}

// ---------------------------------------------------------------------------
// ---------------------------------------------------------------------------

#[derive(Debug)]
struct RpcError {
    code: i64,
    message: String,
}

impl std::fmt::Display for RpcError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{} (code {})", self.message, self.code)
    }
}

impl std::error::Error for RpcError {}

#[derive(Debug)]
enum Incoming {
    Request {
        id: Value,
        method: String,
        params: Value,
    },
    Notification {
        method: String,
        params: Value,
    },
}

type Pending = Arc<Mutex<Option<HashMap<u64, oneshot::Sender<Result<Value, RpcError>>>>>>;

struct AppServer {
    to_child: mpsc::Sender<String>,
    pending: Pending,
    next_id: AtomicU64,
    skill_dir: std::sync::OnceLock<PathBuf>,
    legacy_guide: AtomicBool,
}

impl AppServer {
    fn connect<R, W>(reader: R, writer: W) -> (Arc<Self>, mpsc::Receiver<Incoming>)
    where
        R: AsyncRead + Unpin + Send + 'static,
        W: AsyncWrite + Unpin + Send + 'static,
    {
        let (to_child, mut from_us) = mpsc::channel::<String>(64);
        let (incoming_tx, incoming_rx) = mpsc::channel::<Incoming>(256);
        let pending: Pending = Arc::new(Mutex::new(Some(HashMap::new())));
        let server = Arc::new(Self {
            to_child,
            pending: Arc::clone(&pending),
            next_id: AtomicU64::new(1),
            skill_dir: std::sync::OnceLock::new(),
            legacy_guide: AtomicBool::new(false),
        });

        let mut writer = writer;
        tokio::spawn(async move {
            while let Some(line) = from_us.recv().await {
                if writer.write_all(line.as_bytes()).await.is_err()
                    || writer.write_all(b"\n").await.is_err()
                    || writer.flush().await.is_err()
                {
                    break;
                }
            }
            let _ = writer.shutdown().await;
        });

        tokio::spawn(async move {
            let mut lines = BufReader::new(reader).lines();
            while let Ok(Some(line)) = lines.next_line().await {
                let Ok(value) = serde_json::from_str::<Value>(&line) else {
                    tracing::debug!(%line, "app-server returned a non-JSON line");
                    continue;
                };
                let method = value.get("method").and_then(Value::as_str).map(str::to_string);
                let id = value.get("id").cloned();
                let params = value.get("params").cloned().unwrap_or(Value::Null);
                match (method, id) {
                    (Some(method), Some(id)) if !id.is_null() => {
                        if incoming_tx
                            .send(Incoming::Request { id, method, params })
                            .await
                            .is_err()
                        {
                            break;
                        }
                    }
                    (Some(method), _) => {
                        if incoming_tx
                            .send(Incoming::Notification { method, params })
                            .await
                            .is_err()
                        {
                            break;
                        }
                    }
                    (None, Some(id)) => {
                        let Some(id) = id.as_u64() else { continue };
                        let waiter = pending.lock().await.as_mut().and_then(|map| map.remove(&id));
                        let Some(waiter) = waiter else { continue };
                        let outcome = match value.get("error") {
                            Some(error) if !error.is_null() => Err(RpcError {
                                code: error.get("code").and_then(Value::as_i64).unwrap_or(0),
                                message: error
                                    .get("message")
                                    .and_then(Value::as_str)
                                    .unwrap_or("app-server reported an error without a reason")
                                    .to_string(),
                            }),
                            _ => Ok(value.get("result").cloned().unwrap_or(Value::Null)),
                        };
                        let _ = waiter.send(outcome);
                    }
                    (None, None) => {}
                }
            }
            pending.lock().await.take();
        });

        (server, incoming_rx)
    }

    // Texo owns this app-server process. Set its roots once before start/resume/fork.
    // A legacy server must still be able to initialize and receive the original turn.
    async fn register_skill(&self) {
        let Some(dir) = self.skill_dir.get() else { return };
        let result = tokio::time::timeout(Duration::from_secs(2),
            self.request("skills/extraRoots/set", json!({"extraRoots":[dir]}))).await;
        let status = match result {
            Ok(Ok(_)) => "registered",
            Ok(Err(error)) if error.downcast_ref::<RpcError>().is_some_and(|e| e.code == -32601) => {
                self.legacy_guide.store(true, Ordering::Relaxed);
                "guide_pending"
            }
            Ok(Err(_)) => "registration_rejected",
            Err(_) => "registration_timeout",
        };
        crate::skill_runtime::record("codex", status);
    }

    async fn request(&self, method: &str, params: Value) -> Result<Value> {
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        let (tx, rx) = oneshot::channel();
        match self.pending.lock().await.as_mut() {
            Some(map) => {
                map.insert(id, tx);
            }
            None => bail!("codex app-server has exited; cannot send {method}"),
        }
        let line = serde_json::to_string(&json!({ "id": id, "method": method, "params": params }))?;
        self.to_child
            .send(line)
            .await
            .map_err(|_| anyhow::anyhow!("codex app-server has closed its input"))?;
        match rx.await {
            Ok(Ok(result)) => Ok(result),
            Ok(Err(error)) => Err(anyhow::Error::new(error)).with_context(|| format!("{method} rejected")),
            Err(_) => bail!("codex app-server exited while waiting for {method}"),
        }
    }

    async fn notify(&self, method: &str, params: Value) -> Result<()> {
        let line = serde_json::to_string(&json!({ "method": method, "params": params }))?;
        self.to_child
            .send(line)
            .await
            .map_err(|_| anyhow::anyhow!("codex app-server has closed its input"))
    }

    async fn reply(&self, reply: Reply) -> Result<()> {
        let line = match reply {
            Reply::Result { id, result } => {
                serde_json::to_string(&json!({ "id": id, "result": result }))?
            }
            Reply::Error { id, code, message } => serde_json::to_string(
                &json!({ "id": id, "error": { "code": code, "message": message } }),
            )?,
        };
        self.to_child
            .send(line)
            .await
            .map_err(|_| anyhow::anyhow!("codex app-server has closed its input"))
    }
}

// ---------------------------------------------------------------------------
// ---------------------------------------------------------------------------

pub async fn run(initial: Option<String>, fork_from: Option<String>, io: crate::panel_host::Io) -> Result<()> {
    let session = std::env::var("TEXO_SESSION")
        .context("texo codex-app must be launched by a texo session (TEXO_SESSION is missing)")?;
    let cwd = std::env::current_dir()
        .context("Failed to get working directory")?
        .canonicalize()
        .context("Failed to canonicalize working directory")?;
    let dir = texo_proto::paths::root().join("agents").join(&session);
    if let Some(source) = fork_from.as_deref() {
        adopt_fork_or_report(&dir, source, THREAD_FILE, "thread_id", io.sink.clone()).await?;
    }
    let log = EventLog::open(&dir, io.sink.clone()).await?.with_journal_generation(io.journal_generation);
    log.replay().await?;

    let bin = crate::agent_tools::program(crate::agent_tools::Tool::Codex);
    let mut child = match crate::panel_host::spawn(crate::panel_host::command(&bin)
        .arg("app-server")
        .current_dir(&cwd)
        .env_remove("TEXO_SESSION")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::inherit())
        .kill_on_drop(true))
    {
        Ok(child) => child,
        Err(error) => {
            log.emit(ev(
                "configuration_error",
                json!({ "message": format!("Cannot start `{bin} app-server`: {error}. Is Codex installed?") }),
            ))
            .await?;
            bail!("Cannot start codex app-server: {error}");
        }
    };
    let stdin_pipe = child.stdin.take().context("Failed to obtain Codex stdin")?;
    let stdout_pipe = child.stdout.take().context("Failed to obtain Codex stdout")?;
    let (server, incoming) = AppServer::connect(stdout_pipe, stdin_pipe);
    if let Some(path) = crate::skill_runtime::directory() {
        let _ = server.skill_dir.set(path);
    } else {
        server.legacy_guide.store(true, Ordering::Relaxed);
        crate::skill_runtime::record("codex", "guide_pending");
    }

    let stdin = BufReader::new(io.input);
    let namer: Namer = Arc::new(name_with_codex);
    let report = report_to_broker(&session);
    let result = run_with(&session, &cwd, &dir, log, server, incoming, stdin, initial, namer, report).await;
    let _ = child.start_kill();
    let _ = child.wait().await;
    result
}

#[allow(clippy::too_many_arguments)]
async fn run_with<I>(
    session: &str,
    cwd: &Path,
    dir: &Path,
    log: EventLog,
    server: Arc<AppServer>,
    mut incoming: mpsc::Receiver<Incoming>,
    input: I,
    initial: Option<String>,
    namer: Namer,
    report: FileReport,
) -> Result<()>
where
    I: AsyncBufReadExt + Unpin,
{
    let mut record = ThreadRecord::load(dir).await;
    let agents = dir.parent().unwrap_or(dir);
    let fork = Fork::load(dir).await;
    if let Some(fork) = &fork {
        record.model = record.model.take().or_else(|| fork.inherited("model"));
        record.effort = record.effort.take().or_else(|| fork.inherited("effort"));
        record.permission_mode = record
            .permission_mode
            .take()
            .or_else(|| fork.inherited("permission_mode"));
        record.title = record.title.take().or_else(|| fork.inherited("title"));
    }
    log.emit(ev(
        "session_started",
        json!({
            "session_id": session,
            "agent": "codex",
            "cwd": cwd,
            "capabilities": [texo_proto::agent_session::MODEL_CONTROL_FEATURE, "session_control_v1", "prompt_receipts_v1", "session_wake_v1", "team_message_v1", "team_exit_v1", "team_policy_cas_v1",
                "prompt", "cancel", "approval", "persistent_transcript", "remote", "streaming", "reasoning", "usage",
                "background_tasks", "codex_thread", "replay", "replay_after", "images", "files", "model_select", "model_select_next_turn", "effort_select_next_turn", "permission_mode", "permission_mode_next_turn", "steer", "steer_expected_turn", "compact", "user_input"
            ]
        }),
    ))
    .await?;

    type BoxFuture<T> = std::pin::Pin<Box<dyn std::future::Future<Output = T> + Send>>;

    let initial_pick = if fork.is_none() && record.can_apply_model_memory() {
        crate::model_memory::recalled(agents, "codex").await
    } else {
        None
    };
    let cached_startup = if record.thread_id.is_none() && fork.is_none() {
        CodexStartupCache::load(agents).await
    } else {
        None
    };

    let mut state = Session::default();
    let mut catalog: Vec<CatalogModel> = Vec::new();
    let mut catalog_emitted = false;
    let mut saved: SavedConfig;
    let mut announced = None;
    let mut resumed_thread = None;
    let mut startup_read: Option<BoxFuture<Result<SavedConfig>>> = None;
    let mut catalog_read: Option<BoxFuture<Result<Value>>> = None;
    let mut thread_read: Option<BoxFuture<Result<Value>>> = None;
    let mut thread_read_done;
    let mut usage_read: Option<BoxFuture<std::result::Result<Result<Value>, tokio::time::error::Elapsed>>> = None;
    let mut collab_read: Option<BoxFuture<std::result::Result<Result<Value>, tokio::time::error::Elapsed>>> = None;
    let mut skills_read: Option<BoxFuture<std::result::Result<Result<Value>, tokio::time::error::Elapsed>>> = None;

    if let Some(cache) = cached_startup {
        if let Some(stored) = record.title.clone() {
            if let Some(longer) = crate::agent_panel::relengthened_title(dir, &stored).await {
                record.title = Some(longer);
                if let Err(error) = record.save(dir).await {
                    tracing::warn!(error = %format!("{error:#}"), "Failed to save expanded title");
                }
            }
        }
        if let Some(title) = record.title.clone().or_else(|| Some("Codex".into())) {
            log.emit(ev("title", json!({ "text": title }))).await?;
        }
        state.tasks = crate::agent_tasks::Tasks::restore(dir, "codex").await;
        log.emit_all(state.tasks.snapshot("codex").into_iter().collect()).await?;
        catalog = cache.models;
        saved = SavedConfig {
            model: cache.default_model,
            effort: cache.default_effort,
            ..SavedConfig::default()
        };
        state.set_selection(record.model.clone(), record.effort.clone());
        if let Some(pick) = &initial_pick {
            apply_model_memory(&mut state, &catalog, pick);
        }
        if let Some(mode) = record.permission_mode.as_deref() {
            if let Err(message) = state.select_permission_mode(mode) {
                tracing::warn!(%message, "Unrecognized permission tier in codex.json; using Codex configuration");
            }
        } else if let Some(pick) = crate::mode_memory::recalled(agents, "codex").await
            && let Err(message) = state.select_permission_mode(&pick)
        {
            tracing::warn!(%message, "Unrecognized saved permission tier; using Codex configuration");
        }
        log.emit(ev("model_catalog", json!({ "models": catalog_json(&catalog) }))).await?;
        catalog_emitted = true;
        log.emit(ev("permission_modes", json!({ "modes": permission_modes_json() }))).await?;
        emit_model_selection(&log, &catalog, &state, &saved).await?;
        if let Some(mode) = state.permission_mode() {
            log.emit(ev("permission_mode_selected", json!({ "mode": mode }))).await?;
        }
        log.emit(ev(
            "configuration_applied",
            json!({ "source": "codex", "model": state.model(), "thread_id": state.thread_id() }),
        ))
        .await?;
        thread_read_done = false;
        startup_read = Some(Box::pin(codex_handshake(Arc::clone(&server), cwd.to_path_buf())));
    } else {
        let init = tokio::time::timeout(
            HANDSHAKE_TIMEOUT,
            server.request(
                "initialize",
                json!({
                    "clientInfo": {
                        "name": CLIENT_NAME,
                        "title": CLIENT_TITLE,
                        "version": texo_proto::version::BUILD_SHA
                    },
                    "capabilities": { "experimentalApi": true }
                }),
            ),
        )
        .await
        .unwrap_or_else(|_| Err(anyhow::anyhow!("No response within {} seconds", HANDSHAKE_TIMEOUT.as_secs())));
        if let Err(error) = init {
            log.emit(ev(
                "configuration_error",
                json!({ "message": format!("codex app-server handshake failed: {error:#}") }),
            ))
            .await?;
            bail!("codex app-server handshake failed: {error:#}");
        }
        server.notify("initialized", json!({})).await?;
        server.register_skill().await;
        if let Some(stored) = record.title.clone() {
            if let Some(longer) = crate::agent_panel::relengthened_title(dir, &stored).await {
                record.title = Some(longer);
                if let Err(error) = record.save(dir).await {
                    tracing::warn!(error = %format!("{error:#}"), "Failed to save expanded title");
                }
            }
        }
        if let Some(title) = record.title.clone().or_else(|| fork.is_none().then(|| "Codex".into())) {
            log.emit(ev("title", json!({ "text": title }))).await?;
        }

        state.tasks = crate::agent_tasks::Tasks::restore(dir, "codex").await;
        if let Some(source) = fork
            .as_ref()
            .filter(|_| record.thread_id.is_none())
            .and_then(|f| f.agent_session.clone())
        {
            match server
                .request("thread/fork", json!({ "threadId": source, "cwd": cwd }))
                .await
            {
                Ok(response) => {
                    if let Some(thread) = response.get("thread") {
                        state.adopt_thread(thread);
                    }
                    state.adopt_permissions(&response);
                    if let Some(id) = state.thread_id() {
                        record.thread_id = Some(id.to_string());
                        record.cwd = Some(cwd.display().to_string());
                        if let Err(error) = record.save(dir).await {
                            tracing::warn!(error = %format!("{error:#}"), "Failed to save forked Codex thread ID; cannot resume after reopening");
                        }
                    }
                }
                Err(error) => {
                    tracing::warn!(%source, error = %format!("{error:#}"), "thread/fork failed; this fork starts from scratch in Codex");
                    log.emit(ev(
                        "protocol_error",
                        json!({ "message": format!("Codex fork failed ({error:#}): panel history is retained, but the model does not remember this conversation") }),
                    ))
                    .await?;
                }
            }
        }
        // A fork inherits the parent's turns. They are context, not writes by this
        // session; initialize an empty ownership list instead of importing them.
        let mut resumed_files = fork.as_ref().and_then(|_| state.thread_id()).map(|_| Vec::new());
        if let Some(thread_id) = record.thread_id.clone().filter(|_| state.thread_id().is_none()) {
            match server
                .request("thread/resume", json!({ "threadId": thread_id, "cwd": cwd }))
                .await
            {
                Ok(response) => {
                    state.adopt_permissions(&response);
                    if let Some(thread) = response.get("thread") {
                        resumed_thread = Some(thread.clone());
                        state.adopt_thread(thread);
                        resumed_files = if fork.is_some() { Some(Vec::new()) } else { thread_file_paths(thread) };
                        if record.title.is_none() {
                            if let Some(title) = thread_title(thread) {
                                remember_title(&mut record, dir, &log, title).await?;
                            }
                        }
                    }
                }
                Err(error) => {
                    // A transient resume failure is not evidence that the original
                    // conversation was deleted. Keep its durable handle; the host
                    // retries this same session instead of silently opening another.
                    return Err(error).context("Original Codex conversation has not resumed yet; retrying automatically");
                }
            }
        }
        log.emit_all(state.tasks.snapshot("codex").into_iter().collect()).await?;
        announce_thread(&report, &record, cwd, &mut announced).await;
        if let (Some(thread_id), Some(paths)) = (state.thread_id(), resumed_files) {
            report(FileWrites::History { thread_id: thread_id.to_string(), paths }).await;
        }
        let srv = Arc::clone(&server);
        catalog_read = Some(Box::pin(async move { srv.request("model/list", json!({})).await }));
        log.emit(ev("permission_modes", json!({ "modes": permission_modes_json() })))
            .await?;
        state.set_selection(record.model.clone(), record.effort.clone());
        if let Some(mode) = record.permission_mode.as_deref() {
            if let Err(message) = state.select_permission_mode(mode) {
                tracing::warn!(%message, "Unrecognized permission tier in codex.json; using Codex configuration");
            }
        } else if record.thread_id.is_none()
            && fork.is_none()
            && let Some(pick) = crate::mode_memory::recalled(agents, "codex").await
            && let Err(message) = state.select_permission_mode(&pick)
        {
            tracing::warn!(%message, "Unrecognized saved permission tier; using Codex configuration");
        }
        saved = SavedConfig::read(&server, cwd).await;
        if state.permission_mode().is_none() {
            state.permissions = saved.permissions();
        }
        thread_read_done = state.permission_mode().is_some() || state.thread_id().is_some();
        if !thread_read_done {
            let srv = Arc::clone(&server);
            let params = thread_start_params(&state, cwd);
            thread_read = Some(Box::pin(async move { srv.request("thread/start", params).await }));
        }
        emit_model_selection(&log, &catalog, &state, &saved).await?;
        if let Some(mode) = state.permission_mode() {
            log.emit(ev("permission_mode_selected", json!({ "mode": mode }))).await?;
        }
        log.emit(ev(
            "configuration_applied",
            json!({ "source": "codex", "model": state.model(), "thread_id": state.thread_id() }),
        ))
        .await?;
        let srv = Arc::clone(&server);
        usage_read = Some(Box::pin(async move {
            tokio::time::timeout(Duration::from_secs(10), srv.request("account/rateLimits/read", json!({}))).await
        }));
        let srv = Arc::clone(&server);
        collab_read = Some(Box::pin(async move {
            tokio::time::timeout(Duration::from_secs(10), srv.request("collaborationMode/list", json!({}))).await
        }));
        let srv = Arc::clone(&server);
        let skills_cwd = cwd.to_path_buf();
        skills_read = Some(Box::pin(async move {
            tokio::time::timeout(Duration::from_secs(10), srv.request("skills/list", json!({ "cwds": [skills_cwd] }))).await
        }));
    }

    let mut queued = log.initial_prompt(initial)
        .filter(|text| !text.trim().is_empty())
        .map(|text| (text, Vec::new(), Vec::new(), None, None::<texo_proto::agent_session::RequiredModel>))
        .into_iter()
        .collect::<VecDeque<_>>();
    let mut lines = input.lines();
    //
    let (named_tx, mut named_rx) = mpsc::channel::<String>(1);
    let mut said: Option<String> = None;
    let mut naming_sent = false;

    let mut usage_updated = HashSet::<String>::new();
    let mut usage_plan_updated = false;

    if let Some(recovery) = log.take_recovery().await {
        use crate::agent_recovery::Decision;
        let last = resumed_thread.as_ref().and_then(|t| t["turns"].as_array()).and_then(|turns| turns.last());
        match last.and_then(|turn| turn["status"].as_str()) {
            Some("completed") => {
                if let Some(items) = last.and_then(|turn| turn["items"].as_array()) {
                    for item in items.iter().filter(|item| item["type"] == "agentMessage") {
                        log.emit_all(state.item_completed(item).events).await?;
                    }
                }
                log.emit(ev("turn_completed", json!({"recovered":true}))).await?;
            }
            Some("inProgress" | "in_progress") => {
                state.turn = Some(Turn { id:last.and_then(|t|t["id"].as_str()).map(str::to_owned),
                    started_emitted:true, interrupting:false });
                log.emit(ev("turn_started", json!({"turn_id":state.turn.as_ref().and_then(|t|t.id.clone()),
                    "model":state.model(),"recovered":true}))).await?;
            }
            status => match recovery {
                Decision::Continue(source) if status == Some("interrupted") && state.thread_id().is_some() && queued.is_empty() => {
                    log.emit(ev("recovery_attempted", json!({"source_sequence":source}))).await?;
                    start_turn(&server, &log, &mut state, &mut record, &catalog, &saved, dir, cwd,
                        crate::agent_recovery::CONTINUE.into(), vec![], vec![], Some(format!("recovery-{source}")), Some("texo_recovery")).await?;
                }
                Decision::Check(message) => log.emit(ev("recovery_blocked", json!({"message":message}))).await?,
                Decision::Continue(_) => log.emit(ev("recovery_blocked", json!({"message":"Conversation or original task result is unverified; check original records before continuing"}))).await?,
            },
        }
    }

    loop {
        if thread_read_done && !state.cancelling() {
            if let Some((text, images, files, request_id, require_model)) = queued.pop_front() {
                if let Some(required) = require_model {
                    let reason = if state.turn_active() { Some("runtime_busy") }
                        else if state.selected_model() != Some(required.model.as_str())
                            || state.effort() != Some(required.effort.as_str()) { Some("model_selection_changed") }
                        else { None };
                    if let Some(reason) = reason {
                        log.emit(ev("prompt_rejected", json!({"request_id":request_id,"reason":reason}))).await?;
                        continue;
                    }
                }
                said = Some(text.clone());
                start_turn(&server, &log, &mut state, &mut record, &catalog, &saved, dir, cwd, text, images, files, request_id, None).await?;
                announce_thread(&report, &record, cwd, &mut announced).await;
                continue;
            }
        }
        tokio::select! {
            result = async { startup_read.as_mut().expect("startup_read present").await }, if startup_read.is_some() => {
                startup_read = None;
                match result {
                    Ok(live_saved) => {
                        let prev_shown = shown(&catalog, state.model(), state.effort(), &saved);
                        saved = live_saved;
                        if state.permission_mode().is_none() {
                            state.permissions = saved.permissions();
                            if let Some(mode) = state.permission_mode() {
                                log.emit(ev("permission_mode_selected", json!({ "mode": mode }))).await?;
                            }
                        }
                        let next_shown = shown(&catalog, state.model(), state.effort(), &saved);
                        if next_shown != prev_shown {
                            emit_model_selection(&log, &catalog, &state, &saved).await?;
                        }
                        let srv = Arc::clone(&server);
                        catalog_read = Some(Box::pin(async move { srv.request("model/list", json!({})).await }));
                        let srv = Arc::clone(&server);
                        usage_read = Some(Box::pin(async move {
                            tokio::time::timeout(Duration::from_secs(10), srv.request("account/rateLimits/read", json!({}))).await
                        }));
                        let srv = Arc::clone(&server);
                        collab_read = Some(Box::pin(async move {
                            tokio::time::timeout(Duration::from_secs(10), srv.request("collaborationMode/list", json!({}))).await
                        }));
                        let srv = Arc::clone(&server);
                        let skills_cwd = cwd.to_path_buf();
                        skills_read = Some(Box::pin(async move {
                            tokio::time::timeout(Duration::from_secs(10), srv.request("skills/list", json!({ "cwds": [skills_cwd] }))).await
                        }));
                        if state.permission_mode().is_some() || state.thread_id().is_some() {
                            thread_read_done = true;
                        } else {
                            let srv = Arc::clone(&server);
                            let params = thread_start_params(&state, cwd);
                            thread_read = Some(Box::pin(async move { srv.request("thread/start", params).await }));
                        }
                    }
                    Err(error) => {
                        if !queued.is_empty() {
                            log.emit(ev("turn_failed", json!({ "message": format!("codex app-server handshake failed: {error:#}"), "reason": "setup_failed" }))).await?;
                        }
                        log.emit(ev(
                            "configuration_error",
                            json!({ "message": format!("codex app-server handshake failed: {error:#}") }),
                        ))
                        .await?;
                        bail!("codex app-server handshake failed: {error:#}");
                    }
                }
            }
            response = async { catalog_read.as_mut().expect("catalog_read present").await }, if catalog_read.is_some() => {
                catalog_read = None;
                match response {
                    Ok(response) => {
                        let parsed = parse_catalog(&response);
                        if !parsed.is_empty() {
                            let changed = !catalog_emitted || parsed != catalog;
                            catalog = parsed;
                            CodexStartupCache::save(agents, &catalog, &saved).await;
                            if changed {
                                if record.can_apply_model_memory() && let Some(pick) = &initial_pick {
                                    apply_model_memory(&mut state, &catalog, pick);
                                }
                                log.emit(ev("model_catalog", json!({ "models": catalog_json(&catalog) }))).await?;
                                catalog_emitted = true;
                                emit_model_selection(&log, &catalog, &state, &saved).await?;
                            }
                        }
                    }
                    Err(error) => tracing::warn!(error = %format!("{error:#}"), "model/list failed; model switching is unavailable in the panel"),
                }
            }
            response = async { thread_read.as_mut().expect("thread_read present").await }, if thread_read.is_some() => {
                thread_read = None;
                thread_read_done = true;
                match response {
                    Ok(response) => {
                        if let Some(thread) = response.get("thread") {
                            state.adopt_thread(thread);
                        }
                        let before = state.permission_mode();
                        state.adopt_permissions(&response);
                        let now = state.permission_mode();
                        if now.is_some() && now != before {
                            log.emit(ev("permission_mode_selected", json!({ "mode": now }))).await?;
                        }
                        emit_model_selection(&log, &catalog, &state, &saved).await?;
                    }
                    Err(error) => {
                        tracing::warn!(error = %format!("{error:#}"), "Cannot open a Codex thread at startup; hiding permission tiers for now");
                    }
                }
            }
            snapshot = async { usage_read.as_mut().expect("usage_read present").await }, if usage_read.is_some() => {
                usage_read = None;
                if let Ok(Ok(snapshot)) = snapshot {
                    let mut out = rate_limits(&snapshot);
                    // Preserve newer notifications while still filling missing buckets from the initial read.
                    if let Some(fields) = out.events.first_mut().map(|event| &mut event.fields) {
                        if let Some(windows) = fields.get_mut("windows").and_then(Value::as_array_mut) {
                            windows.retain(|w| !usage_updated.contains(w["id"].as_str().unwrap_or("")));
                        }
                        if usage_plan_updated { fields["plan"] = Value::Null; }
                    }
                    log.emit_all(out.events).await?;
                }
            }
            collab = async { collab_read.as_mut().expect("collab_read present").await }, if collab_read.is_some() => {
                collab_read = None;
                if let Ok(Ok(response)) = collab
                    && let Some(plan) = parse_collaboration_plan(&response)
                {
                    state.enable_plan_mode(plan);
                    log.emit(ev("permission_modes", json!({ "modes": permission_modes_json_for(true) }))).await?;
                    if record.permission_mode.as_deref() == Some("plan")
                        && state.select_permission_mode("plan").is_ok()
                    {
                        log.emit(ev("permission_mode_selected", json!({ "mode": "plan" }))).await?;
                    }
                }
            }
            skills = async { skills_read.as_mut().expect("skills_read present").await }, if skills_read.is_some() => {
                skills_read = None;
                if let Ok(Ok(response)) = skills {
                    if let Some(dir) = server.skill_dir.get() {
                        let expected = dir.join("SKILL.md");
                        let seen = response["data"].as_array().into_iter().flatten()
                            .flat_map(|bucket| bucket["skills"].as_array().into_iter().flatten())
                            .any(|s| s["enabled"] != false && s["name"] == texo_agent_protocol::texo_skill::NAME
                                && s["path"].as_str().is_some_and(|path| Path::new(path) == expected));
                        if seen {
                            server.legacy_guide.store(false, Ordering::Relaxed);
                            crate::skill_runtime::record("codex", "listed");
                        }
                    }
                    let commands = parse_skills_commands(&response);
                    if !commands.is_empty() {
                        log.emit(ev("available_commands", json!({ "commands": commands }))).await?;
                    }
                }
            }
            line = lines.next_line() => {
                let Some(line) = line.context("Failed to read panel input")? else {
                    if let Some(action) = state.cancel().actions.pop() {
                        perform(&server, action).await;
                    }
                    break;
                };
                if line.trim().is_empty() {
                    continue;
                }
                match log.admit_input(&line).await {
                    Ok(false) => continue,
                    Ok(true) => {},
                    Err(error) => { log.emit(ev("protocol_error", json!({"message":format!("{error:#}")}))).await?; continue; }
                }
                match serde_json::from_str::<Input>(&line) {
                    Ok(Input::Configure {} | Input::ResetConfiguration) => {
                        log.emit(ev(
                            "configuration_applied",
                            json!({ "source": "codex", "model": state.model(), "thread_id": state.thread_id() }),
                        ))
                        .await?;
                    }
                    Ok(Input::Replay { after }) => {
                        log.replay_from(after).await?;
                    }
                    Ok(Input::TeamExit {request_id,after_sequence}) => {
                        if !texo_proto::agent_session::valid_request_id(&request_id) || !thread_read_done || state.turn_active() || !queued.is_empty() || !state.pending.is_empty() || !state.async_inputs.is_empty() || !state.sync_inputs.is_empty() || log.current_sequence().await!=after_sequence {
                            log.emit(ev("wake_deferred",json!({"request_id":request_id,"reason":"runtime_busy_or_changed"}))).await?;
                        } else {log.emit(ev("team_exited",json!({"request_id":request_id}))).await?;break;}
                    }
                    Ok(Input::TeamMessage { request_id, text, after_sequence }) => {
                        let reason = if !texo_proto::agent_session::valid_request_id(&request_id)
                            || text.trim().is_empty() || text.len() > 128*1024 { Some("invalid_notification") }
                            else if !thread_read_done || state.turn_active() || !queued.is_empty()
                                || !state.pending.is_empty() || !state.async_inputs.is_empty() || !state.sync_inputs.is_empty() { Some("runtime_busy") }
                            else if state.thread_id().is_none() { Some("no_user_goal") }
                            else if log.current_sequence().await != after_sequence { Some("state_changed") }
                            else { None };
                        if let Some(reason) = reason {
                            log.emit(ev("wake_deferred", json!({"request_id":request_id,"reason":reason}))).await?;
                        } else {
                            start_turn(&server, &log, &mut state, &mut record, &catalog, &saved, dir, cwd,
                                text, vec![], vec![], Some(request_id), Some("texo_team")).await?;
                        }
                    }
                    Ok(Input::SessionWake { request_id, text, after_sequence }) => {
                        let reason = if !texo_proto::agent_session::valid_request_id(&request_id)
                            || text.trim().is_empty() || text.len() > 128*1024 { Some("invalid_notification") }
                            else if !thread_read_done || state.turn_active() || !queued.is_empty()
                                || !state.pending.is_empty() || !state.async_inputs.is_empty() || !state.sync_inputs.is_empty() { Some("runtime_busy") }
                            else if state.thread_id().is_none() { Some("no_user_goal") }
                            else if log.current_sequence().await != after_sequence { Some("state_changed") }
                            else { None };
                        if let Some(reason) = reason {
                            log.emit(ev("wake_deferred", json!({"request_id":request_id,"reason":reason}))).await?;
                        } else {
                            start_turn(&server, &log, &mut state, &mut record, &catalog, &saved, dir, cwd,
                                text, vec![], vec![], Some(request_id), Some("texo_supervision")).await?;
                        }
                    }
                    Ok(Input::Steer { text, images, files, .. }) if text.trim().is_empty() && images.is_empty() && files.is_empty() => {}
                    Ok(Input::Steer { text, images, files, request_id, expected_turn_id }) => {
                        let active_turn_id = state.turn.as_ref().and_then(|t| t.id.as_deref());
                        let valid_turn = thread_read_done
                            && state.turn_active()
                            && !state.cancelling()
                            && active_turn_id.is_some()
                            && expected_turn_id.as_deref().is_none_or(|exp| Some(exp) == active_turn_id);
                        if !valid_turn {
                            log.emit(ev("steer_rejected", json!({
                                "request_id": request_id,
                                "reason": "turn_changed_or_inactive"
                            }))).await?;
                        } else {
                            said.get_or_insert_with(|| text.clone());
                            start_turn(&server, &log, &mut state, &mut record, &catalog, &saved, dir, cwd,
                                text, images, files, request_id, None).await?;
                        }
                    }
                    Ok(Input::Compact) => {
                        if !thread_read_done || state.turn_active() || !queued.is_empty()
                            || !state.pending.is_empty() || !state.async_inputs.is_empty() || !state.sync_inputs.is_empty()
                        {
                            log.emit(ev("protocol_error", json!({ "message": "Cannot compact conversation while a turn is active" }))).await?;
                        } else if let Some(tid) = state.thread_id().map(str::to_string) {
                            if let Err(error) = server.request("thread/compact/start", json!({ "threadId": tid })).await {
                                log.emit(ev("protocol_error", json!({ "message": format!("Compaction failed: {error:#}") }))).await?;
                            }
                        } else {
                            log.emit(ev("protocol_error", json!({ "message": "Conversation has not started yet" }))).await?;
                        }
                    }
                    Ok(Input::Prompt { text, images, files, .. }) if text.trim().is_empty() && images.is_empty() && files.is_empty() => {}
                    Ok(Input::Prompt { text, images, files, request_id }) => {
                        queued.push_back((text, images, files, request_id, None));
                    }
                    Ok(Input::PromptWithModel { request_id, text, require_model }) => {
                        queued.push_back((text, vec![], vec![], Some(request_id), Some(require_model)));
                    }
                    Ok(Input::SelectModelExact { model, effort, operation_id, journal_generation }) => {
                        if log.journal_generation() != Some(journal_generation.as_str()) {
                            continue;
                        }
                        let current = shown(&catalog, state.model(), state.effort(), &saved);
                        let result = exact_selection(&catalog, &current, model, effort);
                        let receipt = match result {
                            Ok((model, effort)) => {
                                let mut updated = record.clone();
                                updated.model = Some(model.clone());
                                updated.effort = effort.clone();
                                match updated.save(dir).await {
                                    Ok(()) => {
                                        record = updated;
                                        state.selected_model = Some(model.clone());
                                        state.effort = effort.clone();
                                        emit_model_selection(&log, &catalog, &state, &saved).await?;
                                        json!({"status":"applied","selection":{"model":model,"effort":effort}})
                                    }
                                    Err(error) => {
                                        tracing::warn!(%error, "Could not persist Codex model selection");
                                        json!({"status":"failed","reason":"selection_not_saved"})
                                    }
                                }
                            }
                            Err(reason) => json!({
                                "status": if catalog.is_empty() {"unconfirmed"} else {"unsupported"},
                                "reason":reason,
                            }),
                        };
                        let mut receipt = receipt;
                        receipt["operation_id"] = json!(operation_id);
                        log.emit(ev("model_selection_receipt", receipt)).await?;
                    }
                    Ok(Input::SelectModel { model, effort, remember }) => {
                        match resolve_selection(&catalog, state.model(), state.effort(), &saved, model, effort) {
                            Ok((model, effort)) => {
                                if let Some(m) = model.as_ref() {
                                    record.model = Some(m.clone());
                                }
                                if let Some(e) = effort.as_ref() {
                                    record.effort = Some(e.clone());
                                }
                                if let Err(error) = record.save(dir).await {
                                    tracing::warn!(error = %format!("{error:#}"), "Failed to save model selection; reopening will use the default");
                                }
                                state.set_selection(model, effort);
                                if let Some(picked) = state.model().filter(|_| remember) {
                                    let picked = picked.to_string();
                                    let level = state.effort().map(str::to_string);
                                    crate::model_memory::remember(agents, "codex", &picked, level.as_deref()).await;
                                }
                                emit_model_selection(&log, &catalog, &state, &saved).await?;
                            }
                            Err(message) => {
                                log.emit(ev("model_selection_error", json!({ "message": message }))).await?;
                            }
                        }
                    }
                    Ok(Input::RestoreTeamPermissions{mode,after_sequence}) => {
                        if state.turn_active() || !queued.is_empty() || !state.pending.is_empty() || !state.async_inputs.is_empty() || !state.sync_inputs.is_empty() || log.current_sequence().await!=after_sequence {log.emit(ev("team_policy_deferred",json!({"mode":mode}))).await?;}
                        else {match state.select_permission_mode(&mode) {
                        Ok(()) => {
                            record.permission_mode = state.selected_permission_mode().map(|m| m.id.to_string());
                            if let Err(error) = record.save(dir).await {
                                tracing::warn!(error = %format!("{error:#}"), "Failed to save permission tier; reopening will use the default");
                            }
                            log.emit(ev("permission_mode_selected", json!({ "mode": state.permission_mode() })))
                                .await?;
                        }
                        Err(message) => {
                            log.emit(ev("permission_mode_error", json!({ "message": message }))).await?;
                        }
                    }}
                    }
                    Ok(Input::SelectPermissionMode { remember, mode }) => match state.select_permission_mode(&mode) {
                        Ok(()) => {
                            record.permission_mode = state.selected_permission_mode().map(|m| m.id.to_string());
                            if remember && let Some(picked) = record.permission_mode.as_deref() {
                                crate::mode_memory::remember(agents, "codex", picked).await;
                            }
                            if let Err(error) = record.save(dir).await {
                                tracing::warn!(error = %format!("{error:#}"), "Failed to save permission tier; reopening will use the default");
                            }
                            log.emit(ev("permission_mode_selected", json!({ "mode": state.permission_mode() })))
                                .await?;
                        }
                        Err(message) => {
                            log.emit(ev("permission_mode_error", json!({ "message": message }))).await?;
                        }
                    },
                    Ok(Input::Cancel) => {
                        if !state.turn_active() { log.emit(ev("cancel_requested",json!({}))).await?; }
                        if !thread_read_done && !queued.is_empty() {
                            queued.clear();
                            log.emit(ev("turn_cancelled", json!({}))).await?;
                        }
                        let out = state.cancel();
                        log.emit_all(out.events).await?;
                        for reply in out.replies {
                            server.reply(reply).await?;
                        }
                        for action in out.actions {
                            perform(&server, action).await;
                        }
                    }
                    Ok(Input::AnswerQuestions { request_id, answers, cancel }) => {
                        if let Some(out) = state.answer_sync_input(&request_id, &answers, cancel) {
                            log.emit_all(out.events).await?;
                            for reply in out.replies {
                                server.reply(reply).await?;
                            }
                        } else if cancel {
                            log.emit_all(state.resolve_async_input(&request_id, &answers, true).events).await?;
                        } else {
                            let delivered = match state.async_answer(&request_id, &answers) {
                                Ok(text) => start_turn(&server, &log, &mut state, &mut record, &catalog, &saved,
                                    dir, cwd, text, Vec::new(), Vec::new(), None, None).await?,
                                Err(error) => {
                                    log.emit(ev("protocol_error", json!({"message":error.to_string()}))).await?;
                                    false
                                }
                            };
                            if delivered {
                                log.emit_all(state.resolve_async_input(&request_id, &answers, false).events).await?;
                            } else if let Some(fields) = state.async_inputs.get(&request_id) {
                                // The client removes the submitted card optimistically. Restore it
                                // when Codex rejects the answer so the user can retry.
                                log.emit(ev("user_input_required", fields.clone())).await?;
                            }
                        }
                    }
                    Ok(Input::Approval { approval_id, decision }) => {
                        let out = state.approve(&approval_id, decision);
                        log.emit_all(out.events).await?;
                        for reply in out.replies {
                            server.reply(reply).await?;
                        }
                    }
                    Err(error) => {
                        log.emit(ev("protocol_error", json!({ "message": error.to_string() })))
                            .await?;
                    }
                }
            }
            Some(title) = named_rx.recv() => {
                if let Some(thread_id) = state.thread_id() {
                    if let Err(error) = server
                        .request("thread/name/set", json!({ "threadId": thread_id, "name": title }))
                        .await
                    {
                        tracing::warn!(error = %format!("{error:#}"), "Cannot save title to Codex; only the panel title changed");
                    }
                }
                record.named = true;
                remember_title(&mut record, dir, &log, title).await?;
            }
            message = incoming.recv() => {
                let Some(message) = message else {
                    if state.turn_active() {
                        log.emit(ev("turn_failed", json!({ "message": "codex app-server exited", "reason": "runtime_exited" })))
                            .await?;
                    }
                    state.tasks.unconfirmed();
                    log.emit_all(state.tasks.updates("codex").into_iter().collect()).await?;
                    log.emit(ev("session_ended", json!({}))).await?;
                    bail!("codex app-server exited");
                };
                match message {
                    Incoming::Notification { method, params } => {
                        let out = state.on_notification(&method, &params);
                        if method == "account/rateLimits/updated" {
                            if let Some(event) = out.events.first() {
                                usage_plan_updated |= event.fields["plan"].is_string();
                                if let Some(windows) = event.fields["windows"].as_array() {
                                    usage_updated.extend(windows.iter().filter_map(|w| str_of(w, "id")));
                                }
                            }
                        }
                        if !out.touched.is_empty()
                            && let Some(thread_id) = state.thread_id()
                        {
                            report(FileWrites::After { thread_id: thread_id.to_string(), paths: out.touched }).await;
                        }
                        log.emit_all(out.events).await?;
                        for reply in out.replies {
                            server.reply(reply).await?;
                        }
                        if method == "turn/completed" && !record.named && !naming_sent
                            && params["threadId"].as_str().is_none_or(|id| Some(id) == state.thread_id()) {
                            if let Some(prompt) = said.clone() {
                                naming_sent = true;
                                let ask = TitleAsk {
                                    cwd: cwd.to_path_buf(),
                                    prompt,
                                    reply: params.get("turn").and_then(agent_text).unwrap_or_default(),
                                    model: catalog.iter().any(|m| m.id == NAMING_MODEL)
                                        .then(|| NAMING_MODEL.to_string()),
                                };
                                let namer = Arc::clone(&namer);
                                let tx = named_tx.clone();
                                tokio::spawn(async move {
                                    if let Some(title) = namer(ask).await {
                                        let _ = tx.send(title).await;
                                    }
                                });
                            }
                        }
                    }
                    Incoming::Request { id, method, params } => {
                        let out = state.on_request(id, &method, &params);
                        log.emit_all(out.events).await?;
                        for reply in out.replies {
                            server.reply(reply).await?;
                        }
                    }
                }
            }
        }
    }
    log.emit(ev("session_ended", json!({}))).await?;
    Ok(())
}

async fn emit_model_selection(
    log: &EventLog,
    catalog: &[CatalogModel],
    state: &Session,
    saved: &SavedConfig,
) -> Result<()> {
    let (model, effort) = shown(catalog, state.model(), state.effort(), saved);
    let notes = catalog.iter().find(|m| Some(m.id.as_str()) == model.as_deref())
        .map(|m| m.effort_notes.clone()).unwrap_or_default();
    log.emit(ev("model_selected", json!({
        "model": model, "effort": effort, "effort_notes": notes
    }))).await
}

async fn perform(server: &AppServer, action: Action) {
    match action {
        Action::Interrupt { thread_id, turn_id } => {
            if let Err(error) = server
                .request("turn/interrupt", json!({ "threadId": thread_id, "turnId": turn_id }))
                .await
            {
                tracing::warn!(error = %format!("{error:#}"), "turn/interrupt failed");
            }
        }
    }
}

fn thread_start_params(state: &Session, cwd: &Path) -> Value {
    let mut start = json!({ "cwd": cwd });
    if let Some(model) = state.selected_model() {
        start["model"] = Value::String(model.to_string());
    }
    if let Some(mode) = state.selected_permission_mode() {
        start["approvalPolicy"] = Value::String(mode.approval.to_string());
        start["sandbox"] = Value::String(mode.sandbox.to_string());
    }
    start
}

async fn open_thread(server: &AppServer, state: &mut Session, cwd: &Path) -> Result<()> {
    let response = server.request("thread/start", thread_start_params(state, cwd)).await?;
    if let Some(thread) = response.get("thread") {
        state.adopt_thread(thread);
    }
    state.adopt_permissions(&response);
    Ok(())
}

#[allow(clippy::too_many_arguments)]
async fn start_turn(
    server: &AppServer,
    log: &EventLog,
    state: &mut Session,
    record: &mut ThreadRecord,
    catalog: &[CatalogModel],
    saved: &SavedConfig,
    dir: &Path,
    cwd: &Path,
    text: String,
    images: Vec<AttachmentInput>,
    files: Vec<AttachmentInput>,
    request_id: Option<String>,
    origin: Option<&str>,
) -> Result<bool> {
    let attachments = match save_prompt_attachments(dir, &images, &files).await {
        Ok(saved) => saved,
        Err(error) => {
            log.emit(ev("protocol_error", json!({ "message": format!("Attachment rejected: {error:#}") }))).await?;
            return Ok(false);
        }
    };
    if record.title.is_none() {
        if let Some(title) = derive_title(&text) {
            remember_title(record, dir, log, title).await?;
        }
    }
    log.emit(ev(if matches!(origin,Some("texo_team" | "texo_recovery")) {"agent_message"} else {"user_message"}, json!({ "text": text, "images": attachments.images, "files": attachments.files, "request_id": request_id, "origin": origin,
        "resumes_sequence":crate::agent_recovery::source(request_id.as_deref(), origin) }))).await?;
    if state.thread_id().is_none() {
        let before = state.permission_mode();
        if let Err(error) = open_thread(server, state, cwd).await {
            let out = state.turn_rejected(format!("Cannot open Codex conversation: {error:#}"));
            log.emit_all(out.events).await?;
            return Ok(false);
        }
        let now = state.permission_mode();
        if now.is_some() && now != before {
            log.emit(ev("permission_mode_selected", json!({ "mode": now }))).await?;
        }
    }
    if let Some(id) = state.thread_id().filter(|id| record.thread_id.as_deref() != Some(*id)) {
        record.thread_id = Some(id.to_string());
        record.cwd = Some(cwd.display().to_string());
        if record.permission_mode.is_none() {
            record.permission_mode = state.selected_permission_mode().map(|m| m.id.to_string());
        }
        if let Err(error) = record.save(dir).await {
            tracing::warn!(error = %format!("{error:#}"), "Failed to save Codex thread ID; cannot resume after reopening");
        }
    }
    let Some(thread_id) = state.thread_id().map(str::to_string) else {
        let out = state.turn_rejected("Codex did not return a thread ID".into());
        log.emit_all(out.events).await?;
            return Ok(false);
    };
    let steering = state.turn_active();
    if !steering {
        state.turn = Some(Turn::default());
    }
    let permission = state
        .selected_permission_mode()
        .filter(|_| !steering)
        .map(|m| (m.approval, m.sandbox_policy(saved.workspace_write.as_ref())));
    let mut params = turn_params(
        &thread_id,
        &attachments.text(&text),
        &attachments.image_paths,
        state.selected_model().filter(|_| !steering),
        state.effort().filter(|_| !steering),
        permission,
    );
    let mut pending = server.legacy_guide.load(Ordering::Relaxed);
    let sent_guide = !steering && pending && params["input"].as_array_mut()
        .is_some_and(|parts| crate::skill_runtime::add_guide(&mut pending, &text, parts));
    if !steering {
        apply_collaboration_mode(&mut params, state, catalog, saved);
    }
    let selection = json!({
        "model":params["model"].as_str().or(state.model.as_deref()),
        "effort":params["effort"],
    });
    let active_turn_id = if steering {
        state.turn.as_ref().and_then(|t| t.id.clone())
    } else {
        None
    };
    let response = if let Some(expected_turn_id) = active_turn_id {
        match server
            .request(
                "turn/steer",
                json!({
                    "threadId": thread_id,
                    "expectedTurnId": expected_turn_id,
                    "input": params["input"].clone(),
                }),
            )
            .await
        {
            Ok(resp) => Ok(resp),
            Err(error) if error.downcast_ref::<RpcError>().is_some_and(|r| r.code == -32601) => {
                server.request("turn/start", params).await
            }
            Err(error) => Err(error),
        }
    } else {
        server.request("turn/start", params).await
    };
    match response {
        Ok(response) => {
            if sent_guide {
                server.legacy_guide.store(false, Ordering::Relaxed);
                crate::skill_runtime::record("codex", "guide_sent");
            }
            let mut out = state.turn_accepted(&response);
            if !steering {
                for event in &mut out.events {
                    event.fields["selection"] = selection.clone();
                }
            }
            log.emit_all(out.events).await?;
            Ok(true)
        }
        Err(error) if steering => {
            log.emit(ev(
                "protocol_error",
                json!({ "message": format!("Could not append this message to the current turn: {error:#}") }),
            ))
            .await?;
            Ok(false)
        }
        Err(error) => {
            let out = state.turn_rejected(format!("{error:#}"));
            log.emit_all(out.events).await?;
            Ok(false)
        }
    }
}

#[cfg(test)]
mod tests {

    #[tokio::test]
    async fn a_transient_resume_failure_retains_the_original_conversation_handle() {
        let temp = tempfile::tempdir().unwrap();
        let dir = temp.path().join("session");
        tokio::fs::create_dir_all(&dir).await.unwrap();
        let original = r#"{"thread_id":"original-thread"}"#;
        tokio::fs::write(dir.join(THREAD_FILE), original).await.unwrap();
        let log = EventLog::open_mode(&dir, Sink::Buffer(Arc::new(std::sync::Mutex::new(Vec::new()))), true).await.unwrap();
        let (ours, theirs) = tokio::io::duplex(64 * 1024);
        let (our_read, our_write) = tokio::io::split(ours);
        let (their_read, mut their_write) = tokio::io::split(theirs);
        let (server, incoming) = AppServer::connect(our_read, our_write);
        server.skill_dir.set(PathBuf::from("/fixture/texo skill")).unwrap();
        let fake = tokio::spawn(async move {
            let mut lines = BufReader::new(their_read).lines();
            let mut registration_seen = false;
            while let Ok(Some(line)) = lines.next_line().await {
                let v: Value = serde_json::from_str(&line).unwrap();
                let reply = match v["method"].as_str().unwrap_or_default() {
                    "initialize" => json!({"id":v["id"],"result":{"userAgent":"fixture"}}),
                    "initialized" => continue,
                    "skills/extraRoots/set" => {
                        assert_eq!(v["params"]["extraRoots"], json!(["/fixture/texo skill"]));
                        registration_seen = true;
                        json!({"id":v["id"],"error":{"code":-32601,"message":"unsupported"}})
                    },
                    "thread/resume" => {
                        assert!(registration_seen);
                        assert_eq!(v["params"]["threadId"], "original-thread");
                        json!({"id":v["id"],"error":{"code":-32000,"message":"temporary upstream outage"}})
                    },
                    other => panic!("resume failure must not open another conversation: {other}"),
                };
                their_write.write_all(format!("{reply}\n").as_bytes()).await.unwrap();
            }
        });
        let result = tokio::time::timeout(std::time::Duration::from_secs(5), run_with("recover", temp.path(), &dir,
            log, server, incoming, BufReader::new(tokio::io::empty()), None, no_namer(), no_report())).await.unwrap();
        assert!(result.is_err());
        assert_eq!(tokio::fs::read_to_string(dir.join(THREAD_FILE)).await.unwrap(), original);
        fake.abort(); let _ = fake.await;
    }

    #[tokio::test]
    async fn recovered_codex_checks_upstream_before_continuing_the_original_goal() {
        for status in ["interrupted", "completed", "inProgress", "unknown"] {
            let temp = tempfile::tempdir().unwrap(); let dir = temp.path().join("session");
            tokio::fs::create_dir_all(&dir).await.unwrap();
            tokio::fs::write(dir.join(THREAD_FILE), r#"{"thread_id":"original-thread"}"#).await.unwrap();
            tokio::fs::write(dir.join("events.jsonl"), "{\"type\":\"user_message\",\"seq\":1,\"text\":\"original goal\"}\n{\"type\":\"turn_started\",\"seq\":2}\n").await.unwrap();
            let sink = Arc::new(std::sync::Mutex::new(Vec::new()));
            let log = EventLog::open_mode(&dir, Sink::Buffer(sink.clone()), true).await.unwrap();
            let (ours, theirs) = tokio::io::duplex(64 * 1024);
            let (our_read, our_write) = tokio::io::split(ours);
            let (their_read, mut their_write) = tokio::io::split(theirs);
            let (server, incoming) = AppServer::connect(our_read, our_write);
            let turns = Arc::new(std::sync::atomic::AtomicUsize::new(0)); let sent = turns.clone();
            let fake = tokio::spawn(async move {
                let mut lines = BufReader::new(their_read).lines();
                while let Ok(Some(line)) = lines.next_line().await {
                    let v: Value = serde_json::from_str(&line).unwrap();
                    let result = match v["method"].as_str().unwrap_or_default() {
                        "initialize" => json!({"userAgent":"fixture"}),
                        "initialized" => continue,
                        "thread/resume" => { assert_eq!(v["params"]["threadId"], "original-thread");
                            json!({"thread":{"id":"original-thread","turns":[{"id":"old-turn","status":status,"items":[]}]}}) },
                        "model/list" => json!({"data":[]}),
                        "config/read" => json!({"config":{}}),
                        "account/rateLimits/read" => json!({"rateLimits":{}}),
                        "collaborationMode/list" => json!({"data":[]}),
                        "skills/list" => json!({"data":[]}),
                        "turn/start" => { sent.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                            assert_eq!(v["params"]["threadId"], "original-thread"); json!({"turn":{"id":"continued-turn"}}) },
                        "turn/interrupt" => json!({}),
                        other => panic!("unexpected recovery method {other}"),
                    };
                    their_write.write_all(format!("{}\n", json!({"id":v["id"],"result":result})).as_bytes()).await.unwrap();
                }
            });
            let (panel_write, panel_read) = tokio::io::duplex(1024);
            let closer = tokio::spawn(async move { tokio::time::sleep(std::time::Duration::from_millis(200)).await; drop(panel_write); });
            tokio::time::timeout(std::time::Duration::from_secs(5), run_with("recover", temp.path(), &dir, log, server, incoming,
                BufReader::new(panel_read), Some("startup prompt must not replay".into()), no_namer(), no_report())).await.unwrap().unwrap();
            closer.await.unwrap(); fake.abort(); let _ = fake.await;
            assert_eq!(turns.load(std::sync::atomic::Ordering::SeqCst), usize::from(status == "interrupted"));
            let events: Vec<Value> = sink.lock().unwrap().iter().map(|line| serde_json::from_str(line).unwrap()).collect();
            assert_eq!(events.iter().filter(|e| e["type"] == "agent_message" && e["origin"] == "texo_recovery").count(), usize::from(status == "interrupted"));
            assert!(!events.iter().any(|e| e["type"] == "user_message"), "continuation cannot impersonate another user message");
            if status == "inProgress" {
                assert!(events.iter().any(|e|e["type"]=="turn_started" && e["recovered"]==true));
            }
        }
    }
    #[test]
    fn child_notifications_update_tasks_without_overwriting_parent_conversation() {
        let mut session = Session::default();
        session.adopt_thread(&json!({"id":"parent"}));
        session.on_notification("turn/started", &json!({"threadId":"parent","turn":{"id":"main-turn"}}));
        let child = session.on_notification("thread/started", &json!({"thread":{"id":"child","parentThreadId":"parent","agentNickname":"Reviewer","status":{"type":"active"}}}));
        assert_eq!(kinds(&child), ["tasks_updated"]);
        assert_eq!(session.thread_id(), Some("parent"));
        let done = session.on_notification("turn/completed", &json!({"threadId":"child","turn":{"id":"child-turn","status":"completed"}}));
        assert_eq!(kinds(&done), ["tasks_updated"]);
        assert!(session.turn_active());
        assert_eq!(session.turn.as_ref().unwrap().id.as_deref(), Some("main-turn"));
        assert!(session.on_notification("thread/name/updated", &json!({"threadId":"unrelated","name":"Wrong title"})).events.is_empty());
        let main_done = session.on_notification("turn/completed", &json!({"threadId":"parent","turn":{"status":"completed"}}));
        assert_eq!(kinds(&main_done), ["turn_completed"]);
    }

    #[test]
    fn async_questions_preserve_options_and_survive_their_turn() {
        let mut s = Session::default();
        let item = json!({"type":"agentMessage","id":"call-question","text":"question as text",
            "delivery":"async","questions":[{"title":"如何上线？","options":["分版本","分服务"]},
            {"title":"如何上线？"}, {"title":"备注","options":null}]});
        assert!(s.item_started(&item).events.is_empty());
        assert!(s.on_notification("item/agentMessage/delta", &json!({"itemId":"call-question","delta":"question"})).events.is_empty());
        let out = s.item_completed(&item);
        assert_eq!(kinds(&out), ["user_input_required"]);
        let fields = &out.events[0].fields;
        assert_eq!(fields["delivery"], "async");
        assert_eq!(fields["questions"][0]["options"][1]["label"], "分服务");
        assert_eq!(fields["questions"][2]["options"], json!([]));
        assert_ne!(fields["questions"][0]["id"], fields["questions"][1]["id"]);
        let id = fields["request_id"].as_str().unwrap().to_owned();
        assert!(s.item_completed(&item).events.is_empty());
        s.on_notification("turn/completed", &json!({"turn":{"id":"t1"}}));
        assert!(s.async_answer(&id, &BTreeMap::new()).is_err());
        let answers = BTreeMap::from([("q0".into(), "分服务".into()), ("q1".into(), "自定义答案".into()), ("q2".into(), "备注文字".into())]);
        assert_eq!(s.async_answer(&id, &answers).unwrap(), "Answering your earlier questions:\n\n如何上线？\nAnswer: 分服务\n\n如何上线？\nAnswer: 自定义答案\n\n备注\nAnswer: 备注文字");
        assert_eq!(kinds(&s.resolve_async_input(&id, &answers, false)), ["user_input_resolved"]);
        assert!(s.async_answer(&id, &answers).is_err());
        assert!(s.resolve_async_input(&id, &answers, false).events.is_empty());
        // Ordinary prose and malformed future metadata retain their text.
        for (id, metadata) in [("plain", json!({"delivery":null})), ("empty", json!({"delivery":"async","questions":[]})),
            ("bad", json!({"delivery":"async","questions":[{"title":""}]}))] {
            let mut item = metadata;
            item["id"] = id.into(); item["type"] = "agentMessage".into(); item["text"] = "保留正文".into();
            assert_eq!(kinds(&s.item_completed(&item)), ["assistant_message"]);
        }
    }

    #[tokio::test]
    async fn async_answers_use_the_running_thread_retry_on_failure_and_work_after_completion() {
        let temp = tempfile::tempdir().unwrap();
        let dir = temp.path().join("agent");
        let sink = Arc::new(std::sync::Mutex::new(Vec::<String>::new()));
        let log = EventLog::open(&dir, Sink::Buffer(sink.clone())).await.unwrap();
        let (ours, theirs) = tokio::io::duplex(64 * 1024);
        let (read, write) = tokio::io::split(ours);
        let (server, incoming) = AppServer::connect(read, write);
        let fake = tokio::spawn(async move {
            let (read, mut write) = tokio::io::split(theirs);
            let mut lines = BufReader::new(read).lines();
            let mut starts = 0;
            while let Some(line) = lines.next_line().await.unwrap() {
                let request: Value = serde_json::from_str(&line).unwrap();
                let mut notifications = Vec::new();
                let result = match request["method"].as_str().unwrap() {
                    "initialized" => continue,
                    "initialize" => json!({"userAgent":"fake"}),
                    "config/read" => json!({"config":{"model":"fixture","approval_policy":"never","sandbox_mode":"workspace-write"}}),
                    "model/list" => json!({"data":[]}),
                    "account/rateLimits/read" => json!({}),
                    "collaborationMode/list" => json!({"data":[]}),
                    "skills/list" => json!({"data":[]}),
                    "thread/start" => json!({"thread":{"id":"thr-async","model":"fixture"}}),
                    "turn/steer" => {
                        write.write_all(format!("{}\n",json!({"id":request["id"],"error":{"code":-32601,"message":"Method not found"}})).as_bytes()).await.unwrap();
                        continue;
                    }
                    "turn/start" => {
                        starts += 1;
                        assert_eq!(request["params"]["threadId"], "thr-async");
                        if starts == 1 {
                            for id in ["one", "two", "skip"] {
                                notifications.push(json!({"method":"item/completed","params":{"item":{
                                    "type":"agentMessage","id":id,"text":"fallback","delivery":"async",
                                    "questions":[{"title":format!("问题 {id}"),"options":["A","B"]}]}}}));
                            }
                            notifications.push(json!({"method":"item/completed","params":{"item":{
                                "type":"agentMessage","id":"work","text":"继续独立工作"}}}));
                        } else {
                            let text = request["params"]["input"][0]["text"].as_str().unwrap();
                            assert!(text.contains(if starts == 2 { "问题 one\nAnswer: B" } else { "问题 two\nAnswer: 自由填写" }));
                            if starts == 3 {
                                write.write_all(format!("{}\n",json!({"id":request["id"],"error":{"code":-32000,"message":"temporary failure"}})).as_bytes()).await.unwrap();
                                continue;
                            }
                            notifications.push(json!({"method":"turn/completed","params":{"turn":{"id":"turn-async","status":"completed"}}}));
                        }
                        json!({"turn":{"id":"turn-async","status":"inProgress"}})
                    }
                    other => panic!("unexpected {other}"),
                };
                write.write_all(format!("{}\n",json!({"id":request["id"],"result":result})).as_bytes()).await.unwrap();
                for n in notifications { write.write_all(format!("{n}\n").as_bytes()).await.unwrap(); }
            }
            assert_eq!(starts, 4, "跳过问题不启动模型，发送失败可重试");
        });
        let (mut panel_write, panel_read) = tokio::io::duplex(4096);
        let observed = sink.clone();
        let panel = tokio::spawn(async move {
            async fn wait_event(sink: &Arc<std::sync::Mutex<Vec<String>>>, kind: &str, count: usize) -> Value {
                tokio::time::timeout(Duration::from_secs(5), async {
                    loop {
                        let events: Vec<Value> = sink.lock().unwrap().iter().filter_map(|line| serde_json::from_str(line).ok()).collect();
                        let matches: Vec<&Value> = events.iter().filter(|v| v["type"] == kind).collect();
                        if matches.len() >= count { return matches[count - 1].clone(); }
                        tokio::task::yield_now().await;
                    }
                }).await.expect("runtime event did not arrive")
            }
            panel_write.write_all(b"{\"type\":\"prompt\",\"text\":\"start\"}\n").await.unwrap();
            let one = wait_event(&observed, "user_input_required", 1).await;
            let two = wait_event(&observed, "user_input_required", 2).await;
            let skip = wait_event(&observed, "user_input_required", 3).await;
            wait_event(&observed, "assistant_message", 1).await;
            let answer = |q: &Value, text: &str| format!("{}\n",json!({"type":"user_input","request_id":q["request_id"],"answers":{"q0":text}}));
            panel_write.write_all(answer(&one, "B").as_bytes()).await.unwrap();
            wait_event(&observed, "user_input_resolved", 1).await;
            wait_event(&observed, "turn_completed", 1).await;
            panel_write.write_all(answer(&two, "自由填写").as_bytes()).await.unwrap();
            let retry = wait_event(&observed, "user_input_required", 4).await;
            assert_eq!(retry["request_id"], two["request_id"]);
            panel_write.write_all(answer(&retry, "自由填写").as_bytes()).await.unwrap();
            wait_event(&observed, "user_input_resolved", 2).await;
            wait_event(&observed, "turn_completed", 2).await;
            panel_write.write_all(format!("{}\n",json!({"type":"user_input","request_id":skip["request_id"],"cancel":true})).as_bytes()).await.unwrap();
            assert_eq!(wait_event(&observed, "user_input_resolved", 3).await["cancelled"], true);
        });
        run_with("async", temp.path(), &dir, log, server, incoming, BufReader::new(panel_read), None, no_namer(), no_report()).await.unwrap();
        panel.await.unwrap(); fake.await.unwrap();
    }

    #[test]
    fn plan_updates_only_belong_to_the_current_thread_and_turn() {
        let mut session = Session::default();
        session.thread_id = Some("thread".into());
        session.turn_accepted(&json!({"turn":{"id":"turn"}}));
        let mut params = json!({"threadId":"thread","turnId":"turn","explanation":"Working through tasks","plan":[{"step":"Inspect","status":"inProgress"}]});
        let result = session.on_notification("turn/plan/updated", &params);
        assert_eq!(result.events[0], ev("plan_updated", json!({"steps":[{"step":"Inspect","status":"in_progress"}],"explanation":"Working through tasks"})));
        params["turnId"] = "old-turn".into();
        assert!(session.on_notification("turn/plan/updated", &params).events.is_empty());
        params["turnId"] = "turn".into();
        params["threadId"] = "other-thread".into();
        assert!(session.on_notification("turn/plan/updated", &params).events.is_empty());
        params["threadId"] = "thread".into();
        params["plan"] = json!([]);
        assert_eq!(session.on_notification("turn/plan/updated", &params).events[0].fields["steps"], json!([]));
    }
    use super::*;
    use crate::agent_panel::save_attachments;

    #[tokio::test]
    async fn automatic_wake_uses_the_real_panel_protocol_and_never_steers_a_busy_turn() {
        let temp=tempfile::tempdir().unwrap();let dir=temp.path().join("agent");let cwd=temp.path().to_path_buf();
        let sink=Arc::new(std::sync::Mutex::new(Vec::<String>::new()));
        let log=EventLog::open(&dir,Sink::Buffer(sink.clone())).await.unwrap();
        let (ours,theirs)=tokio::io::duplex(65536);let (read,write)=tokio::io::split(ours);
        let (server,incoming)=AppServer::connect(read,write);
        let (mut panel,panel_read)=tokio::io::duplex(4096);
        let runtime=tokio::spawn(async move {run_with("wake-fixture",&cwd,&dir,log,server,incoming,BufReader::new(panel_read),None,no_namer(),no_report()).await});
        let starts=Arc::new(std::sync::atomic::AtomicUsize::new(0));let observed=starts.clone();
        let vendor=tokio::spawn(async move {
            let (read,mut write)=tokio::io::split(theirs);let mut lines=BufReader::new(read).lines();
            while let Some(line)=lines.next_line().await.unwrap() {
                let req:Value=serde_json::from_str(&line).unwrap();let method=req["method"].as_str().unwrap();
                let mut completion=None;
                let result=match method {
                    "initialize"=>json!({"userAgent":"fixture"}),"initialized"=>continue,
                    "config/read"=>json!({"config":{"model":"fixture-model"}}),
                    "account/rateLimits/read"=>json!({}),"model/list"=>json!({"data":[]}),
                    "collaborationMode/list"=>json!({"data":[]}),"skills/list"=>json!({"data":[]}),
                    "thread/start"=>json!({"thread":{"id":"fixture-thread","turns":[]},"model":"fixture-model"}),
                    "turn/start"=>{
                        let n=observed.fetch_add(1,std::sync::atomic::Ordering::SeqCst)+1;
                        let id=format!("turn-{n}");
                        if req["params"]["input"][0]["text"]!="busy goal" {completion=Some(json!({"method":"turn/completed","params":{"threadId":"fixture-thread","turn":{"id":id,"status":"completed"}}}));}
                        json!({"turn":{"id":id}})
                    }
                    "turn/interrupt"=>{
                        completion=Some(json!({"method":"turn/completed","params":{"threadId":"fixture-thread","turn":{"id":"turn-4","status":"interrupted"}}}));json!({})
                    }
                    other=>panic!("unexpected fixture request {other}"),
                };
                write.write_all(format!("{}\n",json!({"id":req["id"],"result":result})).as_bytes()).await.unwrap();
                if let Some(event)=completion {write.write_all(format!("{event}\n").as_bytes()).await.unwrap();}
            }
        });
        let cursor=||sink.lock().unwrap().iter().filter_map(|s|serde_json::from_str::<Value>(s).ok()).filter_map(|v|v["seq"].as_u64()).max().unwrap_or(0);
        let wire=|value:Value|format!("{value}\n");
        panel.write_all(wire(json!({"type":"prompt","text":"original goal"})).as_bytes()).await.unwrap();
        startup_events(&sink,"turn_completed",1).await;
        panel.write_all(wire(json!({"type":"session_wake","request_id":"stale","text":"notice","after_sequence":0})).as_bytes()).await.unwrap();
        startup_events(&sink,"wake_deferred",1).await;
        panel.write_all(wire(json!({"type":"session_wake","request_id":"wake-ok","text":"[texo 自动跟进通知]","after_sequence":cursor()})).as_bytes()).await.unwrap();
        startup_events(&sink,"turn_completed",2).await;
        let users=startup_events(&sink,"user_message",2).await;
        assert_eq!(users[1]["request_id"],"wake-ok");assert_eq!(users[1]["origin"],"texo_supervision");
        panel.write_all(wire(json!({"type":"team_message","request_id":"team-fixture","text":"member result","after_sequence":cursor()})).as_bytes()).await.unwrap();
        startup_events(&sink,"turn_completed",3).await;
        let team=startup_events(&sink,"agent_message",1).await;assert_eq!(team[0]["origin"],"texo_team");
        panel.write_all(wire(json!({"type":"prompt","text":"busy goal"})).as_bytes()).await.unwrap();
        startup_events(&sink,"turn_started",4).await;
        panel.write_all(wire(json!({"type":"session_wake","request_id":"busy","text":"notice","after_sequence":cursor()})).as_bytes()).await.unwrap();
        let deferred=startup_events(&sink,"wake_deferred",2).await;
        assert_eq!(deferred[1]["reason"],"runtime_busy");
        assert_eq!(starts.load(std::sync::atomic::Ordering::SeqCst),4);
        panel.write_all(wire(json!({"type":"cancel"})).as_bytes()).await.unwrap();
        startup_events(&sink,"turn_cancelled",1).await;
        panel.write_all(wire(json!({"type":"restore_team_permissions","mode":"full-access","after_sequence":0})).as_bytes()).await.unwrap();
        startup_events(&sink,"team_policy_deferred",1).await;
        assert!(!sink.lock().unwrap().iter().filter_map(|line|serde_json::from_str::<Value>(line).ok()).any(|e|e["type"]=="permission_mode_selected" && e["mode"]=="full-access"));
        panel.write_all(wire(json!({"type":"team_exit","request_id":"exit-fixture","after_sequence":cursor()})).as_bytes()).await.unwrap();
        startup_events(&sink,"team_exited",1).await;
        let _=panel.shutdown().await;

        tokio::time::timeout(Duration::from_secs(3),runtime).await.unwrap().unwrap().unwrap();
        vendor.await.unwrap();
    }

    #[tokio::test]
    async fn a_file_only_prompt_reaches_codex_with_readable_execution_host_paths() {
        let dir = tempfile::tempdir().unwrap();
        let sink = Arc::new(std::sync::Mutex::new(Vec::new()));
        let log = EventLog::open(dir.path(), Sink::Buffer(sink.clone())).await.unwrap();
        let (ours, theirs) = tokio::io::duplex(65536);
        let (read, write) = tokio::io::split(ours);
        let (server, _incoming) = AppServer::connect(read, write);
        let fake = tokio::spawn(async move {
            let (read, mut write) = tokio::io::split(theirs);
            let line = BufReader::new(read).lines().next_line().await.unwrap().unwrap();
            let request: Value = serde_json::from_str(&line).unwrap();
            assert_eq!(request["method"], "turn/start");
            let input = request["params"]["input"].as_array().unwrap();
            assert_eq!(input.len(), 1);
            assert_eq!(input[0]["type"], "text");
            let files: Value = serde_json::from_str(input[0]["text"].as_str().unwrap().lines().last().unwrap()).unwrap();
            assert_eq!(std::fs::read(files[0]["path"].as_str().unwrap()).unwrap(), b"hi");
            write.write_all(format!("{}\n", json!({"id":request["id"], "result":{"turn":{"id":"turn-files"}}})).as_bytes()).await.unwrap();
        });
        let input: Input = serde_json::from_value(json!({"type":"prompt","text":"","request_id":"delegated-files","files":[{"name":"数据.csv","mime":"text/csv","base64":"aGk="}]})).unwrap();
        let Input::Prompt { text, images, files, request_id, .. } = input else { panic!() };
        let mut state = Session::default();
        state.thread_id = Some("thread-files".into());
        let mut record = ThreadRecord { thread_id: Some("thread-files".into()), ..Default::default() };
        start_turn(&server, &log, &mut state, &mut record, &[], &SavedConfig::default(), dir.path(), dir.path(), text, images, files, request_id, None).await.unwrap();
        fake.await.unwrap();
        let events: Vec<Value> = sink.lock().unwrap().iter().map(|s| serde_json::from_str(s).unwrap()).collect();
        let user = events.iter().find(|v| v["type"] == "user_message").unwrap();
        assert_eq!(user["text"], "");
        assert_eq!(user["request_id"], "delegated-files");
        assert_eq!(user["files"][0]["name"], "数据.csv");
        assert!(user["files"][0].get("base64").is_none());
    }

    fn no_namer() -> Namer {
        Arc::new(|_| Box::pin(async { None }))
    }

    fn no_report() -> FileReport {
        Arc::new(|_| Box::pin(async {}))
    }

    #[test]
    fn public_reasoning_summaries_share_claude_events_and_replay() {
        let mut s = Session::default();
        s.adopt_thread(&json!({"id":"thread"}));
        s.turn_accepted(&json!({"turn":{"id":"turn"}}));
        let params = json!({"threadId":"thread","turnId":"turn","itemId":"r","summaryIndex":0,"delta":"Inspect code"});
        let first = s.on_notification("item/reasoning/summaryTextDelta", &params);
        assert_eq!(first.events[0].kind, "reasoning_delta");
        let item = first.events[0].fields["item"].clone();
        let done = s.on_notification("item/completed", &json!({"item":{"type":"reasoning","id":"r","summary":["Inspect code first", "Run tests"],"content":["raw must not appear"]}}));
        assert_eq!(done.events.len(), 2);
        assert_eq!(done.events[0].kind, "reasoning_message");
        assert_eq!(done.events[0].fields["item"], item);
        assert_eq!(done.events[0].fields["text"], "Inspect code first");
        assert_ne!(done.events[1].fields["item"], item);
        assert!(s.on_notification("item/reasoning/textDelta", &params).events.is_empty());
        let mut foreign = params.clone(); foreign["threadId"] = json!("other");
        assert!(s.on_notification("item/reasoning/summaryTextDelta", &foreign).events.is_empty());
        s.turn_completed(&json!({"turn":{"status":"interrupted"}}));
        assert!(s.on_notification("item/reasoning/summaryTextDelta", &params).events.is_empty());
        let replay = compact_history(&[
            r#"{"type":"reasoning_delta","seq":1,"item":"r","text":"partial"}"#,
            r#"{"type":"reasoning_message","seq":2,"item":"r","text":"complete"}"#,
            r#"{"type":"reasoning_delta","seq":3,"item":"r2","text":"a"}"#,
            r#"{"type":"reasoning_delta","seq":4,"item":"r2","text":"b"}"#,
        ]);
        assert_eq!(replay.len(), 2);
        let last: Value = serde_json::from_str(&replay[1]).unwrap();
        assert_eq!(last["type"], "reasoning_message");
        assert_eq!(last["text"], "ab");
    }

    fn recording_report() -> (FileReport, Arc<std::sync::Mutex<Vec<FileWrites>>>) {
        let seen = Arc::new(std::sync::Mutex::new(Vec::new()));
        let recorder = Arc::clone(&seen);
        let report: FileReport = Arc::new(move |writes| {
            recorder.lock().unwrap().push(writes);
            Box::pin(async {})
        });
        (report, seen)
    }

    fn namer_saying(
        text: &'static str,
    ) -> (Namer, Arc<std::sync::Mutex<Vec<(String, String, Option<String>)>>>) {
        let seen = Arc::new(std::sync::Mutex::new(Vec::new()));
        let recorder = Arc::clone(&seen);
        let namer: Namer = Arc::new(move |ask: TitleAsk| {
            recorder.lock().unwrap().push((ask.prompt, ask.reply, ask.model));
            Box::pin(async move { Some(text.to_string()) })
        });
        (namer, seen)
    }

    fn kinds(out: &Outcome) -> Vec<&'static str> {
        out.events.iter().map(|e| e.kind).collect()
    }

    #[test]
    fn usage_maps_real_window_lengths_and_model_buckets() {
        let out = rate_limits(&json!({"rateLimits":{"limitId":"codex", "primary":{"usedPercent":99}},
            "rateLimitsByLimitId":{
                "codex":{"planType":"pro","primary":{"usedPercent":30,"windowDurationMins":300,"resetsAt":100},
                    "secondary":{"usedPercent":85,"windowDurationMins":10080,"resetsAt":200}},
                "special":{"limitName":"Special","primary":{"usedPercent":39,"windowDurationMins":60,"resetsAt":300}}
            }}));
        let windows = out.events[0].fields["windows"].as_array().unwrap();
        assert_eq!(windows.len(), 3);
        assert_eq!(windows[0]["utilization"], 0.3);
        assert_eq!(windows[0]["label"], "5 hours quota");
        assert_eq!(windows[1]["resets_at"], 200);
        assert_eq!(windows[2]["label"], "1 hours · Special");
        assert_eq!(out.events[0].fields["plan"], "pro");
        let empty = rate_limits(&json!({"rateLimits":{"primary":null}}));
        assert_eq!(empty.events[0].fields["windows"], json!([]));
    }

    #[test]
    fn usage_context_uses_last_request_and_ignores_other_threads() {
        let mut s = Session::default();
        s.adopt_thread(&json!({"id":"main"}));
        let mut params = json!({"threadId":"main","tokenUsage":{
            "total":{"totalTokens":9999999}, "last":{"totalTokens":24000}, "modelContextWindow":200000}});
        let out = s.on_notification("thread/tokenUsage/updated", &params);
        assert_eq!(out.events[0].fields["used_tokens"], 24000);
        assert_eq!(out.events[0].fields["context_window"], 200000);
        params["threadId"] = json!("child");
        assert!(s.on_notification("thread/tokenUsage/updated", &params).events.is_empty());
    }

    #[test]
    fn a_command_item_becomes_a_tool_row_then_a_result() {
        let mut s = Session::default();
        let started = s.on_notification(
            "item/started",
            &json!({"item": {"type": "commandExecution", "id": "it1", "command": "cargo test", "status": "inProgress"}}),
        );
        assert_eq!(kinds(&started), ["tool_requested", "tool_started"]);
        assert_eq!(started.events[0].fields["name"], "shell");
        assert_eq!(started.events[0].fields["summary"], "cargo test");

        let done = s.on_notification(
            "item/completed",
            &json!({"item": {"type": "commandExecution", "id": "it1", "command": "cargo test",
                     "status": "completed", "exitCode": 0, "aggregatedOutput": "ok\n"}}),
        );
        assert_eq!(kinds(&done), ["tool_completed"]);
        assert_eq!(done.events[0].fields["success"], true);
        assert_eq!(done.events[0].fields["display"], "ok\n");
    }

    #[test]
    fn a_failed_command_is_not_a_success_even_when_codex_says_completed() {
        let mut s = Session::default();
        let done = s.on_notification(
            "item/completed",
            &json!({"item": {"type": "commandExecution", "id": "it2", "command": "false",
                     "status": "completed", "exitCode": 1, "aggregatedOutput": ""}}),
        );
        assert_eq!(kinds(&done), ["tool_requested", "tool_started", "tool_completed"]);
        assert_eq!(done.events[2].fields["success"], false);
        assert_eq!(done.events[2].fields["display"], "(no output; exit code 1)");
    }

    #[test]
    fn deltas_carry_their_item_and_completion_sends_the_full_text() {
        let mut s = Session::default();
        s.on_notification("item/started", &json!({"item": {"type": "agentMessage", "id": "m1"}}));
        let d = s.on_notification(
            "item/agentMessage/delta",
            &json!({"itemId": "m1", "delta": "你好"}),
        );
        assert_eq!(kinds(&d), ["assistant_delta"]);
        assert_eq!(d.events[0].fields["item"], "m1");
        let done = s.on_notification(
            "item/completed",
            &json!({"item": {"type": "agentMessage", "id": "m1", "text": "你好，世界"}}),
        );
        assert_eq!(kinds(&done), ["assistant_message"]);
        assert_eq!(done.events[0].fields["item"], "m1");
        assert_eq!(done.events[0].fields["text"], "你好，世界");

        let empty = s.on_notification(
            "item/completed",
            &json!({"item": {"type": "agentMessage", "id": "m2", "text": ""}}),
        );
        assert!(empty.events.is_empty());
    }

    #[test]
    fn browser_complete_commentary_streams_no_raw_marker_and_keeps_phase() {
        let raw = r#"::browser-complete{title="Opened symbol management editor"}"#;
        let mut s = Session::default();
        s.on_notification("item/started", &json!({"item": {"type": "agentMessage", "id": "c1", "phase": "commentary"}}));
        for chunk in ["::", "browser-comp", "lete{title=\"Opened symbol ", "management editor\"}"] {
            let d = s.on_notification("item/agentMessage/delta", &json!({"itemId": "c1", "delta": chunk}));
            assert!(d.events.is_empty(), "{chunk}");
        }
        let done = s.on_notification("item/completed",
            &json!({"item": {"type": "agentMessage", "id": "c1", "phase": "commentary", "text": raw}}));
        assert_eq!(kinds(&done), ["assistant_message"]);
        assert_eq!(done.events[0].fields["text"], raw);
        assert_eq!(done.events[0].fields["phase"], "commentary");
        assert_eq!(done.events[0].fields["item"], "c1");

        s.on_notification("item/started", &json!({"item": {"type": "agentMessage", "id": "c2", "phase": "commentary"}}));
        let d = s.on_notification("item/agentMessage/delta", &json!({"itemId": "c2", "delta": "我先打开"}));
        assert_eq!(d.events[0].fields["text"], "我先打开");
        s.on_notification("item/started", &json!({"item": {"type": "agentMessage", "id": "c3", "phase": "commentary"}}));
        assert!(s.on_notification("item/agentMessage/delta", &json!({"itemId": "c3", "delta": "::brow"})).events.is_empty());
        let d = s.on_notification("item/agentMessage/delta", &json!({"itemId": "c3", "delta": "x"}));
        assert_eq!(kinds(&d), ["assistant_delta"]);
        assert_eq!(d.events[0].fields["text"], "::browx");
        let d = s.on_notification("item/agentMessage/delta", &json!({"itemId": "c3", "delta": "!"}));
        assert_eq!(d.events[0].fields["text"], "!");

        for (id, phase) in [("f1", json!("final_answer")), ("n1", Value::Null)] {
            s.on_notification("item/started", &json!({"item": {"type": "agentMessage", "id": id, "phase": phase}}));
            let d = s.on_notification("item/agentMessage/delta", &json!({"itemId": id, "delta": raw}));
            assert_eq!(d.events[0].fields["text"], raw);
            let done = s.on_notification("item/completed",
                &json!({"item": {"type": "agentMessage", "id": id, "phase": phase, "text": raw}}));
            assert_eq!(done.events[0].fields.get("phase").cloned().unwrap_or(Value::Null), phase);
        }
    }

    #[test]
    fn browser_complete_hold_covers_every_prefix_of_shared_cases() {
        #[derive(serde::Deserialize)]
        struct Case { name: String, text: String, title: Option<String> }
        let cases: Vec<Case> = serde_json::from_str(include_str!(concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../../app/Tests/TexoCoreTests/Fixtures/CodexBrowserActivity/cases.json"
        ))).unwrap();
        for case in cases.iter().filter(|c| c.title.is_some()) {
            for (end, _) in case.text.char_indices().chain([(case.text.len(), ' ')]) {
                assert!(may_be_browser_complete(&case.text[..end]), "{} @{end}", case.name);
            }
        }
        for plain in ["我先打开", "`::browser-complete{title=\"x\"}`", "> ::browser-complete{", ":codex-file-citation{"] {
            assert!(!may_be_browser_complete(plain), "{plain}");
        }
    }

    #[test]
    fn replay_compacts_token_deltas_into_one_line_per_message() {
        let lines = vec![
            r#"{"type":"session_started","seq":1}"#,
            r#"{"type":"user_message","seq":2,"text":"hi"}"#,
            r#"{"type":"assistant_delta","seq":3,"text":"你","item":"m1"}"#,
            r#"{"type":"assistant_delta","seq":4,"text":"好","item":"m1"}"#,
            r#"{"type":"tool_requested","seq":5,"call_id":"c1","name":"shell","summary":"ls"}"#,
            r#"{"type":"assistant_delta","seq":6,"text":"再","item":"m1"}"#,
            r#"{"type":"assistant_message","seq":7,"text":"你好再见","item":"m1"}"#,
            r#"{"type":"assistant_delta","seq":8,"text":"没","item":"m2"}"#,
            r#"{"type":"assistant_delta","seq":9,"text":"完","item":"m2"}"#,
            r#"{"type":"assistant_delta","seq":10,"text":"老"}"#,
            r#"{"type":"assistant_delta","seq":11,"text":"版"}"#,
            r#"{"type":"turn_cancelled","seq":12}"#,
        ];
        let out: Vec<Value> = compact_history(&lines)
            .iter()
            .map(|l| serde_json::from_str(l).unwrap())
            .collect();
        let kinds: Vec<&str> = out.iter().map(|v| v["type"].as_str().unwrap()).collect();
        assert_eq!(
            kinds,
            ["session_started", "user_message", "tool_requested", "assistant_message",
             "assistant_message", "assistant_delta", "turn_cancelled"]
        );
        assert_eq!(out[3]["text"], "你好再见");
        assert_eq!(out[3]["seq"], 7);
        assert_eq!(out[4]["text"], "没完");
        assert_eq!(out[4]["item"], "m2");
        assert_eq!(out[4]["seq"], 8);
        assert_eq!(out[5]["text"], "老版");
        assert_eq!(out[5]["seq"], 10);
        assert!(out[5].get("item").is_none());
    }

    fn computer_use_confirmation() -> Value {
        // Shape from the bundled Codex app-server schema and cua policy module.
        json!({"threadId":"thread", "turnId":null, "serverName":"cua_repl",
            "mode":"form", "message":"Allow Computer Use to use \"ctx (dev)\"?",
            "requestedSchema":{"type":"object","properties":{}},
            "_meta":{"codex_approval_kind":"mcp_tool_call", "connector_name":"Computer Use",
                "persist":["session","always"], "subtitle":"Can view and control this app"}})
    }

    #[test]
    fn mcp_confirmation_waits_for_user_and_returns_the_mcp_response_shape() {
        for (decision, action, metadata) in [
            (ApprovalDecision::AllowOnce, "accept", Value::Null),
            (ApprovalDecision::AllowSession, "accept", json!({"persist":"session"})),
            (ApprovalDecision::Deny, "decline", Value::Null),
        ] {
            let mut s = Session::default();
            let asked = s.on_request(json!("rpc-7"), "mcpServer/elicitation/request", &computer_use_confirmation());
            assert_eq!(kinds(&asked), ["tool_requested", "approval_required"]);
            assert!(asked.replies.is_empty(), "must not accept or decline before the user decides");
            let fields = &asked.events[1].fields;
            assert_eq!(fields["name"], "Computer Use");
            assert!(fields["summary"].as_str().unwrap().contains("ctx (dev)"));
            assert!(fields["summary"].as_str().unwrap().contains("Can view and control"));
            let id = fields["approval_id"].as_str().unwrap();
            let resolved = s.approve(id, decision);
            assert_eq!(kinds(&resolved), ["approval_resolved", "tool_completed"]);
            assert_eq!(resolved.replies, vec![Reply::Result { id:json!("rpc-7"), result:json!({
                "action":action, "content":if action == "accept" { json!({}) } else { Value::Null },
                "_meta":metadata
            }) }]);
            assert_eq!(kinds(&s.approve(id, decision)), ["approval_ignored"]);
        }
    }

    #[test]
    fn mcp_confirmation_cannot_expand_persistence_or_fabricate_form_answers() {
        let mut request = computer_use_confirmation();
        request["_meta"]["persist"] = json!([]);
        let mut s = Session::default();
        let asked = s.on_request(json!(1), "mcpServer/elicitation/request", &request);
        let fields = &asked.events[1].fields;
        assert_eq!(fields["allowed_decisions"], json!(["allow_once","deny"]));
        let id = fields["approval_id"].as_str().unwrap();
        let invalid = s.approve(id, ApprovalDecision::AllowSession);
        assert!(invalid.replies.is_empty());
        assert_eq!(kinds(&invalid), ["protocol_error", "approval_required"]);
        assert!(!s.approve(id, ApprovalDecision::AllowOnce).replies.is_empty());

        for change in [
            json!({"requestedSchema":{"type":"object","properties":{},"minProperties":1}}),
            json!({"mode":"openai/userVerification","challenge":"opaque"}),
        ] {
            let mut form = computer_use_confirmation();
            form.as_object_mut().unwrap().extend(change.as_object().unwrap().clone());
            let out = s.on_request(json!(2), "mcpServer/elicitation/request", &form);
            assert_eq!(kinds(&out), ["notice"]);
            assert_eq!(out.replies, vec![Reply::Result { id:json!(2), result:json!({
                "action":"cancel","content":null,"_meta":null
            }) }]);
        }
    }

    #[test]
    fn concurrent_mcp_confirmations_remain_available_until_each_is_answered() {
        let mut s = Session::default();
        let first = s.on_request(json!(1), "mcpServer/elicitation/request", &computer_use_confirmation());
        let first_id = first.events[1].fields["approval_id"].as_str().unwrap();
        let second = s.on_request(json!(2), "mcpServer/elicitation/request", &computer_use_confirmation());
        let second_id = second.events[1].fields["approval_id"].as_str().unwrap();
        assert_ne!(first.events[1].fields["call_id"], second.events[1].fields["call_id"]);
        let resolved = s.approve(second_id, ApprovalDecision::Deny);
        assert_eq!(resolved.replies.len(), 1);
        assert_eq!(resolved.events.last().unwrap().kind, "approval_required");
        assert_eq!(resolved.events.last().unwrap().fields, first.events[1].fields);
        let resolved = s.approve(first_id, ApprovalDecision::AllowOnce);
        assert_eq!(kinds(&resolved), ["approval_resolved", "tool_completed"]);
        assert_eq!(resolved.replies.len(), 1);
        assert!(s.pending.is_empty());
    }

    #[test]
    fn mcp_confirmation_is_cancelled_with_its_turn_and_cannot_be_approved_later() {
        for completed in [false, true] {
            let mut s = Session::default();
            s.thread_id = Some("thread".into());
            s.turn = Some(Turn { id:Some("turn".into()), ..Default::default() });
            let asked = s.on_request(json!(3), "mcpServer/elicitation/request", &computer_use_confirmation());
            let id = asked.events[1].fields["approval_id"].as_str().unwrap();
            let out = if completed { s.on_notification("turn/completed", &json!({"turn":{"status":"completed"}})) }
                else { s.cancel() };
            assert_eq!(out.replies, vec![Reply::Result { id:json!(3), result:json!({
                "action":"cancel","content":null,"_meta":null
            }) }]);
            assert_eq!(kinds(&s.approve(id, ApprovalDecision::AllowOnce)), ["approval_ignored"]);
        }
        let mut s = Session::default();
        s.thread_id = Some("another-thread".into());
        let out = s.on_request(json!(4), "mcpServer/elicitation/request", &computer_use_confirmation());
        assert!(out.events.is_empty());
        assert_eq!(out.replies, vec![Reply::Result { id:json!(4), result:json!({
            "action":"cancel","content":null,"_meta":null
        }) }]);
        s.thread_id = Some("thread".into());
        let mut stale = computer_use_confirmation();
        stale["turnId"] = json!("previous-turn");
        let out = s.on_request(json!(5), "mcpServer/elicitation/request", &stale);
        assert!(out.events.is_empty());
        assert_eq!(out.replies, vec![Reply::Result { id:json!(5), result:json!({
            "action":"cancel","content":null,"_meta":null
        }) }]);
    }

    #[test]
    fn approval_round_trip_maps_decisions_to_codex_words() {
        let mut s = Session::default();
        let asked = s.on_request(
            json!(7),
            "item/commandExecution/requestApproval",
            &json!({"itemId": "c1", "command": "rm -rf build", "reason": "清理"}),
        );
        assert_eq!(kinds(&asked), ["tool_requested", "approval_required"]);
        let approval = &asked.events[1].fields;
        let approval_id = approval["approval_id"].as_str().unwrap().to_string();
        assert!(approval_id.ends_with("-7"), "带着 app-server 的请求号：{approval_id}");
        assert_eq!(approval["call_id"], "c1");
        assert_eq!(approval["summary"], "rm -rf build —— 清理");
        assert!(asked.replies.is_empty(), "决定还没来，不能先回");

        let resolved = s.approve(&approval_id, ApprovalDecision::AllowSession);
        assert_eq!(kinds(&resolved), ["approval_resolved"]);
        assert_eq!(resolved.events[0].fields["decision"], "allow_session");
        assert_eq!(
            resolved.replies,
            vec![Reply::Result { id: json!(7), result: json!({"decision": "acceptForSession"}) }]
        );

        let started = s.on_notification(
            "item/started",
            &json!({"item": {"type": "commandExecution", "id": "c1", "command": "rm -rf build"}}),
        );
        assert!(started.events.is_empty());

        let again = s.approve(&approval_id, ApprovalDecision::Deny);
        assert_eq!(kinds(&again), ["approval_ignored"]);
        assert!(again.replies.is_empty());
    }

    #[test]
    fn legacy_v1_approvals_speak_the_old_words() {
        let mut s = Session::default();
        let asked = s.on_request(json!(3), "execCommandApproval", &json!({"callId": "x", "command": ["ls", "-la"]}));
        let id3 = asked.events[1].fields["approval_id"].as_str().unwrap().to_string();
        let out = s.approve(&id3, ApprovalDecision::Deny);
        assert_eq!(
            out.replies,
            vec![Reply::Result { id: json!(3), result: json!({"decision": "denied"}) }]
        );
        let s2 = &mut Session::default();
        let asked = s2.on_request(json!(4), "applyPatchApproval", &json!({"callId": "p"}));
        assert_eq!(asked.events[0].fields["name"], "apply_patch");
        let id4 = asked.events[1].fields["approval_id"].as_str().unwrap().to_string();
        let out = s2.approve(&id4, ApprovalDecision::AllowOnce);
        assert_eq!(out.replies[0], Reply::Result { id: json!(4), result: json!({"decision": "approved"}) });
    }

    #[test]
    fn unknown_requests_are_answered_with_an_error_not_silence() {
        let mut s = Session::default();
        let out = s.on_request(json!(10), "account/chatgptAuthTokens/refresh", &json!({}));
        assert!(out.events.is_empty());
        assert!(matches!(out.replies[0], Reply::Error { code: -32601, .. }));
    }

    #[test]
    fn turn_lifecycle_maps_statuses_and_clears_state() {
        let mut s = Session::default();
        s.adopt_thread(&json!({"id": "thr", "model": "gpt-6-astra"}));
        let out = s.turn_accepted(&json!({"turn": {"id": "t1"}}));
        assert_eq!(kinds(&out), ["turn_started"]);
        assert_eq!(out.events[0].fields["model"], "gpt-6-astra");
        assert!(s.on_notification("turn/started", &json!({"turn": {"id": "t1"}})).events.is_empty());

        let cancel = s.cancel();
        assert_eq!(kinds(&cancel), ["cancel_requested"]);
        assert_eq!(
            cancel.actions,
            vec![Action::Interrupt { thread_id: "thr".into(), turn_id: "t1".into() }]
        );

        s.on_request(json!(1), "item/commandExecution/requestApproval", &json!({"itemId": "c"}));
        let done = s.on_notification("turn/completed", &json!({"turn": {"id": "t1", "status": "interrupted"}}));
        assert_eq!(kinds(&done), ["turn_cancelled"]);
        assert!(!s.turn_active());
        assert!(s.pending.is_empty(), "一轮结束，悬着的审批全部作废");

        s.on_notification("error", &json!({"error": {"message": "unauthorized"}, "willRetry": false}));
        s.turn = Some(Turn::default());
        let failed = s.on_notification("turn/completed", &json!({"turn": {"id": "t2", "status": "failed"}}));
        assert_eq!(kinds(&failed), ["turn_failed"]);
        let message = failed.events[0].fields["message"].as_str().unwrap();
        assert!(message.contains("unauthorized") && message.contains("codex login"), "{message}");

        assert_eq!(kinds(&s.cancel()), ["cancel_ignored"]);
    }

    #[test]
    fn thread_name_becomes_the_sidebar_title_and_compaction_is_noted() {
        let mut s = Session::default();
        let out = s.on_notification("thread/name/updated", &json!({"threadId": "t", "name": " 修 CI "}));
        assert_eq!(out.events, vec![ev("title", json!({"text": "修 CI"}))]);
        assert!(s.on_notification("thread/name/updated", &json!({"name": null})).events.is_empty());
        assert_eq!(kinds(&s.on_notification("thread/compacted", &json!({}))), ["context_compacted"]);
        assert!(s.on_notification("mcpServer/startupStatus/updated", &json!({})).events.is_empty());
    }

    #[test]
    fn file_changes_list_paths_with_verbs() {
        let item = json!({"type": "fileChange", "id": "f", "status": "completed", "changes": [
            {"path": "src/a.rs", "kind": {"type": "add"}},
            {"path": "src/b.rs", "kind": "delete"},
            {"path": "src/c.rs"}
        ]});
        let (name, summary) = tool_summary("fileChange", &item).unwrap();
        assert_eq!(name, "apply_patch");
        assert_eq!(summary, "Create src/a.rs\nDelete src/b.rs\nModify src/c.rs");
        assert_eq!(tool_result("fileChange", &item).0, true);
    }

    fn file_change(status: &str) -> Value {
        json!({"item": {"type": "fileChange", "id": "fc", "status": status, "changes": [
            {"path": "/w/e.txt", "kind": {"type": "update", "move_path": null}, "diff": "-old\n+new\n"},
            {"path": "/w/old.rs", "kind": {"type": "update", "move_path": "/w/new.rs"}},
            {"path": "rel.txt", "kind": {"type": "add"}}
        ]}})
    }

    #[test]
    fn a_file_change_is_recorded_only_when_it_lands() {
        let mut s = Session::default();
        let started = s.on_notification("item/started", &file_change("inProgress"));
        assert!(started.touched.is_empty(), "开始事件不归档文件，等待 Agent 完成");
        assert!(started.touched.is_empty(), "还没落盘，不能记");

        let done = s.on_notification("item/completed", &file_change("completed"));
        assert_eq!(done.touched, ["/w/e.txt", "/w/old.rs", "/w/new.rs"]);
        assert!(done.events.iter().any(|event| event.kind == "tool_completed"));
    }

    #[test]
    fn a_declined_or_failed_patch_is_not_recorded() {
        for status in ["declined", "failed"] {
            let mut s = Session::default();
            s.on_notification("item/started", &file_change("inProgress"));
            let done = s.on_notification("item/completed", &file_change(status));
            assert!(done.touched.is_empty(), "{status} 的补丁没落盘");
        }
    }

    #[test]
    fn a_patch_that_waited_for_approval_is_recorded_only_after_completion() {
        let mut s = Session::default();
        s.on_request(json!(7), "item/fileChange/requestApproval", &json!({"itemId": "fc"}));
        let started = s.on_notification("item/started", &file_change("inProgress"));
        assert!(started.events.is_empty(), "那一行审批时已经画过");
        assert!(started.touched.is_empty());
        let done = s.on_notification("item/completed", &file_change("completed"));
        assert_eq!(done.touched, ["/w/e.txt", "/w/old.rs", "/w/new.rs"]);
    }

    fn command(status: &str) -> Value {
        json!({"item": {"type": "commandExecution", "id": "c", "status": status,
            "command": "python3 - <<'PY' …", "cwd": "/w", "exitCode": 1, "aggregatedOutput": ""}})
    }

    #[test]
    fn shell_activity_does_not_establish_file_ownership() {
        let mut s = Session::default();
        for status in ["inProgress", "completed", "failed"] {
            let method = if status == "inProgress" { "item/started" } else { "item/completed" };
            let out = s.on_notification(method, &command(status));
            assert!(out.touched.is_empty());
        }
    }

    #[test]
    fn resumed_history_contains_only_successful_explicit_file_changes() {
        let mut done = file_change("completed")["item"].clone();
        let mut failed = file_change("failed")["item"].clone();
        failed["changes"][0]["path"] = json!("/w/not-written.txt");
        let shell = command("completed")["item"].clone();
        let thread = json!({"turns": [{"items": [done.clone(), failed, shell]}]});
        assert_eq!(thread_file_paths(&thread), Some(vec!["/w/e.txt".into(), "/w/old.rs".into(), "/w/new.rs".into()]));
        done["changes"] = json!([{"path":"/w/e.txt"}, {"path":"relative.rs"}]);
        let thread = json!({"turns": [{"items": thread["turns"][0]["items"]}, {"items":[done]}]});
        assert_eq!(thread_file_paths(&thread), Some(vec!["/w/old.rs".into(), "/w/new.rs".into(), "/w/e.txt".into()]));
        assert_eq!(thread_file_paths(&json!({"turns":[]})), Some(vec![]));
        assert_eq!(thread_file_paths(&json!({})), None, "missing history is not an empty history");
    }

    #[test]
    fn commands_do_not_touch_files() {
        let mut s = Session::default();
        let item = json!({"item": {"type": "commandExecution", "id": "c", "status": "completed",
            "command": "ls", "exitCode": 0, "aggregatedOutput": ""}});
        assert!(s.on_notification("item/started", &item).touched.is_empty());
        assert!(s.on_notification("item/completed", &item).touched.is_empty());
    }

    #[test]
    fn panel_input_protocol_matches_the_shared_dialect() {
        let configure: Input = serde_json::from_str(
            r#"{"type":"configure","api_key":"sk-x","base_url":"u","model":"m","compact_threshold":1}"#,
        )
        .unwrap();
        assert!(matches!(configure, Input::Configure {}), "模型凭据整条忽略但不报错");
        assert!(matches!(serde_json::from_str::<Input>(r#"{"type":"replay"}"#), Ok(Input::Replay { after: None })));
        assert!(matches!(serde_json::from_str::<Input>(r#"{"type":"replay","after":42}"#), Ok(Input::Replay { after: Some(42) })));
        let approval: Input = serde_json::from_str(
            r#"{"type":"approval","approval_id":"codex-1","decision":"allow_once"}"#,
        )
        .unwrap();
        assert!(matches!(approval, Input::Approval { decision: ApprovalDecision::AllowOnce, .. }));
        assert!(serde_json::from_str::<Input>(r#"{"type":"prompt","text":"hi"}"#).is_ok());
        assert!(serde_json::from_str::<Input>(r#"{"type":"cancel"}"#).is_ok());
    }

    #[test]
    fn catalog_parses_the_real_shape_and_skips_hidden() {
        let response = json!({"data": [
            {"id": "gpt-6-astra", "displayName": "GPT-6-Astra", "description": "最强", "hidden": false,
             "supportedReasoningEfforts": [{"reasoningEffort": "low"}, {"reasoningEffort": "high"}],
             "defaultReasoningEffort": "high", "inputModalities": ["text", "image"], "isDefault": true},
            {"id": "secret", "hidden": true},
            {"id": "gpt-5.6-sol", "displayName": "GPT-5.6-Sol", "inputModalities": ["text"]}
        ]});
        let catalog = parse_catalog(&response);
        assert_eq!(catalog.len(), 2);
        assert_eq!(catalog[0].efforts, ["low", "high"]);
        assert_eq!(catalog[0].default_effort.as_deref(), Some("high"));
        assert!(catalog[0].images && catalog[0].is_default);
        assert!(!catalog[1].images && catalog[1].efforts.is_empty());
        let json = catalog_json(&catalog);
        assert_eq!(json[0]["name"], "GPT-6-Astra");
    }

    #[test]
    fn model_memory_follows_only_visible_newer_minor_versions_in_the_same_series() {
        let pick = crate::model_memory::Entry {
            model: "gpt-6.2-astra".into(),
            reasoning_effort: Some("high".into()),
            ..Default::default()
        };
        let catalog = parse_catalog(&json!({"data": [
            {"id": "gpt-6.10-astra"}, {"id": "gpt-6.9-astra"},
            {"id": "gpt-6.11-astra", "hidden": true}, {"id": "gpt-6.12-sol"},
            {"id": "gpt-6.13-astra-mini"}, {"id": "gpt-6.14-astra-preview"},
            {"id": "gpt-6.15-astra-2026-01-01"}, {"id": "gpt-7-astra"}
        ]}));
        let mut state = Session::default();
        apply_model_memory(&mut state, &catalog, &pick);
        assert_eq!(state.selected_model(), Some("gpt-6.10-astra"));
        assert_eq!(state.effort(), Some("high"));
        let older = parse_catalog(&json!({"data": [{"id": "gpt-6.1-astra"}]}));
        apply_model_memory(&mut state, &older, &pick);
        assert_eq!((state.selected_model(), state.effort()), (None, None));
    }

    fn two_model_catalog() -> Vec<CatalogModel> {
        parse_catalog(&json!({"data": [
            {"id": "a", "supportedReasoningEfforts": [{"reasoningEffort": "low"}, {"reasoningEffort": "high"}], "defaultReasoningEffort": "low", "isDefault": true},
            {"id": "b"}
        ]}))
    }

    fn saved(model: Option<&str>, effort: Option<&str>) -> SavedConfig {
        SavedConfig {
            model: model.map(str::to_string),
            effort: effort.map(str::to_string),
            ..Default::default()
        }
    }

    #[test]
    fn selection_is_checked_against_the_catalog() {
        let catalog = two_model_catalog();
        let none = saved(None, None);
        assert_eq!(resolve_selection(&catalog, None, None, &none, Some("a".into()), None).unwrap(), (Some("a".into()), None));
        assert_eq!(resolve_selection(&catalog, Some("a"), None, &none, None, Some("high".into())).unwrap(), (None, Some("high".into())));
        assert!(resolve_selection(&catalog, Some("a"), None, &none, None, Some("ultra".into())).is_err());
        assert!(resolve_selection(&catalog, None, None, &none, Some("zzz".into()), None).is_err());
        assert_eq!(resolve_selection(&catalog, Some("b"), None, &none, None, Some("x".into())).unwrap(), (None, Some("x".into())));
        assert_eq!(resolve_selection(&[], None, None, &none, Some("q".into()), Some("z".into())).unwrap(), (Some("q".into()), Some("z".into())));
    }

    #[test]
    fn exact_selection_requires_catalog_evidence_and_keeps_the_effort() {
        let catalog = two_model_catalog();
        let current = (Some("a".into()), Some("high".into()));
        assert_eq!(exact_selection(&catalog, &current, None, Some("low".into())),
            Ok(("a".into(), Some("low".into()))));
        assert_eq!(exact_selection(&catalog, &current, Some("b".into()), None),
            Err("effort_not_supported"));
        assert_eq!(exact_selection(&catalog, &current, Some("b".into()), Some("high".into())),
            Err("effort_not_supported"));
        assert_eq!(exact_selection(&catalog, &current, Some("absent".into()), None),
            Err("model_not_in_catalog"));
        assert_eq!(exact_selection(&[], &current, None, Some("high".into())),
            Err("catalog_unavailable"));
    }

    #[test]
    fn switching_model_does_not_quietly_downgrade_the_effort() {
        let catalog = two_model_catalog();
        assert_eq!(
            resolve_selection(&catalog, None, None, &saved(None, Some("high")), Some("a".into()), None).unwrap(),
            (Some("a".into()), None),
            "只换模型不该把 config.toml 的 high 换成目录默认的 low"
        );
        assert_eq!(
            resolve_selection(&catalog, Some("b"), Some("high"), &saved(None, Some("low")), Some("a".into()), None).unwrap(),
            (Some("a".into()), Some("high".into()))
        );
        let narrow = parse_catalog(&json!({"data": [
            {"id": "a", "supportedReasoningEfforts": [{"reasoningEffort": "low"}], "defaultReasoningEffort": "low"}
        ]}));
        assert_eq!(
            resolve_selection(&narrow, None, None, &saved(None, Some("high")), Some("a".into()), None).unwrap(),
            (Some("a".into()), Some("low".into()))
        );
    }

    #[test]
    fn panel_shows_what_codex_will_actually_run() {
        let catalog = two_model_catalog();
        assert_eq!(
            shown(&catalog, None, None, &saved(Some("b"), Some("high"))),
            (Some("b".into()), Some("high".into()))
        );
        assert_eq!(shown(&catalog, None, None, &saved(None, None)), (Some("a".into()), Some("low".into())));
        assert_eq!(
            shown(&catalog, Some("a"), Some("high"), &saved(Some("b"), Some("low"))),
            (Some("a".into()), Some("high".into()))
        );
        assert_eq!(
            shown(&catalog, Some("a"), None, &saved(None, Some("ultra"))),
            (Some("a".into()), Some("low".into()))
        );
    }

    #[test]
    fn thread_reported_model_does_not_clobber_the_panels_choice() {
        let mut s = Session::default();
        s.set_selection(Some("gpt-5.6-sol".into()), Some("low".into()));
        s.adopt_thread(&json!({"id": "thr", "model": "gpt-6-astra"}));
        assert_eq!(s.selected_model(), Some("gpt-5.6-sol"), "覆盖项还是面板选的");
        assert_eq!(s.model(), Some("gpt-5.6-sol"), "显示也是面板选的");
        let fresh = {
            let mut f = Session::default();
            f.adopt_thread(&json!({"id": "thr", "model": "gpt-6-astra"}));
            f
        };
        assert_eq!(fresh.selected_model(), None, "没选过就不带覆盖，让 codex 自己定");
        assert_eq!(fresh.model(), Some("gpt-6-astra"), "显示 thread 报的");
    }

    #[test]
    fn turn_params_carry_images_and_overrides() {
        let full = permission_mode("full-access").unwrap();
        let p = turn_params(
            "thr",
            "看图",
            &[PathBuf::from("/tmp/a.png")],
            Some("gpt-6-astra"),
            Some("high"),
            Some((full.approval, full.sandbox_policy(None))),
        );
        assert_eq!(p["approvalPolicy"], "never");
        assert_eq!(p["sandboxPolicy"], json!({"type": "dangerFullAccess"}));
        assert_eq!(p["threadId"], "thr");
        assert_eq!(p["input"][0], json!({"type": "text", "text": "看图"}));
        assert_eq!(p["input"][1], json!({"type": "localImage", "path": "/tmp/a.png"}));
        assert_eq!(p["model"], "gpt-6-astra");
        assert_eq!(p["effort"], "high");
        let p = turn_params("thr", "  ", &[PathBuf::from("/tmp/a.png")], None, None, None);
        assert_eq!(p["input"].as_array().unwrap().len(), 1);
        assert!(p.get("model").is_none() && p.get("effort").is_none());
        assert!(p.get("approvalPolicy").is_none() && p.get("sandboxPolicy").is_none());
    }

    #[test]
    fn permissions_map_to_a_mode_or_say_what_they_really_are() {
        let reported = |approval: Value, sandbox: Value| {
            Permissions::from_thread_response(&json!({"approvalPolicy": approval, "sandbox": sandbox}))
                .unwrap()
                .shown()
        };
        assert_eq!(reported(json!("on-request"), json!({"type": "readOnly", "networkAccess": false})), "read-only");
        assert_eq!(reported(json!("on-request"), json!({"type": "workspaceWrite", "writableRoots": []})), "auto");
        assert_eq!(reported(json!("never"), json!({"type": "dangerFullAccess"})), "full-access");
        assert_eq!(reported(json!("untrusted"), json!({"type": "workspaceWrite"})), "Workspace writable · Ask for commands outside the allowlist");
        assert_eq!(
            reported(json!({"granular": {"mcp_elicitations": true, "rules": true, "sandbox_approval": true}}), json!({"type": "readOnly"})),
            "Read-only sandbox · Granular approvals"
        );
        assert!(Permissions::from_thread_response(&json!({"thread": {}})).is_none(), "老 codex 不报就是不知道");

        let half = SavedConfig { sandbox: Some("read-only".into()), ..Default::default() };
        assert!(half.permissions().is_none());
        let both = SavedConfig {
            approval: Some(json!("never")),
            sandbox: Some("danger-full-access".into()),
            ..Default::default()
        };
        assert_eq!(both.permissions().unwrap().shown(), "full-access");
    }

    #[test]
    fn selected_mode_wins_over_what_the_thread_reports() {
        let mut s = Session::default();
        assert_eq!(s.permission_mode(), None);
        s.adopt_permissions(&json!({"approvalPolicy": "on-request", "sandbox": {"type": "readOnly"}}));
        assert_eq!(s.permission_mode().as_deref(), Some("read-only"));
        s.select_permission_mode("full-access").unwrap();
        s.adopt_permissions(&json!({"approvalPolicy": "on-request", "sandbox": {"type": "readOnly"}}));
        assert_eq!(s.permission_mode().as_deref(), Some("full-access"), "thread 后报的不盖掉面板的选择");
        assert!(s.select_permission_mode("yolo").is_err());
        assert_eq!(s.selected_permission_mode().unwrap().id, "full-access", "认不出的不动原来的");
    }

    #[test]
    fn workspace_write_keeps_the_users_network_and_roots() {
        let auto = permission_mode("auto").unwrap();
        assert_eq!(auto.sandbox_policy(None), json!({"type": "workspaceWrite"}));
        let configured = json!({"network_access": true, "writable_roots": ["/data"], "exclude_slash_tmp": null});
        assert_eq!(
            auto.sandbox_policy(Some(&configured)),
            json!({"type": "workspaceWrite", "networkAccess": true, "writableRoots": ["/data"]}),
            "配好的联网不能因为点了一下菜单就被关掉"
        );
        assert_eq!(permission_mode("read-only").unwrap().sandbox_policy(Some(&configured)), json!({"type": "readOnly"}));
    }

    #[test]
    fn select_permission_mode_parses() {
        let sel: Input = serde_json::from_str(r#"{"type":"select_permission_mode","mode":"auto"}"#).unwrap();
        assert!(matches!(sel, Input::SelectPermissionMode { remember: true, mode } if mode == "auto"));
    }

    #[test]
    fn a_follow_up_during_a_turn_keeps_the_active_turn_and_stays_quiet() {
        let mut s = Session::default();
        s.thread_id = Some("thr-1".into());
        s.turn = Some(Turn::default());
        let first = s.turn_accepted(&json!({"turn": {"id": "t1"}}));
        assert_eq!(kinds(&first), ["turn_started"]);
        assert!(s.on_notification("turn/started", &json!({"turn": {"id": "t1"}})).events.is_empty());
        let again = s.turn_accepted(&json!({"turn": {"id": "t-queued"}}));
        assert!(again.events.is_empty(), "{:?}", kinds(&again));
        assert_eq!(s.turn.as_ref().unwrap().id.as_deref(), Some("t1"));
        assert!(!s.cancelling());
        let stop = s.cancel();
        assert!(matches!(&stop.actions[0], Action::Interrupt { turn_id, .. } if turn_id == "t1"));
        assert!(s.cancelling());
        let done = s.on_notification("turn/completed", &json!({"turn": {"id": "t1", "status": "interrupted"}}));
        assert_eq!(kinds(&done), ["turn_cancelled"]);
        assert!(!s.cancelling() && !s.turn_active());
    }

    #[test]
    fn turn_started_arriving_before_the_response_is_reported_once() {
        let mut s = Session::default();
        s.turn = Some(Turn::default());
        assert_eq!(kinds(&s.on_notification("turn/started", &json!({"turn": {"id": "t1"}}))), ["turn_started"]);
        assert!(s.turn_accepted(&json!({"turn": {"id": "t1"}})).events.is_empty());
        assert_eq!(s.turn.as_ref().unwrap().id.as_deref(), Some("t1"));
    }

    #[tokio::test]
    async fn images_are_saved_under_attachments_with_safe_names() {
        let temp = tempfile::tempdir().unwrap();
        let images = vec![AttachmentInput { name: "截图 (1).png".into(), mime: "image/png".into(), base64: "iVBORw0KGgo=".into() }];
        let (paths, refs) = save_attachments(temp.path(), &images).await.unwrap();
        assert_eq!(paths.len(), 1);
        assert!(paths[0].starts_with(temp.path().join("attachments")));
        assert!(refs[0].id.ends_with("-0-截图__1_.png"), "{}", refs[0].id);
        assert_eq!(refs[0].name, "截图 (1).png");
        assert_eq!(std::fs::read(&paths[0]).unwrap(), vec![0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);
        let bad = vec![AttachmentInput { name: "x".into(), mime: String::new(), base64: "not base64!!".into() }];
        assert!(save_attachments(temp.path(), &bad).await.is_err());
    }

    #[test]
    fn select_model_and_prompt_with_images_parse() {
        let sel: Input = serde_json::from_str(r#"{"type":"select_model","model":"gpt-6-astra"}"#).unwrap();
        assert!(matches!(sel, Input::SelectModel { model: Some(_), effort: None, .. }));
        let prompt: Input = serde_json::from_str(r#"{"type":"prompt","text":"看","images":[{"name":"a.png","mime":"image/png","base64":"AA=="}]}"#).unwrap();
        assert!(matches!(prompt, Input::Prompt { ref images, .. } if images.len() == 1));
        let plain: Input = serde_json::from_str(r#"{"type":"prompt","text":"hi"}"#).unwrap();
        assert!(matches!(plain, Input::Prompt { ref images, .. } if images.is_empty()));
    }

    #[tokio::test]
    async fn a_dead_app_server_fails_the_handshake_instead_of_hanging() {
        let temp = tempfile::tempdir().unwrap();
        let dir = temp.path().join("agent");
        let sink = Arc::new(std::sync::Mutex::new(Vec::<String>::new()));
        let log = EventLog::open(&dir, Sink::Buffer(Arc::clone(&sink))).await.unwrap();
        let (ours, theirs) = tokio::io::duplex(1024);
        let (our_read, our_write) = tokio::io::split(ours);
        let (server, incoming) = AppServer::connect(our_read, our_write);
        drop(theirs);
        let (_panel_write, panel_read) = tokio::io::duplex(64);
        let result = tokio::time::timeout(
            std::time::Duration::from_secs(5),
            run_with("dead", temp.path(), &dir, log, server, incoming, BufReader::new(panel_read), None, no_namer(), no_report()),
        )
        .await
        .expect("五秒内必须有结果，不能挂着");
        assert!(result.is_err());
        let lines = sink.lock().unwrap().clone();
        assert!(
            lines.iter().any(|l| l.contains("\"configuration_error\"") && l.contains("handshake failed")),
            "{lines:?}"
        );
    }

    async fn startup_events(sink: &Arc<std::sync::Mutex<Vec<String>>>, kind: &str, count: usize) -> Vec<Value> {
        tokio::time::timeout(Duration::from_secs(2), async {
            loop {
                let events: Vec<Value> = sink.lock().unwrap().iter()
                    .map(|line| serde_json::from_str::<Value>(line).unwrap())
                    .filter(|event| event["type"] == kind).collect();
                if events.len() >= count { return events; }
                tokio::task::yield_now().await;
            }
        }).await.unwrap_or_else(|_| panic!("未及时收到 {kind}"))
    }


    async fn slow_startup(cancel: bool, catalog_fails: bool, close_early: bool) {
        let temp = tempfile::tempdir().unwrap();
        let dir = temp.path().join("agent");
        let cwd = temp.path().to_path_buf();
        let sink = Arc::new(std::sync::Mutex::new(Vec::<String>::new()));
        let log = EventLog::open(&dir, Sink::Buffer(Arc::clone(&sink))).await.unwrap();
        let (ours, theirs) = tokio::io::duplex(64 * 1024);
        let (our_read, our_write) = tokio::io::split(ours);
        let (their_read, mut their_write) = tokio::io::split(theirs);
        let (server, incoming) = AppServer::connect(our_read, our_write);
        let (mut panel_write, panel_read) = tokio::io::duplex(4096);
        let runtime = tokio::spawn(async move {
            run_with("slow", &cwd, &dir, log, server, incoming, BufReader::new(panel_read),
                None, no_namer(), no_report()).await
        });
        let mut lines = BufReader::new(their_read).lines();
        let wire = |value: Value| serde_json::to_string(&value).unwrap() + "\n";
        let mut catalog_id = None;
        let mut thread_id = None;
        while catalog_id.is_none() || thread_id.is_none() {
            let line = tokio::time::timeout(Duration::from_secs(2), lines.next_line()).await
                .expect("初始化不能等目录或 thread 的应答").unwrap().unwrap();
            let request: Value = serde_json::from_str(&line).unwrap();
            let result = match request["method"].as_str().unwrap() {
                "initialize" => json!({"userAgent": "fake"}),
                "initialized" => continue,
                "config/read" => json!({"config": {"model": "gpt-config", "model_reasoning_effort": "high"}}),
                "account/rateLimits/read" => json!({}),
                "collaborationMode/list" => json!({"data": []}),
                "skills/list" => json!({"data": []}),
                "model/list" => { catalog_id = Some(request["id"].clone()); continue; }
                "thread/start" => { thread_id = Some(request["id"].clone()); continue; }
                other => panic!("意外请求 {other}"),
            };
            their_write.write_all(wire(json!({"id": request["id"], "result": result})).as_bytes()).await.unwrap();
        }
        startup_events(&sink, "configuration_applied", 1).await;
        if close_early {
            panel_write.shutdown().await.unwrap();
            tokio::time::timeout(Duration::from_secs(2), runtime).await.unwrap().unwrap().unwrap();
            assert!(!temp.path().join("agent").join(THREAD_FILE).exists(), "未发送消息的面板不保存空 thread");
            return;
        }
        let selections = startup_events(&sink, "model_selected", 1).await;
        assert_eq!(selections[0]["model"], "gpt-config");
        assert_eq!(selections[0]["effort"], "high");
        assert!(!sink.lock().unwrap().iter().any(|line| line.contains("permission_mode_selected")),
            "未知的权限不能猜成默认档");
        panel_write.write_all(concat!(
            r#"{"type":"select_model","model":"gpt-chosen","effort":"low"}"#, "\n",
            r#"{"type":"select_permission_mode","mode":"read-only"}"#, "\n",
            r#"{"type":"prompt","text":"first"}"#, "\n",
            r#"{"type":"configure"}"#, "\n"
        ).as_bytes()).await.unwrap();
        startup_events(&sink, "configuration_applied", 2).await;
        assert!(!sink.lock().unwrap().iter().any(|line| line.contains("user_message")),
            "预热完成前不能另开一个 thread 执行 prompt");
        if cancel {
            panel_write.write_all(b"{\"type\":\"cancel\"}\n").await.unwrap();
            startup_events(&sink, "turn_cancelled", 1).await;
        }
        their_write.write_all(wire(json!({"id": thread_id.unwrap(), "result": {
            "thread": {"id": "thr-warm", "model": "gpt-default"},
            "approvalPolicy": "never", "sandbox": {"type": "dangerFullAccess"}
        }})).as_bytes()).await.unwrap();
        if cancel {
            panel_write.write_all(b"{\"type\":\"prompt\",\"text\":\"after cancel\"}\n").await.unwrap();
        }
        loop {
            let line = tokio::time::timeout(Duration::from_secs(2), lines.next_line()).await
                .expect("目录没回也能开始第一轮").unwrap().unwrap();
            let request: Value = serde_json::from_str(&line).unwrap();
            if matches!(request["method"].as_str(), Some("account/rateLimits/read" | "collaborationMode/list" | "skills/list")) {
                their_write.write_all(wire(json!({"id": request["id"], "result": {}})).as_bytes()).await.unwrap();
                continue;
            }
            assert_eq!(request["method"], "turn/start", "不得重复 thread/start");
            assert_eq!(request["params"]["threadId"], "thr-warm");
            assert_eq!(request["params"]["model"], "gpt-chosen");
            assert_eq!(request["params"]["effort"], "low");
            assert_eq!(request["params"]["approvalPolicy"], "on-request");
            assert_eq!(request["params"]["sandboxPolicy"]["type"], "readOnly");
            assert_eq!(request["params"]["input"][0]["text"], if cancel { "after cancel" } else { "first" });
            their_write.write_all(wire(json!({"id": request["id"], "result": {
                "turn": {"id": "turn-1", "status": "inProgress"}
            }})).as_bytes()).await.unwrap();
            break;
        }
        let reply = if catalog_fails {
            json!({"id": catalog_id.unwrap(), "error": {"code": -1, "message": "model list unavailable"}})
        } else {
            json!({"id": catalog_id.unwrap(), "result": {"data": [{
                "id": "gpt-chosen", "displayName": "Chosen", "isDefault": false,
                "defaultReasoningEffort": "high", "supportedReasoningEfforts": [{"reasoningEffort": "low"}]
            }]}})
        };
        their_write.write_all(wire(reply).as_bytes()).await.unwrap();
        if !catalog_fails { startup_events(&sink, "model_catalog", 1).await; }
        their_write.write_all(wire(json!({"method": "turn/completed", "params": {
            "threadId": "thr-warm", "turn": {"id": "turn-1", "status": "completed"}
        }})).as_bytes()).await.unwrap();
        startup_events(&sink, "turn_completed", 1).await;
        panel_write.shutdown().await.unwrap();
        tokio::time::timeout(Duration::from_secs(2), runtime).await.unwrap().unwrap().unwrap();
        let events: Vec<Value> = sink.lock().unwrap().iter()
            .map(|line| serde_json::from_str(line).unwrap()).collect();
        let last_model = events.iter().rev().find(|e| e["type"] == "model_selected").unwrap();
        assert_eq!(last_model["model"], "gpt-chosen");
        assert_eq!(last_model["effort"], "low");
        assert!(events.iter().filter(|e| e["type"] == "permission_mode_selected").all(|e| e["mode"] == "read-only"));
        assert_eq!(events.iter().filter(|e| e["type"] == "user_message").count(), 1);
        assert!(!events.iter().any(|e| e["type"] == "configuration_error" || e["type"] == "protocol_error"));
    }

    #[tokio::test]
    async fn slow_catalog_and_thread_do_not_block_ready_or_overwrite_selections() {
        slow_startup(false, false, false).await;
    }

    #[tokio::test]
    async fn a_prompt_cancelled_during_startup_is_never_sent() {
        slow_startup(true, false, false).await;
    }

    #[tokio::test]
    async fn a_failed_background_catalog_does_not_break_the_conversation() {
        slow_startup(false, true, false).await;
    }

    #[tokio::test]
    async fn closing_the_panel_does_not_wait_for_startup_metadata() {
        slow_startup(false, false, true).await;
    }

    #[tokio::test]
    async fn a_follow_up_mid_turn_is_another_turn_start_that_stays_in_the_turn() {
        let temp = tempfile::tempdir().unwrap();
        let dir = temp.path().join("agent");
        let sink = Arc::new(std::sync::Mutex::new(Vec::<String>::new()));
        let log = EventLog::open(&dir, Sink::Buffer(Arc::clone(&sink))).await.unwrap();

        let (ours, theirs) = tokio::io::duplex(64 * 1024);
        let (their_read, their_write) = tokio::io::split(theirs);
        let (our_read, our_write) = tokio::io::split(ours);
        let (server, incoming) = AppServer::connect(our_read, our_write);

        let fake = tokio::spawn(async move {
            let mut lines = BufReader::new(their_read).lines();
            let mut w = their_write;
            let send = |v: Value| serde_json::to_string(&v).unwrap() + "\n";
            let mut turn_starts: Vec<Value> = Vec::new();
            let mut approvals_sent: Vec<Value> = Vec::new();
            let mut decided = false;
            while let Ok(Some(line)) = lines.next_line().await {
                let v: Value = serde_json::from_str(&line).unwrap();
                let method = v.get("method").and_then(Value::as_str).unwrap_or("");
                let id = v.get("id").cloned();
                match method {
                    "initialize" => {
                        w.write_all(send(json!({"id": id, "result": {"userAgent": "fake"}})).as_bytes()).await.unwrap();
                    }
                    "initialized" => {}
                    "account/rateLimits/read" => {
                        w.write_all(send(json!({"id": id, "result": {"rateLimits": {"planType": "pro", "primary": {"usedPercent": 25, "windowDurationMins": 300, "resetsAt": 1790200000}}}})).as_bytes()).await.unwrap();
                    }
                    "collaborationMode/list" => {
                        w.write_all(send(json!({"id": id, "result": {"data": []}})).as_bytes()).await.unwrap();
                    }
                    "skills/list" => {
                        w.write_all(send(json!({"id": id, "result": {"data": []}})).as_bytes()).await.unwrap();
                    }
                    "model/list" => {
                        w.write_all(send(json!({"id": id, "result": {"data": [{"id": "gpt-fake", "displayName": "Fake", "supportedReasoningEfforts": [{"reasoningEffort": "low"}], "defaultReasoningEffort": "low", "isDefault": true}]}})).as_bytes()).await.unwrap();
                    }
                    "config/read" => {
                        w.write_all(send(json!({"id": id, "result": {"config": {"model": "gpt-fake", "model_reasoning_effort": "low", "approval_policy": "on-request", "sandbox_mode": "read-only"}}})).as_bytes()).await.unwrap();
                    }
                    "thread/start" => {
                        assert!(v["params"].get("approvalPolicy").is_none(), "第一句话时还没选过权限档");
                        w.write_all(send(json!({"id": id, "result": {"thread": {"id": "thr-1", "model": "gpt-fake"}}})).as_bytes()).await.unwrap();
                        w.write_all(send(json!({"method": "thread/started", "params": {"thread": {"id": "thr-1", "model": "gpt-fake"}}})).as_bytes()).await.unwrap();
                    }
                    "turn/steer" => {
                        w.write_all(send(json!({"id": id, "error": {"code": -32601, "message": "legacy app-server"}})).as_bytes()).await.unwrap();
                    }
                    "turn/start" if turn_starts.len() == 2 => {
                        turn_starts.push(v["params"]["input"][0]["text"].clone());
                        approvals_sent.push(v["params"]["approvalPolicy"].clone());
                        assert_eq!(v["params"]["sandboxPolicy"], json!({"type": "dangerFullAccess"}));
                        w.write_all(send(json!({"id": id, "result": {"turn": {"id": "turn-2", "status": "inProgress", "items": []}}})).as_bytes()).await.unwrap();
                        w.write_all(send(json!({"method": "turn/started", "params": {"threadId": "thr-1", "turn": {"id": "turn-2"}}})).as_bytes()).await.unwrap();
                        w.write_all(send(json!({"method": "turn/completed", "params": {"threadId": "thr-1", "turn": {"id": "turn-2", "status": "completed"}}})).as_bytes()).await.unwrap();
                    }
                    "turn/start" => {
                        turn_starts.push(v["params"]["input"][0]["text"].clone());
                        approvals_sent.push(v["params"]["approvalPolicy"].clone());
                        w.write_all(send(json!({"id": id, "result": {"turn": {"id": "turn-1", "status": "inProgress", "items": []}}})).as_bytes()).await.unwrap();
                        if turn_starts.len() == 1 {
                            w.write_all(send(json!({"method": "turn/started", "params": {"threadId": "thr-1", "turn": {"id": "turn-1"}}})).as_bytes()).await.unwrap();
                            w.write_all(send(json!({"id": 100, "method": "item/commandExecution/requestApproval", "params": {"itemId": "c1", "command": "cargo test", "threadId": "thr-1", "turnId": "turn-1"}})).as_bytes()).await.unwrap();
                        } else {
                            assert!(!decided, "追加的那句要在审批悬着、turn 还在跑时到");
                            w.write_all(send(json!({"method": "item/started", "params": {"item": {"type": "userMessage", "id": "u2", "content": [{"type": "text", "text": "顺便看下 lint"}]}}})).as_bytes()).await.unwrap();
                            w.write_all(send(json!({"method": "item/completed", "params": {"item": {"type": "userMessage", "id": "u2", "content": [{"type": "text", "text": "顺便看下 lint"}]}}})).as_bytes()).await.unwrap();
                        }
                    }
                    "" if id == Some(json!(100)) => {
                        decided = true;
                        w.write_all(send(json!({"method": "item/started", "params": {"item": {"type": "commandExecution", "id": "c1", "command": "cargo test", "status": "inProgress"}}})).as_bytes()).await.unwrap();
                        w.write_all(send(json!({"method": "item/completed", "params": {"item": {"type": "commandExecution", "id": "c1", "command": "cargo test", "status": "completed", "exitCode": 0, "aggregatedOutput": "ok"}}})).as_bytes()).await.unwrap();
                        w.write_all(send(json!({"method": "item/started", "params": {"item": {"type": "agentMessage", "id": "m2"}}})).as_bytes()).await.unwrap();
                        w.write_all(send(json!({"method": "item/completed", "params": {"item": {"type": "agentMessage", "id": "m2", "text": "都过了，lint 也干净。"}}})).as_bytes()).await.unwrap();
                        w.write_all(send(json!({"method": "turn/completed", "params": {"threadId": "thr-1", "turn": {"id": "turn-1", "status": "completed"}}})).as_bytes()).await.unwrap();
                    }
                    other => panic!("假 app-server 没料到 {other}: {line}"),
                }
            }
            (turn_starts, approvals_sent)
        });

        let (mut panel_write, panel_read) = tokio::io::duplex(4096);
        let sink_for_panel = Arc::clone(&sink);
        let panel = tokio::spawn(async move {
            let count = |kind: &str| sink_for_panel.lock().unwrap().iter().filter(|l| l.contains(&format!("\"type\":\"{kind}\""))).count();
            panel_write.write_all(concat!(r#"{"type":"prompt","text":"跑一下测试"}"#, "\n").as_bytes()).await.unwrap();
            let approval_id = loop {
                let found = sink_for_panel.lock().unwrap().iter().find_map(|line| {
                    let v: Value = serde_json::from_str(line).ok()?;
                    (v["type"] == "approval_required").then(|| v["approval_id"].as_str().unwrap().to_string())
                });
                if let Some(id) = found { break id; }
                tokio::time::sleep(std::time::Duration::from_millis(10)).await;
            };
            panel_write.write_all(concat!(r#"{"type":"select_permission_mode","mode":"full-access"}"#, "\n").as_bytes()).await.unwrap();
            panel_write.write_all(concat!(r#"{"type":"prompt","text":"顺便看下 lint"}"#, "\n").as_bytes()).await.unwrap();
            while count("user_message") < 2 {
                tokio::time::sleep(std::time::Duration::from_millis(10)).await;
            }
            let reply = format!("{{\"type\":\"approval\",\"approval_id\":\"{approval_id}\",\"decision\":\"allow_once\"}}\n");
            panel_write.write_all(reply.as_bytes()).await.unwrap();
            while count("turn_completed") < 1 {
                tokio::time::sleep(std::time::Duration::from_millis(10)).await;
            }
            panel_write.write_all(concat!(r#"{"type":"prompt","text":"再跑一遍"}"#, "\n").as_bytes()).await.unwrap();
            while count("turn_completed") < 2 {
                tokio::time::sleep(std::time::Duration::from_millis(10)).await;
            }
            panel_write.shutdown().await.unwrap();
        });

        let cwd = temp.path().to_path_buf();
        run_with("s1", &cwd, &dir, log, server, incoming, BufReader::new(panel_read), None, no_namer(), no_report())
            .await
            .unwrap();
        panel.await.unwrap();
        let (turn_starts, approvals_sent) = fake.await.unwrap();
        assert_eq!(
            turn_starts,
            [json!("跑一下测试"), json!("顺便看下 lint"), json!("再跑一遍")],
            "追加的话也是一条 turn/start"
        );
        assert_eq!(
            approvals_sent,
            [Value::Null, Value::Null, json!("never")],
            "turn 中途选的权限档不随追加的那句带进正在跑的一轮，下一轮才带"
        );

        let kinds: Vec<String> = sink
            .lock()
            .unwrap()
            .iter()
            .map(|l| serde_json::from_str::<Value>(l).unwrap()["type"].as_str().unwrap().to_string())
            .collect();
        assert!(!kinds.iter().any(|k| k == "protocol_error"), "{kinds:?}");
        assert_eq!(kinds.iter().filter(|k| *k == "turn_started").count(), 2, "追加没重开 turn：{kinds:?}");
        assert_eq!(kinds.iter().filter(|k| *k == "turn_completed").count(), 2, "{kinds:?}");
        assert_eq!(kinds.iter().filter(|k| *k == "user_message").count(), 3, "codex 回显的 userMessage 不再画一遍：{kinds:?}");
        let approval = kinds.iter().position(|k| k == "approval_required").unwrap();
        let second_user = kinds.iter().enumerate().filter(|(_, k)| *k == "user_message").nth(1).unwrap().0;
        let completed = kinds.iter().position(|k| k == "turn_completed").unwrap();
        assert!(approval < second_user && second_user < completed, "{kinds:?}");
        let modes: Vec<Value> = sink
            .lock()
            .unwrap()
            .iter()
            .map(|l| serde_json::from_str::<Value>(l).unwrap())
            .filter(|v| v["type"] == "permission_mode_selected")
            .map(|v| v["mode"].clone())
            .collect();
        assert_eq!(modes, [json!("read-only"), json!("full-access")], "开场照配置报只读，选了立刻回显");
    }

    #[tokio::test]
    async fn a_forked_session_forks_the_thread_before_the_first_word() {
        let temp = tempfile::tempdir().unwrap();
        let dir = temp.path().join("agents").join("dst");
        let from = temp.path().join("agents").join("src");
        tokio::fs::create_dir_all(&from).await.unwrap();
        tokio::fs::write(from.join("events.jsonl"), "{\"type\":\"user_message\",\"seq\":3,\"text\":\"嗨\"}\n")
            .await
            .unwrap();
        tokio::fs::write(
            from.join(THREAD_FILE),
            r#"{"thread_id":"thr-src","model":"gpt-fake","effort":"low","permission_mode":"read-only","title":"改 CI"}"#,
        )
            .await
            .unwrap();
        crate::agent_panel::adopt_fork(&dir, "src", THREAD_FILE, "thread_id").await.unwrap();

        let sink = Arc::new(std::sync::Mutex::new(Vec::<String>::new()));
        let log = EventLog::open(&dir, Sink::Buffer(Arc::clone(&sink))).await.unwrap();
        let (ours, theirs) = tokio::io::duplex(64 * 1024);
        let (their_read, their_write) = tokio::io::split(theirs);
        let (our_read, our_write) = tokio::io::split(ours);
        let (server, incoming) = AppServer::connect(our_read, our_write);

        let fake = tokio::spawn(async move {
            let mut lines = BufReader::new(their_read).lines();
            let mut w = their_write;
            let send = |v: Value| serde_json::to_string(&v).unwrap() + "\n";
            let mut forked_from = None;
            while let Ok(Some(line)) = lines.next_line().await {
                let v: Value = serde_json::from_str(&line).unwrap();
                let method = v.get("method").and_then(Value::as_str).unwrap_or("");
                let id = v.get("id").cloned();
                match method {
                    "initialize" => {
                        w.write_all(send(json!({"id": id, "result": {"userAgent": "fake"}})).as_bytes()).await.unwrap();
                    }
                    "initialized" => {}
                    "account/rateLimits/read" => {
                        w.write_all(send(json!({"id": id, "result": {"rateLimits": {"planType": "pro", "primary": {"usedPercent": 25, "windowDurationMins": 300, "resetsAt": 1790200000}}}})).as_bytes()).await.unwrap();
                    }
                    "collaborationMode/list" => {
                        w.write_all(send(json!({"id": id, "result": {"data": []}})).as_bytes()).await.unwrap();
                    }
                    "skills/list" => {
                        w.write_all(send(json!({"id": id, "result": {"data": []}})).as_bytes()).await.unwrap();
                    }
                    "model/list" => {
                        w.write_all(send(json!({"id": id, "result": {"data": []}})).as_bytes()).await.unwrap();
                    }
                    "config/read" => {
                        w.write_all(send(json!({"id": id, "result": {"config": {}}})).as_bytes()).await.unwrap();
                    }
                    "thread/fork" => {
                        forked_from = Some(v["params"]["threadId"].clone());
                        assert!(v["params"].get("approvalPolicy").is_none(), "分叉不改权限，下一轮 turn/start 才带");
                        w.write_all(send(json!({"id": id, "result": {"thread": {"id": "thr-fork"}, "approvalPolicy": "never", "sandbox": {"type": "dangerFullAccess"}}})).as_bytes()).await.unwrap();
                    }
                    other => panic!("分叉这一趟不该发 {other}: {line}"),
                }
            }
            forked_from
        });

        let (mut panel_write, panel_read) = tokio::io::duplex(1024);
        let panel = tokio::spawn(async move {
            tokio::time::sleep(std::time::Duration::from_millis(200)).await;
            panel_write.shutdown().await.unwrap();
        });
        run_with("dst", Path::new("/w"), &dir, log, server, incoming, BufReader::new(panel_read), None, no_namer(), no_report())
            .await
            .unwrap();
        panel.await.unwrap();
        assert_eq!(fake.await.unwrap(), Some(json!("thr-src")), "分的是源会话那一段");

        let record: ThreadRecord =
            serde_json::from_slice(&tokio::fs::read(dir.join(THREAD_FILE)).await.unwrap()).unwrap();
        assert_eq!(record.thread_id.as_deref(), Some("thr-fork"), "记的是分叉出来的新 thread");
        assert_eq!(record.model.as_deref(), Some("gpt-fake"), "模型跟源会话走");
        assert_eq!(record.effort.as_deref(), Some("low"));
        assert_eq!(record.permission_mode.as_deref(), Some("read-only"), "权限档跟源会话走");
        assert!(
            sink.lock().unwrap().iter().any(|l| l.contains(r#""type":"permission_mode_selected""#) && l.contains(r#""mode":"read-only""#)),
            "显示的是继承来的那档，不是 thread 报的"
        );
        assert_eq!(record.title.as_deref(), Some("改 CI"), "标题跟源会话走");
        let titles: Vec<String> = sink
            .lock()
            .unwrap()
            .iter()
            .filter(|l| l.contains(r#""type":"title""#))
            .cloned()
            .collect();
        assert_eq!(titles.len(), 1, "标题只发一条：{titles:?}");
        assert!(
            titles[0].contains("改 CI"),
            "继承源会话的标题，不发通用的「Codex」：{titles:?}"
        );
    }

    #[tokio::test]
    async fn a_new_panel_opens_on_the_model_the_user_picked_last_time() {
        for (memory, cached, expected) in [
            (Some(("gpt-6.2-astra", Some("high"))), false, Some(("gpt-6.3-astra", "high"))),
            (Some(("gpt-6.2-astra", Some("high"))), true, Some(("gpt-6.3-astra", "high"))),
            (Some(("gpt-6.2-astra", Some("low"))), true, Some(("gpt-6.3-astra", "medium"))),
            (Some(("gpt-5.6-sol", Some("low"))), false, Some(("gpt-5.6-sol", "low"))),
            (None, false, None),
            (Some(("gpt-gone", Some("high"))), false, None),
        ] {
            let temp = tempfile::tempdir().unwrap();
            let dir = temp.path().join("agent");
            if let Some((model, effort)) = memory {
                crate::model_memory::remember(temp.path(), "codex", model, effort).await;
            }
            if cached {
                let old = parse_catalog(&json!({"data": [{"id": "gpt-6.2-astra"}]}));
                CodexStartupCache::save(temp.path(), &old, &SavedConfig::default()).await;
            }
            let sink = Arc::new(std::sync::Mutex::new(Vec::<String>::new()));
            let log = EventLog::open(&dir, Sink::Buffer(Arc::clone(&sink))).await.unwrap();
            let (ours, theirs) = tokio::io::duplex(64 * 1024);
            let (their_read, their_write) = tokio::io::split(theirs);
            let (our_read, our_write) = tokio::io::split(ours);
            let (server, incoming) = AppServer::connect(our_read, our_write);
            let starts = Arc::new(std::sync::Mutex::new(Vec::<Value>::new()));
            let starts_for_fake = Arc::clone(&starts);
            let fake = tokio::spawn(async move {
                let mut lines = BufReader::new(their_read).lines();
                let mut w = their_write;
                let send = |v: Value| serde_json::to_string(&v).unwrap() + "\n";
                while let Ok(Some(line)) = lines.next_line().await {
                    let v: Value = serde_json::from_str(&line).unwrap();
                    let method = v.get("method").and_then(Value::as_str).unwrap_or("");
                    let id = v.get("id").cloned();
                    match method {
                        "initialize" => {
                            w.write_all(send(json!({"id": id, "result": {"userAgent": "fake"}})).as_bytes()).await.unwrap();
                        }
                        "initialized" => {}
                        "account/rateLimits/read" => {
                            w.write_all(send(json!({"id": id, "result": {}})).as_bytes()).await.unwrap();
                        }
                        "collaborationMode/list" => {
                            w.write_all(send(json!({"id": id, "result": {"data": []}})).as_bytes()).await.unwrap();
                        }
                        "skills/list" => {
                            w.write_all(send(json!({"id": id, "result": {"data": []}})).as_bytes()).await.unwrap();
                        }
                        "config/read" => {
                            w.write_all(send(json!({"id": id, "result": {"config": {}}})).as_bytes()).await.unwrap();
                        }
                        "model/list" => {
                            w.write_all(send(json!({"id": id, "result": {"data": [
                                {"id": "gpt-6.2-astra", "isDefault": true},
                                {"id": "gpt-6.3-astra", "supportedReasoningEfforts": [{"reasoningEffort": "medium"}, {"reasoningEffort": "high"}], "defaultReasoningEffort": "medium"},
                                {"id": "gpt-5.6-sol", "displayName": "Sol", "supportedReasoningEfforts": [{"reasoningEffort": "low"}], "defaultReasoningEffort": "low"}
                            ]}})).as_bytes()).await.unwrap();
                        }
                        "thread/start" => {
                            w.write_all(send(json!({"id": id, "result": {"thread": {"id": "thr-1", "model": "gpt-codex-config"}}})).as_bytes()).await.unwrap();
                        }
                        "turn/start" => {
                            starts_for_fake.lock().unwrap().push(v["params"].clone());
                            w.write_all(send(json!({"id": id, "result": {"turn": {"id": "turn-1", "status": "inProgress", "items": []}}})).as_bytes()).await.unwrap();
                            w.write_all(send(json!({"method": "turn/completed", "params": {"threadId": "thr-1", "turn": {"id": "turn-1", "status": "completed"}}})).as_bytes()).await.unwrap();
                        }
                        other => panic!("假 app-server 没料到 {other}: {line}"),
                    }
                }
            });

            let (mut panel_write, panel_read) = tokio::io::duplex(4096);
            let sink_for_panel = Arc::clone(&sink);
            let panel = tokio::spawn(async move {
                startup_events(&sink_for_panel, "model_catalog", if cached { 2 } else { 1 }).await;
                panel_write.write_all(concat!(r#"{"type":"prompt","text":"跑一下测试"}"#, "\n").as_bytes()).await.unwrap();
                loop {
                    if sink_for_panel.lock().unwrap().iter().any(|l| l.contains("\"turn_completed\"")) { break; }
                    tokio::time::sleep(std::time::Duration::from_millis(10)).await;
                }
                panel_write.shutdown().await.unwrap();
            });

            run_with("s1", temp.path(), &dir, log, server, incoming, BufReader::new(panel_read), None, no_namer(), no_report())
                .await
                .unwrap();
            panel.await.unwrap();
            fake.await.unwrap();

            let first = starts.lock().unwrap().first().cloned().expect("第一句话该发一轮 turn/start");
            assert_eq!(first["model"].as_str(), expected.map(|e| e.0), "记忆={memory:?}");
            assert_eq!(first["effort"].as_str(), expected.map(|e| e.1), "记忆={memory:?}");
            assert!(first.get("approvalPolicy").is_none(), "没选过权限档就不带覆盖");
            if let Some((model, _)) = memory {
                let entry = crate::model_memory::recalled(temp.path(), "codex").await.unwrap();
                assert_eq!((entry.model.as_str(), entry.uses), (model, 1), "读出来的那一次不该往账上加数");
            }
        }
    }

    #[tokio::test]
    async fn end_to_end_against_a_fake_app_server() {
        let temp = tempfile::tempdir().unwrap();
        let dir = temp.path().join("agent");
        let sink = Arc::new(std::sync::Mutex::new(Vec::<String>::new()));
        let log = EventLog::open(&dir, Sink::Buffer(Arc::clone(&sink))).await.unwrap();

        let (ours, theirs) = tokio::io::duplex(64 * 1024);
        let (their_read, their_write) = tokio::io::split(theirs);
        let (our_read, our_write) = tokio::io::split(ours);
        let (server, incoming) = AppServer::connect(our_read, our_write);

        let fake = tokio::spawn(async move {
            let mut lines = BufReader::new(their_read).lines();
            let mut w = their_write;
            let send = |v: Value| serde_json::to_string(&v).unwrap() + "\n";
            let mut seen_decision = None;
            let mut thread_starts = 0;
            while let Ok(Some(line)) = lines.next_line().await {
                let v: Value = serde_json::from_str(&line).unwrap();
                let method = v.get("method").and_then(Value::as_str).unwrap_or("");
                let id = v.get("id").cloned();
                match method {
                    "initialize" => {
                        assert_eq!(v["params"]["clientInfo"]["name"], "texo");
                        assert_eq!(v["params"]["clientInfo"]["title"], "Texo");
                        assert_eq!(v["params"]["clientInfo"]["name"], CLIENT_NAME);
                        w.write_all(send(json!({"id": id, "result": {"userAgent": "fake"}})).as_bytes()).await.unwrap();
                    }
                    "initialized" => {}
                    "account/rateLimits/read" => {
                        w.write_all(send(json!({"id": id, "result": {"rateLimits": {"planType": "pro", "primary": {"usedPercent": 25, "windowDurationMins": 300, "resetsAt": 1790200000}}}})).as_bytes()).await.unwrap();
                    }
                    "collaborationMode/list" => {
                        w.write_all(send(json!({"id": id, "result": {"data": []}})).as_bytes()).await.unwrap();
                    }
                    "skills/list" => {
                        w.write_all(send(json!({"id": id, "result": {"data": []}})).as_bytes()).await.unwrap();
                    }
                    "model/list" => {
                        w.write_all(send(json!({"id": id, "result": {"data": [{"id": "gpt-fake", "displayName": "Fake", "supportedReasoningEfforts": [{"reasoningEffort": "low"}], "defaultReasoningEffort": "low", "isDefault": true}]}})).as_bytes()).await.unwrap();
                    }
                    "config/read" => {
                        assert!(v["params"]["cwd"].is_string(), "按会话目录读，项目里的配置也算");
                        w.write_all(send(json!({"id": id, "result": {"config": {"model": "gpt-fake", "model_reasoning_effort": "low", "approval_policy": null, "sandbox_mode": null}}})).as_bytes()).await.unwrap();
                    }
                    "thread/start" => {
                        thread_starts += 1;
                        assert!(v["params"].get("approvalPolicy").is_none(), "开场还没选过权限档，不带覆盖");
                        w.write_all(send(json!({"id": id, "result": {
                            "thread": {"id": "thr-1", "model": "gpt-default"},
                            "approvalPolicy": "on-request",
                            "sandbox": {"type": "workspaceWrite", "writableRoots": [], "networkAccess": false}
                        }})).as_bytes()).await.unwrap();
                        w.write_all(send(json!({"method": "thread/started", "params": {"thread": {"id": "thr-1", "model": "gpt-fake"}}})).as_bytes()).await.unwrap();
                    }
                    "turn/start" => {
                        assert_eq!(v["params"]["input"][0]["text"], "跑一下测试");
                        assert_eq!(v["params"]["model"], "gpt-fake", "选中的模型随 turn/start 带上");
                        assert_eq!(v["params"]["effort"], "low");
                        assert_eq!(v["params"]["approvalPolicy"], "never", "选中的权限档随 turn/start 带上");
                        assert_eq!(v["params"]["sandboxPolicy"], json!({"type": "dangerFullAccess"}));
                        w.write_all(send(json!({"id": id, "result": {"turn": {"id": "turn-1", "status": "inProgress", "items": []}}})).as_bytes()).await.unwrap();
                        w.write_all(send(json!({"method": "turn/started", "params": {"threadId": "thr-1", "turn": {"id": "turn-1"}}})).as_bytes()).await.unwrap();
                        w.write_all(send(json!({"method": "item/started", "params": {"item": {"type": "agentMessage", "id": "m1"}}})).as_bytes()).await.unwrap();
                        w.write_all(send(json!({"method": "item/agentMessage/delta", "params": {"itemId": "m1", "delta": "我来"}})).as_bytes()).await.unwrap();
                        w.write_all(send(json!({"method": "item/agentMessage/delta", "params": {"itemId": "m1", "delta": "跑。"}})).as_bytes()).await.unwrap();
                        w.write_all(send(json!({"method": "item/completed", "params": {"item": {"type": "agentMessage", "id": "m1", "text": "我来跑。"}}})).as_bytes()).await.unwrap();
                        w.write_all(send(json!({"id": 100, "method": "item/commandExecution/requestApproval", "params": {"itemId": "c1", "command": "cargo test", "threadId": "thr-1", "turnId": "turn-1"}})).as_bytes()).await.unwrap();
                    }
                    "" if id == Some(json!(100)) => {
                        seen_decision = Some(v["result"]["decision"].clone());
                        w.write_all(send(json!({"method": "item/started", "params": {"item": {"type": "commandExecution", "id": "c1", "command": "cargo test", "status": "inProgress"}}})).as_bytes()).await.unwrap();
                        w.write_all(send(json!({"method": "item/completed", "params": {"item": {"type": "commandExecution", "id": "c1", "command": "cargo test", "status": "completed", "exitCode": 0, "aggregatedOutput": "test result: ok"}}})).as_bytes()).await.unwrap();
                        w.write_all(send(json!({"method": "turn/completed", "params": {"threadId": "thr-1", "turn": {"id": "turn-1", "status": "completed"}}})).as_bytes()).await.unwrap();
                    }
                    other => panic!("假 app-server 没料到 {other}: {line}"),
                }
            }
            assert_eq!(thread_starts, 1, "开场开的那段就是第一句话用的那段，不再开第二段");
            seen_decision
        });

        let (mut panel_write, panel_read) = tokio::io::duplex(4096);
        let sink_for_panel = Arc::clone(&sink);
        let panel = tokio::spawn(async move {
            panel_write
                .write_all(concat!(r#"{"type":"select_model","model":"gpt-fake","effort":"low"}"#, "\n").as_bytes())
                .await
                .unwrap();
            panel_write
                .write_all(concat!(r#"{"type":"select_permission_mode","mode":"full-access"}"#, "\n").as_bytes())
                .await
                .unwrap();
            panel_write
                .write_all(concat!(r#"{"type":"prompt","text":"跑一下测试"}"#, "\n").as_bytes())
                .await
                .unwrap();
            let approval_id = loop {
                let found = sink_for_panel.lock().unwrap().iter().find_map(|line| {
                    let v: Value = serde_json::from_str(line).ok()?;
                    (v["type"] == "approval_required").then(|| v["approval_id"].as_str().unwrap().to_string())
                });
                if let Some(id) = found { break id; }
                tokio::time::sleep(std::time::Duration::from_millis(10)).await;
            };
            let reply = format!("{{\"type\":\"approval\",\"approval_id\":\"{approval_id}\",\"decision\":\"allow_once\"}}\n");
            panel_write.write_all(reply.as_bytes()).await.unwrap();
            loop {
                let done = sink_for_panel.lock().unwrap().iter().any(|line| line.contains("\"turn_completed\""));
                if done { break; }
                tokio::time::sleep(std::time::Duration::from_millis(10)).await;
            }
            panel_write.shutdown().await.unwrap();
        });

        let cwd = temp.path().to_path_buf();
        run_with("s1", &cwd, &dir, log, server, incoming, BufReader::new(panel_read), None, no_namer(), no_report())
            .await
            .unwrap();
        panel.await.unwrap();
        let decision = fake.await.unwrap();
        assert_eq!(decision, Some(json!("accept")));

        let kinds: Vec<String> = sink
            .lock()
            .unwrap()
            .iter()
            .map(|l| serde_json::from_str::<Value>(l).unwrap()["type"].as_str().unwrap().to_string())
            .collect();
        assert!(kinds.iter().any(|kind| kind == "rate_limit"), "开场读到套餐额度");
        for required in ["model_catalog", "permission_modes", "model_selected", "permission_mode_selected", "configuration_applied"] {
            assert!(kinds.iter().any(|kind| kind == required), "缺少 {required}: {kinds:?}");
        }
        assert_eq!(
            kinds.iter().filter(|kind| !matches!(kind.as_str(), "tasks_updated" | "rate_limit" | "model_catalog"
                | "permission_modes" | "model_selected" | "permission_mode_selected" | "configuration_applied"))
                .map(String::as_str).collect::<Vec<_>>(),
            [
                "session_started", "title", "title", "user_message", "turn_started",
                "assistant_delta", "assistant_delta", "assistant_message", "tool_requested",
                "approval_required", "approval_resolved", "tool_completed", "turn_completed",
                "session_ended"
            ]
        );
        let events = tokio::fs::read_to_string(dir.join("events.jsonl")).await.unwrap();
        assert_eq!(events.lines().count(), kinds.len(), "每条事件都落盘了");
        let record: ThreadRecord = serde_json::from_slice(&tokio::fs::read(dir.join(THREAD_FILE)).await.unwrap()).unwrap();
        assert_eq!(record.thread_id.as_deref(), Some("thr-1"), "thread id 记下了，重开能接回");
        assert_eq!(record.permission_mode.as_deref(), Some("full-access"), "权限档记进 codex.json");
        let modes: Vec<Value> = sink
            .lock()
            .unwrap()
            .iter()
            .map(|l| serde_json::from_str::<Value>(l).unwrap())
            .filter(|v| v["type"] == "permission_mode_selected")
            .map(|v| v["mode"].clone())
            .collect();
        assert_eq!(modes.last(), Some(&json!("full-access")), "迟到的权限预热不能覆盖用户选择");
        assert!(modes.iter().all(|mode| mode == "auto" || mode == "full-access"));
        assert_eq!(
            record.title.as_deref(),
            Some("跑一下测试"),
            "标题按第一句话定下来并记进 codex.json，重开还是这一行"
        );
        let titles: Vec<String> = sink
            .lock()
            .unwrap()
            .iter()
            .filter(|l| l.contains(r#""type":"title""#))
            .cloned()
            .collect();
        assert_eq!(titles.len(), 2, "占位一条 + 第一句话一条：{titles:?}");
        assert!(titles[0].contains("Codex"), "开头先叫 Codex：{titles:?}");
        assert!(titles[1].contains("跑一下测试"), "第一句话把它换掉：{titles:?}");
    }

    #[test]
    fn a_threads_own_name_beats_its_first_message() {
        assert_eq!(
            thread_title(&json!({"name": "修 CI", "preview": "帮我看看 CI"})).as_deref(),
            Some("修 CI"),
            "codex 起的名字优先"
        );
        assert_eq!(
            thread_title(&json!({"name": Value::Null, "preview": "帮我看看 CI\n第二行"})).as_deref(),
            Some("帮我看看 CI"),
            "没名字就拿第一句话的第一行"
        );
        assert_eq!(thread_title(&json!({"name": "  ", "preview": ""})), None, "两样都是空的就没有");
    }

    #[tokio::test]
    async fn the_first_exchange_gets_a_real_name_and_it_goes_back_into_codex() {
        let temp = tempfile::tempdir().unwrap();
        let dir = temp.path().join("agent");
        let sink = Arc::new(std::sync::Mutex::new(Vec::<String>::new()));
        let log = EventLog::open(&dir, Sink::Buffer(Arc::clone(&sink))).await.unwrap();
        let (ours, theirs) = tokio::io::duplex(64 * 1024);
        let (their_read, their_write) = tokio::io::split(theirs);
        let (our_read, our_write) = tokio::io::split(ours);
        let (server, incoming) = AppServer::connect(our_read, our_write);

        let fake = tokio::spawn(async move {
            let mut lines = BufReader::new(their_read).lines();
            let mut w = their_write;
            let send = |v: Value| serde_json::to_string(&v).unwrap() + "\n";
            let mut named = None;
            while let Ok(Some(line)) = lines.next_line().await {
                let v: Value = serde_json::from_str(&line).unwrap();
                let method = v.get("method").and_then(Value::as_str).unwrap_or("");
                let id = v.get("id").cloned();
                match method {
                    "initialize" => {
                        w.write_all(send(json!({"id": id, "result": {"userAgent": "fake"}})).as_bytes()).await.unwrap();
                    }
                    "initialized" => {}
                    "account/rateLimits/read" => {
                        w.write_all(send(json!({"id": id, "result": {"rateLimits": {"planType": "pro", "primary": {"usedPercent": 25, "windowDurationMins": 300, "resetsAt": 1790200000}}}})).as_bytes()).await.unwrap();
                    }
                    "collaborationMode/list" => {
                        w.write_all(send(json!({"id": id, "result": {"data": []}})).as_bytes()).await.unwrap();
                    }
                    "skills/list" => {
                        w.write_all(send(json!({"id": id, "result": {"data": []}})).as_bytes()).await.unwrap();
                    }
                    "model/list" => {
                        w.write_all(send(json!({"id": id, "result": {"data": [
                            {"id": "gpt-fake", "displayName": "Fake", "supportedReasoningEfforts": [{"reasoningEffort": "low"}], "defaultReasoningEffort": "low", "isDefault": true},
                            {"id": NAMING_MODEL, "displayName": "Luna", "supportedReasoningEfforts": [{"reasoningEffort": "low"}], "defaultReasoningEffort": "low", "isDefault": false}
                        ]}})).as_bytes()).await.unwrap();
                    }
                    "config/read" => {
                        w.write_all(send(json!({"id": id, "result": {"config": {}}})).as_bytes()).await.unwrap();
                    }
                    "thread/start" => {
                        w.write_all(send(json!({"id": id, "result": {"thread": {"id": "thr-1"}}})).as_bytes()).await.unwrap();
                    }
                    "turn/start" => {
                        w.write_all(send(json!({"id": id, "result": {"turn": {"id": "turn-1", "status": "inProgress", "items": []}}})).as_bytes()).await.unwrap();
                        w.write_all(send(json!({"method": "turn/completed", "params": {"threadId": "thr-1", "turn": {"id": "turn-1", "status": "completed", "items": [
                            {"type": "userMessage", "id": "u1", "content": []},
                            {"type": "agentMessage", "id": "m1", "text": "我先看 release.sh 现在怎么加锁。"}
                        ]}}})).as_bytes()).await.unwrap();
                    }
                    "thread/name/set" => {
                        named = Some((v["params"]["threadId"].clone(), v["params"]["name"].clone()));
                        w.write_all(send(json!({"id": id, "result": {}})).as_bytes()).await.unwrap();
                    }
                    other => panic!("这一趟不该发 {other}: {line}"),
                }
            }
            named
        });

        let (namer, asked) = namer_saying("发布脚本改锁并补自检");
        let (mut panel_write, panel_read) = tokio::io::duplex(4096);
        let sink_for_panel = Arc::clone(&sink);
        let panel = tokio::spawn(async move {
            // This assertion tests the catalog-backed naming choice. The catalog
            // loads asynchronously; establish that precondition before submitting.
            tokio::time::timeout(Duration::from_secs(5), async {
                loop {
                    if sink_for_panel.lock().unwrap().iter().any(|line| {
                        serde_json::from_str::<Value>(line).is_ok_and(|v| v["type"] == "model_catalog")
                    }) { break; }
                    tokio::time::sleep(Duration::from_millis(5)).await;
                }
            }).await.unwrap();
            panel_write
                .write_all(concat!(r#"{"type":"prompt","text":"帮我把发布脚本里的锁改成 flock，并补一条自检"}"#, "\n").as_bytes())
                .await
                .unwrap();
            loop {
                let done = sink_for_panel.lock().unwrap().iter().any(|l| l.contains("发布脚本改锁并补自检"));
                if done { break; }
                tokio::time::sleep(std::time::Duration::from_millis(10)).await;
            }
            panel_write.shutdown().await.unwrap();
        });

        run_with("s1", Path::new("/w"), &dir, log, server, incoming, BufReader::new(panel_read), None, namer, no_report())
            .await
            .unwrap();
        panel.await.unwrap();
        assert_eq!(
            fake.await.unwrap(),
            Some((json!("thr-1"), json!("发布脚本改锁并补自检"))),
            "名字写回了 codex，终端档和 Codex App 看到的是同一个"
        );

        let asked = asked.lock().unwrap().clone();
        assert_eq!(asked.len(), 1, "只起一次名：{asked:?}");
        assert_eq!(asked[0].0, "帮我把发布脚本里的锁改成 flock，并补一条自检", "原料是人说的那句");
        assert_eq!(asked[0].1, "我先看 release.sh 现在怎么加锁。", "以及模型回的那段");
        assert_eq!(asked[0].2.as_deref(), Some(NAMING_MODEL), "目录里有就用官方起名那档模型");

        let record: ThreadRecord =
            serde_json::from_slice(&tokio::fs::read(dir.join(THREAD_FILE)).await.unwrap()).unwrap();
        assert_eq!(record.title.as_deref(), Some("发布脚本改锁并补自检"));
        assert!(record.named, "起成了就记下来，重开不再起第二次");
        let titles: Vec<String> = sink
            .lock()
            .unwrap()
            .iter()
            .filter(|l| l.contains(r#""type":"title""#))
            .cloned()
            .collect();
        assert_eq!(titles.len(), 3, "占位、第一句话、起的名：{titles:?}");
        assert!(titles[2].contains("发布脚本改锁并补自检"), "最后这条才是模型起的：{titles:?}");
    }

    #[tokio::test]
    async fn resuming_an_old_thread_names_the_tab_from_what_codex_remembers() {
        let temp = tempfile::tempdir().unwrap();
        let dir = temp.path().join("agents").join("old");
        tokio::fs::create_dir_all(&dir).await.unwrap();
        tokio::fs::write(dir.join(THREAD_FILE), r#"{"thread_id":"thr-old"}"#).await.unwrap();

        crate::model_memory::remember(dir.parent().unwrap(), "codex", "gpt-6.2-astra", Some("high")).await;
        let sink = Arc::new(std::sync::Mutex::new(Vec::<String>::new()));
        let log = EventLog::open(&dir, Sink::Buffer(Arc::clone(&sink))).await.unwrap();
        let (ours, theirs) = tokio::io::duplex(64 * 1024);
        let (their_read, their_write) = tokio::io::split(theirs);
        let (our_read, our_write) = tokio::io::split(ours);
        let (server, incoming) = AppServer::connect(our_read, our_write);

        let fake = tokio::spawn(async move {
            let mut lines = BufReader::new(their_read).lines();
            let mut w = their_write;
            let send = |v: Value| serde_json::to_string(&v).unwrap() + "\n";
            while let Ok(Some(line)) = lines.next_line().await {
                let v: Value = serde_json::from_str(&line).unwrap();
                let method = v.get("method").and_then(Value::as_str).unwrap_or("");
                let id = v.get("id").cloned();
                match method {
                    "initialize" => {
                        w.write_all(send(json!({"id": id, "result": {"userAgent": "fake"}})).as_bytes()).await.unwrap();
                    }
                    "initialized" => {}
                    "thread/resume" => {
                        assert_eq!(v["params"]["threadId"], "thr-old");
                        w.write_all(
                            send(json!({"id": id, "result": {"thread": {"id": "thr-old", "model": "gpt-6.2-astra", "name": Value::Null, "preview": "合并 track-service 到 1.20", "turns": [{"items": [file_change("completed")["item"], command("completed")["item"]]}]}}}))
                                .as_bytes(),
                        )
                        .await
                        .unwrap();
                    }
                    "account/rateLimits/read" => {
                        w.write_all(send(json!({"id": id, "result": {"rateLimits": {"planType": "pro", "primary": {"usedPercent": 25, "windowDurationMins": 300, "resetsAt": 1790200000}}}})).as_bytes()).await.unwrap();
                    }
                    "collaborationMode/list" => {
                        w.write_all(send(json!({"id": id, "result": {"data": []}})).as_bytes()).await.unwrap();
                    }
                    "skills/list" => {
                        w.write_all(send(json!({"id": id, "result": {"data": []}})).as_bytes()).await.unwrap();
                    }
                    "model/list" => {
                        w.write_all(send(json!({"id": id, "result": {"data": [{"id":"gpt-6.2-astra"}, {"id":"gpt-6.3-astra"}]}})).as_bytes()).await.unwrap();
                    }
                    "config/read" => {
                        w.write_all(send(json!({"id": id, "result": {"config": {}}})).as_bytes()).await.unwrap();
                    }
                    other => panic!("接回这一趟不该发 {other}: {line}"),
                }
            }
        });

        let (mut panel_write, panel_read) = tokio::io::duplex(1024);
        let panel_sink = Arc::clone(&sink);
        let panel = tokio::spawn(async move {
            startup_events(&panel_sink, "model_catalog", 1).await;
            let selections = startup_events(&panel_sink, "model_selected", 2).await;
            assert_eq!(selections.last().unwrap()["model"], "gpt-6.2-astra", "恢复会话不升级");
            panel_write.shutdown().await.unwrap();
        });
        let (report, reported) = recording_report();
        run_with("old", Path::new("/w"), &dir, log, server, incoming, BufReader::new(panel_read), None, no_namer(), report)
            .await
            .unwrap();
        panel.await.unwrap();
        fake.await.unwrap();

        let threads: Vec<_> = reported
            .lock()
            .unwrap()
            .iter()
            .filter(|w| matches!(w, FileWrites::Thread { .. }))
            .cloned()
            .collect();
        assert_eq!(threads, vec![FileWrites::Thread { id: "thr-old".into(), cwd: PathBuf::from("/w") }], "接回的那段报一次");
        assert!(reported.lock().unwrap().contains(&FileWrites::History {
            thread_id: "thr-old".into(), paths: vec!["/w/e.txt".into(), "/w/old.rs".into(), "/w/new.rs".into()],
        }), "resume rebuilds ownership from explicit writes, never command-time filesystem observations");

        let record: ThreadRecord =
            serde_json::from_slice(&tokio::fs::read(dir.join(THREAD_FILE)).await.unwrap()).unwrap();
        assert_eq!(record.title.as_deref(), Some("合并 track-service 到 1.20"), "记下来，下次不用再问");
        let titles: Vec<String> = sink
            .lock()
            .unwrap()
            .iter()
            .filter(|l| l.contains(r#""type":"title""#))
            .cloned()
            .collect();
        assert_eq!(titles.len(), 2, "占位一条 + 接回后那条：{titles:?}");
        assert!(titles[1].contains("合并 track-service 到 1.20"), "接回来就有名字：{titles:?}");
    }

    #[tokio::test]
    async fn new_panel_recalls_remembered_permission_mode_and_ignores_remember_false() {
        let temp = tempfile::tempdir().unwrap();
        let agents = temp.path().join("agents");
        crate::mode_memory::remember(&agents, "codex", "full-access").await;
        crate::mode_memory::remember(&agents, "codex", "read-only").await;
        crate::mode_memory::remember(&agents, "codex", "read-only").await;

        let dir = agents.join("s1");
        tokio::fs::create_dir_all(&dir).await.unwrap();
        let sink = Arc::new(std::sync::Mutex::new(Vec::<String>::new()));
        let log = EventLog::open(&dir, Sink::Buffer(Arc::clone(&sink))).await.unwrap();
        let (ours, theirs) = tokio::io::duplex(64 * 1024);
        let (their_read, their_write) = tokio::io::split(theirs);
        let (our_read, our_write) = tokio::io::split(ours);
        let (server, incoming) = AppServer::connect(our_read, our_write);

        let fake = tokio::spawn(async move {
            let mut lines = BufReader::new(their_read).lines();
            let mut w = their_write;
            let send = |v: Value| serde_json::to_string(&v).unwrap() + "\n";
            while let Ok(Some(line)) = lines.next_line().await {
                let v: Value = serde_json::from_str(&line).unwrap();
                let method = v.get("method").and_then(Value::as_str).unwrap_or("");
                let id = v.get("id").cloned();
                match method {
                    "initialize" => w.write_all(send(json!({"id": id, "result": {"userAgent": "fake"}})).as_bytes()).await.unwrap(),
                    "initialized" => {}
                    "account/rateLimits/read" => w.write_all(send(json!({"id": id, "result": {"rateLimits": null}})).as_bytes()).await.unwrap(),
                    "model/list" => w.write_all(send(json!({"id": id, "result": {"data": []}})).as_bytes()).await.unwrap(),
                    "config/read" => w.write_all(send(json!({"id": id, "result": {"config": {}}})).as_bytes()).await.unwrap(),
                    _ => {}
                }
            }
        });

        let (mut panel_write, panel_read) = tokio::io::duplex(1024);
        let panel = tokio::spawn(async move {
            panel_write
                .write_all(concat!(r#"{"type":"select_permission_mode","mode":"auto","remember":false}"#, "\n").as_bytes())
                .await
                .unwrap();
            tokio::time::sleep(std::time::Duration::from_millis(120)).await;
            panel_write.shutdown().await.unwrap();
        });
        let (report, _reported) = recording_report();
        run_with("s1", Path::new("/w"), &dir, log, server, incoming, BufReader::new(panel_read), None, no_namer(), report)
            .await
            .unwrap();
        panel.await.unwrap();
        fake.await.unwrap();

        let selected: Vec<Value> = sink
            .lock()
            .unwrap()
            .iter()
            .filter_map(|l| serde_json::from_str::<Value>(l).ok())
            .filter(|v| v["type"] == "permission_mode_selected")
            .collect();
        assert_eq!(selected.first().and_then(|v| v["mode"].as_str()), Some("read-only"), "开场应带出最常用的 read-only");
        assert_eq!(crate::mode_memory::recalled(&agents, "codex").await.as_deref(), Some("read-only"), "remember:false 不写模式记忆");
    }

    #[tokio::test]
    async fn codex_warm_cache_unlocks_before_initialize_and_preserves_startup_picks_and_prompt() {
        let temp = tempfile::tempdir().unwrap();
        let agents = temp.path().join("agents");
        tokio::fs::create_dir_all(&agents).await.unwrap();
        let cached_models = vec![
            CatalogModel {
                id: "gpt-default".into(),
                name: "Default".into(),
                description: "Default model".into(),
                efforts: vec!["low".into(), "high".into()],
                effort_notes: BTreeMap::new(),
                default_effort: Some("high".into()),
                images: true,
                is_default: true,
            },
            CatalogModel {
                id: "gpt-chosen".into(),
                name: "Chosen".into(),
                description: "Chosen model".into(),
                efforts: vec!["low".into(), "high".into()],
                effort_notes: BTreeMap::new(),
                default_effort: Some("high".into()),
                images: true,
                is_default: false,
            },
        ];
        CodexStartupCache::save(
            &agents,
            &cached_models,
            &SavedConfig { model: Some("gpt-default".into()), effort: Some("high".into()), ..SavedConfig::default() },
        )
        .await;

        crate::model_memory::remember(&agents, "codex", "gpt-default", Some("high")).await;
        let dir = agents.join("codex-warm");
        let sink = Arc::new(std::sync::Mutex::new(Vec::<String>::new()));
        let log = EventLog::open(&dir, Sink::Buffer(Arc::clone(&sink))).await.unwrap();
        let (our_read, mut their_write) = tokio::io::duplex(8192);
        let (their_read, our_write) = tokio::io::duplex(8192);
        let (server, incoming) = AppServer::connect(our_read, our_write);
        server.skill_dir.set(PathBuf::from("/fixture/texo skill")).unwrap();
        let (mut panel_write, panel_read) = tokio::io::duplex(4096);
        let cwd = temp.path().to_path_buf();
        let runtime = tokio::spawn(async move {
            run_with("warm", &cwd, &dir, log, server, incoming, BufReader::new(panel_read), None, no_namer(), no_report()).await
        });

        let mut lines = BufReader::new(their_read).lines();
        let wire = |value: Value| serde_json::to_string(&value).unwrap() + "\n";

        // Receive `initialize` request, but DO NOT reply yet.
        let init_line = tokio::time::timeout(Duration::from_secs(2), lines.next_line()).await.unwrap().unwrap().unwrap();
        let init_req: Value = serde_json::from_str(&init_line).unwrap();
        assert_eq!(init_req["method"], "initialize");

        // Warm cache unlocks panel and populates model_catalog BEFORE `initialize` finishes.
        startup_events(&sink, "configuration_applied", 1).await;
        startup_events(&sink, "model_catalog", 1).await;
        let selections = startup_events(&sink, "model_selected", 1).await;
        assert_eq!(selections[0]["model"], "gpt-default");

        // User picks model, permission mode, and sends prompt while `initialize` is still pending.
        panel_write.write_all(concat!(
            r#"{"type":"select_model","model":"gpt-chosen","effort":"low"}"#, "\n",
            r#"{"type":"select_permission_mode","mode":"read-only"}"#, "\n",
            r#"{"type":"prompt","text":"first warm"}"#, "\n"
        ).as_bytes()).await.unwrap();
        startup_events(&sink, "permission_mode_selected", 1).await;
        assert!(tokio::time::timeout(Duration::from_millis(25), lines.next_line()).await.is_err(),
            "must not send config/read or turn/start before initialize responds");

        // Now reply to `initialize` -> `config/read` -> `thread/start` -> `turn/start`.
        their_write.write_all(wire(json!({"id": init_req["id"], "result": {"userAgent": "fake"}})).as_bytes()).await.unwrap();
        let mut registered = false;
        let mut turn_started = false;
        while !turn_started {
            let line = tokio::time::timeout(Duration::from_secs(2), lines.next_line()).await.unwrap().unwrap().unwrap();
            let req: Value = serde_json::from_str(&line).unwrap();
            match req["method"].as_str().unwrap() {
                "initialized" => continue,
                "skills/extraRoots/set" => {
                    assert!(!registered);
                    assert_eq!(req["params"]["extraRoots"], json!(["/fixture/texo skill"]));
                    registered = true;
                    their_write.write_all(wire(json!({"id": req["id"], "result": {}})).as_bytes()).await.unwrap();
                }
                "config/read" => {
                    assert!(registered);
                    their_write.write_all(wire(json!({"id": req["id"], "result": {"config": {"model": "gpt-default", "model_reasoning_effort": "high"}}})).as_bytes()).await.unwrap();
                }
                "model/list" => {
                    their_write.write_all(wire(json!({"id": req["id"], "result": {"data": [
                        {"id":"gpt-default","displayName":"Default","description":"Default model","isDefault":true,"defaultReasoningEffort":"high","inputModalities":["image"],"supportedReasoningEfforts":[{"reasoningEffort":"low"},{"reasoningEffort":"high"}]},
                        {"id":"gpt-chosen","displayName":"Chosen","description":"Chosen model","isDefault":false,"defaultReasoningEffort":"high","inputModalities":["image"],"supportedReasoningEfforts":[{"reasoningEffort":"low"},{"reasoningEffort":"high"}]}
                    ]}})).as_bytes()).await.unwrap();
                }
                "account/rateLimits/read" | "collaborationMode/list" | "skills/list" => {
                    their_write.write_all(wire(json!({"id": req["id"], "result": {}})).as_bytes()).await.unwrap();
                }
                "thread/start" => {
                    assert!(registered);
                    their_write.write_all(wire(json!({"id": req["id"], "result": {
                        "thread": {"id": "thr-warm-2", "model": "gpt-chosen"},
                        "approvalPolicy": "on-request", "sandbox": {"type": "readOnly"}
                    }})).as_bytes()).await.unwrap();
                }
                "turn/start" => {
                    assert_eq!(req["params"]["model"], "gpt-chosen");
                    assert_eq!(req["params"]["effort"], "low");
                    assert_eq!(req["params"]["approvalPolicy"], "on-request");
                    assert_eq!(req["params"]["sandboxPolicy"]["type"], "readOnly");
                    assert_eq!(req["params"]["input"][0]["text"], "first warm");
                    their_write.write_all(wire(json!({"id": req["id"], "result": {"turn": {"id": "t1", "status": "inProgress"}}})).as_bytes()).await.unwrap();
                    turn_started = true;
                }
                other => panic!("unexpected request {other}"),
            }
        }
        their_write.write_all(wire(json!({"method": "turn/completed", "params": {"threadId": "thr-warm-2", "turn": {"id": "t1", "status": "completed"}}})).as_bytes()).await.unwrap();
        startup_events(&sink, "turn_completed", 1).await;
        panel_write.shutdown().await.unwrap();
        tokio::time::timeout(Duration::from_secs(2), runtime).await.unwrap().unwrap().unwrap();
    }

    #[tokio::test]
    async fn codex_closing_and_cancelling_during_deferred_initialize_leave_no_thread_or_turn() {
        let temp = tempfile::tempdir().unwrap();
        let agents = temp.path().join("agents");
        tokio::fs::create_dir_all(&agents).await.unwrap();
        let cached_models = vec![CatalogModel {
            id: "gpt-default".into(),
            name: "Default".into(),
            description: "".into(),
            efforts: vec!["high".into()],
            effort_notes: BTreeMap::new(),
            default_effort: Some("high".into()),
            images: true,
            is_default: true,
        }];
        CodexStartupCache::save(&agents, &cached_models, &SavedConfig::default()).await;

        // Part 1: closing panel before `initialize` completes leaves no codex.json.
        let dir1 = agents.join("codex-close-init");
        let sink1 = Arc::new(std::sync::Mutex::new(Vec::<String>::new()));
        let log1 = EventLog::open(&dir1, Sink::Buffer(Arc::clone(&sink1))).await.unwrap();
        let (our_read1, _their_write1) = tokio::io::duplex(8192);
        let (their_read1, our_write1) = tokio::io::duplex(8192);
        let (server1, incoming1) = AppServer::connect(our_read1, our_write1);
        let (mut pw1, pr1) = tokio::io::duplex(4096);
        let cwd1 = temp.path().to_path_buf();
        let dir1_check = dir1.clone();
        let rt1 = tokio::spawn(async move {
            run_with("c1", &cwd1, &dir1, log1, server1, incoming1, BufReader::new(pr1), None, no_namer(), no_report()).await
        });
        let mut lines1 = BufReader::new(their_read1).lines();
        let init1 = tokio::time::timeout(Duration::from_secs(2), lines1.next_line()).await.unwrap().unwrap().unwrap();
        assert_eq!(serde_json::from_str::<Value>(&init1).unwrap()["method"], "initialize");
        startup_events(&sink1, "configuration_applied", 1).await;
        pw1.shutdown().await.unwrap();
        tokio::time::timeout(Duration::from_secs(2), rt1).await.unwrap().unwrap().unwrap();
        assert!(!dir1_check.join(THREAD_FILE).exists());

        // Part 2: prompt cancelled during deferred `initialize` is never sent.
        let dir2 = agents.join("codex-cancel-init");
        let sink2 = Arc::new(std::sync::Mutex::new(Vec::<String>::new()));
        let log2 = EventLog::open(&dir2, Sink::Buffer(Arc::clone(&sink2))).await.unwrap();
        let (our_read2, mut their_write2) = tokio::io::duplex(8192);
        let (their_read2, our_write2) = tokio::io::duplex(8192);
        let (server2, incoming2) = AppServer::connect(our_read2, our_write2);
        let (mut pw2, pr2) = tokio::io::duplex(4096);
        let cwd2 = temp.path().to_path_buf();
        let rt2 = tokio::spawn(async move {
            run_with("c2", &cwd2, &dir2, log2, server2, incoming2, BufReader::new(pr2), None, no_namer(), no_report()).await
        });
        let mut lines2 = BufReader::new(their_read2).lines();
        let wire = |value: Value| serde_json::to_string(&value).unwrap() + "\n";
        let init2_line = tokio::time::timeout(Duration::from_secs(2), lines2.next_line()).await.unwrap().unwrap().unwrap();
        let init2: Value = serde_json::from_str(&init2_line).unwrap();
        startup_events(&sink2, "configuration_applied", 1).await;
        pw2.write_all(concat!(r#"{"type":"prompt","text":"cancel me"}"#, "\n", r#"{"type":"cancel"}"#, "\n").as_bytes()).await.unwrap();
        startup_events(&sink2, "turn_cancelled", 1).await;

        their_write2.write_all(wire(json!({"id": init2["id"], "result": {"userAgent": "fake"}})).as_bytes()).await.unwrap();
        let deadline = tokio::time::Instant::now() + Duration::from_millis(200);
        while let Ok(Ok(Some(line))) = tokio::time::timeout_at(deadline, lines2.next_line()).await {
            let req: Value = serde_json::from_str(&line).unwrap();
            match req["method"].as_str().unwrap() {
                "initialized" => continue,
                "config/read" => {
                    their_write2.write_all(wire(json!({"id": req["id"], "result": {"config": {"approval_policy": "on-request", "sandbox_mode": "workspace-write"}}})).as_bytes()).await.unwrap();
                }
                "model/list" => {
                    their_write2.write_all(wire(json!({"id": req["id"], "result": {"data": []}})).as_bytes()).await.unwrap();
                }
                "account/rateLimits/read" | "collaborationMode/list" | "skills/list" => {
                    their_write2.write_all(wire(json!({"id": req["id"], "result": {}})).as_bytes()).await.unwrap();
                }
                "turn/start" => panic!("cancelled prompt must never start a turn"),
                _ => {}
            }
        }
        pw2.shutdown().await.unwrap();
        tokio::time::timeout(Duration::from_secs(2), rt2).await.unwrap().unwrap().unwrap();
    }

    #[test]
    fn tool_user_input_and_permissions_and_mcp_forms_round_trip() {
        let mut s = Session::default();
        s.thread_id = Some("thr".into());
        s.turn = Some(Turn { id: Some("turn-1".into()), ..Default::default() });

        let asked = s.on_request(
            json!(21),
            "item/tool/requestUserInput",
            &json!({
                "threadId": "thr",
                "turnId": "turn-1",
                "itemId": "q1",
                "questions": [
                    {"id": "branch", "header": "Branch", "question": "用哪个分支？", "options": [{"label": "main", "description": "Default"}]},
                    {"id": "secret", "header": "Token", "question": "要测试吗？", "isOther": true, "isSecret": true}
                ]
            }),
        );
        assert_eq!(kinds(&asked), ["tool_requested", "user_input_required"]);
        let req_id = asked.events[1].fields["request_id"].as_str().unwrap().to_string();
        let answers = BTreeMap::from([("branch".to_string(), "main".to_string()), ("secret".to_string(), "yes".to_string())]);
        let resolved = s.answer_sync_input(&req_id, &answers, false).unwrap();
        assert_eq!(kinds(&resolved), ["user_input_resolved"]);
        assert_eq!(
            resolved.replies,
            vec![Reply::Result {
                id: json!(21),
                result: json!({"answers": {"branch": {"answers": ["main"]}, "secret": {"answers": ["yes"]}}}),
            }]
        );

        let perm = s.on_request(
            json!(22),
            "item/permissions/requestApproval",
            &json!({"itemId": "p1", "reason": "Write outside workspace", "permissions": {"fileSystem": {"write": ["/tmp/out"]}}}),
        );
        assert_eq!(kinds(&perm), ["tool_requested", "approval_required"]);
        let perm_id = perm.events[1].fields["approval_id"].as_str().unwrap().to_string();
        assert_eq!(perm.events[1].fields["allowed_decisions"], json!(["allow_once", "allow_session", "deny"]));
        let granted = s.approve(&perm_id, ApprovalDecision::AllowSession);
        assert_eq!(
            granted.replies,
            vec![Reply::Result {
                id: json!(22),
                result: json!({"permissions": {"fileSystem": {"write": ["/tmp/out"]}}, "scope": "session"}),
            }]
        );

        let form_req = json!({
            "threadId": "thr",
            "mode": "form",
            "serverName": "github",
            "message": "Provide auth fields",
            "requestedSchema": {
                "type": "object",
                "required": ["env"],
                "properties": {"env": {"type": "string", "title": "Environment", "enum": ["dev", "prod"]}}
            }
        });
        let form = s.on_request(json!(23), "mcpServer/elicitation/request", &form_req);
        assert_eq!(kinds(&form), ["user_input_required"]);
        let form_id = form.events[0].fields["request_id"].as_str().unwrap().to_string();
        let form_out = s.answer_sync_input(&form_id, &BTreeMap::from([("env".to_string(), "prod".to_string())]), false).unwrap();
        assert_eq!(
            form_out.replies,
            vec![Reply::Result {
                id: json!(23),
                result: json!({"action": "accept", "content": {"env": "prod"}, "_meta": null}),
            }]
        );

        let url_req = json!({"threadId": "thr", "mode": "url", "serverName": "oauth", "message": "Authorize", "url": "https://example.com/auth"});
        let url_ev = s.on_request(json!(24), "mcpServer/elicitation/request", &url_req);
        assert_eq!(kinds(&url_ev), ["user_input_required"]);
        let url_id = url_ev.events[0].fields["request_id"].as_str().unwrap().to_string();
        let url_out = s.answer_sync_input(&url_id, &BTreeMap::from([("url_confirm".to_string(), "Continue / Confirm".to_string())]), false).unwrap();
        assert_eq!(
            url_out.replies,
            vec![Reply::Result {
                id: json!(24),
                result: json!({"action": "accept", "content": {}, "_meta": null}),
            }]
        );
    }

    #[tokio::test]
    async fn steer_plan_collaboration_skills_and_compact_work_end_to_end() {
        let temp = tempfile::tempdir().unwrap();
        let dir = temp.path().join("agent");
        let sink = Arc::new(std::sync::Mutex::new(Vec::<String>::new()));
        let log = EventLog::open(&dir, Sink::Buffer(Arc::clone(&sink))).await.unwrap();
        let (ours, theirs) = tokio::io::duplex(64 * 1024);
        let (their_read, mut w) = tokio::io::split(theirs);
        let (our_read, our_write) = tokio::io::split(ours);
        let (server, incoming) = AppServer::connect(our_read, our_write);
        let recorded = Arc::new(std::sync::Mutex::new(Vec::<(String, Value)>::new()));
        let recorded_fake = Arc::clone(&recorded);
        let fake = tokio::spawn(async move {
            let mut lines = BufReader::new(their_read).lines();
            let send = |v: Value| serde_json::to_string(&v).unwrap() + "\n";
            while let Ok(Some(line)) = lines.next_line().await {
                let v: Value = serde_json::from_str(&line).unwrap();
                let method = v.get("method").and_then(Value::as_str).unwrap_or("");
                let id = v.get("id").cloned();
                match method {
                    "initialize" => w.write_all(send(json!({"id": id, "result": {"userAgent": "fake"}})).as_bytes()).await.unwrap(),
                    "initialized" => {}
                    "account/rateLimits/read" => w.write_all(send(json!({"id": id, "result": {}})).as_bytes()).await.unwrap(),
                    "config/read" => w.write_all(send(json!({"id": id, "result": {"config": {"model": "gpt-6-astra", "model_reasoning_effort": "medium"}}})).as_bytes()).await.unwrap(),
                    "model/list" => w.write_all(send(json!({"id": id, "result": {"data": []}})).as_bytes()).await.unwrap(),
                    "collaborationMode/list" => w.write_all(send(json!({"id": id, "result": {"data": [{"name": "Plan", "mode": "plan", "model": "gpt-6-astra", "reasoning_effort": "medium"}]}})).as_bytes()).await.unwrap(),
                    "skills/list" => w.write_all(send(json!({"id": id, "result": {"data": [{"cwd": "/w", "skills": [{"name": "deploy", "shortDescription": "Deploy app", "enabled": true}]}]}})).as_bytes()).await.unwrap(),
                    "thread/start" => w.write_all(send(json!({"id": id, "result": {"thread": {"id": "thr-plan", "model": "gpt-6-astra"}}})).as_bytes()).await.unwrap(),
                    "turn/start" => {
                        recorded_fake.lock().unwrap().push(("turn/start".into(), v["params"].clone()));
                        w.write_all(send(json!({"id": id, "result": {"turn": {"id": "turn-1", "status": "inProgress"}}})).as_bytes()).await.unwrap();
                        w.write_all(send(json!({"method": "turn/started", "params": {"threadId": "thr-plan", "turn": {"id": "turn-1"}}})).as_bytes()).await.unwrap();
                    }
                    "turn/steer" => {
                        recorded_fake.lock().unwrap().push(("turn/steer".into(), v["params"].clone()));
                        w.write_all(send(json!({"id": id, "result": {"turn": {"id": "turn-1"}}})).as_bytes()).await.unwrap();
                        w.write_all(send(json!({"method": "turn/completed", "params": {"threadId": "thr-plan", "turn": {"id": "turn-1", "status": "completed"}}})).as_bytes()).await.unwrap();
                    }
                    "thread/compact/start" => {
                        recorded_fake.lock().unwrap().push(("thread/compact/start".into(), v["params"].clone()));
                        w.write_all(send(json!({"id": id, "result": {}})).as_bytes()).await.unwrap();
                    }
                    other => panic!("unexpected {other}"),
                }
            }
        });
        let (mut panel_write, panel_read) = tokio::io::duplex(4096);
        let sink_panel = Arc::clone(&sink);
        let panel = tokio::spawn(async move {
            tokio::time::timeout(Duration::from_secs(5), async {
                loop {
                    let has_plan = sink_panel.lock().unwrap().iter().any(|l| l.contains("\"permission_modes\"") && l.contains("\"plan\""));
                    let has_skills = sink_panel.lock().unwrap().iter().any(|l| l.contains("\"available_commands\"") && l.contains("\"deploy\""));
                    if has_plan && has_skills { break; }
                    tokio::time::sleep(Duration::from_millis(5)).await;
                }
            }).await.expect("plan mode & skills must load");
            panel_write.write_all(b"{\"type\":\"select_permission_mode\",\"mode\":\"plan\"}\n").await.unwrap();
            panel_write.write_all(b"{\"type\":\"prompt\",\"text\":\"plan change\"}\n").await.unwrap();
            tokio::time::timeout(Duration::from_secs(5), async {
                loop {
                    if sink_panel.lock().unwrap().iter().any(|l| l.contains("\"turn_started\"")) { break; }
                    tokio::time::sleep(Duration::from_millis(5)).await;
                }
            }).await.unwrap();
            panel_write.write_all(b"{\"type\":\"steer\",\"request_id\":\"bad\",\"expected_turn_id\":\"wrong-turn\",\"text\":\"nope\"}\n").await.unwrap();
            panel_write.write_all(b"{\"type\":\"steer\",\"request_id\":\"good\",\"expected_turn_id\":\"turn-1\",\"text\":\"also check tests\"}\n").await.unwrap();
            tokio::time::timeout(Duration::from_secs(5), async {
                loop {
                    if sink_panel.lock().unwrap().iter().any(|l| l.contains("\"turn_completed\"")) { break; }
                    tokio::time::sleep(Duration::from_millis(5)).await;
                }
            }).await.unwrap();
            panel_write.write_all(b"{\"type\":\"compact\"}\n").await.unwrap();
            tokio::time::sleep(Duration::from_millis(80)).await;
            panel_write.shutdown().await.unwrap();
        });
        run_with("plan-test", temp.path(), &dir, log, server, incoming, BufReader::new(panel_read), None, no_namer(), no_report()).await.unwrap();
        panel.await.unwrap();
        fake.await.unwrap();

        let rpc = recorded.lock().unwrap();
        assert_eq!(rpc[0].0, "turn/start");
        assert_eq!(rpc[0].1["collaborationMode"]["mode"], "plan");
        assert_eq!(rpc[1].0, "turn/steer");
        assert_eq!(rpc[1].1["expectedTurnId"], "turn-1");
        assert_eq!(rpc[2].0, "thread/compact/start");
        assert_eq!(rpc[2].1["threadId"], "thr-plan");
        let events: Vec<Value> = sink.lock().unwrap().iter().filter_map(|l| serde_json::from_str(l).ok()).collect();
        assert!(events.iter().any(|e| e["type"] == "steer_rejected" && e["request_id"] == "bad"));
        assert!(!events.iter().any(|e| e["type"] == "steer_rejected" && e["request_id"] == "good"));
    }
}

fn remember_model_default() -> bool { true }
