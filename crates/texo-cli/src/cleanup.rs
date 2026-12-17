//! CLI entry points for session cleanup, process-scope inspection, managed path
//! registration, native isolated workspaces, and soft-trash management.

use std::path::PathBuf;

use anyhow::{Context, Result, bail, ensure};
use clap::{Args, Subcommand, ValueEnum};
use texo_proto::broker::{Request, Response};
use texo_proto::cleanup::{
    Action, CLEANUP_FEATURE, CleanupReport, InspectReport, IsolationMode, IsolationSpec,
    ManagedPathKind, PreparedIsolation, TrashEntry,
};
use serde_json::{Value, json};

#[derive(Clone, Copy, Debug, PartialEq, Eq, ValueEnum)]
pub enum CliIsolationMode {
    Cow,
    Worktree,
}

impl From<CliIsolationMode> for IsolationMode {
    fn from(mode: CliIsolationMode) -> Self {
        match mode {
            CliIsolationMode::Cow => Self::Cow,
            CliIsolationMode::Worktree => Self::Worktree,
        }
    }
}

#[derive(Args, Clone, Debug, Default)]
pub struct IsolationOptions {
    /// Create a native isolated workspace for this session (archived to same-volume recovery; Git safety checks apply on deletion)
    #[arg(long)]
    pub isolate: bool,
    /// Isolation backend: cow (APFS/reflink zero-copy without using a Git branch) or worktree; defaults to settings.json isolationMode or cow
    #[arg(long, value_enum, requires = "isolate")]
    pub isolation_mode: Option<CliIsolationMode>,
    /// Custom isolation root (default: $TEXO_HOME/sandboxes; same-volume paths preserve zero-copy and parent workspace discovery)
    #[arg(long, requires = "isolate")]
    pub isolation_root: Option<PathBuf>,
    /// Register a directory/file owned by this session (repeatable; archived to recovery and safely cleaned on deletion)
    #[arg(long = "cleanup-path")]
    pub cleanup_paths: Vec<PathBuf>,
    /// Share another existing session's isolated/managed directories (reference-counted; disk cleanup waits until the last session finishes)
    #[arg(long)]
    pub share_workspace_with: Option<String>,
}

#[derive(Subcommand)]
pub enum CleanupAction {
    /// Preview processes, managed directories, reference counts and Git cleanliness without cleanup
    Inspect {
        /// Session ID; defaults to the current TEXO_SESSION
        id: Option<String>,
        #[arg(long)]
        json: bool,
    },
    /// Register a directory/file owned by this session for automatic safe recovery on archive or deletion
    Add {
        /// Absolute path on the execution machine
        path: PathBuf,
        /// Target session ID; defaults to the current TEXO_SESSION
        #[arg(long)]
        session: Option<String>,
        /// Optional shared group ID for reference-counted directory sharing across sessions
        #[arg(long)]
        share_group: Option<String>,
        #[arg(long)]
        json: bool,
    },
    /// Unregister a managed path (remove the association only; keep disk files)
    Remove {
        path: PathBuf,
        #[arg(long)]
        session: Option<String>,
        #[arg(long)]
        json: bool,
    },
    /// List directories and expiration times in the same-volume recovery area
    Trash {
        #[arg(long)]
        json: bool,
    },
    /// Remove expired same-volume recovery directories and leftover .texo-deleting-* remnants
    Sweep {
        /// Ignore the retention period for eligible recovery directories
        #[arg(long)]
        all: bool,
        #[arg(long)]
        json: bool,
    },
}

pub async fn supports_cleanup(client: &mut crate::Client) -> Result<bool> {
    let Response::Hello { features, .. } = client.request(Request::Hello).await? else {
        return Ok(false);
    };
    Ok(features.iter().any(|f| f == CLEANUP_FEATURE))
}

