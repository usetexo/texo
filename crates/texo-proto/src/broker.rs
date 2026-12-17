//!

use serde::{Deserialize, Serialize};

use crate::id::SessionId;
use crate::model::{Session, SessionKind, SessionState};

pub const SUBSCRIPTION_AUTOMATION_FEATURE: &str = "account_subscription_automation_v1";

/// New dispatchers check the execution Core before giving a legacy peer live input.
pub fn automated_target(request: &Request) -> Option<&SessionId> {
    use crate::agent_session::Action;
    match request {
        Request::AgentSession { session, control: Action::Send { .. } | Action::SendWithModel { .. }
            | Action::TeamMessage { .. } | Action::Wake { .. } } => Some(session),
        _ => None,
    }
}

pub fn has_subscription_guard(hello: &Response) -> bool {
    matches!(hello, Response::Hello { features, .. } if features.iter().any(|f| f == SUBSCRIPTION_AUTOMATION_FEATURE))
}

pub fn legacy_unrestricted_session(observed: &Response) -> bool {
    matches!(observed, Response::AgentSession { result } if matches!(result["agent"].as_str(),
        Some("codex" | "claude" | "opencode" | "deepseek" | "grok")))
}

pub const LEGACY_SUBSCRIPTION_MESSAGE: &str = "Target Core cannot verify subscription risk acknowledgement; upgrade Core on the execution machine and retry.";

///
pub const FEATURES: &[&str] = &[
    "session_supervision",
    "agent_teams",
    "agent_sessions",
    SUBSCRIPTION_AUTOMATION_FEATURE,
    crate::agent_session::MODEL_CONTROL_FEATURE,
    crate::agent_session::QUOTA_OVERRIDE_FEATURE,
    "creation_intent",
    "runtime_sources",
    "runtime_attach",
    "runtime_read",
    "runtime_draft_proof",
    "web_sessions",
    "web_session_command",
    "creation_source",
    "session_lifecycle",
    crate::cleanup::CLEANUP_FEATURE,
    #[cfg(target_os = "macos")]
    "isolation_standby",
    "restart_intent",
    "list_dir",
    "read_file",
    "file_preview_leases",
    "file_preview_source_v1",
    "read_attachment",
    "run_git",
    "session_git",
    "watch_git",
    "paths_exist",
    "transcript",
    "attach_agent",
    "read_agent_history",
    "codex_touched_files",
    "reload_relay",
    "engine_layout",
    "engine_settings",
    "engine_sync",
    #[cfg(texo_internal)]
    "control_plane_auto_dispatch_v1",
];

///
pub const MAX_FILE_CHUNK: u32 = 256 * 1024;

/// No workspace/layout content, credentials, notes, paths or transcript bodies.
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct RuntimeSession {pub session:String,pub created:u64,pub kind:String,pub archived:bool,#[serde(default,skip_serializing_if="Option::is_none")] pub host:Option<String>}
#[derive(Debug,Clone,Serialize,Deserialize,PartialEq,Eq)]
pub struct RuntimeSource {pub protocol:u32,pub resource:String,pub root:String,pub incarnation:String}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(tag = "op", rename_all = "snake_case", deny_unknown_fields)]
pub enum SessionGitAction {
    List,
    Diff { path: String, context: u32 },
    Clear { paths: Vec<String>, observation: String },
}

fn yes() -> bool {
    true
}

fn is_yes(v: &bool) -> bool {
    *v
}

/// An omitted source is the legacy hook reporting path.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum StatusSource {
    #[default]
    Hook,
    Program,
    Shell,
    Explicit,
}

impl StatusSource {
    fn is_hook(&self) -> bool { *self == Self::Hook }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(tag = "req", rename_all = "snake_case")]
