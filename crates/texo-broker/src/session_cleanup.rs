//! Session-wide disk cleanup, native isolated workspaces, same-volume soft trash,
//! and Git safety guards.
//!
//! `texo` never hardcodes workspace conventions such as `.work/`. Instead:
//! - Callers can explicitly register owned directories (`Action::AddPath`) or create
//!   native isolated workspaces (`Action::PrepareIsolated` with CoW or Git worktree).
//! - On **archive**: terminates all session-scoped processes (including escaped dev
//!   servers), cleans ephemeral `$TEXO_HOME/tmp/<id>`, and moves clean exclusive
//!   managed paths into same-volume soft trash (instantly restorable on `unarchive`).
//! - On **delete**: terminates all session-scoped processes, safely removes clean
//!   exclusive managed paths (atomic `.texo-deleting-*` rename, no symlink traversal,
//!   read-only permission repair), and removes all per-session internal artifacts
//!   (`agents/<id>`, `snapshots/<id>`, `tmp/<id>`, `log/s-<id>.log`, `run/s-<id>.*`).
//! - Dirty or unpushed Git repos are **blocked by default** (archive/process stop
//!   still succeeds, disk path is preserved with an explicit reason); pass `force`
//!   to override.

use super::*;
use std::collections::BTreeSet;
use std::path::{Component, Path, PathBuf};
use std::process::Command;
use std::sync::atomic::{AtomicU64, Ordering};

use anyhow::{Context, Result, bail, ensure};
use texo_proto::cleanup::{
    Action, CleanupReport, DEFAULT_TRASH_TTL_MS, InspectReport, IsolationMode, IsolationSpec,
    ManagedPath, ManagedPathInspect, ManagedPathKind, PathCleanupReport, PreparedIsolation,
    TrashEntry, TrashedPath,
};
use texo_proto::{Liveness, Session, SessionId, SessionKind, SessionState, paths};

use crate::process_scope;
use crate::state::Update;

#[cfg(target_os = "macos")]
#[path = "isolation_standby/mod.rs"]
pub(super) mod standby;

const CLEANUP_COLLECTION: &str = "session_cleanup";
const TRASH_COLLECTION: &str = "session_cleanup_trash";
const DELETING_PREFIX: &str = ".texo-deleting-";
const TRASH_DIR_NAME: &str = ".texo-trash";

/// Top-level directories skipped when creating a CoW isolated workspace so heavy
/// build artifacts and caches don't bloat ext4 copies or leak absolute paths into LSPs.
const COW_SKIP_TOP_LEVEL: &[&str] = &[
    "target",
    ".build",
    "node_modules",
    ".venv",
    ".gradle",
    "DerivedData",
    ".next",
    ".nuxt",
    ".turbo",
    ".parcel-cache",
    ".work",
    ".build-cache",
    TRASH_DIR_NAME,
];

#[derive(Clone, Debug, PartialEq, Eq)]
enum GitSafety {
    Clean,
    NotGit,
    Missing,
    Dirty(String),
    Unpushed(String),
    Error(String),
}

impl GitSafety {
    fn status_str(&self) -> &'static str {
        match self {
            Self::Clean => "clean",
            Self::NotGit => "not_git",
            Self::Missing => "missing",
            Self::Dirty(_) => "dirty",
            Self::Unpushed(_) => "unpushed",
            Self::Error(_) => "error",
        }
    }

    fn detail(&self) -> Option<String> {
        match self {
            Self::Dirty(d) | Self::Unpushed(d) | Self::Error(d) => Some(d.clone()),
            _ => None,
        }
    }

    fn is_safe_without_force(&self) -> bool {
        matches!(self, Self::Clean | Self::NotGit | Self::Missing)
    }
}

impl Broker {
    pub(crate) fn cleanup_data_root(&self) -> PathBuf {
        self.state_path
            .parent()
            .filter(|p| !p.as_os_str().is_empty())
            .map(Path::to_path_buf)
            .unwrap_or_else(paths::root)
    }

    fn session_process_scope(&self, id: &SessionId) -> String {
        paths::process_scope_for(&self.cleanup_data_root(), id.as_str())
    }

    pub(crate) fn load_managed_paths(&self, id: &SessionId) -> Result<Vec<ManagedPath>> {
        let db = crate::state::open_store(&self.state_path)?;
        let Some(bytes) = texo_storage::get(db.connection(), CLEANUP_COLLECTION, id.as_str())?
        else {
            return Ok(Vec::new());
        };
        Ok(serde_json::from_slice(&bytes)?)
    }

    fn load_all_managed_paths(&self) -> Result<Vec<(SessionId, Vec<ManagedPath>)>> {
        let db = crate::state::open_store(&self.state_path)?;
        let mut out = Vec::new();
        for (key, bytes) in texo_storage::rows(db.connection(), CLEANUP_COLLECTION)? {
            let paths = serde_json::from_slice::<Vec<ManagedPath>>(&bytes)?;
            out.push((SessionId::from_raw(key), paths));
        }
        Ok(out)
    }

    fn save_managed_paths(&self, id: &SessionId, list: &[ManagedPath]) -> Result<()> {
        let mut db = crate::state::open_store(&self.state_path)?;
        let bytes = serde_json::to_vec(list)?;
        db.transaction(|tx| {
            if list.is_empty() {
                texo_storage::remove(tx, CLEANUP_COLLECTION, id.as_str())
            } else {
                texo_storage::put_preserving_order(tx, CLEANUP_COLLECTION, id.as_str(), &bytes)
            }
        })?;
        Ok(())
    }

    fn put_trash_entry(&self, entry: &TrashEntry) -> Result<()> {
        let mut db = crate::state::open_store(&self.state_path)?;
        let bytes = serde_json::to_vec(entry)?;
        db.transaction(|tx| {
            texo_storage::put_preserving_order(tx, TRASH_COLLECTION, &entry.id, &bytes)
        })?;
        Ok(())
    }

    fn remove_trash_entry_by_path(&self, trash_path: &Path) -> Result<()> {
        let mut db = crate::state::open_store(&self.state_path)?;
        let rows = texo_storage::rows(db.connection(), TRASH_COLLECTION)?;
        let mut to_delete = Vec::new();
        for (id, bytes) in rows {
            if let Ok(entry) = serde_json::from_slice::<TrashEntry>(&bytes)
                && entry.trash_path == trash_path
            {
                to_delete.push(id);
            }
        }
        if !to_delete.is_empty() {
            db.transaction(|tx| {
                for id in &to_delete {
                    texo_storage::remove(tx, TRASH_COLLECTION, id)?;
                }
                Ok(())
            })?;
        }
        Ok(())
    }

    fn list_trash_entries(&self) -> Result<Vec<TrashEntry>> {
        let db = crate::state::open_store(&self.state_path)?;
        let mut entries = Vec::new();
        for (_, bytes) in texo_storage::rows(db.connection(), TRASH_COLLECTION)? {
            if let Ok(entry) = serde_json::from_slice::<TrashEntry>(&bytes) {
                entries.push(entry);
            }
        }
        entries.sort_by_key(|e| e.trashed_at_ms);
        Ok(entries)
    }

    /// Run once at startup, then sleep *after* each pass. A long pass or a
    /// suspended machine must not cause catch-up bursts or overlapping sweeps.
    pub(crate) async fn cleanup_loop(&self, period: std::time::Duration) {
        let mut startup = true;
        loop {
            match self.sweep_trash(false, startup).await {
                Ok(report) => {
                    if let Some(errors) = report["errors"].as_array().filter(|e| !e.is_empty()) {
                        tracing::warn!(count = errors.len(), "Session trash cleanup incomplete");
                    }
                }
                Err(err) => tracing::warn!(%err, "Session trash cleanup failed"),
            }
            startup = false;
            tokio::time::sleep(period).await;
        }
    }

    async fn sweep_trash(&self, all: bool, remnants: bool) -> Result<serde_json::Value> {
        let now = texo_proto::now_millis();
        let mut removed = Vec::new();
        let mut retained = 0usize;
        let mut errors = Vec::new();
        let mut roots = BTreeSet::new();
        let data_root = self.cleanup_data_root();
        for entry in self.list_trash_entries()? {
            if remnants && validate_trash_path(&data_root, &entry).is_ok()
                && let Some(parent) = entry.trash_path.parent() {
                roots.insert(parent.to_owned());
            }
            if !all && entry.expires_at_ms.is_none_or(|expiry| expiry > now) {
                retained += 1;
                continue;
            }
            // Serialize a single decision with archive, restore and close, not
            // the entire queue. Reload ownership after acquiring the gate.
            let _guard = self.restarting.lock().await;
            match self.sweep_entry(&entry).await {
                Ok(true) => removed.push(entry.trash_path),
                Ok(false) => {}
                Err(err) => {
                    retained += 1;
                    errors.push(format!("{}: {err}", entry.trash_path.display()));
                }
            }
        }
        // Periodic work only consumes recorded trash. Preserve the existing
        // interrupted-delete recovery on startup and explicit CLI sweeps.
        if remnants {
            roots.insert(data_root.join("trash"));
            roots.insert(data_root.join("sandboxes"));
            let _guard = self.restarting.lock().await;
            removed.extend(tokio::task::spawn_blocking(move || sweep_remnants(roots)).await?);
        }
        Ok(serde_json::json!({
            "removed": removed,
            "retained": retained,
            "errors": errors,
        }))
    }

    async fn sweep_entry(&self, entry: &TrashEntry) -> Result<bool> {
        let db = crate::state::open_store(&self.state_path)?;
        let Some(bytes) = texo_storage::get(db.connection(), TRASH_COLLECTION, &entry.id)? else {
            return Ok(false);
        };
        ensure!(serde_json::from_slice::<TrashEntry>(&bytes)? == *entry, "Trash record changed");
        drop(db);
        ensure!(
            self.lock().sessions().iter().any(|s| s.id == entry.session && s.archived),
            "Owner is missing or no longer archived"
        );
        let mut item = self.load_managed_paths(&entry.session)?.into_iter()
            .find(|item| item.path == entry.original_path
                && item.source == entry.source && item.isolation_mode == entry.isolation_mode
                && item.trashed.as_ref().is_some_and(|t| t.trash_path == entry.trash_path
                    && t.trashed_at_ms == entry.trashed_at_ms))
            .context("Trash is no longer linked to the archived workspace")?;
        ensure!(self.other_session_references(&entry.session, &item, true)?.is_empty(),
            "Workspace is in use");
        item.path = entry.trash_path.clone();
        let root = self.cleanup_data_root();
        let record = entry.clone();
        let scope = self.session_process_scope(&entry.session);
        let removed = tokio::task::spawn_blocking(move || -> Result<bool> {
            validate_trash_path(&root, &record)?;
            if !item.path.try_exists()? {
                return Ok(false);
            }
            let safety = managed_safety(&item.path, &item);
            ensure!(safety.is_safe_without_force(), "{}", safety.detail().unwrap_or_default());
            ensure!(process_scope::discover_session_processes(&scope, std::slice::from_ref(&item.path)).is_empty(),
                "Workspace still has live processes");
            safe_delete_path(&item.path, item.source.as_deref(), item.isolation_mode)?;
            Ok(true)
        }).await??;
        let mut db = crate::state::open_store(&self.state_path)?;
        db.transaction(|tx| {
            texo_storage::remove(tx, TRASH_COLLECTION, &entry.id)?;
            Ok(())
        })?;
        Ok(removed)
    }