async fn request_cleanup(client: &mut crate::Client, action: Action) -> Result<Value> {
    match client
        .request(Request::SessionCleanup { control: action })
        .await?
    {
        Response::SessionCleanup { result } => Ok(result),
        _ => bail!("Core does not support session_cleanup; upgrade Core on the target machine"),
    }
}

fn isolation_mode_from_settings_value(settings: &Value) -> IsolationMode {
    match settings.get("isolationMode").and_then(Value::as_str) {
        Some("worktree") => IsolationMode::Worktree,
        _ => IsolationMode::Cow,
    }
}

fn default_isolation_mode_from_settings() -> IsolationMode {
    crate::settings_ops::read()
        .map(|settings| isolation_mode_from_settings_value(&settings))
        .unwrap_or_default()
}

/// Create an isolated workspace on the broker host before creating the session.
pub async fn prepare_if_requested(
    client: &mut crate::Client,
    source_cwd: &std::path::Path,
    opts: &IsolationOptions,
    label: Option<&str>,
) -> Result<Option<PreparedIsolation>> {
    if !opts.isolate {
        return Ok(None);
    }
    ensure!(
        supports_cleanup(client).await?,
        "Target Core does not support native isolated workspaces (--isolate); upgrade Core"
    );
    ensure!(
        source_cwd.is_absolute(),
        "--isolate requires an explicit absolute source directory: {}",
        source_cwd.display()
    );
    let mode = opts
        .isolation_mode
        .map(IsolationMode::from)
        .unwrap_or_else(default_isolation_mode_from_settings);
    let value = request_cleanup(
        client,
        Action::PrepareIsolated {
            source: source_cwd.to_path_buf(),
            spec: IsolationSpec {
                mode,
                root: opts.isolation_root.clone(),
            },
            label: label.map(str::to_string),
        },
    )
    .await?;
    let prepared: PreparedIsolation =
        serde_json::from_value(value).context("Failed to parse isolated workspace receipt")?;
    Ok(Some(prepared))
}

/// Bind prepared isolation, explicit `--cleanup-path`s, and `--share-workspace-with`
/// onto a newly created session.
pub async fn attach_after_create(
    client: &mut crate::Client,
    session_id: &texo_proto::SessionId,
    prepared: Option<&PreparedIsolation>,
    opts: &IsolationOptions,
) -> Result<()> {
    let needs_cleanup_api = prepared.is_some()
        || !opts.cleanup_paths.is_empty()
        || opts.share_workspace_with.is_some();
    if !needs_cleanup_api {
        return Ok(());
    }
    ensure!(
        supports_cleanup(client).await?,
        "Target Core does not support managed path registration; upgrade Core"
    );

    if let Some(prep) = prepared {
        let m = &prep.managed;
        request_cleanup(
            client,
            Action::AddPath {
                session: session_id.clone(),
                path: m.path.clone(),
                kind: m.kind,
                source: m.source.clone(),
                source_head: m.source_head.clone(),
                isolation_mode: m.isolation_mode,
                share_group: m.share_group.clone(),
            },
        )
        .await?;
    }

    for path in &opts.cleanup_paths {
        let abs = if path.is_absolute() {
            path.clone()
        } else {
            std::env::current_dir()?.join(path)
        };
        request_cleanup(
            client,
            Action::AddPath {
                session: session_id.clone(),
                path: abs,
                kind: ManagedPathKind::Owned,
                source: None,
                source_head: None,
                isolation_mode: None,
                share_group: None,
            },
        )
        .await?;
    }

    if let Some(from_prefix) = &opts.share_workspace_with {
        let from_id = crate::resolve(client, from_prefix).await?;
        request_cleanup(
            client,
            Action::ShareFrom {
                session: session_id.clone(),
                from_session: from_id,
            },
        )
        .await?;
    }
    Ok(())
}

