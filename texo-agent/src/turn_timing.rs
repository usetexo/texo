//! Phase durations from runtime events, with confirmed host sleep subtracted.
use serde_json::{Value, json};
use std::collections::BTreeMap;
#[derive(Default)]
pub struct Timing {
    start: Option<u64>,
    last: u64,
    phase: &'static str,
    before_sleep: &'static str,
    segments: Vec<(&'static str, u64, u64)>,
    sleep: Vec<(u64, u64)>,
    sleep_start: Option<u64>,
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn kernel_sleep_and_desktop_notifications_do_not_double_count() {
        let mut timing = Timing::default();
        timing.observe("turn_started", &json!({}), 1000);
        timing.observe("approval_required", &json!({}), 2000);
        timing.observe("host_power", &json!({"sleeping":true}), 3000);
        timing.observe("host_power", &json!({"sleeping":false}), 13000);
        timing.observe(
            "host_suspend_detected",
            &json!({"sleep_at_ms":3000,"wake_at_ms":13000}),
            13001,
        );
        timing.observe("tool_started", &json!({}), 14000);
        let metrics = timing.metrics(15000);
        assert_eq!(metrics["wall_elapsed_ms"], 14000);
        assert_eq!(metrics["active_elapsed_ms"], 4000);
        assert_eq!(metrics["phase_ms"]["sleep"], 10000);
        assert_eq!(metrics["phase_ms"]["approval"], 2000);
        assert_eq!(metrics["phase_ms"]["tool"], 1000);
    }
    #[test]
    fn kernel_only_resume_attributes_sleep_without_desktop_connection() {
        let mut timing = Timing::default();
        timing.observe("turn_started", &json!({}), 1000);
        timing.observe(
            "host_suspend_detected",
            &json!({"sleep_at_ms":2000,"wake_at_ms":12000}),
            13000,
        );
        let metrics = timing.metrics(14000);
        assert_eq!(metrics["phase_ms"]["model"], 3000);
        assert_eq!(metrics["phase_ms"]["sleep"], 10000);
    }
    #[test]
    fn kernel_resume_clears_a_desktop_sleep_even_if_the_viewer_disconnected() {
        let mut timing = Timing::default();
        timing.observe("turn_started", &json!({}), 1000);
        timing.observe("host_power", &json!({"sleeping":true}), 2000);
        timing.observe(
            "host_suspend_detected",
            &json!({"sleep_at_ms":2000,"wake_at_ms":12000}),
            12500,
        );
        timing.observe(
            "host_power",
            &json!({"sleeping":false,"wake_at_ms":12000}),
            12500,
        );
        let metrics = timing.metrics(14000);
        assert_eq!(metrics["phase_ms"]["sleep"], 10000);
        assert_eq!(metrics["phase_ms"]["model"], 3000);
    }
}
impl Timing {
    fn settle(&mut self, now: u64) {
        if self.start.is_some() && now >= self.last {
            self.segments.push((self.phase, self.last, now));
        }
        self.last = now;
    }
    pub fn observe(&mut self, kind: &str, fields: &Value, now: u64) {
        let now = if kind == "host_power" && fields["sleeping"] == false {
            fields["wake_at_ms"]
                .as_u64()
                .unwrap_or(now)
                .min(now)
                .max(self.last)
        } else {
            now
        };
        if kind == "turn_started" {
            *self = Self {
                start: Some(now),
                last: now,
                phase: "model",
                ..Default::default()
            };
            return;
        }
        if self.start.is_none() {
            return;
        }
        if kind == "host_suspend_detected" {
            if let (Some(a), Some(b)) = (
                fields["sleep_at_ms"].as_u64(),
                fields["wake_at_ms"].as_u64(),
            ) {
                if b >= a {
                    self.sleep.push((a, b));
                }
            }
            return;
        }
        let phase = match kind {
            "host_power" if fields["sleeping"] == true => {
                self.before_sleep = self.phase;
                self.sleep_start = Some(now);
                "sleep"
            }
            "host_power" => {
                if let Some(start) = self.sleep_start.take() {
                    self.sleep.push((start, now));
                }
                if self.before_sleep.is_empty() {
                    "model"
                } else {
                    self.before_sleep
                }
            }
            "model_activity" if fields["phase"] == "waiting_network" => "network",
            "model_activity" => "model",
            "approval_review_started" | "approval_required" => "approval",
            "tool_started" => "tool",
            "tool_completed" | "approval_resolved" | "context_compacted" => "other",
            "compaction_started" => "compaction",
            _ => return,
        };
        if phase != self.phase {
            self.settle(now);
            self.phase = phase;
        }
    }
    pub fn metrics(&mut self, now: u64) -> Value {
        self.settle(now);
        let Some(start) = self.start else {
            return json!({});
        };
        let mut sleep = self.sleep.clone();
        if let Some(a) = self.sleep_start {
            sleep.push((a, now));
        }
        sleep.sort_unstable();
        let mut merged: Vec<(u64, u64)> = vec![];
        for (a, b) in sleep {
            let (a, b) = (a.max(start), b.min(now));
            if b <= a {
                continue;
            }
            if let Some(last) = merged.last_mut()
                && a <= last.1
            {
                last.1 = last.1.max(b);
            } else {
                merged.push((a, b));
            }
        }
        let suspended: u64 = merged.iter().map(|(a, b)| b - a).sum();
        let mut phases: BTreeMap<&str, u64> = BTreeMap::new();
        for (phase, a, b) in &self.segments {
            if *phase == "sleep" {
                continue;
            }
            let overlap: u64 = merged
                .iter()
                .map(|(x, y)| b.min(y).saturating_sub(*a.max(x)))
                .sum();
            *phases.entry(phase).or_default() += b.saturating_sub(*a).saturating_sub(overlap);
        }
        phases.insert("sleep", suspended);
        json!({"wall_elapsed_ms":now.saturating_sub(start),"active_elapsed_ms":now.saturating_sub(start).saturating_sub(suspended),"phase_ms":phases})
    }
}
