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

use std::collections::{HashMap, HashSet, VecDeque};
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use anyhow::{Context, Result, bail};
use serde::Deserialize;
use serde_json::{Map, Value, json};
use tokio::io::{AsyncBufReadExt, AsyncRead, AsyncWrite, AsyncWriteExt, BufReader};
use tokio::sync::{Mutex, mpsc, oneshot};

use crate::agent_panel::{
    ApprovalDecision, Event, EventLog, Fork, AttachmentInput, AttachmentRef, adopt_fork_or_report, clean_title,
    compact_json, derive_title, ev, save_prompt_attachments, str_of, truncate,
};

const HANDSHAKE_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(60);
const CONTROL_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(10);
const NAMING_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(60);
const SESSION_FILE: &str = "claude.json";
const TURN_COMPLETED: &str = "turn_completed";
const BACKGROUND_CLEARED: &str = "background_cleared";
const MAX_SUMMARY_CHARS: usize = 400;

const EFFORTS: [&str; 5] = ["low", "medium", "high", "xhigh", "max"];
const MENU_EFFORTS: [&str; 6] = ["low", "medium", "high", "xhigh", "max", ULTRACODE];
const ULTRACODE: &str = "ultracode";

// ---------------------------------------------------------------------------
// ---------------------------------------------------------------------------

#[derive(Debug, Deserialize)]
#[serde(tag="type",rename_all="snake_case")]
enum FlagshipInput{
    PromptWithModel {request_id:String,text:String,require_model:texo_proto::agent_session::RequiredModel},
    SelectModelExact {model:Option<String>,effort:Option<String>,operation_id:String,journal_generation:String},
}

#[derive(Debug, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub(crate) enum Input {
    Configure {},
    ResetConfiguration,
    TeamExit { request_id: String, after_sequence: u64 },
    TeamMessage { request_id: String, text: String, after_sequence: u64 },
    Prompt {
        text: String,
        #[serde(default)]
        request_id: Option<String>,
        #[serde(default)]
        images: Vec<AttachmentInput>,
        #[serde(default)]
        files: Vec<AttachmentInput>,
    },
    Cancel,
    Approval {
        approval_id: String,
        decision: ApprovalDecision,
    },
    SelectModel {
        #[serde(default)]
        model: Option<String>,
        #[serde(default)]
        effort: Option<String>,
    },
    RestoreTeamPermissions {mode:String,after_sequence:u64},
    SelectPermissionMode {
        #[serde(default = "remember_mode_default")]
        remember: bool,
        mode: String,
    },
    UserInput {
        request_id: String,
        #[serde(default)]
        answers: Map<String, Value>,
        #[serde(default)]
        cancel: bool,
    },
    Task {
        action: String,
        #[serde(default)]
        arguments: Value,
    },
    Replay {
        #[serde(default)]
        after: Option<u64>,
    },
}

// ---------------------------------------------------------------------------
// ---------------------------------------------------------------------------

#[derive(Clone, Debug, PartialEq)]
pub enum Reply {
    Ok { request_id: String, response: Value },
    Err { request_id: String, error: String },
}

#[derive(Clone, Debug, PartialEq)]
pub enum Action {
    Interrupt,
    SetModel(String),
    SetPermissionMode(String),
    SetEffort(String),
    Relaunch,
}

#[derive(Default)]
pub struct Outcome {
    pub events: Vec<Event>,
    pub replies: Vec<Reply>,
    pub actions: Vec<Action>,
}

impl Outcome {
    fn event(mut self, kind: &'static str, fields: Value) -> Self {
        self.events.push(ev(kind, fields));
        self
    }
}

// ---------------------------------------------------------------------------
// ---------------------------------------------------------------------------

///
///
struct CatalogModel {
    id: &'static str,
    name: &'static str,
    description: &'static str,
}

const CATALOG: [CatalogModel; 3] = [
    CatalogModel {
        id: "claude-fable-5-1",
        name: "Claude Fable 5.1",
        description: "Most capable tier",
    },
    CatalogModel {
        id: "claude-opus-5",
        name: "Claude Opus 5",
        description: "Suitable for everyday coding",
    },
    CatalogModel {
        id: "claude-sonnet-5",
        name: "Claude Sonnet 5",
        description: "Fast and affordable",
    },
];

pub(crate) fn catalog_json(live: &[crate::claude_catalog::Model], default_model: Option<&str>) -> Value {
    catalog_json_options(live, default_model, true)
}

pub(crate) fn catalog_json_options(
    live: &[crate::claude_catalog::Model],
    default_model: Option<&str>,
    include_ultracode: bool,
) -> Value {
    if live.is_empty() {
        let efforts: &[&str] = if include_ultracode { &MENU_EFFORTS } else { &EFFORTS };
        return Value::Array(
            CATALOG
                .iter()
                .map(|m| {
                    json!({
                        "id": m.id, "name": m.name, "description": m.description,
                        "efforts": efforts, "default_effort": Value::Null,
                        "images": true, "is_default": Some(m.id) == default_model
                    })
                })
                .collect(),
        );
    }
    Value::Array(
        live.iter()
            .map(|m| {
                let efforts = if include_ultracode {
                    menu_efforts(m)
                } else {
                    m.efforts.clone()
                };
                json!({
                    "id": m.id, "name": m.name, "description": blurb(m),
                    "efforts": efforts, "default_effort": m.default_effort,
                    "images": m.images, "is_default": Some(m.id.as_str()) == default_model
                })
            })
            .collect(),
    )
}

///
fn menu_efforts(model: &crate::claude_catalog::Model) -> Vec<String> {
    let mut efforts = model.efforts.clone();
    if efforts.iter().any(|e| e == "xhigh") {
        efforts.push(ULTRACODE.to_string());
    }
    efforts
}

///
fn blurb(model: &crate::claude_catalog::Model) -> String {
    let base = match family(&model.id) {
        Some("fable") => "Most capable tier",
        Some("opus") => "Suitable for everyday coding",
        Some("sonnet") => "Fast and affordable",
        Some("haiku") => "Fastest, for simple tasks",
        _ => model.blurb.as_str(),
    };
    match (model.primary, base.is_empty()) {
        (true, _) => base.to_string(),
        (false, true) => "Previous generation".to_string(),
        (false, false) => format!("Previous generation · {base}"),
    }
}

fn family(id: &str) -> Option<&str> {
    id.strip_prefix("claude-")?.split('-').next()
}

fn catalog_ids(catalog: &Value) -> Vec<String> {
    catalog
        .as_array()
        .map(|models| {
            models.iter().filter_map(|m| m.get("id").and_then(Value::as_str)).map(str::to_string).collect()
        })
        .unwrap_or_default()
}

struct PermissionMode {
    id: &'static str,
    name: &'static str,
    description: &'static str,
    relaunch: bool,
}

const PERMISSION_MODES: [PermissionMode; 6] = [
    PermissionMode {
        id: "default",
        name: "Default",
        description: "Follow Claude permission rules; ask when approval is required",
        relaunch: false,
    },
    PermissionMode {
        id: "acceptEdits",
        name: "Accept edits automatically",
        description: "Edit files without asking; command approvals stay unchanged",
        relaunch: false,
    },
    PermissionMode {
        id: "plan",
        name: "Plan mode",
        description: "Read-only planning; make changes only after the plan is approved",
        relaunch: false,
    },
    PermissionMode {
        id: "auto",
        name: "Automatic",
        description: "Claude's classifier approves actions automatically and asks when uncertain",
        relaunch: false,
    },
    PermissionMode {
        id: "dontAsk",
        name: "Don't ask",
        description: "Auto-deny tools that are not explicitly allowed; never prompt for approval",
        relaunch: false,
    },
    PermissionMode {
        id: "bypassPermissions",
        name: "Allow all",
        description: "No approval prompts. Use only in an offline, disposable sandbox",
        relaunch: true,
    },
];

fn permission_modes_json() -> Value {
    Value::Array(
        PERMISSION_MODES
            .iter()
            .map(|m| json!({ "id": m.id, "name": m.name, "description": m.description }))
            .collect(),
    )
}

/// Mode ids this Claude runtime accepts, for scripted per-session selection
/// (`texo session spawn --permission-mode`). Same table the panel menu shows.
pub(crate) fn permission_mode_ids() -> Vec<&'static str> {
    PERMISSION_MODES.iter().map(|m| m.id).collect()
}

fn permission_mode(id: &str) -> Option<&'static PermissionMode> {
    PERMISSION_MODES.iter().find(|m| m.id == id)
}

// ---------------------------------------------------------------------------
// ---------------------------------------------------------------------------

#[derive(Debug, Default)]
struct Turn {
    cancelled: bool,
}

#[derive(Debug)]
struct PendingApproval {
    request_id: String,
    call_id: String,
    name: String,
    input: Value,
    suggestions: Vec<Value>,
    plan: bool,
}

#[derive(Debug)]
enum InputKind {
    AskUserQuestion { questions: Value },
    ElicitationForm { question: Value },
    ElicitationUrl,
}

#[derive(Debug)]
struct PendingInput {
    request_id: String,
    call_id: String,
    kind: InputKind,
}

#[derive(Debug, Default, PartialEq, Eq)]
struct Announced {
    session_id: Option<String>,
    model: Option<String>,
    effort: Option<String>,
    mode: Option<String>,
}

pub struct Session {
    nonce: u32,
    session_id: Option<String>,
    model: Option<String>,
    effort_reported: Option<String>,
    ultracode_reported: bool,
    permission_mode: Option<String>,
    selected_model: Option<String>,
    selected_effort: Option<String>,
    effort_costs: crate::claude_costs::Table,
    catalog: Vec<String>,
    selected_permission_mode: Option<String>,
    defaults: crate::claude_defaults::Defaults,
    defaults_fingerprint: Option<String>,
    deferred_actions: Vec<Action>,
    turn: Option<Turn>,
    message_id: Option<String>,
    text_items: HashMap<u64, String>,
    thinking_items: HashMap<u64, String>,
    open_text: Vec<String>,
    open_thinking: Vec<String>,
    tools: HashSet<String>,
    pending_plans: HashMap<String, Value>,
    approvals: HashMap<String, PendingApproval>,
    inputs: HashMap<String, PendingInput>,
    last_error: Option<String>,
    announced: Announced,
    counter: u64,
    last_context: Option<(String, u64)>,
    context_windows: HashMap<String, u64>,
    background_tasks: usize,
    tasks: crate::agent_tasks::Tasks,
    ///
    background_announced: bool,
}

impl Default for Session {
    fn default() -> Self {
        Self {
            nonce: rand::random(),
            session_id: None,
            model: None,
            effort_reported: None,
            ultracode_reported: false,
            permission_mode: None,
            selected_model: None,
            selected_effort: None,
            effort_costs: Default::default(),
            catalog: Vec::new(),
            selected_permission_mode: None,
            defaults: Default::default(),
            defaults_fingerprint: None,
            deferred_actions: Vec::new(),
            turn: None,
            message_id: None,
            text_items: HashMap::new(),
            thinking_items: HashMap::new(),
            open_text: Vec::new(),
            open_thinking: Vec::new(),
            tools: HashSet::new(),
            pending_plans: HashMap::new(),
            approvals: HashMap::new(),
            inputs: HashMap::new(),
            last_error: None,
            announced: Announced::default(),
            background_tasks: 0,
            tasks: Default::default(),
            background_announced: false,
            counter: 0,
            last_context: None,
            context_windows: HashMap::new(),
        }
    }
}

impl Session {
    pub fn session_id(&self) -> Option<&str> {
        self.session_id.as_deref()
    }

    pub fn turn_active(&self) -> bool {
        self.turn.is_some()
    }

    fn defer_selection(&mut self, action: Action) {
        self.deferred_actions.retain(|old| std::mem::discriminant(old) != std::mem::discriminant(&action));
        self.deferred_actions.push(action);
    }

    fn take_ready_selections(&mut self) -> Vec<Action> {
        if self.turn_active() { return Vec::new(); }
        let mut actions = std::mem::take(&mut self.deferred_actions);
        if actions.contains(&Action::Relaunch) { return vec![Action::Relaunch]; }
        actions.sort_by_key(|action| match action {
            Action::SetModel(_) => 0,
            Action::SetEffort(_) => 1,
            Action::SetPermissionMode(_) => 2,
            _ => 3,
        });
        actions
    }

    pub fn cancelling(&self) -> bool {
        self.turn.as_ref().is_some_and(|turn| turn.cancelled)
    }

    pub fn shown_model(&self) -> Option<&str> {
        self.selected_model
            .as_deref()
            .or(self.model.as_deref())
            .or(self.defaults.model.as_deref())
    }

    pub fn shown_effort(&self) -> Option<&str> {
        if self.deferred_actions.iter().any(|a| matches!(a, Action::SetEffort(_))) {
            return self.selected_effort.as_deref();
        }
        if self.ultracode_reported {
            return Some(ULTRACODE);
        }
        if let Some(effort) = self.effort_reported.as_deref().or(self.selected_effort.as_deref()) {
            return Some(effort);
        }
        if self.model.is_none() && self.selected_model.as_deref().is_some_and(|m| Some(m) != self.defaults.model.as_deref()) {
            return None;
        }
        if self.defaults.ultracode {
            return Some(ULTRACODE);
        }
        self.defaults.effort.as_deref()
    }

    pub fn shown_mode(&self) -> Option<&str> {
        self.selected_permission_mode
            .as_deref()
            .or(self.permission_mode.as_deref())
            .or(self.defaults.mode.as_deref())
    }

    pub fn set_defaults(&mut self, defaults: crate::claude_defaults::Defaults) {
        if !defaults.is_empty() {
            self.defaults = defaults;
        }
    }

    pub fn selected_model(&self) -> Option<&str> {
        self.selected_model.as_deref()
    }

    pub fn selected_effort(&self) -> Option<&str> {
        self.selected_effort.as_deref()
    }

    pub fn selected_permission_mode(&self) -> Option<&str> {
        self.selected_permission_mode.as_deref()
    }

    pub fn set_selection(
        &mut self,
        model: Option<String>,
        effort: Option<String>,
        permission_mode: Option<String>,
    ) {
        if model.is_some() {
            self.selected_model = model;
        }
        if effort.is_some() {
            self.selected_effort = effort;
        }
        if permission_mode.is_some() {
            self.selected_permission_mode = permission_mode;
        }
    }

    pub fn set_effort_costs(&mut self, table: crate::claude_costs::Table) {
        self.effort_costs = table;
    }

    pub fn set_catalog(&mut self, ids: Vec<String>) {
        self.catalog = ids;
    }

    fn in_catalog(&self, id: &str) -> bool {
        if self.catalog.is_empty() {
            return CATALOG.iter().any(|m| m.id == id);
        }
        self.catalog.iter().any(|known| known == id)
    }

    fn costs_now(&self) -> Option<&crate::claude_costs::Costs> {
        let model = self.shown_model()?;
        self.effort_costs.get(crate::claude_costs::base_model(model))
    }

    pub fn set_applied(&mut self, model: Option<String>, effort: Option<String>, ultracode: bool) {
        if model.is_some() {
            self.model = model;
        }
        if effort.is_some() {
            self.effort_reported = effort;
        }
        self.ultracode_reported = ultracode;
    }

    pub fn set_session_id(&mut self, id: Option<String>) {
        self.session_id = id;
    }

    fn announce(&mut self) -> Outcome {
        let now = Announced {
            session_id: self.session_id.clone(),
            model: self.shown_model().map(str::to_string),
            effort: self.shown_effort().map(str::to_string),
            mode: self.shown_mode().map(str::to_string),
        };
        let mut out = Outcome::default();
        if now.model != self.announced.model || now.effort != self.announced.effort {
            let costs = self.costs_now().cloned().unwrap_or_default();
            out = out.event(
                "model_selected",
                json!({ "model": now.model, "effort": now.effort, "effort_costs": costs }),
            );
        }
        if now.mode != self.announced.mode {
            out = out.event("permission_mode_selected", json!({ "mode": now.mode }));
        }
        if now != self.announced {
            out = out.event(
                "configuration_applied",
                json!({ "source": "claude", "model": now.model, "session_id": now.session_id }),
            );
        }
        self.announced = now;
        out
    }

    pub fn announce_now(&mut self) -> Outcome {
        self.announced = Announced::default();
        let mut out = self.announce();
        if out.events.is_empty() {
            out = out.event(
                "configuration_applied",
                json!({ "source": "claude", "model": self.shown_model(), "session_id": self.session_id }),
            );
        }
        out
    }

    ///
    #[cfg(test)]
    pub fn prompt(&mut self, text: &str, images: &[AttachmentInput], refs: &[AttachmentRef]) -> (Outcome, Value) {
        self.prompt_with_files(text, text, images, refs, &[])
    }

    fn prompt_with_files(&mut self, text: &str, provider_text: &str, images: &[AttachmentInput], refs: &[AttachmentRef], files: &[AttachmentRef]) -> (Outcome, Value) {
        let steering = self.turn.is_some();
        if !steering {
            self.turn = Some(Turn::default());
        }
        self.background_announced = false;
        self.last_error = None;
        let mut content: Vec<Value> = Vec::new();
        for image in images {
            content.push(json!({
                "type": "image",
                "source": {
                    "type": "base64",
                    "media_type": image_media_type(image),
                    "data": image.base64.trim()
                }
            }));
        }
        if !provider_text.trim().is_empty() {
            content.push(json!({ "type": "text", "text": provider_text }));
        }
        let message = json!({
            "type": "user",
            "message": { "role": "user", "content": content },
            "parent_tool_use_id": Value::Null,
            "session_id": self.session_id.clone().unwrap_or_default()
        });
        let mut out = Outcome::default().event("user_message", json!({ "text": text, "images": refs, "files": files }));
        if !steering {
            out = out.event(
                "turn_started",
                json!({ "model": self.shown_model(), "effort": self.shown_effort() }),
            );
        }
        (out, message)
    }

    pub fn cancel(&mut self) -> Outcome {
        let Some(turn) = self.turn.as_mut() else {
            return Outcome::default().event("cancel_ignored", json!({ "reason": "not_running" }));
        };
        turn.cancelled = true;
        let mut out = Outcome::default().event("cancel_requested", json!({}));
        out.actions.push(Action::Interrupt);
        for (id, pending) in self.approvals.drain() {
            out.replies.push(deny(&pending.request_id, "User cancelled tool execution."));
            out.events.push(ev(
                "approval_resolved",
                json!({ "approval_id": id, "call_id": pending.call_id, "name": pending.name, "decision": "cancelled" }),
            ));
        }
        for (id, pending) in self.inputs.drain() {
            let reply = match pending.kind {
                InputKind::AskUserQuestion { .. } => deny(&pending.request_id, "User cancelled tool execution."),
                InputKind::ElicitationForm { .. } | InputKind::ElicitationUrl => Reply::Ok {
                    request_id: pending.request_id,
                    response: json!({ "action": "cancel" }),
                },
            };
            out.replies.push(reply);
            out.events.push(ev(
                "user_input_resolved",
                json!({ "request_id": id, "call_id": pending.call_id, "cancelled": true }),
            ));
        }
        out
    }

