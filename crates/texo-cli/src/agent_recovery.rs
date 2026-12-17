//! Derive a continuation decision from the authoritative pre-restart journal.
use serde_json::Value;
use std::collections::HashSet;

pub const CONTINUE: &str = "执行进程意外退出，现已接回原对话。请先核对原任务、已有结果和工作目录中的进度，再继续尚未完成的工作；已经完成的操作不要重复执行，结果不明确的操作先查询实际状态。沿用原有权限，不能自行代答用户问题或批准待处理的授权。";

#[derive(Clone, Debug, PartialEq)]
pub enum Decision {
    Continue(u64),
    Check(&'static str),
}

pub fn source(request_id: Option<&str>, origin: Option<&str>) -> Option<u64> {
    (origin == Some("texo_recovery"))
        .then(|| request_id?.strip_prefix("recovery-")?.parse().ok())
        .flatten()
}

#[derive(Default)]
pub struct Journal {
    goal: Option<u64>,
    running: bool,
    tools: HashSet<String>,
    pending: HashSet<String>,
    unconfirmed: HashSet<String>,
    attempted: bool,
    cancelled: bool,
}

impl Journal {
    pub fn goal_after(&self, boundary: Option<u64>) -> bool {
        self.goal
            .zip(boundary)
            .is_some_and(|(goal, boundary)| goal > boundary)
    }
    pub fn observe(&mut self, event: &Value) {
        let kind = event["type"].as_str().unwrap_or_default();
        let tool = event["call_id"].as_str().unwrap_or_default().to_owned();
        let id = event["approval_id"]
            .as_str()
            .or_else(|| event["request_id"].as_str())
            .unwrap_or_default()
            .to_owned();
        match kind {
            "prompt_received" => {
                self.unconfirmed.insert(id.clone());
            }
            "prompt_accepted" => {
                self.unconfirmed.remove(&id);
            }
            "user_message" => {
                self.cancelled = false;
                self.unconfirmed.remove(&id);
                self.goal = event["seq"].as_u64();
                if !self.running {
                    self.tools.clear();
                    self.pending.clear();
                }
                self.attempted = false;
            }
            "recovery_attempted" => {
                self.attempted = !self.cancelled;
                self.running = false;
            }
            "turn_started" if self.goal.is_some() && !self.cancelled => {
                self.running = true;
                self.attempted = false;
            }
            "turn_completed" | "turn_failed" => { self.running = false; self.attempted = false; },
            "turn_cancelled" | "cancel_requested" | "team_exited" => {
                self.running = false; self.attempted = false; self.cancelled = true;
            },
            "tool_started" => {
                self.tools.insert(tool);
            }
            "tool_completed" => {
                self.tools.remove(&tool);
            }
            "approval_required" | "user_input_required" => {
                self.pending.insert(id);
            }
            "approval_resolved" | "user_input_resolved" => {
                self.pending.remove(&id);
            }
            _ => {}
        }
    }
    pub fn decision(&self) -> Option<Decision> {
        let goal = self.goal?;
        if !self.running && !self.attempted {
            return None;
        }
        if !self.unconfirmed.is_empty() {
            return Some(Decision::Check("Session restored; message delivery status is still being verified automatically"));
        }
        // The resumed agent inspects uncertain effects and reissues any still
        // needed question/approval under the original policy. Asking the user
        // to inspect the transcript does not recover the task. Never replay
        // the tool call or answer an approval here.
        Some(Decision::Continue(goal))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn interrupted_tools_are_checked_by_the_resumed_agent_without_replaying_them() {
        let mut journal = Journal::default();
        journal.observe(&json!({"type":"user_message","seq":10}));
        journal.observe(&json!({"type":"turn_started"}));
        assert_eq!(journal.decision(), Some(Decision::Continue(10)));
        journal.observe(&json!({"type":"tool_started","call_id":"write"}));
        assert_eq!(journal.decision(), Some(Decision::Continue(10)));
        journal.observe(&json!({"type":"tool_completed","call_id":"write"}));
        assert_eq!(journal.decision(), Some(Decision::Continue(10)));
        journal.observe(&json!({"type":"cancel_requested"}));
        assert!(journal.decision().is_none());
    }
    #[test]
    fn a_failed_continuation_is_checked_again_but_completed_work_stays_completed() {
        let mut journal = Journal::default();
        journal.observe(&json!({"type":"user_message","seq":1}));
        journal.observe(&json!({"type":"turn_started"}));
        journal.observe(&json!({"type":"recovery_attempted"}));
        assert_eq!(journal.decision(), Some(Decision::Continue(1)));
        journal.observe(&json!({"type":"turn_started"}));
        journal.observe(&json!({"type":"turn_completed"}));
        assert!(journal.decision().is_none());
    }

    #[test]
    fn an_unaccepted_followup_blocks_automatic_continuation_of_the_previous_goal() {
        let mut journal = Journal::default();
        journal.observe(&json!({"type":"user_message","seq":1}));
        journal.observe(&json!({"type":"turn_started"}));
        journal.observe(&json!({"type":"prompt_received","request_id":"followup"}));
        assert!(matches!(journal.decision(), Some(Decision::Check(_))));
        journal.observe(&json!({"type":"user_message","seq":4,"request_id":"followup"}));
        assert_eq!(journal.decision(), Some(Decision::Continue(4)));
    }

    #[test]
    fn late_runtime_events_cannot_rearm_a_cancelled_goal() {
        let mut journal = Journal::default();
        journal.observe(&json!({"type":"user_message","seq":1}));
        journal.observe(&json!({"type":"turn_started"}));
        journal.observe(&json!({"type":"cancel_requested"}));
        journal.observe(&json!({"type":"turn_started"}));
        journal.observe(&json!({"type":"recovery_attempted"}));
        assert!(journal.decision().is_none());
        journal.observe(&json!({"type":"user_message","seq":9}));
        journal.observe(&json!({"type":"turn_started"}));
        assert_eq!(journal.decision(), Some(Decision::Continue(9)));
    }
}
