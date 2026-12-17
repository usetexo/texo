//! Public management commands. Broker owns execution/title; the account replica
//! host owns layout. No business files are read or written by this module.
use anyhow::{Context, Result, bail, ensure};
use clap::{Args, Subcommand, ValueEnum};
use texo_layout::layout::{LayoutOp, SessionManagement};
use texo_proto::{
    Session,
    broker::{Request, Response},
};
use serde_json::{Value, json};

#[derive(Subcommand)]
pub enum WorkspaceAction {
    /// List all workspaces using exact IDs rather than guessing from names or paths
    Ls {
        #[arg(long)]
        json: bool,
    },
    /// Show the local UI default workspace; individual windows may pin another workspace, independently of the calling session
    Current {
        #[arg(long)]
        json: bool,
    },
    /// Query a session's workspace; use TEXO_SESSION when ID is omitted, or fail if unset
    Of {
        id: Option<String>,
        #[arg(long)]
        json: bool,
    },
}

#[derive(Subcommand)]
pub enum FolderAction {
    /// List the complete folder tree; null parent_id indicates a root folder
    Ls {
        /// Exact workspace ID; must be specified explicitly
        #[arg(long)]
        workspace: String,
        #[arg(long)]
        json: bool,
    },
}

#[derive(Subcommand)]
pub enum SessionAction {
    /// Inspect or refresh resource pools and routing records; existing sessions and creation behavior are unchanged
    #[command(args_conflicts_with_subcommands = true)]
    Resources {
        /// Output the registered resource snapshot as JSON (same as resources list)
        #[arg(long)] json: bool,
        #[command(subcommand)] action: Option<crate::agent_router::ResourceAction>,
    },
    /// Track subtasks persistently, view notifications, and pause or resume automatic continuation
    Supervision { #[command(subcommand)] action: crate::session_tasks::Supervision },
    /// Preview and manage session process cleanup, managed paths, native sandboxes, and same-volume trash
    Cleanup { #[command(subcommand)] action: crate::cleanup::CleanupAction },
    /// List a parent session's direct children without depending on the desktop layout host
    Children { id: Option<String> },
    /// Create an independent task, optionally linked to a parent, select a model, and reliably deliver its first task; output JSON
    Spawn(crate::session_tasks::Spawn),
    /// Read Codex effective settings, next-turn selection, and model catalog; output JSON
    Model { #[command(subcommand)] action: crate::session_tasks::ModelAction },
    /// Show or switch one session's permission mode without changing the Agent's remembered default; output JSON
    Permission { #[command(subcommand)] action: crate::session_tasks::PermissionAction },
    /// Reliably deliver or continue a task without replaying duplicate requests; output JSON
    Send(crate::session_tasks::Send),
    /// Read task acceptance receipts, actual results, and pending requests; output JSON
    Read(crate::session_tasks::Read),
    /// Wait for task results within a time limit without cancelling or resending; output JSON
    Wait(crate::session_tasks::Wait),
    /// Call a child session and wait for a typed return value; usable as a shell condition by default
    Call(crate::session_tasks::Call),
    /// Wait for a request and read its script return value; resume querying the original request after a timeout
    Result(crate::session_result::Args),
    /// Query sessions, placement, and manual marks, including archived sessions
    Ls {
        #[arg(long)]
        workspace: Option<String>,
        /// Only direct members of this folder; requires --workspace
        #[arg(long, requires = "workspace")]
        folder: Option<String>,
        #[arg(long)]
        json: bool,
    },
    /// Query one session; use TEXO_SESSION when ID is omitted
    Show {
        id: Option<String>,
        #[arg(long)]
        json: bool,
    },
    /// Move atomically to a workspace or folder; --workspace alone selects that workspace's root
    Move {
        id: String,
        /// Exact target workspace ID; retain current placement when omitted
        #[arg(long)]
        workspace: Option<String>,
        #[arg(long, conflicts_with = "root")]
        folder: Option<String>,
        /// Move from a folder to the workspace root
        #[arg(long)]
        root: bool,
        #[arg(long)]
        json: bool,
    },
    /// Set a manual title; --auto restores automatic titles through the broker
    Rename {
        id: String,
        #[arg(required_unless_present = "auto", conflicts_with = "auto")]
        title: Option<String>,
        #[arg(long)]
        auto: bool,
        #[arg(long)]
        json: bool,
    },
    /// Update manual tags, priority, and item status together; omitted fields retain their values
    Set {
        id: String,
        #[command(flatten)]
        marks: Marks,
        #[arg(long)]
        json: bool,
    },
}

#[derive(Args)]
pub struct Marks {
    /// Replace the entire tag set using repeated --tag options; tags are deduplicated
    #[arg(long = "tag", conflicts_with = "clear_tags")]
    tags: Vec<String>,
    #[arg(long)]
    clear_tags: bool,
    /// Manual priority; none clears it, normal corresponds to medium in the UI
    #[arg(long, value_enum)]
    priority: Option<Priority>,
    /// Item status, independent of the Agent's reported runtime state; none clears it
    #[arg(long, value_enum)]
    status: Option<ItemStatus>,
}

#[derive(Clone, Copy, ValueEnum)]
enum Priority {
    None,
    Low,
    Normal,
    High,
}
impl Priority {
    fn value(self) -> i64 {
        match self {
            Self::None => 0,
            Self::Low => 1,
            Self::Normal => 2,
            Self::High => 3,
        }
    }
}
#[derive(Clone, Copy, ValueEnum)]
enum ItemStatus {
    None,
    Todo,
    Doing,
    Waiting,
    Done,
}
impl ItemStatus {
    fn value(self) -> &'static str {
        match self {
            Self::None => "",
            Self::Todo => "todo",
            Self::Doing => "doing",
            Self::Waiting => "waiting",
            Self::Done => "done",
        }
    }
}
impl Marks {
    fn action(self) -> Result<SessionManagement> {
        ensure!(
            self.clear_tags
                || !self.tags.is_empty()
                || self.priority.is_some()
                || self.status.is_some(),
            "No fields to modify; use --tag, --clear-tags, --priority, or --status"
        );
        ensure!(
            self.tags.iter().all(|t| !t.trim().is_empty()),
            "Tags cannot be empty or whitespace only"
        );
        Ok(SessionManagement::Set {
            tags: (self.clear_tags || !self.tags.is_empty()).then_some(self.tags),
            priority: self.priority.map(Priority::value),
            status: self.status.map(|s| s.value().to_string()),
        })
    }
}

fn local(at: Option<&str>) -> Result<()> {
    ensure!(
        at.is_none(),
        "Workspace, folder, and session placement/tag queries run on the local account replica host and cannot use --remote; use session rename for remote titles"
    );
    Ok(())
}
fn snapshot(at: Option<&str>) -> Result<Value> {
    local(at)?;
    let state = crate::layout_ops::query()?;
    ensure!(
        state["list"].is_array(),
        "Core workspace snapshot is missing list; compatibility file fallback was not used"
    );
    Ok(state)
}
fn workspaces(state: &Value) -> impl Iterator<Item = &Value> {
    state["list"].as_array().into_iter().flatten()
}
fn find_workspace<'a>(state: &'a Value, id: &str) -> Result<&'a Value> {
    ensure!(!id.is_empty(), "Workspace ID cannot be empty");
    workspaces(state)
        .find(|w| w["id"] == id)
        .with_context(|| format!("No workspace with ID {id:?}; use workspace ls to find the exact ID"))
}
fn summary(w: &Value) -> Value {
    json!({"id": w["id"], "name": w["name"], "cwd": w["cwd"], "member_count": w["members"].as_array().map_or(0, Vec::len)})
}
fn owner<'a>(state: &'a Value, id: &str) -> Result<Option<&'a Value>> {
    let owners: Vec<_> = workspaces(state)
        .filter(|w| {
            w["members"]
                .as_array()
                .is_some_and(|m| m.contains(&json!(id)))
        })
        .collect();
    ensure!(owners.len() <= 1, "Session {id} has ambiguous placement; check sync status");
    Ok(owners.first().copied())
}
fn folder_rows(w: &Value) -> Result<Vec<Value>> {
    let folders = w["layout"]["folders"]
        .as_array()
        .cloned()
        .unwrap_or_default();
    let mut result = Vec::new();
    for f in &folders {
        let id = f["id"].as_str().context("Folder ID missing")?;
        let mut path = Vec::new();
        let mut path_ids = Vec::new();
        let mut seen = std::collections::BTreeSet::new();
        let mut current = Some(id);
        while let Some(id) = current {
            ensure!(seen.insert(id), "Cycle in folder structure: {id}");
            let node = folders
                .iter()
                .find(|f| f["id"] == id)
                .with_context(|| format!("Parent folder {id} does not exist; check sync status"))?;
            path.push(node["name"].as_str().unwrap_or(id));
            path_ids.push(id);
            current = node["parent"].as_str().filter(|s| !s.is_empty());
        }
        path.reverse();
        path_ids.reverse();
        result.push(json!({"id":id, "name":f["name"], "parent_id":f["parent"].as_str().filter(|s| !s.is_empty()),
            "path":path.join("/"), "path_names":path, "path_ids":path_ids, "depth":path.len()-1, "order":f["order"], "cwd":f["cwd"]}));
    }
    Ok(result)
}
fn find_folder(w: &Value, id: &str) -> Result<Value> {
    folder_rows(w)?
        .into_iter()
        .find(|f| f["id"] == id)
        .with_context(|| format!("No folder with ID {id:?} in the target workspace; use folder ls to find the exact ID"))
}
fn caller(id: Option<String>) -> Result<String> {
    id.or_else(|| std::env::var("TEXO_SESSION").ok())
        .filter(|id| !id.trim().is_empty())
        .context("TEXO_SESSION is not set; specify a session ID explicitly. The current UI workspace cannot determine the calling session's placement")
}
async fn sessions(at: Option<&str>) -> Result<Vec<Session>> {
    let mut client = crate::broker(at).await?;
    let Response::Sessions { sessions } = client
        .request(Request::ListSessions {
            include_archived: true,
        })
        .await?
    else {
        bail!("broker returned an unexpected response")
    };
    Ok(sessions)
}
fn resolve<'a>(sessions: &'a [Session], prefix: &str) -> Result<&'a Session> {
    ensure!(!prefix.trim().is_empty(), "Session ID cannot be empty");
    match texo_proto::broker::resolve_prefix(sessions, prefix) {
        texo_proto::broker::Resolved::One(s) => Ok(s),
        texo_proto::broker::Resolved::None => bail!("No session ID starts with {prefix:?}"),
        texo_proto::broker::Resolved::Ambiguous(hits) => bail!(
            "Session ID {prefix:?} is ambiguous: {}",
            hits.iter()
                .map(|s| s.id.as_str())
                .collect::<Vec<_>>()
                .join(" ")
        ),
    }
}
fn row(state: &Value, session: &Session) -> Result<Value> {
    let id = session.id.as_str();
    let w = owner(state, id)?;
    let mut out = serde_json::to_value(session)?;
    out["workspace_id"] = w.map_or(Value::Null, |w| w["id"].clone());
    out["workspace_name"] = w.map_or(Value::Null, |w| w["name"].clone());
    let folder_id = w.and_then(|w| w["layout"]["placement"][id].as_str());
    out["folder_id"] = json!(folder_id);
    out["folder_path"] = match (w, folder_id) {
        (Some(w), Some(id)) => find_folder(w, id)?["path"].clone(),
        _ => Value::Null,
    };
    let mut tags: Vec<_> = w
        .and_then(|w| w["layout"]["tags"][id].as_array())
        .into_iter()
        .flatten()
        .filter_map(Value::as_str)
        .collect();
    tags.sort();
    tags.dedup();
    out["tags"] = json!(tags);
    let priority = w
        .and_then(|w| w["layout"]["priority"][id].as_i64())
        .unwrap_or(0);
    out["priority_value"] = json!(priority);
    out["priority"] = json!(match priority {
        0 => "none",
        1 => "low",
        2 => "normal",
        3 => "high",
        _ => "unknown",
    });
    out["item_status"] = w.map_or(Value::Null, |w| w["layout"]["status"][id].clone());
    Ok(out)
}
fn emit(value: &Value, json_output: bool) -> Result<()> {
    if json_output {
        println!("{}", serde_json::to_string(value)?);
    } else if let Some(rows) = value["sessions"].as_array() {
        if rows.is_empty() && let Some(name) = value["machine"].as_str() {
            let label = value["display_name"].as_str().unwrap_or(name);
            println!("No matching session on {}", texo_proto::remote::machine_caption(name, label));
        }
        for row in rows {
            print_session(row);
        }
    } else if value["session"].is_object() {
        print_session(&value["session"]);
    } else if let Some(ws) = value["workspaces"].as_array() {
        for w in ws {
            println!(
                "{}  {}{}",
                w["id"].as_str().unwrap_or(""),
                w["name"].as_str().unwrap_or(""),
                if w["id"] == value["ui_current_workspace_id"] {
                    "  [UI default]"
                } else {
                    ""
                }
            );
        }
    } else if let Some(folders) = value["folders"].as_array() {
        for f in folders {
            println!(
                "{}  {}  parent={}",
                f["id"].as_str().unwrap_or(""),
                f["path"].as_str().unwrap_or(""),
                f["parent_id"].as_str().unwrap_or("-")
            );
        }
    } else if value["workspace"].is_object() {
        println!(
            "{}  {}",
            value["workspace"]["id"].as_str().unwrap_or(""),
            value["workspace"]["name"].as_str().unwrap_or("")
        );
    } else {
        println!("No workspace placement");
    }
    Ok(())
}
fn print_session(row: &Value) {
    let machine = row["machine"].as_str().map(|name| {
        let label = row["display_name"].as_str().unwrap_or(name);
        format!("  machine={}", texo_proto::remote::machine_caption(name, label))
    }).unwrap_or_default();
    if row["layout_available"] == false {
        println!("{}  {}{}", row["id"].as_str().unwrap_or(""), row["title"].as_str().unwrap_or(""), machine);
        return;
    }
    println!(
        "{}  {}  workspace={}  folder={}  priority={}  status={}  tags={}{}",
        row["id"].as_str().unwrap_or(""),
        row["title"].as_str().unwrap_or(""),
        row["workspace_id"].as_str().unwrap_or("-"),
        row["folder_path"].as_str().unwrap_or("-"),
        row["priority"].as_str().unwrap_or("-"),
        row["item_status"].as_str().unwrap_or("-"),
        row["tags"], machine
    );
}

