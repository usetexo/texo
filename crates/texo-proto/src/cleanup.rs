//! Session process-scope and managed-disk cleanup protocol types.
//!
//! Keeps `texo` generic: `texo` never hardcodes workspace conventions like `.work/`.
//! Callers either opt into native isolated workspaces (`PrepareIsolated`) or
//! explicitly register owned paths (`AddPath`).

use std::path::PathBuf;

use serde::{Deserialize, Serialize};

use crate::id::SessionId;

/// Broker capability advertised in `Response::Hello.features`.
pub const CLEANUP_FEATURE: &str = "session_cleanup";

/// Default retention for soft-trashed directories on archive (7 days).
pub const DEFAULT_TRASH_TTL_MS: u64 = 7 * 24 * 60 * 60 * 1000;

/// Backend strategy for native isolated workspaces.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum IsolationMode {
    /// Copy-on-Write filtered clone (APFS `clonefile` / Linux `reflink`),
    /// avoiding Git worktree branch-lock constraints.
    #[default]
    Cow,
    /// Detached Git worktree at source HEAD.
    Worktree,
}

impl IsolationMode {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Cow => "cow",
            Self::Worktree => "worktree",
        }
    }
}

/// Request parameters for creating a native isolated workspace.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct IsolationSpec {
    #[serde(default)]
    pub mode: IsolationMode,
    /// Optional custom parent root (e.g. a same-volume workspace root so CoW
    /// remains zero-copy and parent-workspace discovery keeps working).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub root: Option<PathBuf>,
}

/// Ownership classification for a session's managed filesystem path.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ManagedPathKind {
    /// Externally created path explicitly registered to this session.
    #[default]
    Owned,
    /// Native isolated workspace created by `texo`.
    IsolatedWorkspace,
}

/// Soft-trash metadata recorded when an archived session's managed path is
/// moved to same-volume trash for fast `unarchive` restore.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct TrashedPath {
    pub trash_path: PathBuf,
    pub trashed_at_ms: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expires_at_ms: Option<u64>,
}

/// A filesystem path whose lifecycle is managed with a session.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ManagedPath {
    pub path: PathBuf,
    #[serde(default)]
    pub kind: ManagedPathKind,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source: Option<PathBuf>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source_head: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub isolation_mode: Option<IsolationMode>,
    /// Shared ownership group ID for refcounting across parent/child sessions.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub share_group: Option<String>,
    /// Present when moved to soft-trash on archive.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub trashed: Option<TrashedPath>,
}

/// A live OS process discovered in a session's process scope or exclusive cwd.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProcessInfo {
    pub pid: u32,
    pub name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cwd: Option<PathBuf>,
    /// `"process_scope"` or `"managed_cwd"`.
    pub reason: String,
}

/// Outcome for one managed path during archive / unarchive / delete.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct PathCleanupReport {
    pub path: PathBuf,
    /// `"trashed"`, `"restored"`, `"deleted"`, `"kept"`, `"missing"`,
    /// `"blocked_git_dirty"`, `"blocked_git_unpushed"`, `"blocked_shared"`,
    /// `"blocked_protected"`, `"error"`.
    pub action: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub detail: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub trash_path: Option<PathBuf>,
}

/// Summary of process and disk cleanup performed for an archive/unarchive/close.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct CleanupReport {
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub terminated_pids: Vec<u32>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub remaining_processes: Vec<ProcessInfo>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub paths: Vec<PathCleanupReport>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub internal_cleaned: Vec<PathBuf>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub warnings: Vec<String>,
}

/// Dry-run inspection of a single managed path.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ManagedPathInspect {
    pub path: PathBuf,
    pub kind: ManagedPathKind,
    pub exists: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub share_group: Option<String>,
    pub shared_by_other_sessions: Vec<SessionId>,
    /// `"clean"`, `"dirty"`, `"unpushed"`, `"not_git"`, `"missing"`, `"error"`.
    pub git_status: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub git_detail: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub trashed: Option<TrashedPath>,
}

/// Dry-run inspection result for `Action::Inspect`.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct InspectReport {
    pub session: SessionId,
    pub archived: bool,
    pub process_scope: String,
    pub processes: Vec<ProcessInfo>,
    pub managed_paths: Vec<ManagedPathInspect>,
    pub internal_paths: Vec<PathBuf>,
}

/// Entry tracked in the broker's soft-trash ledger.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct TrashEntry {
    pub id: String,
    pub session: SessionId,
    pub original_path: PathBuf,
    pub trash_path: PathBuf,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source: Option<PathBuf>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub isolation_mode: Option<IsolationMode>,
    pub trashed_at_ms: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expires_at_ms: Option<u64>,
}

/// Result of `Action::PrepareIsolated`.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct PreparedIsolation {
    pub path: PathBuf,
    pub managed: ManagedPath,
}

/// Commands multiplexed under `Request::SessionCleanup`.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
pub enum Action {
    /// Dry-run preview of processes, managed paths, Git state, and internal files.
    Inspect { session: SessionId },
    /// Explicitly register an owned filesystem path with a session.
    AddPath {
        session: SessionId,
        path: PathBuf,
        #[serde(default)]
        kind: ManagedPathKind,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        source: Option<PathBuf>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        source_head: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        isolation_mode: Option<IsolationMode>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        share_group: Option<String>,
    },
    /// Unregister an owned path without deleting any files.
    RemovePath { session: SessionId, path: PathBuf },
    /// Share all managed/isolated paths from `from_session` into `session` (refcounted).
    ShareFrom {
        session: SessionId,
        from_session: SessionId,
    },
    /// Best-effort preparation for the next CoW checkout.
    WarmIsolated { source: PathBuf },
    /// Create a native isolated workspace on the broker host.
    PrepareIsolated {
        source: PathBuf,
        #[serde(flatten)]
        spec: IsolationSpec,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        label: Option<String>,
    },
    /// Archive a session with full process-scope cleanup + soft-trash managed paths.
    Archive {
        session: SessionId,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        force: bool,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        keep_paths: bool,
    },
    /// Unarchive a session and restore soft-trashed managed paths when available.
    Unarchive { session: SessionId },
    /// Delete a session with full process-scope cleanup + physical disk removal.
    Close {
        session: SessionId,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        force: bool,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        keep_paths: bool,
    },
    /// List soft-trashed directories currently retained on disk.
    ListTrash,
    /// Prune expired soft-trashed directories (or all with `all = true`) and `.texo-deleting-*` remnants.
    SweepTrash {
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        all: bool,
    },
}
