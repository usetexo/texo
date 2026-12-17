//! Claude injects background task deliveries as user records, not user input.
//! Only recognize complete envelopes; quoted examples and malformed input stay text.
pub(super) struct TaskNotification<'a> {
    pub(super) task_id: &'a str,
    pub(super) status: &'a str,
    pub(super) summary: &'a str,
}

impl TaskNotification<'_> {
    pub(super) fn notice(&self) -> String {
        let label = match self.status {
            "completed" => "Background task completed".into(),
            "failed" => "Background task failed".into(),
            "killed" | "stopped" => "Background task stopped".into(),
            "cancelled" => "Background task cancelled".into(),
            status => format!("Background task update ({status})"),
        };
        format!("{label}: {}", self.summary)
    }
}

pub(super) fn parse(mut text: &str) -> Option<Vec<TaskNotification<'_>>> {
    fn field<'a>(body: &'a str, tag: &str) -> Option<&'a str> {
        let open = format!("<{tag}>");
        let close = format!("</{tag}>");
        let (_, rest) = body.split_once(&open)?;
        let (value, tail) = rest.split_once(&close)?;
        let value = value.trim();
        (!value.is_empty() && !value.contains(&open) && !tail.contains(&open)).then_some(value)
    }
    fn token(value: &str) -> bool {
        value
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"-_".contains(&b))
    }
    let mut notifications = Vec::new();
    text = text.trim();
    while !text.is_empty() {
        let rest = text.strip_prefix("<task-notification>")?;
        let (body, tail) = rest.split_once("</task-notification>")?;
        let task_id = field(body, "task-id")?;
        let status = field(body, "status")?;
        let summary = field(body, "summary")?;
        if !token(task_id) || !token(status) || body.contains("<task-notification>") {
            return None;
        }
        notifications.push(TaskNotification {
            task_id,
            status,
            summary,
        });
        text = tail.trim();
    }
    (!notifications.is_empty()).then_some(notifications)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::Value;

    #[test]
    fn shared_notification_cases() {
        let cases: Value = serde_json::from_str(include_str!(concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../../app/Tests/TexoCoreTests/Fixtures/ClaudeTaskNotification/cases.json"
        )))
        .unwrap();
        for case in cases.as_array().unwrap() {
            let actual = parse(case["text"].as_str().unwrap()).map(|items| {
                items
                    .iter()
                    .map(TaskNotification::notice)
                    .collect::<Vec<_>>()
                    .join("\n")
            });
            assert_eq!(
                actual.as_deref(),
                case["notice_en"].as_str(),
                "{}",
                case["name"]
            );
        }
    }
}