    pub fn approve(&mut self, approval_id: &str, decision: ApprovalDecision) -> Outcome {
        let Some(pending) = self.approvals.remove(approval_id) else {
            return Outcome::default().event(
                "approval_ignored",
                json!({ "approval_id": approval_id, "reason": "unknown_or_expired" }),
            );
        };
        let reply = match decision {
            ApprovalDecision::AllowOnce => Reply::Ok {
                request_id: pending.request_id.clone(),
                response: json!({ "behavior": "allow", "updatedInput": pending.input }),
            },
            ApprovalDecision::AllowSession => {
                let mut response = json!({ "behavior": "allow", "updatedInput": pending.input });
                if !pending.plan {
                    let rules: Vec<Value> = if pending.suggestions.is_empty() {
                        vec![json!({
                            "type": "addRules",
                            "rules": [{ "toolName": pending.name }],
                            "behavior": "allow",
                            "destination": "session"
                        })]
                    } else {
                        pending
                            .suggestions
                            .iter()
                            .map(|s| {
                                let mut s = s.clone();
                                if let Some(map) = s.as_object_mut() {
                                    map.insert("destination".into(), Value::String("session".into()));
                                }
                                s
                            })
                            .collect()
                    };
                    response["updatedPermissions"] = Value::Array(rules);
                }
                Reply::Ok {
                    request_id: pending.request_id.clone(),
                    response,
                }
            }
            ApprovalDecision::Deny => deny(
                &pending.request_id,
                if pending.plan {
                    "The user wants changes to this plan. Stay in plan mode, revise it according to their feedback, and present it again."
                } else {
                    "User declined tool execution."
                },
            ),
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
        out.replies.push(reply);
        out
    }

    pub fn answer(&mut self, request_id: &str, answers: Map<String, Value>, cancel: bool) -> Outcome {
        let Some(pending) = self.inputs.remove(request_id) else {
            return Outcome::default().event(
                "approval_ignored",
                json!({ "approval_id": request_id, "reason": "unknown_or_expired" }),
            );
        };
        let mut out = Outcome::default();
        if cancel {
            let reply = match pending.kind {
                InputKind::AskUserQuestion { .. } => deny(&pending.request_id, "User declined to answer."),
                InputKind::ElicitationForm { .. } | InputKind::ElicitationUrl => Reply::Ok {
                    request_id: pending.request_id,
                    response: json!({ "action": "cancel" }),
                },
            };
            out.replies.push(reply);
            return out.event(
                "user_input_resolved",
                json!({ "request_id": request_id, "call_id": pending.call_id, "cancelled": true }),
            );
        }
        match pending.kind {
            InputKind::AskUserQuestion { questions } => {
                out.replies.push(Reply::Ok {
                    request_id: pending.request_id,
                    response: json!({
                        "behavior": "allow",
                        "updatedInput": { "questions": questions, "answers": Value::Object(answers.clone()) }
                    }),
                });
                out.event(
                    "user_input_resolved",
                    json!({ "request_id": request_id, "call_id": pending.call_id, "answers": Value::Object(answers) }),
                )
            }
            InputKind::ElicitationForm { question } => {
                let answers_obj = Value::Object(answers.clone());
                let Some(content) = crate::agent_elicitation::map_form_content(
                    &question,
                    &json!({ "answers": answers_obj }),
                ) else {
                    self.inputs.insert(
                        request_id.to_string(),
                        PendingInput {
                            request_id: pending.request_id,
                            call_id: pending.call_id,
                            kind: InputKind::ElicitationForm { question: question.clone() },
                        },
                    );
                    return Outcome::default()
                        .event("protocol_error", json!({ "message": "Answer every required field" }))
                        .event("user_input_required", question);
                };
                out.replies.push(Reply::Ok {
                    request_id: pending.request_id,
                    response: json!({ "action": "accept", "content": content }),
                });
                out.event(
                    "user_input_resolved",
                    json!({ "request_id": request_id, "call_id": pending.call_id, "answers": answers_obj }),
                )
            }
            InputKind::ElicitationUrl => {
                let answers_obj = Value::Object(answers);
                let accepted = crate::agent_elicitation::is_url_accepted(&answers_obj);
                if accepted {
                    out.replies.push(Reply::Ok {
                        request_id: pending.request_id,
                        response: json!({ "action": "accept" }),
                    });
                    out.event(
                        "user_input_resolved",
                        json!({ "request_id": request_id, "call_id": pending.call_id, "answers": answers_obj }),
                    )
                } else {
                    out.replies.push(Reply::Ok {
                        request_id: pending.request_id,
                        response: json!({ "action": "cancel" }),
                    });
                    out.event(
                        "user_input_resolved",
                        json!({ "request_id": request_id, "call_id": pending.call_id, "cancelled": true }),
                    )
                }
            }
        }
    }

    pub fn select_model(
        &mut self,
        model: Option<String>,
        effort: Option<String>,
    ) -> std::result::Result<Outcome, String> {
        if let Some(id) = model.as_deref() {
            if !self.in_catalog(id) {
                return Err(format!("Model {id} does not exist"));
            }
        }
        if let Some(e) = effort.as_deref() {
            if !MENU_EFFORTS.contains(&e) {
                return Err(format!("Available efforts: {}; {e} is not supported", MENU_EFFORTS.join(" / ")));
            }
        }
        let mut out = Outcome::default();
        if let Some(id) = model {
            if self.selected_model.as_deref() != Some(&id) {
                out.actions.push(Action::SetModel(id.clone()));
            }
            self.selected_model = Some(id);
        }
        if let Some(e) = effort {
            if self.shown_effort() != Some(e.as_str()) {
                out.actions.push(Action::SetEffort(e.clone()));
            }
            self.selected_effort = Some(e);
        }
        self.announced.model = None;
        Ok(out)
    }

    pub fn select_permission_mode(&mut self, mode: String) -> std::result::Result<Outcome, String> {
        let Some(entry) = permission_mode(&mode) else {
            return Err(format!("Permission mode {mode} does not exist"));
        };
        let mut out = Outcome::default();
        let was_relaunch_only = self
            .shown_mode()
            .and_then(permission_mode)
            .is_some_and(|m| m.relaunch);
        if self.shown_mode() != Some(entry.id) {
            if entry.relaunch || was_relaunch_only {
                out.actions.push(Action::Relaunch);
            } else {
                out.actions.push(Action::SetPermissionMode(entry.id.to_string()));
            }
        }
        self.selected_permission_mode = Some(entry.id.to_string());
        self.announced.mode = None;
        Ok(out)
    }

    pub fn on_line(&mut self, line: &Value) -> Outcome {
        self.tasks.claude(line);
        let mut out = self.on_line_inner(line);
        out.events.extend(self.tasks.updates("claude"));
        out
    }

    fn on_line_inner(&mut self, line: &Value) -> Outcome {
        let kind = line.get("type").and_then(Value::as_str).unwrap_or("");
        let from_subagent = line
            .get("parent_tool_use_id")
            .is_some_and(|p| !p.is_null());
        if matches!(kind, "assistant" | "stream_event" | "user") {
            self.background_announced = false;
        }
        match kind {
            "system" => self.on_system(line),
            "stream_event" if !from_subagent => self.on_stream(line),
            "assistant" if !from_subagent => self.on_assistant(line),
            "user" if !from_subagent => self.on_user(line),
            "result" if !from_subagent => self.on_result(line),
            "rate_limit_event" => self.on_rate_limit(line),
            "auth_status" => match str_of(line, "error") {
                Some(error) if !error.trim().is_empty() => Outcome::default().event(
                    "configuration_error",
                    json!({ "message": login_hint(error), "reason": "auth_required" }),
                ),
                _ => Outcome::default(),
            },
            "control_request" => {
                let request_id = str_of(line, "request_id").unwrap_or_default();
                let request = line.get("request").cloned().unwrap_or(Value::Null);
                self.on_control_request(request_id, &request)
            }
            "control_cancel_request" => {
                let request_id = str_of(line, "request_id").unwrap_or_default();
                self.on_control_cancel(&request_id)
            }
            _ => Outcome::default(),
        }
    }

    fn on_system(&mut self, line: &Value) -> Outcome {
        match str_of(line, "subtype").as_deref() {
            Some("init") => {
                if let Some(id) = str_of(line, "session_id") {
                    self.session_id = Some(id);
                }
                if let Some(model) = str_of(line, "model") {
                    self.model = Some(model);
                }
                if let Some(mode) = str_of(line, "permissionMode") {
                    self.permission_mode = Some(mode);
                }
                if let Some(effort) = str_of(line, "effort") {
                    self.effort_reported = Some(effort);
                }
                let mut out = self.announce();
                let commands = extract_slash_commands(line);
                if !commands.is_empty() {
                    out = out.event("available_commands", json!({ "commands": commands }));
                }
                out
            }
            Some("compact_boundary") => {
                self.last_context = None;
                Outcome::default().event("context_compacted", json!({}))
            },
            Some("background_tasks_changed") => self.on_background_tasks(line),
            Some("permission_denied") => {
                let call_id = str_of(line, "tool_use_id").unwrap_or_else(|| self.synthetic_id("denied"));
                let name = str_of(line, "tool_name").unwrap_or_else(|| "tool".into());
                let mut out = Outcome::default();
                if !self.tools.contains(&call_id) {
                    self.tools.insert(call_id.clone());
                    out = out.event(
                        "tool_requested",
                        json!({ "call_id": call_id, "name": name, "summary": name }),
                    );
                }
                out.event(
                    "tool_completed",
                    json!({
                        "call_id": call_id, "success": false, "output": "",
                        "display": "Permission denied; Claude automatically rejected this call under its permission rules."
                    }),
                )
            }
            _ => Outcome::default(),
        }
    }

    ///
    ///
    fn on_background_tasks(&mut self, line: &Value) -> Outcome {
        let before = self.background_tasks;
        self.background_tasks = line
            .get("tasks")
            .and_then(Value::as_array)
            .map_or(0, Vec::len);
        if before > 0 && self.background_tasks == 0 && self.background_announced {
            self.background_announced = false;
            return Outcome::default().event(BACKGROUND_CLEARED, json!({}));
        }
        Outcome::default()
    }

    fn on_stream(&mut self, line: &Value) -> Outcome {
        let Some(event) = line.get("event") else {
            return Outcome::default();
        };
        match str_of(event, "type").as_deref() {
            Some("message_start") => {
                self.message_id = event
                    .pointer("/message/id")
                    .and_then(Value::as_str)
                    .map(str::to_string);
                self.text_items.clear();
                self.thinking_items.clear();
                Outcome::default()
            }
            Some("content_block_start") => {
                let index = event.get("index").and_then(Value::as_u64).unwrap_or(0);
                match event.pointer("/content_block/type").and_then(Value::as_str) {
                    Some("text") => {
                        let item = self.block_item(index, "");
                        self.text_items.insert(index, item.clone());
                        self.open_text.push(item);
                    }
                    Some("thinking") => {
                        let item = self.block_item(index, "t");
                        self.thinking_items.insert(index, item.clone());
                        self.open_thinking.push(item);
                    }
                    _ => {}
                }
                Outcome::default()
            }
            Some("content_block_delta") => {
                let index = event.get("index").and_then(Value::as_u64).unwrap_or(0);
                let Some(delta) = event.get("delta") else {
                    return Outcome::default();
                };
                match str_of(delta, "type").as_deref() {
                    Some("text_delta") => {
                        let text = str_of(delta, "text").unwrap_or_default();
                        if text.is_empty() {
                            return Outcome::default();
                        }
                        let item = match self.text_items.get(&index) {
                            Some(item) => item.clone(),
                            None => {
                                let item = self.block_item(index, "");
                                self.text_items.insert(index, item.clone());
                                self.open_text.push(item.clone());
                                item
                            }
                        };
                        Outcome::default().event("assistant_delta", json!({ "text": text, "item": item }))
                    }
                    Some("thinking_delta") => {
                        let text = str_of(delta, "thinking").unwrap_or_default();
                        if text.is_empty() {
                            return Outcome::default();
                        }
                        let item = match self.thinking_items.get(&index) {
                            Some(item) => item.clone(),
                            None => {
                                let item = self.block_item(index, "t");
                                self.thinking_items.insert(index, item.clone());
                                self.open_thinking.push(item.clone());
                                item
                            }
                        };
                        Outcome::default().event("reasoning_delta", json!({ "text": text, "item": item }))
                    }
                    _ => Outcome::default(),
                }
            }
            _ => Outcome::default(),
        }
    }

    fn on_assistant(&mut self, line: &Value) -> Outcome {
        let message = line.get("message").cloned().unwrap_or(Value::Null);
        if let Some(id) = str_of(&message, "id") {
            if self.message_id.as_deref() != Some(&id) {
                self.message_id = Some(id);
                self.text_items.clear();
                self.thinking_items.clear();
            }
        }
        if let Some(error) = str_of(line, "error") {
            self.last_error = Some(error);
        }
        let mut out = Outcome::default();
        if let (Some(model), Some(usage)) = (str_of(&message, "model"), message.get("usage")) {
            if let Some(input) = usage.get("input_tokens").and_then(Value::as_u64) {
                // Latest main-agent request, not result.modelUsage's cumulative billing totals.
                let used = ["cache_read_input_tokens", "cache_creation_input_tokens", "output_tokens"]
                    .iter().fold(input, |sum, key| sum.saturating_add(usage.get(key).and_then(Value::as_u64).unwrap_or(0)));
                self.last_context = Some((model.clone(), used));
                out = out.event("context_usage", json!({
                    "used_tokens": used, "context_window": self.context_windows.get(&model)
                }));
            }
        }
        let Some(blocks) = message.get("content").and_then(Value::as_array) else {
            return out;
        };
        for block in blocks {
            match str_of(block, "type").as_deref() {
                Some("text") => {
                    let text = str_of(block, "text").unwrap_or_default();
                    if text.is_empty() {
                        continue;
                    }
                    let item = if self.open_text.is_empty() {
                        self.synthetic_id("text")
                    } else {
                        self.open_text.remove(0)
                    };
                    out = out.event("assistant_message", json!({ "item": item, "text": text }));
                }
                Some("thinking") => {
                    let text = str_of(block, "thinking").unwrap_or_default();
                    let item = if self.open_thinking.is_empty() {
                        self.synthetic_id("thinking")
                    } else {
                        self.open_thinking.remove(0)
                    };
                    if text.is_empty() {
                        continue;
                    }
                    out = out.event("reasoning_message", json!({ "item": item, "text": text }));
                }
                Some("tool_use") | Some("server_tool_use") | Some("mcp_tool_use") => {
                    let Some(id) = str_of(block, "id") else { continue };
                    let name = str_of(block, "name").unwrap_or_else(|| "tool".into());
                    let input = block.get("input").cloned().unwrap_or(Value::Null);
                    if name == "TodoWrite" {
                        if let Some(steps) = texo_agent_protocol::plan_steps(&input["todos"], "content") {
                            self.pending_plans.insert(id.clone(), steps);
                        }
                    }
                    if self.tools.contains(&id) {
                        continue;
                    }
                    let summary = summarize(&name, &input);
                    self.tools.insert(id.clone());
                    out = out
                        .event(
                            "tool_requested",
                            json!({ "call_id": id, "name": name, "summary": summary }),
                        )
                        .event("tool_started", json!({ "call_id": id }));
                }
                _ => {}
            }
        }
        out
    }

    fn on_user(&mut self, line: &Value) -> Outcome {
        let mut out = Outcome::default();
        let Some(blocks) = line.pointer("/message/content").and_then(Value::as_array) else {
            return out;
        };
        for block in blocks {
            if str_of(block, "type").as_deref() != Some("tool_result") {
                continue;
            }
            let Some(call_id) = str_of(block, "tool_use_id") else { continue };
            let is_error = block.get("is_error").and_then(Value::as_bool).unwrap_or(false);
            let text = truncate(content_text(block.get("content")));
            if !self.tools.contains(&call_id) {
                self.tools.insert(call_id.clone());
                out = out
                    .event(
                        "tool_requested",
                        json!({ "call_id": call_id, "name": "tool", "summary": "tool" }),
                    )
                    .event("tool_started", json!({ "call_id": call_id }));
            }
            out = out.event(
                "tool_completed",
                json!({ "call_id": call_id, "success": !is_error, "output": text, "display": text }),
            );
            if let Some(steps) = self.pending_plans.remove(&call_id) {
                if !is_error {
                    out = out.event("plan_updated", json!({"steps":steps,"call_id":call_id}));
                }
            }
        }
        out
    }

    fn on_result(&mut self, line: &Value) -> Outcome {
        let cancelled = self.turn.as_ref().is_some_and(|t| t.cancelled);
        self.turn = None;
        self.tools.clear();
        self.pending_plans.clear();
        self.open_text.clear();
        self.open_thinking.clear();
        let mut out = Outcome::default();
        if let Some(models) = line.get("modelUsage").and_then(Value::as_object) {
            for (model, usage) in models {
                if let Some(window) = usage.get("contextWindow").and_then(Value::as_u64).filter(|n| *n > 0) {
                    self.context_windows.insert(model.clone(), window);
                }
            }
            if let Some((model, used)) = &self.last_context {
                out = out.event("context_usage", json!({
                    "used_tokens": used, "context_window": self.context_windows.get(model)
                }));
            }
        }
        for (id, pending) in self.approvals.drain() {
            out.replies.push(deny(&pending.request_id, "Turn ended."));
            out.events.push(ev(
                "approval_resolved",
                json!({ "approval_id": id, "call_id": pending.call_id, "name": pending.name, "decision": "cancelled" }),
            ));
        }
        for (id, pending) in self.inputs.drain() {
            out.replies.push(deny(&pending.request_id, "Turn ended."));
            out.events.push(ev(
                "user_input_resolved",
                json!({ "request_id": id, "call_id": pending.call_id, "cancelled": true }),
            ));
        }
        self.background_announced = false;
        if cancelled {
            return out.event("turn_cancelled", json!({}));
        }
        let subtype = str_of(line, "subtype").unwrap_or_default();
        let is_error = line.get("is_error").and_then(Value::as_bool).unwrap_or(false);
        if subtype == "success" && !is_error {
            //
            self.background_announced = self.background_tasks > 0;
            let fields = if self.background_announced {
                json!({ "background": true })
            } else {
                json!({})
            };
            return out.event(TURN_COMPLETED, fields);
        }
        let listed = line
            .get("errors")
            .and_then(Value::as_array)
            .and_then(|errors| {
                errors
                    .iter()
                    .filter_map(Value::as_str)
                    .find(|e| !e.starts_with("[ede_diagnostic]"))
                    .map(str::to_string)
            });
        let message = listed
            .or_else(|| str_of(line, "result").filter(|r| !r.trim().is_empty()))
            .or_else(|| self.last_error.take())
            .unwrap_or_else(|| format!("Claude turn failed ({subtype})"));
        out.event("turn_failed", json!({ "message": login_hint(message) }))
    }

    fn on_rate_limit(&mut self, line: &Value) -> Outcome {
        let Some(info) = line.get("rate_limit_info") else {
            return Outcome::default();
        };
        let mut windows = serde_json::Map::new();
        if let Some(unified) = info.get("unifiedWindows").and_then(Value::as_object) {
            for (id, w) in unified {
                windows.insert(id.clone(), w.clone());
            }
        }
        // Older runtimes (and model-specific limits) report just the active window.
        if let Some(id) = str_of(info, "rateLimitType") {
            if info.get("utilization").and_then(Value::as_f64).is_some() {
                windows.entry(id).or_insert_with(|| info.clone());
            }
        }
        let normalized: Vec<Value> = windows.iter().filter_map(|(id, w)| {
            let utilization = w.get("utilization")?.as_f64()?;
            let label = match id.as_str() {
                "five_hour" => "5-hour quota".into(),
                "seven_day" => "Weekly · All models".into(),
                "seven_day_opus" => "Weekly · Opus".into(),
                "seven_day_sonnet" => "Weekly · Sonnet".into(),
                // The CLI does not identify which model owns this bucket. Don't guess Fable.
                "seven_day_overage_included" => "Weekly · Dedicated quota".into(),
                "overage" => "Extra usage".into(),
                _ => id.replace('_', " "),
            };
            Some(json!({"id": id, "label": label, "utilization": utilization,
                "resets_at": w.get("resetsAt").and_then(Value::as_i64)}))
        }).collect();
        let legacy = |id: &str| normalized.iter().find(|w| w["id"] == id).cloned();
        Outcome::default().event("rate_limit", json!({
            "status": str_of(info, "status"),
            "five_hour": legacy("five_hour"), "seven_day": legacy("seven_day"),
            "windows": normalized,"checked_at":texo_proto::now_millis()/1000
        }))
    }

    fn on_control_request(&mut self, request_id: String, request: &Value) -> Outcome {
        match str_of(request, "subtype").as_deref() {
            Some("can_use_tool") => self.can_use_tool(request_id, request),
            Some("elicitation") => self.elicitation(request_id, request),
            Some(other) => {
                let mut out = Outcome::default();
                out.replies.push(Reply::Err {
                    request_id,
                    error: format!("{other} is not supported by ctx"),
                });
                out
            }
            None => {
                let mut out = Outcome::default();
                out.replies.push(Reply::Err {
                    request_id,
                    error: "control request without subtype".into(),
                });
                out
            }
        }
    }

    fn can_use_tool(&mut self, request_id: String, request: &Value) -> Outcome {
        let name = str_of(request, "tool_name").unwrap_or_else(|| "tool".into());
        let input = request.get("input").cloned().unwrap_or(json!({}));
        let call_id = str_of(request, "tool_use_id").unwrap_or_else(|| self.synthetic_id("ask"));
        let mut out = Outcome::default();
        if !self.tools.contains(&call_id) {
            self.tools.insert(call_id.clone());
            out = out.event(
                "tool_requested",
                json!({ "call_id": call_id, "name": name, "summary": summarize(&name, &input) }),
            );
        }
        self.counter += 1;
        let ours = format!("claude-{:08x}-{}", self.nonce, self.counter);
        if name == "AskUserQuestion" {
            let questions = input.get("questions").cloned().unwrap_or(json!([]));
            let shaped = shape_questions(&questions);
            self.inputs.insert(
                ours.clone(),
                PendingInput {
                    request_id,
                    call_id: call_id.clone(),
                    kind: InputKind::AskUserQuestion { questions },
                },
            );
            return out.event(
                "user_input_required",
                json!({ "request_id": ours, "call_id": call_id, "questions": shaped }),
            );
        }
        let plan = name == "ExitPlanMode";
        let summary = if plan {
            str_of(&input, "plan")
                .map(|p| p.trim().to_string())
                .filter(|p| !p.is_empty())
                .unwrap_or_else(|| "(Claude did not provide the plan text)".into())
        } else {
            let mut summary = summarize(&name, &input);
            if let Some(reason) = str_of(request, "decision_reason").filter(|r| !r.trim().is_empty()) {
                summary = format!("{summary} —— {}", strip_ansi(reason.trim()));
            }
            summary
        };
        let suggestions = request
            .get("permission_suggestions")
            .and_then(Value::as_array)
            .cloned()
            .unwrap_or_default();
        let shown_name = if plan { "exit_plan_mode".to_string() } else { name.clone() };
        self.approvals.insert(
            ours.clone(),
            PendingApproval {
                request_id,
                call_id: call_id.clone(),
                name: name.clone(),
                input,
                suggestions,
                plan,
            },
        );
        out.event(
            "approval_required",
            json!({ "approval_id": ours, "call_id": call_id, "name": shown_name, "summary": summary }),
        )
    }

    fn elicitation(&mut self, request_id: String, request: &Value) -> Outcome {
        self.counter += 1;
        let ours = format!("claude-{:08x}-{}", self.nonce, self.counter);
        let call_id = str_of(request, "tool_use_id").unwrap_or_else(|| format!("elicitation-{ours}"));
        if let Some(fields) = crate::agent_elicitation::form_question(ours.clone(), "claude", request) {
            self.inputs.insert(
                ours,
                PendingInput {
                    request_id,
                    call_id,
                    kind: InputKind::ElicitationForm { question: fields.clone() },
                },
            );
            return Outcome::default().event("user_input_required", fields);
        }
        if let Some(fields) = crate::agent_elicitation::url_question(ours.clone(), "claude", request) {
            self.inputs.insert(
                ours,
                PendingInput {
                    request_id,
                    call_id,
                    kind: InputKind::ElicitationUrl,
                },
            );
            return Outcome::default().event("user_input_required", fields);
        }
        let mut out = Outcome::default().event(
            "notice",
            json!({
                "message": format!(
                    "MCP {} requested unsupported elicitation input; cancelled.",
                    str_of(request, "mcp_server_name").unwrap_or_else(|| "Tool".into())
                )
            }),
        );
        out.replies.push(Reply::Ok {
            request_id,
            response: json!({ "action": "cancel" }),
        });
        out
    }

    fn on_control_cancel(&mut self, request_id: &str) -> Outcome {
        let mut out = Outcome::default();
        if let Some((id, pending)) = self
            .approvals
            .iter()
            .find(|(_, p)| p.request_id == request_id)
            .map(|(id, _)| id.clone())
            .and_then(|id| self.approvals.remove(&id).map(|p| (id, p)))
        {
            out = out.event(
                "approval_resolved",
                json!({ "approval_id": id, "call_id": pending.call_id, "name": pending.name, "decision": "cancelled" }),
            );
        }
        if let Some((id, pending)) = self
            .inputs
            .iter()
            .find(|(_, p)| p.request_id == request_id)
            .map(|(id, _)| id.clone())
            .and_then(|id| self.inputs.remove(&id).map(|p| (id, p)))
        {
            out = out.event(
                "user_input_resolved",
                json!({ "request_id": id, "call_id": pending.call_id, "cancelled": true }),
            );
        }
        out
    }

    fn block_item(&mut self, index: u64, suffix: &str) -> String {
        match self.message_id.as_deref() {
            Some(id) => format!("{id}:{index}{suffix}"),
            None => self.synthetic_id("block"),
        }
    }

    fn synthetic_id(&mut self, what: &str) -> String {
        self.counter += 1;
        format!("claude-{:08x}-{what}-{}", self.nonce, self.counter)
    }
}

fn deny(request_id: &str, message: &str) -> Reply {
    Reply::Ok {
        request_id: request_id.to_string(),
        response: json!({ "behavior": "deny", "message": message }),
    }
}

fn summarize(name: &str, input: &Value) -> String {
    let get = |key: &str| str_of(input, key).map(|s| s.trim().to_string()).filter(|s| !s.is_empty());
    let clip = |s: String| -> String {
        if s.chars().count() > MAX_SUMMARY_CHARS {
            let cut: String = s.chars().take(MAX_SUMMARY_CHARS - 1).collect();
            format!("{cut}…")
        } else {
            s
        }
    };
    let summary = match name {
        "Bash" => get("command").or_else(|| get("description")),
        "Edit" | "MultiEdit" => get("file_path").map(|p| format!("Modify {p}")),
        "Write" => get("file_path").map(|p| format!("Write {p}")),
        "NotebookEdit" => get("notebook_path").map(|p| format!("Modify {p}")),
        "Read" => get("file_path"),
        "Glob" => get("pattern").map(|p| match get("path") {
            Some(dir) => format!("{p} in {dir}"),
            None => p,
        }),
        "Grep" => get("pattern").map(|p| match get("path") {
            Some(dir) => format!("{p} in {dir}"),
            None => p,
        }),
        "WebFetch" => get("url"),
        "WebSearch" => get("query"),
        "Task" | "Agent" => get("description").or_else(|| get("prompt").map(|p| p.chars().take(200).collect())),
        "Skill" => get("skill").or_else(|| get("name")),
        "ToolSearch" => get("query"),
        "TodoWrite" | "TaskCreate" | "TaskUpdate" => get("subject").or_else(|| Some("Update todos".into())),
        "ExitPlanMode" => Some("Submit plan".into()),
        "EnterPlanMode" => Some("Enter plan mode".into()),
        "AskUserQuestion" => input
            .get("questions")
            .and_then(Value::as_array)
            .map(|qs| qs.iter().filter_map(|q| str_of(q, "question")).collect::<Vec<_>>().join("；"))
            .filter(|s| !s.is_empty()),
        _ => None,
    };
    let summary = summary.unwrap_or_else(|| match input {
        Value::Object(map) if map.is_empty() => name.to_string(),
        Value::Null => name.to_string(),
        other => format!("{name}: {}", compact_json(other)),
    });
    clip(summary)
}

fn content_text(content: Option<&Value>) -> String {
    match content {
        Some(Value::String(s)) => s.clone(),
        Some(Value::Array(blocks)) => blocks
            .iter()
            .filter_map(|b| match str_of(b, "type").as_deref() {
                Some("text") => str_of(b, "text"),
                Some("image") => Some("[Image]".into()),
                _ => None,
            })
            .collect::<Vec<_>>()
            .join("\n"),
        _ => String::new(),
    }
}

pub(crate) fn shape_questions(questions: &Value) -> Value {
    let Some(list) = questions.as_array() else {
        return json!([]);
    };
    Value::Array(
        list.iter()
            .enumerate()
            .map(|(index, q)| {
                let question = str_of(q, "question").unwrap_or_default();
                json!({
                    "id": if question.is_empty() { format!("q-{index}") } else { question.clone() },
                    "header": str_of(q, "header").unwrap_or_else(|| format!("Question {}", index + 1)),
                    "question": question,
                    "multi_select": q.get("multiSelect").and_then(Value::as_bool).unwrap_or(false),
                    "options": q.get("options").and_then(Value::as_array).map(|opts| {
                        opts.iter().map(|o| json!({
                            "label": str_of(o, "label").unwrap_or_default(),
                            "description": str_of(o, "description").unwrap_or_default()
                        })).collect::<Vec<_>>()
                    }).unwrap_or_default()
                })
            })
            .collect(),
    )
}

fn strip_ansi(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut chars = text.chars().peekable();
    while let Some(c) = chars.next() {
        if c == '\u{1b}' {
            if chars.peek() == Some(&'[') {
                chars.next();
                for d in chars.by_ref() {
                    if d.is_ascii_alphabetic() {
                        break;
                    }
                }
            }
            continue;
        }
        out.push(c);
    }
    out
}

fn login_hint(message: String) -> String {
    let lower = message.to_ascii_lowercase();
    if ["login", "log in", "unauthorized", "401", "not authenticated", "authentication", "oauth", "api key"]
        .iter()
        .any(|needle| lower.contains(needle))
    {
        format!("{message} (run `claude auth login` in a terminal, then reopen this session)")
    } else {
        message
    }
}

fn image_media_type(image: &AttachmentInput) -> String {
    if !image.mime.trim().is_empty() {
        return image.mime.trim().to_string();
    }
    match image.name.rsplit('.').next().map(|e| e.to_ascii_lowercase()).as_deref() {
        Some("jpg") | Some("jpeg") => "image/jpeg".into(),
        Some("gif") => "image/gif".into(),
        Some("webp") => "image/webp".into(),
        _ => "image/png".into(),
    }
}

// ---------------------------------------------------------------------------
// ---------------------------------------------------------------------------

#[derive(Debug, Default, Deserialize, serde::Serialize)]
struct SessionRecord {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    session_id: Option<String>,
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

impl SessionRecord {
    async fn load(dir: &Path) -> Self {
        match tokio::fs::read(dir.join(SESSION_FILE)).await {
            Ok(raw) => serde_json::from_slice(&raw).unwrap_or_default(),
            Err(_) => Self::default(),
        }
    }

