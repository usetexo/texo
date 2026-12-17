//! Provider-neutral Agent Teams contracts. Team state belongs to one Core;
//! roster names, task claims and durable mailboxes share its transaction lock.
use crate::SessionId;
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Location {
    pub session: SessionId,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub remote: Option<String>,
}
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Role {
    Lead,
    Teammate,
}
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum MemberState {
    Starting,
    Working,
    Idle,
    Failed,
    Stopped,
    ShuttingDown,
    Shutdown,
}
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Member {
    pub name: String,
    pub location: Location,
    pub role: Role,
    pub state: MemberState,
    pub manual_stop: bool,
    pub joined_at: u64,
    #[serde(default)]
    pub last_turn: u64,
    #[serde(default)]
    pub last_epoch: String,
    #[serde(default)]
    pub last_reported_at: u64,
    #[serde(default)]
    pub turn_observed_at: u64,
    #[serde(default)]
    pub last_report_tool_seq: u64,
    #[serde(default)]
    pub plan_gate: Option<PlanGate>,
}
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct PlanGate {
    pub provider: String,
    pub restore_mode: String,
    pub approved: bool,
    pub restored: bool,
    #[serde(default)]
    pub policy_sequence: Option<u64>,
    #[serde(default)]
    pub policy_changed: bool,
}
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TaskStatus {
    Pending,
    InProgress,
    Completed,
}
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Task {
    pub id: String,
    pub subject: String,
    pub description: String,
    #[serde(default)]
    pub active_form: Option<String>,
    pub status: TaskStatus,
    #[serde(default)]
    pub owner: Option<String>,
    #[serde(default)]
    pub blocked_by: Vec<String>,
    #[serde(default)]
    pub metadata: Map<String, Value>,
    pub revision: u64,
}
#[derive(Clone, Debug, Default, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct TaskPatch {
    pub status: Option<TaskStatus>,
    pub subject: Option<String>,
    pub description: Option<String>,
    pub active_form: Option<String>,
    /// Empty string unassigns. Absent leaves the owner unchanged.
    pub owner: Option<String>,
    #[serde(default)]
    pub add_blocks: Vec<String>,
    #[serde(default)]
    pub add_blocked_by: Vec<String>,
    #[serde(default)]
    pub metadata: Map<String, Value>,
    pub expected_revision: Option<u64>,
}
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum MessageKind {
    Message,
    IdleNotification,
    FailureNotification,
    ShutdownRequest,
    ShutdownResponse,
    PlanApprovalRequest,
    PlanApprovalResponse,
    TaskAvailable,
}
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Message {
    pub id: String,
    pub team: String,
    pub epoch: String,
    pub sender: String,
    pub sender_session: SessionId,
    pub recipient: String,
    pub recipient_session: SessionId,
    pub kind: MessageKind,
    pub text: String,
    pub correlation: Option<String>,
    pub approved: Option<bool>,
    pub created_at: u64,
    /// queued = durable mailbox; received = runtime accepted, not task success.
    pub delivery: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub delivery_request_id: Option<String>,
}
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Team {
    pub id: String,
    pub epoch: String,
    pub lead: SessionId,
    pub active: bool,
    pub paused: bool,
    pub revision: u64,
    pub next_task: u64,
    pub next_message: u64,
    pub members: Vec<Member>,
}
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(tag = "action", rename_all = "snake_case", deny_unknown_fields)]
pub enum Action {
    Create,
    Status,
    AddMember {
        name: String,
        location: Location,
    },
    TaskCreate {
        subject: String,
        description: String,
        #[serde(default)]
        active_form: Option<String>,
        #[serde(default)]
        metadata: Map<String, Value>,
    },
    TaskGet {
        id: String,
    },
    TaskList,
    TaskUpdate {
        id: String,
        patch: TaskPatch,
    },
    TaskClaim {
        id: String,
    },
    TaskDelete {
        id: String,
    },
    Send {
        to: String,
        text: String,
        #[serde(default)]
        expected_session: Option<SessionId>,
    },
    Inbox {
        #[serde(default)]
        after: Option<String>,
        #[serde(default)]
        ack: bool,
    },
    ShutdownRequest {
        to: String,
        #[serde(default)]
        reason: String,
    },
    ShutdownResponse {
        request: String,
        approve: bool,
        #[serde(default)]
        reason: String,
    },
    RequirePlanApproval {
        to: String,
    },
    #[serde(rename = "set_plan_gate")]
    SetPlanGate {
        to: String,
        gate: PlanGate,
    },
    PlanRequest {
        text: String,
    },
    PlanResponse {
        request: String,
        approve: bool,
        #[serde(default)]
        reason: String,
    },
    Pause,
    Resume,
    /// Ends the runtime roster only after all teammates have left. Tasks remain.
    Close,
}
impl Action {
    pub fn read_only(&self) -> bool {
        match self {
            Self::Status | Self::TaskGet { .. } | Self::TaskList => true,
            Self::Inbox { ack, .. } => !ack,
            _ => false,
        }
    }
}
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Control {
    pub actor: SessionId,
    #[serde(default)]
    pub team: Option<String>,
    /// Reuse on retries; conflicting contents never overwrite an old operation.
    pub request_id: String,
    pub command: Action,
}