/// Collect unarchived descendant child sessions of `root` on `target_machine`
/// in post-order (deepest descendants first, then direct children).
/// Excludes TUI view helpers, web/page documents, external references, and cycles.
fn archivable_descendants_bottom_up(
    root: &texo_proto::SessionId,
    target_machine: &str,
    sessions: &[texo_proto::model::Session],
) -> Vec<texo_proto::SessionId> {
    let prefix = format!("{target_machine}/");
    let mut children_by_parent: std::collections::HashMap<String, Vec<&texo_proto::model::Session>> =
        std::collections::HashMap::new();
    for session in sessions {
        if session.archived
            || session.is_tui_view()
            || matches!(session.liveness, texo_proto::model::Liveness::External { .. })
            || matches!(
                session.kind,
                texo_proto::SessionKind::Web { .. } | texo_proto::SessionKind::Page { .. }
            )
        {
            continue;
        }
        let Some(raw_parent) = session.parent.as_ref() else {
            continue;
        };
        let normalized_parent = raw_parent
            .as_str()
            .strip_prefix(&prefix)
            .unwrap_or(raw_parent.as_str());
        if normalized_parent == session.id.as_str() {
            continue;
        }
        children_by_parent
            .entry(normalized_parent.to_string())
            .or_default()
            .push(session);
    }
    for list in children_by_parent.values_mut() {
        list.sort_by(|a, b| (a.created_at, a.id.as_str()).cmp(&(b.created_at, b.id.as_str())));
    }
    fn walk(
        id: &str,
        map: &std::collections::HashMap<String, Vec<&texo_proto::model::Session>>,
        visited: &mut std::collections::HashSet<String>,
        out: &mut Vec<texo_proto::SessionId>,
    ) {
        if let Some(children) = map.get(id) {
            for child in children {
                if visited.insert(child.id.as_str().to_string()) {
                    walk(child.id.as_str(), map, visited, out);
                    out.push(child.id.clone());
                }
            }
        }
    }
    let mut visited = std::collections::HashSet::from([root.as_str().to_string()]);
    let mut out = Vec::new();
    walk(root.as_str(), &children_by_parent, &mut visited, &mut out);
    out
}

async fn archive_one(
    client: &mut crate::Client,
    id: &texo_proto::SessionId,
    cleanup_supported: bool,
    force: bool,
    keep_paths: bool,
    json_out: bool,
) -> Result<Value> {
    if cleanup_supported {
        let value = request_cleanup(
            client,
            Action::Archive {
                session: id.clone(),
                force,
                keep_paths,
            },
        )
        .await?;
        if !json_out {
            let report: CleanupReport =
                serde_json::from_value(value["cleanup"].clone()).unwrap_or_default();
            print_report("Archived", id, &report);
        }
        return Ok(value);
    }
    client
        .request(Request::SetSessionArchived {
            session: id.clone(),
            archived: true,
        })
        .await?;
    Ok(json!({ "session": id, "archived": true }))
}

pub async fn archive(
    at: Option<&str>,
    prefix: &str,
    force: bool,
    keep_paths: bool,
    with_children: bool,
    json_out: bool,
) -> Result<()> {
    let mut client = crate::broker(at).await?;
    let id = crate::resolve(&mut client, prefix).await?;
    let cleanup_supported = supports_cleanup(&mut client).await?;
    let mut child_results = Vec::new();
    if with_children {
        let Response::Sessions { sessions } = client
            .request(Request::ListSessions {
                include_archived: false,
            })
            .await?
        else {
            bail!("missing session list");
        };
        let descendants =
            archivable_descendants_bottom_up(&id, at.unwrap_or("local"), &sessions);
        for child_id in descendants {
            let child_val =
                archive_one(&mut client, &child_id, cleanup_supported, force, keep_paths, json_out)
                    .await?;
            child_results.push(child_val);
        }
    }
    let mut value =
        archive_one(&mut client, &id, cleanup_supported, force, keep_paths, json_out).await?;
    if with_children {
        if let Some(obj) = value.as_object_mut() {
            obj.insert("children".into(), Value::Array(child_results));
        }
    }
    if json_out {
        println!("{}", json!({ "version": 1, "result": value }));
    }
    Ok(())
}