    /// Handle `Request::SessionCleanup`.
    pub(crate) async fn handle_session_cleanup(
        &self,
        action: Action,
    ) -> Result<texo_proto::broker::Response> {
        let _registration = if matches!(&action,
            Action::AddPath { .. } | Action::RemovePath { .. } | Action::ShareFrom { .. }
        ) {
            Some(self.restarting.lock().await)
        } else {
            None
        };
        let value = match action {
            Action::Inspect { session } => {
                let report = self.inspect_session_cleanup(&session).await?;
                serde_json::to_value(report)?
            }
            Action::AddPath {
                session,
                path,
                kind,
                source,
                source_head,
                isolation_mode,
                share_group,
            } => {
                let added = self.register_managed_path(
                    &session,
                    ManagedPath {
                        path,
                        kind,
                        source,
                        source_head,
                        isolation_mode,
                        share_group,
                        trashed: None,
                    },
                )?;
                serde_json::to_value(added)?
            }
            Action::RemovePath { session, path } => {
                let removed = self.unregister_managed_path(&session, &path)?;
                serde_json::json!({ "session": session, "removed": removed, "path": path })
            }
            Action::ShareFrom {
                session,
                from_session,
            } => {
                let shared = self.share_managed_paths(&session, &from_session)?;
                serde_json::json!({ "session": session, "from_session": from_session, "paths": shared })
            }
            Action::WarmIsolated { source } => {
                #[cfg(target_os = "macos")]
                self.isolation_standby.warm(self.cleanup_data_root(), source);
                #[cfg(not(target_os = "macos"))]
                let _ = source;
                serde_json::json!({})
            }
            Action::PrepareIsolated {
                source,
                spec,
                label,
            } => {
                let data_root = self.cleanup_data_root();
                #[cfg(target_os = "macos")]
                let pool = self.isolation_standby.clone();
                let prepared = tokio::task::spawn_blocking(move || {
                    prepare_isolated_workspace(&data_root, &source, &spec, label.as_deref(),
                        #[cfg(target_os = "macos")] Some(&pool))
                })
                .await
                .context("prepare_isolated task failed")??;
                serde_json::to_value(prepared)?
            }
            Action::Archive {
                session,
                force,
                keep_paths,
            } => {
                let report = self
                    .archive_session_with_cleanup(&session, force, keep_paths)
                    .await?;
                serde_json::json!({ "session": session, "archived": true, "cleanup": report })
            }
            Action::Unarchive { session } => {
                let report = self.unarchive_session_with_restore(&session).await?;
                serde_json::json!({ "session": session, "archived": false, "cleanup": report })
            }
            Action::Close {
                session,
                force,
                keep_paths,
            } => {
                let report = self
                    .close_session_with_cleanup(&session, force, keep_paths)
                    .await?;
                serde_json::json!({ "session": session, "closed": true, "cleanup": report })
            }
            Action::ListTrash => {
                let entries = self.list_trash_entries()?;
                serde_json::json!({ "entries": entries })
            }
            Action::SweepTrash { all } => self.sweep_trash(all, true).await?,
        };
        Ok(texo_proto::broker::Response::SessionCleanup { result: value })
    }

    pub(crate) fn register_managed_path(
        &self,
        session: &SessionId,
        mut entry: ManagedPath,
    ) -> Result<ManagedPath> {
        ensure!(
            self.lock().sessions().iter().any(|s| s.id == *session),
            "Session {session} not found"
        );
        validate_managed_path(&entry.path, &self.cleanup_data_root())?;
        if let Ok(canon) = entry.path.canonicalize() {
            entry.path = canon;
        }
        if entry.share_group.is_none() && entry.kind == ManagedPathKind::IsolatedWorkspace {
            entry.share_group = Some(format!(
                "iso:{}",
                paths::snapshot_key(&entry.path.to_string_lossy())
            ));
        }
        let mut list = self.load_managed_paths(session)?;
        if let Some(existing) = list.iter_mut().find(|item| item.path == entry.path) {
            *existing = entry.clone();
        } else {
            list.push(entry.clone());
        }
        self.save_managed_paths(session, &list)?;
        Ok(entry)
    }

    fn unregister_managed_path(&self, session: &SessionId, path: &Path) -> Result<bool> {
        let target = path.canonicalize().unwrap_or_else(|_| path.to_path_buf());
        let mut list = self.load_managed_paths(session)?;
        let before = list.len();
        list.retain(|item| {
            let item_canon = item
                .path
                .canonicalize()
                .unwrap_or_else(|_| item.path.clone());
            item.path != path && item_canon != target
        });
        let removed = list.len() != before;
        if removed {
            self.save_managed_paths(session, &list)?;
        }
        Ok(removed)
    }

    fn share_managed_paths(
        &self,
        session: &SessionId,
        from_session: &SessionId,
    ) -> Result<Vec<ManagedPath>> {
        ensure!(
            self.lock().sessions().iter().any(|s| s.id == *session),
            "Session {session} not found"
        );
        ensure!(
            self.lock().sessions().iter().any(|s| s.id == *from_session),
            "Source session {from_session} not found"
        );
        let mut source_paths = self.load_managed_paths(from_session)?;
        let mut changed_source = false;
        for item in &mut source_paths {
            if item.share_group.is_none() {
                item.share_group = Some(format!(
                    "shared:{}",
                    paths::snapshot_key(&item.path.to_string_lossy())
                ));
                changed_source = true;
            }
        }
        if changed_source {
            self.save_managed_paths(from_session, &source_paths)?;
        }
        let mut shared = Vec::new();
        for mut item in source_paths {
            item.trashed = None;
            shared.push(self.register_managed_path(session, item)?);
        }
        Ok(shared)
    }

    /// Find other sessions referencing `managed` (via cwd or managed_paths / share_group).
    /// When `only_active` is true (used on archive), already-archived sessions do not block.
    fn other_session_references(
        &self,
        owner: &SessionId,
        managed: &ManagedPath,
        only_active: bool,
    ) -> Result<Vec<SessionId>> {
        // A single pass for both names. Do not clone whole sessions (including
        // their histories) or linearly search all sessions per managed path.
        let sessions: std::collections::BTreeMap<_, _> = self.lock().sessions().iter()
            .filter(|s| s.id != *owner && !(only_active && s.archived))
            .map(|s| (s.id.clone(), session_cwd(s).map(Path::to_owned)))
            .collect();
        if sessions.is_empty() {
            return Ok(Vec::new());
        }
        let canonical = |p: &Path| p.canonicalize().unwrap_or_else(|_| p.to_owned());
        let targets: Vec<_> = std::iter::once(&managed.path)
            .chain(managed.trashed.iter().map(|t| &t.trash_path))
            .map(|p| canonical(p))
            .collect();
        let mut refs = BTreeSet::new();
        for (id, cwd) in &sessions {
            if let Some(path) = cwd {
                let cwd = canonical(path);
                if targets.iter().any(|target| cwd.starts_with(target)) {
                    refs.insert(id.clone());
                }
            }
        }
        for (sid, paths) in self.load_all_managed_paths()? {
            if !sessions.contains_key(&sid) {
                continue;
            }
            for other in paths {
                let same_group = managed.share_group.is_some() && managed.share_group == other.share_group;
                let other = canonical(&other.path);
                if same_group || targets.iter().any(|t| other.starts_with(t) || t.starts_with(&other)) {
                    refs.insert(sid);
                    break;
                }
            }
        }
        Ok(refs.into_iter().collect())
    }

    fn exclusive_managed_dirs(&self, session: &SessionId, only_active: bool) -> Vec<PathBuf> {
        let Ok(list) = self.load_managed_paths(session) else {
            return Vec::new();
        };
        let mut dirs = Vec::new();
        for item in list {
            if item.trashed.is_some() || !item.path.is_dir() {
                continue;
            }
            if self
                .other_session_references(session, &item, only_active)
                .map(|r| r.is_empty())
                .unwrap_or(false)
            {
                dirs.push(item.path);
            }
        }
        dirs
    }

    pub(crate) async fn inspect_session_cleanup(&self, session: &SessionId) -> Result<InspectReport> {
        let sess = self
            .lock()
            .sessions()
            .iter()
            .find(|s| s.id == *session)
            .cloned()
            .with_context(|| format!("Session {session} not found"))?;
        let scope = self.session_process_scope(session);
        let exclusive_dirs = self.exclusive_managed_dirs(session, true);
        let scope_clone = scope.clone();
        let processes = tokio::task::spawn_blocking(move || {
            process_scope::discover_session_processes(&scope_clone, &exclusive_dirs)
                .into_iter()
                .map(|p| p.to_info())
                .collect::<Vec<_>>()
        })
        .await
        .unwrap_or_default();

        let managed = self.load_managed_paths(session)?;
        let mut inspected = Vec::with_capacity(managed.len());
        for item in managed {
            let shared = self.other_session_references(session, &item, true)?;
            let git = inspect_managed_path(&item).await;
            inspected.push(ManagedPathInspect {
                exists: item.path.exists()
                    || item
                        .trashed
                        .as_ref()
                        .is_some_and(|t| t.trash_path.exists()),
                path: item.path,
                kind: item.kind,
                share_group: item.share_group,
                shared_by_other_sessions: shared,
                git_status: git.status_str().into(),
                git_detail: git.detail(),
                trashed: item.trashed,
            });
        }

        let internal_paths = existing_internal_paths(&self.cleanup_data_root(), session, true);
        Ok(InspectReport {
            session: sess.id,
            archived: sess.archived,
            process_scope: scope,
            processes,
            managed_paths: inspected,
            internal_paths,
        })
    }

    /// Unified archive handler: terminates host + escaped process tree, cleans
    /// ephemeral session tmpdir, and moves clean exclusive managed paths into
    /// same-volume soft trash (blocking dirty/unpushed Git paths unless `force`).
    pub(crate) async fn archive_session_with_cleanup(
        &self,
        session: &SessionId,
        force: bool,
        keep_paths: bool,
    ) -> Result<CleanupReport> {
        let _guard = self.restarting.lock().await;
        let before = self
            .lock()
            .sessions()
            .iter()
            .find(|s| s.id == *session)
            .map(|s| (s.liveness.clone(), s.agent.clone(), s.archived));
        let Some((liveness, agent, was_archived)) = before else {
            bail!("Session {session} not found");
        };

        let mut report = CleanupReport::default();

        // 1. Gracefully stop session-host, then sweep escaped process tree.
        crate::hosts::terminate_session(session, &liveness);
        crate::hosts::wait_for_host_exit(&liveness, std::time::Duration::from_millis(1200)).await;
        let scope = self.session_process_scope(session);
        let exclusive_dirs = self.exclusive_managed_dirs(session, true);
        let (terminated, remaining) =
            process_scope::terminate_session_processes(&scope, &exclusive_dirs).await;
        report.terminated_pids = terminated;
        if !remaining.is_empty() {
            report.warnings.push(format!(
                "{} processes did not exit; inspect them manually",
                remaining.len()
            ));
            report.remaining_processes = remaining;
        }

        // 2. Clean ephemeral session TMPDIR (safe on archive; keep agents/<id> for history/unarchive).
        let data_root = self.cleanup_data_root();
        let tmp_dir = paths::session_tmp_dir_in(&data_root, session.as_str());
        if tmp_dir.exists() {
            let tmp_clone = tmp_dir.clone();
            if tokio::task::spawn_blocking(move || safe_delete_path(&tmp_clone, None, None))
                .await
                .is_ok_and(|r| r.is_ok())
            {
                report.internal_cleaned.push(tmp_dir);
            }
        }

        // 3. Soft-trash eligible managed/isolated paths (unless keep_paths).
        let mut managed = self.load_managed_paths(session)?;
        let mut managed_changed = false;
        for item in &mut managed {
            if keep_paths {
                report.paths.push(PathCleanupReport {
                    path: item.path.clone(),
                    action: "kept".into(),
                    detail: Some("Kept as requested by --keep-paths".into()),
                    trash_path: item.trashed.as_ref().map(|t| t.trash_path.clone()),
                });
                continue;
            }
            if let Some(existing_trash) = &item.trashed {
                report.paths.push(PathCleanupReport {
                    path: item.path.clone(),
                    action: "trashed".into(),
                    detail: Some("Already in trash".into()),
                    trash_path: Some(existing_trash.trash_path.clone()),
                });
                continue;
            }
            if let Err(err) = validate_managed_path(&item.path, &data_root) {
                report.paths.push(PathCleanupReport {
                    path: item.path.clone(),
                    action: "blocked_protected".into(),
                    detail: Some(err.to_string()),
                    trash_path: None,
                });
                report.warnings.push(format!(
                    "Protected path not cleaned: {} ({err})",
                    item.path.display()
                ));
                continue;
            }
            if !item.path.exists() {
                report.paths.push(PathCleanupReport {
                    path: item.path.clone(),
                    action: "missing".into(),
                    detail: None,
                    trash_path: None,
                });
                continue;
            }
            let shared = self.other_session_references(session, item, true)?;
            if !shared.is_empty() {
                let list = shared
                    .iter()
                    .map(|s| s.as_str())
                    .collect::<Vec<_>>()
                    .join(", ");
                report.paths.push(PathCleanupReport {
                    path: item.path.clone(),
                    action: "blocked_shared".into(),
                    detail: Some(format!("Still referenced by active sessions: {list}")),
                    trash_path: None,
                });
                continue;
            }
            if !force && blocked_by_git(item, &mut report).await {
                continue;
            }
            let item_clone = item.clone();
            let sid = session.clone();
            let dr = data_root.clone();
            let moved = tokio::task::spawn_blocking(move || {
                move_to_soft_trash(&dr, &sid, &item_clone)
            })
            .await
            .context("soft trash task failed")?;
            match moved {
                Ok(entry) => {
                    let tp = entry.trash_path.clone();
                    item.trashed = Some(TrashedPath {
                        trash_path: entry.trash_path.clone(),
                        trashed_at_ms: entry.trashed_at_ms,
                        expires_at_ms: entry.expires_at_ms,
                    });
                    managed_changed = true;
                    if let Err(err) = self.put_trash_entry(&entry) {
                        report.warnings.push(format!("Cannot schedule trash cleanup: {err}"));
                    }
                    report.paths.push(PathCleanupReport {
                        path: item.path.clone(),
                        action: "trashed".into(),
                        detail: Some("Moved to same-volume trash (restorable with unarchive)".into()),
                        trash_path: Some(tp),
                    });
                }
                Err(err) => {
                    report.warnings.push(format!(
                        "Failed to move {} to trash: {err}",
                        item.path.display()
                    ));
                    report.paths.push(PathCleanupReport {
                        path: item.path.clone(),
                        action: "error".into(),
                        detail: Some(err.to_string()),
                        trash_path: None,
                    });
                }
            }
        }
        if managed_changed {
            self.save_managed_paths(session, &managed)?;
        }

        // 4. Mark archived in broker state and sync agent archive.
        let updated = self.lock().update_session(session, |s| {
            s.archived = true;
            if s.kind.needs_host() {
                s.state = SessionState::Exited { code: 0 };
                s.liveness = Liveness::Restorable;
                s.foreground = None;
            }
        });
        if matches!(updated, Update::Changed(_))
            && !was_archived
            && let Some(agent) = agent
            && agent_syncs_archive(&agent.tool, true)
        {
            (self.agent_archiver)(agent, true, liveness);
        }
        self.changed(session.clone(), updated).await?;
        Ok(report)
    }

    /// Unified unarchive handler: restores any soft-trashed managed paths back to
    /// their original paths and flips `archived = false`.
    pub(crate) async fn unarchive_session_with_restore(
        &self,
        session: &SessionId,
    ) -> Result<CleanupReport> {
        let _guard = self.restarting.lock().await;
        let before = self
            .lock()
            .sessions()
            .iter()
            .find(|s| s.id == *session)
            .map(|s| (s.liveness.clone(), s.agent.clone(), s.archived));
        let Some((liveness, agent, was_archived)) = before else {
            bail!("Session {session} not found");
        };

        let mut report = CleanupReport::default();
        let mut managed = self.load_managed_paths(session)?;
        let mut managed_changed = false;
        for item in &mut managed {
            let Some(trashed) = item.trashed.clone() else {
                continue;
            };
            let item_clone = item.clone();
            let trash_path = trashed.trash_path.clone();
            let restored = tokio::task::spawn_blocking(move || {
                restore_from_soft_trash(&item_clone, &trash_path)
            })
            .await
            .context("restore soft trash task failed")?;
            match restored {
                Ok(true) => {
                    let _ = self.remove_trash_entry_by_path(&trashed.trash_path);
                    item.trashed = None;
                    managed_changed = true;
                    report.paths.push(PathCleanupReport {
                        path: item.path.clone(),
                        action: "restored".into(),
                        detail: Some("Restored from same-volume trash".into()),
                        trash_path: None,
                    });
                }
                Ok(false) => {
                    item.trashed = None;
                    managed_changed = true;
                    report.warnings.push(format!(
                        "Trash directory expired or missing; could not restore: {}",
                        item.path.display()
                    ));
                    report.paths.push(PathCleanupReport {
                        path: item.path.clone(),
                        action: "missing".into(),
                        detail: Some("Expired trash copy removed".into()),
                        trash_path: Some(trashed.trash_path),
                    });
                }
                Err(err) => {
                    report.warnings.push(format!(
                        "Failed to restore directory {}: {err}",
                        item.path.display()
                    ));
                    report.paths.push(PathCleanupReport {
                        path: item.path.clone(),
                        action: "error".into(),
                        detail: Some(err.to_string()),
                        trash_path: Some(trashed.trash_path),
                    });
                }
            }
        }
        if managed_changed {
            self.save_managed_paths(session, &managed)?;
        }

        let updated = self.lock().update_session(session, |s| {
            s.archived = false;
        });
        if matches!(updated, Update::Changed(_))
            && was_archived
            && let Some(agent) = agent
            && agent_syncs_archive(&agent.tool, false)
        {
            (self.agent_archiver)(agent, false, liveness);
        }
        self.changed(session.clone(), updated).await?;
        Ok(report)
    }

    /// Unified delete (`kill` / `CloseSession`) handler: terminates host + escaped
    /// process tree, removes clean exclusive managed paths (or trash copies), and
    /// deletes all per-session internal files under `$TEXO_HOME`.
    pub(crate) async fn close_session_with_cleanup(
        &self,
        session: &SessionId,
        force: bool,
        keep_paths: bool,
    ) -> Result<CleanupReport> {
        let _creating = self.creating.lock().await;
        let _restarting = self.restarting.lock().await;

        let target = self
            .lock()
            .sessions()
            .iter()
            .find(|s| s.id == *session)
            .cloned()
            .with_context(|| format!("Session {session} not found"))?;

        let report = self
            .run_delete_cleanup_effects(session, &target.liveness, force, keep_paths)
            .await?;

        self.lock().remove_session(session);
        self.save().await?;
        let _ = self.events.send(texo_proto::broker::Event::SessionRemoved {
            session: session.clone(),
        });
        Ok(report)
    }

    /// Shared cleanup effects for both `CloseSession` and `Operation::Close`
    /// (in `session_lifecycle.rs`), leaving session ledger removal to the caller.
    pub(crate) async fn run_delete_cleanup_effects(
        &self,
        session: &SessionId,
        liveness: &Liveness,
        force: bool,
        keep_paths: bool,
    ) -> Result<CleanupReport> {
        let mut report = CleanupReport::default();
        let data_root = self.cleanup_data_root();

        // 1. Stop session-host + wait briefly, then terminate any escaped processes.
        crate::hosts::terminate_session(session, liveness);
        crate::hosts::wait_for_host_exit(liveness, std::time::Duration::from_millis(1200)).await;
        let scope = self.session_process_scope(session);
        let exclusive_dirs = self.exclusive_managed_dirs(session, false);
        let (terminated, remaining) =
            process_scope::terminate_session_processes(&scope, &exclusive_dirs).await;
        report.terminated_pids = terminated;
        if !remaining.is_empty() {
            report.warnings.push(format!(
                "{} processes did not exit; inspect them manually",
                remaining.len()
            ));
            report.remaining_processes = remaining;
        }

        // 2. Physically delete eligible managed/isolated paths (or their soft-trash copy).
        let managed = self.load_managed_paths(session)?;
        for item in &managed {
            if keep_paths {
                report.paths.push(PathCleanupReport {
                    path: item.path.clone(),
                    action: "kept".into(),
                    detail: Some("Kept as requested by --keep-paths".into()),
                    trash_path: item.trashed.as_ref().map(|t| t.trash_path.clone()),
                });
                continue;
            }
            // If already moved into soft trash on an earlier archive, delete the trash copy.
            if let Some(trashed) = &item.trashed {
                if !self.other_session_references(session, item, true)?.is_empty() {
                    report.paths.push(PathCleanupReport {
                        path: item.path.clone(),
                        action: "blocked_shared".into(),
                        detail: Some("Workspace is in use".into()),
                        trash_path: Some(trashed.trash_path.clone()),
                    });
                    continue;
                }
                if !force && blocked_by_git(item, &mut report).await {
                    continue;
                }
                let trash_path = trashed.trash_path.clone();
                let source = item.source.clone();
                let mode = item.isolation_mode;
                if trash_path.exists() {
                    let res = tokio::task::spawn_blocking(move || {
                        safe_delete_path(&trash_path, source.as_deref(), mode)
                    })
                    .await
                    .context("delete trash task failed")?;
                    match res {
                        Ok(()) => {
                            let _ = self.remove_trash_entry_by_path(&trashed.trash_path);
                            report.paths.push(PathCleanupReport {
                                path: item.path.clone(),
                                action: "deleted".into(),
                                detail: Some("Trash copy removed".into()),
                                trash_path: Some(trashed.trash_path.clone()),
                            });
                        }
                        Err(err) => {
                            report.warnings.push(format!(
                                "Failed to remove trash copy {}: {err}",
                                trashed.trash_path.display()
                            ));
                            report.paths.push(PathCleanupReport {
                                path: item.path.clone(),
                                action: "error".into(),
                                detail: Some(err.to_string()),
                                trash_path: Some(trashed.trash_path.clone()),
                            });
                        }
                    }
                } else {
                    let _ = self.remove_trash_entry_by_path(&trashed.trash_path);
                    report.paths.push(PathCleanupReport {
                        path: item.path.clone(),
                        action: "missing".into(),
                        detail: None,
                        trash_path: Some(trashed.trash_path.clone()),
                    });
                }
                continue;
            }

            if let Err(err) = validate_managed_path(&item.path, &data_root) {
                report.paths.push(PathCleanupReport {
                    path: item.path.clone(),
                    action: "blocked_protected".into(),
                    detail: Some(err.to_string()),
                    trash_path: None,
                });
                report.warnings.push(format!(
                    "Protected path not deleted: {} ({err})",
                    item.path.display()
                ));
                continue;
            }
            if !item.path.exists() {
                report.paths.push(PathCleanupReport {
                    path: item.path.clone(),
                    action: "missing".into(),
                    detail: None,
                    trash_path: None,
                });
                continue;
            }
            let shared = self.other_session_references(session, item, false)?;
            if !shared.is_empty() {
                let list = shared
                    .iter()
                    .map(|s| s.as_str())
                    .collect::<Vec<_>>()
                    .join(", ");
                report.paths.push(PathCleanupReport {
                    path: item.path.clone(),
                    action: "blocked_shared".into(),
                    detail: Some(format!("Still referenced by other sessions: {list}")),
                    trash_path: None,
                });
                continue;
            }
            if !force && blocked_by_git(item, &mut report).await {
                continue;
            }
            let target_path = item.path.clone();
            let source = item.source.clone();
            let mode = item.isolation_mode;
            let res = tokio::task::spawn_blocking(move || {
                safe_delete_path(&target_path, source.as_deref(), mode)
            })
            .await
            .context("delete managed path task failed")?;
            match res {
                Ok(()) => {
                    report.paths.push(PathCleanupReport {
                        path: item.path.clone(),
                        action: "deleted".into(),
                        detail: None,
                        trash_path: None,
                    });
                }
                Err(err) => {
                    report.warnings.push(format!(
                        "Failed to remove directory {}: {err}",
                        item.path.display()
                    ));
                    report.paths.push(PathCleanupReport {
                        path: item.path.clone(),
                        action: "error".into(),
                        detail: Some(err.to_string()),
                        trash_path: None,
                    });
                }
            }
        }
        // Remove session_cleanup ledger row for deleted session.
        let _ = self.save_managed_paths(session, &[]);

        // 3. Remove all ctx internal artifacts for this deleted session.
        let sid = session.clone();
        let dr = data_root.clone();
        let cleaned_internal =
            tokio::task::spawn_blocking(move || clean_internal_on_delete(&dr, &sid))
                .await
                .unwrap_or_default();
        report.internal_cleaned.extend(cleaned_internal);

        Ok(report)
    }
}

// ── Pure filesystem / Git / isolation helpers ────────────────────────────────

fn session_cwd(session: &Session) -> Option<&Path> {
    match &session.kind {
        SessionKind::Terminal { cwd, .. } | SessionKind::AgentStream { cwd, .. } => {
            (!cwd.as_os_str().is_empty()).then_some(cwd.as_path())
        }
        SessionKind::File { path } => Some(path.as_path()),
        _ => None,
    }
}

/// Reject dangerous or protected paths from ever being registered or deleted.
pub(crate) fn validate_managed_path(path: &Path, data_root: &Path) -> Result<()> {
    ensure!(path.is_absolute(), "Managed path must be absolute: {}", path.display());
    ensure!(path.parent().is_some(), "Cannot register the filesystem root");
    if let Ok(meta) = std::fs::symlink_metadata(path) {
        ensure!(
            !meta.file_type().is_symlink(),
            "Refusing to register a symlink as a managed path: {}",
            path.display()
        );
    }
    for comp in path.components() {
        if let Component::Normal(name) = comp
            && name == ".build-cache"
        {
            bail!("The shared .build-cache is persistent build storage and cannot be included in session cleanup");
        }
    }
    let home = crate::hosts::home_dir();
    let home_canon = home.canonicalize().unwrap_or(home);
    let data_canon = data_root
        .canonicalize()
        .unwrap_or_else(|_| data_root.to_path_buf());
    let target_canon = path.canonicalize().unwrap_or_else(|_| path.to_path_buf());

    ensure!(
        target_canon != home_canon && !home_canon.starts_with(&target_canon),
        "Cannot include the home directory or its ancestors in cleanup: {}",
        path.display()
    );
    ensure!(
        target_canon != data_canon && !data_canon.starts_with(&target_canon),
        "Cannot include $TEXO_HOME or its ancestors in cleanup: {}",
        path.display()
    );
    Ok(())
}

fn ensure_never_index_marker(dir: &Path) {
    let marker = dir.join(".metadata_never_index");
    if !marker.exists() {
        let _ = std::fs::OpenOptions::new()
            .create(true)
            .write(true)
            .truncate(false)
            .open(marker);
    }
}

fn sanitize_slug(raw: &str) -> String {
    let mut out = String::new();
    for ch in raw.chars() {
        if ch.is_ascii_alphanumeric() || ch == '-' || ch == '_' {
            out.push(ch);
        } else if !out.ends_with('-') && !out.is_empty() {
            out.push('-');
        }
        if out.len() >= 32 {
            break;
        }
    }
    let trimmed = out.trim_matches('-');
    if trimmed.is_empty() {
        "sandbox".into()
    } else {
        trimmed.to_string()
    }
}

fn short_rand_hex() -> String {
    static SEQ: AtomicU64 = AtomicU64::new(1);
    let seq = SEQ.fetch_add(1, Ordering::Relaxed);
    let mixed = texo_proto::now_millis()
        .wrapping_mul(0x9e37_79b9_7f4a_7c15)
        ^ seq.wrapping_mul(0xbf58_476d_1ce4_e5b9)
        ^ (std::process::id() as u64);
    format!("{:06x}", (mixed ^ (mixed >> 24)) & 0x00ff_ffff)
}

fn git_output(cwd: &Path, args: &[&str]) -> Result<std::process::Output> {
    Command::new("git")
        .args([
            "-c",
            "core.quotepath=false",
            "-c",
            "core.fsmonitor=false",
            "-c",
            "diff.external=",
        ])
        .args(args)
        .current_dir(cwd)
        .env_remove("GIT_DIR")
        .env_remove("GIT_WORK_TREE")
        .env_remove("GIT_INDEX_FILE")
        .env_remove("GIT_COMMON_DIR")
        .env("GIT_PAGER", "cat")
        .env("GIT_OPTIONAL_LOCKS", "0")
        .env("GIT_TERMINAL_PROMPT", "0")
        .env("LC_ALL", "C")
        .env("NO_COLOR", "1")
        .output()
        .context("Cannot start Git")
}

fn git_head(dir: &Path) -> Option<String> {
    let out = git_output(dir, &["rev-parse", "HEAD"]).ok()?;
    if !out.status.success() {
        return None;
    }
    let sha = String::from_utf8_lossy(&out.stdout).trim().to_string();
    (!sha.is_empty()).then_some(sha)
}

fn existing_ancestor(path: &Path) -> Option<PathBuf> {
    let mut cur = Some(path);
    while let Some(p) = cur {
        if p.exists() {
            return Some(p.to_path_buf());
        }
        cur = p.parent();
    }
    None
}

fn is_same_volume(source: &Path, target: &Path) -> bool {
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        let Some(target_existing) = existing_ancestor(target) else {
            return true;
        };
        match (std::fs::metadata(source), std::fs::metadata(target_existing)) {
            (Ok(a), Ok(b)) => a.dev() == b.dev(),
            _ => true,
        }
    }
    #[cfg(not(unix))]
    {
        let _ = (source, target);
        true
    }
}

