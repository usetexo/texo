//!
//!
//!
//!

use std::io::{Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use anyhow::{Context, Result, bail};
use clap::Subcommand;
use texo_proto::SessionKind;
use texo_proto::broker::{Request, Response};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

// The Web transports share this adapter; the CLI remains the storage authority.
#[path = "schedule_api.rs"]
pub mod api;
#[path = "schedule_loop.rs"]
mod loops;
use loops::{LoopConfig, LoopInput, LoopState, SessionMode};

const MIN_INTERVAL_SECONDS: u64 = 60;
const MAX_RUNS_PER_TICK: usize = 8;
const LOCK_STALE: Duration = Duration::from_secs(30 * 60);
const TAIL_BYTES: u64 = 256 * 1024;

#[derive(Subcommand)]
pub enum Action {
    /// List the four editable Loop starters
    Templates { #[arg(long)] json: bool },
    /// Read or set a Loop state and short summary
    State { id: String, #[arg(long, value_enum)] state: Option<LoopState>, #[arg(long)] summary: Option<String>, #[arg(long)] json: bool },
    /// List scheduled tasks
    Ls {
        /// Output JSON for scripts and the app
        #[arg(long)]
        json: bool,
    },
    /// Create a scheduled task
    Add {
        #[command(flatten)]
        input: TaskInput,
        #[arg(long)]
        disabled: bool,
        #[arg(long)]
        json: bool,
    },
    /// Update a schedule while preserving its ID, enabled state and run history; preserve the next run time when timing rules are unchanged
    Update {
        id: String,
        #[command(flatten)]
        input: TaskInput,
        #[arg(long)]
        json: bool,
    },
    /// Delete a scheduled task; its sessions remain in the sidebar
    Rm {
        id: String,
        #[arg(long)]
        json: bool,
    },
    /// Enable a task and recalculate its next run time
    Enable {
        id: String,
        #[arg(long)]
        json: bool,
    },
    /// Disable a task; preserve its schedule and existing sessions
    Disable {
        id: String,
        #[arg(long)]
        json: bool,
    },
    /// Run once immediately without changing the next scheduled run
    Run {
        id: String,
        #[arg(long)]
        json: bool,
    },
    /// Show replies from the most recent run
    Logs {
        id: String,
        /// Number of recent replies to show
        #[arg(long, default_value_t = 20)]
        lines: usize,
    },
    /// Run due tasks; the system timer invokes this every 60 seconds
    #[command(hide = true)]
    Tick {
        #[arg(long)]
        json: bool,
    },
    /// Manage the operating system's user timer; wakeups continue when the app is closed
    Agent {
        #[command(subcommand)]
        action: AgentAction,
    },
}

#[derive(clap::Args)]
pub struct TaskInput {
    #[arg(long, allow_hyphen_values = true)]
    title: Option<String>,
    /// Task for the agent to perform at the scheduled time
    #[arg(long, allow_hyphen_values = true)]
    prompt: Option<String>,
    #[arg(long)]
    template: Option<String>,
    #[command(flatten)]
    loop_input: LoopInput,
    /// Working directory; defaults to the current directory
    #[arg(long)]
    cwd: Option<PathBuf>,
    /// Run at a fixed interval (e.g. `30m`, `2h`, `90s`)
    #[arg(long)]
    every: Option<String>,
    /// Run daily at a local time (e.g. `09:00`, `21:30`)
    #[arg(long)]
    daily: Option<String>,
    /// Run once at a local date and time (`2026-11-04 09:00` or `2026-11-04T09:00`)
    #[arg(long)]
    once: Option<String>,
    /// Permission mode: read-only (default) / default / accept-edits / auto / plan. Applies only to the built-in texo-agent; use `--agent-arg` for other agents' native approval options
    #[arg(long, default_value = "read-only")]
    permission: String,
    /// Agent to run (default: texo-agent). Supported: texo-agent / claude / codex / opencode / claude-app / claude-tmux-app / codex-app / opencode-app / deepseek-app / kimi-app / grok-app / minimax-app / minimax-tui
    #[arg(long)]
    agent: Option<String>,
    /// Append an agent-native argument; repeat as needed. For example: `--agent claude --agent-arg --permission-mode --agent-arg acceptEdits`
    #[arg(long = "agent-arg", allow_hyphen_values = true)]
    agent_args: Vec<String>,
    /// Workspace for scheduled sessions, by ID or name; defaults to currentID in `~/.texo/workspaces.json`
    #[arg(long, conflicts_with = "no_workspace")]
    workspace: Option<String>,
    /// Do not save a workspace; use the current workspace at execution time (legacy behavior)
    #[arg(long)]
    no_workspace: bool,
}

#[derive(Subcommand)]
pub enum AgentAction {
    /// Install and start the system timer
    Install,
    /// Show system timer status
    Status {
        #[arg(long)]
        json: bool,
    },
    /// Uninstall the system timer; preserve task records and existing sessions
    Uninstall,
}

pub use texo_proto::schedule::schedule::{Spec, fmt_local};
use texo_proto::schedule::schedule::mktime_local;
#[cfg(test)] use texo_proto::schedule::schedule::{local_tm,next_daily_after};
///
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum Agent {
    TexoAgent,
    Tui { program: String },
    Panel { subcommand: String },
}

impl Default for Agent {
    fn default() -> Self {
        Self::TexoAgent
    }
}

impl Agent {
    const PANELS: [&'static str; 9] = [
        "claude-app",
        "claude-tmux-app",
        "codex-app",
        "opencode-app",
        "deepseek-app",
        "kimi-app",
        "minimax-app",
        "grok-app",
        "antigravity-app",
    ];

    pub fn named(raw: &str) -> Result<Self> {
        let name = raw.trim();
        Ok(match name {
            "" | "texo-agent" => Self::TexoAgent,
            "claude" | "codex" | "opencode" | "agy" | "texo-agent-tui" | "kimi-tui" | "deepseek-tui" | "grok-tui" | "minimax-tui" => Self::Tui {
                program: name.into(),
            },
            panel if Self::PANELS.contains(&panel) => Self::Panel {
                subcommand: name.into(),
            },
            other => bail!("Unknown --agent {other}; available: {}", Self::names().join(" / ")),
        })
    }

    pub fn names() -> Vec<&'static str> {
        let mut names = vec!["texo-agent", "claude", "codex", "opencode", "agy", "texo-agent-tui", "kimi-tui", "deepseek-tui", "grok-tui", "minimax-tui"];
        names.extend(Self::PANELS);
        names
    }

    pub fn name(&self) -> &str {
        match self {
            Self::TexoAgent => "texo-agent",
            Self::Tui { program } => program,
            Self::Panel { subcommand } => subcommand,
        }
    }

    pub fn takes_permission(&self) -> bool {
        matches!(self, Self::TexoAgent)
    }

    fn flags_prompt(&self) -> bool {
        matches!(self, Self::TexoAgent)
            || matches!(self, Self::Tui { program } if matches!(program.as_str(), "opencode" | "texo-agent-tui"))
    }

    fn is_default(agent: &Self) -> bool {
        matches!(agent, Self::TexoAgent)
    }

    fn describe(&self) -> String {
        match self {
            Self::TexoAgent => "texo-agent".into(),
            Self::Tui { program } => format!("{program} (terminal)"),
            Self::Panel { subcommand } => subcommand.clone(),
        }
    }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Task {
    #[serde(flatten)]
    pub loop_config: LoopConfig,
    pub id: String,
    pub title: String,
    pub prompt: String,
    pub cwd: PathBuf,
    pub permission: String,
    #[serde(default, skip_serializing_if = "Agent::is_default")]
    pub agent: Agent,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub agent_args: Vec<String>,
    pub spec: Spec,
    #[serde(default = "yes")]
    pub enabled: bool,
    pub created_at_ms: u64,
    pub next_run_at_ms: u64,
    #[serde(default)]
    pub runs: u64,
    #[serde(default)]
    pub last: Option<Run>,
    ///
    ///
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub workspace: Option<String>,
}

fn yes() -> bool {
    true
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Run {
    pub at_ms: u64,
    #[serde(default)]
    pub session: Option<String>,
    /// `started` / `error`
    pub status: String,
    #[serde(default)]
    pub late_ms: u64,
    #[serde(default)]
    pub error: Option<String>,
}

#[derive(Default)]
struct Store {
    tasks: Vec<Task>,
    retained: Vec<Value>,
    originals: std::collections::BTreeMap<String,(Value,Value)>,
}

pub fn store_path(root: &Path) -> PathBuf {
    root.join("schedules.json")
}

fn lock_path(root: &Path) -> PathBuf {
    root.join("run").join("schedule.lock")
}

impl Store {
    fn database(path: &Path) -> Result<texo_storage::Store> { texo_proto::schedule::storage::database(path) }
    fn load(path: &Path) -> Result<Self> {
        let db = Self::database(path)?;
        let mut store = Self::default();
        for (id, bytes) in texo_storage::rows(db.connection(), "tasks")? {
            let value: Value = serde_json::from_slice(&bytes)?;
            match serde_json::from_value::<Task>(value.clone()) {
                Ok(task) => {
                    store
                        .originals
                        .insert(id, (value, serde_json::to_value(&task)?));
                    store.tasks.push(task);
                }
                Err(_) => store.retained.push(value),
            }
        }
        Ok(store)
    }

    fn save(&self, path: &Path) -> Result<()> {
        let mut db = Self::database(path)?;
        db.transaction(|tx| {
            let existing = texo_storage::rows(tx, "tasks")?;
            let mut keys = std::collections::BTreeSet::new();
            for (index, task) in self.tasks.iter().enumerate() {
                let known = serde_json::to_value(task)?;
                let raw = match self.originals.get(&task.id) {
                    Some((raw, old)) => texo_storage::preserve_fields(raw, old, &known),
                    None => known,
                };
                anyhow::ensure!(keys.insert(task.id.clone()), "duplicate task ID");
                texo_storage::put(
                    tx,
                    "tasks",
                    &task.id,
                    &serde_json::to_vec(&raw)?,
                    index as i64,
                )?;
            }
            for (index, raw) in self.retained.iter().enumerate() {
                let id = raw
                    .get("id")
                    .and_then(Value::as_str)
                    .map(str::to_owned)
                    .unwrap_or_else(|| format!("#retained:{index}"));
                anyhow::ensure!(keys.insert(id.clone()), "duplicate retained task ID");
                texo_storage::put(
                    tx,
                    "tasks",
                    &id,
                    &serde_json::to_vec(raw)?,
                    (self.tasks.len() + index) as i64,
                )?;
            }
            for (id, _) in existing {
                if !keys.contains(&id) {
                    texo_storage::remove(tx, "tasks", &id)?;
                }
            }
            Ok(())
        })
    }
    fn get(&self, id: &str) -> Result<&Task> {
        self.tasks
            .iter()
            .find(|task| task.id == id)
            .with_context(|| format!("Scheduled task {id} not found"))
    }
}

/// Serialize short read/modify/write transactions; never hold this lock while starting an agent.
fn edit_store<T>(root: &Path, edit: impl FnOnce(&mut Store) -> Result<T>) -> Result<T> {
    use std::os::fd::AsRawFd;
    use std::os::unix::fs::OpenOptionsExt;
    let directory = root.join("run");
    std::fs::create_dir_all(&directory)?;
    let file = std::fs::OpenOptions::new()
        .create(true)
        .truncate(false)
        .read(true)
        .write(true)
        .mode(0o600)
        .open(directory.join("schedule-store.lock"))?;
    if unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX) } != 0 {
        return Err(std::io::Error::last_os_error().into());
    }
    let path = store_path(root);
    let mut store = Store::load(&path)?;
    let result = edit(&mut store)?;
    store.save(&path)?;
    Ok(result)
}

pub fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

pub(crate) fn parse_interval(text: &str) -> Result<u64> {
    let text = text.trim();
    let (digits, unit) = match text.find(|c: char| !c.is_ascii_digit()) {
        Some(at) => text.split_at(at),
        None => (text, ""),
    };
    let value: u64 = digits
        .parse()
        .with_context(|| format!("{text} is not a duration (expected e.g. 30m, 2h, 90s)"))?;
    let multiplier = match unit {
        "" | "s" | "sec" | "秒" => 1,
        "m" | "min" | "分" | "分钟" => 60,
        "h" | "hour" | "小时" => 3600,
        "d" | "day" | "天" => 86400,
        other => bail!("Unknown time unit {other} (use s/m/h/d)"),
    };
    value
        .checked_mul(multiplier)
        .filter(|seconds| *seconds > 0)
        .context("Duration must be greater than 0")
}

/// `09:30` → `(9, 30)`.
pub(crate) fn parse_daily(text: &str) -> Result<(u32, u32)> {
    let (hour, minute) = text
        .split_once(':')
        .with_context(|| format!("{text} is not a time (expected e.g. 09:00)"))?;
    let hour: u32 = hour.trim().parse().context("Hour is not a number")?;
    let minute: u32 = minute.trim().parse().context("Minute is not a number")?;
    if hour > 23 || minute > 59 {
        bail!("{text} is not a valid time");
    }
    Ok((hour, minute))
}

pub(crate) fn parse_once(text: &str) -> Result<u64> {
    let normalized = text.trim().replace('T', " ");
    let (date, clock) = normalized
        .split_once(' ')
        .with_context(|| format!("{text} must use the format `2026-11-04 09:00`"))?;
    let mut parts = date.split('-');
    let (Some(year), Some(month), Some(day), None) =
        (parts.next(), parts.next(), parts.next(), parts.next())
    else {
        bail!("The date in {text} must use the format 2026-11-04");
    };
    let (hour, minute) = parse_daily(clock)?;
    let mut tm: libc::tm = unsafe { std::mem::zeroed() };
    tm.tm_year = year.trim().parse::<i32>().context("Year is not a number")? - 1900;
    tm.tm_mon = month.trim().parse::<i32>().context("Month is not a number")? - 1;
    tm.tm_mday = day.trim().parse::<i32>().context("Day is not a number")?;
    tm.tm_hour = hour as libc::c_int;
    tm.tm_min = minute as libc::c_int;
    mktime_local(&mut tm).with_context(|| format!("{text} is not a valid time"))
}

///
fn read_workspaces(root: &Path) -> Option<(String, Vec<(String, String)>)> {
    let value: Value = crate::workspaces_store::load(root).ok().flatten()?;
    let local = std::fs::read_to_string(root.join("view-state.json")).ok()
        .and_then(|text|serde_json::from_str::<serde_json::Value>(&text).ok());
    let preferred = local.as_ref().and_then(|v|v["layout"]["currentID"].as_str())
        .filter(|id|value["list"].as_array().is_some_and(|list|list.iter().any(|w|w["id"].as_str()==Some(*id))));
    let current = preferred.or_else(||value["currentID"].as_str())?.to_string();
    let list = value["list"]
        .as_array()
        .map(|items| {
            items
                .iter()
                .filter_map(|workspace| {
                    Some((
                        workspace["id"].as_str()?.to_string(),
                        workspace["name"].as_str().unwrap_or_default().to_string(),
                    ))
                })
                .collect()
        })
        .unwrap_or_default();
    Some((current, list))
}

fn current_workspace(root: &Path) -> Option<String> {
    read_workspaces(root).map(|(current, _)| current)
}

fn resolve_workspace(root: &Path, given: &str) -> Result<String> {
    let Some((_, list)) = read_workspaces(root) else {
        bail!(
            "Cannot read {}; use --no-workspace or provide --workspace <id>",
            root.join("workspaces.json").display()
        );
    };
    if list.iter().any(|(id, _)| id == given) {
        return Ok(given.to_string());
    }
    list.iter()
        .find(|(_, name)| name == given)
        .map(|(id, _)| id.clone())
        .with_context(|| format!("Workspace {given} not found"))
}

fn workspace_name(root: &Path, id: &str) -> Option<String> {
    read_workspaces(root)?
        .1
        .into_iter()
        .find(|(workspace, _)| workspace == id)
        .map(|(_, name)| name)
}

fn agent_bin() -> Result<PathBuf> {
    if let Some(path) = std::env::var_os("TEXO_SCHEDULE_AGENT") {
        return Ok(PathBuf::from(path));
    }
    let exe = std::env::current_exe().context("Failed to locate the current executable")?;
    let sibling = exe.with_file_name("texo-agent");
    if sibling.exists() {
        return Ok(sibling);
    }
    if let Some(paths) = std::env::var_os("PATH") {
        for dir in std::env::split_paths(&paths) {
            let candidate = dir.join("texo-agent");
            if candidate.is_file() {
                return Ok(candidate);
            }
        }
    }
    bail!("texo-agent not found: it should be in the same directory as texo")
}

///
fn ctx_path() -> Result<PathBuf> {
    if let Some(path) = std::env::var_os("TEXO_SCHEDULE_CTX") {
        return Ok(PathBuf::from(path));
    }
    std::env::current_exe().context("Failed to locate the current executable")
}

///
fn session_kind(task: &Task) -> Result<SessionKind> {
    let mut argv = match &task.agent {
        Agent::TexoAgent => vec![
            agent_bin()?.to_string_lossy().into_owned(),
            "--stdio".into(),
            "--cwd".into(),
            task.cwd.to_string_lossy().into_owned(),
            "--permission".into(),
            task.permission.clone(),
        ],
        Agent::Tui { program } if program == "texo-agent-tui" => vec![agent_bin()?.display().to_string()],
        Agent::Tui { program } if matches!(program.as_str(), "kimi-tui" | "grok-tui" | "deepseek-tui" | "minimax-tui") =>
            vec![ctx_path()?.display().to_string(), program.clone()],
        Agent::Tui { program } => vec![program.clone()],
        Agent::Panel { subcommand } => {
            vec![ctx_path()?.to_string_lossy().into_owned(), subcommand.clone()]
        }
    };
    if matches!(task.agent.name(), "texo-agent" | "texo-agent-tui") {
        argv.push("--scheduled-input".into());
    }
    argv.extend(task.agent_args.iter().cloned());
    if matches!(&task.agent, Agent::Tui { program } if program == "agy") {
        argv.push("--prompt-interactive".into());
    } else if matches!(task.agent.name(), "kimi-tui" | "deepseek-tui" | "grok-tui" | "minimax-tui" | "minimax-app") {
        argv.push("--".into());
    } else if task.agent.flags_prompt() {
        argv.push("--prompt".into());
    }
    argv.push(if task.loop_config.session_mode == SessionMode::ReuseLoop {
        format!("{}\n\n[texo Loop] This is the first round of a persistent workflow. Each later wake continues this same conversation. Do one bounded round and return. Follow existing scope and permissions. Use `texo schedule state {} --state needs_attention --summary <short summary>` when human input is required. You may update the short summary using `texo schedule state {} --summary <summary>`. Do not install your own polling timer or create another lead session.", task.prompt, task.id, task.id)
    } else { task.prompt.clone() });
    let mut env: Vec<(String, String)> = task
        .workspace
        .as_ref()
        .map(|workspace| vec![("TEXO_WORKSPACE".to_string(), workspace.clone())])
        .unwrap_or_default();
    if task.loop_config.session_mode == SessionMode::ReuseLoop {
        env.push(("TEXO_LOOP_MAX_ACTIVE_CHILDREN".into(), task.loop_config.max_active_children.to_string()));
        env.push(("TEXO_LOOP_ID".into(), task.id.clone()));
    }
    Ok(match &task.agent {
        Agent::Tui { .. } => SessionKind::Terminal {
            command: argv,
            cwd: task.cwd.clone(),
            env,
            login: true,
            tmux: false,
        },
        Agent::TexoAgent | Agent::Panel { .. } => SessionKind::AgentStream {
            command: argv,
            cwd: task.cwd.clone(),
            env,
            login: true,
        },
    })
}

///
///
async fn start_session(root: &Path, task: &Task, occurrence: Option<u64>) -> Result<String> {
    let native = matches!(task.agent.name(), "texo-agent" | "texo-agent-tui");
    let mut provider = None;
    if native {
        // Ask the same installed runtime that parses CLI overrides and its private config.
        let output = tokio::process::Command::new(agent_bin()?)
            .arg("--scheduled-provider").args(&task.agent_args)
            .current_dir(&task.cwd).output().await.context("Read scheduled task Agent providers")?;
        anyhow::ensure!(output.status.success(), "Unable to read Agent providers on the execution machine; check configuration and runtime version");
        provider = Some(serde_json::from_slice::<String>(&output.stdout).context("Invalid provider receipt from the execution machine")?);
    }
    texo_subscription::require(root, task.agent.name(), provider.as_deref()).await
        .map_err(|error| loops::skip(texo_subscription::REASON, &format!("{error:#}")))?;
    let kind = session_kind(task)?;
    let mut client = crate::client::Client::connect().await?;
    let mut creation=texo_proto::creation::Intent::new(task.workspace.clone(),None);
    if let Some(at)=if task.loop_config.session_mode == SessionMode::ReuseLoop { Some(0) } else { occurrence } {
        use sha2::Digest;
        creation.request_id=texo_proto::creation::format_id(&sha2::Sha256::digest(format!("texo-schedule/v1\n{}\n{at}",task.id).as_bytes()));
    }
    let request=client.creation_request(kind,Some(task.title.clone()),None,creation).await?;
    match client.request(request).await? {
        Response::Session { session } => Ok(session.id.to_string()),
        Response::Error { message } => bail!("Broker rejected session creation: {message}"),
        other => bail!("Unexpected broker response: {other:?}"),
    }
}

fn lock(root: &Path) -> Option<Lock> {
    let path = lock_path(root);
    if let Some(parent) = path.parent() {
        let _ = std::fs::create_dir_all(parent);
    }
    if stale_lock(&path) {
        let _ = std::fs::remove_file(&path);
    }
    let mut file = std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(&path)
        .ok()?;
    let _ = write!(file, "{}", std::process::id());
    Some(Lock { path })
}

fn stale_lock(path: &Path) -> bool {
    if let Some(pid) = std::fs::read_to_string(path).ok().and_then(|s|s.parse::<i32>().ok()).filter(|p|*p > 0) {
        if unsafe { libc::kill(pid, 0) } != 0 && std::io::Error::last_os_error().raw_os_error() == Some(libc::ESRCH) { return true; }
    }
    std::fs::metadata(path)
        .and_then(|meta| meta.modified())
        .ok()
        .and_then(|modified| modified.elapsed().ok())
        .is_some_and(|age| age > LOCK_STALE)
}

struct Lock {
    path: PathBuf,
}

impl Drop for Lock {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.path);
    }
}

