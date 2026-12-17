//! An opt-in work deadline, checked at operation boundaries. In-flight work is
//! never cancelled by this budget; finalization uses the existing bounded path.
use anyhow::{Context, Result};
use std::time::{Duration, Instant};

pub fn not_executed() -> serde_json::Value {
    serde_json::json!({"ok":false,"error_code":"runtime_finalizing","retryable":false,
        "error":"Work deadline reached before this action started; it was not executed."})
}

pub struct Budget {
    pub deadline_ms: Option<u64>,
    deadline: Option<Instant>,
}

impl Budget {
    pub fn new(seconds: u64, saved: Option<u64>) -> Result<Self> {
        Self::at(seconds, saved, crate::trace::now_ms() as u64, Instant::now())
    }

    fn at(seconds: u64, saved: Option<u64>, now_ms: u64, now: Instant) -> Result<Self> {
        let deadline_ms = match saved {
            Some(deadline) => Some(deadline),
            None if seconds == 0 => None,
            None => Some(now_ms.checked_add(seconds.checked_mul(1000)
                .context("Work budget is too large")?).context("Work deadline is too large")?),
        };
        let deadline = deadline_ms.map(|ms| now.checked_add(Duration::from_millis(ms.saturating_sub(now_ms)))
            .context("Work deadline exceeds the platform clock range")).transpose()?;
        Ok(Self { deadline_ms, deadline })
    }

    pub fn expired(&self) -> bool {
        self.deadline.is_some_and(|deadline| Instant::now() >= deadline)
    }

    pub fn guidance(&self) -> Option<String> {
        let remaining = self.deadline?.saturating_duration_since(Instant::now());
        Some(format!("This turn's configured work deadline is Unix epoch {} ms; approximately {} seconds remain. Plan implementation and relevant validation within this work budget. The runtime checks between operations: in-flight work may finish, but no new tool action starts after expiry. It then allows one tool-free summary, bounded separately to 30 seconds. This is a resource limit, not evidence of correctness or permission to reduce the requested scope. Report incomplete work honestly; already running background tasks are not stopped by this deadline.",
            self.deadline_ms?, remaining.as_secs()))
    }

    pub async fn elapsed(&self) {
        match self.deadline {
            Some(deadline) => tokio::time::sleep_until(deadline.into()).await,
            None => std::future::pending().await,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn default_has_no_deadline_or_prompt_change() {
        let budget = Budget::new(0, None).unwrap();
        assert_eq!(budget.deadline_ms, None);
        assert!(!budget.expired());
        assert!(budget.guidance().is_none());
    }

    #[test]
    fn restored_deadline_wins_over_changed_or_removed_setting() {
        for seconds in [0, 3, 100] {
            let budget = Budget::at(seconds, Some(10_000), 11_000, Instant::now()).unwrap();
            assert_eq!(budget.deadline_ms, Some(10_000));
            assert!(budget.expired());
        }
    }

    #[test]
    fn arithmetic_overflow_is_a_configuration_error() {
        assert!(Budget::new(u64::MAX, None).is_err());
        assert!(Budget::at(1, None, u64::MAX, Instant::now()).is_err());
    }

    #[test]
    fn running_budget_uses_monotonic_time_and_preserves_receipt() {
        let now = Instant::now();
        let budget = Budget::at(2, None, 7_000, now).unwrap();
        assert_eq!(budget.deadline_ms, Some(9_000));
        assert_eq!(budget.deadline, now.checked_add(Duration::from_secs(2)));
        assert!(!budget.expired());
    }
}