pub enum Request {
    ControlPlaneQuery { query: crate::control_plane::ControlPlaneQuery },
    ControlPlaneCommand { command: crate::control_plane::ControlPlaneCommand },
    AgentTeamRelay { command: crate::teams::Relay },
    AgentTeam { control:crate::teams::Control },
    SessionLifecycle { control: crate::lifecycle::Action },
    SessionCleanup { control: crate::cleanup::Action },
    SessionSupervision { control: crate::supervision::Action },
    AgentSession { session: SessionId, control: crate::agent_session::Action },
    ///
    ///
    ListSessions {
        #[serde(default = "yes", skip_serializing_if = "is_yes")]
        include_archived: bool,
    },
    CreateSessionOnce {
        #[serde(flatten)]
        kind: SessionKind,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        title: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        parent: Option<SessionId>,
        creation: crate::creation::Intent,
        #[serde(default,skip_serializing_if="Option::is_none")]
        source: Option<crate::lifecycle::Target>,
        /// Reliable CLI Agent spawn: commits to the spawn settings and marks
        /// the supplied title as manual at creation.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        spawn_fingerprint: Option<String>,
    },
    CreationScope,
    /// Atomic, read-only runtime source + scalar session identities.
    ReadRuntime {origin:crate::runtime::Origin,epoch:Option<String>,before:Option<u64>},
    ReadRuntimeDraftProof(crate::runtime_draft_proof::Request),
    RuntimeSessions,
    /// Runtime source and full catalog from one owner lock, for bound /view rows.
    ///
    RuntimeCatalog {
        #[serde(default = "yes", skip_serializing_if = "is_yes")]
        include_archived: bool,
    },
    GetCreation {
        request_id: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        resource: Option<String>,
    },
    /// A durable operation receipt, separate from the session's business state.
    /// accepted/null never authorizes replay, including after a broker restart.
    RestartSessionOnce {
        session: SessionId,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        cols: Option<u16>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        rows: Option<u16>,
        restart: crate::creation::Intent,
    },
    GetRestart { request_id: String, resource: String },
    CreateSession {
        #[serde(flatten)]
        kind: SessionKind,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        title: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        parent: Option<SessionId>,
    },
    CloseSession {
        session: SessionId,
    },
    SetSessionArchived {
        session: SessionId,
        archived: bool,
    },
    ///
    ///
    RestartSession {
        session: SessionId,
        ///
        #[serde(default, skip_serializing_if = "Option::is_none")]
        cols: Option<u16>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        rows: Option<u16>,
    },
    AcknowledgeSession {
        session: SessionId,
    },
    ///
    RenameSession {
        session: SessionId,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        title: Option<String>,
    },
    ///
    SetSessionTask {
        session: SessionId,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        task: Option<String>,
    },
    ///
    SetSessionHandoff {
        session: SessionId,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        handoff: Option<String>,
    },
    ///
    TouchedFiles {
        session: SessionId,
        paths: Vec<String>,
    },
    /// Native Codex fileChange records, scoped to the current thread. A history
    /// replay initializes attribution once; it must not restore a user-cleared list.
    CodexTouchedFiles {
        session: SessionId,
        thread_id: String,
        paths: Vec<String>,
        #[serde(default)]
        replay: bool,
    },
    ///
    ClearTouchedFiles { session: SessionId },
    ///
    #[serde(alias = "set_session_terminal_title")]
    SetSessionContentTitle {
        session: SessionId,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        title: Option<String>,
    },
    /// One owning source snapshot, including zero binding generations.
    WebSessions,
    WebSessionCommand {intent:crate::web_browser::Intent,mutation:crate::web_browser::Mutation},
    WebSessionQuery {intent:crate::web_browser::Intent},
    ///
    ///
    SetSessionUrl { session: SessionId, url: String },
    ///
    ///
    SetShellCommands {
        session: SessionId,
        commands: Vec<crate::model::ShellCommand>,
    },
    SetSessionCwd {
        session: SessionId,
        cwd: std::path::PathBuf,
    },
    ///
    SetSessionWebProfile {
        session: SessionId,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        profile: Option<String>,
    },
    ///
    SetSessionAgent {
        session: SessionId,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        agent: Option<crate::model::AgentSession>,
    },
    SetSessionForeground {
        session: SessionId,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        program: Option<String>,
    },
    ///
    SetSessionProgress {
        session: SessionId,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        progress: Option<crate::model::TerminalProgress>,
    },
    SetSessionState {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        program_records: Option<Vec<crate::program_status::ProgramRecord>>,
        session: SessionId,
        #[serde(default, skip_serializing_if = "StatusSource::is_hook")]
        source: StatusSource,
        #[serde(flatten)]
        state: SessionState,
    },
    PutSnapshot {
        session: SessionId,
        snapshot: Vec<u8>,
    },
    ///
    ///
    Hello,
    ///
    Shutdown,
    Subscribe {
        /// Old subscribers must not receive event variants they cannot decode.
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        git_changes: bool,
    },

    //
    ListRemotes,
    /// Reload the account relay configuration written by the desktop client.
    ReloadRelay,
    ///
    AddRemote {
        #[serde(flatten)]
        spec: crate::remote::RemoteSpec,
    },
    ///
    RemoveRemote { name: String },
    ///
    ConnectRemote { name: String },
    DisconnectRemote { name: String },

    ///
    /// See `resolve_cwd`.
    ///
    ///
    ListDir {
        #[serde(default)]
        path: std::path::PathBuf,
    },

    ///
    ///
    ///
    RunGit {
        #[serde(default)]
        cwd: std::path::PathBuf,
        args: Vec<String>,
    },
    /// Narrow session-bound Git UI. Paths and commands are resolved by the broker.
    SessionGit {
        session: SessionId,
        expected_cwd: String,
        expected_created: u64,
        action: SessionGitAction,
    },

    ///
    ///
    ///
    PathsExist { paths: Vec<std::path::PathBuf> },
    /// Replace this request connection's repository watches. Disconnect releases them.
    /// Events are coalesced GitChanged notifications; older cores return an error.
    WatchGit { paths: Vec<std::path::PathBuf> },

    ///
    ///
    /// Read a saved panel page without attaching to or starting a host.
    ReadAgentHistory {
        session: SessionId,
        #[serde(default)] epoch: Option<String>,
        #[serde(default)] before: Option<u64>,
    },
    Transcript {
        session: SessionId,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        limit: Option<usize>,
    },

    ///
    ///
    ///
    ReadFile {
        path: std::path::PathBuf,
        #[serde(default)]
        offset: u64,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        len: Option<u32>,
    },

    /// Source-bound read-only directory/byte leases for file sessions. No writes,
    /// caller-selected roots, shell execution or returned native handles.
    FilePreview { source: RuntimeSource, command: serde_json::Value },

    ///
    ReadAttachment {
        session: SessionId,
        name: String,
        #[serde(default)]
        offset: u64,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        len: Option<u32>,
    },