/// Archive without printing anything: used when a scripted call releases its
/// own child. Keeps managed paths so drafts and changes stay inspectable.
pub(crate) async fn archive_quiet(at: Option<&str>, session: &str, keep_paths: bool) -> Result<()> {
    let mut client = crate::broker(at).await?;
    let id = crate::resolve(&mut client, session).await?;
    if supports_cleanup(&mut client).await? {
        request_cleanup(
            &mut client,
            Action::Archive {
                session: id,
                force: false,
                keep_paths,
            },
        )
        .await?;
        return Ok(());
    }
    client
        .request(Request::SetSessionArchived {
            session: id,
            archived: true,
        })
        .await?;
    Ok(())
}

pub async fn unarchive(at: Option<&str>, prefix: &str, json_out: bool) -> Result<()> {
    let mut client = crate::broker(at).await?;
    let id = crate::resolve(&mut client, prefix).await?;
    if supports_cleanup(&mut client).await? {
        let value = request_cleanup(&mut client, Action::Unarchive { session: id.clone() }).await?;
        if json_out {
            println!("{}", json!({ "version": 1, "result": value }));
        } else {
            let report: CleanupReport =
                serde_json::from_value(value["cleanup"].clone()).unwrap_or_default();
            print_report("Unarchived", &id, &report);
        }
        return Ok(());
    }
    client
        .request(Request::SetSessionArchived {
            session: id.clone(),
            archived: false,
        })
        .await?;
    if json_out {
        println!("{}", json!({ "version": 1, "result": { "session": id, "archived": false } }));
    }
    Ok(())
}

pub async fn kill(
    at: Option<&str>,
    prefix: &str,
    force: bool,
    keep_paths: bool,
    json_out: bool,
) -> Result<()> {
    let mut client = crate::broker(at).await?;
    let id = crate::resolve(&mut client, prefix).await?;
    if supports_cleanup(&mut client).await? {
        let value = request_cleanup(
            &mut client,
            Action::Close {
                session: id.clone(),
                force,
                keep_paths,
            },
        )
        .await?;
        if json_out {
            println!("{}", json!({ "version": 1, "result": value }));
        } else {
            let report: CleanupReport =
                serde_json::from_value(value["cleanup"].clone()).unwrap_or_default();
            print_report("Deleted", &id, &report);
        }
        return Ok(());
    }
    client
        .request(Request::CloseSession {
            session: id.clone(),
        })
        .await?;
    if json_out {
        println!("{}", json!({ "version": 1, "result": { "session": id, "closed": true } }));
    }
    Ok(())
}

