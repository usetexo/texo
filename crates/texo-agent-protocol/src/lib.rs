//! The panel protocol is a superset, not a lowest common denominator. Adapters
//! declare capabilities and translate vendor events; this crate owns the shared
//! envelope, empty-fragment filtering and transcript replay semantics.
//! Unknown events/capabilities are preserved for forward compatibility.
pub mod antigravity;
pub mod minimax_models;
pub mod texo_skill;

use serde_json::{Value, json};
pub const VERSION: u64 = 1;
pub const BROWSER_SAMPLING_SCRIPT: &str = include_str!("browser_sampling.js");
pub const BROWSER_OBSERVATION_SCRIPT: &str = include_str!("browser_observation.js");

#[derive(Clone, Debug, PartialEq)]
pub struct Event {
    pub kind: &'static str,
    pub fields: Value,
}
pub fn ev(kind: &'static str, fields: Value) -> Event {
    Event { kind, fields }
}

/// Normalize a full provider plan snapshot. Reject incomplete snapshots rather than
/// silently losing tasks; an explicitly empty list clears the plan.
pub fn plan_steps(entries: &Value, text_key: &str) -> Option<Value> {
    let entries = entries.as_array().filter(|entries| entries.len() <= 50)?;
    let mut steps = Vec::with_capacity(entries.len());
    for entry in entries {
        let text = entry[text_key].as_str().filter(|s| !s.trim().is_empty() && s.len() <= 2000)?;
        let status = match entry["status"].as_str()? {
            "pending" => "pending",
            "in_progress" | "inProgress" => "in_progress",
            "completed" => "completed",
            _ => return None,
        };
        steps.push(json!({"step": text, "status": status}));
    }
    Some(json!(steps))
}

pub fn should_emit(kind: &str, fields: &Value) -> bool {
    !matches!(kind, "assistant_delta" | "reasoning_delta")
        || fields["text"].as_str().is_some_and(|text| !text.is_empty())
}

pub fn envelope(kind: &str, fields: Value, sequence: u64) -> Value {
    let mut event = if fields.is_object() {
        fields
    } else {
        json!({})
    };
    event["type"] = kind.into();
    event["seq"] = sequence.into();
    event["timestamp_ms"] = json!(
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap_or_default()
            .as_millis() as u64
    );
    if kind == "session_started" {
        event["protocol_version"] = VERSION.into();
    }
    event
}

/// Selection failures belong to the session that attempted the change.
pub struct ForkSelectionHistory {
    session: String,
    owned: bool,
}

impl ForkSelectionHistory {
    pub fn for_journal(path: &std::path::Path) -> Option<Self> {
        if !path.with_file_name("fork.json").is_file() {
            return None;
        }
        let session = path.parent()?.file_name()?.to_str()?.to_owned();
        Some(Self { session, owned: false })
    }

    pub fn suppresses(&mut self, event: &Value) -> bool {
        if self.owned {
            return false;
        }
        if event["type"] == "session_started" && event["session_id"] == self.session {
            self.owned = true;
        }
        matches!(event["type"].as_str(), Some("model_selection_error" | "permission_mode_error"))
    }
}

pub fn compact_history(lines: &[&str]) -> Vec<String> {
    compact(lines, None)
}

pub fn compact_journal_history(path: &std::path::Path, lines: &[&str]) -> Vec<String> {
    compact(lines, ForkSelectionHistory::for_journal(path))
}