fn resolve_default_isolation_root(data_root: &Path, source: &Path, same_volume: bool) -> PathBuf {
    let sandboxes = data_root.join("sandboxes");
    if same_volume {
        return sandboxes;
    }
    source
        .parent()
        .map(|parent| parent.join(".texo-work"))
        .unwrap_or(sandboxes)
}

fn default_isolation_root(data_root: &Path, source: &Path) -> PathBuf {
    resolve_default_isolation_root(data_root, source, is_same_volume(source, data_root))
}

fn validate_isolation_source(source_canon: &Path, data_root: &Path) -> Result<()> {
    ensure!(
        source_canon.parent().is_some(),
        "Cannot isolate the filesystem root"
    );
    let home = crate::hosts::home_dir();
    let home_canon = home.canonicalize().unwrap_or(home);
    ensure!(
        source_canon != home_canon && !home_canon.starts_with(source_canon),
        "Cannot isolate the home directory or its ancestors: {}",
        source_canon.display()
    );
    let data_canon = data_root
        .canonicalize()
        .unwrap_or_else(|_| data_root.to_path_buf());
    ensure!(
        source_canon != data_canon && !data_canon.starts_with(source_canon),
        "Cannot isolate $TEXO_HOME or its ancestors: {}",
        source_canon.display()
    );
    Ok(())
}