    ///
    ///
    ///
    /// Distinct wire name: an old broker must reject, never ignore the origin.
    AttachRuntime {session:SessionId,runtime:crate::runtime::Attach,#[serde(default)] history:bool,#[serde(default)] after:Option<u64>,#[serde(default)] epoch:Option<String>,#[serde(default)] before:Option<u64>},
    AttachSession { session: SessionId, #[serde(default,skip_serializing_if="Option::is_none")] runtime:Option<crate::runtime::Attach> },
    /// Panel read model plus a resumable live tail. Old session hosts are supported.
    AttachAgent {
        session: SessionId,
        #[serde(default,skip_serializing_if="Option::is_none")] runtime:Option<crate::runtime::Attach>,
        #[serde(default)] after: Option<u64>,
        #[serde(default)] epoch: Option<String>,
        #[serde(default)] before: Option<u64>,
        #[serde(default)] first: bool,
    },
    /// Engine-owned workspace layout & CRDT transaction authority (M3).
    EngineLayoutQuery,
    EngineLayoutCommand {
        request: serde_json::Value,
    },
    EngineWorkspacesLoad,
    EngineWorkspacesSave {
        workspaces: serde_json::Value,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        intentionally_removed_folders: Vec<String>,
    },
    /// Engine-owned atomic settings.json authority (M3).
    EngineSettingsGet,
    EngineSettingsPatch {
        patch: serde_json::Value,
    },
    /// Engine-owned E2EE vault & cloud sync authority (M3).
    EngineSyncStatus,
    EngineSyncNow {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        reason: Option<String>,
    },
    EngineSyncReload,
}

/// Live status snapshot reported by the Engine-owned E2EE sync loop (M3).
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct EngineSyncState {
    /// `"off"` | `"idle"` | `"syncing"` | `"failed"`
    pub phase: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub account: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_synced_ms: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub has_recovery: Option<bool>,
    #[serde(default)]
    pub revision: u64,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(tag = "res", rename_all = "snake_case")]
pub enum Response {
    ControlPlaneReply { reply: serde_json::Value },
    AgentTeam { result:serde_json::Value },
    WebSessions {
        resource:String,
        sessions:Vec<Session>,
        binding_generations:std::collections::BTreeMap<SessionId,u64>,
        metadata_revisions:std::collections::BTreeMap<SessionId,u64>,
        /// Only the exact CAS Profile(None) transition is supported for
        /// archived rows. Missing on an old owner means unsupported.
        #[serde(default)]
        profile_reference_clear_archived: bool,
    },

    WebSessionReceipt {receipt:crate::web_browser::Receipt},
    SessionLifecycle { value: crate::lifecycle::Reply },
    SessionCleanup { result: serde_json::Value },
    SessionSupervision { result: serde_json::Value },
    AgentSession { result: serde_json::Value },
    CreationScope {scope:String},
    RuntimeRead {origin:crate::runtime::Origin,page:Option<serde_json::Value>},
    RuntimeDraftProof(crate::runtime_draft_proof::Reply),
    RuntimeSessions { protocol:u32, resource:String, root:String, incarnation:String, sessions:Vec<RuntimeSession> },
    RuntimeCatalog { source:RuntimeSource, sessions:Vec<Session> },
    Restart { receipt: Option<Box<crate::creation::Receipt>>, session: Option<Box<Session>> },
    Creation { receipt: Option<Box<crate::creation::Receipt>>, session: Option<Box<Session>> },
    Ok,
    Sessions { sessions: Vec<Session> },
    Session { session: Box<Session> },
    ///
    Hello {
        build: String,
        pid: u32,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        exe: Option<String>,
        ///
        ///
        ///
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        features: Vec<String>,
    },
    Remotes {
        remotes: Vec<crate::remote::RemoteStatus>,
    },
    Remote {
        remote: Box<crate::remote::RemoteStatus>,
    },
    Dir { dir: DirListing },
    ///
    ///
    Git {
        stdout: String,
        stderr: String,
        code: i32,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        truncated: bool,
    },
    SessionGit { value: serde_json::Value },
    Exists { exists: Vec<bool> },
    AgentHistory { session: SessionId, page: serde_json::Value },
    Transcript {
        turns: Vec<crate::transcript::Turn>,
    },
    ///
    File {
        data: String,
        size: u64,
    },

    /// Reply to a source-bound file-session lease command.
    FilePreview { source: RuntimeSource, value: serde_json::Value },
    EngineLayout { value: serde_json::Value, revision: u64 },
    EngineWorkspaces { workspaces: Option<serde_json::Value>, revision: u64 },
    EngineSettings { value: serde_json::Value, revision: u64 },
    EngineSync { status: EngineSyncState },
    Error { message: String },
}

///
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct DirListing {
    ///
    pub path: std::path::PathBuf,
    pub parent: Option<std::path::PathBuf>,
    ///
    pub home: std::path::PathBuf,
    pub entries: Vec<DirEntry>,
    ///
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub truncated: bool,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct DirEntry {
    pub name: String,
    pub path: std::path::PathBuf,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub hidden: bool,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(tag = "event", rename_all = "snake_case")]
pub enum Event {
    ControlPlaneChanged { scope: String, seq: i64 },
    GitChanged { paths: Vec<std::path::PathBuf> },
    SessionAdded { session: Box<Session> },
    SessionChanged { session: Box<Session> },
    SessionRemoved { session: SessionId },
    ///
    RemoteChanged { remote: Box<crate::remote::RemoteStatus> },
    RemoteRemoved { remote: String },
    LayoutChanged { revision: u64 },
    SettingsChanged { revision: u64 },
    SyncStateChanged { status: EngineSyncState },
    VaultChanged { revision: u64 },
    HostMemoryChanged {
        blocked: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        reason: Option<String>,
    },
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Envelope<T> {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub seq: Option<u64>,
    #[serde(flatten)]
    pub body: T,
}

impl<T> Envelope<T> {
    pub fn new(seq: u64, body: T) -> Self {
        Self {
            seq: Some(seq),
            body,
        }
    }

    pub fn bare(body: T) -> Self {
        Self { seq: None, body }
    }
}

#[derive(Debug, PartialEq, Eq)]
pub enum Resolved<'a> {
    None,
    One(&'a Session),
    Ambiguous(Vec<&'a Session>),
}

pub fn resolve_prefix<'a>(sessions: &'a [Session], prefix: &str) -> Resolved<'a> {
    let hits: Vec<&Session> = sessions
        .iter()
        .filter(|s| s.id.matches_prefix(prefix))
        .collect();
    match hits.len() {
        0 => Resolved::None,
        1 => Resolved::One(hits[0]),
        _ => Resolved::Ambiguous(hits),
    }
}

#[cfg(test)]
mod tests {
    use std::path::PathBuf;

    use super::*;
    use crate::model::Liveness;

    fn session(id: &str) -> Session {
        Session {
            creation: None,
            id: SessionId::from_raw(id),
            kind: SessionKind::Terminal {
                command: vec!["zsh".into()],
                cwd: PathBuf::from("/tmp"),
                env: vec![],
                login: false,
                tmux: false,
            },
            title: "zsh".into(),
            archived: false,
            foreground: None,
            shell_commands: Vec::new(),
            program_records: vec![],
            terminal_reports: false,
            renamed: false,
            content_title: None,
            task: None,
            state: SessionState::Idle,
            liveness: Liveness::Restorable,
            created_at: 0,
            snapshot: None,
            parent: None,
            agent: None,
            host_build: None,
            touched: Vec::new(),
            touched_thread: None,
            touched_after: None,
            handoff: None,
            progress: None,
        }
    }

    #[test]
    fn requests_round_trip_as_ndjson() {
        let reqs = vec![
            Request::ListSessions { include_archived: true },
            Request::ListSessions { include_archived: false },
            Request::CreateSession {
                kind: SessionKind::Terminal {
                    command: vec!["claude".into()],
                    cwd: PathBuf::from("/tmp"),
                    env: vec![("TERM".into(), "xterm-256color".into())],
                    login: false,
                    tmux: true,
                },
                title: None,
                parent: None,
            },
            Request::CreateSession {
                kind: SessionKind::Web {
                    url: "https://ghostty.org".into(),
                    profile: Some("6f1a2b3c-4d5e-4f60-8a91-b2c3d4e5f607".into()),
                    on_host: false,
                    binding_generation: 0, metadata_revision:0,
                },
                title: None,
                parent: Some(SessionId::from_raw("a3f9k2")),
            },
            Request::SetSessionState {
                program_records: None,
                source: Default::default(),
                session: SessionId::from_raw("a3f9k2"),
                state: SessionState::Waiting {
                    why: Some("批权限".into()),
                },
            },
            Request::SetSessionUrl {
                session: SessionId::from_raw("b7m2xq"),
                url: "https://ghostty.org/docs".into(),
            },
            Request::SetSessionWebProfile {
                session: SessionId::from_raw("b7m2xq"),
                profile: Some("6f1a2b3c-4d5e-4f60-8a91-b2c3d4e5f607".into()),
            },
            Request::SetSessionWebProfile {
                session: SessionId::from_raw("b7m2xq"),
                profile: None,
            },
            Request::SetSessionAgent {
                session: SessionId::from_raw("a3f9k2"),
                agent: Some(crate::model::AgentSession {
                    tool: crate::model::AgentTool::Claude,
                    id: "df9915da-cfaa-4f7b-9507-b249e16c600c".into(),
                    cwd: PathBuf::from("/Users/me/proj"),
                }),
            },
            Request::SetSessionAgent {
                session: SessionId::from_raw("a3f9k2"),
                agent: None,
            },
            Request::SetSessionArchived {
                session: SessionId::from_raw("a3f9k2"),
                archived: true,
            },
            Request::RestartSession {
                session: SessionId::from_raw("a3f9k2"),
                cols: Some(208),
                rows: Some(51),
            },
            Request::RestartSession {
                session: SessionId::from_raw("a3f9k2"),
                cols: None,
                rows: None,
            },
            Request::AcknowledgeSession {
                session: SessionId::from_raw("a3f9k2"),
            },
            Request::Hello,
            Request::Shutdown,
            Request::Subscribe { git_changes: false },
            Request::ListRemotes,
            Request::AddRemote {
                spec: crate::remote::RemoteSpec {
                    name: "dev".into(),
                    host: "me@dev.example.org".into(),
                    texo_home: Some("/home/me/.texo".into()),
                    texo_bin: None,
                    auto: true,
                },
            },
            Request::RemoveRemote { name: "dev".into() },
            Request::ConnectRemote { name: "dev".into() },
            Request::DisconnectRemote { name: "dev".into() },
            Request::AttachSession {
                session: SessionId::from_raw("a3f9k2"),runtime:None,
            },
        ];
        for req in reqs {
            let line = serde_json::to_string(&Envelope::new(7, req.clone())).unwrap();
            assert!(!line.contains('\n'), "NDJSON 的一帧里不能有换行");
            let back: Envelope<Request> = serde_json::from_str(&line).unwrap();
            assert_eq!(back.seq, Some(7));
            assert_eq!(
                serde_json::to_value(&back.body).unwrap(),
                serde_json::to_value(&req).unwrap()
            );
        }
    }

    ///
    #[test]
    fn list_sessions_stays_wire_compatible_in_both_directions() {
        let everything = Request::ListSessions { include_archived: true };
        assert_eq!(
            serde_json::to_string(&everything).unwrap(),
            r#"{"req":"list_sessions"}"#,
            "默认值不该写进线格式"
        );
        let live_only = Request::ListSessions { include_archived: false };
        assert_eq!(
            serde_json::to_string(&live_only).unwrap(),
            r#"{"req":"list_sessions","include_archived":false}"#
        );

        #[derive(Deserialize)]
        #[serde(tag = "req", rename_all = "snake_case")]
        enum OldBrokerRequest {
            ListSessions,
        }
        let line = serde_json::to_string(&live_only).unwrap();
        serde_json::from_str::<OldBrokerRequest>(&line)
            .expect("老 broker 必须容忍这个字段，否则新 app 连上去连列表都拿不到");

        let back: Request = serde_json::from_str(r#"{"req":"list_sessions"}"#).unwrap();
        assert!(
            matches!(back, Request::ListSessions { include_archived: true }),
            "不传字段 = 全发，一个字都不能少"
        );
    }

    #[test]
    fn runtime_catalog_stays_wire_compatible_in_both_directions() {
        let everything = Request::RuntimeCatalog { include_archived: true };
        assert_eq!(serde_json::to_string(&everything).unwrap(), r#"{"req":"runtime_catalog"}"#);
        let live_only = Request::RuntimeCatalog { include_archived: false };
        let line = serde_json::to_string(&live_only).unwrap();
        assert_eq!(line, r#"{"req":"runtime_catalog","include_archived":false}"#);

        #[derive(Deserialize)]
        #[serde(tag = "req", rename_all = "snake_case")]
        enum OldBrokerRequest {
            RuntimeCatalog,
        }
        serde_json::from_str::<OldBrokerRequest>(&line).expect("老 broker 必须容忍这个字段");
        let with_seq: Envelope<Request> = serde_json::from_str(r#"{"seq":1,"req":"runtime_catalog","include_archived":false}"#).unwrap();
        assert!(matches!(with_seq.body, Request::RuntimeCatalog { include_archived: false }));
    }

    #[test]
    fn a_title_report_from_an_older_session_host_still_parses() {
        let line = r#"{"seq":1,"req":"set_session_terminal_title","session":"a3f9k2","title":"Claude Code"}"#;
        let back: Envelope<Request> = serde_json::from_str(line).unwrap();
        match back.body {
            Request::SetSessionContentTitle { session, title } => {
                assert_eq!(session, SessionId::from_raw("a3f9k2"));
                assert_eq!(title.as_deref(), Some("Claude Code"));
            }
            other => panic!("该解成 SetSessionContentTitle，实际 {other:?}"),
        }
    }

    #[test]
    fn an_older_broker_answers_hello_with_an_error_not_a_version() {
        let line = r#"{"seq":1,"res":"error","message":"请求解析失败：unknown variant `hello`"}"#;
        let back: Envelope<Response> = serde_json::from_str(line).unwrap();
        assert!(matches!(back.body, Response::Error { .. }));
    }

    ///
    #[test]
    fn the_android_client_only_asks_for_features_this_build_actually_has() {
        let kotlin = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../test-fixtures/Features.txt");
        let src = std::fs::read_to_string(&kotlin)
            .unwrap_or_else(|e| panic!("读不到 {}：{e}", kotlin.display()));

        let used: Vec<String> = src
            .lines()
            .filter_map(|l| {
                let l = l.trim();
                let rest = l.strip_prefix("const val ")?;
                let (_, value) = rest.split_once('=')?;
                Some(value.trim().trim_matches('"').to_string())
            })
            .collect();

        assert!(!used.is_empty(), "解不出 Android 用到的能力 —— 是不是那个文件的写法变了？");
        for name in used {
            assert!(
                FEATURES.contains(&name.as_str()),
                "Android 要用 `{name}`，而这一版的 FEATURES 里没有。\n\
                 要么名字写错了，要么这条能力还没加进 FEATURES —— 后者的后果是\n\
                 客户端永远以为对面太旧，功能白白不显示，而且哪儿都不报错。"
            );
        }
    }

    #[test]
    fn an_older_broker_reports_no_features_at_all() {
        let line = r#"{"seq":1,"res":"hello","build":"20a98af","pid":536580}"#;
        let env: Envelope<Response> = serde_json::from_str(line).unwrap();
        match env.body {
            Response::Hello { features, build, .. } => {
                assert!(features.is_empty(), "老 broker 不该凭空长出能力");
                assert_eq!(build, "20a98af");
            }
            other => panic!("该解成 hello，实际 {other:?}"),
        }
    }

    #[test]
    fn git_subscription_is_opt_in_and_compatible_with_older_cores() {
        let old: Request = serde_json::from_str(r#"{"req":"subscribe"}"#).unwrap();
        assert!(matches!(old, Request::Subscribe { git_changes: false }));
        #[derive(Deserialize)]
        #[serde(tag = "req", rename_all = "snake_case")]
        enum OldRequest { Subscribe }
        let _: OldRequest = serde_json::from_str(r#"{"req":"subscribe","git_changes":true}"#).unwrap();
        let event = Event::GitChanged { paths: vec!["/repo one".into()] };
        let wire = serde_json::to_value(event).unwrap();
        assert_eq!(wire["event"], "git_changed");
        assert_eq!(wire["paths"][0], "/repo one");
    }

    #[test]
    fn read_file_defaults_to_the_first_chunk() {
        let first: Request = serde_json::from_str(r#"{"req":"read_file","path":"/tmp/a.png"}"#).unwrap();
        match first {
            Request::ReadFile { path, offset, len } => {
                assert_eq!(path, std::path::PathBuf::from("/tmp/a.png"));
                assert_eq!(offset, 0, "不写 offset 就是从头读");
                assert_eq!(len, None, "不写 len 就是尽量一片，具体上限由 broker 兜");
            }
            other => panic!("该解成 read_file，实际 {other:?}"),
        }
        let later: Request = serde_json::from_str(
            r#"{"req":"read_file","path":"/tmp/a.png","offset":262144,"len":1024}"#,
        )
        .unwrap();
        assert!(matches!(later, Request::ReadFile { offset: 262144, len: Some(1024), .. }));

        let attachment: Request = serde_json::from_str(
            r#"{"req":"read_attachment","session":"a3f9k2","name":"shot.png"}"#,
        )
        .unwrap();
        assert!(matches!(attachment, Request::ReadAttachment { offset: 0, len: None, .. }));
    }

    #[test]
    fn archived_profile_clear_capability_is_explicit_in_the_original_snapshot() {
        let mut raw=serde_json::json!({"res":"web_sessions","resource":"original-core","sessions":[],"binding_generations":{},"metadata_revisions":{}});
        let Response::WebSessions {profile_reference_clear_archived,..}=serde_json::from_value(raw.clone()).unwrap() else {panic!()};
        assert!(!profile_reference_clear_archived);
        raw["profile_reference_clear_archived"]=serde_json::json!(true);
        let Response::WebSessions {profile_reference_clear_archived,..}=serde_json::from_value(raw.clone()).unwrap() else {panic!()};
        assert!(profile_reference_clear_archived);
        raw["profile_reference_clear_archived"]=serde_json::json!("true");
        assert!(serde_json::from_value::<Response>(raw).is_err());
    }
    #[test]
    fn every_feature_names_a_request_this_build_actually_accepts() {
        for name in FEATURES {
            let probe = match *name {
                "agent_teams" => r#"{"req":"agent_team","control":{"actor":"a3f9k2","request_id":"read-team","command":{"action":"status"}}}"#.to_string(),
                "runtime_read"=>r#"{"req":"read_runtime","origin":{"protocol":1,"machine":"local","source":{"protocol":1,"resource":"r","root":"root","incarnation":"owner"},"session":"a3f9k2","created":1,"kind":"agent_stream"},"epoch":null,"before":null}"#.to_string(),
                "runtime_draft_proof"=>r#"{"req":"read_runtime_draft_proof","origin":{"protocol":1,"machine":"local","source":{"protocol":1,"resource":"r","root":"root","incarnation":"owner"},"session":"a3f9k2","created":1,"kind":"agent_stream"},"query":{"kind":"baseline"}}"#.to_string(),
                "runtime_attach"=>r#"{"req":"attach_runtime","session":"a3f9k2","runtime":{"protocol":1,"machine":"local","source":{"protocol":1,"resource":"r","root":"root","incarnation":"owner"},"session":"a3f9k2","created":1,"kind":"terminal","host":"h"}}"#.to_string(),
                "web_session_command" => r#"{"req":"web_session_query","intent":{"request_id":"c6de4f93-ec77-4816-97d3-1d2c35c2d84e","resource":"root","session":"a3f9k2","created":1,"binding_generation":0,"revision":0,"fingerprint":"0000000000000000000000000000000000000000000000000000000000000000"}}"#.to_string(),
                "web_sessions" => r#"{"req":"web_sessions"}"#.to_string(),
                "session_lifecycle" => r#"{"req":"session_lifecycle","control":{"action":"inspect","session":"a3f9k2","expected_created":0}}"#.to_string(),
                "session_cleanup" => r#"{"req":"session_cleanup","control":{"op":"inspect","session":"a3f9k2"}}"#.to_string(),
                "isolation_standby" => r#"{"req":"session_cleanup","control":{"op":"warm_isolated","source":"/tmp"}}"#.to_string(),
                SUBSCRIPTION_AUTOMATION_FEATURE => r#"{"req":"agent_session","session":"a3f9k2","control":{"action":"observe"}}"#.to_string(),
                crate::agent_session::MODEL_CONTROL_FEATURE => r#"{"req":"agent_session","session":"a3f9k2","control":{"action":"read_model"}}"#.to_string(),
                crate::agent_session::QUOTA_OVERRIDE_FEATURE => r#"{"req":"agent_session","session":"a3f9k2","control":{"action":"send","request_id":"req_1","text":"hi","allow_quota_override":true}}"#.to_string(),
                "session_supervision" => r#"{"req":"session_supervision","control":{"action":"status","parent":"a3f9k2"}}"#.to_string(),
                "agent_sessions" => r#"{"req":"agent_session","session":"a3f9k2","control":{"action":"read"}}"#.to_string(),
                "restart_intent" => r#"{"req":"get_restart","request_id":"c6de4f93-ec77-4816-97d3-1d2c35c2d84e","resource":"root"}"#.to_string(),
                "creation_source" => r#"{"req":"create_session_once","kind":"file","path":"/private","creation":{"requestId":"c6de4f93-ec77-4816-97d3-1d2c35c2d84e","resource":"root"},"source":{"session":"a3f9k2","expectedCreated":42}}"#.to_string(),
                "creation_intent" => r#"{"req":"get_creation","request_id":"c6de4f93-ec77-4816-97d3-1d2c35c2d84e"}"#.to_string(),
                "runtime_sources" => {
                    let catalog: Request = serde_json::from_str(r#"{"req":"runtime_catalog"}"#).unwrap();
                    assert!(matches!(catalog, Request::RuntimeCatalog { include_archived: true }));
                    r#"{"req":"runtime_sessions"}"#.to_string()
                }
                "list_dir" => r#"{"req":"list_dir","path":"/tmp"}"#.to_string(),
                "read_file" => r#"{"req":"read_file","path":"/tmp/a.png"}"#.to_string(),
                "file_preview_leases" | "file_preview_source_v1" => r#"{"req":"file_preview","source":{"protocol":1,"resource":"r","root":"root","incarnation":"owner"},"command":{"action":"open","id":"c6de4f93-ec77-4816-97d3-1d2c35c2d84e","session":"a3f9k2","expected_created":1,"expected_path":"/private"}}"#.to_string(),
                "read_attachment" => {
                    r#"{"req":"read_attachment","session":"a3f9k2","name":"shot.png"}"#.to_string()
                }
                "run_git" => r#"{"req":"run_git","cwd":"/tmp","args":[]}"#.to_string(),
                "session_git" => r#"{"req":"session_git","session":"a3f9k2","expected_cwd":"/tmp","expected_created":1,"action":{"op":"list"}}"#.to_string(),
                "watch_git" => r#"{"req":"watch_git","paths":["/tmp"]}"#.to_string(),
                "paths_exist" => r#"{"req":"paths_exist","paths":[]}"#.to_string(),
                "read_agent_history" => r#"{"req":"read_agent_history","session":"a3f9k2","epoch":"original","before":12}"#.to_string(),
                "attach_agent" => r#"{"req":"attach_agent","session":"a3f9k2"}"#.to_string(),
                "codex_touched_files" => r#"{"req":"codex_touched_files","session":"a3f9k2","thread_id":"thread-a","paths":[],"replay":false}"#.to_string(),
                "reload_relay" => r#"{"req":"reload_relay"}"#.to_string(),
                "engine_layout" => r#"{"req":"engine_layout_query"}"#.to_string(),
                "engine_settings" => r#"{"req":"engine_settings_get"}"#.to_string(),
                "engine_sync" => r#"{"req":"engine_sync_status"}"#.to_string(),
                "transcript" => r#"{"req":"transcript","session":"a3f9k2"}"#.to_string(),
                #[cfg(texo_internal)]
                "control_plane_auto_dispatch_v1" => r#"{"req":"control_plane_query","query":{"v":1,"op":"dispatch.status","args":{}}}"#.to_string(),
                other => panic!("FEATURES 里多了一条没人认领的：{other}"),
            };
            serde_json::from_str::<Request>(&probe)
                .unwrap_or_else(|e| panic!("{name} 解不出 Request：{e}"));
        }
        assert_eq!(
            FEATURES.contains(&"control_plane_auto_dispatch_v1"),
            cfg!(texo_internal)
        );
    }

    #[test]
    fn file_preview_wire_requires_and_preserves_runtime_source() {
        let source=RuntimeSource{protocol:1,resource:"resource".into(),root:"root".into(),incarnation:"owner".into()};
        let mut input=serde_json::json!({"req":"file_preview","source":source,"command":{"action":"close","id":"c6de4f93-ec77-4816-97d3-1d2c35c2d84e","session":"private-file"}});
        let request:Request=serde_json::from_value(input.clone()).unwrap();
        let Request::FilePreview{source:captured,..}=request else{panic!("source-bound preview")};
        assert_eq!(captured,source);
        input.as_object_mut().unwrap().remove("source");
        assert!(serde_json::from_value::<Request>(input).is_err(),"legacy unbound lease requests must not silently substitute the current broker");
        let response=serde_json::to_value(Response::FilePreview{source:captured,value:serde_json::json!({"kind":"closed"})}).unwrap();
        assert_eq!(response["source"],serde_json::to_value(source).unwrap());
    }

    #[test]
    fn an_older_broker_answers_the_remote_requests_with_an_error() {
        let line = r#"{"seq":1,"res":"error","message":"请求解析失败：unknown variant `list_remotes`"}"#;
        let back: Envelope<Response> = serde_json::from_str(line).unwrap();
        assert!(matches!(back.body, Response::Error { .. }));
    }

    #[test]
    fn a_remote_event_keeps_its_discriminants_separate() {
        let ev = serde_json::to_value(Event::RemoteChanged {
            remote: Box::new(crate::remote::RemoteStatus {
                display_name: None,
                spec: crate::remote::RemoteSpec {
                    name: "dev".into(),
                    host: "dev.example.org".into(),
                    texo_home: None,
                    texo_bin: None,
                    auto: true,
                },
                state: crate::remote::RemoteState::Up {
                    build: Some("5f9a098".into()),
                    home: Some("/home/me".into()),
                    machine: Some("2b1f0c4e-…".into()),
                },
                socket: PathBuf::from("/Users/x/.texo/run/r-dev.sock"),
                is_self: false,
            }),
        })
        .unwrap();
        assert_eq!(ev["event"], "remote_changed");
        assert_eq!(ev["remote"]["state"], "up");
        assert_eq!(ev["remote"]["name"], "dev");
        assert_eq!(ev["remote"]["build"], "5f9a098");
    }

    #[test]
    fn responses_and_events_stay_distinguishable() {
        let res = serde_json::to_value(Response::Ok).unwrap();
        assert_eq!(res["res"], "ok");

        let ev = serde_json::to_value(Event::SessionRemoved {
            session: SessionId::from_raw("a3f9k2"),
        })
        .unwrap();
        assert_eq!(ev["event"], "session_removed");
    }

    #[test]
    fn a_prefix_that_hits_exactly_one_session_resolves() {
        let sessions = vec![session("a3f9k2"), session("b7m2xq")];
        assert_eq!(
            resolve_prefix(&sessions, "a3f"),
            Resolved::One(&sessions[0])
        );
        assert_eq!(resolve_prefix(&sessions, "zzz"), Resolved::None);
    }

    #[test]
    fn an_ambiguous_prefix_reports_every_candidate() {
        let sessions = vec![session("a3f9k2"), session("a3fxxx"), session("b7m2xq")];
        match resolve_prefix(&sessions, "a3f") {
            Resolved::Ambiguous(hits) => assert_eq!(hits.len(), 2),
            other => panic!("该报歧义，实际 {other:?}"),
        }
    }

    #[test]
    fn an_empty_prefix_never_silently_picks_a_session() {
        let sessions = vec![session("a3f9k2")];
        assert_eq!(resolve_prefix(&sessions, ""), Resolved::None);
    }

    ///
    #[test]
    fn the_json_shape_matches_the_golden_the_swift_client_reads() {
        let mut term = session("a3f9k2");
        term.title = "claude".into();
        term.content_title = Some("Claude Code".into());
        term.task = Some("整理今日的热门新闻".into());
        term.foreground = Some("claude".into());
        term.state = SessionState::Waiting {
            why: Some("要批 Bash 权限".into()),
        };
        term.liveness = Liveness::Hosted {
            socket: PathBuf::from("/Users/x/.texo/run/s-a3f9k2.sock"),
            pid: 4242,
                admission:None,
        };
        term.created_at = 1_754_400_000_000;
        term.host_build = Some("5f9a098".into());
        term.agent = Some(crate::model::AgentSession {
            tool: crate::model::AgentTool::Claude,
            id: "df9915da-cfaa-4f7b-9507-b249e16c600c".into(),
            cwd: PathBuf::from("/Users/x/proj"),
        });
        term.touched = vec![
            "/Users/x/proj/src/app.rs".into(),
            "/Users/x/proj/notes.md".into(),
        ];

        let mut web = session("b7m2xq");
        web.kind = SessionKind::Web {
            url: "http://localhost:3000/settings".into(),
            profile: Some("6f1a2b3c-4d5e-4f60-8a91-b2c3d4e5f607".into()),
            on_host: false,
            binding_generation: 0, metadata_revision:0,
        };
        web.title = "http://localhost:3000/settings".into();
        web.content_title = Some("设置 · 我的应用".into());
        web.state = SessionState::Busy {
            what: Some("加载中".into()),
        };
        web.parent = Some(SessionId::from_raw("a3f9k2"));

        let mut file = session("c1d2e3");
        file.kind = SessionKind::File {
            path: PathBuf::from("/tmp/notes.md"),
        };
        file.title = "notes.md".into();
        file.state = SessionState::Exited { code: 1 };

        let dir = Response::Dir {
            dir: DirListing {
                path: PathBuf::from("/root/proj"),
                parent: Some(PathBuf::from("/root")),
                home: PathBuf::from("/root"),
                entries: vec![
                    DirEntry {
                        name: ".config".into(),
                        path: PathBuf::from("/root/proj/.config"),
                        hidden: true,
                    },
                    DirEntry {
                        name: "src".into(),
                        path: PathBuf::from("/root/proj/src"),
                        hidden: false,
                    },
                ],
                truncated: false,
            },
        };

        let ndjson = format!(
            "{}\n{}\n",
            serde_json::to_string(&Envelope::new(
                1,
                Response::Sessions {
                    sessions: vec![term, web, file],
                }
            ))
            .unwrap(),
            serde_json::to_string(&Envelope::new(2, dir)).unwrap()
        );

        let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../app/Tests/TexoCoreTests/Fixtures/broker-responses.ndjson");

        if std::env::var_os("TEXO_UPDATE_GOLDEN").is_some() {
            std::fs::create_dir_all(path.parent().unwrap()).unwrap();
            std::fs::write(&path, &ndjson).unwrap();
            return;
        }

        let golden = std::fs::read_to_string(&path).unwrap_or_else(|e| {
            panic!(
                "读不到 {}（{e}）。第一次生成：TEXO_UPDATE_GOLDEN=1 cargo test -p texo-proto",
                path.display()
            )
        });
        assert_eq!(
            ndjson, golden,
            "JSON 形状变了。确认这是有意的，然后 TEXO_UPDATE_GOLDEN=1 重新生成，\
             并同步改 Swift 侧"
        );
    }
}