/// Called only for implicit creation inheritance. Never fall back to UI selection
/// when the calling session is known but has no confirmed owner.
pub fn creation_placement(id: &str) -> Result<(String, Option<String>)> {
    let state = snapshot(None)?;
    let w = owner(&state, id)?
        .context("Calling session has no confirmed workspace placement; specify --workspace explicitly. No creation request was sent")?;
    let workspace = w["id"].as_str().context("Workspace ID missing")?.to_string();
    let folder = w["layout"]["placement"][id].as_str().map(str::to_string);
    if let Some(id) = &folder {
        find_folder(w, id)?;
    }
    Ok((workspace, folder))
}

pub async fn workspace(at: Option<&str>, action: WorkspaceAction) -> Result<()> {
    let state = snapshot(at)?;
    match action {
        WorkspaceAction::Ls { json } => emit(
            &json!({"version":1,"ui_current_workspace_id":state["currentID"],"workspaces":workspaces(&state).map(summary).collect::<Vec<_>>()}),
            json,
        ),
        WorkspaceAction::Current { json } => {
            let w = find_workspace(
                &state,
                state["currentID"]
                    .as_str()
                    .context("Core has no default UI workspace")?,
            )?;
            emit(
                &json!({"version":1,"source":"ui_selection","workspace":summary(w)}),
                json,
            )
        }
        WorkspaceAction::Of { id, json } => {
            let id = caller(id)?;
            let all = sessions(at).await?;
            let s = resolve(&all, &id)?;
            let w = owner(&state, s.id.as_str())?;
            emit(
                &json!({"version":1,"source":"session_owner","session_id":s.id,"workspace":w.map(summary),
                "folder_id":w.map_or(Value::Null, |w| w["layout"]["placement"][s.id.as_str()].clone())}),
                json,
            )
        }
    }
}
pub fn folder(at: Option<&str>, action: FolderAction) -> Result<()> {
    let state = snapshot(at)?;
    match action {
        FolderAction::Ls { workspace, json } => {
            let w = find_workspace(&state, &workspace)?;
            emit(
                &json!({"version":1,"workspace_id":workspace,"folders":folder_rows(w)?}),
                json,
            )
        }
    }
}
// Layout ownership is local to its account replica. A remote query returns the selected
// broker's sessions and marks layout data unavailable instead of borrowing local ownership.
fn query_row(
    layout: Option<&Value>,
    session: &Session,
    machine: &crate::machine_names::MachineName,
) -> Result<Value> {
    let mut value = match layout {
        Some(state) => row(state, session)?,
        None => serde_json::to_value(session)?,
    };
    value["machine"] = json!(machine.machine);
    value["display_name"] = json!(machine.display_name);
    value["layout_available"] = json!(layout.is_some());
    Ok(value)
}

