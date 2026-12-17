//! Recognize the complete continuation envelope in older, unmarked records.
//! Merely mentioning or quoting a summary must remain ordinary user text.
pub(super) const NOTICE: &str = "Context compacted";

pub(super) fn is_summary(text: &str) -> bool {
    let Some(rest) = text.trim().strip_prefix(
        "This session is being continued from a previous conversation that ran out of context.",
    ) else {
        return false;
    };
    let Some(rest) = rest
        .trim_start()
        .strip_prefix("The summary below covers the earlier portion of the conversation.")
    else {
        return false;
    };
    let mut rest = rest.trim_start();
    if let Some(reminder) = rest.strip_prefix("<system-reminder>") {
        let Some((_, tail)) = reminder.split_once("</system-reminder>") else {
            return false;
        };
        rest = tail.trim_start();
    }
    rest.strip_prefix("Summary:")
        .is_some_and(|body| !body.trim().is_empty())
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::Value;

    #[test]
    fn shared_compaction_cases() {
        let cases: Value = serde_json::from_str(include_str!(concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../../app/Tests/TexoCoreTests/Fixtures/ClaudeContextCompaction/cases.json"
        )))
        .unwrap();
        for case in cases.as_array().unwrap() {
            let actual = is_summary(case["text"].as_str().unwrap()).then_some(NOTICE);
            assert_eq!(actual, case["notice_en"].as_str(), "{}", case["name"]);
        }
    }
}