fn prepare_isolated_workspace(
    data_root: &Path,
    source: &Path,
    spec: &IsolationSpec,
    label: Option<&str>,
    #[cfg(target_os = "macos")] pool: Option<&std::sync::Arc<standby::Pool>>,
) -> Result<PreparedIsolation> {
    ensure!(
        source.is_absolute() && source.is_dir(),
        "Source directory is missing or not an absolute path: {}",
        source.display()
    );
    let source_canon = source.canonicalize().unwrap_or_else(|_| source.to_path_buf());
    validate_isolation_source(&source_canon, data_root)?;
    let root = spec
        .root
        .clone()
        .unwrap_or_else(|| default_isolation_root(data_root, &source_canon));
    ensure!(root.is_absolute(), "Isolation root must be an absolute path: {}", root.display());
    std::fs::create_dir_all(&root)
        .with_context(|| format!("Failed to create isolation root: {}", root.display()))?;
    let root_canon = root.canonicalize().unwrap_or_else(|_| root.clone());
    ensure!(
        !root_canon.starts_with(&source_canon),
        "Isolation root cannot be inside the source directory: {}",
        root.display()
    );
    ensure_never_index_marker(&root);

    let base_name = label
        .filter(|s| !s.trim().is_empty())
        .or_else(|| source_canon.file_name().and_then(|n| n.to_str()))
        .unwrap_or("workspace");
    let slug = sanitize_slug(base_name);
    let target = root.join(format!("{slug}-{}", short_rand_hex()));
    ensure!(!target.exists(), "Target isolation directory already exists: {}", target.display());
    validate_managed_path(&target, data_root)?;

    let source_head = git_head(&source_canon);

    match spec.mode {
        IsolationMode::Cow => {
            #[cfg(target_os = "macos")]
            let pool = pool.filter(|_| spec.root.is_none() && root_canon == data_root.canonicalize().unwrap_or_else(|_| data_root.to_owned()).join("sandboxes"));
            #[cfg(target_os = "macos")]
            let ready = pool.and_then(|p| p.take(&source_canon));
            let started = std::time::Instant::now();
            create_cow_copy(&source_canon, &target, #[cfg(target_os = "macos")] ready.as_ref())?;
            #[cfg(target_os = "macos")]
            if ready.is_none() && started.elapsed() >= std::time::Duration::from_millis(300)
                && let Some(pool) = pool {
                pool.refill(data_root.to_owned(), source_canon.clone());
            }
            tracing::debug!(elapsed_ms = started.elapsed().as_millis(), "Prepared isolated copy");
        }
        IsolationMode::Worktree => {
            ensure!(
                source_head.is_some(),
                "Worktree mode requires a valid Git repository: {}",
                source_canon.display()
            );
            let out = git_output(
                &source_canon,
                &[
                    "worktree",
                    "add",
                    "--detach",
                    &target.to_string_lossy(),
                    "HEAD",
                ],
            )?;
            if !out.status.success() {
                bail!(
                    "Failed to create Git worktree: {}",
                    String::from_utf8_lossy(&out.stderr).trim()
                );
            }
        }
    }

    let final_path = target.canonicalize().unwrap_or(target);
    let share_group = Some(format!(
        "iso:{}",
        paths::snapshot_key(&final_path.to_string_lossy())
    ));
    let managed = ManagedPath {
        path: final_path.clone(),
        kind: ManagedPathKind::IsolatedWorkspace,
        source: Some(source_canon),
        source_head,
        isolation_mode: Some(spec.mode),
        share_group,
        trashed: None,
    };
    Ok(PreparedIsolation {
        path: final_path,
        managed,
    })
}

/// Copy top-level entries from `source` to `target` copy-on-write, skipping
/// heavy build/cache directories.
///
/// macOS clones each top-level entry with one `clonefile(2)` call, which
/// clones a whole APFS directory tree in the kernel. `cp -ac` instead walks the
/// tree and clones file by file; on a ~65k-file workspace that took 15–20 s
/// (minutes on a loaded machine) while the new-session UI waited, versus ~2 s.
/// Entries are cloned in parallel. An entry `clonefile` cannot handle (another
/// volume, non-APFS, unsupported file type) falls back to `cp -ac` after its
/// partial clone is removed. Linux uses `cp -a --reflink=auto`.
fn create_cow_copy(source: &Path, target: &Path,
    #[cfg(target_os = "macos")] ready: Option<&standby::Ready>,
) -> Result<()> {
    std::fs::create_dir(target)
        .with_context(|| format!("Failed to reserve isolated copy directory: {}", target.display()))?;
    #[cfg(target_os = "macos")]
    let reused = std::sync::atomic::AtomicUsize::new(0);
    let copied = copy_items(source, target, #[cfg(target_os = "macos")] ready, |src, dst| {
        #[cfg(target_os = "macos")]
        if ready.is_some_and(|spare| spare.move_if_current(src, dst)) {
            reused.fetch_add(1, Ordering::Relaxed);
            return Ok(());
        }
        copy_entry(src, dst)
    });
    #[cfg(target_os = "macos")]
    tracing::debug!(reused_dirs = reused.load(Ordering::Relaxed), "CoW workspace checkout");
    if copied.is_err() { let _ = safe_delete_path(target, None, None); }
    copied
}

/// A linked checkout has a Git pointer file, unlike a standalone repository or
/// a submodule. Never follow its target: abandoned worktrees may be stale and
/// an untrusted checkout may point outside the source.
fn has_worktree_marker(dir: &Path) -> std::io::Result<bool> {
    use std::io::Read;
    use rustix::fs::{Mode, OFlags};
    let marker = dir.join(".git");
    let meta = match marker.symlink_metadata() {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(false),
        other => other?,
    };
    if !meta.is_file() || meta.len() > 4096 {
        return Ok(false);
    }
    let mut text = String::new();
    let fd = rustix::fs::open(marker, OFlags::RDONLY | OFlags::CLOEXEC | OFlags::NOFOLLOW | OFlags::NONBLOCK, Mode::empty())?;
    std::fs::File::from(fd).take(4097).read_to_string(&mut text)?;
    let Some(path) = text.trim_end().strip_prefix("gitdir: ") else { return Ok(false) };
    let path = Path::new(path);
    Ok(text.len() <= 4096 && text.lines().count() == 1 && path.file_name().is_some()
        && path.parent().is_some_and(|admin| admin.ends_with(".git/worktrees")))
}

/// Only consider a checkout itself or a dedicated collection of checkouts.
/// Bound inspection to immediate children. Mixed content, symlinks and any
/// uncertainty keep the entire directory, just like the normal CoW path.
fn worktree_only(dir: &Path) -> std::io::Result<bool> {
    if has_worktree_marker(dir)? { return Ok(true); }
    let mut found = false;
    for (index, entry) in std::fs::read_dir(dir)?.enumerate() {
        if index >= 512 { return Ok(false); }
        let entry = entry?;
        let kind = entry.file_type()?;
        if kind.is_file() && entry.file_name() == ".DS_Store" { continue; }
        if !kind.is_dir() { return Ok(false); }
        if has_worktree_marker(&entry.path())? {
            found = true;
        } else if std::fs::read_dir(entry.path())?.next().is_some() {
            return Ok(false);
        }
    }
    Ok(found)
}

fn skip_worktree_copy(source: &Path, dir: &Path) -> bool {
    let Some(name) = dir.file_name().and_then(|s| s.to_str()) else { return false };
    if name == ".git" || !worktree_only(dir).unwrap_or(false) { return false; }
    // Ignore rules alone must never hide tracked files. Include both the
    // index and HEAD (staged deletions). No HEAD or Git failure means copy.
    git_output(source, &["check-ignore", "-q", "--", &format!("./{name}")])
        .is_ok_and(|out| out.status.success())
        && git_output(source, &["--literal-pathspecs", "ls-files", "--cached", "--with-tree=HEAD", "-z", "--", name])
            .is_ok_and(|out| out.status.success() && out.stdout.is_empty())
}

