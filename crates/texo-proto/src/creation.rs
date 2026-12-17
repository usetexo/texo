//! Cross-storage creation intent. Resource hosts need no account keys to honor it.
use serde::{Deserialize, Serialize};

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Intent {
    pub request_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub resource: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub workspace: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub folder: Option<String>,
}
impl Intent {
    pub fn new(workspace: Option<String>, folder: Option<String>) -> Self {
        let bytes: [u8; 16] = rand::random();
        Self {
            request_id: format_id(&bytes),
            resource: None,
            workspace,
            folder,
        }
    }

    pub fn valid(&self) -> bool {
        self.request_id.len() == 36
            && self.request_id.bytes().enumerate().all(|(i, b)| {
                if [8, 13, 18, 23].contains(&i) {
                    b == b'-'
                } else {
                    b.is_ascii_hexdigit()
                }
            })
            && self
                .workspace
                .as_ref()
                .is_none_or(|s| !s.is_empty() && s.len() <= 160)
            && self
                .folder
                .as_ref()
                .is_none_or(|s| !s.is_empty() && s.len() <= 160)
            && (self.folder.is_none() || self.workspace.is_some())
    }
}
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Receipt {
    pub intent: Intent,
    pub session: crate::SessionId,
    /// accepted may have been interrupted before spawn. Query/retry never spawns it again.
    pub status: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    pub specification: serde_json::Value,
}

/// Stable formatting also used by scheduled occurrence IDs.
pub fn format_id(bytes: &[u8]) -> String {
    let hex: String = bytes[..16].iter().map(|b| format!("{b:02x}")).collect();
    format!(
        "{}-{}-{}-{}-{}",
        &hex[..8],
        &hex[8..12],
        &hex[12..16],
        &hex[16..20],
        &hex[20..32]
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn mobile_creation_fixture_decodes_with_the_real_broker_request_parser() {
        let wire: serde_json::Value = serde_json::from_str(include_str!(
            "../../../test-fixtures/creation-intent-wire-v1.json"
        ))
        .unwrap();
        let intent: Intent = serde_json::from_value(wire.clone()).unwrap();
        assert!(intent.valid());
        let request = serde_json::json!({"req":"create_session_once","kind":"file","path":"/qa","creation":wire});
        assert!(
            matches!(serde_json::from_value::<crate::broker::Request>(request).unwrap(),crate::broker::Request::CreateSessionOnce{creation,..} if creation==intent)
        );
        let mut old = wire.as_object().unwrap().clone();
        let id = old.remove("requestId").unwrap();
        old.insert("requestID".into(), id);
        assert!(
            serde_json::from_value::<Intent>(serde_json::Value::Object(old))
                .unwrap_err()
                .to_string()
                .contains("requestId")
        );
        assert_eq!(serde_json::to_value(intent).unwrap(), wire);
    }
}
