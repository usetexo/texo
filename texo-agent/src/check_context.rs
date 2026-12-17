//! Conditions declared with a probe, distinct from its subsequent interpretation.
use crate::protocol::Call;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

#[derive(Clone, Debug, Default, Deserialize, Serialize, PartialEq)]
pub struct Conditions {
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub inputs: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub environment: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub bypassed: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub limitations: Vec<String>,
}

pub fn schema() -> Value {
    let items = json!({"type":"array","maxItems":12,"uniqueItems":true,
        "items":{"type":"string","minLength":1,"maxLength":300}});
    json!({"type":"object","additionalProperties":false,
        "description":"Optional conditions for a material probe, declared before this call: inputs, environment, bypassed boundaries and limitations. Runtime retains the declaration with the actual call fingerprint; it does not verify that the declaration is complete or true. record_check preserves it separately from later assessments.",
        "properties":{"inputs":items,"environment":items,"bypassed":items,"limitations":items}})
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq)]
pub struct Execution {
    pub arguments_sha256: String,
    /// Probe identity may exclude return scheduling; raw arguments remain intact above.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub probe_sha256: Option<String>,
    pub tool_started: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub purpose: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub declared_conditions: Option<Conditions>,
}

impl Execution {
    pub fn from_call(call: &Call, tool_started: Option<bool>) -> Option<Self> {
        if !matches!(call.name.as_str(), "shell" | "browser" | "computer") {
            return None;
        }
        Some(Self {
            arguments_sha256: crate::tools::text_hash(&call.arguments.to_string()),
            probe_sha256: (call.name == "shell" && call.arguments.get("yield_time_ms").is_some())
                .then(|| crate::tools::text_hash(&probe_arguments(call).to_string())),
            tool_started,
            purpose: call.arguments["purpose"].as_str().map(str::to_owned),
            declared_conditions: call
                .arguments
                .get("check_context")
                .cloned()
                .and_then(|v| serde_json::from_value(v).ok()),
        })
    }

    pub fn has_bypasses(&self) -> bool {
        self.declared_conditions
            .as_ref()
            .is_some_and(|c| !c.bypassed.is_empty())
    }
}

/// Returning a running command earlier does not change what it executes. Preserve
/// timeouts, declared inputs/conditions and every other argument. This identity is
/// for observations only; authorization and provenance retain the full arguments.
pub fn probe_arguments(call: &Call) -> Value {
    let mut arguments = call.arguments.clone();
    if call.name == "shell" && let Some(object) = arguments.as_object_mut() {
        object.remove("yield_time_ms");
    }
    arguments
}