fn copy_items(
    source: &Path,
    target: &Path,
    #[cfg(target_os = "macos")] ready: Option<&standby::Ready>,
    copy: impl Fn(&Path, &Path) -> Result<()> + Sync,
) -> Result<()> {
    let mut items = Vec::new();
    for entry in std::fs::read_dir(source)
        .with_context(|| format!("Failed to read source directory: {}", source.display()))?
    {
        let entry = entry?;
        let file_name = entry.file_name();
        let name_str = file_name.to_string_lossy();
        if COW_SKIP_TOP_LEVEL.iter().any(|skip| *skip == name_str)
            || name_str.starts_with(DELETING_PREFIX)
        {
            continue;
        }
        items.push((entry.path(), target.join(&file_name)));
    }
    let git_root = source.join(".git").exists();
    // Bounded fan-out: a few workers pull entries from a shared cursor.
    let workers = std::thread::available_parallelism().map_or(4, |n| n.get()).clamp(1, 8).min(items.len().max(1));
    #[cfg(target_os = "macos")]
    let workers = if ready.is_some_and(|r| r.prioritize_large_trees(&mut items)) {
        // Both sides of a large tree can now use helpers. Bound simultaneous
        // top-level verification to avoid saturating the volume.
        workers.min(4)
    } else { workers };
    let next = std::sync::atomic::AtomicUsize::new(0);
    let failure = std::sync::Mutex::new(None::<anyhow::Error>);
    std::thread::scope(|scope| {
        for _ in 0..workers {
            scope.spawn(|| loop {
                if failure.lock().unwrap_or_else(|e| e.into_inner()).is_some() { break; }
                let index = next.fetch_add(1, Ordering::Relaxed);
                let Some((src_item, dst_item)) = items.get(index) else { break };
                if git_root && src_item.symlink_metadata().is_ok_and(|m| m.is_dir())
                    && skip_worktree_copy(source, src_item) {
                    continue;
                }
                if let Err(error) = copy(src_item, dst_item) {
                    failure.lock().unwrap_or_else(|e| e.into_inner()).get_or_insert(error);
                    break;
                }
            });
        }
    });
    match failure.into_inner().unwrap_or_else(|e| e.into_inner()) {
        Some(error) => Err(error),
        None => Ok(()),
    }
}

fn copy_entry(src_item: &Path, dst_item: &Path) -> Result<()> {
    #[cfg(target_os = "macos")]
    {
        if clone_entry(src_item, dst_item).is_ok() {
            return Ok(());
        }
        // A failed clonefile may leave a partial tree; cp must start clean.
        if let Ok(meta) = std::fs::symlink_metadata(dst_item) {
            let removed = if meta.is_dir() {
                std::fs::remove_dir_all(dst_item)
            } else {
                std::fs::remove_file(dst_item)
            };
            removed.with_context(|| format!("Failed to remove partial clone {}", dst_item.display()))?;
        }
    }
    let mut cmd = Command::new("cp");
    #[cfg(target_os = "macos")]
    cmd.args(["-ac"]);
    #[cfg(not(target_os = "macos"))]
    cmd.args(["-a", "--reflink=auto"]);
    let out = cmd
        .arg(src_item)
        .arg(dst_item)
        .output()
        .with_context(|| format!("Failed to copy {}", src_item.display()))?;
    if !out.status.success() {
        bail!(
            "Failed to copy {} to {}: {}",
            src_item.display(),
            dst_item.display(),
            String::from_utf8_lossy(&out.stderr).trim()
        );
    }
    Ok(())
}

#[cfg(target_os = "macos")]
fn clone_entry(src_item: &Path, dst_item: &Path) -> std::io::Result<()> {
    use std::os::unix::ffi::OsStrExt;
    // <sys/clonefile.h>: clone a top-level symlink itself, like `cp -a`.
    const CLONE_NOFOLLOW: u32 = 0x0001;
    let src = std::ffi::CString::new(src_item.as_os_str().as_bytes())?;
    let dst = std::ffi::CString::new(dst_item.as_os_str().as_bytes())?;
    // SAFETY: both arguments are valid NUL-terminated paths for the call.
    if unsafe { libc::clonefile(src.as_ptr(), dst.as_ptr(), CLONE_NOFOLLOW) } == 0 {
        Ok(())
    } else {
        Err(std::io::Error::last_os_error())
    }
}

/// Verify Git safety for a managed path. Fails closed if Git fails unexpectedly
/// inside a directory that appears to be a Git repository.
/// An isolation directory without its own Git history may contain the only
/// copy of an edit. Explicitly registered disposable non-Git paths keep their
/// existing contract, except when they contain an independent repository.
fn managed_safety(path: &Path, item: &ManagedPath) -> GitSafety {
    let status = check_git_safety(path, item.source_head.as_deref());
    if status != GitSafety::NotGit {
        return status;
    }
    if item.kind == ManagedPathKind::IsolatedWorkspace || item.source_head.is_some() {
        return GitSafety::Error("Cannot verify isolated workspace without Git history".into());
    }
    if path.is_dir() {
        for entry in ignore::WalkBuilder::new(path).standard_filters(false).build() {
            let Ok(entry) = entry else {
                return GitSafety::Error("Cannot verify managed directory contents".into());
            };
            if entry.file_name() == ".git" {
                return GitSafety::Dirty("Managed directory contains a nested repository".into());
            }
        }
    }
    status
}

async fn inspect_managed_path(item: &ManagedPath) -> GitSafety {
    let item = item.clone();
    tokio::task::spawn_blocking(move || {
        let path = item.trashed.as_ref().map_or(&item.path, |t| &t.trash_path);
        managed_safety(path, &item)
    }).await.unwrap_or_else(|_| GitSafety::Error("Git inspection failed".into()))
}

async fn blocked_by_git(item: &ManagedPath, report: &mut CleanupReport) -> bool {
    let safety = inspect_managed_path(item).await;
    if safety.is_safe_without_force() {
        return false;
    }
    let detail = safety.detail().unwrap_or_else(|| "Cannot verify Git state".into());
    let path = item.trashed.as_ref().map_or(&item.path, |t| &t.trash_path);
    report.warnings.push(format!("Cleanup blocked; kept {}: {detail}", path.display()));
    report.paths.push(PathCleanupReport {
        path: item.path.clone(),
        action: if matches!(safety, GitSafety::Unpushed(_)) {
            "blocked_git_unpushed"
        } else {
            "blocked_git_dirty"
        }.into(),
        detail: Some(detail),
        trash_path: item.trashed.as_ref().map(|t| t.trash_path.clone()),
    });
    true
}

fn check_git_safety(path: &Path, source_head: Option<&str>) -> GitSafety {
    match path.try_exists() {
        Ok(false) => return GitSafety::Missing,
        Err(_) => return GitSafety::Error("Cannot inspect managed path".into()),
        Ok(true) => {}
    }
    if !path.is_dir() {
        return GitSafety::NotGit;
    }
    let canonical = path.canonicalize().unwrap_or_else(|_| path.to_path_buf());
    let has_dot_git = canonical.join(".git").exists();

    let Ok(inside) = git_output(&canonical, &["rev-parse", "--is-inside-work-tree"]) else {
        return GitSafety::Error("Cannot run Git to check repository status".into());
    };
    if !inside.status.success() {
        let stderr = String::from_utf8_lossy(&inside.stderr);
        if stderr.contains("not a git repository") && !has_dot_git {
            return GitSafety::NotGit;
        }
        return GitSafety::Error(format!(
            "Invalid Git repository status ({}); add --force to force cleanup",
            stderr.trim()
        ));
    }
    // Never use an ancestor repository as evidence that a managed directory is clean.
    let Ok(top_out) = git_output(&canonical, &["rev-parse", "--show-toplevel"]) else {
        return GitSafety::Error("Cannot locate Git repository root; add --force to force cleanup".into());
    };
    if !top_out.status.success() {
        return GitSafety::Error("Cannot locate Git repository root; add --force to force cleanup".into());
    }
    let top_raw = String::from_utf8_lossy(&top_out.stdout).trim().to_string();
    let top_canon = Path::new(&top_raw)
        .canonicalize()
        .unwrap_or_else(|_| PathBuf::from(&top_raw));
    if top_canon != canonical {
        return GitSafety::NotGit;
    }

    // Explicitly include untracked and ignored files even if the user's Git
    // configuration hides them. An ignored tree may be an entire other repo.
    let Ok(status) = git_output(&canonical, &[
        "status", "--porcelain=v1", "-z", "--untracked-files=normal",
        "--ignored=matching", "--ignore-submodules=none",
    ]) else {
        return GitSafety::Error("Cannot run git status".into());
    };
    if !status.status.success() {
        return GitSafety::Error("git status failed".into());
    }
    if !status.stdout.is_empty() {
        return GitSafety::Dirty("Uncommitted, untracked or ignored files present".into());
    }

    // Check all local branches, not just the checked-out upstream. A copied
    // source HEAD is a known baseline even for detached worktrees. No usable
    // baseline, missing objects or failed Git commands must never mean clean.
    let mut args = vec!["rev-list", "--max-count=1", "HEAD", "--branches", "--tags",
                        "--not", "--remotes"];
    if let Some(base) = source_head {
        if !matches!(base.len(), 40 | 64) || !base.bytes().all(|b| b.is_ascii_hexdigit()) {
            return GitSafety::Error("Invalid source commit".into());
        }
        args.push(base);
    }
    match git_output(&canonical, &args) {
        Ok(out) if out.status.success() && out.stdout.is_empty() => {}
        Ok(out) if out.status.success() => {
            return GitSafety::Unpushed("Local commits outside source and remote refs".into());
        }
        _ => return GitSafety::Error("Cannot verify local commits".into()),
    }
    match git_output(&canonical, &["for-each-ref", "--count=1", "refs/stash"]) {
        Ok(out) if out.status.success() && out.stdout.is_empty() => GitSafety::Clean,
        Ok(out) if out.status.success() => GitSafety::Dirty("Local stash present".into()),
        _ => GitSafety::Error("Cannot verify Git stash".into()),
    }
}

fn trash_root_for(data_root: &Path, path: &Path) -> PathBuf {
    let sandboxes = data_root.join("sandboxes");
    let sandboxes_canon = sandboxes.canonicalize().unwrap_or(sandboxes);
    let path_canon = path.canonicalize().unwrap_or_else(|_| path.to_path_buf());
    if path_canon.starts_with(&sandboxes_canon) {
        data_root.join("trash")
    } else if let Some(parent) = path_canon.parent() {
        parent.join(TRASH_DIR_NAME)
    } else {
        data_root.join("trash")
    }
}

fn move_to_soft_trash(
    data_root: &Path,
    session: &SessionId,
    item: &ManagedPath,
) -> Result<TrashEntry> {
    let trash_root = trash_root_for(data_root, &item.path);
    std::fs::create_dir_all(&trash_root)
        .with_context(|| format!("Failed to create trash directory: {}", trash_root.display()))?;
    ensure_never_index_marker(&trash_root);

    let now = texo_proto::now_millis();
    let base = item
        .path
        .file_name()
        .and_then(|n| n.to_str())
        .map(sanitize_slug)
        .unwrap_or_else(|| "item".into());
    let entry_id = format!("{}-{now}-{}", session.as_str(), short_rand_hex());
    let trash_path = trash_root.join(format!("{entry_id}-{base}"));

    if item.isolation_mode == Some(IsolationMode::Worktree)
        && let Some(source) = item.source.as_deref()
        && source.is_dir()
    {
        let out = git_output(
            source,
            &[
                "worktree",
                "move",
                &item.path.to_string_lossy(),
                &trash_path.to_string_lossy(),
            ],
        );
        if !matches!(out, Ok(ref o) if o.status.success()) {
            std::fs::rename(&item.path, &trash_path).with_context(|| {
                format!(
                    "Failed to move to trash: {} -> {}",
                    item.path.display(),
                    trash_path.display()
                )
            })?;
        }
    } else {
        std::fs::rename(&item.path, &trash_path).with_context(|| {
            format!(
                "Failed to move to trash: {} -> {}",
                item.path.display(),
                trash_path.display()
            )
        })?;
    }

    Ok(TrashEntry {
        id: entry_id,
        session: session.clone(),
        original_path: item.path.clone(),
        trash_path,
        source: item.source.clone(),
        isolation_mode: item.isolation_mode,
        trashed_at_ms: now,
        expires_at_ms: Some(now.saturating_add(DEFAULT_TRASH_TTL_MS)),
    })
}