#[derive(Debug, Serialize)]
pub struct Report {
    pub id: String,
    pub title: String,
    pub status: String,
    pub session: Option<String>,
    pub late_ms: u64,
}

///
pub async fn tick_with<F, Fut>(root: &Path, start: F) -> Result<Vec<Report>>
where
    F: Fn(Task) -> Fut,
    Fut: std::future::Future<Output = Result<String>>,
{
    let Some(_lock) = lock(root) else {
        return Ok(vec![]);
    };
    let path = store_path(root);
    let now = now_ms();
    let mut due: Vec<(u64, String)> = Store::load(&path)?
        .tasks
        .into_iter()
        .filter(|task| task.enabled && task.next_run_at_ms != 0 && task.next_run_at_ms <= now)
        .map(|task| (task.next_run_at_ms, task.id))
        .collect();
    if due.is_empty() {
        return Ok(vec![]);
    }
    due.sort();
    due.truncate(MAX_RUNS_PER_TICK);
    let now = now_ms();
    let mut reports = Vec::new();
    for (_, id) in due {
        let Some(task) = Store::load(&path)?
            .tasks
            .into_iter()
            .find(|task| task.id == id)
        else {
            continue;
        };
        if !task.enabled || task.next_run_at_ms == 0 || task.next_run_at_ms > now {
            continue;
        }
        let at = now_ms();
        let late_ms = at.saturating_sub(task.next_run_at_ms);
        let run = match start(task.clone()).await {
            Ok(session) => Run {
                at_ms: at,
                session: Some(session),
                status: "started".into(),
                late_ms,
                error: None,
            },
            Err(error) => Run {
                at_ms: at,
                session: None,
                status: loops::result_status(&error).into(),
                late_ms,
                error: Some(format!("{error:#}")),
            },
        };
        edit_store(root, |store| {
            let once_done = matches!(task.spec, Spec::Once { .. });
            let Some(stored) = store.tasks.iter_mut().find(|stored| stored.id == task.id) else {
                return Ok(());
            };
            if run.status == "started" || run.status == "error" { stored.runs += 1; }
            // A changed plan or enable state wins over the snapshot used to start this run.
            if run.status != texo_subscription::REASON
                && stored.spec == task.spec
                && stored.enabled == task.enabled
                && stored.next_run_at_ms == task.next_run_at_ms
            {
                stored.next_run_at_ms = if once_done {
                    0
                } else {
                    stored.spec.next_after(at)
                };
                if once_done {
                    stored.enabled = false;
                }
            }
            stored.last = Some(run.clone());
            reports.push(Report {
                id: stored.id.clone(),
                title: stored.title.clone(),
                status: run.status,
                session: run.session,
                late_ms,
            });
            Ok(())
        })?;
    }
    Ok(reports)
}