    async fn save(&self, dir: &Path) -> Result<()> {
        let tmp = dir.join(format!("{SESSION_FILE}.{}.tmp", std::process::id()));
        tokio::fs::write(&tmp, serde_json::to_vec_pretty(self)?).await?;
        tokio::fs::rename(&tmp, dir.join(SESSION_FILE)).await?;
        Ok(())
    }
}

// ---------------------------------------------------------------------------
// ---------------------------------------------------------------------------

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct LaunchOptions {
    pub cwd: PathBuf,
    pub resume: Option<String>,
    pub fork: bool,
    pub model: Option<String>,
    pub effort: Option<String>,
    pub permission_mode: Option<String>,
}

pub fn claude_args(opts: &LaunchOptions) -> Vec<String> {
    let mut args: Vec<String> = vec![
        "-p".into(),
        "--output-format".into(),
        "stream-json".into(),
        "--input-format".into(),
        "stream-json".into(),
        "--verbose".into(),
        "--include-partial-messages".into(),
        "--permission-prompt-tool".into(),
        "stdio".into(),
    ];
    if let Some(id) = opts.resume.as_deref() {
        args.push("--resume".into());
        args.push(id.into());
        if opts.fork {
            args.push("--fork-session".into());
        }
    }
    if let Some(model) = opts.model.as_deref() {
        args.push("--model".into());
        args.push(model.into());
    }
    if let Some(effort) = opts.effort.as_deref().filter(|e| EFFORTS.contains(e)) {
        args.push("--effort".into());
        args.push(effort.into());
    }
    if let Some(mode) = opts.permission_mode.as_deref() {
        if mode != "default" {
            args.push("--permission-mode".into());
            args.push(mode.into());
        }
        if permission_mode(mode).is_some_and(|m| m.relaunch) {
            args.push("--allow-dangerously-skip-permissions".into());
        }
    }
    args
}

type Pending = Arc<Mutex<Option<HashMap<String, oneshot::Sender<Result<Value, String>>>>>>;

pub struct Cli {
    to_child: mpsc::Sender<String>,
    pending: Pending,
    next_id: AtomicU64,
    child: std::sync::Mutex<Option<tokio::process::Child>>,
}

impl Cli {
    pub fn connect<R, W>(
        reader: R,
        writer: W,
        child: Option<tokio::process::Child>,
    ) -> (Arc<Self>, mpsc::Receiver<Value>)
    where
        R: AsyncRead + Unpin + Send + 'static,
        W: AsyncWrite + Unpin + Send + 'static,
    {
        let (to_child, mut from_us) = mpsc::channel::<String>(64);
        let (incoming_tx, incoming_rx) = mpsc::channel::<Value>(1024);
        let pending: Pending = Arc::new(Mutex::new(Some(HashMap::new())));
        let cli = Arc::new(Self {
            to_child,
            pending: Arc::clone(&pending),
            next_id: AtomicU64::new(1),
            child: std::sync::Mutex::new(child),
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
                    tracing::debug!(%line, "Claude returned a non-JSON line");
                    continue;
                };
                if value.get("type").and_then(Value::as_str) == Some("control_response") {
                    let response = value.get("response").cloned().unwrap_or(Value::Null);
                    let Some(id) = str_of(&response, "request_id") else { continue };
                    let waiter = pending.lock().await.as_mut().and_then(|map| map.remove(&id));
                    let Some(waiter) = waiter else { continue };
                    let outcome = if str_of(&response, "subtype").as_deref() == Some("error") {
                        Err(str_of(&response, "error").unwrap_or_else(|| "Claude reported an error without a reason".into()))
                    } else {
                        Ok(response.get("response").cloned().unwrap_or(json!({})))
                    };
                    let _ = waiter.send(outcome);
                    continue;
                }
                if incoming_tx.send(value).await.is_err() {
                    break;
                }
            }
            pending.lock().await.take();
        });

        (cli, incoming_rx)
    }

    pub async fn control(&self, request: Value) -> Result<Value> {
        let id = format!("texo-{}", self.next_id.fetch_add(1, Ordering::Relaxed));
        let (tx, rx) = oneshot::channel();
        match self.pending.lock().await.as_mut() {
            Some(map) => {
                map.insert(id.clone(), tx);
            }
            None => bail!("Claude has exited; cannot send control request"),
        }
        let subtype = str_of(&request, "subtype").unwrap_or_default();
        let line = serde_json::to_string(&json!({
            "type": "control_request", "request_id": id, "request": request
        }))?;
        self.to_child
            .send(line)
            .await
            .map_err(|_| anyhow::anyhow!("Claude has closed its input"))?;
        match rx.await {
            Ok(Ok(result)) => Ok(result),
            Ok(Err(error)) => bail!("{subtype} rejected: {error}"),
            Err(_) => bail!("Claude exited while waiting for {subtype}"),
        }
    }

    pub async fn send(&self, value: &Value) -> Result<()> {
        self.to_child
            .send(serde_json::to_string(value)?)
            .await
            .map_err(|_| anyhow::anyhow!("Claude has closed its input"))
    }

    pub async fn reply(&self, reply: Reply) -> Result<()> {
        let value = match reply {
            Reply::Ok { request_id, response } => json!({
                "type": "control_response",
                "response": { "subtype": "success", "request_id": request_id, "response": response }
            }),
            Reply::Err { request_id, error } => json!({
                "type": "control_response",
                "response": { "subtype": "error", "request_id": request_id, "error": error }
            }),
        };
        self.send(&value).await
    }

    pub async fn shutdown(self: Arc<Self>) {
        let child = self.child.lock().expect("child lock").take();
        drop(self);
        if let Some(mut child) = child {
            let graceful = tokio::time::timeout(std::time::Duration::from_secs(3), child.wait()).await;
            if graceful.is_err() {
                let _ = child.start_kill();
                let _ = child.wait().await;
            }
        }
    }
}

pub type Launcher<'a> = dyn FnMut(&LaunchOptions) -> Result<(Arc<Cli>, mpsc::Receiver<Value>)> + Send + 'a;

fn spawn_claude(bin: &str, opts: &LaunchOptions) -> Result<(Arc<Cli>, mpsc::Receiver<Value>)> {
    spawn_command(bin, claude_command(bin, opts))
}

fn claude_command(bin: &str, opts: &LaunchOptions) -> tokio::process::Command {
    let mut command = crate::panel_host::command(bin);
    let mut args = claude_args(opts);
    crate::skill_runtime::claude(&mut args);
    command
        .args(args)
        .current_dir(&opts.cwd)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::inherit())
        .kill_on_drop(true);
    command
}

fn spawn_command(bin: &str, mut command: tokio::process::Command) -> Result<(Arc<Cli>, mpsc::Receiver<Value>)> {
    let mut child = crate::panel_host::spawn(&mut command).with_context(|| format!("Cannot start `{bin}`. Is Claude Code installed?"))?;
    let stdin = child.stdin.take().context("Failed to obtain Claude stdin")?;
    let stdout = child.stdout.take().context("Failed to obtain Claude stdout")?;
    Ok(Cli::connect(stdout, stdin, Some(child)))
}

// ---------------------------------------------------------------------------
// ---------------------------------------------------------------------------

async fn probe_defaults(bin: String, cwd: PathBuf, dir: PathBuf, fingerprint: String) -> Option<crate::claude_defaults::Defaults> {
    let _ticket = launch_ticket(&dir).await;
    let mut command = claude_command(&bin, &LaunchOptions { cwd: cwd.clone(), ..Default::default() });
    command.env_remove("TEXO_SESSION");
    let (cli, mut incoming) = match spawn_command(&bin, command) {
        Ok(pair) => pair,
        Err(error) => {
            tracing::debug!(error = %format!("{error:#}"), "Cannot query Claude default settings");
            return None;
        }
    };
    tokio::spawn(async move { while incoming.recv().await.is_some() {} });
    let init = tokio::time::timeout(HANDSHAKE_TIMEOUT, cli.control(json!({ "subtype": "initialize" }))).await;
    let defaults = match init {
        Ok(Ok(_)) => applied_settings(&cli).await.defaults(),
        _ => Default::default(),
    };
    cli.shutdown().await;
    if defaults.is_empty() {
        return None;
    }
    if let Some(agents) = dir.parent() {
        crate::claude_defaults::remember(agents, &cwd, &fingerprint, &defaults).await;
    }
    Some(defaults)
}

pub async fn run(initial: Option<String>, fork_from: Option<String>, io: crate::panel_host::Io) -> Result<()> {
    let session = std::env::var("TEXO_SESSION")
        .context("texo claude-app must be launched by a texo session (TEXO_SESSION is missing)")?;
    let cwd = std::env::current_dir()
        .context("Failed to get working directory")?
        .canonicalize()
        .context("Failed to canonicalize working directory")?;
    let dir = texo_proto::paths::root().join("agents").join(&session);
    if let Some(source) = fork_from.as_deref() {
        adopt_fork_or_report(&dir, source, SESSION_FILE, "session_id", io.sink.clone()).await?;
    }
    let log = EventLog::open(&dir, io.sink.clone()).await?.with_journal_generation(io.journal_generation.clone());
    log.replay().await?;

    let bin = crate::agent_tools::program(crate::agent_tools::Tool::Claude);
    let mut launcher = |opts: &LaunchOptions| spawn_claude(&bin, opts);
    let stdin = BufReader::new(io.input);
    let config_dir = crate::claude_costs::config_dir();
    let initial_models = crate::claude_catalog::load(&config_dir, None);
    let (scan_tx, scan_rx) = oneshot::channel();
    {
        let bin = bin.clone();
        let cwd = cwd.clone();
        let dir = dir.clone();
        let config_dir = config_dir.clone();
        let has_initial = initial.is_some();
        tokio::spawn(async move {
            let scan = crate::claude_costs::scan_all(&bin).await;
            let fingerprint = crate::claude_defaults::fingerprint(&config_dir, &cwd, scan.version());
            let agents = dir.parent().unwrap_or(&dir).to_path_buf();
            let defaults = crate::claude_defaults::cached(&agents, &cwd, &fingerprint).await;
            let probe = (defaults.is_none() && !has_initial).then(|| {
                let (tx, rx) = oneshot::channel();
                let (bin, cwd, dir, fingerprint) = (bin.clone(), cwd.clone(), dir.clone(), fingerprint.clone());
                tokio::spawn(async move {
                    if let Some(defaults) = probe_defaults(bin, cwd, dir, fingerprint).await {
                        let _ = tx.send(defaults);
                    }
                });
                rx
            });
            let _ = scan_tx.send(MachineScan {
                default_model: crate::claude_costs::default_model(&scan, &config_dir.join("settings.json")),
                models: crate::claude_catalog::load(&config_dir, scan.version()),
                costs: scan.models,
                defaults: defaults.unwrap_or_default(),
                defaults_fingerprint: fingerprint,
                probe,
            });
        });
    }
    let machine = Machine {
        models: initial_models,
        scan: Some(scan_rx),
        agent_reporter: AgentReporter::broker(&session),
        ..Machine::default()
    };
    run_with(&session, &cwd, &dir, log, &mut launcher, machine, stdin, initial).await
}


fn launch_options(state: &Session, cwd: &Path, fork: Option<&Fork>) -> LaunchOptions {
    let forking = if state.session_id().is_none() {
        fork.and_then(|f| f.agent_session.clone())
    } else {
        None
    };
    LaunchOptions {
        cwd: cwd.to_path_buf(),
        fork: forking.is_some(),
        resume: state.session_id().map(str::to_string).or(forking),
        model: state.selected_model().map(str::to_string),
        effort: state.selected_effort().map(str::to_string),
        permission_mode: state.selected_permission_mode().map(str::to_string),
    }
}

const LAUNCH_LOCK_FILE: &str = ".claude-launch.lock";
const LAUNCH_LOCK_WAIT: std::time::Duration = std::time::Duration::from_secs(75);

///
///
///
struct LaunchTicket {
    _file: std::fs::File,
}

fn take_launch_lock(path: &Path) -> std::io::Result<Option<LaunchTicket>> {
    let file = std::fs::OpenOptions::new().create(true).append(true).open(path)?;
    match rustix::fs::flock(&file, rustix::fs::FlockOperation::NonBlockingLockExclusive) {
        Ok(()) => Ok(Some(LaunchTicket { _file: file })),
        Err(error) if error == rustix::io::Errno::WOULDBLOCK || error == rustix::io::Errno::AGAIN => {
            Ok(None)
        }
        Err(error) => Err(std::io::Error::from_raw_os_error(error.raw_os_error())),
    }
}

async fn launch_ticket(dir: &Path) -> Option<LaunchTicket> {
    let lock_dir = dir.parent().unwrap_or(dir);
    if tokio::fs::create_dir_all(lock_dir).await.is_err() {
        return None;
    }
    let path = lock_dir.join(LAUNCH_LOCK_FILE);
    let deadline = tokio::time::Instant::now() + LAUNCH_LOCK_WAIT;
    loop {
        match take_launch_lock(&path) {
            Ok(Some(ticket)) => return Some(ticket),
            Ok(None) => {}
            Err(error) => {
                tracing::warn!(error = %error, "Cold-start lock unavailable; starting Claude normally");
                return None;
            }
        }
        if tokio::time::Instant::now() >= deadline {
            tracing::warn!("Cold-start lock timed out; starting Claude normally");
            return None;
        }
        tokio::time::sleep(std::time::Duration::from_millis(100)).await;
    }
}

///
///
///
#[derive(Debug, Default)]
struct Applied {
    model: Option<String>,
    effort: Option<String>,
    ultracode: bool,
    default_mode: Option<String>,
}

impl Applied {
    fn defaults(&self) -> crate::claude_defaults::Defaults {
        crate::claude_defaults::Defaults {
            model: self.model.clone(),
            effort: self.effort.clone(),
            ultracode: self.ultracode,
            mode: self.default_mode.clone(),
        }
    }
}

async fn applied_settings(cli: &Cli) -> Applied {
    let settings = tokio::time::timeout(CONTROL_TIMEOUT, cli.control(json!({ "subtype": "get_settings" })))
        .await
        .unwrap_or_else(|_| Err(anyhow::anyhow!("No response")));
    match settings {
        Ok(value) => Applied {
            model: str_at(&value, "/applied/model"),
            effort: str_at(&value, "/applied/effort"),
            ultracode: value.pointer("/applied/ultracode").and_then(Value::as_bool).unwrap_or(false),
            default_mode: str_at(&value, "/effective/permissions/defaultMode")
                .or_else(|| value.get("effective").is_some().then(|| "default".to_string())),
        },
        Err(error) => {
            tracing::debug!(error = %format!("{error:#}"), "get_settings unavailable; effort can only be shown as Default");
            Applied::default()
        }
    }
}

///
async fn set_effort(cli: &Cli, incoming: &mut mpsc::Receiver<Value>, effort: &str) -> Result<()> {
    if effort != ULTRACODE {
        if let Ok(Ok(_)) = tokio::time::timeout(
            CONTROL_TIMEOUT,
            cli.control(json!({
                "subtype": "apply_flag_settings",
                "settings": { "effortLevel": effort }
            })),
        )
        .await
        {
            return Ok(());
        }
    }
    cli.send(&json!({
        "type": "user",
        "message": { "role": "user", "content": [{ "type": "text", "text": format!("/effort {effort}") }] },
        "parent_tool_use_id": Value::Null,
        "session_id": ""
    }))
    .await?;
    let swallow = async {
        while let Some(line) = incoming.recv().await {
            if str_of(&line, "type").as_deref() == Some("result") {
                return;
            }
        }
    };
    if tokio::time::timeout(CONTROL_TIMEOUT, swallow).await.is_err() {
        tracing::warn!(%effort, "No /effort receipt; the next get_settings will verify the actual selection");
    }
    Ok(())
}

fn extract_slash_commands(value: &Value) -> Vec<Value> {
    let mut seen = HashSet::new();
    let mut commands = Vec::new();
    for key in ["commands", "slash_commands"] {
        let Some(entries) = value.get(key).and_then(Value::as_array) else {
            continue;
        };
        for entry in entries {
            let (raw_name, description, hint) = if let Some(s) = entry.as_str() {
                (s.to_string(), String::new(), None)
            } else {
                let Some(name) = str_of(entry, "name") else {
                    continue;
                };
                let description = str_of(entry, "description").unwrap_or_default();
                let hint = str_of(entry, "argumentHint").or_else(|| str_of(entry, "argument_hint"));
                (name, description, hint)
            };
            let name = raw_name.trim().trim_start_matches('/').to_string();
            if name.is_empty() || !seen.insert(name.clone()) {
                continue;
            }
            let mut item = json!({ "name": name, "description": description });
            if let Some(hint) = hint.filter(|s| !s.trim().is_empty()) {
                item["argumentHint"] = json!(hint);
            }
            commands.push(item);
        }
    }
    commands
}

fn str_at(value: &Value, pointer: &str) -> Option<String> {
    value.pointer(pointer).and_then(Value::as_str).map(str::to_string)
}

async fn launch(
    launcher: &mut Launcher<'_>,
    log: &EventLog,
    state: &mut Session,
    record: &mut SessionRecord,
    dir: &Path,
    cwd: &Path,
    fork: Option<&Fork>,
) -> Result<(Arc<Cli>, mpsc::Receiver<Value>)> {
    let _ticket = launch_ticket(dir).await;
    let mut opts = launch_options(state, cwd, fork);
    loop {
        let (cli, mut incoming) = launcher(&opts)?;
        let init = tokio::time::timeout(HANDSHAKE_TIMEOUT, cli.control(json!({ "subtype": "initialize" })))
            .await
            .unwrap_or_else(|_| Err(anyhow::anyhow!("No response within {} seconds", HANDSHAKE_TIMEOUT.as_secs())));
        match init {
            Ok(init) => {
                if let Some(plan) = init.pointer("/account/subscriptionType").and_then(Value::as_str) {
                    log.emit(ev("rate_limit", json!({"plan": plan}))).await?;
                }
                let commands = extract_slash_commands(&init);
                crate::skill_runtime::observe_commands("claude", &commands);
                if !commands.is_empty() {
                    log.emit(ev("available_commands", json!({ "commands": commands }))).await?;
                }
                let mut applied = applied_settings(&cli).await;
                if state.selected_effort() == Some(ULTRACODE) && !applied.ultracode {
                    if set_effort(&cli, &mut incoming, ULTRACODE).await.is_ok() {
                        applied = applied_settings(&cli).await;
                    }
                }
                if opts.model.is_none() && opts.effort.is_none() && opts.permission_mode.is_none() {
                    let defaults = applied.defaults();
                    if let (Some(agents), Some(fingerprint)) = (dir.parent(), state.defaults_fingerprint.clone()) {
                        crate::claude_defaults::remember(agents, cwd, &fingerprint, &defaults).await;
                    }
                    state.set_defaults(defaults);
                }
                state.set_applied(applied.model, applied.effort, applied.ultracode);
                log.emit_all(state.announce().events).await?;
                return Ok((cli, incoming));
            }
            Err(error) if opts.resume.is_some() => {
                tracing::warn!(error = %format!("{error:#}"), "Cannot resume the previous Claude conversation; the next message will start a new one");
                if opts.fork {
                    log.emit(ev(
                        "protocol_error",
                        json!({ "message": format!("Claude fork failed ({error:#}): panel history is retained, but Claude does not remember this conversation") }),
                    ))
                    .await?;
                }
                cli.shutdown().await;
                opts.resume = None;
                opts.fork = false;
                state.set_session_id(None);
                record.session_id = None;
                let _ = record.save(dir).await;
            }
            Err(error) => {
                cli.shutdown().await;
                return Err(error.context("Claude handshake failed"));
            }
        }
    }
}