pub async fn run(at: Option<&str>, action: CleanupAction) -> Result<()> {
    let mut client = crate::broker(at).await?;
    ensure!(
        supports_cleanup(&mut client).await?,
        "Target Core does not support session cleanup; upgrade Core"
    );
    match action {
        CleanupAction::Inspect { id, json: as_json } => {
            let target = resolve_or_env(&mut client, id).await?;
            let value = request_cleanup(&mut client, Action::Inspect { session: target }).await?;
            if as_json {
                println!("{}", json!({ "version": 1, "result": value }));
            } else {
                let report: InspectReport = serde_json::from_value(value)?;
                print_inspect(&report);
            }
        }
        CleanupAction::Add {
            path,
            session,
            share_group,
            json: as_json,
        } => {
            let target = resolve_or_env(&mut client, session).await?;
            let abs = if path.is_absolute() {
                path
            } else {
                std::env::current_dir()?.join(path)
            };
            let value = request_cleanup(
                &mut client,
                Action::AddPath {
                    session: target.clone(),
                    path: abs,
                    kind: ManagedPathKind::Owned,
                    source: None,
                    source_head: None,
                    isolation_mode: None,
                    share_group,
                },
            )
            .await?;
            if as_json {
                println!("{}", json!({ "version": 1, "result": value }));
            } else {
                println!(
                    "Registered managed path for session {}: {}",
                    target,
                    value["path"].as_str().unwrap_or("")
                );
            }
        }
        CleanupAction::Remove {
            path,
            session,
            json: as_json,
        } => {
            let target = resolve_or_env(&mut client, session).await?;
            let abs = if path.is_absolute() {
                path
            } else {
                std::env::current_dir()?.join(path)
            };
            let value = request_cleanup(
                &mut client,
                Action::RemovePath {
                    session: target.clone(),
                    path: abs.clone(),
                },
            )
            .await?;
            if as_json {
                println!("{}", json!({ "version": 1, "result": value }));
            } else if value["removed"].as_bool().unwrap_or(false) {
                println!("Unregistered: {}", abs.display());
            } else {
                println!("Path is not registered for session {}: {}", target, abs.display());
            }
        }
        CleanupAction::Trash { json: as_json } => {
            let value = request_cleanup(&mut client, Action::ListTrash).await?;
            if as_json {
                println!("{}", json!({ "version": 1, "result": value }));
            } else {
                let entries: Vec<TrashEntry> =
                    serde_json::from_value(value["entries"].clone()).unwrap_or_default();
                if entries.is_empty() {
                    println!("Recovery area is empty");
                } else {
                    for e in entries {
                        println!(
                            "{}  session={}  original={}  recovery={}",
                            e.id,
                            e.session,
                            e.original_path.display(),
                            e.trash_path.display()
                        );
                    }
                }
            }
        }
        CleanupAction::Sweep { all, json: as_json } => {
            let value = request_cleanup(&mut client, Action::SweepTrash { all }).await?;
            if as_json {
                println!("{}", json!({ "version": 1, "result": value }));
            } else {
                let removed = value["removed"].as_array().map(|a| a.len()).unwrap_or(0);
                let retained = value["retained"].as_u64().unwrap_or(0);
                println!("Removed {removed} items; retained {retained} items");
                for err in value["errors"].as_array().into_iter().flatten() {
                    if let Some(msg) = err.as_str() {
                        eprintln!("Warning: {msg}");
                    }
                }
            }
        }
    }
    Ok(())
}

async fn resolve_or_env(
    client: &mut crate::Client,
    id: Option<String>,
) -> Result<texo_proto::SessionId> {
    let raw = id
        .or_else(|| std::env::var("TEXO_SESSION").ok().filter(|s| !s.is_empty()))
        .context("Provide a session ID, or run inside a texo session with TEXO_SESSION")?;
    crate::resolve(client, &raw).await
}

fn print_report(verb: &str, id: &texo_proto::SessionId, report: &CleanupReport) {
    let has_details = !report.terminated_pids.is_empty()
        || !report.remaining_processes.is_empty()
        || !report.paths.is_empty()
        || !report.internal_cleaned.is_empty()
        || !report.warnings.is_empty();
    if !has_details {
        return;
    }
    eprintln!("{verb} session {id}:");
    if !report.terminated_pids.is_empty() {
        let pids = report
            .terminated_pids
            .iter()
            .map(u32::to_string)
            .collect::<Vec<_>>()
            .join(", ");
        eprintln!("  Stopped associated processes: {pids}");
    }
    for proc_info in &report.remaining_processes {
        eprintln!(
            "  Processes still running: pid={} ({}) [{}]",
            proc_info.pid, proc_info.name, proc_info.reason
        );
    }
    for p in &report.paths {
        let detail = p
            .detail
            .as_deref()
            .map(|d| format!("（{d}）"))
            .unwrap_or_default();
        eprintln!("  Directory [{}]: {}{}", p.action, p.path.display(), detail);
    }
    if !report.internal_cleaned.is_empty() {
        eprintln!("  Internal data removed: {} items", report.internal_cleaned.len());
    }
    for w in &report.warnings {
        eprintln!("  Warning: {w}");
    }
}

