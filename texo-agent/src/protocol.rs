use serde::{Deserialize, Serialize};
use serde_json::Value;

#[derive(Debug, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case", deny_unknown_fields)]
pub enum Input {
    DelegatedPrompt { request_id: String, text: String },
    PromptWithModel {request_id:String,text:String,require_model:RequiredModel},
    SelectModelExact {operation_id:String,journal_generation:String,model:Option<String>,effort:Option<String>},
    /// Controller notification; never grants new user scope or permissions.
    TeamExit { request_id: String, after_sequence: u64, #[serde(default, rename = "text")] _text: String },
    TeamMessage { request_id: String, text: String, after_sequence: u64 },
    SessionWake { request_id: String, text: String, after_sequence: u64 },
    Prompt {
        text: String,
        #[serde(default)]
        require_browser: bool,
        #[serde(default)]
        request_id: Option<String>,
        #[serde(default)]
        sources: Option<crate::source_policy::Policy>,
        #[serde(default)]
        images: Vec<Attachment>,
        #[serde(default)]
        files: Vec<Attachment>,
    },
    /// Codex-style steer (`turn/steer`): append to the turn that is already running. Unlike
    /// `prompt` it never starts a turn, and `expected_turn_id` is a precondition — a message
    /// addressed to a turn that has since ended is rejected instead of landing in the next one.
    Steer {
        #[serde(default)]
        request_id: Option<String>,
        text: String,
        #[serde(default)]
        expected_turn_id: String,
        #[serde(default)]
        sources: Option<crate::source_policy::Policy>,
        #[serde(default)]
        images: Vec<Attachment>,
        #[serde(default)]
        files: Vec<Attachment>,
    },
    BrowserHost {
        host_id: String,
        enabled: bool,
        #[serde(default)]
        capabilities: crate::browser::Capabilities,
    },
    ComputerHost { host_id: String, enabled: bool },
    ComputerResult { host_id: String, request_id: String, result: Value },
    ComputerResultChunk { host_id: String, request_id: String, index: usize, total: usize, data: String },
    HostPower { sleeping: bool },
    /// Out-of-band live capabilities; no model request or tool execution.
    RuntimeStatus { request_id: String },
    BrowserResultChunk {
        host_id: String,
        request_id: String,
        index: usize,
        total: usize,
        data: String,
    },
    BrowserResult {
        host_id: String,
        request_id: String,
        result: Value,
    },
    Cancel,
    /// Conditional foreground-turn cancellation. Legacy Cancel stays session-wide.
    CancelTurn { request_id: String, runtime_epoch: String, expected_turn_id: String },
    /// Read-only original request lookup; missing is unknown, never a replay grant.
    CancelTurnQuery { request_id: String, runtime_epoch: String, expected_turn_id: String },
    Replay,
    Compact,
    Rewind,
    Checkpoints,
    /// Supervisor-only guarded delivery; never advertised to foreground clients.
    TaskWorkerControl { request: crate::task_control::Request },
    TaskControl { request: crate::task_control::Request },
    TaskControlQuery { request_id: String, runtime_epoch: String, origin: crate::task_control::Origin },
    Task {
        action: String,
        #[serde(default)]
        arguments: Value,
    },
    #[serde(rename = "user_input")]
    Answer {
        request_id: String,
        #[serde(default)]
        answers: Value,
        #[serde(default, alias = "cancel")]
        cancelled: bool,
    },
    Approval {
        approval_id: String,
        decision: Decision,
    },
    RestoreTeamPermissions {mode:Mode,after_sequence:u64},
    SelectPermissionMode {
        #[serde(default = "remember_model_default")]
        remember: bool,
        mode: Mode,
    },
    SelectModel {
        #[serde(default = "remember_model_default")]
        remember: bool,
        #[serde(default)]
        model: Option<String>,
        #[serde(default)]
        effort: Option<String>,
    },
    Configure {
        #[serde(default)]
        request_id: Option<String>,
        #[serde(default)]
        runtime_epoch: Option<String>,
        /// Absent preserves selection; empty selects automatic rotation.
        #[serde(default)]
        profile_id: Option<String>,
        api_key: String,
        base_url: String,
        model: String,
        #[serde(default)]
        provider: Option<crate::config::ProviderKind>,
        #[serde(default)]
        permission_review: Option<crate::config::PermissionReview>,
        #[serde(default)]
        global_permission_review: Option<crate::config::PermissionReview>,
        #[serde(default)]
        reasoning_effort: Option<String>,
        #[serde(default)]
        save: bool,
    },
    /// Read-only; go_pool_snapshot echoes request_id. The same event without an ID
    /// reports selection, attempt and availability changes. Member aliases are valid
    /// Configure.profile_id selectors. Cooldowns are whole seconds rounded up.
    GoPoolQuery { #[serde(default)] request_id: Option<String> },
    RefreshModels,
    ConfigurationQuery { request_id: String, runtime_epoch: String },
    RefreshUsage,
    ResetConfiguration,
    ReloadConfiguration {
        config_path: String,
    },
}

#[derive(Clone, Debug, Deserialize, Serialize, Hash)]
#[serde(deny_unknown_fields)]
pub struct Attachment {
    pub name: String,
    pub mime: String,
    pub base64: String,
}

#[derive(Clone, Copy, Debug, Deserialize, Serialize, PartialEq, Eq, Default)]
#[serde(rename_all = "kebab-case")]
pub enum Mode {
    ReadOnly,
    Default,
    AcceptEdits,
    #[default]
    Auto,
    Plan,
    FullAccess,
}

#[derive(Clone, Copy, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum Decision {
    AllowOnce,
    AllowSession,
    Deny,
}

#[derive(Clone, Debug, Serialize, Deserialize, Hash)]
pub struct Call {
    pub id: String,
    pub name: String,
    pub arguments: Value,
}

#[derive(Clone, Debug, Serialize, Deserialize, Hash)]
pub struct Message {
    pub role: String,
    pub text: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub calls: Vec<Call>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub call_id: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub images: Vec<Attachment>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub documents: Vec<Attachment>,
    /// Opaque Responses output items (including encrypted reasoning) for stateless replay.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub response_items: Vec<Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub response_scope: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub anthropic_blocks: Vec<Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reasoning_content: Option<String>,
    /// Runtime-generated continuation context, never direct user authorization.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub context_summary: bool,
    /// Runtime-authored observation category; excluded from user authorization.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub runtime_context: Option<String>,
    /// Anthropic-only: cache this message's content as a prompt-caching prefix.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub cache_breakpoint: bool,
}
impl Message {
    pub fn text(role: &str, text: impl Into<String>) -> Self {
        Self {
            role: role.into(),
            text: text.into(),
            calls: vec![],
            call_id: None,
            images: vec![],
            documents: vec![],
            response_items: vec![],
            response_scope: None,
            anthropic_blocks: vec![],
            reasoning_content: None,
            context_summary: false,
            runtime_context: None,
            cache_breakpoint: false,
        }
    }
    pub fn result(call: &Call, text: String) -> Self {
        Self {
            role: "tool".into(),
            text,
            calls: vec![],
            call_id: Some(call.id.clone()),
            images: vec![],
            documents: vec![],
            response_items: vec![],
            response_scope: None,
            anthropic_blocks: vec![],
            reasoning_content: None,
            context_summary: false,
            runtime_context: None,
            cache_breakpoint: false,
        }
    }
}

pub fn id(prefix: &str) -> String {
    format!("{prefix}-{:032x}", rand::random::<u128>())
}

fn remember_model_default() -> bool { true }

#[derive(Debug,Deserialize)]
pub struct RequiredModel{pub model:String,pub effort:String}
