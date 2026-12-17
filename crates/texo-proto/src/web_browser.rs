//! Frozen browser metadata operations. No credentials or layout live here.
use crate::SessionId;
use serde::{Deserialize, Serialize};
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct Intent {
    pub request_id: String,
    pub resource: String,
    pub session: SessionId,
    pub created: u64,
    pub binding_generation: u64,
    pub revision: u64,
    pub fingerprint: String,
}
impl Intent {
    pub fn valid(&self) -> bool {
        crate::creation::Intent {
            request_id: self.request_id.clone(),
            resource: None,
            workspace: None,
            folder: None,
        }
        .valid()
            && !self.resource.is_empty()
            && self.resource.len() <= 160
            && self.fingerprint.len() == 64
            && self.fingerprint.bytes().all(|b| b.is_ascii_hexdigit())
            && self.binding_generation <= 9_007_199_254_740_991
            && self.revision < 9_007_199_254_740_991
    }
}
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(tag = "op", rename_all = "snake_case", deny_unknown_fields)]
pub enum Mutation {
    Url { url: String },
    Title { title: String },
    Profile { profile: Option<String> },
}
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct Receipt {
    pub intent: Intent,
    pub outcome: String,
    pub revision: Option<u64>,
    pub binding_generation: Option<u64>,
}
