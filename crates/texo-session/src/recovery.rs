//! Recovery belongs to the session host, which survives client and broker detach.
use serde_json::Value;
use std::time::{Duration, Instant};

const DELAYS: [Duration; 5] = [
    Duration::from_secs(1),
    Duration::from_secs(3),
    Duration::from_secs(10),
    Duration::from_secs(30),
    Duration::from_secs(60),
];
pub const STABLE: Duration = Duration::from_secs(60);

/// Transient outages have no retry-count deadline. Back off to one launch a
/// minute rather than requiring a person to restart after a short outage.
pub fn delay(attempt: usize) -> Duration { DELAYS[attempt.min(DELAYS.len() - 1)] }

/// Whole-host recovery retains the old adapter backoff across host lifetimes.
/// This is only retry pacing; the event journal still owns execution decisions.
pub fn host_delay(path: &std::path::Path, monitor: &Monitor) -> std::io::Result<Duration> {
    let previous = match std::fs::read_to_string(path) {
        Ok(value) => value.trim().parse::<usize>().unwrap_or(4).min(4),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => 0,
        Err(error) => return Err(error),
    };
    let mut attempt = if monitor.ready_since.is_some_and(|since| since.elapsed() >= STABLE) { 0 } else { previous };
    if monitor.blocked { attempt = attempt.max(4); }
    let temp = path.with_extension(format!("{}.tmp", std::process::id()));
    std::fs::write(&temp, attempt.saturating_add(1).to_string())?;
    std::fs::rename(temp, path)?;
    Ok(delay(attempt))
}

/// Only our conversation adapters may be relaunched. An arbitrary stream command
/// can perform an operation merely by starting and must never be retried here.
pub fn supported(command: &[String]) -> bool {
    texo_proto::agent_session::recoverable_command(command)
}

pub fn requires_user(message: &str) -> bool {
    let message = message.to_lowercase();
    [
        "not logged in",
        "authentication",
        "unauthorized",
        "invalid api key",
        "quota",
        "usage limit",
        "rate limit",
        "insufficient credit",
        "login",
        "登录",
        "额度",
        "余额",
        "model not found",
    ]
    .iter()
    .any(|word| message.contains(word))
}

#[derive(Default)]
pub struct Monitor {
    replaying: bool,
    pub ready_since: Option<Instant>,
    pub stopped: bool,
    pub blocked: bool,
}

impl Monitor {
    pub fn observe(&mut self, line: &str) -> bool {
        let Ok(value) = serde_json::from_str::<Value>(line) else {
            return false;
        };
        let kind = value["type"].as_str().unwrap_or_default();
        if kind == "replay_begin" {
            self.replaying = true;
            return false;
        }
        if kind == "replay_end" {
            self.replaying = false;
            return false;
        }
        if self.replaying {
            return false;
        }
        match kind {
            "configuration_applied"
                if value["provisional"] != true
                    && !(matches!(
                        value["source"].as_str(),
                        Some("antigravity" | "opencode" | "grok" | "minimax" | "kimi" | "deepseek")
                    ) && value.get("model").is_none()) =>
            {
                self.ready_since = Some(Instant::now());
                return true;
            }
            "user_message" => {
                self.stopped = false;
                self.blocked = false;
            }
            // Cancelling work is not closing the conversation runtime. The
            // journal prevents continuation; infrastructure may still recover.
            "team_exited" => self.stopped = true,
            "configuration_error" | "protocol_error" | "turn_failed" => {
                self.blocked |= requires_user(value["message"].as_str().unwrap_or_default());
            }
            _ => {}
        }
        false
    }

    pub fn retryable(&self, code: i32) -> bool {
        !matches!(code, 0 | 126 | 127 | 130 | 143) && !self.stopped
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn whole_host_backoff_survives_restarts_and_resets_only_after_stability() {
        let dir = std::env::temp_dir().join(format!("texo-host-backoff-{}-{}", std::process::id(),
            std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()));
        std::fs::create_dir(&dir).unwrap();
        let path = dir.join("attempt");
        for seconds in [1, 3, 10, 30, 60, 60] {
            assert_eq!(host_delay(&path, &Monitor::default()).unwrap(), Duration::from_secs(seconds));
        }
        let mut monitor = Monitor { ready_since: Some(Instant::now() - STABLE), ..Default::default() };
        assert_eq!(host_delay(&path, &monitor).unwrap(), Duration::from_secs(1));
        monitor.blocked = true;
        assert_eq!(host_delay(&path, &monitor).unwrap(), Duration::from_secs(60));
        std::fs::remove_dir_all(dir).unwrap();
    }
    #[test]
    fn recovery_requires_owned_adapter_and_an_unexpected_exit() {
        assert!(supported(&["/opt/texo".into(), "codex-app".into()]));
        assert!(!supported(&[
            "/bin/sh".into(),
            "-c".into(),
            "do-something".into()
        ]));
        let mut monitor = Monitor::default();
        assert!(monitor.retryable(1));
        assert!(!monitor.retryable(0));
        assert!(!monitor.retryable(127));
        monitor.observe(r#"{"type":"cancel_requested"}"#);
        assert!(monitor.retryable(1));
        monitor.observe(r#"{"type":"user_message"}"#);
        assert!(monitor.retryable(1));
        monitor.observe(r#"{"type":"turn_failed","message":"Authentication expired"}"#);
        assert!(monitor.retryable(1));
        assert!(monitor.blocked);
    }
    #[test]
    fn replay_cannot_rearm_or_block_live_recovery() {
        let mut monitor = Monitor::default();
        monitor.observe(r#"{"type":"replay_begin"}"#);
        assert!(!monitor.observe(r#"{"type":"session_started"}"#));
        monitor.observe(r#"{"type":"turn_failed","message":"quota exceeded"}"#);
        monitor.observe(r#"{"type":"replay_end"}"#);
        assert!(monitor.retryable(1));
        assert!(monitor.ready_since.is_none());
    }

    #[test]
    fn prolonged_outage_keeps_retrying_at_a_bounded_rate() {
        assert_eq!(delay(0), Duration::from_secs(1));
        assert_eq!(delay(3), Duration::from_secs(30));
        assert_eq!(delay(usize::MAX), Duration::from_secs(60));
        let mut monitor = Monitor::default();
        monitor.observe(r#"{"type":"configuration_error","message":"connection reset during configuration"}"#);
        assert!(monitor.retryable(1));
        monitor.observe(r#"{"type":"configuration_error","message":"unauthorized"}"#);
        assert!(monitor.retryable(1));
        assert!(monitor.blocked);
    }

    #[test]
    fn a_new_process_is_not_ready_until_the_conversation_is_configured() {
        let mut monitor = Monitor::default();
        assert!(!monitor.observe(r#"{"type":"session_started"}"#));
        assert!(monitor.ready_since.is_none());
        assert!(!monitor.observe(r#"{"type":"configuration_applied","source":"antigravity","provisional":true}"#));
        assert!(monitor.ready_since.is_none());
        assert!(!monitor.observe(r#"{"type":"configuration_applied","source":"antigravity","thread_id":null}"#));
        assert!(monitor.ready_since.is_none());
        assert!(monitor.observe(r#"{"type":"configuration_applied","source":"antigravity","model":"gemini-test"}"#));
        assert!(monitor.ready_since.is_some());
    }
}