pub async fn tick(root: &Path) -> Result<Vec<Report>> {
    loops::refresh(root).await?;
    tick_with(root, |task| async move {
        loops::execute(root, &task, Some(task.next_run_at_ms)).await
    }).await
}

pub async fn run_once(root: &Path, id: &str) -> Result<Report> {
    loops::refresh(root).await?;
    run_once_with(root, id, |task| async move { loops::execute(root, &task, None).await }).await
}

async fn run_once_with<F, Fut>(root: &Path, id: &str, start: F) -> Result<Report>
where
    F: FnOnce(Task) -> Fut,
    Fut: std::future::Future<Output = Result<String>>,
{
    let _execution = lock(root).context("Another task is starting; try again later")?;
    let path = store_path(root);
    let store = Store::load(&path)?;
    let task = store.get(id)?.clone();
    let at = now_ms();
    let run = match start(task.clone()).await {
        Ok(session) => Run {
            at_ms: at,
            session: Some(session),
            status: "started".into(),
            late_ms: 0,
            error: None,
        },
        Err(error) => Run {
            at_ms: at,
            session: None,
            status: loops::result_status(&error).into(),
            late_ms: 0,
            error: Some(format!("{error:#}")),
        },
    };
    let report = Report {
        id: task.id.clone(),
        title: task.title.clone(),
        status: run.status.clone(),
        session: run.session.clone(),
        late_ms: 0,
    };
    edit_store(root, |store| {
        if let Some(stored) = store.tasks.iter_mut().find(|stored| stored.id == task.id) {
            if run.status == "started" || run.status == "error" { stored.runs += 1; }
            stored.last = Some(run);
        }
        Ok(())
    })?;
    Ok(report)
}

pub fn list(root: &Path) -> Result<Vec<Task>> {
    Ok(Store::load(&store_path(root))?.tasks)
}

pub fn add(root: &Path, task: Task) -> Result<Task> {
    edit_store(root, |store| {
        if store.tasks.iter().any(|other| other.id == task.id) {
            bail!("Task ID {} already exists; retry", task.id);
        }
        store.tasks.push(task.clone());
        Ok(task)
    })
}

pub fn remove(root: &Path, id: &str) -> Result<()> {
    edit_store(root, |store| {
        if !store.tasks.iter().any(|task| task.id == id) {
            bail!("Scheduled task {id} not found");
        }
        store.tasks.retain(|task| task.id != id);
        Ok(())
    })
}

pub fn set_enabled(root: &Path, id: &str, enabled: bool) -> Result<Task> {
    edit_store(root, |store| {
        let mut task = store.get(id)?.clone();
        if enabled && task.loop_config.session_mode == SessionMode::ReuseLoop {
            task.loop_config.loop_state = LoopState::Watching;
            task.loop_config.loop_summary = "Resumed; waiting for the next iteration".into();
            task.loop_config.consecutive_failures = 0;
        }
        if task.enabled == enabled && task.loop_config.session_mode != SessionMode::ReuseLoop {
            return Ok(task);
        }
        task.enabled = enabled;
        if enabled {
            task.next_run_at_ms = task.spec.next_after(now_ms());
        }
        if let Some(stored) = store.tasks.iter_mut().find(|stored| stored.id == task.id) {
            *stored = task.clone();
        }
        Ok(task)
    })
}

///
pub fn conversation_tail(root: &Path, session: &str, lines: usize) -> Result<String> {
    let path = root.join("agents").join(session).join("events.jsonl");
    let mut file =
        std::fs::File::open(&path).with_context(|| format!("Cannot read session transcript {}", path.display()))?;
    let length = file.metadata()?.len();
    file.seek(SeekFrom::Start(length.saturating_sub(TAIL_BYTES)))?;
    let mut buffer = Vec::new();
    file.read_to_end(&mut buffer)?;
    let text = String::from_utf8_lossy(&buffer);
    let mut messages: Vec<String> = Vec::new();
    for line in text.lines() {
        let Ok(event) = serde_json::from_str::<Value>(line) else {
            continue;
        };
        if event["type"] != "assistant_message" {
            continue;
        }
        if let Some(body) = event["text"]
            .as_str()
            .filter(|body| !body.trim().is_empty())
        {
            messages.push(body.to_string());
        }
    }
    let start = messages.len().saturating_sub(lines.max(1));
    if messages.is_empty() {
        return Ok("This session has no replies yet.".into());
    }
    Ok(messages[start..].join("\n\n"))
}


fn service_label(root: &Path) -> String {
    use sha2::{Digest, Sha256};
    let digest = Sha256::digest(root.as_os_str().as_encoded_bytes());
    format!(
        "com.proton.texo-schedule.{}",
        digest[..6]
            .iter()
            .map(|v| format!("{v:02x}"))
            .collect::<String>()
    )
}

fn xml(value: &str) -> String {
    value
        .replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
        .replace('"', "&quot;")
        .replace('\'', "&apos;")
}

fn plist(root: &Path, executable: &Path) -> String {
    let log = root.join("log/schedule-tick.log");
    format!(
        r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>{}</string>
<key>ProgramArguments</key><array><string>{}</string><string>schedule</string><string>tick</string></array>
<key>EnvironmentVariables</key><dict><key>TEXO_HOME</key><string>{}</string></dict>
<key>RunAtLoad</key><false/><key>StartInterval</key><integer>60</integer>
<key>StandardOutPath</key><string>{}</string><key>StandardErrorPath</key><string>{}</string>
</dict></plist>
"#,
        service_label(root),
        xml(&executable.to_string_lossy()),
        xml(&root.to_string_lossy()),
        xml(&log.to_string_lossy()),
        xml(&log.to_string_lossy())
    )
}