fn restore_from_soft_trash(item: &ManagedPath, trash_path: &Path) -> Result<bool> {
    if !trash_path.exists() {
        return Ok(false);
    }
    ensure!(
        !item.path.exists(),
        "Original path now contains new files; refusing to overwrite: {}",
        item.path.display()
    );
    if let Some(parent) = item.path.parent() {
        std::fs::create_dir_all(parent)?;
    }
    if item.isolation_mode == Some(IsolationMode::Worktree)
        && let Some(source) = item.source.as_deref()
        && source.is_dir()
    {
        let out = git_output(
            source,
            &[
                "worktree",
                "move",
                &trash_path.to_string_lossy(),
                &item.path.to_string_lossy(),
            ],
        );
        if matches!(out, Ok(ref o) if o.status.success()) {
            return Ok(true);
        }
    }
    std::fs::rename(trash_path, &item.path).with_context(|| {
        format!(
            "Failed to restore directory: {} -> {}",
            trash_path.display(),
            item.path.display()
        )
    })?;
    Ok(true)
}

/// Safely remove a managed directory or file:
/// - Never follows symlinks.
/// - Cleans up Git worktree metadata when `mode == Some(IsolationMode::Worktree)`.
/// - Atomically renames to a sibling `.texo-deleting-*` directory first so partial
///   interrupted removals never look like live workspaces.
/// - Repairs read-only owner permissions (e.g. Go module cache) when needed.
pub(crate) fn safe_delete_path(
    target: &Path,
    source: Option<&Path>,
    mode: Option<IsolationMode>,
) -> Result<()> {
    let Ok(meta) = std::fs::symlink_metadata(target) else {
        if mode == Some(IsolationMode::Worktree)
            && let Some(src) = source
            && src.is_dir()
        {
            let _ = git_output(src, &["worktree", "prune"]);
        }
        return Ok(());
    };
    ensure!(
        !meta.file_type().is_symlink(),
        "Refusing to delete symlink target: {}",
        target.display()
    );

    if mode == Some(IsolationMode::Worktree)
        && let Some(src) = source
        && src.is_dir()
    {
        let path_str = target.to_string_lossy().into_owned();
        let _ = git_output(src, &["worktree", "unlock", &path_str]);
        let removed = git_output(src, &["worktree", "remove", "--force", &path_str]);
        if matches!(removed, Ok(ref o) if o.status.success()) && !target.exists() {
            let _ = git_output(src, &["worktree", "prune"]);
            return Ok(());
        }
    }

    if !meta.is_dir() {
        remove_file_with_chmod(target)?;
        return Ok(());
    }

    let staging = match target.parent() {
        Some(parent) => {
            let name = target
                .file_name()
                .and_then(|n| n.to_str())
                .map(sanitize_slug)
                .unwrap_or_else(|| "dir".into());
            let candidate = parent.join(format!("{DELETING_PREFIX}{}-{name}", short_rand_hex()));
            if std::fs::rename(target, &candidate).is_ok() {
                candidate
            } else {
                target.to_path_buf()
            }
        }
        None => target.to_path_buf(),
    };

    remove_dir_recursive_safe(&staging)?;

    if mode == Some(IsolationMode::Worktree)
        && let Some(src) = source
        && src.is_dir()
    {
        let _ = git_output(src, &["worktree", "prune"]);
    }
    Ok(())
}

fn remove_file_with_chmod(path: &Path) -> Result<()> {
    match std::fs::remove_file(path) {
        Ok(()) => Ok(()),
        Err(err) if err.kind() == std::io::ErrorKind::PermissionDenied => {
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                if let Ok(meta) = std::fs::symlink_metadata(path)
                    && !meta.file_type().is_symlink()
                {
                    let mode = meta.permissions().mode() | 0o200;
                    let _ = std::fs::set_permissions(path, std::fs::Permissions::from_mode(mode));
                }
            }
            std::fs::remove_file(path)
                .with_context(|| format!("Failed to remove file: {}", path.display()))
        }
        Err(err) => Err(err).with_context(|| format!("Failed to remove file: {}", path.display())),
    }
}

fn ensure_dir_writable(dir: &Path) {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        if let Ok(meta) = std::fs::symlink_metadata(dir)
            && meta.is_dir()
            && !meta.file_type().is_symlink()
        {
            let mode = meta.permissions().mode() | 0o700;
            let _ = std::fs::set_permissions(dir, std::fs::Permissions::from_mode(mode));
        }
    }
}

/// Recursive directory removal that NEVER follows symlinks and fixes read-only
/// owner permissions when encountering `PermissionDenied`.
fn remove_dir_recursive_safe(dir: &Path) -> Result<()> {
    let entries = match std::fs::read_dir(dir) {
        Ok(it) => it,
        Err(err) if err.kind() == std::io::ErrorKind::PermissionDenied => {
            ensure_dir_writable(dir);
            std::fs::read_dir(dir)
                .with_context(|| format!("Failed to read directory for deletion: {}", dir.display()))?
        }
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => return Ok(()),
        Err(err) => {
            return Err(err).with_context(|| format!("Failed to read directory for deletion: {}", dir.display()));
        }
    };

    for entry in entries {
        let entry = entry?;
        let child = entry.path();
        let meta = match std::fs::symlink_metadata(&child) {
            Ok(m) => m,
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => continue,
            Err(err) => return Err(err.into()),
        };
        if meta.file_type().is_symlink() || !meta.is_dir() {
            if let Err(err) = remove_file_with_chmod(&child) {
                ensure_dir_writable(dir);
                remove_file_with_chmod(&child).map_err(|_| err)?;
            }
        } else {
            remove_dir_recursive_safe(&child)?;
        }
    }

    match std::fs::remove_dir(dir) {
        Ok(()) => Ok(()),
        Err(err) if err.kind() == std::io::ErrorKind::PermissionDenied => {
            ensure_dir_writable(dir);
            if let Some(parent) = dir.parent() {
                ensure_dir_writable(parent);
            }
            std::fs::remove_dir(dir)
                .with_context(|| format!("Failed to remove empty directory: {}", dir.display()))
        }
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(err) => Err(err).with_context(|| format!("Failed to remove directory: {}", dir.display())),
    }
}

fn existing_internal_paths(data_root: &Path, session: &SessionId, include_all: bool) -> Vec<PathBuf> {
    let mut candidates = vec![paths::session_tmp_dir_in(data_root, session.as_str())];
    if include_all {
        let history_root = data_root.join("shell-commands");
        candidates.push(history_root.join(format!("{session}.json")));
        // A host crash can leave its create_new/rename staging file behind.
        // Match this exact session and numeric PID, never a prefix neighbour.
        if let Ok(entries) = std::fs::read_dir(&history_root) {
            let prefix = format!("{session}.");
            for entry in entries.flatten() {
                let name = entry.file_name();
                if let Some(pid) = name.to_str().and_then(|s| s.strip_prefix(&prefix)).and_then(|s| s.strip_suffix(".tmp"))
                    && !pid.is_empty() && pid.bytes().all(|c| c.is_ascii_digit()) {
                    candidates.push(entry.path());
                }
            }
        }
        candidates.push(data_root.join("snapshots").join(session.as_str()));
        candidates.push(data_root.join("agents").join(session.as_str()));
        candidates.push(data_root.join("log").join(format!("s-{session}.log")));
        let run = data_root.join("run");
        candidates.push(paths::session_socket_in(&run, session));
        candidates.push(paths::session_socket_in(&run, session).with_extension("a"));
        candidates.push(paths::session_exit_in(&run, session));
    }
    candidates.into_iter().filter(|p| p.exists()).collect()
}

fn clean_internal_on_delete(data_root: &Path, session: &SessionId) -> Vec<PathBuf> {
    let mut cleaned = Vec::new();
    for path in existing_internal_paths(data_root, session, true) {
        if safe_delete_path(&path, None, None).is_ok() {
            cleaned.push(path);
        }
    }
    // Also clean legacy paths::snapshots_dir if TEXO_HOME differs from data_root in tests.
    let legacy_snap = paths::snapshots_dir(session.as_str());
    if legacy_snap.exists() && !cleaned.contains(&legacy_snap) {
        if std::fs::remove_dir_all(&legacy_snap).is_ok() {
            cleaned.push(legacy_snap);
        }
    }
    cleaned
}

fn validate_trash_path(data_root: &Path, entry: &TrashEntry) -> Result<()> {
    let path = &entry.trash_path;
    validate_managed_path(path, data_root)?;
    let expected = trash_root_for(data_root, &entry.original_path);
    ensure!(path.parent() == Some(expected.as_path())
        && !expected.symlink_metadata()?.is_symlink()
        && path.file_name().and_then(|n| n.to_str())
            .is_some_and(|n| n.starts_with(&format!("{}-", entry.id))),
        "Refusing an unexpected trash location");
    Ok(())
}

