//! Incarnation-bound session commands. An accepted receipt never authorizes replay.
use serde::{Deserialize, Serialize};
use crate::{Session, SessionId};

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all="camelCase",deny_unknown_fields)]
pub struct Target { pub session:SessionId, pub expected_created:u64 }

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Origin { pub window:Option<String>, pub workspace:Option<String>, pub folder:Option<String> }
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Intent {
    pub request_id: String,
    pub resource: String,
    pub session: SessionId,
    pub expected_created: u64,
    #[serde(default,skip_serializing_if="Option::is_none")]
    pub origin:Option<Origin>,
}
impl Intent {
    pub fn valid(&self) -> bool {
        crate::creation::Intent { request_id:self.request_id.clone(),resource:None,workspace:None,folder:None }.valid()
            && !self.resource.is_empty() && self.resource.len() <= 160
            && self.origin.as_ref().is_none_or(|o|o.window.as_ref().is_none_or(|w|!w.is_empty()&&w.len()<=160)
                && crate::creation::Intent{request_id:self.request_id.clone(),resource:None,workspace:o.workspace.clone(),folder:o.folder.clone()}.valid())
    }
}
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag="kind", rename_all="snake_case", deny_unknown_fields)]
pub enum Operation {
    Close { #[serde(default)] confirmed_active: bool },
    Rename { title: Option<String> },
    Acknowledge,
    Resume { cols: Option<u16>, rows: Option<u16> },
}
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(tag="action",rename_all="snake_case",deny_unknown_fields)]
pub enum Action {
    Inspect { session:SessionId, expected_created:u64, #[serde(default)] resource:Option<String> },
    Apply { intent:Intent, operation:Operation },
    Query { request_id:String, resource:String },
}
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all="snake_case")]
pub enum Status { Accepted, Ready, Rejected }
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Receipt {
    pub intent:Intent,
    pub operation:Operation,
    pub status:Status,
    #[serde(default,skip_serializing_if="Option::is_none")]
    pub reason:Option<String>,
    /// Only resume uses this executable-stage evidence; queries read durable state.
    #[serde(default,skip_serializing_if="Option::is_none")]
    pub prior_host:Option<crate::Liveness>,
}
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Reply {
    pub resource:String,
    pub receipt:Option<Receipt>,
    pub session:Option<Box<Session>>,
    pub pending:Vec<Receipt>,
}