fn systemd_quote(value: &str) -> String {
    format!(
        "\"{}\"",
        value
            .replace('\\', "\\\\")
            .replace('"', "\\\"")
            .replace('%', "%%")
            .replace('$', "$$")
            .replace('\n', "\\n")
            .replace('\r', "\\r")
    )
}

fn systemd_service(root: &Path, executable: &Path) -> String {
    let environment = format!("TEXO_HOME={}", root.display())
        .replace('\\', "\\\\")
        .replace('"', "\\\"");
    format!(
        "[Unit]\nDescription=Texo scheduled tasks ({})\n\n[Service]\nType=oneshot\nEnvironment={}\nExecStart={} schedule tick\n",
        root.display(),
        systemd_quote(&environment),
        systemd_quote(&executable.to_string_lossy())
    )
}

fn systemd_timer(root: &Path) -> String {
    format!(
        "[Unit]\nDescription=Texo scheduled tasks timer ({})\n\n[Timer]\nOnBootSec=60\nOnUnitActiveSec=60\nAccuracySec=15\nPersistent=true\n\n[Install]\nWantedBy=timers.target\n",
        root.display()
    )
}

fn checked(command: &mut std::process::Command) -> Result<()> {
    let output = command
        .output()
        .with_context(|| format!("Failed to start {command:?}"))?;
    if !output.status.success() {
        let mut detail = String::from_utf8_lossy(&output.stderr).into_owned();
        detail.push_str(&String::from_utf8_lossy(&output.stdout));
        bail!("{command:?} failed: {} {detail}", output.status);
    }
    Ok(())
}

fn checked_show(command: &mut std::process::Command) -> Result<()> {
    let output = command
        .output()
        .with_context(|| format!("Failed to start {command:?}"))?;
    let mut detail = String::from_utf8_lossy(&output.stdout).into_owned();
    detail.push_str(&String::from_utf8_lossy(&output.stderr));
    if !output.status.success() {
        bail!("{command:?} failed: {} {detail}", output.status);
    }
    print!("{detail}");
    Ok(())
}

fn user_config_dir() -> Result<PathBuf> {
    if let Some(dir) = std::env::var_os("XDG_CONFIG_HOME")
        .map(PathBuf::from)
        .filter(|path| path.is_absolute())
    {
        return Ok(dir);
    }
    Ok(std::env::var_os("HOME")
        .map(|home| PathBuf::from(home).join(".config"))
        .context("HOME is unset")?)
}

pub fn agent_install(root: &Path, executable: &Path) -> Result<()> {
    let label = service_label(root);
    std::fs::create_dir_all(root.join("log"))?;
    match std::env::consts::OS {
        "macos" => {
            let home = std::env::var_os("HOME")
                .map(PathBuf::from)
                .context("HOME is unset")?;
            let path = home
                .join("Library/LaunchAgents")
                .join(format!("{label}.plist"));
            crate::core_account::secure_write(&path, plist(root, executable).as_bytes())?;
            let uid = unsafe { libc::getuid() };
            let domain = format!("gui/{uid}");
            let target = format!("{domain}/{label}");
            let _ = std::process::Command::new("launchctl")
                .args(["bootout", &target])
                .output();
            checked(std::process::Command::new("launchctl").args(["enable", &target]))?;
            checked(
                std::process::Command::new("launchctl")
                    .args(["bootstrap", &domain])
                    .arg(&path),
            )?;
            println!("System timer installed (checks every 60 seconds); scheduled sessions will start even when the app is closed.");
        }
        "linux" => {
            let dir = user_config_dir()?.join("systemd/user");
            let service_name = format!("{label}.service");
            let timer_name = format!("{label}.timer");
            crate::core_account::secure_write(
                &dir.join(&service_name),
                systemd_service(root, executable).as_bytes(),
            )?;
            crate::core_account::secure_write(
                &dir.join(&timer_name),
                systemd_timer(root).as_bytes(),
            )?;
            checked(std::process::Command::new("systemctl").args(["--user", "daemon-reload"]))?;
            checked(std::process::Command::new("systemctl").args([
                "--user",
                "enable",
                "--now",
                &timer_name,
            ]))?;
            println!(
                "Systemd user timer installed; to run without an active login, use sudo loginctl enable-linger $(id -un)."
            );
        }
        other => {
            bail!("No timer installer for {other}; use your process manager to run `texo schedule tick` every minute")
        }
    }
    Ok(())
}

#[derive(Serialize)]
pub struct AgentSnapshot {
    installed: bool,
    active: bool,
}

fn agent_snapshot(root: &Path) -> Result<AgentSnapshot> {
    let label = service_label(root);
    match std::env::consts::OS {
        "macos" => {
            let home = std::env::var_os("HOME")
                .map(PathBuf::from)
                .context("HOME is unset")?;
            let output = std::process::Command::new("/bin/launchctl")
                .args([
                    "print",
                    &format!("gui/{}/{label}", unsafe { libc::getuid() }),
                ])
                .output()?;
            Ok(AgentSnapshot {
                installed: home
                    .join("Library/LaunchAgents")
                    .join(format!("{label}.plist"))
                    .is_file(),
                active: output.status.success(),
            })
        }
        "linux" => {
            let output = std::process::Command::new("systemctl")
                .args(["--user", "is-active", &format!("{label}.timer")])
                .output()?;
            Ok(AgentSnapshot {
                installed: user_config_dir()?
                    .join("systemd/user")
                    .join(format!("{label}.timer"))
                    .is_file(),
                active: output.status.success(),
            })
        }
        other => bail!("No timer installer for {other}"),
    }
}

pub fn agent_status(root: &Path) -> Result<()> {
    let label = service_label(root);
    match std::env::consts::OS {
        "macos" => {
            let uid = unsafe { libc::getuid() };
            checked_show(
                std::process::Command::new("launchctl")
                    .args(["print", &format!("gui/{uid}/{label}")]),
            )?;
        }
        "linux" => checked_show(std::process::Command::new("systemctl").args([
            "--user",
            "status",
            "--no-pager",
            &format!("{label}.timer"),
        ]))?,
        other => bail!("No timer installer for {other}"),
    }
    Ok(())
}

pub fn agent_uninstall(root: &Path) -> Result<()> {
    let label = service_label(root);
    match std::env::consts::OS {
        "macos" => {
            let home = std::env::var_os("HOME")
                .map(PathBuf::from)
                .context("HOME is unset")?;
            let path = home
                .join("Library/LaunchAgents")
                .join(format!("{label}.plist"));
            let uid = unsafe { libc::getuid() };
            let _ = std::process::Command::new("launchctl")
                .args(["bootout", &format!("gui/{uid}/{label}")])
                .output();
            if path.exists() {
                std::fs::remove_file(&path)?;
            }
        }
        "linux" => {
            let dir = user_config_dir()?.join("systemd/user");
            let timer_name = format!("{label}.timer");
            let _ = std::process::Command::new("systemctl")
                .args(["--user", "disable", "--now", &timer_name])
                .output();
            for name in [format!("{label}.service"), timer_name] {
                let path = dir.join(name);
                if path.exists() {
                    std::fs::remove_file(&path)?;
                }
            }
            let _ = std::process::Command::new("systemctl")
                .args(["--user", "daemon-reload"])
                .output();
        }
        other => bail!("No timer installer for {other}"),
    }
    println!("System timer uninstalled; scheduled task records and existing sessions are preserved.");
    Ok(())
}


pub fn root() -> PathBuf {
    texo_proto::paths::root()
}