fn sweep_remnants(trash_roots: BTreeSet<PathBuf>) -> Vec<PathBuf> {
    let mut removed = Vec::new();
    for root in trash_roots {
        if !root.symlink_metadata().is_ok_and(|m| m.is_dir()) {
            continue;
        }
        let Ok(entries) = std::fs::read_dir(&root) else { continue };
        for entry in entries.flatten() {
            let name = entry.file_name();
            let Some((nonce, slug)) = name.to_str()
                .and_then(|s| s.strip_prefix(DELETING_PREFIX))
                .and_then(|s| s.split_once('-')) else { continue };
            if nonce.len() == 6 && nonce.bytes().all(|c| c.is_ascii_hexdigit())
                && sanitize_slug(slug) == slug && safe_delete_path(&entry.path(), None, None).is_ok()
            {
                removed.push(entry.path());
            }
        }
    }
    removed
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::state::Workspace;
    use texo_proto::broker::Request;

    fn init_git_repo(dir: &Path) {
        assert!(git_output(dir, &["init", "-b", "main"]).unwrap().status.success());
        assert!(git_output(dir, &["config", "user.email", "test@example.com"]).unwrap().status.success());
        assert!(git_output(dir, &["config", "user.name", "Test"]).unwrap().status.success());
        std::fs::write(dir.join("README.md"), "hello\n").unwrap();
        assert!(git_output(dir, &["add", "."]).unwrap().status.success());
        assert!(git_output(dir, &["commit", "-m", "init"]).unwrap().status.success());
    }

    async fn archived_copy(root: &Path) -> (Broker, TrashEntry) {
        let data = root.join("home");
        let source = root.join("source");
        std::fs::create_dir_all(&data).unwrap();
        std::fs::create_dir_all(&source).unwrap();
        init_git_repo(&source);
        let broker = Broker::new(Workspace::default(), data.join("state.json"));
        let copy = prepare_isolated_workspace(
            &data, &source, &IsolationSpec::default(), None,
            #[cfg(target_os = "macos")] None,
        ).unwrap();
        let Response::Session { session } = broker.try_handle(Request::CreateSession {
            kind: SessionKind::Page { page: "archive".into() },
            title: None,
            parent: None,
        }).await.unwrap() else { panic!() };
        broker.register_managed_path(&session.id, copy.managed).unwrap();
        let report = broker.archive_session_with_cleanup(&session.id, false, false).await.unwrap();
        assert_eq!(report.paths[0].action, "trashed");
        let entry = broker.list_trash_entries().unwrap().pop().unwrap();
        assert_eq!(entry.expires_at_ms, Some(entry.trashed_at_ms + DEFAULT_TRASH_TTL_MS));
        (broker, entry)
    }

    async fn sweep_expired(broker: &Broker) -> serde_json::Value {
        let Response::SessionCleanup { result } = broker.try_handle(Request::SessionCleanup {
            control: Action::SweepTrash { all: false },
        }).await.unwrap() else { panic!() };
        result
    }

    #[tokio::test]
    async fn expired_copy_with_late_writes_remains_recoverable() {
        let root = tempfile::tempdir().unwrap();
        let (broker, mut entry) = archived_copy(root.path()).await;
        entry.expires_at_ms = Some(0);
        broker.put_trash_entry(&entry).unwrap();
        std::fs::write(entry.trash_path.join("late.txt"), "saved").unwrap();
        let result = sweep_expired(&broker).await;
        assert_eq!(result["removed"], serde_json::json!([]));
        assert_eq!(broker.list_trash_entries().unwrap().len(), 1);
        broker.unarchive_session_with_restore(&entry.session).await.unwrap();
        assert_eq!(std::fs::read_to_string(entry.original_path.join("late.txt")).unwrap(), "saved");
    }

    #[test]
    fn ignored_nested_repository_is_not_disposable() {
        let root = tempfile::tempdir().unwrap();
        init_git_repo(root.path());
        let base = git_head(root.path()).unwrap();
        let nested = root.path().join("ignored/tasks/repo");
        std::fs::create_dir_all(&nested).unwrap();
        std::fs::write(root.path().join(".git/info/exclude"), "/ignored/\n").unwrap();
        init_git_repo(&nested);
        std::fs::write(nested.join("draft"), "important").unwrap();
        assert!(!check_git_safety(root.path(), Some(&base)).is_safe_without_force());
    }

    #[tokio::test]
    async fn running_broker_collects_expired_copy_and_preserves_session() {
        use std::time::Duration;
        let root = tempfile::tempdir().unwrap();
        let (broker, mut entry) = archived_copy(root.path()).await;
        let source = entry.source.clone().unwrap();
        let unrelated = entry.trash_path.parent().unwrap().join("unmanaged");
        std::fs::create_dir(&unrelated).unwrap();
        // Poll the real loop through its startup pass. The first iteration
        // must respect retention. No restart or manual sweep follows.
        let maintenance = broker.cleanup_loop(Duration::from_millis(30));
        tokio::pin!(maintenance);
        tokio::select! {
            () = &mut maintenance => panic!("cleanup stopped"),
            () = tokio::time::sleep(Duration::from_millis(80)) => {}
        }
        assert!(entry.trash_path.exists());
        entry.expires_at_ms = Some(0);
        broker.put_trash_entry(&entry).unwrap();
        tokio::select! {
            () = &mut maintenance => panic!("cleanup stopped"),
            result = tokio::time::timeout(Duration::from_secs(5), async {
                while !broker.list_trash_entries().unwrap().is_empty() {
                    tokio::time::sleep(Duration::from_millis(10)).await;
                }
            }) => result.unwrap(),
        }
        assert!(!entry.trash_path.exists());
        assert!(source.join("README.md").is_file());
        assert!(unrelated.is_dir());
        assert!(broker.lock().sessions().iter().any(|s| s.id == entry.session && s.archived));
        let report = broker.unarchive_session_with_restore(&entry.session).await.unwrap();
        assert_eq!(report.paths[0].action, "missing");
        assert!(!report.warnings.is_empty());
    }

    #[tokio::test]
    async fn active_reference_blocks_expiry_until_last_archive() {
        let root = tempfile::tempdir().unwrap();
        let (broker, mut entry) = archived_copy(root.path()).await;
        entry.expires_at_ms = Some(0);
        broker.put_trash_entry(&entry).unwrap();
        let Response::Session { session } = broker.try_handle(Request::CreateSession {
            kind: SessionKind::File { path: entry.trash_path.join("README.md") },
            title: None,
            parent: None,
        }).await.unwrap() else { panic!() };
        let report = sweep_expired(&broker).await;
        assert_eq!(report["retained"], 1);
        assert!(entry.trash_path.exists());
        broker.archive_session_with_cleanup(&session.id, false, false).await.unwrap();
        let report = sweep_expired(&broker).await;
        assert_eq!(report["removed"].as_array().unwrap().len(), 1);
        assert!(!entry.trash_path.exists());
    }

    #[tokio::test]
    async fn restored_or_unlinked_copy_is_not_collected_from_a_stale_record() {
        let root = tempfile::tempdir().unwrap();
        let (broker, mut entry) = archived_copy(root.path()).await;
        broker.unarchive_session_with_restore(&entry.session).await.unwrap();
        std::fs::create_dir(&entry.trash_path).unwrap();
        entry.expires_at_ms = Some(0);
        broker.put_trash_entry(&entry).unwrap();
        assert_eq!(sweep_expired(&broker).await["retained"], 1);
        broker.archive_session_with_cleanup(&entry.session, false, true).await.unwrap();
        assert_eq!(sweep_expired(&broker).await["retained"], 1);
        assert!(entry.original_path.join("README.md").is_file());
        assert!(entry.trash_path.is_dir());
    }

    #[tokio::test]
    async fn expiry_preserves_local_commits_stashes_and_missing_git_metadata() {
        let root = tempfile::tempdir().unwrap();
        let (broker, mut entry) = archived_copy(root.path()).await;
        entry.expires_at_ms = Some(0);
        broker.put_trash_entry(&entry).unwrap();
        let git = |args: &[&str]| assert!(git_output(&entry.trash_path, args).unwrap().status.success());
        std::fs::write(entry.trash_path.join("README.md"), "work").unwrap();
        git(&["stash", "push"]);
        assert_eq!(sweep_expired(&broker).await["retained"], 1);
        git(&["stash", "pop"]);
        git(&["commit", "-am", "private commit"]);
        assert_eq!(sweep_expired(&broker).await["retained"], 1);
        std::fs::rename(entry.trash_path.join(".git"), root.path().join("saved-git")).unwrap();
        assert_eq!(sweep_expired(&broker).await["retained"], 1);
        assert!(entry.trash_path.join("README.md").is_file());
    }

    #[test]
    fn protected_paths_are_rejected() {
        let dir = tempfile::tempdir().unwrap();
        let data_root = dir.path().join(".texo");
        std::fs::create_dir_all(&data_root).unwrap();
        assert!(validate_managed_path(Path::new("/"), &data_root).is_err());
        assert!(validate_managed_path(&data_root, &data_root).is_err());
        assert!(validate_managed_path(&dir.path().join(".build-cache/coai"), &data_root).is_err());

        let target = dir.path().join("real");
        std::fs::create_dir_all(&target).unwrap();
        let link = dir.path().join("sym");
        #[cfg(unix)]
        std::os::unix::fs::symlink(&target, &link).unwrap();
        #[cfg(unix)]
        assert!(validate_managed_path(&link, &data_root).is_err());
    }

    #[test]
    fn safe_delete_repairs_readonly_and_does_not_follow_symlinks() {
        let dir = tempfile::tempdir().unwrap();
        let outside = dir.path().join("outside");
        std::fs::create_dir_all(&outside).unwrap();
        let sentinel = outside.join("keep.txt");
        std::fs::write(&sentinel, "do not delete").unwrap();

        let victim = dir.path().join("victim");
        let ro_dir = victim.join("pkg-cache");
        std::fs::create_dir_all(&ro_dir).unwrap();
        let ro_file = ro_dir.join("mod.go");
        std::fs::write(&ro_file, "package main").unwrap();

        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::os::unix::fs::symlink(&outside, victim.join("link-to-outside")).unwrap();
            std::fs::set_permissions(&ro_file, std::fs::Permissions::from_mode(0o444)).unwrap();
            std::fs::set_permissions(&ro_dir, std::fs::Permissions::from_mode(0o555)).unwrap();
        }

        safe_delete_path(&victim, None, None).unwrap();
        assert!(!victim.exists(), "victim dir should be deleted");
        assert!(sentinel.exists(), "symlink target outside victim must never be deleted");
    }

    #[test]
    fn cow_skips_only_ignored_untracked_worktrees_by_structure() {
        use std::fs;
        let dir = tempfile::tempdir().unwrap();
        let source = dir.path().join("src");
        let copy = |name: &str| {
            let target = dir.path().join(name);
            create_cow_copy(&source, &target, #[cfg(target_os = "macos")] None).unwrap();
            target
        };
        let marker = "gitdir: ../repository/.git/worktrees/branch\n";
        for name in ["sessions/a", "sessions/b", "single", "mixed/a", "tracked/a", "visible/a"] {
            fs::create_dir_all(source.join(name)).unwrap();
            fs::write(source.join(name).join(".git"), marker).unwrap();
            fs::write(source.join(name).join("file"), name).unwrap();
        }
        for name in ["worktrees", ".worktrees", ".work-state", "mixed", "submodule"] {
            fs::create_dir_all(source.join(name)).unwrap();
            fs::write(source.join(name).join("record"), "keep").unwrap();
        }
        fs::write(source.join("submodule/.git"), "gitdir: ../.git/modules/pkg\n").unwrap();
        fs::write(source.join("sessions/.DS_Store"), "").unwrap();
        fs::create_dir(source.join("sessions/empty")).unwrap();
        std::os::unix::fs::symlink("sessions", source.join("alias")).unwrap();
        assert!(copy("non-repo").join("sessions/a/file").is_file());

        fs::write(source.join(".gitignore"), "/*\n!/.gitignore\n!/visible/\n!/README.md\n").unwrap();
        init_git_repo(&source);
        // A tracked file in a sibling of a linked worktree prevents skipping the container.
        fs::create_dir(source.join("tracked/empty")).unwrap();
        fs::write(source.join("tracked/empty/note"), "keep").unwrap();
        assert!(git_output(&source, &["add", "-f", "tracked/empty/note"]).unwrap().status.success());
        fs::remove_file(source.join("tracked/empty/note")).unwrap();
        let lean = copy("isolated");
        assert!(!lean.join("sessions").exists());
        assert!(!lean.join("single").exists());
        assert!(source.join("sessions/a/file").is_file());
        assert!(lean.join("alias").is_symlink());
        for file in ["visible/a/file", "tracked/a/file", "mixed/a/file", "mixed/record",
                     ".work-state/record", "worktrees/record", ".worktrees/record", "submodule/record"] {
            assert!(lean.join(file).is_file(), "missing {file}");
        }
    }

    #[test]
    fn cow_copy_clones_trees_links_and_modes_independently() {
        use std::os::unix::fs::PermissionsExt;
        let dir = tempfile::tempdir().unwrap();
        let source = dir.path().join("src");
        let target = dir.path().join("dst");
        for i in 0..12 {
            let nested = source.join(format!("repo{i}/a/b"));
            std::fs::create_dir_all(&nested).unwrap();
            std::fs::write(nested.join("file.txt"), format!("content {i}")).unwrap();
        }
        let tool = source.join("repo0/run.sh");
        std::fs::write(&tool, "#!/bin/sh\n").unwrap();
        std::fs::set_permissions(&tool, std::fs::Permissions::from_mode(0o751)).unwrap();
        std::os::unix::fs::symlink("repo1/a", source.join("top-link")).unwrap();
        std::os::unix::fs::symlink("../b", source.join("repo2/a/inner-link")).unwrap();
        std::fs::write(source.join("plain.md"), "top").unwrap();
        std::fs::create_dir_all(source.join(".work/heavy")).unwrap();
        std::fs::create_dir_all(source.join("node_modules/x")).unwrap();
        std::fs::create_dir_all(source.join(format!("{DELETING_PREFIX}old"))).unwrap();

        create_cow_copy(&source, &target, #[cfg(target_os = "macos")] None).unwrap();

        for i in 0..12 {
            assert_eq!(std::fs::read_to_string(target.join(format!("repo{i}/a/b/file.txt"))).unwrap(), format!("content {i}"));
        }
        assert_eq!(std::fs::metadata(target.join("repo0/run.sh")).unwrap().permissions().mode() & 0o777, 0o751);
        assert_eq!(std::fs::read_link(target.join("top-link")).unwrap(), Path::new("repo1/a"));
        assert_eq!(std::fs::read_link(target.join("repo2/a/inner-link")).unwrap(), Path::new("../b"));
        assert_eq!(std::fs::read_to_string(target.join("plain.md")).unwrap(), "top");
        assert!(!target.join(".work").exists() && !target.join("node_modules").exists());
        assert!(!target.join(format!("{DELETING_PREFIX}old")).exists());
        // Copy-on-write: writing the copy never changes the source.
        std::fs::write(target.join("repo3/a/b/file.txt"), "changed").unwrap();
        assert_eq!(std::fs::read_to_string(source.join("repo3/a/b/file.txt")).unwrap(), "content 3");
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn cow_copy_entry_replaces_a_partial_clone_through_the_fallback() {
        let dir = tempfile::tempdir().unwrap();
        let src = dir.path().join("repo");
        std::fs::create_dir_all(src.join("a")).unwrap();
        std::fs::write(src.join("a/file.txt"), "real").unwrap();
        // A leftover destination makes clonefile fail (EEXIST); the fallback
        // must discard it and still produce an exact copy.
        let dst = dir.path().join("out");
        std::fs::create_dir_all(dst.join("stale")).unwrap();
        copy_entry(&src, &dst).unwrap();
        assert_eq!(std::fs::read_to_string(dst.join("a/file.txt")).unwrap(), "real");
        assert!(!dst.join("stale").exists(), "partial clone must not survive the fallback");
    }

    #[tokio::test]
    async fn archive_soft_trashes_clean_isolated_cow_and_unarchive_restores() {
        let dir = tempfile::tempdir().unwrap();
        let data_root = dir.path().join("texo-home");
        std::fs::create_dir_all(&data_root).unwrap();
        let repo = dir.path().join("repo");
        std::fs::create_dir_all(&repo).unwrap();
        init_git_repo(&repo);
        // Heavy build dir should be excluded from CoW copy.
        std::fs::create_dir_all(repo.join("target")).unwrap();
        std::fs::write(repo.join("target/heavy.bin"), "big").unwrap();

        let broker = Broker::new(Workspace::default(), data_root.join("state.json"));
        let prepared = prepare_isolated_workspace(
            &data_root,
            &repo,
            &IsolationSpec {
                mode: IsolationMode::Cow,
                root: None,
            },
            Some("task-a"),
            #[cfg(target_os = "macos")] None,
        )
        .unwrap();
        assert!(prepared.path.join("README.md").is_file());
        assert!(!prepared.path.join("target").exists(), "target/ should be skipped in CoW copy");
        assert!(data_root.join("sandboxes/.metadata_never_index").is_file());

        let texo_proto::broker::Response::Session { session } = broker
            .try_handle(Request::CreateSession {
                kind: SessionKind::Page { page: "test".into() },
                title: Some("t".into()),
                parent: None,
            })
            .await
            .unwrap()
        else {
            panic!()
        };
        broker
            .register_managed_path(&session.id, prepared.managed.clone())
            .unwrap();

        // Create an ephemeral tmpdir to confirm archive cleans it.
        let tmp = paths::session_tmp_dir_in(&data_root, session.id.as_str());
        std::fs::create_dir_all(&tmp).unwrap();
        std::fs::write(tmp.join("scratch.txt"), "temp").unwrap();

        // Dirty file blocks soft-trash without --force (archive still succeeds).
        std::fs::write(prepared.path.join("dirty.txt"), "wip").unwrap();
        let report = broker
            .archive_session_with_cleanup(&session.id, false, false)
            .await
            .unwrap();
        assert!(prepared.path.exists(), "dirty repo must be preserved without --force");
        assert_eq!(report.paths[0].action, "blocked_git_dirty");
        assert!(!tmp.exists(), "session tmpdir should be cleaned on archive");

        // Unarchive, clean dirty file, archive again -> moved to soft trash.
        broker.unarchive_session_with_restore(&session.id).await.unwrap();
        std::fs::remove_file(prepared.path.join("dirty.txt")).unwrap();
        let report2 = broker
            .archive_session_with_cleanup(&session.id, false, false)
            .await
            .unwrap();
        assert_eq!(report2.paths[0].action, "trashed");
        let trash_path = report2.paths[0].trash_path.clone().unwrap();
        assert!(!prepared.path.exists());
        assert!(trash_path.exists());

        // Unarchive restores instantly back to original path.
        let restore_report = broker
            .unarchive_session_with_restore(&session.id)
            .await
            .unwrap();
        assert_eq!(restore_report.paths[0].action, "restored");
        assert!(prepared.path.join("README.md").is_file());
        assert!(!trash_path.exists());

        // Add local unpushed commit -> blocked on close without --force, deleted with --force.
        std::fs::write(prepared.path.join("README.md"), "changed\n").unwrap();
        assert!(git_output(&prepared.path, &["add", "."]).unwrap().status.success());
        assert!(git_output(&prepared.path, &["commit", "-m", "local"]).unwrap().status.success());
        let safety = check_git_safety(&prepared.path, prepared.managed.source_head.as_deref());
        assert!(matches!(safety, GitSafety::Unpushed(_)), "expected Unpushed, got {safety:?}");

        // Delete with --force removes managed dir AND internal agent dir.
        let agent_dir = data_root.join("agents").join(session.id.as_str());
        std::fs::create_dir_all(&agent_dir).unwrap();
        std::fs::write(agent_dir.join("events.jsonl"), "{}\n").unwrap();

        let close_report = broker
            .close_session_with_cleanup(&session.id, true, false)
            .await
            .unwrap();
        assert_eq!(close_report.paths[0].action, "deleted");
        assert!(!prepared.path.exists());
        assert!(!agent_dir.exists(), "internal agents/<id> must be removed on delete");
    }

    #[tokio::test]
    async fn shared_workspace_refcount_prevents_cleanup_while_child_session_active() {
        let dir = tempfile::tempdir().unwrap();
        let data_root = dir.path().join("texo-home");
        std::fs::create_dir_all(&data_root).unwrap();
        let owned = dir.path().join("shared-work");
        std::fs::create_dir_all(&owned).unwrap();
        std::fs::write(owned.join("file.txt"), "ok").unwrap();

        let broker = Broker::new(Workspace::default(), data_root.join("state.json"));
        let texo_proto::broker::Response::Session { session: parent } = broker
            .try_handle(Request::CreateSession {
                kind: SessionKind::Page { page: "p".into() },
                title: Some("p".into()),
                parent: None,
            })
            .await
            .unwrap()
        else {
            panic!()
        };
        let texo_proto::broker::Response::Session { session: child } = broker
            .try_handle(Request::CreateSession {
                kind: SessionKind::Page { page: "c".into() },
                title: Some("c".into()),
                parent: Some(parent.id.clone()),
            })
            .await
            .unwrap()
        else {
            panic!()
        };

        broker
            .register_managed_path(
                &parent.id,
                ManagedPath {
                    path: owned.clone(),
                    kind: ManagedPathKind::Owned,
                    source: None,
                    source_head: None,
                    isolation_mode: None,
                    share_group: None,
                    trashed: None,
                },
            )
            .unwrap();
        broker.share_managed_paths(&child.id, &parent.id).unwrap();

        // Archiving parent while child is active must keep the shared workspace intact.
        let r1 = broker
            .archive_session_with_cleanup(&parent.id, false, false)
            .await
            .unwrap();
        assert_eq!(r1.paths[0].action, "blocked_shared");
        assert!(owned.exists());

        // Once child archives too, no active sessions remain -> moved to soft trash.
        let r2 = broker
            .archive_session_with_cleanup(&child.id, false, false)
            .await
            .unwrap();
        assert_eq!(r2.paths[0].action, "trashed");
        assert!(!owned.exists());
    }

    #[tokio::test]
    async fn worktree_isolation_archive_unarchive_and_delete_prunes_source() {
        let dir = tempfile::tempdir().unwrap();
        let data_root = dir.path().join("texo-home");
        std::fs::create_dir_all(&data_root).unwrap();
        let repo = dir.path().join("repo");
        std::fs::create_dir_all(&repo).unwrap();
        init_git_repo(&repo);

        let broker = Broker::new(Workspace::default(), data_root.join("state.json"));
        let texo_proto::broker::Response::SessionCleanup { result } = broker
            .try_handle(Request::SessionCleanup {
                control: Action::PrepareIsolated {
                    source: repo.clone(),
                    spec: IsolationSpec {
                        mode: IsolationMode::Worktree,
                        root: Some(dir.path().join("custom-wt-root")),
                    },
                    label: Some("wt-task".into()),
                },
            })
            .await
            .unwrap()
        else {
            panic!()
        };
        let prepared: PreparedIsolation = serde_json::from_value(result).unwrap();
        assert!(prepared.path.join("README.md").is_file());
        assert!(dir.path().join("custom-wt-root/.metadata_never_index").is_file());

        let texo_proto::broker::Response::Session { session } = broker
            .try_handle(Request::CreateSession {
                kind: SessionKind::Page { page: "wt".into() },
                title: Some("wt".into()),
                parent: None,
            })
            .await
            .unwrap()
        else {
            panic!()
        };
        broker
            .try_handle(Request::SessionCleanup {
                control: Action::AddPath {
                    session: session.id.clone(),
                    path: prepared.managed.path.clone(),
                    kind: prepared.managed.kind,
                    source: prepared.managed.source.clone(),
                    source_head: prepared.managed.source_head.clone(),
                    isolation_mode: prepared.managed.isolation_mode,
                    share_group: prepared.managed.share_group.clone(),
                },
            })
            .await
            .unwrap();

        // Inspect shows clean git state before archiving.
        let texo_proto::broker::Response::SessionCleanup { result: inspect_val } = broker
            .try_handle(Request::SessionCleanup {
                control: Action::Inspect {
                    session: session.id.clone(),
                },
            })
            .await
            .unwrap()
        else {
            panic!()
        };
        let inspect: InspectReport = serde_json::from_value(inspect_val).unwrap();
        assert_eq!(inspect.managed_paths.len(), 1);
        assert_eq!(inspect.managed_paths[0].git_status, "clean");

        // Archive moves worktree to same-volume soft trash under custom-wt-root/.texo-trash.
        let texo_proto::broker::Response::SessionCleanup { result: arch_val } = broker
            .try_handle(Request::SessionCleanup {
                control: Action::Archive {
                    session: session.id.clone(),
                    force: false,
                    keep_paths: false,
                },
            })
            .await
            .unwrap()
        else {
            panic!()
        };
        let arch_report: CleanupReport =
            serde_json::from_value(arch_val["cleanup"].clone()).unwrap();
        assert_eq!(arch_report.paths[0].action, "trashed");
        let trash_path = arch_report.paths[0].trash_path.clone().unwrap();
        let expected_trash_root = dir
            .path()
            .canonicalize()
            .unwrap()
            .join("custom-wt-root/.texo-trash");
        assert!(
            trash_path.starts_with(&expected_trash_root),
            "expected {} under {}",
            trash_path.display(),
            expected_trash_root.display()
        );
        assert!(!prepared.path.exists());
        assert!(trash_path.join("README.md").is_file());

        // Unarchive restores the git worktree back to its original path.
        let texo_proto::broker::Response::SessionCleanup { result: unarch_val } = broker
            .try_handle(Request::SessionCleanup {
                control: Action::Unarchive {
                    session: session.id.clone(),
                },
            })
            .await
            .unwrap()
        else {
            panic!()
        };
        let unarch_report: CleanupReport =
            serde_json::from_value(unarch_val["cleanup"].clone()).unwrap();
        assert_eq!(unarch_report.paths[0].action, "restored");
        assert!(prepared.path.join("README.md").is_file());

        // Close deletes the worktree and prunes source repo worktree metadata.
        let texo_proto::broker::Response::SessionCleanup { result: close_val } = broker
            .try_handle(Request::SessionCleanup {
                control: Action::Close {
                    session: session.id.clone(),
                    force: false,
                    keep_paths: false,
                },
            })
            .await
            .unwrap()
        else {
            panic!()
        };
        let close_report: CleanupReport =
            serde_json::from_value(close_val["cleanup"].clone()).unwrap();
        assert_eq!(close_report.paths[0].action, "deleted");
        assert!(!prepared.path.exists());

        let wt_list = git_output(&repo, &["worktree", "list", "--porcelain"]).unwrap();
        let wt_text = String::from_utf8_lossy(&wt_list.stdout);
        assert!(
            !wt_text.contains(&prepared.path.to_string_lossy().to_string()),
            "worktree must be pruned from source repo: {wt_text}"
        );
    }

    #[test]
    fn default_isolation_root_uses_sandboxes_on_same_volume_and_sibling_on_cross_volume() {
        let dir = tempfile::tempdir().unwrap();
        let data_root = dir.path().join("texo-home");
        let repo = dir.path().join("projects").join("demo");
        std::fs::create_dir_all(&repo).unwrap();

        assert_eq!(
            default_isolation_root(&data_root, &repo),
            data_root.join("sandboxes")
        );
        assert_eq!(
            resolve_default_isolation_root(&data_root, &repo, false),
            dir.path().join("projects").join(".texo-work")
        );
    }

    #[test]
    fn prepare_isolated_rejects_home_data_root_and_nested_root() {
        let dir = tempfile::tempdir().unwrap();
        let data_root = dir.path().join("texo-home");
        std::fs::create_dir_all(&data_root).unwrap();
        let repo = dir.path().join("repo");
        std::fs::create_dir_all(&repo).unwrap();

        let err = prepare_isolated_workspace(
            &data_root,
            &data_root,
            &IsolationSpec::default(),
            None,
            #[cfg(target_os = "macos")] None,
        )
        .unwrap_err();
        assert!(err.to_string().contains("$TEXO_HOME"), "{err}");

        let err = prepare_isolated_workspace(
            &data_root,
            &repo,
            &IsolationSpec {
                mode: IsolationMode::Cow,
                root: Some(repo.join(".nested-sandboxes")),
            },
            None,
            #[cfg(target_os = "macos")] None,
        )
        .unwrap_err();
        assert!(err.to_string().contains("inside the source directory"), "{err}");
    }
}

#[cfg(test)]
mod shell_history_lifecycle_tests {
    use super::*;
    #[test]
    fn archive_retains_history_but_delete_cleans_journal_and_partial_files() {
        let root = tempfile::tempdir().unwrap();
        let session = SessionId::from_raw("recallcleanup");
        let history_root = root.path().join("shell-commands");
        std::fs::create_dir(&history_root).unwrap();
        let journal = history_root.join(format!("{session}.json"));
        let partial = history_root.join(format!("{session}.12345.tmp"));
        let other = history_root.join("other.json");
        for path in [&journal, &partial, &other] { std::fs::write(path, b"[]").unwrap(); }
        assert!(!existing_internal_paths(root.path(), &session, false).contains(&journal), "archive retains command history");
        let cleaned = clean_internal_on_delete(root.path(), &session);
        assert!(cleaned.contains(&journal), "permanent delete owns the command journal");
        assert!(!journal.exists()); assert!(!partial.exists()); assert!(other.exists());
    }
}