/// Workers use the coordinator's existing outbound route. They queue operations
/// locally, so teammates need no reverse SSH aliases, tokens or credentials.
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(tag = "action", rename_all = "snake_case", deny_unknown_fields)]
pub enum Relay {
    Bind {
        team: String,
        epoch: String,
        session: SessionId,
        lead: SessionId,
        coordinator: String,
    },
    Drain {
        team: String,
        epoch: String,
    },
    End {
        team: String,
        epoch: String,
    },
    Commit {
        team: String,
        epoch: String,
        replies: Vec<RelayReply>,
    },
}
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct RelayReply {
    pub key: String,
    pub result: Option<Value>,
    pub error: Option<String>,
}

/// Provider reset timestamps may be Unix seconds or RFC3339 strings.
pub fn quota_reset_seconds(value: &Value) -> Option<u64> {
    value.as_u64().or_else(|| value.as_str()
        .and_then(|s| time::OffsetDateTime::parse(s, &time::format_description::well_known::Rfc3339).ok())
        .and_then(|t| u64::try_from(t.unix_timestamp()).ok()))
}

/// Conservative unattended Claude scheduling policy required by this workspace.
/// It is an admission check, not a guarantee of a server-side 70% hard limit.
/// Quotas are account-wide provider observations, never per-session budgets.
pub fn claude_quota_reason(quota: &Value, now_seconds: u64) -> Option<&'static str> {
    let Some(checked) = quota["checked_at"].as_u64() else {
        return Some("claude_quota_unknown");
    };
    if checked > now_seconds || now_seconds.saturating_sub(checked) > 300 {
        return Some("claude_quota_stale");
    }
    let Some(windows) = quota["windows"].as_array() else {
        return Some("claude_quota_unknown");
    };
    if !["five_hour", "seven_day"]
        .iter()
        .all(|id| windows.iter().any(|w| w["id"] == *id))
    {
        return Some("claude_quota_unknown");
    }
    for window in windows {
        let Some(used) = window["utilization"]
            .as_f64()
            .filter(|v| v.is_finite() && (0.0..=1.0).contains(v))
        else {
            return Some("claude_quota_unknown");
        };
        if used >= 0.6 {
            return Some("claude_quota_stop_line");
        }
        let reset = quota_reset_seconds(&window["resets_at"]);
        let unstarted_five_hour =
            window["id"] == "five_hour" && used == 0.0 && window["resets_at"].is_null();
        if !unstarted_five_hour && reset.is_none_or(|end| end <= now_seconds) {
            return Some("claude_quota_reset_unknown");
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn quota_requires_fresh_account_windows_and_future_resets() {
        let now = ctx_now();
        let mut quota = json!({"checked_at":now,"windows":[{"id":"five_hour","utilization":0.2,"resets_at":now+3600},{"id":"seven_day","utilization":0.3,"resets_at":now+86400}]});
        assert_eq!(claude_quota_reason(&quota, now), None);
        quota["windows"][1]["utilization"] = json!(0.6);
        assert_eq!(
            claude_quota_reason(&quota, now),
            Some("claude_quota_stop_line")
        );
        quota["windows"][1]["utilization"] = json!(0.3);
        quota["checked_at"] = json!(now - 301);
        assert_eq!(claude_quota_reason(&quota, now), Some("claude_quota_stale"));
        assert_eq!(
            claude_quota_reason(&Value::Null, now),
            Some("claude_quota_unknown")
        );
        quota["checked_at"] = json!(now);
        quota["windows"][0]["resets_at"] = json!(now - 1);
        assert_eq!(
            claude_quota_reason(&quota, now),
            Some("claude_quota_reset_unknown")
        );
        // Anthropic returns resets_at: null for a fresh 0% five-hour window before its timer starts.
        quota["windows"][0]["utilization"] = json!(0.0);
        quota["windows"][0]["resets_at"] = Value::Null;
        assert_eq!(claude_quota_reason(&quota, now), None);
        // Any non-zero usage or seven_day window still requires a real future reset timestamp.
        quota["windows"][0]["utilization"] = json!(0.05);
        assert_eq!(
            claude_quota_reason(&quota, now),
            Some("claude_quota_reset_unknown")
        );
        quota["windows"][0]["utilization"] = json!(0.0);
        quota["windows"][1]["utilization"] = json!(0.0);
        quota["windows"][1]["resets_at"] = Value::Null;
        assert_eq!(
            claude_quota_reason(&quota, now),
            Some("claude_quota_reset_unknown")
        );
    }
    fn ctx_now() -> u64 {
        crate::now_millis() / 1000
    }
}

/// Only replay modes which the actual native adapter accepts. Custom policies
/// must never be reduced to a display label and then silently broadened.
pub fn planning_mode(provider: &str, restore: &str) -> Option<&'static str> {
    match provider {
        "codex" if ["read-only", "auto", "full-access"].contains(&restore) => Some("read-only"),
        "claude"
            if [
                "default",
                "acceptEdits",
                "plan",
                "auto",
                "bypassPermissions",
            ]
            .contains(&restore) =>
        {
            Some("plan")
        }
        "texo-agent"
            if ["read-only", "default", "accept-edits", "auto", "plan"].contains(&restore) =>
        {
            Some("plan")
        }
        "opencode" if ["plan", "build"].contains(&restore) => Some("plan"),
        _ => None,
    }
}