fn configured_task(
    root: &Path,
    input: TaskInput,
    previous: Option<Task>,
    disabled: bool,
) -> Result<Task> {
    let TaskInput {
        title,
        prompt,
        cwd,
        every,
        daily,
        once,
        permission,
        agent,
        agent_args,
        workspace,
        no_workspace,
        template, loop_input,
    } = input;
    let starter = template.as_deref().map(loops::template).transpose()?;
    let title = title.or_else(|| starter.map(|t| t.title.into())).context("Provide --title or --template")?;
    let prompt = prompt.or_else(|| starter.map(|t| t.prompt.into())).context("Provide --prompt or --template")?;
    let every = every.or_else(|| if daily.is_none() && once.is_none() { starter.and_then(|t| t.every.map(str::to_owned)) } else { None });
    let daily = daily.or_else(|| if every.is_none() && once.is_none() { starter.and_then(|t| t.daily.map(str::to_owned)) } else { None });
    let spec = match (every, daily, once) {
        (Some(every), None, None) => {
            let seconds = parse_interval(&every)?;
            if seconds > u64::MAX / 1000 {
                bail!("Interval is outside the supported range");
            }
            if seconds < MIN_INTERVAL_SECONDS {
                bail!("Interval must be at least {MIN_INTERVAL_SECONDS} seconds");
            }
            Spec::Every { seconds }
        }
        (None, Some(daily), None) => {
            let (hour, minute) = parse_daily(&daily)?;
            Spec::Daily { hour, minute }
        }
        (None, None, Some(once)) => Spec::Once {
            at_ms: parse_once(&once)?,
        },
        _ => bail!("Provide exactly one of --every / --daily / --once"),
    };
    if !matches!(
        permission.as_str(),
        "read-only" | "default" | "accept-edits" | "auto" | "plan"
    ) {
        bail!("--permission must be read-only / default / accept-edits / auto / plan");
    }
    let prompt = prompt.trim().to_string();
    if prompt.is_empty() {
        bail!("--prompt must not be empty");
    }
    let cwd = match cwd {
        Some(cwd) if cwd.is_absolute() => cwd,
        Some(cwd) => std::env::current_dir()?.join(cwd),
        None => std::env::current_dir().context("Unable to get the current directory")?,
    };
    if !cwd.is_dir() {
        bail!("{} is not a directory", cwd.display());
    }
    let now = now_ms();
    let workspace = if no_workspace {
        None
    } else {
        match workspace {
            Some(given) => Some(resolve_workspace(root, &given)?),
            None => previous
                .as_ref()
                .map(|task| task.workspace.clone())
                .unwrap_or_else(|| current_workspace(root)),
        }
    };
    if title.trim().is_empty() {
        bail!("--title must not be empty");
    }
    let agent = match agent {
        Some(raw) => Agent::named(&raw)?,
        None => previous
            .as_ref()
            .map_or_else(Agent::default, |task| task.agent.clone()),
    };
    let agent_args = if !agent_args.is_empty() {
        agent_args
    } else if previous
        .as_ref()
        .is_some_and(|task| task.agent != agent)
    {
        Vec::new()
    } else {
        previous
            .as_ref()
            .map(|task| task.agent_args.clone())
            .unwrap_or_default()
    };
    if !agent.takes_permission() && permission != "read-only" {
        eprintln!(
            "[texo] --permission applies only to the built-in texo-agent; {} uses its own approvals. Pass its native options with --agent-arg if needed",
            agent.name()
        );
    }
    let changed_spec = previous.as_ref().is_none_or(|task| task.spec != spec);
    if changed_spec && matches!(spec, Spec::Once { at_ms } if at_ms <= now) {
        bail!("A one-time task must be scheduled in the future; choose another time");
    }
    let mut loop_config = previous.as_ref().map(|t| t.loop_config.clone()).unwrap_or_default();
    loop_input.apply(&mut loop_config, starter.is_some())?;
    if loop_config.session_mode == SessionMode::ReuseLoop && matches!(agent, Agent::Tui { .. }) { bail!("reuse_loop requires a panel or texo-agent with reliable wakeup support"); }
    if previous.as_ref().is_some_and(|t| t.loop_config.loop_session_id.is_some() && (t.agent != agent || t.agent_args != agent_args || t.cwd != cwd || t.permission != permission || t.loop_config.max_active_children != loop_config.max_active_children)) { bail!("The executor, directory and permissions of a persistent Loop are fixed; create a new Loop"); }
    let mut task = previous.unwrap_or_else(|| Task {
        loop_config: LoopConfig::default(),
        id: format!("{:06x}", rand::random::<u32>() & 0x00ff_ffff),
        title: String::new(),
        prompt: String::new(),
        cwd: PathBuf::new(),
        permission: String::new(),
        agent: Agent::default(),
        agent_args: Vec::new(),
        spec: spec.clone(),
        enabled: !disabled,
        created_at_ms: now,
        next_run_at_ms: spec.next_after(now),
        runs: 0,
        last: None,
        workspace: None,
    });
    if task.spec != spec {
        task.next_run_at_ms = spec.next_after(now);
    }
    if matches!(spec, Spec::Once { .. }) && task.next_run_at_ms == 0 && task.enabled {
        bail!("A one-time task must be scheduled in the future; choose another time");
    }
    task.loop_config = loop_config;
    task.title = title.trim().to_string();
    task.prompt = prompt;
    task.cwd = cwd;
    task.permission = permission;
    task.agent = agent;
    task.agent_args = agent_args;
    task.spec = spec;
    task.workspace = workspace;
    Ok(task)
}

/// Reload under the caller's operation: editing never replaces execution history with a UI snapshot.
fn update(root: &Path, id: &str, input: TaskInput) -> Result<Task> {
    edit_store(root, |store| {
        let task = configured_task(root, input, Some(store.get(id)?.clone()), false)?;
        *store.tasks.iter_mut().find(|task| task.id == id).unwrap() = task.clone();
        Ok(task)
    })
}