fn print_inspect(report: &InspectReport) {
    println!(
        "Session {} ({})  scope={}",
        report.session,
        if report.archived { "Archived" } else { "active" },
        report.process_scope
    );
    println!("Associated processes ({}):", report.processes.len());
    for p in &report.processes {
        let cwd = p
            .cwd
            .as_ref()
            .map(|c| format!(" cwd={}", c.display()))
            .unwrap_or_default();
        println!("  pid={} {} [{}]{cwd}", p.pid, p.name, p.reason);
    }
    println!("Managed/isolated directories ({}):", report.managed_paths.len());
    for m in &report.managed_paths {
        let shared = if m.shared_by_other_sessions.is_empty() {
            String::new()
        } else {
            format!(
                " shared={}",
                m.shared_by_other_sessions
                    .iter()
                    .map(|s| s.as_str())
                    .collect::<Vec<_>>()
                    .join(",")
            )
        };
        let detail = m
            .git_detail
            .as_deref()
            .map(|d| format!(" ({d})"))
            .unwrap_or_default();
        let trashed = m
            .trashed
            .as_ref()
            .map(|t| format!(" [recovery area: {}]", t.trash_path.display()))
            .unwrap_or_default();
        println!(
            "  {}  git={}{detail}{shared}{trashed}",
            m.path.display(),
            m.git_status
        );
    }
    println!("Internal data paths ({}):", report.internal_paths.len());
    for p in &report.internal_paths {
        println!("  {}", p.display());
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use clap::Parser;

    #[test]
    fn cli_parses_cleanup_and_isolation_flags() {
        let cli = crate::Cli::try_parse_from(["texo", "archive", "abc123", "--force", "--json"])
            .unwrap();
        assert!(matches!(
            cli.command,
            crate::Command::Archive {
                id,
                force: true,
                keep_paths: false,
                with_children: false,
                json: true,
            } if id == "abc123"
        ));

        let cli = crate::Cli::try_parse_from(["texo", "archive", "abc123", "--with-children"])
            .unwrap();
        assert!(matches!(
            cli.command,
            crate::Command::Archive {
                id,
                force: false,
                keep_paths: false,
                with_children: true,
                json: false,
            } if id == "abc123"
        ));

        let cli = crate::Cli::try_parse_from(["texo", "archive", "abc123", "--children"]).unwrap();
        assert!(matches!(
            cli.command,
            crate::Command::Archive {
                id,
                with_children: true,
                ..
            } if id == "abc123"
        ));

        let cli = crate::Cli::try_parse_from(["texo", "kill", "abc123", "--keep-paths"]).unwrap();
        assert!(matches!(
            cli.command,
            crate::Command::Kill {
                id,
                force: false,
                keep_paths: true,
                json: false,
            } if id == "abc123"
        ));

        let cli = crate::Cli::try_parse_from([
            "texo",
            "new",
            "--cwd",
            "/tmp/repo",
            "--isolate",
            "--isolation-mode",
            "worktree",
            "--isolation-root",
            "/tmp/iso-root",
            "--cleanup-path",
            "/tmp/extra",
        ])
        .unwrap();
        let crate::Command::New { isolation, .. } = cli.command else {
            panic!();
        };
        assert!(isolation.isolate);
        assert_eq!(isolation.isolation_mode, Some(CliIsolationMode::Worktree));
        assert_eq!(
            isolation.isolation_root,
            Some(PathBuf::from("/tmp/iso-root"))
        );
        assert_eq!(isolation.cleanup_paths, vec![PathBuf::from("/tmp/extra")]);

        let cli = crate::Cli::try_parse_from([
            "texo",
            "session",
            "cleanup",
            "inspect",
            "abc123",
            "--json",
        ])
        .unwrap();
        assert!(matches!(
            cli.command,
            crate::Command::Session {
                action: crate::management::SessionAction::Cleanup {
                    action: CleanupAction::Inspect {
                        id: Some(ref s),
                        json: true,
                    }
                }
            } if s == "abc123"
        ));
    }

    #[test]
    fn isolation_mode_defaults_from_settings_and_falls_back_to_cow() {
        assert_eq!(isolation_mode_from_settings_value(&json!({})), IsolationMode::Cow);
        assert_eq!(
            isolation_mode_from_settings_value(&json!({"isolationMode": "cow"})),
            IsolationMode::Cow
        );
        assert_eq!(
            isolation_mode_from_settings_value(&json!({"isolationMode": "worktree"})),
            IsolationMode::Worktree
        );
        assert_eq!(
            isolation_mode_from_settings_value(&json!({"isolationMode": "unknown"})),
            IsolationMode::Cow
        );
    }

    #[test]
    fn archivable_descendants_bottom_up_orders_deepest_first_and_filters_non_children() {
        use texo_proto::SessionId;
        use texo_proto::model::{Liveness, Session, SessionKind, SessionState};

        let make = |id: &str, parent: Option<&str>, kind: SessionKind, archived: bool, created_at: u64| Session {
            program_records: vec![],
            shell_commands: vec![],
            creation: None,
            id: SessionId::from_raw(id),
            kind,
            archived,
            title: id.into(),
            renamed: false,
            content_title: None,
            task: None,
            foreground: None,
            state: SessionState::Idle,
            terminal_reports: false,
            liveness: Liveness::Restorable,
            created_at,
            snapshot: None,
            parent: parent.map(SessionId::from_raw),
            agent: None,
            host_build: None,
            touched: vec![],
            touched_thread: None,
            touched_after: None,
            handoff: None,
            progress: None,
        };
        let agent_kind = || SessionKind::AgentStream {
            command: vec!["texo-agent".into(), "--stdio".into()],
            cwd: PathBuf::from("/tmp/task"),
            env: vec![],
            login: false,
        };
        let tui_kind = SessionKind::Terminal {
            command: vec!["texo".into(), "claude-tmux-app".into(), "--attach".into(), "p1".into()],
            cwd: PathBuf::from("/tmp/task"),
            env: vec![],
            login: false,
            tmux: false,
        };
        let web_kind = SessionKind::Web {
            url: "https://example.invalid/".into(),
            profile: None,
            on_host: false,
            binding_generation: 0,
            metadata_revision: 0,
        };

        let sessions = vec![
            make("p1", None, agent_kind(), false, 1),
            make("c1", Some("p1"), agent_kind(), false, 2),
            make("g1", Some("c1"), agent_kind(), false, 3),
            make("c2", Some("local/p1"), agent_kind(), false, 4),
            make("archived", Some("p1"), agent_kind(), true, 5),
            make("tui", Some("p1"), tui_kind, false, 6),
            make("doc", Some("p1"), web_kind, false, 7),
            make("cyc-a", Some("cyc-b"), agent_kind(), false, 8),
            make("cyc-b", Some("cyc-a"), agent_kind(), false, 9),
        ];

        let descendants =
            archivable_descendants_bottom_up(&SessionId::from_raw("p1"), "local", &sessions);
        let ids: Vec<&str> = descendants.iter().map(|s| s.as_str()).collect();
        assert_eq!(ids, vec!["g1", "c1", "c2"]);

        let cyclic =
            archivable_descendants_bottom_up(&SessionId::from_raw("cyc-a"), "local", &sessions);
        let cyclic_ids: Vec<&str> = cyclic.iter().map(|s| s.as_str()).collect();
        assert_eq!(cyclic_ids, vec!["cyc-b"]);
    }
}
