//!
//!
//!
//!

pub mod agent_session;
pub mod attach;
pub mod cleanup;
pub mod creation;
pub mod lifecycle;
pub mod broker;
pub mod id;
pub mod model;
pub mod program_status;
pub mod paths;
pub mod pane;
pub mod transcript;
pub mod remote;
pub mod runtime;
pub mod runtime_draft_proof;
pub mod stdio;
pub mod version;

pub use id::SessionId;
pub use version::BUILD_SHA;
pub use model::{
    AgentSession, AgentTool, BACKGROUND_WORK, BLANK_PAGE, Liveness, REVIEW_PENDING_REASON, Session,
    SessionKind, SessionState, login_shell, normalize_url, sh_quote,
};
pub use remote::{
    RemoteFile, RemoteInfo, RemoteSpec, RemoteState, RemoteStatus, validate_remote_name,
};

pub fn now_millis() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

pub mod supervision;

pub mod teams;
pub mod web_browser;

pub mod schedule;

pub mod control_plane;