pub async fn run(action: Action) -> Result<()> {
    let root = root();
    match action {
        Action::Templates { json } => {
            if json { println!("{}", serde_json::to_string_pretty(&loops::TEMPLATES)?); }
            else { for t in loops::TEMPLATES { println!("{}  {}", t.id, t.title); } }
            Ok(())
        }
        Action::State { id, state, summary, json: _ } => {
            let task = loops::set_state(&root, &id, state, summary)?;
            println!("{}", serde_json::to_string_pretty(&task)?); Ok(())
        }
        Action::Ls { json } => {
            let tasks = list(&root)?;
            if json {
                println!("{}", serde_json::to_string_pretty(&tasks)?);
                return Ok(());
            }
            if tasks.is_empty() {
                println!(
                    "No scheduled tasks yet. Create one with `texo schedule add --title … --prompt … --daily 09:00`."
                );
                return Ok(());
            }
            for task in tasks {
                let state = if !task.enabled {
                    "Disabled"
                } else if task.next_run_at_ms == 0 {
                    "Completed"
                } else {
                    "Enabled"
                };
                let next = if task.enabled && task.next_run_at_ms != 0 {
                    fmt_local(task.next_run_at_ms)
                } else {
                    "—".to_string()
                };
                let last = match task.last.as_ref() {
                    Some(run) => match run.session.as_deref() {
                        Some(session) => {
                            format!("Session {session} ({})", fmt_local(run.at_ms))
                        }
                        None => format!("{}（{}）", run.status, fmt_local(run.at_ms)),
                    },
                    None => "Never run".into(),
                };
                let workspace = match task.workspace.as_deref() {
                    Some(id) => format!(
                        "  @{}",
                        workspace_name(&root, id).unwrap_or_else(|| id.to_string())
                    ),
                    None => String::new(),
                };
                if task.loop_config.session_mode == SessionMode::ReuseLoop { println!("Loop {:?} · {} · {}", task.loop_config.loop_state, task.loop_config.loop_summary, task.loop_config.loop_session_id.as_deref().unwrap_or("Not started")); }
                println!(
                    "{}  {}  {}  {}  next {}  last {}{}  · {}",
                    task.id,
                    state,
                    task.spec.describe(),
                    if task.agent.takes_permission() {
                        task.permission.clone()
                    } else {
                        task.agent.describe()
                    },
                    next,
                    last,
                    workspace,
                    task.title
                );
            }
            Ok(())
        }
        Action::Add {
            input,
            disabled,
            json,
        } => {
            let task = add(&root, configured_task(&root, input, None, disabled)?)?;
            if json {
                println!("{}", serde_json::to_string_pretty(&task)?);
            } else {
                println!("Created {}: {}, {}", task.id, task.title, task.spec.describe());
            }
            Ok(())
        }
        Action::Update { id, input, json } => {
            let task = update(&root, &id, input)?;
            if json {
                println!("{}", serde_json::to_string_pretty(&task)?);
            } else {
                println!(
                    "Updated {}: {}, {}",
                    task.id,
                    task.title,
                    task.spec.describe()
                );
            }
            Ok(())
        }
        Action::Rm { id, json } => {
            remove(&root, &id)?;
            if json {
                println!("{}", json!({ "removed": id }));
            } else {
                println!("Deleted {id} (its sessions remain in the sidebar)");
            }
            Ok(())
        }
        Action::Enable { id, json } => {
            let task = set_enabled(&root, &id, true)?;
            if json {
                println!("{}", serde_json::to_string_pretty(&task)?);
            } else {
                println!(
                    "{} enabled; next {}",
                    task.id,
                    fmt_local(task.next_run_at_ms)
                );
            }
            Ok(())
        }
        Action::Disable { id, json } => {
            let task = set_enabled(&root, &id, false)?;
            if json {
                println!("{}", serde_json::to_string_pretty(&task)?);
            } else {
                println!("{} disabled", task.id);
            }
            Ok(())
        }
        Action::Run { id, json } => {
            let report = run_once(&root, &id).await?;
            if json {
                println!("{}", serde_json::to_string_pretty(&report)?);
            } else {
                match report.session {
                    Some(session) => println!(
                        "{} started session {session}; open it in the texo sidebar or run `texo attach {session}`",
                        report.id
                    ),
                    None => println!("{} failed to start: {}", report.id, report.status),
                }
            }
            Ok(())
        }
        Action::Logs { id, lines } => {
            let tasks = list(&root)?;
            let task = tasks
                .iter()
                .find(|task| task.id == id)
                .with_context(|| format!("Scheduled task {id} not found"))?
                .clone();
            let Some(run) = task.last.as_ref() else {
                println!("This task has not run yet.");
                return Ok(());
            };
            match task.loop_config.loop_session_id.as_deref().or(run.session.as_deref()) {
                Some(session) => {
                    println!(
                        "{} · Session {} ({})",
                        run.status,
                        session,
                        fmt_local(run.at_ms)
                    );
                    println!("{}", conversation_tail(&root, session, lines)?);
                    Ok(())
                }
                None => {
                    println!(
                        "Last run failed to start ({}): {}",
                        fmt_local(run.at_ms),
                        run.error.as_deref().unwrap_or("No further details")
                    );
                    Ok(())
                }
            }
        }
        Action::Tick { json } => {
            let reports = tick(&root).await?;
            if json {
                println!("{}", serde_json::to_string_pretty(&reports)?);
            } else {
                for report in reports {
                    match report.session {
                        Some(session) => {
                            println!("{} {} → Session {session}", report.id, report.title)
                        }
                        None => println!("{} {} → {}", report.id, report.title, report.status),
                    }
                }
            }
            Ok(())
        }
        Action::Agent { action } => {
            let executable = std::env::current_exe().context("Failed to locate the current executable")?;
            match action {
                AgentAction::Install => agent_install(&root, &executable),
                AgentAction::Status { json: false } => agent_status(&root),
                AgentAction::Status { json: true } => {
                    println!("{}", serde_json::to_string(&agent_snapshot(&root)?)?);
                    Ok(())
                }
                AgentAction::Uninstall => agent_uninstall(&root),
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn task(spec: Spec, next: u64, enabled: bool) -> Task {
        Task {
            loop_config: LoopConfig::default(),
            id: "abc123".into(),
            title: "t".into(),
            prompt: "p".into(),
            cwd: PathBuf::from("/tmp"),
            permission: "read-only".into(),
            agent: Agent::default(),
            agent_args: Vec::new(),
            spec,
            enabled,
            created_at_ms: 0,
            next_run_at_ms: next,
            runs: 0,
            last: None,
            workspace: None,
        }
    }

    type Starter =
        Box<dyn Fn(Task) -> std::pin::Pin<Box<dyn std::future::Future<Output = Result<String>>>>>;

    fn starter(calls: std::sync::Arc<std::sync::Mutex<Vec<String>>>, fail: bool) -> Starter {
        Box::new(move |task: Task| {
            let calls = calls.clone();
            Box::pin(async move {
                calls.lock().unwrap().push(task.id.clone());
                if fail {
                    bail!("broker 连不上");
                }
                Ok(format!("session-{}", task.id))
            })
        })
    }

    #[test]
    fn workspace_is_read_from_the_client_layout_file() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        std::fs::write(
            root.join("workspaces.json"),
            json!({
                "currentID": "ws-proton",
                "list": [
                    {"id": "ws-demo", "name": "demo"},
                    {"id": "ws-proton", "name": "proton"}
                ]
            })
            .to_string(),
        )
        .unwrap();

        assert_eq!(current_workspace(root).as_deref(), Some("ws-proton"));
        assert_eq!(resolve_workspace(root, "ws-demo").unwrap(), "ws-demo");
        assert_eq!(
            resolve_workspace(root, "proton").unwrap(),
            "ws-proton",
            "名字也认"
        );
        assert!(resolve_workspace(root, "没有这个").is_err());
        assert_eq!(workspace_name(root, "ws-demo").as_deref(), Some("demo"));
        std::fs::write(root.join("view-state.json"),serde_json::to_vec(&json!({"layout":{"version":1,"currentID":"ws-demo","workspaces":{}}})).unwrap()).unwrap();
        assert_eq!(current_workspace(root).as_deref(),Some("ws-demo"));
        std::fs::write(root.join("view-state.json"),serde_json::to_vec(&json!({"layout":{"version":1,"currentID":"gone","workspaces":{}}})).unwrap()).unwrap();
        assert_eq!(current_workspace(root).as_deref(),Some("ws-proton"));
    }

    #[test]
    fn missing_workspace_file_means_no_workspace_not_a_failure() {
        let dir = tempfile::tempdir().unwrap();
        assert_eq!(current_workspace(dir.path()), None);
        assert_eq!(workspace_name(dir.path(), "ws-x"), None);
    }

    #[test]
    fn workspace_survives_the_ledger_roundtrip() {
        let dir = tempfile::tempdir().unwrap();
        let path = store_path(dir.path());
        let mut store = Store::default();
        let mut with = task(Spec::Every { seconds: 600 }, 1, true);
        with.id = "withws".into();
        with.workspace = Some("ws-proton".into());
        let mut without = task(Spec::Every { seconds: 600 }, 1, true);
        without.id = "nows00".into();
        store.tasks.extend([with, without]);
        store.save(&path).unwrap();

        let loaded = Store::load(&path).unwrap();
        assert_eq!(
            loaded
                .tasks
                .iter()
                .find(|t| t.id == "withws")
                .unwrap()
                .workspace
                .as_deref(),
            Some("ws-proton")
        );
        assert_eq!(
            loaded
                .tasks
                .iter()
                .find(|t| t.id == "nows00")
                .unwrap()
                .workspace,
            None
        );
    }

    #[test]
    fn intervals_parse() {
        assert_eq!(parse_interval("90s").unwrap(), 90);
        assert_eq!(parse_interval("30m").unwrap(), 1800);
        assert_eq!(parse_interval("2h").unwrap(), 7200);
        assert_eq!(parse_interval("1d").unwrap(), 86400);
        assert_eq!(parse_interval("120").unwrap(), 120);
        assert!(parse_interval("0m").is_err());
        assert!(parse_interval("5x").is_err());
        assert!(parse_interval("").is_err());
    }

    #[test]
    fn daily_lands_on_the_local_wall_clock() {
        let from = now_ms();
        let next = next_daily_after(9, 30, from);
        assert!(next > from, "下一次要在现在之后");
        assert!(
            next - from <= 26 * 3600 * 1000,
            "最多一天多（夏令时留余量），实际 {}ms",
            next - from
        );
        let tm = local_tm(next);
        assert_eq!((tm.tm_hour, tm.tm_min), (9, 30), "落在本地 09:30");
        let again = next_daily_after(9, 30, next);
        assert!(again > next);
        let then = local_tm(again);
        assert_eq!((then.tm_hour, then.tm_min), (9, 30));
    }

    #[test]
    fn every_reanchors_and_once_only_fires_ahead() {
        assert_eq!(
            Spec::Every { seconds: 600 }.next_after(1_000_000),
            1_600_000
        );
        assert_eq!(Spec::Once { at_ms: 5_000 }.next_after(1_000), 5_000);
        assert_eq!(
            Spec::Once { at_ms: 500 }.next_after(1_000),
            0,
            "过去的一次性任务没有下一次"
        );
    }

    #[test]
    fn once_parses_local_time() {
        let at = parse_once("2026-11-04 09:15").unwrap();
        let tm = local_tm(at);
        assert_eq!((tm.tm_hour, tm.tm_min), (9, 15));
        assert_eq!((tm.tm_mon + 1, tm.tm_mday), (11, 4));
        assert_eq!(parse_once("2026-11-04T09:15").unwrap(), at);
        assert!(parse_once("2026-11-04").is_err());
    }

    #[test]
    fn store_roundtrip_keeps_unknown_tasks() {
        let dir = tempfile::tempdir().unwrap();
        let path = store_path(dir.path());
        let mut store = Store::default();
        store
            .tasks
            .push(task(Spec::Every { seconds: 600 }, 1, true));
        store
            .retained
            .push(json!({ "id": "from-the-future", "kind": "monthly" }));
        store.save(&path).unwrap();

        let mut loaded = Store::load(&path).unwrap();
        assert_eq!(loaded.tasks.len(), 1);
        assert_eq!(loaded.retained.len(), 1);
        loaded.tasks[0].title = "改过".into();
        loaded.save(&path).unwrap();
        let reloaded=Store::load(&path).unwrap();
        assert_eq!(reloaded.retained[0]["id"],"from-the-future");
        assert_eq!(reloaded.tasks[0].title,"改过");
    }

    #[test]
    fn migration_keeps_unknown_fields_and_never_reimports_frozen_tasks() {
        let root=tempfile::tempdir().unwrap();let path=store_path(root.path());
        let mut value=serde_json::to_value(task(Spec::Every{seconds:600},1234,true)).unwrap();
        value["future-extension"]=json!({"keep":true});
        let legacy=json!({"version":1,"tasks":[value],"root-extension":7}).to_string();
        std::fs::write(&path,&legacy).unwrap();
        let mut store=Store::load(&path).unwrap();
        let id=store.tasks[0].id.clone();store.tasks[0].title="changed".into();store.save(&path).unwrap();
        assert_eq!(std::fs::read_to_string(&path).unwrap(),legacy);
        std::fs::write(&path,b"{}").unwrap();
        assert_eq!(Store::load(&path).unwrap().tasks[0].title,"changed");
        let db=Store::database(&path).unwrap();
        let bytes=texo_storage::get(db.connection(),"tasks",&id).unwrap().unwrap();
        let raw:Value=serde_json::from_slice(&bytes).unwrap();assert_eq!(raw["future-extension"]["keep"],true);
        drop(db);std::fs::remove_file(texo_storage::database_path(&path)).unwrap();
        assert!(Store::load(&path).is_err());
    }

    #[test]
    fn corrupt_store_is_preserved_and_rejected() {
        let dir = tempfile::tempdir().unwrap();
        let path = store_path(dir.path());
        std::fs::write(&path, "not json").unwrap();
        assert!(Store::load(&path).is_err());
        assert_eq!(std::fs::read_to_string(&path).unwrap(), "not json");
    }

    #[tokio::test]
    async fn tick_starts_a_session_for_due_tasks_only() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let calls = std::sync::Arc::new(std::sync::Mutex::new(Vec::new()));
        let now = now_ms();
        let mut store = Store::default();
        let mut due = task(
            Spec::Every { seconds: 3600 },
            now.saturating_sub(1000),
            true,
        );
        due.id = "due001".into();
        let mut future = task(Spec::Every { seconds: 3600 }, now + 3600_000, true);
        future.id = "future".into();
        let mut off = task(Spec::Every { seconds: 3600 }, now.saturating_sub(1), false);
        off.id = "off000".into();
        store.tasks.extend([due, future, off]);
        store.save(&store_path(root)).unwrap();

        let reports = tick_with(root, starter(calls.clone(), false))
            .await
            .unwrap();
        assert_eq!(reports.len(), 1, "只跑到点且启用的那一条");
        assert_eq!(reports[0].id, "due001");
        assert_eq!(reports[0].status, "started");
        assert_eq!(
            reports[0].session.as_deref(),
            Some("session-due001"),
            "要记下开出来的会话 id —— Mac 侧栏里就是它"
        );
        assert!(reports[0].late_ms >= 1000);
        assert_eq!(&*calls.lock().unwrap(), &["due001".to_string()]);

        let saved = Store::load(&store_path(root)).unwrap();
        let due = saved.tasks.iter().find(|task| task.id == "due001").unwrap();
        assert_eq!(due.runs, 1);
        assert!(due.next_run_at_ms > now, "跑完之后要排到未来");
        assert_eq!(
            due.last.as_ref().and_then(|run| run.session.as_deref()),
            Some("session-due001")
        );
        assert_eq!(
            saved
                .tasks
                .iter()
                .find(|task| task.id == "future")
                .unwrap()
                .runs,
            0
        );
        assert_eq!(
            saved
                .tasks
                .iter()
                .find(|task| task.id == "off000")
                .unwrap()
                .runs,
            0
        );
    }

    #[tokio::test]
    async fn subscription_confirmation_in_code_does_not_block_due_one_shot() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let due = now_ms().saturating_sub(2000);
        let mut once = task(Spec::Once {at_ms:due}, due, true);
        once.agent = Agent::named("agy").unwrap();
        let mut store = Store::default();
        store.tasks.push(once);
        store.save(&store_path(root)).unwrap();
        let reports = tick_with(root, |task| async move {
            texo_subscription::require(root, task.agent.name(), None).await?;
            // The scheduler store is temporary, but the real launcher connects to the user's broker.
            Ok("test-session".to_owned())
        }).await.unwrap();
        assert_eq!(reports[0].status, "started");
        assert_eq!(reports[0].session.as_deref(), Some("test-session"));
        let saved = Store::load(&store_path(root)).unwrap();
        assert!(!saved.tasks[0].enabled);
        assert_eq!(saved.tasks[0].runs, 1);
        assert_eq!(saved.tasks[0].next_run_at_ms, 0);
    }

    #[tokio::test]
    async fn once_task_disables_itself_after_running() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let calls = std::sync::Arc::new(std::sync::Mutex::new(Vec::new()));
        let now = now_ms();
        let mut store = Store::default();
        let mut once = task(
            Spec::Once {
                at_ms: now.saturating_sub(1),
            },
            now.saturating_sub(1),
            true,
        );
        once.id = "once01".into();
        store.tasks.push(once);
        store.save(&store_path(root)).unwrap();

        tick_with(root, starter(calls.clone(), false))
            .await
            .unwrap();
        let saved = Store::load(&store_path(root)).unwrap();
        let task = &saved.tasks[0];
        assert!(!task.enabled, "一次性的跑完就停用");
        assert_eq!(task.next_run_at_ms, 0);
        assert_eq!(task.runs, 1);
        assert!(
            tick_with(root, starter(calls.clone(), false))
                .await
                .unwrap()
                .is_empty(),
            "再 tick 一次不会再跑"
        );
        assert_eq!(*calls.lock().unwrap(), vec!["once01".to_string()]);
    }

    #[tokio::test]
    async fn a_failed_start_is_recorded_and_the_schedule_keeps_going() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let calls = std::sync::Arc::new(std::sync::Mutex::new(Vec::new()));
        let now = now_ms();
        let mut store = Store::default();
        let mut due = task(Spec::Every { seconds: 3600 }, now.saturating_sub(1), true);
        due.id = "fail01".into();
        store.tasks.push(due);
        store.save(&store_path(root)).unwrap();

        let reports = tick_with(root, starter(calls, true)).await.unwrap();
        assert_eq!(reports[0].status, "error");
        assert!(reports[0].session.is_none());
        let saved = Store::load(&store_path(root)).unwrap();
        let task = &saved.tasks[0];
        let last = task.last.as_ref().unwrap();
        assert_eq!(last.status, "error");
        assert!(last.error.as_deref().unwrap_or_default().contains("连不上"));
        assert!(
            task.next_run_at_ms > now,
            "起不来也要排下一次，不能把任务卡死在过去"
        );
        assert!(task.enabled);
    }

    #[tokio::test]
    async fn a_task_added_while_another_runs_is_not_clobbered() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let now = now_ms();
        let mut store = Store::default();
        let mut due = task(Spec::Every { seconds: 3600 }, now.saturating_sub(1), true);
        due.id = "due001".into();
        store.tasks.push(due);
        store.save(&store_path(root)).unwrap();

        let mut concurrent = Store::default();
        let mut first = task(Spec::Every { seconds: 3600 }, now.saturating_sub(1), true);
        first.id = "due001".into();
        let mut second = task(Spec::Every { seconds: 600 }, now + 600_000, true);
        second.id = "added".into();
        concurrent.tasks.extend([first, second]);
        let path = store_path(root);
        let snapshot = std::sync::Arc::new(concurrent);
        let start = move |task: Task| {
            let snapshot = snapshot.clone();
            let path = path.clone();
            async move {
                let _ = snapshot.save(&path);
                Ok::<_, anyhow::Error>(format!("session-{}", task.id))
            }
        };

        let reports = tick_with(root, start).await.unwrap();
        assert_eq!(reports.len(), 1);
        let saved = Store::load(&store_path(root)).unwrap();
        assert!(
            saved.tasks.iter().any(|task| task.id == "added"),
            "跑任务期间加进来的任务被 tick 覆盖掉了：{:?}",
            saved.tasks.iter().map(|task| &task.id).collect::<Vec<_>>()
        );
        let due = saved.tasks.iter().find(|task| task.id == "due001").unwrap();
        assert_eq!(due.runs, 1, "跑过的那条仍然记上了结果");
        assert!(due.next_run_at_ms > now);
    }

    #[tokio::test]
    async fn a_held_lock_keeps_the_second_tick_out() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let calls = std::sync::Arc::new(std::sync::Mutex::new(Vec::new()));
        let now = now_ms();
        let mut store = Store::default();
        let mut due = task(Spec::Every { seconds: 3600 }, now.saturating_sub(1), true);
        due.id = "lock01".into();
        store.tasks.push(due);
        store.save(&store_path(root)).unwrap();

        let guard = lock(root).expect("第一次要拿得到锁");
        assert!(
            tick_with(root, starter(calls.clone(), false))
                .await
                .unwrap()
                .is_empty()
        );
        drop(guard);
        assert_eq!(
            tick_with(root, starter(calls.clone(), false))
                .await
                .unwrap()
                .len(),
            1
        );
        assert!(
            tick_with(root, starter(calls, false))
                .await
                .unwrap()
                .is_empty()
        );
    }

    #[test]
    fn stale_lock_is_taken_over() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let path = lock_path(root);
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(&path, "999").unwrap();
        let file = std::fs::OpenOptions::new().write(true).open(&path).unwrap();
        file.set_modified(SystemTime::now() - LOCK_STALE - Duration::from_secs(60))
            .unwrap();
        drop(file);
        assert!(lock(root).is_some(), "陈旧锁要被接管");
    }

    #[test]
    fn enable_recomputes_the_next_run() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let mut store = Store::default();
        let mut disabled = task(Spec::Every { seconds: 600 }, 42, false);
        disabled.id = "en0001".into();
        store.tasks.push(disabled);
        store.save(&store_path(root)).unwrap();

        let task = set_enabled(root, "en0001", true).unwrap();
        assert!(task.enabled);
        assert!(task.next_run_at_ms > now_ms(), "启用后不该补一个过去的时间");
        let second = set_enabled(root, "en0001", true).unwrap();
        assert_eq!(
            second.next_run_at_ms, task.next_run_at_ms,
            "重复启用不改计划"
        );
    }

    #[test]
    fn removing_a_task_keeps_the_sessions_it_created() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let mut store = Store::default();
        let mut task = task(Spec::Every { seconds: 600 }, 1, true);
        task.id = "rm0001".into();
        store.tasks.push(task);
        store.save(&store_path(root)).unwrap();
        let session_dir = root.join("agents/sess01");
        std::fs::create_dir_all(&session_dir).unwrap();
        std::fs::write(session_dir.join("events.jsonl"), "{}\n").unwrap();

        remove(root, "rm0001").unwrap();
        assert!(list(root).unwrap().is_empty());
        assert!(
            session_dir.exists(),
            "删任务不该顺手删掉它已经跑出来的会话 —— 那是用户在侧栏里的东西"
        );
        assert!(remove(root, "rm0001").is_err());
    }

    #[test]
    fn conversation_tail_reads_assistant_messages() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let session = root.join("agents/sess01");
        std::fs::create_dir_all(&session).unwrap();
        let mut lines = String::new();
        for (index, body) in ["第一段", "第二段", "第三段"].iter().enumerate() {
            lines.push_str(
                &json!({"type": "assistant_message", "text": body, "seq": index}).to_string(),
            );
            lines.push('\n');
            lines.push_str(&json!({"type": "assistant_delta", "text": "碎片"}).to_string());
            lines.push('\n');
        }
        std::fs::write(session.join("events.jsonl"), lines).unwrap();

        let tail = conversation_tail(root, "sess01", 2).unwrap();
        assert!(tail.contains("第二段") && tail.contains("第三段"));
        assert!(!tail.contains("第一段"), "只要最后 N 条：{tail}");
        assert!(!tail.contains("碎片"), "取整段回复，不取 delta 碎片");
        assert!(conversation_tail(root, "missing", 5).is_err());
    }

    #[test]
    fn service_names_isolate_roots() {
        assert_ne!(
            service_label(Path::new("/tmp/a")),
            service_label(Path::new("/tmp/b"))
        );
        let plist = plist(Path::new("/tmp/a & b"), Path::new("/tmp/a & b/texo"));
        assert!(plist.contains("&amp;"));
        assert!(plist.contains("<key>StartInterval</key><integer>60</integer>"));
        assert!(plist.contains("schedule</string><string>tick"));
        let timer = systemd_timer(Path::new("/tmp/a"));
        assert!(timer.contains("OnUnitActiveSec=60"));
        let service = systemd_service(Path::new("/tmp/a $b"), Path::new("/tmp/a/texo"));
        assert!(service.contains("ExecStart=\"/tmp/a/texo\" schedule tick"));
    }
    fn input(root: &Path, every: &str) -> TaskInput {
        TaskInput {
            title: Some("edited".into()),
            prompt: Some("new prompt".into()),
            template: None, loop_input: LoopInput::default(),
            cwd: Some(root.into()),
            every: Some(every.into()),
            daily: None,
            once: None,
            permission: "read-only".into(),
            agent: None,
            agent_args: Vec::new(),
            workspace: None,
            no_workspace: false,
        }
    }

    #[test]
    fn editing_preserves_history_and_unchanged_next_run() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let mut original = task(Spec::Every { seconds: 600 }, 1234, false);
        original.runs = 7;
        original.workspace = Some("original-workspace".into());
        original.last = Some(Run {
            at_ms: 42,
            session: Some("old-session".into()),
            status: "started".into(),
            late_ms: 0,
            error: None,
        });
        add(root, original.clone()).unwrap();
        let edited = update(root, &original.id, input(root, "10m")).unwrap();
        assert_eq!(edited.id, original.id);
        assert_eq!(edited.runs, 7);
        assert!(!edited.enabled);
        assert_eq!(edited.created_at_ms, original.created_at_ms);
        assert_eq!(edited.next_run_at_ms, 1234);
        assert_eq!(edited.workspace, original.workspace);
        assert_eq!(edited.last.unwrap().session.as_deref(), Some("old-session"));
        let changed = update(root, &original.id, input(root, "20m")).unwrap();
        assert!(changed.next_run_at_ms > now_ms());
        assert!(!changed.enabled);
        assert_eq!(changed.runs, 7);
    }

    #[test]
    fn invalid_edit_leaves_ledger_unchanged() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let original = task(Spec::Every { seconds: 600 }, 1234, true);
        add(root, original.clone()).unwrap();
        let before = std::fs::read(texo_storage::database_path(&store_path(root))).unwrap();
        assert!(update(root, &original.id, input(root, "1s")).is_err());
        assert!(update(root, "missing", input(root, "10m")).is_err());
        assert_eq!(std::fs::read(texo_storage::database_path(&store_path(root))).unwrap(), before);
    }

    #[tokio::test]
    async fn tick_preserves_an_edit_made_while_starting() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let original = task(Spec::Once { at_ms: 1 }, 1, true);
        add(root, original.clone()).unwrap();
        tick_with(root, |task| async move {
            update(root, &task.id, input(root, "20m"))?;
            set_enabled(root, &task.id, false)?;
            Ok("new-session".into())
        })
        .await
        .unwrap();
        let result = list(root).unwrap().remove(0);
        assert!(!result.enabled);
        assert_eq!(result.spec, Spec::Every { seconds: 1200 });
        assert!(result.next_run_at_ms > now_ms());
        assert_eq!(result.runs, 1);
        assert_eq!(result.last.unwrap().session.as_deref(), Some("new-session"));
    }

    #[test]
    fn concurrent_writes_keep_all_tasks() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        std::thread::scope(|scope| {
            for index in 0..12 {
                scope.spawn(move || {
                    let mut task = task(Spec::Every { seconds: 600 }, 42, true);
                    task.id = format!("task-{index}");
                    add(root, task).unwrap();
                });
            }
        });
        assert_eq!(list(root).unwrap().len(), 12);
    }
    #[tokio::test]
    async fn manual_run_merges_history_into_latest_ledger() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let original = task(Spec::Every { seconds: 600 }, 1234, true);
        add(root, original.clone()).unwrap();
        run_once_with(root, &original.id, |task| async move {
            let mut other = task.clone();
            other.id = "another".into();
            add(root, other)?;
            update(root, &task.id, input(root, "20m"))?;
            set_enabled(root, &task.id, false)?;
            Ok("manual-session".into())
        })
        .await
        .unwrap();
        let tasks = list(root).unwrap();
        assert_eq!(tasks.len(), 2);
        let edited = tasks.iter().find(|task| task.id == original.id).unwrap();
        assert!(!edited.enabled);
        assert_eq!(edited.spec, Spec::Every { seconds: 1200 });
        assert_eq!(edited.runs, 1);
        assert_eq!(
            edited.last.as_ref().unwrap().session.as_deref(),
            Some("manual-session")
        );
    }

    #[tokio::test]
    async fn manual_run_does_not_resurrect_deleted_task_or_bypass_execution_lock() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let original = task(Spec::Every { seconds: 600 }, 1234, true);
        add(root, original.clone()).unwrap();
        let held = lock(root).unwrap();
        let result = run_once_with(root, &original.id, |_| async {
            panic!("must not start while tick holds lock");
        })
        .await;
        assert!(result.is_err());
        drop(held);
        run_once_with(root, &original.id, |task| async move {
            remove(root, &task.id)?;
            Ok("manual-session".into())
        })
        .await
        .unwrap();
        assert!(list(root).unwrap().is_empty());
    }

    #[test]
    fn agent_names_parse_and_typos_are_rejected() {
        assert_eq!(Agent::named("texo-agent").unwrap(), Agent::TexoAgent);
        assert_eq!(Agent::named("").unwrap(), Agent::TexoAgent);
        assert_eq!(
            Agent::named("codex").unwrap(),
            Agent::Tui {
                program: "codex".into()
            }
        );
        assert_eq!(
            Agent::named("claude-app").unwrap(),
            Agent::Panel {
                subcommand: "claude-app".into()
            }
        );
        for name in ["texo-agent-tui", "kimi-tui", "grok-tui", "deepseek-tui", "minimax-tui"] {
            assert_eq!(Agent::named(name).unwrap().name(), name);
        }
        assert_eq!(Agent::names().len(), 19);
        for name in Agent::names() {
            assert_eq!(Agent::named(name).unwrap().name(), name);
        }
        let error = Agent::named("codexx").unwrap_err().to_string();
        assert!(error.contains("codexx") && error.contains("claude"), "{error}");
    }

    #[test]
    fn tasks_without_an_agent_field_keep_running_the_builtin_one() {
        let dir = tempfile::tempdir().unwrap();
        let path = store_path(dir.path());
        std::fs::write(
            &path,
            json!({"version": 1, "tasks": [{
                "id": "legacy",
                "title": "t",
                "prompt": "p",
                "cwd": "/tmp",
                "permission": "read-only",
                "spec": {"kind": "every", "seconds": 600},
                "created_at_ms": 0,
                "next_run_at_ms": 1
            }]})
            .to_string(),
        )
        .unwrap();
        let loaded = Store::load(&path).unwrap();
        assert_eq!(loaded.tasks[0].agent, Agent::TexoAgent);
        assert!(loaded.tasks[0].agent_args.is_empty());

        let mut chosen = loaded.tasks[0].clone();
        chosen.agent = Agent::Panel {
            subcommand: "kimi-app".into(),
        };
        chosen.agent_args = vec!["--fast".into()];
        let encoded = serde_json::to_value(&chosen).unwrap();
        assert_eq!(encoded["agent"]["kind"], "panel");
        assert_eq!(encoded["agent"]["subcommand"], "kimi-app");
        assert_eq!(encoded["agent_args"], json!(["--fast"]));
        chosen.agent = Agent::TexoAgent;
        chosen.agent_args.clear();
        assert!(serde_json::to_value(&chosen).unwrap().get("agent").is_none());
    }

    #[test]
    fn a_tui_agent_opens_a_terminal_session_with_its_own_flags() {
        let mut claude = task(Spec::Every { seconds: 600 }, 1, true);
        claude.agent = Agent::Tui {
            program: "claude".into(),
        };
        claude.agent_args = vec!["--permission-mode".into(), "acceptEdits".into()];
        claude.prompt = "查看构建".into();
        claude.workspace = Some("ws-proton".into());
        let SessionKind::Terminal {
            command,
            cwd,
            env,
            login,
            tmux,
        } = session_kind(&claude).unwrap()
        else {
            panic!("claude 应该是终端会话");
        };
        assert_eq!(
            command,
            ["claude", "--permission-mode", "acceptEdits", "查看构建"]
        );
        assert_eq!(cwd, claude.cwd);
        assert_eq!(env, vec![("TEXO_WORKSPACE".into(), "ws-proton".into())]);
        assert!(login, "launchd 那条 PATH 里没有 claude");
        assert!(!tmux);

        let mut codex = claude.clone();
        codex.agent = Agent::Tui {
            program: "codex".into(),
        };
        codex.agent_args.clear();
        let SessionKind::Terminal { command, tmux, .. } = session_kind(&codex).unwrap() else {
            panic!("codex 也是终端会话");
        };
        assert_eq!(command, ["codex", "查看构建"]);
        assert!(!tmux);
    }

    #[test]
    fn a_panel_agent_runs_the_ctx_subcommand_as_a_stream() {
        let mut panel = task(Spec::Daily { hour: 9, minute: 0 }, 1, true);
        panel.agent = Agent::Panel {
            subcommand: "codex-app".into(),
        };
        panel.prompt = "写早报".into();
        let SessionKind::AgentStream {
            command,
            login,
            env,
            ..
        } = session_kind(&panel).unwrap()
        else {
            panic!("面板 agent 应该是事件流会话");
        };
        assert!(Path::new(&command[0]).is_absolute(), "texo 要拼绝对路径");
        assert_eq!(command[1], "codex-app");
        assert_eq!(command[2], "写早报", "面板子命令收位置参数");
        assert!(login);
        assert!(env.is_empty());
    }

    #[test]
    fn opencode_gets_the_prompt_as_a_flag() {
        let mut opencode = task(Spec::Every { seconds: 600 }, 1, true);
        opencode.agent = Agent::Tui {
            program: "opencode".into(),
        };
        opencode.prompt = "看下 diff".into();
        let SessionKind::Terminal { command, .. } = session_kind(&opencode).unwrap() else {
            panic!("opencode 走终端");
        };
        assert_eq!(command, ["opencode", "--prompt", "看下 diff"]);
    }

    #[test]
    fn antigravity_schedule_keeps_the_tui_interactive() {
        let mut scheduled = task(Spec::Every { seconds: 600 }, 1, true);
        scheduled.agent = Agent::named("agy").unwrap();
        scheduled.prompt = "检查改动".into();
        let SessionKind::Terminal { command, .. } = session_kind(&scheduled).unwrap() else {
            panic!("Antigravity TUI 必须走终端");
        };
        assert_eq!(command, ["agy", "--prompt-interactive", "检查改动"]);
        scheduled.agent = Agent::named("antigravity-app").unwrap();
        let SessionKind::AgentStream { command, .. } = session_kind(&scheduled).unwrap() else {
            panic!("Antigravity 面板必须走事件流");
        };
        assert_eq!(&command[1..], ["antigravity-app", "检查改动"]);
    }

    #[test]
    fn minimax_schedules_keep_the_prompt_literal_in_both_views() {
        let mut scheduled = task(Spec::Every { seconds: 600 }, 1, true);
        scheduled.prompt = "--pick-session".into();
        for (name, panel) in [("minimax-app", true), ("minimax-tui", false)] {
            scheduled.agent = Agent::named(name).unwrap();
            let kind = session_kind(&scheduled).unwrap();
            assert_eq!(matches!(kind, SessionKind::AgentStream { .. }), panel);
            let command = match kind {
                SessionKind::AgentStream { command, .. } | SessionKind::Terminal { command, .. } => command,
                _ => panic!("expected a process"),
            };
            assert_eq!(&command[1..], [name, "--", "--pick-session"]);
        }
    }

    #[test]
    fn editing_keeps_the_agent_unless_told_otherwise() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let mut original = task(Spec::Every { seconds: 600 }, 1234, true);
        original.agent = Agent::Tui {
            program: "codex".into(),
        };
        original.agent_args = vec!["--full-auto".into()];
        let kept = configured_task(root, input(root, "5m"), Some(original.clone()), false).unwrap();
        assert_eq!(kept.agent, original.agent, "没给 --agent 就是不改");
        assert_eq!(kept.agent_args, original.agent_args);

        let mut switched = input(root, "5m");
        switched.agent = Some("claude-app".into());
        let switched = configured_task(root, switched, Some(original.clone()), false).unwrap();
        assert_eq!(
            switched.agent,
            Agent::Panel {
                subcommand: "claude-app".into()
            }
        );
        assert!(switched.agent_args.is_empty());

        let mut typo = input(root, "5m");
        typo.agent = Some("claud".into());
        assert!(configured_task(root, typo, Some(original), false).is_err());
    }

    #[test]
    fn new_tasks_default_to_the_builtin_agent() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let task = configured_task(root, input(root, "5m"), None, false).unwrap();
        assert_eq!(task.agent, Agent::TexoAgent);
        assert!(task.agent.takes_permission());
    }
}
