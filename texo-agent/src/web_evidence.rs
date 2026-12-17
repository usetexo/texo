//! Describe delivered text, never infer that a source or a claim was verified.
use crate::protocol::{Call, Message};
use serde_json::{Value, json};
use std::collections::HashMap;

pub fn failure(call: &Call, error: &anyhow::Error, stage: &str) -> Value {
    json!({"ok":false,"requested_url":call.arguments["url"],
        "error_code":"web_fetch_failed","failure_stage":stage,"http_status":null,
        "read_status":"not_fetched","error":format!("{error:#}")})
}

/// Rebuild coverage from persisted tool results, so restart works without a
/// separate ledger. Only merge ranges from the same final URL and text snapshot.
pub fn annotate(history: &[Message], current: &mut Value) {
    if current["ok"] != true || current["evidence_type"] != "fetched_page" {
        return;
    }
    let Some(total) = current["source_chars"].as_u64() else {
        return;
    };
    let mut ranges = Vec::new();
    let mut add = |value: &Value| {
        if value["ok"] == true
            && value["url"] == current["url"]
            && value["content_id"] == current["content_id"]
            && value["source_chars"] == current["source_chars"]
            && let (Some(start), Some(end)) =
                (value["start_char"].as_u64(), value["end_char"].as_u64())
            && start < end
            && end <= total
        {
            ranges.push((start, end));
        }
    };
    let mut names = HashMap::new();
    for message in history {
        if message.role == "assistant" {
            for call in &message.calls {
                names.insert(call.id.as_str(), call.name.as_str());
            }
        } else if message.role == "tool"
            && message.call_id.as_deref().and_then(|id| names.get(id)) == Some(&"web_fetch")
            && let Ok(value) = serde_json::from_str::<Value>(&message.text)
        {
            if value["tool_output_pruned"] == true { add(&value["web_read"]); }
            else { add(&value); }
        }
    }
    add(current);
    ranges.sort_unstable();
    let mut merged: Vec<(u64, u64)> = Vec::new();
    for (start, end) in ranges {
        if let Some(last) = merged.last_mut()
            && start <= last.1
        {
            last.1 = last.1.max(end);
        } else {
            merged.push((start, end));
        }
    }
    let complete = total > 0 && merged.as_slice() == [(0, total)];
    current["read_status"] = if total == 0 {
        "empty_text"
    } else if complete {
        "complete_extracted_text"
    } else {
        "partial_text"
    }
    .into();
    current["read_coverage"] = json!({"ranges":merged,"source_chars":total});
}

#[cfg(test)]
mod tests {
    use super::*;

    fn page(start: u64, end: u64, content: &str) -> Value {
        json!({"ok":true,"evidence_type":"fetched_page","url":"https://example.com/story",
            "content_id":content,"source_chars":30,"start_char":start,"end_char":end})
    }

    fn history(ranges: &[(u64, u64)]) -> Vec<Message> {
        let calls: Vec<Call> = ranges
            .iter()
            .enumerate()
            .map(|(i, _)| Call {
                id: i.to_string(),
                name: "web_fetch".into(),
                arguments: json!({}),
            })
            .collect();
        let mut assistant = Message::text("assistant", "");
        assistant.calls = calls.clone();
        let mut result = vec![assistant];
        result.extend(calls.iter().zip(ranges).map(|(call, (start, end))| {
            Message::result(call, page(*start, *end, "v1").to_string())
        }));
        result
    }

    #[test]
    fn pruned_delivery_ranges_survive_without_replaying_page_text() {
        let mut saved = history(&[(0, 10), (10, 20)]);
        for message in saved.iter_mut().filter(|m|m.role == "tool") {
            let value:Value=serde_json::from_str(&message.text).unwrap();
            message.text=json!({"tool_output_pruned":true,"web_read":value}).to_string();
        }
        let mut current=page(20,30,"v1"); annotate(&saved,&mut current);
        assert_eq!(current["read_status"],"complete_extracted_text");
        let mut changed=page(20,30,"v2"); annotate(&saved,&mut changed);
        assert_eq!(changed["read_status"],"partial_text");
    }
    #[test]
    fn gaps_and_tail_only_are_not_complete() {
        let mut current = page(20, 30, "v1");
        annotate(&history(&[(0, 10)]), &mut current);
        assert_eq!(current["read_status"], "partial_text");
        assert_eq!(
            current["read_coverage"]["ranges"],
            json!([[0, 10], [20, 30]])
        );
        annotate(&[], &mut current);
        assert_eq!(current["read_status"], "partial_text");
    }

    #[test]
    fn overlaps_and_recovered_history_cover_the_same_snapshot() {
        let saved = serde_json::to_string(&history(&[(0, 12), (8, 23)])).unwrap();
        let restored: Vec<Message> = serde_json::from_str(&saved).unwrap();
        let mut current = page(20, 30, "v1");
        annotate(&restored, &mut current);
        assert_eq!(current["read_status"], "complete_extracted_text");
        assert_eq!(current["read_coverage"]["ranges"], json!([[0, 30]]));
        current = page(20, 30, "v2");
        annotate(&restored, &mut current);
        assert_eq!(current["read_status"], "partial_text");
        assert_eq!(current["read_coverage"]["ranges"], json!([[20, 30]]));
    }
}