fn compact(lines: &[&str], mut fork: Option<ForkSelectionHistory>) -> Vec<String> {
    let parsed: Vec<_> = lines
        .iter()
        .filter_map(|&line| {
            let value = serde_json::from_str::<Value>(line).ok();
            if let (Some(fork), Some(event)) = (&mut fork, &value)
                && fork.suppresses(event)
            {
                return None;
            }
            Some((line, value))
        })
        .collect();
    let finalized: std::collections::HashSet<String> = parsed
        .iter()
        .filter_map(|(_, value)| value.as_ref())
        .filter(|v| {
            v.get("type")
                .and_then(Value::as_str)
                .is_some_and(|t| matches!(t, "assistant_message" | "reasoning_message"))
        })
        .filter_map(|v| v.get("item").and_then(Value::as_str).map(str::to_string))
        .collect();

    struct Run {
        item: Option<String>,
        seq: Value,
        text: String,
        reasoning: bool,
    }
    let mut out: Vec<String> = Vec::with_capacity(lines.len());
    let mut run: Option<Run> = None;
    let flush = |run: &mut Option<Run>, out: &mut Vec<String>| {
        if let Some(r) = run.take() {
            let kind = if r.reasoning {
                "reasoning_message"
            } else if r.item.is_some() {
                "assistant_message"
            } else {
                "assistant_delta"
            };
            let mut v = json!({ "type": kind, "seq": r.seq, "text": r.text });
            if let Some(item) = r.item {
                v["item"] = Value::String(item);
            }
            out.push(v.to_string());
        }
    };
    for (line, value) in &parsed {
        let Some(value) = value else {
            flush(&mut run, &mut out);
            out.push((*line).to_string());
            continue;
        };
        let reasoning = value["type"] == "reasoning_delta";
        if value["type"] == "assistant_delta" || reasoning {
            let item = value
                .get("item")
                .and_then(Value::as_str)
                .map(str::to_string);
            if item.as_ref().is_some_and(|id| finalized.contains(id)) {
                continue;
            }
            let text = value
                .get("text")
                .and_then(Value::as_str)
                .unwrap_or_default();
            match run.as_mut() {
                Some(r) if r.item == item && r.reasoning == reasoning => r.text.push_str(text),
                _ => {
                    flush(&mut run, &mut out);
                    run = Some(Run {
                        reasoning,
                        item,
                        seq: value.get("seq").cloned().unwrap_or(Value::Null),
                        text: text.to_string(),
                    });
                }
            }
            continue;
        }
        flush(&mut run, &mut out);
        out.push((*line).to_string());
    }
    flush(&mut run, &mut out);
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn plan_snapshots_normalize_status_and_do_not_drop_invalid_steps() {
        assert_eq!(plan_steps(&json!([{"step":"Inspect", "status":"inProgress"}]), "step"), Some(json!([{"step":"Inspect", "status":"in_progress"}])));
        assert_eq!(plan_steps(&json!([]), "content"), Some(json!([])));
        assert!(plan_steps(&json!([{"content":"Valid", "status":"pending"}, {"content":"Broken", "status":"unknown"}]), "content").is_none());
        assert!(plan_steps(&json!([{"step":" ", "status":"pending"}]), "step").is_none());
    }
    #[test]
    fn adapters_share_envelope_and_preserve_capability_subsets() {
        for capabilities in [
            json!(["reasoning", "images"]),
            json!(["reasoning", "diagnostic_export", "future_feature"]),
        ] {
            let event = envelope("session_started", json!({"capabilities":capabilities}), 1);
            assert_eq!(event["capabilities"], capabilities);
            assert_eq!(event["protocol_version"], VERSION);
            assert!(event["timestamp_ms"].as_u64().unwrap() > 0);
        }
        assert!(!should_emit("assistant_delta", &json!({"text":""})));
        assert!(!should_emit("reasoning_delta", &json!({"text":""})));
        assert!(should_emit("reasoning_delta", &json!({"text":" "})));
    }
}

/// Teams use typed host inputs and the runtime's own idle/cursor check. A team
/// message is agent-authored context, never an approval or a new user goal.
pub fn valid_team_input(id: &str, text: &str) -> bool {
    !id.is_empty() && id.len() <= 64 && id.bytes().all(|b|b.is_ascii_alphanumeric() || matches!(b,b'-'|b'_'))
        && !text.trim().is_empty() && text.len() <= 128*1024
}