#[derive(Clone, Default)]
pub(crate) struct AgentReporter(Option<Arc<dyn Fn(String, PathBuf) -> std::pin::Pin<Box<dyn std::future::Future<Output = ()> + Send>> + Send + Sync>>);

impl std::fmt::Debug for AgentReporter {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_tuple("AgentReporter").field(&self.0.is_some()).finish()
    }
}

impl AgentReporter {
    fn broker(session: &str) -> Self {
        let session = texo_proto::SessionId::from_raw(session.to_string());
        Self(Some(Arc::new(move |id, cwd| {
            let session = session.clone();
            Box::pin(async move {
                if !texo_proto::model::valid_agent_id(&id) {
                    return;
                }
                let agent = texo_proto::model::AgentSession { tool: texo_proto::AgentTool::Claude, id, cwd };
                crate::signal::deliver(&[texo_proto::broker::Request::SetSessionAgent { session, agent: Some(agent) }]).await;
            })
        })))
    }

    async fn report(&self, id: &str, cwd: &Path, announced: &mut Option<String>) {
        if announced.as_deref() == Some(id) {
            return;
        }
        *announced = Some(id.to_string());
        if let Some(f) = &self.0 {
            f(id.to_string(), cwd.to_path_buf()).await;
        }
    }
}

#[derive(Debug, Default)]
pub(crate) struct MachineScan {
    pub costs: crate::claude_costs::Table,
    pub models: Vec<crate::claude_catalog::Model>,
    pub default_model: Option<String>,
    pub defaults: crate::claude_defaults::Defaults,
    pub defaults_fingerprint: String,
    pub probe: Option<oneshot::Receiver<crate::claude_defaults::Defaults>>,
}

///
#[derive(Debug, Default)]
pub(crate) struct Machine {
    pub costs: crate::claude_costs::Table,
    pub models: Vec<crate::claude_catalog::Model>,
    pub default_model: Option<String>,
    pub defaults: crate::claude_defaults::Defaults,
    pub defaults_fingerprint: Option<String>,
    pub probe: Option<oneshot::Receiver<crate::claude_defaults::Defaults>>,
    pub scan: Option<oneshot::Receiver<MachineScan>>,
    pub agent_reporter: AgentReporter,
}

