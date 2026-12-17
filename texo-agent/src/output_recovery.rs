//! A bounded recovery uses numeric provider evidence, never discarded reasoning.
use serde::{Deserialize, Serialize};
use serde_json::Value;

#[derive(Clone, Default, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct Profile {
    pub output_tokens: Option<u64>,
    pub reasoning_tokens: Option<u64>,
}

impl Profile {
    pub fn from_usage(usage: Option<&Value>) -> Self {
        Self {
            output_tokens: usage.and_then(|u| u["output_tokens"].as_u64()),
            reasoning_tokens: usage.and_then(|u| u["reasoning_tokens"].as_u64()),
        }
    }

    fn reasoning_exhausted_output(&self) -> bool {
        matches!((self.output_tokens, self.reasoning_tokens), (Some(output), Some(reasoning))
            if output > 0 && reasoning == output)
    }
}

pub fn guidance(profile: Option<&Profile>) -> String {
    let mut text = String::from("The previous model response exceeded the provider output limit and was discarded in full. None of its tool calls executed; do not continue or concatenate its partial arguments. Resume from the last completed results with a smaller complete step. The configured model, effort and output limit are unchanged.");
    if profile.is_some_and(Profile::reasoning_exhausted_output) {
        text.push_str(" The provider reported that all output tokens were spent on reasoning. Replanning the entire task can exhaust the same limit again before any action. Select just one immediately executable increment, reason only as far as needed for it, and issue its complete tool call. Use the result to plan the next increment; preserve the full requested outcome.");
    } else {
        text.push_str(" Limit the next action to one bounded edit or check rather than a complete multi-part implementation. Avoid drafting an entire implementation in reasoning before repeating it in tool arguments.");
    }
    text
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn only_complete_provider_counters_establish_reasoning_exhaustion() {
        let profile = Profile::from_usage(Some(&json!({"output_tokens":93,"reasoning_tokens":93})));
        assert!(profile.reasoning_exhausted_output());
        assert!(guidance(Some(&profile)).contains("all output tokens were spent on reasoning"));
        for usage in [json!(null),json!({}),json!({"output_tokens":93}),
            json!({"output_tokens":93,"reasoning_tokens":0}),
            json!({"output_tokens":93,"reasoning_tokens":92}),
            json!({"output_tokens":93,"reasoning_tokens":94}),
            json!({"output_tokens":0,"reasoning_tokens":0}),
            json!({"output_tokens":"93","reasoning_tokens":93})] {
            let profile = Profile::from_usage(Some(&usage));
            assert!(!profile.reasoning_exhausted_output());
            assert!(!guidance(Some(&profile)).contains("all output tokens were spent on reasoning"));
        }
        assert_eq!(Profile::from_usage(None), Profile::default());
    }

    #[test]
    fn numeric_checkpoint_survives_serialization_without_discarded_payloads() {
        let profile = Profile::from_usage(Some(&json!({"output_tokens":37,"reasoning_tokens":37,
            "reasoning":"discard me","tool_calls":[{"arguments":"discard me too"}]})));
        let encoded = serde_json::to_string(&profile).unwrap();
        assert!(!encoded.contains("discard"));
        let restored: Profile = serde_json::from_str(&encoded).unwrap();
        assert_eq!(profile,restored);
        assert_eq!(guidance(Some(&profile)),guidance(Some(&restored)));
    }
}