pub async fn list(
    at: Option<&str>,
    workspace: Option<&str>,
    folder: Option<&str>,
    json: bool,
) -> Result<()> {
    let machine = crate::machine_names::MachineName::selected(at);
    if workspace.is_some() || folder.is_some() {
        local(at)?;
    }
    let state = at.is_none().then(|| snapshot(None)).transpose()?;
    if let (Some(layout), Some(id)) = (&state, workspace) {
        let w = find_workspace(layout, id)?;
        if let Some(folder) = folder {
            find_folder(w, folder)?;
        }
    }
    let all = sessions(at).await?;
    let mut rows = Vec::new();
    for s in &all {
        let row = query_row(state.as_ref(), s, &machine)?;
        if workspace.is_some_and(|id| row["workspace_id"] != id)
            || folder.is_some_and(|id| row["folder_id"] != id)
        {
            continue;
        }
        rows.push(row);
    }
    emit(
        &json!({"version":1,"machine":machine.machine,"display_name":machine.display_name,
            "ui_current_workspace_id":state.as_ref().and_then(|s|s.get("currentID")),"sessions":rows}),
        json,
    )
}
pub async fn session(at: Option<&str>, action: SessionAction) -> Result<()> {
    match action {
        SessionAction::Resources { action, json } => crate::agent_router::run(at, action, json).await,
        SessionAction::Supervision { action } => crate::session_tasks::supervision(at, action).await,
        SessionAction::Cleanup { action } => crate::cleanup::run(at, action).await,
        SessionAction::Children { id } => crate::session_tasks::children(at, id).await,
        SessionAction::Spawn(args) => crate::session_tasks::spawn(at, args).await,
        SessionAction::Model { action } => crate::session_tasks::model(at, action).await,
        SessionAction::Permission { action } => crate::session_tasks::permission(at, action).await,
        SessionAction::Send(args) => crate::session_tasks::send(at, args).await,
        SessionAction::Read(args) => crate::session_tasks::read(at, args).await,
        SessionAction::Call(args) => crate::session_tasks::call(at, args).await,
        SessionAction::Result(args) => crate::session_result::run(at, args).await,
        SessionAction::Wait(args) => crate::session_tasks::wait(at, args).await,
        SessionAction::Ls {
            workspace,
            folder,
            json,
        } => list(at, workspace.as_deref(), folder.as_deref(), json).await,
        SessionAction::Rename {
            id,
            title,
            auto: _,
            json,
        } => {
            if let Some(title) = &title {
                ensure!(
                    !title.trim().is_empty(),
                    "Title cannot be empty; use --auto to restore automatic titles"
                );
            }
            let mut client = crate::broker(at).await?;
            let id = crate::resolve(&mut client, &id).await?;
            client
                .request(Request::RenameSession {
                    session: id.clone(),
                    title: title.clone(),
                })
                .await?;
            let Response::Sessions { sessions } = client
                .request(Request::ListSessions {
                    include_archived: true,
                })
                .await?
            else {
                bail!("Title change confirmed, but broker did not return query results; query the session again")
            };
            let s = resolve(&sessions, id.as_str())?;
            emit(
                &json!({"version":1,"session":s,"title_mode":if title.is_some(){"manual"}else{"auto"}}),
                json,
            )
        }
        SessionAction::Show { id, json } => {
            let id = caller(id)?;
            let machine = crate::machine_names::MachineName::selected(at);
            let state = at.is_none().then(|| snapshot(None)).transpose()?;
            let all = sessions(at).await?;
            emit(
                &json!({"version":1,"session":query_row(state.as_ref(), resolve(&all, &id)?, &machine)?}),
                json,
            )
        }
        SessionAction::Move {
            id,
            workspace,
            folder,
            root,
            json,
        } => {
            ensure!(
                workspace.is_some() || folder.is_some() || root,
                "Specify --workspace, --folder, or --root"
            );
            let state = snapshot(at)?;
            let all = sessions(at).await?;
            let s = resolve(&all, &id)?;
            let owner = owner(&state, s.id.as_str())?
                .and_then(|w| w["id"].as_str())
                .map(str::to_string);
            let target = workspace
                .or_else(|| owner.clone())
                .context("Session has no workspace placement; specify --workspace explicitly")?;
            let w = find_workspace(&state, &target)?;
            if let Some(id) = &folder {
                find_folder(w, id)?;
            }
            manage(
                s,
                owner,
                SessionManagement::Move {
                    workspace: target,
                    folder,
                },
                json,
            )
        }
        SessionAction::Set { id, marks, json } => {
            let action = marks.action()?;
            let state = snapshot(at)?;
            let all = sessions(at).await?;
            let s = resolve(&all, &id)?;
            let owner = owner(&state, s.id.as_str())?
                .and_then(|w| w["id"].as_str())
                .map(str::to_string);
            manage(s, owner, action, json)
        }
    }
}
fn manage(
    s: &Session,
    expected_workspace: Option<String>,
    action: SessionManagement,
    json: bool,
) -> Result<()> {
    ensure!(
        !s.archived,
        "Archived sessions are not in the active layout; unarchive first, then query again"
    );
    let state = crate::layout_ops::apply(LayoutOp::ManageSession {
        session: s.id.to_string(),
        expected_workspace,
        action,
    })?;
    emit(
        &json!({"version":1,"session":row(&state, s)?,"saved_locally":true,"sync":"managed_by_account_host"}),
        json,
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    fn state() -> Value {
        json!({"currentID":"ui","list":[{"id":"ui","name":"UI","members":[]},{"id":"pm","name":"PM","members":["abc"],"layout":{"folders":[{"id":"parent","name":"资料"},{"id":"work","name":"workspace"},{"id":"child","name":"同名","parent":"parent"}],"placement":{"abc":"work"},"tags":{"abc":["b","a","b"]},"priority":{"abc":3},"status":{"abc":"doing"}}}]})
    }
    fn s(id: &str) -> Session {
        serde_json::from_value(json!({"id":id,"title":"t","created_at":1,"state":"idle","liveness":"restorable","kind":"terminal","command":[],"cwd":"/tmp"})).unwrap()
    }
    #[test]
    fn owner_and_ui_selection_are_independent_and_unowned_is_explicit() {
        let state = state();
        assert_eq!(owner(&state, "abc").unwrap().unwrap()["id"], "pm");
        assert_eq!(state["currentID"], "ui");
        let result = row(&state, &s("abc")).unwrap();
        assert_eq!(result["folder_id"], "work");
        assert_eq!(result["tags"], json!(["a", "b"]));
        assert_eq!(result["priority"], "high");
        assert_eq!(result["item_status"], "doing");
        assert!(row(&state, &s("none")).unwrap()["workspace_id"].is_null());
    }
    #[test]
    fn exact_ids_and_invalid_folder_structures_fail_closed() {
        let mut state = state();
        assert!(find_workspace(&state, "PM").is_err());
        let w = find_workspace(&state, "pm").unwrap();
        assert_eq!(find_folder(w, "child").unwrap()["path"], "资料/同名");
        assert!(find_folder(w, "workspace").is_err());
        state["list"][1]["layout"]["folders"][0]["parent"] = json!("child");
        assert!(folder_rows(&state["list"][1]).is_err());
        state["list"][0]["members"] = json!(["abc"]);
        assert!(owner(&state, "abc").is_err());
    }
    #[test]
    fn prefixes_reject_ambiguity_and_empty_input() {
        let all = vec![s("abc"), s("abd")];
        assert!(resolve(&all, "ab").is_err());
        assert!(resolve(&all, "").is_err());
        assert_eq!(resolve(&all, "abc").unwrap().id.as_str(), "abc");
    }
}