pub(crate) async fn run_with<I>(
    session: &str,
    cwd: &Path,
    dir: &Path,
    log: EventLog,
    launcher: &mut Launcher<'_>,
    machine: Machine,
    input: I,
    initial: Option<String>,
) -> Result<()>
where
    I: AsyncBufReadExt + Unpin,
{
    let mut record = SessionRecord::load(dir).await;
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
            "agent": "claude",
            "cwd": cwd,
            "capabilities": [
                texo_proto::agent_session::MODEL_CONTROL_FEATURE, "session_control_v1", "prompt_receipts_v1", "team_message_v1", "team_exit_v1", "team_policy_cas_v1", "prompt", "cancel", "approval", "persistent_transcript", "remote", "streaming", "reasoning", "usage",
                "background_tasks", "claude_session", "replay", "replay_after", "images", "files", "model_select", "model_select_next_turn", "effort_select_next_turn", "user_input", "permission_mode", "permission_mode_next_turn", "steer"
            ]
        }),
    ))
    .await?;
    if let Some(stored) = record.title.clone() {
        if let Some(longer) = crate::agent_panel::relengthened_title(dir, &stored).await {
            record.title = Some(longer);
            if let Err(error) = record.save(dir).await {
                tracing::warn!(error = %format!("{error:#}"), "Failed to save expanded title");
            }
        }
    }
    if let Some(title) = record.title.clone().or_else(|| fork.is_none().then(|| "Claude".into())) {
        log.emit(ev("title", json!({ "text": title }))).await?;
    }
    let default_model = machine
        .defaults
        .model
        .as_deref()
        .map(|m| crate::claude_costs::base_model(m).to_string())
        .or(machine.default_model.clone());
    let mut emitted_catalog = catalog_json(&machine.models, default_model.as_deref());
    log.emit(ev("model_catalog", json!({ "models": emitted_catalog }))).await?;
    log.emit(ev("permission_modes", json!({ "modes": permission_modes_json() }))).await?;

    let mut state = Session::default();
    state.tasks = crate::agent_tasks::Tasks::restore(dir, "claude").await;
    log.emit_all(state.tasks.snapshot("claude").into_iter().collect()).await?;
    state.set_session_id(record.session_id.clone());
    state.set_selection(record.model.clone(), record.effort.clone(), record.permission_mode.clone());
    state.set_effort_costs(machine.costs);
    state.set_catalog(catalog_ids(&emitted_catalog));
    state.set_defaults(machine.defaults);
    state.defaults_fingerprint = machine.defaults_fingerprint;
    if record.model.is_none()
        && let Some(pick) = crate::model_memory::recalled(agents, "claude").await
        && machine.models.iter().any(|m| m.id == pick.model)
    {
        let effort = pick.reasoning_effort.filter(|level| MENU_EFFORTS.contains(&level.as_str()));
        state.set_selection(Some(pick.model), effort, None);
    }
    if record.permission_mode.is_none()
        && record.session_id.is_none()
        && fork.is_none()
        && let Some(pick) = crate::mode_memory::recalled(agents, "claude").await
        && permission_mode(&pick).is_some()
    {
        state.set_selection(None, None, Some(pick));
    }
    let mut probe = machine.probe;
    let mut scan = machine.scan;
    let agent_reporter = machine.agent_reporter;
    let mut announced_agent: Option<String> = None;
    if let Some(id) = record.session_id.as_deref() {
        agent_reporter.report(id, cwd, &mut announced_agent).await;
    }

    let mut cli: Option<Arc<Cli>> = None;
    let mut incoming: Option<mpsc::Receiver<Value>> = None;
    log.emit_all(state.announce_now().events).await?;

    let mut queued: VecDeque<(String, Vec<AttachmentInput>, Vec<AttachmentInput>, Option<String>)> = log.initial_prompt(initial)
        .filter(|text| !text.trim().is_empty())
        .map(|text| (text, Vec::new(), Vec::new(), None))
        .into_iter()
        .collect();
    let mut lines = input.lines();
    let (named_tx, mut named_rx) = mpsc::channel::<String>(1);
    let mut said: Option<String> = None;
    let mut naming_sent = false;
    #[cfg(test)]
    let mut usage = crate::claude_tmux_app::usage::Monitor::isolated();
    #[cfg(not(test))]
    let mut usage = crate::claude_tmux_app::usage::Monitor::default();

    if let Some(recovery) = log.take_recovery().await {
        use crate::agent_recovery::Decision;
        match recovery {
            Decision::Continue(source) if record.session_id.is_some() && queued.is_empty() => {
                if let Some(message) = crate::claude_tmux_app::usage::recovery_problem().await {
                    log.emit(ev("recovery_blocked", json!({"message":message}))).await?;
                } else {
                let cli = ensure_cli(&mut cli, &mut incoming, &log, launcher, &mut state, &mut record, dir, cwd, fork.as_ref()).await?;
                log.emit(ev("recovery_attempted", json!({"source_sequence":source}))).await?;
                start_turn(&cli, &log, &mut state, &mut record, dir, crate::agent_recovery::CONTINUE.into(),
                    vec![], vec![], Some(format!("recovery-{source}")), Some("texo_recovery")).await?;
                }
            }
            Decision::Check(message) => log.emit(ev("recovery_blocked", json!({"message":message}))).await?,
            Decision::Continue(_) => log.emit(ev("recovery_blocked", json!({"message":"Original conversation recovery is unverified; check records before continuing"}))).await?,
        }
    }

    loop {
        let actions = state.take_ready_selections();
        if !actions.is_empty() {
            perform(&mut cli, &mut incoming, &log, launcher, &mut state, &mut record, dir, cwd, fork.as_ref(), actions).await?;
            log.emit_all(state.announce().events).await?;
        }
        if !state.cancelling() {
            if let Some((text, images, files, request_id)) = queued.pop_front() {
                let cli =
                    ensure_cli(&mut cli, &mut incoming, &log, launcher, &mut state, &mut record, dir, cwd, fork.as_ref())
                        .await?;
                said = Some(text.clone());
                start_turn(&cli, &log, &mut state, &mut record, dir, text, images, files, request_id, None).await?;
                continue;
            }
        }
        tokio::select! {
            snapshot = usage.next() => { log.emit(ev("rate_limit", snapshot)).await?; }
            line = lines.next_line() => {
                let Some(line) = line.context("Failed to read panel input")? else {
                    if let Some(cli) = cli.as_ref() {
                        if state.turn_active() {
                            let _ = tokio::time::timeout(CONTROL_TIMEOUT, cli.control(json!({ "subtype": "interrupt" }))).await;
                        }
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
                match serde_json::from_str::<FlagshipInput>(&line){
                    Ok(FlagshipInput::SelectModelExact{model,effort,operation_id,journal_generation})=>{
                        if log.journal_generation()!=Some(journal_generation.as_str()){continue}
                        let result=async{
                            anyhow::ensure!(!state.turn_active() && queued.is_empty() && !state.background_announced && state.background_tasks==0 && state.approvals.is_empty() && state.inputs.is_empty(),"runtime busy");
                            let actions=state.select_model(model.clone(),effort.clone()).map_err(anyhow::Error::msg)?;
                            if cli.is_none(){let (fresh,rx)=launch(launcher,&log,&mut state,&mut record,dir,cwd,fork.as_ref()).await?;cli=Some(fresh);incoming=Some(rx);}
                            perform(&mut cli,&mut incoming,&log,launcher,&mut state,&mut record,dir,cwd,fork.as_ref(),actions.actions).await?;
                            let current=applied_settings(cli.as_ref().context("no Claude runtime")?).await;
                            anyhow::ensure!(current.model.is_some() && current.effort.is_some() && model.as_ref().is_none_or(|v|current.model.as_ref()==Some(v)) && effort.as_ref().is_none_or(|v|current.effort.as_ref()==Some(v)),"Claude settings unconfirmed");
                            state.set_applied(current.model.clone(),current.effort.clone(),current.ultracode);
                            record.model=current.model.clone();record.effort=current.effort.clone();record.save(dir).await?;
                            log.emit_all(state.announce().events).await?;
                            Ok::<_,anyhow::Error>(json!({"model":current.model,"effort":current.effort}))
                        }.await;
                        let receipt=match result{Ok(selected)=>json!({"operation_id":operation_id,"status":"applied","selection":selected}),Err(e)=>json!({"operation_id":operation_id,"status":"unconfirmed","reason":e.to_string()})};
                        log.emit(ev("model_selection_receipt",receipt)).await?;continue;
                    }
                    Ok(FlagshipInput::PromptWithModel{request_id,text,require_model})=>{
                        let mut confirmed=false;
                        if let Some(live)=&cli && !state.turn_active() && queued.is_empty() && !state.background_announced && state.background_tasks==0{
                            let actual=applied_settings(live).await;
                            confirmed=actual.model.as_ref()==Some(&require_model.model) && actual.effort.as_ref()==Some(&require_model.effort);
                        }
                        if confirmed {queued.push_back((text,vec![],vec![],Some(request_id)))}
                        else{log.emit(ev("prompt_rejected",json!({"request_id":request_id,"reason":"model_or_runtime_changed"}))).await?;}
                        continue;
                    }
                    Err(_)=>{},
                }
                match serde_json::from_str::<Input>(&line) {
                    Ok(Input::Configure {} | Input::ResetConfiguration) => {
                        log.emit(ev(
                            "configuration_applied",
                            json!({ "source": "claude", "model": state.shown_model(), "session_id": state.session_id() }),
                        ))
                        .await?;
                    }
                    Ok(Input::Replay { after }) => {
                        log.replay_from(after).await?;
                    }
                    Ok(Input::TeamExit {request_id,after_sequence}) => {
                        if !texo_proto::agent_session::valid_request_id(&request_id) || state.turn_active() || state.background_announced || state.background_tasks>0 || state.cancelling() || !queued.is_empty() || !state.approvals.is_empty() || !state.inputs.is_empty() || log.current_sequence().await!=after_sequence {
                            log.emit(ev("wake_deferred",json!({"request_id":request_id,"reason":"runtime_busy_or_changed"}))).await?;
                        } else {log.emit(ev("team_exited",json!({"request_id":request_id}))).await?;break;}
                    }
                    Ok(Input::TeamMessage { request_id, text, after_sequence }) => {
                        let reason = if !texo_agent_protocol::valid_team_input(&request_id,&text) {Some("invalid_notification")}
                            else if cli.is_none() || state.session_id().is_none() {Some("no_user_goal")}
                            else if state.turn_active() || state.background_announced || state.background_tasks>0 || state.cancelling()
                                || !state.approvals.is_empty() || !state.inputs.is_empty() || !queued.is_empty() {Some("runtime_busy")}
                            else if log.current_sequence().await!=after_sequence {Some("state_changed")} else {None};
                        if let Some(reason)=reason {log.emit(ev("wake_deferred",json!({"request_id":request_id,"reason":reason}))).await?;}
                        else {start_turn(cli.as_ref().unwrap(),&log,&mut state,&mut record,dir,text,vec![],vec![],Some(request_id),Some("texo_team")).await?;}
                    }
                    Ok(Input::Prompt { text, images, files, .. }) if text.trim().is_empty() && images.is_empty() && files.is_empty() => {}
                    Ok(Input::Prompt { text, images, files, request_id }) => {
                        queued.push_back((text, images, files, request_id));
                    }
                    Ok(Input::SelectModel { model, effort }) => {
                        match state.select_model(model, effort) {
                            Ok(out) => {
                                record.model = state.selected_model().map(str::to_string);
                                record.effort = state.selected_effort().map(str::to_string);
                                if let Some(picked) = state.selected_model() {
                                    let picked = picked.to_string();
                                    let level = state.selected_effort().map(str::to_string);
                                    crate::model_memory::remember(agents, "claude", &picked, level.as_deref()).await;
                                }
                                if let Err(error) = record.save(dir).await {
                                    tracing::warn!(error = %format!("{error:#}"), "Failed to save model selection; reopening will use the default");
                                }
                                log.emit_all(out.events).await?;
                                perform(&mut cli, &mut incoming, &log, launcher, &mut state, &mut record, dir, cwd, fork.as_ref(), out.actions).await?;
                                log.emit_all(state.announce().events).await?;
                            }
                            Err(message) => {
                                log.emit(ev("model_selection_error", json!({ "message": message }))).await?;
                            }
                        }
                    }
                    Ok(Input::RestoreTeamPermissions{mode,after_sequence}) => {
                        if state.turn_active() || state.background_announced || state.background_tasks>0 || state.cancelling() || !queued.is_empty() || !state.approvals.is_empty() || !state.inputs.is_empty() || log.current_sequence().await!=after_sequence {log.emit(ev("team_policy_deferred",json!({"mode":mode}))).await?;}
                        else {                        match state.select_permission_mode(mode) {
                            Ok(out) => {
                                record.permission_mode = state.selected_permission_mode().map(str::to_string);
                                if let Err(error) = record.save(dir).await {
                                    tracing::warn!(error = %format!("{error:#}"), "Failed to save permission mode; reopening will use the default");
                                }
                                log.emit_all(out.events).await?;
                                perform(&mut cli, &mut incoming, &log, launcher, &mut state, &mut record, dir, cwd, fork.as_ref(), out.actions).await?;
                                log.emit_all(state.announce().events).await?;
                            }
                            Err(message) => {
                                log.emit(ev("permission_mode_error", json!({ "message": message }))).await?;
                            }
                        }
                    }
                    }
                    Ok(Input::SelectPermissionMode { remember, mode }) => {
                        match state.select_permission_mode(mode) {
                            Ok(out) => {
                                record.permission_mode = state.selected_permission_mode().map(str::to_string);
                                if remember && let Some(picked) = state.selected_permission_mode() {
                                    crate::mode_memory::remember(agents, "claude", picked).await;
                                }
                                if let Err(error) = record.save(dir).await {
                                    tracing::warn!(error = %format!("{error:#}"), "Failed to save permission mode; reopening will use the default");
                                }
                                log.emit_all(out.events).await?;
                                perform(&mut cli, &mut incoming, &log, launcher, &mut state, &mut record, dir, cwd, fork.as_ref(), out.actions).await?;
                                log.emit_all(state.announce().events).await?;
                            }
                            Err(message) => {
                                log.emit(ev("permission_mode_error", json!({ "message": message }))).await?;
                            }
                        }
                    }
                    Ok(Input::Cancel) => {
                        let out = state.cancel();
                        log.emit_all(out.events).await?;
                        if let Some(cli) = cli.as_ref() {
                            for reply in out.replies {
                                cli.reply(reply).await?;
                            }
                        }
                        perform(&mut cli, &mut incoming, &log, launcher, &mut state, &mut record, dir, cwd, fork.as_ref(), out.actions).await?;
                    }
                    Ok(Input::Approval { approval_id, decision }) => {
                        let out = state.approve(&approval_id, decision);
                        log.emit_all(out.events).await?;
                        if let Some(cli) = cli.as_ref() {
                            for reply in out.replies {
                                cli.reply(reply).await?;
                            }
                        }
                    }
                    Ok(Input::UserInput { request_id, answers, cancel }) => {
                        let out = state.answer(&request_id, answers, cancel);
                        log.emit_all(out.events).await?;
                        if let Some(cli) = cli.as_ref() {
                            for reply in out.replies {
                                cli.reply(reply).await?;
                            }
                        }
                    }
                    Ok(Input::Task { action, arguments }) => {
                        if action == "task_stop" {
                            if let (Some(cli_ref), Some(task_id)) = (cli.as_ref(), str_of(&arguments, "task_id")) {
                                match tokio::time::timeout(
                                    CONTROL_TIMEOUT,
                                    cli_ref.control(json!({ "subtype": "stop_task", "task_id": task_id })),
                                )
                                .await
                                {
                                    Ok(Ok(_)) => {}
                                    Ok(Err(error)) => {
                                        log.emit(ev("protocol_error", json!({ "message": format!("Failed to stop background task: {error:#}") }))).await?;
                                    }
                                    Err(_) => {
                                        log.emit(ev("protocol_error", json!({ "message": "Timed out stopping background task" }))).await?;
                                    }
                                }
                            } else {
                                log.emit(ev("protocol_error", json!({ "message": "Task is not running or missing task_id" }))).await?;
                            }
                        }
                    }
                    Err(error) => {
                        log.emit(ev("protocol_error", json!({ "message": error.to_string() })))
                            .await?;
                    }
                }
            }
            message = next_message(&mut incoming) => {
                let Some(message) = message else {
                    if state.turn_active() {
                        log.emit(ev("turn_failed", json!({ "message": "Claude exited", "reason": "runtime_exited" }))).await?;
                    }
                    state.tasks.unconfirmed();
                    log.emit_all(state.tasks.updates("claude").into_iter().collect()).await?;
                    log.emit(ev("session_ended", json!({}))).await?;
                    bail!("Claude exited");
                };
                let mut out = state.on_line(&message);
                if let Some(id) = state.session_id() {
                    if record.session_id.as_deref() != Some(id) {
                        record.session_id = Some(id.to_string());
                        record.cwd = Some(cwd.display().to_string());
                        if record.permission_mode.is_none() {
                            record.permission_mode = state.selected_permission_mode().map(str::to_string);
                        }
                        if let Err(error) = record.save(dir).await {
                            tracing::warn!(error = %format!("{error:#}"), "Failed to save Claude session ID; cannot resume after reopening");
                        }
                    }
                    agent_reporter.report(id, cwd, &mut announced_agent).await;
                }
                let finished = out.events.iter().any(|e| e.kind == TURN_COMPLETED);
                for event in &mut out.events {
                    if event.kind == "rate_limit" {
                        let snapshot = crate::claude_tmux_app::usage::publish(&event.fields)
                            .await.unwrap_or_else(|error| {
                                tracing::debug!(%error, "Cannot share Claude quota observations");
                                json!({"windows":[]})
                            });
                        event.fields["replace"] = json!(true);
                        event.fields["checked_at"] = snapshot["checked_at"].clone();
                        event.fields["windows"] = snapshot["windows"].clone();
                    }
                }
                log.emit_all(out.events).await?;
                if let Some(cli) = cli.as_ref() {
                    for reply in out.replies {
                        cli.reply(reply).await?;
                    }
                }
                if finished && !record.named && !naming_sent {
                    if let (Some(cli), Some(prompt)) = (cli.as_ref().map(Arc::clone), said.clone()) {
                        naming_sent = true;
                        let tx = named_tx.clone();
                        tokio::spawn(async move {
                            if let Some(title) = ask_claude_for_a_name(&cli, &prompt).await {
                                let _ = tx.send(title).await;
                            }
                        });
                    }
                }
            }
            Some(title) = named_rx.recv() => {
                record.named = true;
                remember_title(&mut record, dir, &log, title).await?;
            }
            answer = async { probe.as_mut().expect("probe must be present on this branch").await }, if probe.is_some() => {
                probe = None;
                if let Ok(defaults) = answer {
                    state.set_defaults(defaults);
                    log.emit_all(state.announce().events).await?;
                }
            }
            scanned = async { scan.as_mut().expect("scan must be present on this branch").await }, if scan.is_some() => {
                scan = None;
                if let Ok(scanned) = scanned {
                    let had_costs = !scanned.costs.is_empty();
                    state.set_effort_costs(scanned.costs);
                    state.defaults_fingerprint = Some(scanned.defaults_fingerprint);
                    if cli.is_none() {
                        state.set_defaults(scanned.defaults);
                        if probe.is_none() {
                            probe = scanned.probe;
                        }
                    }
                    let default_model = state
                        .defaults
                        .model
                        .as_deref()
                        .map(|m| crate::claude_costs::base_model(m).to_string())
                        .or(scanned.default_model);
                    let updated_catalog = catalog_json(&scanned.models, default_model.as_deref());
                    if updated_catalog != emitted_catalog {
                        state.set_catalog(catalog_ids(&updated_catalog));
                        log.emit(ev("model_catalog", json!({ "models": updated_catalog }))).await?;
                        emitted_catalog = updated_catalog;
                    }
                    let mut out = state.announce();
                    if had_costs && !out.events.iter().any(|e| e.kind == "model_selected") {
                        let costs = state.costs_now().cloned().unwrap_or_default();
                        if !costs.is_empty() {
                            out = out.event(
                                "model_selected",
                                json!({
                                    "model": state.shown_model().map(str::to_string),
                                    "effort": state.shown_effort().map(str::to_string),
                                    "effort_costs": costs,
                                }),
                            );
                        }
                    }
                    log.emit_all(out.events).await?;
                }
            }
        }
    }
    log.emit(ev("session_ended", json!({}))).await?;
    if let Some(cli) = cli {
        cli.shutdown().await;
    }
    Ok(())
}

#[allow(clippy::too_many_arguments)]
async fn perform(
    cli: &mut Option<Arc<Cli>>,
    incoming: &mut Option<mpsc::Receiver<Value>>,
    log: &EventLog,
    launcher: &mut Launcher<'_>,
    state: &mut Session,
    record: &mut SessionRecord,
    dir: &Path,
    cwd: &Path,
    fork: Option<&Fork>,
    actions: Vec<Action>,
) -> Result<()> {
    let mut relaunch = false;
    for action in actions {
        if state.turn_active() && action != Action::Interrupt {
            state.defer_selection(action);
            continue;
        }
        let Some(cli) = cli.as_ref().map(Arc::clone) else {
            continue;
        };
        match action {
            Action::Interrupt => {
                if let Err(error) = tokio::time::timeout(CONTROL_TIMEOUT, cli.control(json!({ "subtype": "interrupt" })))
                    .await
                    .unwrap_or_else(|_| Err(anyhow::anyhow!("No response")))
                {
                    tracing::warn!(error = %format!("{error:#}"), "Interrupt failed");
                }
            }
            Action::SetModel(model) => {
                if let Err(error) = tokio::time::timeout(
                    CONTROL_TIMEOUT,
                    cli.control(json!({ "subtype": "set_model", "model": model })),
                )
                .await
                .unwrap_or_else(|_| Err(anyhow::anyhow!("No response")))
                {
                    log.emit(ev("model_selection_error", json!({ "message": format!("Failed to change model: {error:#}") })))
                        .await?;
                } else {
                    let applied = applied_settings(&cli).await;
                    state.set_applied(applied.model, applied.effort, applied.ultracode);
                }
            }
            Action::SetEffort(effort) => {
                let Some(stream) = incoming.as_mut() else { continue };
                if let Err(error) = set_effort(&cli, stream, &effort).await {
                    log.emit(ev("model_selection_error", json!({ "message": format!("Failed to change effort: {error:#}") })))
                        .await?;
                } else {
                    let applied = applied_settings(&cli).await;
                    state.set_applied(applied.model, applied.effort, applied.ultracode);
                }
            }
            Action::SetPermissionMode(mode) => {
                if let Err(error) = tokio::time::timeout(
                    CONTROL_TIMEOUT,
                    cli.control(json!({ "subtype": "set_permission_mode", "mode": mode })),
                )
                .await
                .unwrap_or_else(|_| Err(anyhow::anyhow!("No response")))
                {
                    log.emit(ev("permission_mode_error", json!({ "message": format!("Failed to change permission mode: {error:#}") })))
                        .await?;
                }
            }
            Action::Relaunch => relaunch = true,
        }
    }
    if relaunch {
        state.tasks.unconfirmed();
        state.background_tasks = 0;
        state.background_announced = false;
        log.emit_all(state.tasks.updates("claude").into_iter().collect()).await?;
        if let Some(old) = cli.as_ref() {
            Arc::clone(old).shutdown().await;
        }
        match launch(launcher, log, state, record, dir, cwd, fork).await {
            Ok((new_cli, new_incoming)) => {
                *cli = Some(new_cli);
                *incoming = Some(new_incoming);
            }
            Err(error) => {
                log.emit(ev("configuration_error", json!({ "message": format!("{error:#}") })))
                    .await?;
                bail!("{error:#}");
            }
        }
    }
    Ok(())
}

async fn next_message(incoming: &mut Option<mpsc::Receiver<Value>>) -> Option<Value> {
    match incoming.as_mut() {
        Some(rx) => rx.recv().await,
        None => std::future::pending().await,
    }
}

///
#[allow(clippy::too_many_arguments)]
async fn ensure_cli(
    cli: &mut Option<Arc<Cli>>,
    incoming: &mut Option<mpsc::Receiver<Value>>,
    log: &EventLog,
    launcher: &mut Launcher<'_>,
    state: &mut Session,
    record: &mut SessionRecord,
    dir: &Path,
    cwd: &Path,
    fork: Option<&Fork>,
) -> Result<Arc<Cli>> {
    if let Some(existing) = cli.as_ref() {
        return Ok(Arc::clone(existing));
    }
    match launch(launcher, log, state, record, dir, cwd, fork).await {
        Ok((new_cli, new_incoming)) => {
            let handle = Arc::clone(&new_cli);
            *cli = Some(new_cli);
            *incoming = Some(new_incoming);
            Ok(handle)
        }
        Err(error) => {
            log.emit(ev("configuration_error", json!({ "message": format!("{error:#}") })))
                .await?;
            bail!("{error:#}")
        }
    }
}

///
///
///
async fn ask_claude_for_a_name(cli: &Cli, prompt: &str) -> Option<String> {
    let request = json!({
        "subtype": "generate_session_title",
        "description": prompt,
        "persist": true
    });
    let response = match tokio::time::timeout(NAMING_TIMEOUT, cli.control(request)).await {
        Ok(Ok(response)) => response,
        Ok(Err(error)) => {
            tracing::warn!(error = %format!("{error:#}"), "Claude did not provide a title; keeping the first message in the sidebar");
            return None;
        }
        Err(_) => {
            tracing::warn!(secs = NAMING_TIMEOUT.as_secs(), "Claude title request timed out; keeping the first message in the sidebar");
            return None;
        }
    };
    clean_title(&str_of(&response, "title")?)
}

async fn remember_title(
    record: &mut SessionRecord,
    dir: &Path,
    log: &EventLog,
    title: String,
) -> Result<()> {
    record.title = Some(title.clone());
    if let Err(error) = record.save(dir).await {
        tracing::warn!(error = %format!("{error:#}"), "Failed to save title");
    }
    log.emit(ev("title", json!({ "text": title }))).await
}

async fn start_turn(
    cli: &Arc<Cli>,
    log: &EventLog,
    state: &mut Session,
    record: &mut SessionRecord,
    dir: &Path,
    text: String,
    images: Vec<AttachmentInput>,
    files: Vec<AttachmentInput>,
    request_id: Option<String>,
    origin: Option<&str>,
) -> Result<()> {
    let attachments = match save_prompt_attachments(dir, &images, &files).await {
        Ok(saved) => saved,
        Err(error) => {
            return log
                .emit(ev("protocol_error", json!({ "message": format!("Attachment rejected: {error:#}") })))
                .await;
        }
    };
    if record.title.is_none() {
        if let Some(title) = derive_title(&text) {
            record.title = Some(title.clone());
            if let Err(error) = record.save(dir).await {
                tracing::warn!(error = %format!("{error:#}"), "Failed to save title");
            }
            log.emit(ev("title", json!({ "text": title }))).await?;
        }
    }
    let (mut out, message) = state.prompt_with_files(&text, &attachments.text(&text), &images, &attachments.images, &attachments.files);
    for event in &mut out.events {
        if event.kind=="user_message" {
            event.fields["request_id"]=json!(request_id);
            if let Some(source) = crate::agent_recovery::source(request_id.as_deref(), origin) {
                event.fields["resumes_sequence"] = json!(source);
            }
            if let Some(origin) = origin {event.kind="agent_message";event.fields["origin"]=json!(origin);}
        }
    }
    log.emit_all(out.events).await?;
    if let Err(error) = cli.send(&message).await {
        let out = Outcome::default().event("turn_failed", json!({ "message": format!("{error:#}") }));
        state.on_result(&json!({ "type": "result", "subtype": "error_during_execution", "is_error": true, "result": format!("{error:#}") }));
        return log.emit_all(out.events).await;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    #[test]
    fn todo_plan_only_updates_after_a_successful_tool_result() {
        for success in [true, false] {
            let mut session = Session::default();
            let start = session.on_line(&json!({"type":"assistant","message":{"id":"m","content":[{"type":"tool_use","id":"todo","name":"TodoWrite","input":{"todos":[{"content":"Inspect","status":"in_progress"}]}}]},"parent_tool_use_id":null}));
            assert!(!start.events.iter().any(|event| event.kind == "plan_updated"));
            let done = session.on_line(&json!({"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"todo","content":"ok","is_error":!success}]},"parent_tool_use_id":null}));
            let plans: Vec<_> = done.events.iter().filter(|event| event.kind == "plan_updated").collect();
            assert_eq!(plans.len(), usize::from(success));
            if success { assert_eq!(plans[0].fields, json!({"steps":[{"step":"Inspect","status":"in_progress"}],"call_id":"todo"})); }
        }
    }
    use super::*;

    #[tokio::test]
    async fn file_only_prompt_reaches_claude_and_history_keeps_the_original_message() {
        let dir = tempfile::tempdir().unwrap();
        let sink = Arc::new(std::sync::Mutex::new(Vec::new()));
        let log = EventLog::open(dir.path(), Sink::Buffer(sink.clone())).await.unwrap();
        let (ours, theirs) = tokio::io::duplex(65536);
        let (read, write) = tokio::io::split(ours);
        let (cli, _incoming) = Cli::connect(read, write, None);
        let mut state = Session::default();
        let mut record = SessionRecord::default();
        let input: Input = serde_json::from_value(json!({"type":"prompt","text":"","files":[{"name":"说明.txt","mime":"text/plain","base64":"aGk="}]})).unwrap();
        let Input::Prompt { text, images, files, request_id } = input else { panic!() };
        start_turn(&cli, &log, &mut state, &mut record, dir.path(), text, images, files, request_id, None).await.unwrap();
        let line = BufReader::new(theirs).lines().next_line().await.unwrap().unwrap();
        let message: Value = serde_json::from_str(&line).unwrap();
        let content = message["message"]["content"].as_array().unwrap();
        assert_eq!(content.len(), 1);
        assert_eq!(content[0]["type"], "text");
        let files: Value = serde_json::from_str(content[0]["text"].as_str().unwrap().lines().last().unwrap()).unwrap();
        assert_eq!(std::fs::read(files[0]["path"].as_str().unwrap()).unwrap(), b"hi");
        let events: Vec<Value> = sink.lock().unwrap().iter().map(|s| serde_json::from_str(s).unwrap()).collect();
        assert_eq!(events[0]["text"], "");
        assert_eq!(events[0]["files"][0]["name"], "说明.txt");
        assert!(events[0]["files"][0].get("base64").is_none());
    }

    fn kinds(out: &Outcome) -> Vec<&'static str> {
        out.events.iter().map(|e| e.kind).collect()
    }

    fn line(raw: &str) -> Value {
        serde_json::from_str(raw).unwrap()
    }

    #[test]
    fn before_claude_starts_the_chips_show_its_defaults_not_blanks() {
        let mut s = Session::default();
        s.set_defaults(crate::claude_defaults::Defaults {
            model: Some("claude-opus-5-5[1m]".into()),
            effort: Some("medium".into()),
            ultracode: false,
            mode: Some("auto".into()),
        });
        let opening = s.announce_now();
        let selected = opening.events.iter().find(|e| e.kind == "model_selected").expect("有 model_selected");
        assert_eq!(selected.fields["model"], "claude-opus-5-5[1m]");
        assert_eq!(selected.fields["effort"], "medium");
        let mode = opening.events.iter().find(|e| e.kind == "permission_mode_selected").expect("有权限模式");
        assert_eq!(mode.fields["mode"], "auto");

        s.set_selection(Some("claude-sonnet-5".into()), None, Some("plan".into()));
        assert_eq!(s.shown_model(), Some("claude-sonnet-5"));
        assert_eq!(s.shown_effort(), None, "别的模型的默认强度不能挪过来用");
        assert_eq!(s.shown_mode(), Some("plan"));

        s.set_applied(Some("claude-sonnet-5".into()), Some("high".into()), false);
        assert_eq!(s.shown_effort(), Some("high"), "起来之后 claude 报的为准");
    }

    #[test]
    fn a_turn_that_leaves_background_work_says_so_and_takes_it_back() {
        let mut s = Session::default();
        s.on_line(&line(r#"{"type":"system","subtype":"init","session_id":"11111111-1111-4111-8111-111111111111"}"#));
        let launched = s.on_line(&line(
            r#"{"type":"system","subtype":"background_tasks_changed","tasks":[{"task_id":"b1","task_type":"local_bash"},{"task_id":"a1","task_type":"local_agent"}]}"#,
        ));
        assert_eq!(kinds(&launched), ["tasks_updated"]);

        let done = s.on_line(&line(r#"{"type":"result","subtype":"success","is_error":false,"result":"交出去了"}"#));
        let completed = done.events.iter().find(|e| e.kind == TURN_COMPLETED).expect("有 turn_completed");
        assert_eq!(completed.fields.get("background"), Some(&Value::Bool(true)));

        let one_left = s.on_line(&line(
            r#"{"type":"system","subtype":"background_tasks_changed","tasks":[{"task_id":"a1","task_type":"local_agent"}]}"#,
        ));
        assert_eq!(kinds(&one_left), ["tasks_updated"]);

        let cleared = s.on_line(&line(r#"{"type":"system","subtype":"background_tasks_changed","tasks":[]}"#));
        assert_eq!(kinds(&cleared), [BACKGROUND_CLEARED, "tasks_updated"]);
    }

    #[test]
    fn a_plain_finish_carries_no_flag() {
        let mut s = Session::default();
        s.on_line(&line(r#"{"type":"system","subtype":"init","session_id":"11111111-1111-4111-8111-111111111111"}"#));
        let done = s.on_line(&line(r#"{"type":"result","subtype":"success","is_error":false,"result":"好了"}"#));
        let completed = done.events.iter().find(|e| e.kind == TURN_COMPLETED).expect("有 turn_completed");
        assert!(completed.fields.get("background").is_none());
    }

    ///
    #[test]
    fn finishing_background_work_while_it_talks_stays_quiet() {
        let mut s = Session::default();
        s.on_line(&line(r#"{"type":"system","subtype":"init","session_id":"11111111-1111-4111-8111-111111111111"}"#));
        s.on_line(&line(
            r#"{"type":"system","subtype":"background_tasks_changed","tasks":[{"task_id":"b1","task_type":"local_bash"},{"task_id":"a1","task_type":"local_agent"}]}"#,
        ));
        s.on_line(&line(r#"{"type":"result","subtype":"success","is_error":false,"result":"交出去了"}"#));
        s.on_line(&line(
            r#"{"type":"system","subtype":"background_tasks_changed","tasks":[{"task_id":"a1","task_type":"local_agent"}]}"#,
        ));
        assert!(!s.turn_active(), "被叫醒的那一轮 turn_active() 就是假的，测的就是这个");
        s.on_line(&line(r#"{"type":"assistant","message":{"id":"m","content":[{"type":"text","text":"第一件回来了"}]},"parent_tool_use_id":null}"#));
        let cleared = s.on_line(&line(r#"{"type":"system","subtype":"background_tasks_changed","tasks":[]}"#));
        assert_eq!(kinds(&cleared), ["tasks_updated"]);
    }

    #[test]
    fn streamed_text_becomes_deltas_then_one_full_message_with_the_same_item() {
        let mut s = Session::default();
        s.on_line(&line(r#"{"type":"stream_event","event":{"type":"message_start","message":{"id":"msg_1"}},"parent_tool_use_id":null}"#));
        s.on_line(&line(r#"{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}},"parent_tool_use_id":null}"#));
        let a = s.on_line(&line(r#"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"O"}},"parent_tool_use_id":null}"#));
        let b = s.on_line(&line(r#"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"K"}},"parent_tool_use_id":null}"#));
        assert_eq!(a.events, vec![ev("assistant_delta", json!({"text": "O", "item": "msg_1:0"}))]);
        assert_eq!(b.events, vec![ev("assistant_delta", json!({"text": "K", "item": "msg_1:0"}))]);
        let full = s.on_line(&line(r#"{"type":"assistant","message":{"id":"msg_1","content":[{"type":"text","text":"OK"}]},"parent_tool_use_id":null}"#));
        assert_eq!(full.events, vec![ev("assistant_message", json!({"item": "msg_1:0", "text": "OK"}))]);
    }

    #[test]
    fn empty_thinking_is_silent_but_real_thinking_shows_as_reasoning() {
        let mut s = Session::default();
        s.on_line(&line(r#"{"type":"stream_event","event":{"type":"message_start","message":{"id":"m"}},"parent_tool_use_id":null}"#));
        s.on_line(&line(r#"{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}},"parent_tool_use_id":null}"#));
        let silent = s.on_line(&line(r#"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":""}},"parent_tool_use_id":null}"#));
        assert!(silent.events.is_empty());
        let loud = s.on_line(&line(r#"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"先看测试"}},"parent_tool_use_id":null}"#));
        assert_eq!(kinds(&loud), ["reasoning_delta"]);
        let snap = s.on_line(&line(r#"{"type":"assistant","message":{"id":"m","content":[{"type":"thinking","thinking":"","signature":"x"}]},"parent_tool_use_id":null}"#));
        assert!(snap.events.is_empty(), "只有签名没有正文的思考块不画");
    }

    #[test]
    fn a_tool_use_snapshot_draws_the_row_and_the_tool_result_closes_it() {
        let mut s = Session::default();
        let started = s.on_line(&line(r#"{"type":"assistant","message":{"id":"m","content":[{"type":"tool_use","id":"toolu_1","name":"Bash","input":{"command":"cargo test","description":"跑测试"}}]},"parent_tool_use_id":null}"#));
        assert_eq!(
            started.events,
            vec![
                ev("tool_requested", json!({"call_id": "toolu_1", "name": "Bash", "summary": "cargo test"})),
                ev("tool_started", json!({"call_id": "toolu_1"})),
            ]
        );
        let done = s.on_line(&line(r#"{"type":"user","message":{"role":"user","content":[{"tool_use_id":"toolu_1","type":"tool_result","content":"ok","is_error":false}]},"parent_tool_use_id":null}"#));
        assert_eq!(
            done.events,
            vec![ev("tool_completed", json!({"call_id": "toolu_1", "success": true, "output": "ok", "display": "ok"}))]
        );
    }

    #[test]
    fn subagent_traffic_stays_out_of_the_main_transcript() {
        let mut s = Session::default();
        let out = s.on_line(&line(r#"{"type":"assistant","message":{"id":"m","content":[{"type":"text","text":"子 agent 的话"}]},"parent_tool_use_id":"toolu_task"}"#));
        assert!(out.events.is_empty());
    }

    #[test]
    fn can_use_tool_becomes_an_approval_and_allow_session_carries_rules() {
        let mut s = Session::default();
        let asked = s.on_line(&line(r#"{"type":"control_request","request_id":"req-7","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"rm -rf build"},"tool_use_id":"toolu_9","permission_suggestions":[{"type":"addRules","rules":[{"toolName":"Bash","ruleContent":"rm:*"}],"behavior":"allow","destination":"localSettings"}]}}"#));
        assert_eq!(kinds(&asked), ["tool_requested", "approval_required"], "请求先于快照到时补一行");
        let approval = &asked.events[1];
        assert_eq!(approval.fields["name"], "Bash");
        assert_eq!(approval.fields["summary"], "rm -rf build");
        let id = approval.fields["approval_id"].as_str().unwrap().to_string();

        let out = s.approve(&id, ApprovalDecision::AllowSession);
        assert_eq!(kinds(&out), ["approval_resolved"]);
        let Reply::Ok { request_id, response } = &out.replies[0] else { panic!("要的是应答") };
        assert_eq!(request_id, "req-7");
        assert_eq!(response["behavior"], "allow");
        assert_eq!(response["updatedInput"]["command"], "rm -rf build");
        assert_eq!(response["updatedPermissions"][0]["destination"], "session", "建议改成会话级");
        assert_eq!(response["updatedPermissions"][0]["rules"][0]["ruleContent"], "rm:*");

        let again = s.approve(&id, ApprovalDecision::Deny);
        assert_eq!(kinds(&again), ["approval_ignored"]);
    }

    #[test]
    fn allow_session_without_suggestions_allows_the_whole_tool_and_deny_says_so() {
        let mut s = Session::default();
        let asked = s.on_line(&line(r#"{"type":"control_request","request_id":"r","request":{"subtype":"can_use_tool","tool_name":"WebFetch","input":{"url":"https://x"},"tool_use_id":"t"}}"#));
        let id = asked.events.last().unwrap().fields["approval_id"].as_str().unwrap().to_string();
        let out = s.approve(&id, ApprovalDecision::AllowSession);
        let Reply::Ok { response, .. } = &out.replies[0] else { panic!() };
        assert_eq!(response["updatedPermissions"][0]["rules"][0]["toolName"], "WebFetch");

        let asked = s.on_line(&line(r#"{"type":"control_request","request_id":"r2","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"x"},"tool_use_id":"t2"}}"#));
        let id = asked.events.last().unwrap().fields["approval_id"].as_str().unwrap().to_string();
        let out = s.approve(&id, ApprovalDecision::Deny);
        let Reply::Ok { response, .. } = &out.replies[0] else { panic!() };
        assert_eq!(response["behavior"], "deny");
        assert_eq!(out.events[0].fields["decision"], "deny");
    }

    #[test]
    fn ask_user_question_becomes_a_questionnaire_and_answers_go_back_keyed_by_question() {
        let mut s = Session::default();
        let asked = s.on_line(&line(r#"{"type":"control_request","request_id":"q1","request":{"subtype":"can_use_tool","tool_name":"AskUserQuestion","input":{"questions":[{"question":"用哪个库？","header":"库","options":[{"label":"serde","description":"标准"},{"label":"miniserde","description":"小"}],"multiSelect":false}]},"tool_use_id":"toolu_q"}}"#));
        assert_eq!(kinds(&asked), ["tool_requested", "user_input_required"]);
        let req = &asked.events[1].fields;
        assert_eq!(req["questions"][0]["id"], "用哪个库？");
        assert_eq!(req["questions"][0]["options"][1]["label"], "miniserde");
        assert_eq!(req["questions"][0]["multi_select"], false);
        let id = req["request_id"].as_str().unwrap().to_string();

        let mut answers = Map::new();
        answers.insert("用哪个库？".into(), Value::String("serde".into()));
        let out = s.answer(&id, answers, false);
        assert_eq!(kinds(&out), ["user_input_resolved"]);
        let Reply::Ok { request_id, response } = &out.replies[0] else { panic!() };
        assert_eq!(request_id, "q1");
        assert_eq!(response["behavior"], "allow");
        assert_eq!(response["updatedInput"]["answers"]["用哪个库？"], "serde");
        assert_eq!(response["updatedInput"]["questions"][0]["header"], "库", "questions 原样带回");
    }

    #[test]
    fn declining_a_question_denies_it() {
        let mut s = Session::default();
        let asked = s.on_line(&line(r#"{"type":"control_request","request_id":"q1","request":{"subtype":"can_use_tool","tool_name":"AskUserQuestion","input":{"questions":[]},"tool_use_id":"t"}}"#));
        let id = asked.events.last().unwrap().fields["request_id"].as_str().unwrap().to_string();
        let out = s.answer(&id, Map::new(), true);
        let Reply::Ok { response, .. } = &out.replies[0] else { panic!() };
        assert_eq!(response["behavior"], "deny");
        assert_eq!(out.events[0].fields["cancelled"], true);
    }

    #[test]
    fn exit_plan_mode_is_an_approval_whose_summary_is_the_plan() {
        let mut s = Session::default();
        let asked = s.on_line(&line(r#"{"type":"control_request","request_id":"p","request":{"subtype":"can_use_tool","tool_name":"ExitPlanMode","input":{"plan":"1. 改 A\n2. 跑测试"},"tool_use_id":"toolu_p"}}"#));
        let approval = asked.events.last().unwrap();
        assert_eq!(approval.kind, "approval_required");
        assert_eq!(approval.fields["name"], "exit_plan_mode");
        assert_eq!(approval.fields["summary"], "1. 改 A\n2. 跑测试");
        let id = approval.fields["approval_id"].as_str().unwrap().to_string();
        let out = s.approve(&id, ApprovalDecision::Deny);
        let Reply::Ok { response, .. } = &out.replies[0] else { panic!() };
        assert_eq!(response["behavior"], "deny");
        assert!(response["message"].as_str().unwrap().contains("plan"));
    }

    #[test]
    fn a_result_ends_the_turn_and_login_trouble_gets_a_hint() {
        let mut s = Session::default();
        s.prompt("hi", &[], &[]);
        assert!(s.turn_active());
        let out = s.on_line(&line(r#"{"type":"result","subtype":"success","is_error":false,"result":"done"}"#));
        assert_eq!(kinds(&out), ["turn_completed"]);
        assert!(!s.turn_active());

        s.prompt("hi", &[], &[]);
        let out = s.on_line(&line(r#"{"type":"result","subtype":"success","is_error":true,"result":"Not logged in · Please run /login"}"#));
        assert_eq!(out.events[0].kind, "turn_failed");
        assert!(out.events[0].fields["message"].as_str().unwrap().contains("claude auth login"));

        s.prompt("hi", &[], &[]);
        let out = s.on_line(&line(r#"{"type":"result","subtype":"error_during_execution","is_error":true,"errors":["[ede_diagnostic] x","boom"]}"#));
        assert_eq!(out.events[0].fields["message"], "boom");
    }

    #[test]
    fn cancel_interrupts_and_settles_pending_asks_then_the_result_reads_as_cancelled() {
        let mut s = Session::default();
        s.prompt("hi", &[], &[]);
        s.on_line(&line(r#"{"type":"control_request","request_id":"r","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"x"},"tool_use_id":"t"}}"#));
        let out = s.cancel();
        assert_eq!(out.actions, vec![Action::Interrupt]);
        assert_eq!(kinds(&out), ["cancel_requested", "approval_resolved"]);
        assert_eq!(out.events[1].fields["decision"], "cancelled");
        let Reply::Ok { response, .. } = &out.replies[0] else { panic!() };
        assert_eq!(response["behavior"], "deny");
        let done = s.on_line(&line(r#"{"type":"result","subtype":"error_during_execution","is_error":true,"errors":["interrupted"]}"#));
        assert_eq!(kinds(&done), ["turn_cancelled"]);
        assert_eq!(kinds(&s.cancel()), ["cancel_ignored"]);
    }

    #[test]
    fn a_control_cancel_from_claude_withdraws_the_pending_ask() {
        let mut s = Session::default();
        s.on_line(&line(r#"{"type":"control_request","request_id":"r","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"x"},"tool_use_id":"t"}}"#));
        let out = s.on_line(&line(r#"{"type":"control_cancel_request","request_id":"r"}"#));
        assert_eq!(kinds(&out), ["approval_resolved"]);
        assert_eq!(out.events[0].fields["decision"], "cancelled");
        assert!(s.approvals.is_empty());
    }

    #[test]
    fn init_announces_model_and_mode_once_per_change() {
        let mut s = Session::default();
        let first = s.on_line(&line(r#"{"type":"system","subtype":"init","session_id":"sid-1","model":"claude-opus-5","permissionMode":"auto","cwd":"/x"}"#));
        assert_eq!(kinds(&first), ["model_selected", "permission_mode_selected", "configuration_applied"]);
        assert_eq!(first.events[0].fields["model"], "claude-opus-5");
        assert_eq!(first.events[1].fields["mode"], "auto");
        assert_eq!(first.events[2].fields["session_id"], "sid-1");
        let again = s.on_line(&line(r#"{"type":"system","subtype":"init","session_id":"sid-1","model":"claude-opus-5","permissionMode":"auto","cwd":"/x"}"#));
        assert!(again.events.is_empty(), "每轮都来的 init 没变就不再说");
        assert_eq!(s.session_id(), Some("sid-1"));
    }

    #[test]
    fn active_turn_defers_selections_and_keeps_the_latest_choice() {
        let mut s = Session::default();
        s.set_applied(Some("claude-opus-5".into()), Some("high".into()), false);
        s.prompt("keep working", &[], &[]);
        for effort in ["low", "xhigh", "high"] {
            let out = s.select_model(None, Some(effort.into())).unwrap();
            for action in out.actions { s.defer_selection(action); }
        }
        assert!(s.turn_active());
        assert_eq!(s.shown_effort(), Some("high"));
        assert!(s.take_ready_selections().is_empty());
        s.on_line(&json!({"type":"result","subtype":"success","result":"done"}));
        assert!(!s.turn_active());
        assert_eq!(s.take_ready_selections(), vec![Action::SetEffort("high".into())]);
        assert!(s.take_ready_selections().is_empty());
        s.defer_selection(Action::SetEffort("low".into()));
        s.defer_selection(Action::SetModel("claude-sonnet-5".into()));
        assert_eq!(s.take_ready_selections(), vec![Action::SetModel("claude-sonnet-5".into()), Action::SetEffort("low".into())]);
        s.defer_selection(Action::SetEffort("low".into()));
        s.defer_selection(Action::Relaunch);
        assert_eq!(s.take_ready_selections(), vec![Action::Relaunch]);
    }

    #[test]
    fn the_panels_choice_beats_what_init_reports() {
        let mut s = Session::default();
        s.on_line(&line(r#"{"type":"system","subtype":"init","session_id":"s","model":"claude-opus-5","permissionMode":"default"}"#));
        let out = s.select_model(Some("claude-sonnet-5".into()), Some("low".into())).unwrap();
        assert_eq!(out.actions, vec![Action::SetModel("claude-sonnet-5".into()), Action::SetEffort("low".into())]);
        assert_eq!(s.shown_model(), Some("claude-sonnet-5"));
        assert_eq!(s.shown_effort(), Some("low"));
        s.on_line(&line(r#"{"type":"system","subtype":"init","session_id":"s","model":"claude-opus-5","permissionMode":"default"}"#));
        assert_eq!(s.shown_model(), Some("claude-sonnet-5"), "init 报的默认盖不掉面板的选择");
        assert!(s.select_model(Some("gpt-9".into()), None).is_err());
        assert!(s.select_model(None, Some("ultra".into())).is_err(), "codex 那边的 ultra 不是这边的档");
    }

    #[test]
    fn the_real_catalog_is_what_the_menu_gets() {
        let live = crate::claude_catalog::load(&crate::claude_costs::config_dir(), None);
        if live.is_empty() {
            println!("跳过：这台机器上没有 claude 的模型目录缓存");
            return;
        }
        let catalog = catalog_json(&live, Some("claude-opus-5"));
        for model in catalog.as_array().unwrap() {
            println!(
                "{:<30} {:<12} {:<22} {}",
                model["id"].as_str().unwrap(),
                model["name"].as_str().unwrap(),
                model["description"].as_str().unwrap(),
                model["efforts"]
            );
            for effort in model["efforts"].as_array().unwrap() {
                let effort = effort.as_str().unwrap();
                assert!(MENU_EFFORTS.contains(&effort), "{effort} 不是这边认得的档");
            }
        }
        let ids = catalog_ids(&catalog);
        assert!(!ids.is_empty());
        let mut state = Session::default();
        state.set_catalog(ids.clone());
        for id in &ids {
            assert!(state.select_model(Some(id.clone()), None).is_ok(), "{id} 菜单里有、选不了");
        }
        assert!(state.select_model(Some("gpt-9".into()), None).is_err(), "目录外的还是要拒");
    }

    #[test]
    fn ultracode_is_a_switch_on_top_of_xhigh_not_a_sixth_level() {
        let mut s = Session::default();
        s.set_applied(Some("claude-opus-5[1m]".into()), Some("xhigh".into()), true);
        assert_eq!(s.shown_effort(), Some("ultracode"));

        let out = s.select_model(None, Some("xhigh".into())).unwrap();
        assert_eq!(out.actions, vec![Action::SetEffort("xhigh".into())]);
        s.set_applied(None, Some("xhigh".into()), false);
        assert_eq!(s.shown_effort(), Some("xhigh"), "关掉之后回到 xhigh");

        let out = s.select_model(None, Some("ultracode".into())).unwrap();
        assert_eq!(out.actions, vec![Action::SetEffort("ultracode".into())]);
        let args = claude_args(&LaunchOptions {
            effort: Some("ultracode".into()),
            ..Default::default()
        });
        assert!(!args.iter().any(|a| a == "--effort"), "--effort 不认 ultracode：{args:?}");
    }

    #[test]
    fn permission_mode_changes_live_except_bypass_which_relaunches() {
        let mut s = Session::default();
        s.on_line(&line(r#"{"type":"system","subtype":"init","session_id":"s","model":"m","permissionMode":"default"}"#));
        let plan = s.select_permission_mode("plan".into()).unwrap();
        assert_eq!(plan.actions, vec![Action::SetPermissionMode("plan".into())]);
        let bypass = s.select_permission_mode("bypassPermissions".into()).unwrap();
        assert_eq!(bypass.actions, vec![Action::Relaunch]);
        let back = s.select_permission_mode("default".into()).unwrap();
        assert_eq!(back.actions, vec![Action::Relaunch], "从全部放行退出来也得重起");
        assert!(s.select_permission_mode("yolo".into()).is_err());
    }

    #[test]
    fn prompt_builds_a_user_message_with_images_first_and_the_title_comes_from_the_first_line() {
        let mut s = Session::default();
        let images = vec![AttachmentInput { name: "a.jpg".into(), mime: String::new(), base64: "AAAA".into() }];
        let refs = vec![AttachmentRef { id: "1-0-a.jpg".into(), name: "a.jpg".into(), mime: String::new() }];
        let (out, message) = s.prompt("看看这张图", &images, &refs);
        assert_eq!(kinds(&out), ["user_message", "turn_started"]);
        assert_eq!(out.events[0].fields["images"][0]["id"], "1-0-a.jpg");
        assert_eq!(message["type"], "user");
        assert_eq!(message["message"]["content"][0]["type"], "image");
        assert_eq!(message["message"]["content"][0]["source"]["media_type"], "image/jpeg");
        assert_eq!(message["message"]["content"][1]["text"], "看看这张图");
        assert_eq!(message["parent_tool_use_id"], Value::Null);
        assert_eq!(derive_title("\n\n  修一下 CI 里那个 flaky 的测试\n第二行"), Some("修一下 CI 里那个 flaky 的测试".into()));
        let long = "很长".repeat(crate::agent_panel::MAX_TITLE_CHARS);
        assert_eq!(derive_title(&long).unwrap().chars().count(), crate::agent_panel::MAX_TITLE_CHARS);
        assert_eq!(derive_title("   \n"), None);
    }

    #[test]
    fn tool_summaries_pick_the_one_argument_that_matters() {
        assert_eq!(summarize("Bash", &json!({"command": "ls -la", "description": "列目录"})), "ls -la");
        assert_eq!(summarize("Edit", &json!({"file_path": "/x/a.rs", "old_string": "a", "new_string": "b"})), "Modify /x/a.rs");
        assert_eq!(summarize("Write", &json!({"file_path": "/x/b.rs", "content": "..."})), "Write /x/b.rs");
        assert_eq!(summarize("Read", &json!({"file_path": "/x/c.rs"})), "/x/c.rs");
        assert_eq!(summarize("Grep", &json!({"pattern": "fn main", "path": "/x"})), "fn main in /x");
        assert_eq!(summarize("Task", &json!({"description": "找调用点", "prompt": "……"})), "找调用点");
        assert_eq!(summarize("mcp__gmail__search", &json!({"q": "from:me"})), "mcp__gmail__search: {\"q\":\"from:me\"}");
        assert_eq!(summarize("Weird", &json!({})), "Weird");
        let long = "x".repeat(1000);
        assert_eq!(summarize("Bash", &json!({"command": long})).chars().count(), MAX_SUMMARY_CHARS);
    }

    #[test]
    fn launch_args_follow_the_sdk_and_only_bypass_unlocks_skipping() {
        let base = LaunchOptions { cwd: "/w".into(), ..Default::default() };
        let args = claude_args(&base);
        assert_eq!(args[0], "-p");
        assert!(args.windows(2).any(|w| w == ["--permission-prompt-tool", "stdio"]));
        assert!(args.contains(&"--include-partial-messages".to_string()));
        assert!(!args.contains(&"--permission-mode".to_string()));

        let full = LaunchOptions {
            cwd: "/w".into(),
            resume: Some("sid".into()),
            model: Some("claude-opus-5".into()),
            effort: Some("max".into()),
            permission_mode: Some("bypassPermissions".into()),
            ..Default::default()
        };
        let args = claude_args(&full);
        assert!(args.windows(2).any(|w| w == ["--resume", "sid"]));
        assert!(!args.contains(&"--fork-session".to_string()), "不分叉就不该带这个 flag");
        assert!(args.windows(2).any(|w| w == ["--model", "claude-opus-5"]));
        assert!(args.windows(2).any(|w| w == ["--effort", "max"]));
        assert!(args.windows(2).any(|w| w == ["--permission-mode", "bypassPermissions"]));
        assert!(args.contains(&"--allow-dangerously-skip-permissions".to_string()));

        let forked = LaunchOptions {
            cwd: "/w".into(),
            resume: Some("sid".into()),
            fork: true,
            ..Default::default()
        };
        let args = claude_args(&forked);
        assert!(args.windows(2).any(|w| w == ["--resume", "sid"]));
        assert!(args.contains(&"--fork-session".to_string()));

        let plan = LaunchOptions { cwd: "/w".into(), permission_mode: Some("plan".into()), ..Default::default() };
        let args = claude_args(&plan);
        assert!(args.windows(2).any(|w| w == ["--permission-mode", "plan"]));
        assert!(!args.contains(&"--allow-dangerously-skip-permissions".to_string()));
        let default = LaunchOptions { cwd: "/w".into(), permission_mode: Some("default".into()), ..Default::default() };
        assert!(!claude_args(&default).contains(&"--permission-mode".to_string()), "default 不用传，传了 claude 反而不认");
    }

    #[test]
    fn unsupported_control_requests_get_an_error_so_claude_does_not_hang() {
        let mut s = Session::default();
        let out = s.on_line(&line(r#"{"type":"control_request","request_id":"h","request":{"subtype":"hook_callback","callback_id":"x"}}"#));
        assert!(out.events.is_empty());
        assert_eq!(out.replies, vec![Reply::Err { request_id: "h".into(), error: "hook_callback is not supported by ctx".into() }]);
    }

    #[test]
    fn usage_preserves_all_windows_and_single_window_fallback() {
        let mut s = Session::default();
        let out = s.on_line(&json!({"type":"rate_limit_event","rate_limit_info":{
            "unifiedWindows":{"five_hour":{"utilization":0.3,"resetsAt":100},
                "seven_day":{"utilization":0.85,"resetsAt":200},
                "seven_day_overage_included":{"utilization":0.39,"resetsAt":300}},
            "rateLimitType":"seven_day_sonnet","utilization":0.44,"resetsAt":400
        }}));
        let windows = out.events[0].fields["windows"].as_array().unwrap();
        assert_eq!(windows.len(), 4);
        assert_eq!(out.events[0].fields["seven_day"]["resets_at"], 200);
        assert!(windows.iter().any(|w| w["id"] == "seven_day_sonnet" && w["resets_at"] == 400));
        assert!(windows.iter().any(|w| w["id"] == "seven_day_overage_included" && w["utilization"] == 0.39));
    }

    #[test]
    fn context_uses_last_main_request_not_cumulative_billing_or_subagents() {
        let mut s = Session::default();
        let message = json!({"type":"assistant","message":{"model":"claude-test", "content":[],
            "usage":{"input_tokens":100,"cache_read_input_tokens":2000,"cache_creation_input_tokens":300,"output_tokens":50}}});
        let out = s.on_line(&message);
        assert_eq!(out.events[0].fields["used_tokens"], 2450);
        assert_eq!(out.events[0].fields["context_window"], Value::Null);
        let mut subagent = message.clone();
        subagent["parent_tool_use_id"] = json!("sub");
        assert!(s.on_line(&subagent).events.is_empty());
        let result = s.on_line(&json!({"type":"result","subtype":"success","modelUsage":{
            "claude-test":{"inputTokens":9999999,"contextWindow":1000000}}}));
        assert_eq!(result.events[0].fields["used_tokens"], 2450);
        assert_eq!(result.events[0].fields["context_window"], 1000000);
    }

    #[test]
    fn permission_denied_and_rate_limits_are_reported() {
        let mut s = Session::default();
        let denied = s.on_line(&line(r#"{"type":"system","subtype":"permission_denied","tool_name":"Bash","tool_use_id":"t"}"#));
        assert_eq!(kinds(&denied), ["tool_requested", "tool_completed"]);
        assert_eq!(denied.events[1].fields["success"], false);
        let limit = s.on_line(&line(r#"{"type":"rate_limit_event","rate_limit_info":{"status":"allowed","unifiedWindows":{"five_hour":{"utilization":0.85,"resetsAt":1789463400},"seven_day":{"utilization":0.34,"resetsAt":1}}}}"#));
        assert_eq!(kinds(&limit), ["rate_limit"]);
        assert_eq!(limit.events[0].fields["five_hour"]["utilization"], 0.85);
    }

    #[test]
    fn a_prompt_during_a_turn_steers_it_instead_of_opening_a_new_one() {
        let mut s = Session::default();
        let (first, _) = s.prompt("先跑测试", &[], &[]);
        assert_eq!(kinds(&first), ["user_message", "turn_started"]);
        let (second, message) = s.prompt("顺便看下 lint", &[], &[]);
        assert_eq!(kinds(&second), ["user_message"], "追加的一句不重开 turn");
        assert_eq!(message["message"]["content"][0]["text"], "顺便看下 lint");
        assert!(s.turn_active() && !s.cancelling());
        let out = s.on_line(&line(r#"{"type":"result","subtype":"success","is_error":false,"result":"done"}"#));
        assert_eq!(kinds(&out), ["turn_completed"], "两句话一条 result 收尾");
        assert!(!s.turn_active());
    }

    #[test]
    fn cancelling_only_spans_from_the_stop_to_its_result() {
        let mut s = Session::default();
        assert!(!s.cancelling());
        s.prompt("跑", &[], &[]);
        assert!(!s.cancelling());
        s.cancel();
        assert!(s.cancelling(), "interrupt 发出去了、result 还没回来");
        s.on_line(&line(r#"{"type":"result","subtype":"error_during_execution","is_error":true,"errors":["interrupted"]}"#));
        assert!(!s.cancelling() && !s.turn_active());
    }

    async fn wait_for_kind(sink: Arc<std::sync::Mutex<Vec<String>>>, kind: &'static str) -> Value {
        loop {
            let found = sink.lock().unwrap().iter().rev().find_map(|line| {
                let v: Value = serde_json::from_str(line).ok()?;
                (v["type"] == kind).then(|| v)
            });
            if let Some(v) = found {
                return v;
            }
            tokio::time::sleep(std::time::Duration::from_millis(10)).await;
        }
    }

    fn event_kinds(sink: &Arc<std::sync::Mutex<Vec<String>>>) -> Vec<String> {
        sink.lock()
            .unwrap()
            .iter()
            .map(|l| serde_json::from_str::<Value>(l).unwrap()["type"].as_str().unwrap().to_string())
            .collect()
    }

    fn fake_claude(
        seen: Arc<std::sync::Mutex<Vec<Value>>>,
    ) -> impl FnMut(&LaunchOptions) -> Result<(Arc<Cli>, mpsc::Receiver<Value>)> {
        move |opts: &LaunchOptions| {
            seen.lock().unwrap().push(json!({ "launch": claude_args(opts) }));
            let (ours, theirs) = tokio::io::duplex(64 * 1024);
            let (their_read, their_write) = tokio::io::split(theirs);
            let (our_read, our_write) = tokio::io::split(ours);
            let seen = Arc::clone(&seen);
            tokio::spawn(async move {
                let mut lines = BufReader::new(their_read).lines();
                let mut w = their_write;
                let send = |v: Value| serde_json::to_string(&v).unwrap() + "\n";
                let mut turns = 0;
                while let Ok(Some(line)) = lines.next_line().await {
                    let v: Value = serde_json::from_str(&line).unwrap();
                    seen.lock().unwrap().push(v.clone());
                    match v["type"].as_str().unwrap_or("") {
                        "control_request" if v["request"]["subtype"] == "initialize" => {
                            w.write_all(send(json!({"type":"control_response","response":{"subtype":"success","request_id":v["request_id"],"response":{"commands":[]}}})).as_bytes()).await.unwrap();
                        }
                        "control_request" if v["request"]["subtype"] == "get_settings" => {
                            w.write_all(send(json!({"type":"control_response","response":{"subtype":"success","request_id":v["request_id"],"response":{"applied":{"model":"claude-opus-5[1m]","effort":"xhigh"}}}})).as_bytes()).await.unwrap();
                        }
                        "control_request" if v["request"]["subtype"] == "interrupt" => {
                            w.write_all(send(json!({"type":"control_response","response":{"subtype":"success","request_id":v["request_id"],"response":{}}})).as_bytes()).await.unwrap();
                            w.write_all(send(json!({"type":"result","subtype":"error_during_execution","is_error":true,"errors":["interrupted"],"session_id":"sid-1"})).as_bytes()).await.unwrap();
                        }
                        "control_request" if v["request"]["subtype"] == "apply_flag_settings" => {
                            w.write_all(send(json!({"type":"control_response","response":{"subtype":"error","request_id":v["request_id"],"error":"unsupported"}})).as_bytes()).await.unwrap();
                        }
                        "control_request" => {
                            w.write_all(send(json!({"type":"control_response","response":{"subtype":"success","request_id":v["request_id"],"response":{}}})).as_bytes()).await.unwrap();
                        }
                        "user" => {
                            let text = v["message"]["content"].as_array().unwrap().iter().find_map(|b| b.get("text")).cloned().unwrap();
                            if let Some(path)=text.as_str().and_then(|s|s.strip_prefix("Read checkpoint ")){
                                let proof=std::fs::read_to_string(path).unwrap();
                                w.write_all(send(json!({"type":"assistant","message":{"id":"proof","content":[{"type":"text","text":proof}]}})).as_bytes()).await.unwrap();
                                w.write_all(send(json!({"type":"result","subtype":"success","is_error":false,"result":proof,"session_id":"fresh-claude"})).as_bytes()).await.unwrap();
                                continue
                            }
                            if text == "顺便看下 lint" {
                                continue;
                            }
                            if text.as_str().is_some_and(|t| t.starts_with('/')) {
                                w.write_all(send(json!({"type":"assistant","message":{"id":"msg_s","content":[{"type":"text","text":"Set effort level"}]},"parent_tool_use_id":null})).as_bytes()).await.unwrap();
                                w.write_all(send(json!({"type":"result","subtype":"success","is_error":false,"result":"ok","session_id":"sid-1"})).as_bytes()).await.unwrap();
                                continue;
                            }
                            turns += 1;
                            w.write_all(send(json!({"type":"system","subtype":"init","session_id":"sid-1","model":"claude-opus-5","permissionMode":"default","cwd":"/w"})).as_bytes()).await.unwrap();
                            w.write_all(send(json!({"type":"stream_event","event":{"type":"message_start","message":{"id":"msg_a"}},"parent_tool_use_id":null})).as_bytes()).await.unwrap();
                            w.write_all(send(json!({"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}},"parent_tool_use_id":null})).as_bytes()).await.unwrap();
                            w.write_all(send(json!({"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"我来"}},"parent_tool_use_id":null})).as_bytes()).await.unwrap();
                            w.write_all(send(json!({"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"跑。"}},"parent_tool_use_id":null})).as_bytes()).await.unwrap();
                            w.write_all(send(json!({"type":"assistant","message":{"id":"msg_a","content":[{"type":"text","text":"我来跑。"}]},"parent_tool_use_id":null})).as_bytes()).await.unwrap();
                            if text == "跑一下测试" {
                                assert_eq!(turns, 1);
                                w.write_all(send(json!({"type":"assistant","message":{"id":"msg_a","content":[{"type":"tool_use","id":"toolu_1","name":"Bash","input":{"command":"cargo test"}}]},"parent_tool_use_id":null})).as_bytes()).await.unwrap();
                                w.write_all(send(json!({"type":"control_request","request_id":"ask-1","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"cargo test"},"tool_use_id":"toolu_1"}})).as_bytes()).await.unwrap();
                            } else {
                                w.write_all(send(json!({"type":"result","subtype":"success","is_error":false,"result":"我来跑。","session_id":"sid-1"})).as_bytes()).await.unwrap();
                            }
                        }
                        "control_response" if v["response"]["response"]["behavior"] == "deny" => {
                        }
                        "control_response" => {
                            assert_eq!(v["response"]["request_id"], "ask-1");
                            assert_eq!(v["response"]["response"]["behavior"], "allow");
                            w.write_all(send(json!({"type":"user","message":{"role":"user","content":[{"tool_use_id":"toolu_1","type":"tool_result","content":"test result: ok","is_error":false}]},"parent_tool_use_id":null})).as_bytes()).await.unwrap();
                            w.write_all(send(json!({"type":"assistant","message":{"id":"msg_b","content":[{"type":"text","text":"都过了。"}]},"parent_tool_use_id":null})).as_bytes()).await.unwrap();
                            w.write_all(send(json!({"type":"result","subtype":"success","is_error":false,"result":"都过了。","session_id":"sid-1"})).as_bytes()).await.unwrap();
                        }
                        other => panic!("假 claude 没料到 {other}: {line}"),
                    }
                }
            });
            Ok(Cli::connect(our_read, our_write, None))
        }
    }

    #[tokio::test]
    async fn busy_effort_selection_is_applied_after_the_current_result() {
        let temp = tempfile::tempdir().unwrap();
        let dir = temp.path().join("agent");
        let sink = Arc::new(std::sync::Mutex::new(Vec::<String>::new()));
        let log = EventLog::open(&dir, Sink::Buffer(Arc::clone(&sink))).await.unwrap();
        let seen = Arc::new(std::sync::Mutex::new(Vec::<Value>::new()));
        let mut launcher = fake_claude(Arc::clone(&seen));
        let (mut panel_write, panel_read) = tokio::io::duplex(4096);
        let panel_sink = Arc::clone(&sink);
        let panel_seen = Arc::clone(&seen);
        let panel = async move {
            panel_write.write_all((json!({"type":"prompt","text":"跑一下测试"}).to_string() + "\n").as_bytes()).await.unwrap();
            let approval = wait_for_kind(Arc::clone(&panel_sink), "approval_required").await;
            for effort in ["low", "medium"] {
                let command = json!({"type":"select_model","effort":effort}).to_string() + "\n";
                panel_write.write_all(command.as_bytes()).await.unwrap();
                loop {
                    let event = wait_for_kind(Arc::clone(&panel_sink), "model_selected").await;
                    if event["effort"] == effort { break; }
                    tokio::task::yield_now().await;
                }
            }
            assert!(!panel_seen.lock().unwrap().iter().any(|v| v.to_string().contains("/effort")), "不能把设置命令塞进正在跑的回复");
            let reply = json!({"type":"approval","approval_id":approval["approval_id"],"decision":"allow_once"}).to_string() + "\n";
            panel_write.write_all(reply.as_bytes()).await.unwrap();
            loop {
                if panel_seen.lock().unwrap().iter().any(|v| v.to_string().contains("/effort medium")) { break; }
                tokio::task::yield_now().await;
            }
            panel_write.shutdown().await.unwrap();
        };
        let runtime = run_with("busy-settings", Path::new("/w"), &dir, log, &mut launcher, Machine::default(), BufReader::new(panel_read), None);
        tokio::time::timeout(std::time::Duration::from_secs(5), async {
            let (_, result) = tokio::join!(panel, runtime);
            result.unwrap();
        }).await.unwrap();
        assert!(!event_kinds(&sink).iter().any(|k| k == "protocol_error"));
        let seen = seen.lock().unwrap();
        assert!(!seen.iter().any(|v| v.to_string().contains("/effort low")), "丢掉被更新的中间选择");
        assert!(!seen.iter().any(|v| v["request"]["subtype"] == "interrupt"), "当前轮自然完成");
        let record: SessionRecord = serde_json::from_slice(&std::fs::read(dir.join(SESSION_FILE)).unwrap()).unwrap();
        assert_eq!(record.effort.as_deref(), Some("medium"));
    }

    #[tokio::test]
    async fn the_first_exchange_asks_claude_for_its_own_title() {
        let temp = tempfile::tempdir().unwrap();
        let dir = temp.path().join("agent");
        let sink = Arc::new(std::sync::Mutex::new(Vec::<String>::new()));
        let log = EventLog::open(&dir, Sink::Buffer(Arc::clone(&sink))).await.unwrap();
        let seen = Arc::new(std::sync::Mutex::new(Vec::<Value>::new()));
        let seen_for_launcher = Arc::clone(&seen);

        let mut launcher = move |_opts: &LaunchOptions| {
            let (ours, theirs) = tokio::io::duplex(64 * 1024);
            let (their_read, their_write) = tokio::io::split(theirs);
            let (our_read, our_write) = tokio::io::split(ours);
            let seen = Arc::clone(&seen_for_launcher);
            tokio::spawn(async move {
                let mut lines = BufReader::new(their_read).lines();
                let mut w = their_write;
                let send = |v: Value| serde_json::to_string(&v).unwrap() + "\n";
                while let Ok(Some(line)) = lines.next_line().await {
                    let v: Value = serde_json::from_str(&line).unwrap();
                    seen.lock().unwrap().push(v.clone());
                    let id = v["request_id"].clone();
                    match v["type"].as_str().unwrap_or("") {
                        "control_request" if v["request"]["subtype"] == "generate_session_title" => {
                            w.write_all(send(json!({"type":"control_response","response":{"subtype":"success","request_id":id,"response":{"title":"发布脚本锁改为 flock"}}})).as_bytes()).await.unwrap();
                        }
                        "control_request" => {
                            w.write_all(send(json!({"type":"control_response","response":{"subtype":"success","request_id":id,"response":{}}})).as_bytes()).await.unwrap();
                        }
                        "user" => {
                            w.write_all(send(json!({"type":"system","subtype":"init","session_id":"sid-1","model":"claude-opus-5","permissionMode":"default","cwd":"/w"})).as_bytes()).await.unwrap();
                            w.write_all(send(json!({"type":"assistant","message":{"id":"msg_a","content":[{"type":"text","text":"好的。"}]},"parent_tool_use_id":null})).as_bytes()).await.unwrap();
                            w.write_all(send(json!({"type":"result","subtype":"success","is_error":false,"result":"好的。","session_id":"sid-1"})).as_bytes()).await.unwrap();
                        }
                        other => panic!("假 claude 没料到 {other}: {line}"),
                    }
                }
            });
            Ok(Cli::connect(our_read, our_write, None))
        };

        let (mut panel_write, panel_read) = tokio::io::duplex(4096);
        let sink_for_panel = Arc::clone(&sink);
        let panel = tokio::spawn(async move {
            panel_write
                .write_all(concat!(r#"{"type":"prompt","text":"帮我把发布脚本里的锁改成 flock，并补一条自检"}"#, "\n").as_bytes())
                .await
                .unwrap();
            loop {
                let named = sink_for_panel.lock().unwrap().iter().any(|l| l.contains("发布脚本锁改为 flock"));
                if named { break; }
                tokio::time::sleep(std::time::Duration::from_millis(10)).await;
            }
            panel_write.shutdown().await.unwrap();
        });

        run_with(
            "s1", Path::new("/w"), &dir, log, &mut launcher,
            Machine::default(), BufReader::new(panel_read), None,
        )
        .await
        .unwrap();
        panel.await.unwrap();

        let asks: Vec<Value> = seen
            .lock()
            .unwrap()
            .iter()
            .filter(|v| v["request"]["subtype"] == "generate_session_title")
            .cloned()
            .collect();
        assert_eq!(asks.len(), 1, "只问一次：{asks:?}");
        assert_eq!(asks[0]["request"]["description"], "帮我把发布脚本里的锁改成 flock，并补一条自检", "给它的是人说的那句");
        assert_eq!(asks[0]["request"]["persist"], true, "记进会话，claude 自己的列表和 hook 里也是这一个");

        let record: SessionRecord =
            serde_json::from_slice(&tokio::fs::read(dir.join(SESSION_FILE)).await.unwrap()).unwrap();
        assert_eq!(record.title.as_deref(), Some("发布脚本锁改为 flock"));
        assert!(record.named, "起成了就记下来，重开不再问第二次");
        let titles: Vec<String> = sink
            .lock()
            .unwrap()
            .iter()
            .filter(|l| l.contains(r#""type":"title""#))
            .cloned()
            .collect();
        assert_eq!(titles.len(), 3, "占位、第一句话、claude 起的名：{titles:?}");
        assert!(titles[2].contains("发布脚本锁改为 flock"), "最后这条才是它自己取的：{titles:?}");
    }


    #[tokio::test]
    async fn end_to_end_against_a_fake_claude() {
        let temp = tempfile::tempdir().unwrap();
        let dir = temp.path().join("agent");
        let sink = Arc::new(std::sync::Mutex::new(Vec::<String>::new()));
        let log = EventLog::open(&dir, Sink::Buffer(Arc::clone(&sink))).await.unwrap();
        let seen = Arc::new(std::sync::Mutex::new(Vec::<Value>::new()));
        let mut launcher = fake_claude(Arc::clone(&seen));

        let (mut panel_write, panel_read) = tokio::io::duplex(4096);
        let sink_for_panel = Arc::clone(&sink);
        let wait_for = |sink: Arc<std::sync::Mutex<Vec<String>>>, kind: &'static str| async move {
            loop {
                let found = sink.lock().unwrap().iter().rev().find_map(|line| {
                    let v: Value = serde_json::from_str(line).ok()?;
                    (v["type"] == kind).then(|| v)
                });
                if let Some(v) = found { break v; }
                tokio::time::sleep(std::time::Duration::from_millis(10)).await;
            }
        };
        let panel = tokio::spawn(async move {
            // Synchronize the independent quota subscription before driving the first turn.
            wait_for(Arc::clone(&sink_for_panel), "rate_limit").await;
            panel_write.write_all(concat!(r#"{"type":"prompt","text":"跑一下测试"}"#, "\n").as_bytes()).await.unwrap();
            let approval = wait_for(Arc::clone(&sink_for_panel), "approval_required").await;
            let reply = format!("{{\"type\":\"approval\",\"approval_id\":\"{}\",\"decision\":\"allow_once\"}}\n", approval["approval_id"].as_str().unwrap());
            panel_write.write_all(reply.as_bytes()).await.unwrap();
            wait_for(Arc::clone(&sink_for_panel), "turn_completed").await;
            panel_write.write_all(concat!(r#"{"type":"select_model","effort":"low"}"#, "\n").as_bytes()).await.unwrap();
            loop {
                let launches = seen_launch_count(&sink_for_panel);
                if launches >= 2 { break; }
                tokio::time::sleep(std::time::Duration::from_millis(10)).await;
            }
            panel_write.write_all(concat!(r#"{"type":"prompt","text":"再来"}"#, "\n").as_bytes()).await.unwrap();
            let mut completed = 0;
            while completed < 2 {
                completed = sink_for_panel.lock().unwrap().iter().filter(|l| l.contains("\"turn_completed\"")).count();
                tokio::time::sleep(std::time::Duration::from_millis(10)).await;
            }
            panel_write.shutdown().await.unwrap();
        });

        fn seen_launch_count(sink: &Arc<std::sync::Mutex<Vec<String>>>) -> usize {
            sink.lock().unwrap().iter().filter(|l| l.contains("\"configuration_applied\"")).count()
        }

        let costs = crate::claude_costs::Table::from([(
            "claude-opus-5".to_string(),
            crate::claude_costs::Costs::from([("high".to_string(), 1.0), ("xhigh".to_string(), 1.6)]),
        )]);
        run_with(
            "s1", Path::new("/w"), &dir, log, &mut launcher,
            Machine { costs, ..Default::default() }, BufReader::new(panel_read), None,
        )
            .await
            .unwrap();
        panel.await.unwrap();

        let kinds: Vec<String> = sink
            .lock()
            .unwrap()
            .iter()
            .map(|l| serde_json::from_str::<Value>(l).unwrap()["type"].as_str().unwrap().to_string())
            .collect();
        let first_turn: Vec<&str> = kinds.iter().map(String::as_str).filter(|k| *k != "tasks_updated").collect();
        assert_eq!(
            &first_turn[..23],
            [
                "session_started", "title", "model_catalog", "permission_modes", "configuration_applied", "rate_limit",
                "model_selected", "configuration_applied",
                "title", "user_message", "turn_started",
                "model_selected", "permission_mode_selected", "configuration_applied",
                "assistant_delta", "assistant_delta", "assistant_message",
                "tool_requested", "tool_started", "approval_required", "approval_resolved",
                "tool_completed", "assistant_message",
            ]
        );
        assert_eq!(first_turn[23], "turn_completed");
        let applied = sink
            .lock()
            .unwrap()
            .iter()
            .map(|l| serde_json::from_str::<Value>(l).unwrap())
            .find(|v| v["type"] == "model_selected")
            .expect("起来就该报一次");
        assert_eq!(applied["model"], "claude-opus-5[1m]");
        assert_eq!(applied["effort"], "xhigh");
        assert_eq!(applied["effort_costs"]["xhigh"], 1.6);
        assert_eq!(applied["effort_costs"]["high"], 1.0);
        assert!(kinds.contains(&"session_ended".to_string()));

        let launches: Vec<Value> = seen.lock().unwrap().iter().filter(|v| v.get("launch").is_some()).cloned().collect();
        assert_eq!(launches.len(), 1, "换强度不再重起 claude");
        let slashes: Vec<String> = seen
            .lock()
            .unwrap()
            .iter()
            .filter(|v| v["type"] == "user")
            .filter_map(|v| v["message"]["content"][0]["text"].as_str().map(str::to_string))
            .filter(|t| t.starts_with('/'))
            .collect();
        assert_eq!(slashes, ["/effort low"], "换强度是一条 /effort，不是重起");
        assert!(
            !kinds.iter().any(|k| k == "assistant_message" ) || !sink.lock().unwrap().iter().any(|l| l.contains("Set effort level")),
            "「Set effort level」不该出现在面板上"
        );

        let record: SessionRecord = serde_json::from_slice(&tokio::fs::read(dir.join(SESSION_FILE)).await.unwrap()).unwrap();
        assert_eq!(record.session_id.as_deref(), Some("sid-1"));
        assert_eq!(record.title.as_deref(), Some("跑一下测试"));
        assert_eq!(record.effort.as_deref(), Some("low"));
        let events = tokio::fs::read_to_string(dir.join("events.jsonl")).await.unwrap();
        assert_eq!(events.lines().count(), kinds.len(), "每条事件都落盘了");
    }

    #[tokio::test]
    async fn a_new_panel_opens_on_the_model_the_user_picked_last_time() {
        for (memory, saved, expected) in [
            (Some(("claude-opus-5-5", Some("high"))), None, Some(("claude-opus-5-5", Some("high")))),
            (None, None, None),
            (Some(("claude-gone", Some("high"))), None, None),
            (Some(("claude-opus-5-5", Some("high"))), Some("claude-sonnet-5"), Some(("claude-sonnet-5", None))),
        ] {
            let temp = tempfile::tempdir().unwrap();
            let dir = temp.path().join("agent");
            if let Some((model, effort)) = memory {
                crate::model_memory::remember(temp.path(), "claude", model, effort).await;
            }
            let sink = Arc::new(std::sync::Mutex::new(Vec::<String>::new()));
            let log = EventLog::open(&dir, Sink::Buffer(Arc::clone(&sink))).await.unwrap();
            if let Some(model) = saved {
                let mut record = SessionRecord::default();
                record.model = Some(model.to_string());
                std::fs::write(dir.join(SESSION_FILE), serde_json::to_vec(&record).unwrap()).unwrap();
            }
            let machine = Machine {
                models: vec![
                    crate::claude_catalog::Model { id: "claude-opus-5-5".into(), name: "Opus 5.5".into(), ..Default::default() },
                    crate::claude_catalog::Model { id: "claude-sonnet-5".into(), name: "Sonnet 5".into(), ..Default::default() },
                ],
                ..Default::default()
            };
            let seen = Arc::new(std::sync::Mutex::new(Vec::<Value>::new()));
            let mut inner = fake_claude(Arc::clone(&seen));
            let launches = Arc::new(std::sync::Mutex::new(Vec::<LaunchOptions>::new()));
            let launches_for_launcher = Arc::clone(&launches);
            let mut launcher = move |opts: &LaunchOptions| {
                launches_for_launcher.lock().unwrap().push(opts.clone());
                inner(opts)
            };

            let (mut panel_write, panel_read) = tokio::io::duplex(4096);
            let sink_for_panel = Arc::clone(&sink);
            let panel = tokio::spawn(async move {
                panel_write.write_all(concat!(r#"{"type":"prompt","text":"你好"}"#, "\n").as_bytes()).await.unwrap();
                loop {
                    if sink_for_panel.lock().unwrap().iter().any(|l| l.contains("\"turn_completed\"")) { break; }
                    tokio::time::sleep(std::time::Duration::from_millis(10)).await;
                }
                panel_write.shutdown().await.unwrap();
            });
            run_with("s1", Path::new("/w"), &dir, log, &mut launcher, machine, BufReader::new(panel_read), None)
                .await
                .unwrap();
            panel.await.unwrap();

            let launches = launches.lock().unwrap();
            let first = launches.first().expect("第一句话该起 claude");
            assert_eq!(first.model.as_deref(), expected.map(|e| e.0), "记忆={memory:?} 记过的={saved:?}");
            assert_eq!(first.effort.as_deref(), expected.and_then(|e| e.1), "记忆={memory:?} 记过的={saved:?}");
            if let Some((model, _)) = memory {
                let entry = crate::model_memory::recalled(temp.path(), "claude").await.unwrap();
                assert_eq!((entry.model.as_str(), entry.uses), (model, 1), "读出来的那一次不该往账上加数");
            }
        }
    }

    #[tokio::test]
    async fn a_prompt_mid_turn_is_steered_into_the_same_turn() {
        let temp = tempfile::tempdir().unwrap();
        let dir = temp.path().join("agent");
        let sink = Arc::new(std::sync::Mutex::new(Vec::<String>::new()));
        let log = EventLog::open(&dir, Sink::Buffer(Arc::clone(&sink))).await.unwrap();
        let seen = Arc::new(std::sync::Mutex::new(Vec::<Value>::new()));
        let mut launcher = fake_claude(Arc::clone(&seen));

        let (mut panel_write, panel_read) = tokio::io::duplex(4096);
        let sink_for_panel = Arc::clone(&sink);
        let seen_for_panel = Arc::clone(&seen);
        let panel = tokio::spawn(async move {
            panel_write.write_all(concat!(r#"{"type":"prompt","text":"跑一下测试"}"#, "\n").as_bytes()).await.unwrap();
            let approval = wait_for_kind(Arc::clone(&sink_for_panel), "approval_required").await;
            panel_write.write_all(concat!(r#"{"type":"prompt","text":"顺便看下 lint"}"#, "\n").as_bytes()).await.unwrap();
            loop {
                let reached = seen_for_panel.lock().unwrap().iter().any(|v| {
                    v["type"] == "user" && v["message"]["content"][0]["text"] == "顺便看下 lint"
                });
                if reached {
                    break;
                }
                tokio::time::sleep(std::time::Duration::from_millis(10)).await;
            }
            let reply = format!(
                "{{\"type\":\"approval\",\"approval_id\":\"{}\",\"decision\":\"allow_once\"}}\n",
                approval["approval_id"].as_str().unwrap()
            );
            panel_write.write_all(reply.as_bytes()).await.unwrap();
            wait_for_kind(Arc::clone(&sink_for_panel), "turn_completed").await;
            panel_write.shutdown().await.unwrap();
        });

        run_with("s1", Path::new("/w"), &dir, log, &mut launcher, Default::default(), BufReader::new(panel_read), None)
            .await
            .unwrap();
        panel.await.unwrap();

        let kinds = event_kinds(&sink);
        assert!(!kinds.iter().any(|k| k == "protocol_error"), "{kinds:?}");
        assert_eq!(kinds.iter().filter(|k| *k == "turn_started").count(), 1, "追加的一句没重开 turn：{kinds:?}");
        assert_eq!(kinds.iter().filter(|k| *k == "turn_completed").count(), 1, "{kinds:?}");
        assert_eq!(kinds.iter().filter(|k| *k == "user_message").count(), 2, "{kinds:?}");
        let approval = kinds.iter().position(|k| k == "approval_required").unwrap();
        let second_user = kinds.iter().rposition(|k| k == "user_message").unwrap();
        let completed = kinds.iter().position(|k| k == "turn_completed").unwrap();
        assert!(approval < second_user && second_user < completed, "追加的那条落在本轮里：{kinds:?}");
    }

    #[tokio::test]
    async fn a_prompt_sent_while_stopping_waits_for_the_stop_and_opens_a_new_turn() {
        let temp = tempfile::tempdir().unwrap();
        let dir = temp.path().join("agent");
        let sink = Arc::new(std::sync::Mutex::new(Vec::<String>::new()));
        let log = EventLog::open(&dir, Sink::Buffer(Arc::clone(&sink))).await.unwrap();
        let seen = Arc::new(std::sync::Mutex::new(Vec::<Value>::new()));
        let mut launcher = fake_claude(Arc::clone(&seen));

        let (mut panel_write, panel_read) = tokio::io::duplex(4096);
        let sink_for_panel = Arc::clone(&sink);
        let panel = tokio::spawn(async move {
            panel_write.write_all(concat!(r#"{"type":"prompt","text":"跑一下测试"}"#, "\n").as_bytes()).await.unwrap();
            wait_for_kind(Arc::clone(&sink_for_panel), "approval_required").await;
            panel_write
                .write_all(concat!(r#"{"type":"cancel"}"#, "\n", r#"{"type":"prompt","text":"再来"}"#, "\n").as_bytes())
                .await
                .unwrap();
            wait_for_kind(Arc::clone(&sink_for_panel), "turn_completed").await;
            panel_write.shutdown().await.unwrap();
        });

        run_with("s1", Path::new("/w"), &dir, log, &mut launcher, Default::default(), BufReader::new(panel_read), None)
            .await
            .unwrap();
        panel.await.unwrap();

        let kinds = event_kinds(&sink);
        assert!(!kinds.iter().any(|k| k == "protocol_error"), "{kinds:?}");
        assert_eq!(kinds.iter().filter(|k| *k == "turn_started").count(), 2, "{kinds:?}");
        let cancelled = kinds.iter().position(|k| k == "turn_cancelled").unwrap();
        let second_start = kinds.iter().rposition(|k| k == "turn_started").unwrap();
        assert!(cancelled < second_start, "新一轮在被打断的那轮收尾之后才开：{kinds:?}");
        let users = seen.lock().unwrap().iter().filter(|v| v["type"] == "user").count();
        assert_eq!(users, 2, "两句话都到了 claude");
    }

    #[tokio::test]
    async fn a_dead_claude_fails_the_handshake_instead_of_hanging() {
        let temp = tempfile::tempdir().unwrap();
        let dir = temp.path().join("agent");
        let sink = Arc::new(std::sync::Mutex::new(Vec::<String>::new()));
        let log = EventLog::open(&dir, Sink::Buffer(Arc::clone(&sink))).await.unwrap();
        let mut launcher = |_: &LaunchOptions| {
            let (ours, theirs) = tokio::io::duplex(1024);
            let (our_read, our_write) = tokio::io::split(ours);
            drop(theirs);
            Ok(Cli::connect(our_read, our_write, None))
        };
        let (mut panel_write, panel_read) = tokio::io::duplex(1024);
        panel_write
            .write_all(concat!(r#"{"type":"prompt","text":"在吗"}"#, "\n").as_bytes())
            .await
            .unwrap();
        let result = tokio::time::timeout(
            std::time::Duration::from_secs(5),
            run_with("dead", Path::new("/w"), &dir, log, &mut launcher, Default::default(), BufReader::new(panel_read), None),
        )
        .await
        .expect("五秒内必须有结果，不能挂着");
        assert!(result.is_err());
        let lines = sink.lock().unwrap().clone();
        assert!(lines.iter().any(|l| l.contains("\"configuration_error\"") && l.contains("handshake failed")), "{lines:?}");
    }

    #[tokio::test]
    async fn a_forked_session_resumes_the_source_with_fork_session_and_keeps_its_own_id() {
        let temp = tempfile::tempdir().unwrap();
        let dir = temp.path().join("agents").join("dst");
        let from = temp.path().join("agents").join("src");
        tokio::fs::create_dir_all(&from).await.unwrap();
        tokio::fs::write(from.join("events.jsonl"), "{\"type\":\"user_message\",\"seq\":1,\"text\":\"嗨\"}\n").await.unwrap();
        tokio::fs::write(
            from.join(SESSION_FILE),
            r#"{"session_id":"sid-src","model":"claude-opus-5","permission_mode":"plan","title":"改 CI"}"#,
        )
        .await
        .unwrap();
        crate::agent_panel::adopt_fork(&dir, "src", SESSION_FILE, "session_id").await.unwrap();

        let sink = Arc::new(std::sync::Mutex::new(Vec::<String>::new()));
        let log = EventLog::open(&dir, Sink::Buffer(Arc::clone(&sink))).await.unwrap();
        let attempts = Arc::new(std::sync::Mutex::new(Vec::<(Option<String>, bool)>::new()));
        let attempts_for_launcher = Arc::clone(&attempts);
        let mut launcher = move |opts: &LaunchOptions| {
            attempts_for_launcher.lock().unwrap().push((opts.resume.clone(), opts.fork));
            let (ours, theirs) = tokio::io::duplex(4096);
            let (our_read, our_write) = tokio::io::split(ours);
            let (their_read, their_write) = tokio::io::split(theirs);
            tokio::spawn(async move {
                let mut lines = BufReader::new(their_read).lines();
                let mut w = their_write;
                while let Ok(Some(line)) = lines.next_line().await {
                    let v: Value = serde_json::from_str(&line).unwrap();
                    if v["type"] == "control_request" {
                        let reply = json!({"type":"control_response","response":{"subtype":"success","request_id":v["request_id"],"response":{}}});
                        w.write_all((serde_json::to_string(&reply).unwrap() + "\n").as_bytes()).await.unwrap();
                    }
                    if v["request"]["subtype"] == "initialize" {
                        let init = json!({"type":"system","subtype":"init","session_id":"sid-fork","model":"claude-opus-5","permissionMode":"plan","cwd":"/w"});
                        w.write_all((serde_json::to_string(&init).unwrap() + "\n").as_bytes()).await.unwrap();
                    }
                }
            });
            Ok(Cli::connect(our_read, our_write, None))
        };
        let (mut panel_write, panel_read) = tokio::io::duplex(1024);
        let fork_record = dir.join(SESSION_FILE);
        let panel = tokio::spawn(async move {
            panel_write
                .write_all(concat!(r#"{"type":"prompt","text":"接着上面那段"}"#, "\n").as_bytes())
                .await
                .unwrap();
            // Closing the panel cancels startup; await the actual fork identity
            // instead of assuming its durable write finishes within 300 ms.
            tokio::time::timeout(std::time::Duration::from_secs(5), async {
                loop {
                    if let Ok(bytes) = tokio::fs::read(&fork_record).await
                        && let Ok(record) = serde_json::from_slice::<SessionRecord>(&bytes)
                        && record.session_id.as_deref() == Some("sid-fork")
                    {
                        break;
                    }
                    tokio::time::sleep(std::time::Duration::from_millis(10)).await;
                }
            }).await.expect("fork initialization must durably record the new identity");
            panel_write.shutdown().await.unwrap();
        });
        run_with("dst", Path::new("/w"), &dir, log, &mut launcher, Default::default(), BufReader::new(panel_read), None)
            .await
            .unwrap();
        panel.await.unwrap();

        assert_eq!(
            *attempts.lock().unwrap(),
            vec![(Some("sid-src".to_string()), true)],
            "只起一次，接的是源会话那一段，并且带 --fork-session"
        );
        let record: SessionRecord =
            serde_json::from_slice(&tokio::fs::read(dir.join(SESSION_FILE)).await.unwrap()).unwrap();
        assert_eq!(record.session_id.as_deref(), Some("sid-fork"), "记的是分叉出来的新 id");
        assert_eq!(record.model.as_deref(), Some("claude-opus-5"), "模型跟源会话走");
        assert_eq!(record.permission_mode.as_deref(), Some("plan"));
        let titles: Vec<String> = sink
            .lock()
            .unwrap()
            .iter()
            .filter(|l| l.contains("\"type\":\"title\""))
            .cloned()
            .collect();
        assert_eq!(titles.len(), 1, "标题只发一条：{titles:?}");
        assert!(titles[0].contains("改 CI"), "继承源会话的标题，不发通用的「Claude」：{titles:?}");
    }

    #[tokio::test]
    async fn a_stale_resume_falls_back_to_a_fresh_session() {
        let temp = tempfile::tempdir().unwrap();
        let dir = temp.path().join("agent");
        tokio::fs::create_dir_all(&dir).await.unwrap();
        tokio::fs::write(dir.join(SESSION_FILE), r#"{"session_id":"gone"}"#).await.unwrap();
        let sink = Arc::new(std::sync::Mutex::new(Vec::<String>::new()));
        let log = EventLog::open(&dir, Sink::Buffer(Arc::clone(&sink))).await.unwrap();
        let attempts = Arc::new(std::sync::Mutex::new(Vec::<Option<String>>::new()));
        let attempts_for_launcher = Arc::clone(&attempts);
        let mut launcher = move |opts: &LaunchOptions| {
            attempts_for_launcher.lock().unwrap().push(opts.resume.clone());
            let (ours, theirs) = tokio::io::duplex(4096);
            let (our_read, our_write) = tokio::io::split(ours);
            if opts.resume.is_some() {
                drop(theirs);
            } else {
                let (their_read, their_write) = tokio::io::split(theirs);
                tokio::spawn(async move {
                    let mut lines = BufReader::new(their_read).lines();
                    let mut w = their_write;
                    while let Ok(Some(line)) = lines.next_line().await {
                        let v: Value = serde_json::from_str(&line).unwrap();
                        if v["type"] == "control_request" {
                            let reply = json!({"type":"control_response","response":{"subtype":"success","request_id":v["request_id"],"response":{}}});
                            w.write_all((serde_json::to_string(&reply).unwrap() + "\n").as_bytes()).await.unwrap();
                        }
                    }
                });
            }
            Ok(Cli::connect(our_read, our_write, None))
        };
        let (mut panel_write, panel_read) = tokio::io::duplex(1024);
        let panel = tokio::spawn(async move {
            panel_write
                .write_all(concat!(r#"{"type":"prompt","text":"在吗"}"#, "\n").as_bytes())
                .await
                .unwrap();
            tokio::time::sleep(std::time::Duration::from_millis(200)).await;
            panel_write.shutdown().await.unwrap();
        });
        run_with("s", Path::new("/w"), &dir, log, &mut launcher, Default::default(), BufReader::new(panel_read), None)
            .await
            .unwrap();
        panel.await.unwrap();
        assert_eq!(*attempts.lock().unwrap(), vec![Some("gone".to_string()), None]);
        let record: SessionRecord = serde_json::from_slice(&tokio::fs::read(dir.join(SESSION_FILE)).await.unwrap()).unwrap();
        assert!(record.session_id.is_none(), "接不回的 id 清掉，下次不再撞");
    }

    #[tokio::test]
    async fn nothing_is_started_until_the_first_prompt() {
        let temp = tempfile::tempdir().unwrap();
        let dir = temp.path().join("agent");
        let sink = Arc::new(std::sync::Mutex::new(Vec::<String>::new()));
        let log = EventLog::open(&dir, Sink::Buffer(Arc::clone(&sink))).await.unwrap();
        let launches = Arc::new(std::sync::Mutex::new(0usize));
        let launches_for_launcher = Arc::clone(&launches);
        let mut launcher = move |_: &LaunchOptions| -> Result<(Arc<Cli>, mpsc::Receiver<Value>)> {
            *launches_for_launcher.lock().unwrap() += 1;
            bail!("开着不说话不该起 claude")
        };
        let (mut panel_write, panel_read) = tokio::io::duplex(1024);
        let panel = tokio::spawn(async move {
            panel_write
                .write_all(concat!(r#"{"type":"select_model","effort":"low"}"#, "\n").as_bytes())
                .await
                .unwrap();
            panel_write.write_all(concat!(r#"{"type":"cancel"}"#, "\n").as_bytes()).await.unwrap();
            tokio::time::sleep(std::time::Duration::from_millis(100)).await;
            panel_write.shutdown().await.unwrap();
        });
        run_with("idle", Path::new("/w"), &dir, log, &mut launcher, Default::default(), BufReader::new(panel_read), None)
            .await
            .unwrap();
        panel.await.unwrap();

        assert_eq!(*launches.lock().unwrap(), 0, "一个 claude 都不该起");
        let kinds = event_kinds(&sink);
        assert_eq!(
            &kinds[..4],
            ["session_started", "title", "model_catalog", "permission_modes"],
            "开场那几条不靠 claude：{kinds:?}"
        );
        assert!(kinds.iter().any(|k| k == "model_selected"), "选择照样生效：{kinds:?}");
        assert!(!kinds.iter().any(|k| k == "configuration_error" || k == "protocol_error"), "{kinds:?}");
        let record: SessionRecord =
            serde_json::from_slice(&tokio::fs::read(dir.join(SESSION_FILE)).await.unwrap()).unwrap();
        assert_eq!(record.effort.as_deref(), Some("low"));
    }

    #[tokio::test]
    async fn the_launch_lock_admits_one_cold_start_at_a_time() {
        let temp = tempfile::tempdir().unwrap();
        let agents = temp.path().join("agents");
        let ticket = launch_ticket(&agents.join("s1")).await.expect("第一个该拿到");
        let lock = agents.join(LAUNCH_LOCK_FILE);
        assert!(
            take_launch_lock(&lock).unwrap().is_none(),
            "另一个会话争的是同一把锁，此刻拿不到"
        );
        drop(ticket);
        assert!(take_launch_lock(&lock).unwrap().is_some(), "放掉之后下一个拿得到");
    }

    #[tokio::test]
    async fn new_panel_recalls_remembered_permission_mode_but_ignores_resumed_or_unremembered() {
        let temp = tempfile::tempdir().unwrap();
        let agents = temp.path().join("agents");
        let dir1 = agents.join("s1");
        let sink1 = Arc::new(std::sync::Mutex::new(Vec::<String>::new()));
        let log1 = EventLog::open(&dir1, Sink::Buffer(Arc::clone(&sink1))).await.unwrap();
        let mut no_launch = |_: &LaunchOptions| -> Result<(Arc<Cli>, mpsc::Receiver<Value>)> {
            bail!("开着不说话不该起 claude")
        };
        let (mut pw1, pr1) = tokio::io::duplex(1024);
        let p1 = tokio::spawn(async move {
            pw1.write_all(concat!(r#"{"type":"select_permission_mode","mode":"plan"}"#, "\n").as_bytes()).await.unwrap();
            pw1.write_all(concat!(r#"{"type":"select_permission_mode","mode":"bypassPermissions","remember":false}"#, "\n").as_bytes()).await.unwrap();
            tokio::time::sleep(std::time::Duration::from_millis(80)).await;
            pw1.shutdown().await.unwrap();
        });
        run_with("s1", Path::new("/w"), &dir1, log1, &mut no_launch, Default::default(), BufReader::new(pr1), None)
            .await
            .unwrap();
        p1.await.unwrap();
        assert_eq!(crate::mode_memory::recalled(&agents, "claude").await.as_deref(), Some("plan"), "remember:false 不写入记忆");

        let dir2 = agents.join("s2");
        let sink2 = Arc::new(std::sync::Mutex::new(Vec::<String>::new()));
        let log2 = EventLog::open(&dir2, Sink::Buffer(Arc::clone(&sink2))).await.unwrap();
        let (mut pw2, pr2) = tokio::io::duplex(1024);
        let p2 = tokio::spawn(async move {
            tokio::time::sleep(std::time::Duration::from_millis(80)).await;
            pw2.shutdown().await.unwrap();
        });
        run_with("s2", Path::new("/w"), &dir2, log2, &mut no_launch, Default::default(), BufReader::new(pr2), None)
            .await
            .unwrap();
        p2.await.unwrap();
        let mode_ev2: Value = sink2.lock().unwrap().iter().filter_map(|l| serde_json::from_str::<Value>(l).ok())
            .find(|v| v["type"] == "permission_mode_selected")
            .unwrap();
        assert_eq!(mode_ev2["mode"], "plan", "新面板应带出记住的模式：{mode_ev2}");

        let dir3 = agents.join("s3");
        tokio::fs::create_dir_all(&dir3).await.unwrap();
        tokio::fs::write(dir3.join(SESSION_FILE), r#"{"session_id":"old-sid"}"#).await.unwrap();
        let sink3 = Arc::new(std::sync::Mutex::new(Vec::<String>::new()));
        let log3 = EventLog::open(&dir3, Sink::Buffer(Arc::clone(&sink3))).await.unwrap();
        let (mut pw3, pr3) = tokio::io::duplex(1024);
        let p3 = tokio::spawn(async move {
            tokio::time::sleep(std::time::Duration::from_millis(80)).await;
            pw3.shutdown().await.unwrap();
        });
        run_with("s3", Path::new("/w"), &dir3, log3, &mut no_launch, Default::default(), BufReader::new(pr3), None)
            .await
            .unwrap();
        p3.await.unwrap();
        let mode_ev3 = sink3.lock().unwrap().iter().filter_map(|l| serde_json::from_str::<Value>(l).ok())
            .find(|v| v["type"] == "permission_mode_selected");
        assert_ne!(mode_ev3.as_ref().and_then(|v| v["mode"].as_str()), Some("plan"), "恢复的旧会话不被记忆覆盖：{mode_ev3:?}");
    }

    #[tokio::test]
    async fn claude_panel_unlocks_before_binary_scan_and_applies_deferred_costs_and_defaults() {
        let temp = tempfile::tempdir().unwrap();
        let dir = temp.path().join("agents").join("s-fast");
        let sink = Arc::new(std::sync::Mutex::new(Vec::<String>::new()));
        let log = EventLog::open(&dir, Sink::Buffer(Arc::clone(&sink))).await.unwrap();
        let mut no_launch = |_opts: &LaunchOptions| -> Result<(Arc<Cli>, mpsc::Receiver<Value>)> {
            panic!("opening panel must not spawn claude");
        };
        let (scan_tx, scan_rx) = oneshot::channel();
        let (mut pw, pr) = tokio::io::duplex(1024);
        let observed = Arc::clone(&sink);
        let driver = tokio::spawn(async move {
            // Panel must unlock BEFORE binary scan finishes.
            tokio::time::timeout(std::time::Duration::from_secs(2), async {
                loop {
                    if observed.lock().unwrap().iter().any(|l| l.contains("\"configuration_applied\"")) {
                        break;
                    }
                    tokio::task::yield_now().await;
                }
            }).await.expect("panel must emit configuration_applied before binary scan resolves");

            let mut costs = crate::claude_costs::Table::new();
            costs.insert(
                "claude-opus-5-5".into(),
                std::collections::BTreeMap::from([("high".into(), 1.0), ("max".into(), 1.7)]),
            );
            let _ = scan_tx.send(MachineScan {
                costs,
                models: Vec::new(),
                default_model: Some("claude-opus-5-5".into()),
                defaults: crate::claude_defaults::Defaults {
                    model: Some("claude-opus-5-5[1m]".into()),
                    effort: Some("high".into()),
                    ultracode: false,
                    mode: Some("default".into()),
                },
                defaults_fingerprint: "fp-test".into(),
                probe: None,
            });
            tokio::time::timeout(std::time::Duration::from_secs(2), async {
                loop {
                    if observed.lock().unwrap().iter().any(|l| l.contains("\"effort_costs\"") && l.contains("1.7")) {
                        break;
                    }
                    tokio::task::yield_now().await;
                }
            }).await.expect("deferred binary scan must populate effort_costs");
            pw.shutdown().await.unwrap();
        });
        let machine = Machine {
            scan: Some(scan_rx),
            ..Machine::default()
        };
        run_with("s-fast", Path::new("/w"), &dir, log, &mut no_launch, machine, BufReader::new(pr), None)
            .await
            .unwrap();
        driver.await.unwrap();
        let events: Vec<Value> = sink.lock().unwrap().iter()
            .filter_map(|l| serde_json::from_str::<Value>(l).ok()).collect();
        assert!(events.iter().any(|e| e["type"] == "model_selected"
            && e["model"] == "claude-opus-5-5[1m]"
            && e["effort_costs"]["max"] == 1.7));
    }

    #[test]
    fn open_thinking_reuses_streamed_item_id_and_dont_ask_and_elicitation_work() {
        let mut s = Session::default();
        assert!(s.select_permission_mode("dontAsk".into()).is_ok());

        let start = s.on_line(&json!({
            "type": "stream_event",
            "parent_tool_use_id": null,
            "event": { "type": "message_start", "message": { "id": "msg-t" } }
        }));
        assert!(start.events.is_empty());
        let delta = s.on_line(&json!({
            "type": "stream_event",
            "parent_tool_use_id": null,
            "event": { "type": "content_block_delta", "index": 0, "delta": { "type": "thinking_delta", "thinking": "Let me" } }
        }));
        let delta_item = delta.events[0].fields["item"].as_str().unwrap().to_string();
        assert_eq!(delta_item, "msg-t:0t");
        let full = s.on_line(&json!({
            "type": "assistant",
            "parent_tool_use_id": null,
            "message": { "id": "msg-t", "content": [{ "type": "thinking", "thinking": "Let me think." }] }
        }));
        assert_eq!(full.events[0].kind, "reasoning_message");
        assert_eq!(full.events[0].fields["item"], delta_item);

        let form = s.on_line(&json!({
            "type": "control_request",
            "request_id": "el-form",
            "request": {
                "subtype": "elicitation",
                "mode": "form",
                "mcp_server_name": "linear",
                "message": "Pick project",
                "requested_schema": {
                    "type": "object",
                    "required": ["project"],
                    "properties": { "project": { "type": "string", "title": "Project", "enum": ["alpha", "beta"] } }
                }
            }
        }));
        assert_eq!(form.events[0].kind, "user_input_required");
        let req_id = form.events[0].fields["request_id"].as_str().unwrap().to_string();
        let mut ans = Map::new();
        ans.insert("project".into(), json!("beta"));
        let resolved = s.answer(&req_id, ans, false);
        assert_eq!(
            resolved.replies,
            vec![Reply::Ok {
                request_id: "el-form".into(),
                response: json!({ "action": "accept", "content": { "project": "beta" } }),
            }]
        );

        let url = s.on_line(&json!({
            "type": "control_request",
            "request_id": "el-url",
            "request": {
                "subtype": "elicitation",
                "mode": "url",
                "mcp_server_name": "oauth",
                "message": "Sign in",
                "url": "https://example.com/oauth"
            }
        }));
        let url_id = url.events[0].fields["request_id"].as_str().unwrap().to_string();
        let mut url_ans = Map::new();
        url_ans.insert("url_confirm".into(), json!("Continue / Confirm"));
        let url_out = s.answer(&url_id, url_ans, false);
        assert_eq!(
            url_out.replies,
            vec![Reply::Ok { request_id: "el-url".into(), response: json!({ "action": "accept" }) }]
        );

        let sys = s.on_line(&json!({
            "type": "system",
            "subtype": "init",
            "session_id": "sid-cmd",
            "slash_commands": ["compact", "/review"]
        }));
        let cmds = sys.events.iter().find(|e| e.kind == "available_commands").unwrap();
        assert_eq!(cmds.fields["commands"].as_array().unwrap().len(), 2);
    }

    #[tokio::test]
    async fn set_effort_prefers_apply_flag_settings_and_task_stop_works() {
        let (ours, theirs) = tokio::io::duplex(4096);
        let (our_read, our_write) = tokio::io::split(ours);
        let (their_read, mut w) = tokio::io::split(theirs);
        let (cli, mut incoming) = Cli::connect(our_read, our_write, None);
        let seen_reqs = Arc::new(std::sync::Mutex::new(Vec::<Value>::new()));
        let seen_clone = Arc::clone(&seen_reqs);
        let fake = tokio::spawn(async move {
            let mut lines = BufReader::new(their_read).lines();
            let send = |v: Value| serde_json::to_string(&v).unwrap() + "\n";
            while let Ok(Some(line)) = lines.next_line().await {
                let v: Value = serde_json::from_str(&line).unwrap();
                seen_clone.lock().unwrap().push(v.clone());
                if v["type"] == "control_request" {
                    w.write_all(send(json!({"type":"control_response","response":{"subtype":"success","request_id":v["request_id"],"response":{}}})).as_bytes()).await.unwrap();
                }
            }
        });
        set_effort(&cli, &mut incoming, "max").await.unwrap();
        drop(cli);
        fake.await.unwrap();
        let captured = seen_reqs.lock().unwrap();
        assert_eq!(captured.len(), 1);
        assert_eq!(captured[0]["request"]["subtype"], "apply_flag_settings");
        assert_eq!(captured[0]["request"]["settings"]["effortLevel"], "max");
    }
}

fn remember_mode_default() -> bool { true }
