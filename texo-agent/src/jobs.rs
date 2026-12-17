//! Detached, durable agent workers. Control is through a private Unix socket, never PID killing.
use crate::{
    config::Config,
    protocol::{Input, Mode, id},
    provider::Provider,
};
use anyhow::{Context, Result, bail};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    fs::OpenOptions,
    io::Write,
    os::unix::{
        fs::{OpenOptionsExt, PermissionsExt},
        process::CommandExt,
    },
    path::{Path, PathBuf},
    process::Stdio,
    time::Duration,
};
use tokio::io::{AsyncWriteExt, BufReader};

pub struct WorkerSettings {
    pub permission: Mode,
    pub max_rounds: usize,
    pub source_policy: crate::source_policy::Policy,
}

#[derive(Serialize, Deserialize)]
struct Spec {
    cwd: PathBuf,
    config: Config,
    prompt: String,
    permission: Mode,
    max_rounds: usize,
    #[serde(default)]
    checkpoint: Option<String>,
}
#[derive(Serialize, Deserialize, Clone)]
pub struct Status {
    pub id: String,
    pub state: String,
    pub prompt: String,
    pub pending: Option<Value>,
    pub last_message: String,
    pub pid: Option<u32>,
    #[serde(default)]
    pub outcome: Option<String>,
    #[serde(default)]
    pub updated_at_ms: u64,
    #[serde(default)]
    pub generation: u64,
    #[serde(default, skip_serializing_if="Option::is_none")]
    pub control_instance: Option<String>,
    #[serde(default, skip_serializing_if="Option::is_none")]
    pub control_version: Option<u32>,
    #[serde(default)]
    pub expected_outputs: Vec<String>,
    #[serde(default)]
    pub error: Option<String>,
}
pub fn root(session: &Path) -> PathBuf {
    std::env::var_os("TEXO_AGENT_TEAM_ROOT")
        .map(PathBuf::from)
        .unwrap_or_else(|| session.into())
}
pub fn is_worker() -> bool {
    std::env::var_os("TEXO_AGENT_WORKER").is_some()
}
/// Human control commands work in both the terminal and the native composer.
pub fn slash(text: &str) -> Result<Option<Input>> {
    let mut words = text.splitn(3, ' ');
    let command = words.next().unwrap_or("");
    if command == "/tasks" {
        return Ok(Some(Input::Task {
            action: "task_list".into(),
            arguments: json!({}),
        }));
    }
    if command != "/task" {
        return Ok(None);
    }
    let action = words
        .next()
        .context("Use /task status|stop|send|approve|deny|answer <task-id> ...")?;
    let mut args = words.next().unwrap_or("").splitn(2, ' ');
    let task = args
        .next()
        .filter(|s| !s.is_empty())
        .context("Missing task ID")?;
    let rest = args.next().unwrap_or("");
    let (name, value) = match action {
        "status" => ("task_status", json!({"task_id":task})),
        "stop" => ("task_stop", json!({"task_id":task})),
        "send" => ("task_send", json!({"task_id":task,"text":rest})),
        "approve" | "deny" => (
            "task_reply",
            json!({"task_id":task,"request_id":rest,"decision":if action=="approve"{"allow_once"}else{"deny"}}),
        ),
        "answer" => {
            let (request, text) = rest
                .split_once(' ')
                .context("Use /task answer <task-id> <request-id> <answer>")?;
            (
                "task_reply",
                json!({"task_id":task,"request_id":request,"answers":{"answer":text}}),
            )
        }
        _ => bail!("Unknown task command"),
    };
    Ok(Some(Input::Task {
        action: name.into(),
        arguments: value,
    }))
}
fn private_dir(path: &Path) -> Result<()> {
    std::fs::create_dir_all(path)?;
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o700))?;
    Ok(())
}
fn write_json(path: &Path, value: &impl Serialize) -> Result<()> {
    let temp = path.with_file_name(id(".write"));
    let mut file = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&temp)?;
    file.write_all(&serde_json::to_vec(value)?)?;
    file.sync_all()?;
    std::fs::rename(temp, path)?;
    Ok(())
}
fn job_dir(root: &Path, task: &str) -> Result<PathBuf> {
    if !task.starts_with("task-")
        || task.len() != 37
        || !task[5..].bytes().all(|b| b.is_ascii_hexdigit())
    {
        bail!("Invalid task ID");
    }
    let dir = root.join("tasks").join(task);
    if dir.is_symlink() {
        bail!("Task directory must not be a symlink");
    }
    Ok(dir)
}
fn socket(id: &str) -> Result<PathBuf> {
    let base = PathBuf::from("/tmp").join(format!("texo-agent-jobs-{}", unsafe { libc::getuid() }));
    if base.is_symlink() {
        bail!("Invalid task socket directory");
    }
    private_dir(&base)?;
    Ok(base.join(format!("{id}.sock")))
}
pub fn status(root: &Path, task: &str) -> Result<Status> {
    let dir = job_dir(root, task)?;
    let mut status: Status = serde_json::from_slice(&std::fs::read(dir.join("status.json"))?)?;
    let lock = OpenOptions::new()
        .read(true)
        .write(true)
        .open(dir.join("worker.lock"));
    if matches!(
        status.state.as_str(),
        "starting" | "running" | "waiting" | "idle"
    ) && lock.is_ok_and(|f| f.try_lock().is_ok())
    {
        status.state = "interrupted".into();
        status.pending = None;
    }
    Ok(status)
}
pub fn list(root: &Path) -> Result<Value> {
    let path = root.join("tasks");
    if !path.exists() {
        return Ok(json!({"ok":true,"tasks":[]}));
    }
    let mut tasks = vec![];
    for entry in std::fs::read_dir(path)?.take(1000) {
        let entry = entry?;
        if let Some(name) = entry.file_name().to_str()
            && let Ok(value) = status(root, name)
        {
            tasks.push(value);
        }
    }
    tasks.sort_by(|a, b| a.id.cmp(&b.id));
    Ok(json!({"ok":true,"tasks":tasks}))
}
/// User-selected parent policy controls workers. Legacy model-supplied modes
/// cannot silently downgrade Auto or elevate a manually approved parent.
fn worker_permission(parent: Mode, requested: Option<&Value>) -> Result<Mode> {
    match requested.and_then(Value::as_str) {
        Some("read-only") => Ok(Mode::ReadOnly),
        None | Some("inherit" | "default" | "accept-edits" | "auto") => {
            if matches!(parent, Mode::ReadOnly | Mode::Plan) {
                Ok(Mode::ReadOnly)
            } else {
                Ok(parent)
            }
        }
        _ => bail!("Task permission must be inherit or read-only"),
    }
}

/// Only the foreground owner may automatically stop its own session's workers.
/// Read runtime metadata, never infer ownership from model prose or a task ID alone.
pub fn owned_task(root: &Path, cwd: &Path, task: &str) -> Result<Value> {
    let dir = job_dir(root, task)?;
    let spec: Spec = serde_json::from_slice(&std::fs::read(dir.join("spec.json"))?)?;
    if spec.cwd != cwd || spec.checkpoint.is_none() {
        bail!("Task ownership does not match this workspace/session");
    }
    let state = status(root, task)?;
    Ok(
        json!({"task_id":task,"scope":"current_session","workspace":spec.cwd,
        "permission":spec.permission,"state":state.state,"checkpoint":spec.checkpoint}),
    )
}

pub fn model_status(root: &Path) -> Result<Vec<Value>> {
    let tasks = list(root)?;
    let mut tasks = tasks["tasks"]
        .as_array()
        .context("Invalid task list")?
        .iter()
        .collect::<Vec<_>>();
    // Keep active work visible even when many older workers remain in the session.
    tasks.sort_by_key(|t| {
        (
            !matches!(
                t["state"].as_str(),
                Some("starting" | "running" | "waiting")
            ),
            std::cmp::Reverse(t["updated_at_ms"].as_u64().unwrap_or(0)),
        )
    });
    let mut result = tasks
        .into_iter()
        .take(32)
        .map(|t| {
            json!({"task_id":t["id"],"state":t["state"],"outcome":t["outcome"],
            "error_excerpt":excerpt(t["error"].as_str().unwrap_or(""),320),
            "generation":t["generation"],
            "pending_type":t["pending"]["type"],"pending_tool":t["pending"]["name"],
            "prompt_excerpt":excerpt(t["prompt"].as_str().unwrap_or(""),320),
            "last_message_excerpt":excerpt(t["last_message"].as_str().unwrap_or(""),1200)})
        })
        .collect::<Vec<_>>();
    // The previews are untrusted model prose, not a replacement for task_status.
    // Account for JSON escaping and multibyte text, not just character counts.
    for index in (0..result.len()).rev() {
        if serde_json::to_vec(&result)?.len() <= 16 * 1024 {
            break;
        }
        result[index]
            .as_object_mut()
            .unwrap()
            .remove("last_message_excerpt");
        result[index]
            .as_object_mut()
            .unwrap()
            .remove("prompt_excerpt");
        result[index]
            .as_object_mut()
            .unwrap()
            .remove("error_excerpt");
        result[index]["details_omitted"] = true.into();
    }
    Ok(result)
}

fn excerpt(text: &str, limit: usize) -> String {
    let mut chars = text.chars();
    let mut result = chars.by_ref().take(limit).collect::<String>();
    if chars.next().is_some() {
        result.push_str(" [excerpt; use task_status for full details]");
    }
    result
}

fn now_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis()
        .min(u64::MAX as u128) as u64
}

/// Wait only for active execution. Approval/questions and terminal states return immediately.
async fn wait_status(root: &Path, task: &str, seconds: u64) -> Result<Value> {
    let deadline = tokio::time::Instant::now() + Duration::from_secs(seconds);
    loop {
        let current = status(root, task)?;
        let active = matches!(current.state.as_str(), "starting" | "running");
        let timed_out = active && seconds > 0 && tokio::time::Instant::now() >= deadline;
        if !active || seconds == 0 || timed_out {
            return Ok(json!({"ok":true,"task":current,"wait_timed_out":timed_out}));
        }
        tokio::time::sleep_until(
            deadline.min(tokio::time::Instant::now() + Duration::from_millis(100)),
        )
        .await;
    }
}

pub async fn start(
    root: &Path,
    cwd: &Path,
    provider: &Provider,
    config: &Config,
    args: &Value,
    checkpoint: &str,
    parent: WorkerSettings,
) -> Result<Value> {
    let prompt = args["prompt"]
        .as_str()
        .filter(|s| !s.trim().is_empty() && s.len() <= 32 * 1024)
        .context("Task prompt must be 1–32768 bytes")?;
    let permission = worker_permission(parent.permission, args.get("permission"))?;
    private_dir(&root.join("tasks"))?;
    let launch_lock = OpenOptions::new()
        .create(true)
        .truncate(false)
        .read(true)
        .write(true)
        .mode(0o600)
        .open(root.join("tasks/.launch.lock"))?;
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            match launch_lock.try_lock() {
                Ok(()) => break Ok::<(), anyhow::Error>(()),
                Err(std::fs::TryLockError::WouldBlock) => {
                    tokio::time::sleep(Duration::from_millis(20)).await
                }
                Err(e) => break Err(e.into()),
            }
        }
    })
    .await
    .context("Task launch lock timed out")??;
    let existing = list(root)?;
    if existing["tasks"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|t| {
            matches!(
                t["state"].as_str(),
                Some("starting" | "running" | "waiting" | "idle")
            )
        })
        .count()
        >= 16
    {
        bail!("At most 16 live task workers per session; stop unused workers first");
    }
    let task = id("task");
    let dir = job_dir(root, &task)?;
    private_dir(&dir)?;
    let mut config = config.clone();
    config.source_policy.intersect(&parent.source_policy);
    if !config.source_policy.memory {config.auto_memory=Some(false);config.memory_sources_auto=Some(false);config.memory_sources.clear();}

    // A worker inherits the live selection, not the most-used new-session default.
    config.recent_models.clear();
    config.recent_permission_modes.clear();
    config.account = provider.account.clone();
    if config.pinned && let Some(a) = &mut config.account { a.pool = None; }
    config.permission_review = provider.permission_review.clone();
    config.api_key = Some(provider.key.clone());
    config.model = Some(provider.model.clone());
    config.reasoning_effort = provider.reasoning_effort.clone();
    config.max_output_tokens = provider.max_output_tokens.and_then(std::num::NonZeroU32::new);
    config.model_efforts = provider.effort_catalog.clone();
    config.model_protocols = provider
        .protocol_catalog
        .iter()
        .filter_map(|(id, kind)| kind.map(|kind| (id.clone(), kind)))
        .collect();
    config
        .model_protocols
        .extend(provider.model_protocols.clone());
    config.model_contexts = provider.context_catalog.clone();
    config
        .model_contexts
        .extend(provider.context_overrides.clone());
    config.base_url = Some(provider.base_url.clone());
    config.provider = provider.kind;
    config.api_key_command = provider.key_command.clone();
    config.bearer_auth = provider.bearer_auth;
    let spec = Spec {
        cwd: cwd.into(),
        config,
        prompt: prompt.into(),
        permission,
        max_rounds: parent.max_rounds,
        checkpoint: Some(checkpoint.into()),
    };
    write_json(&dir.join("spec.json"), &spec)?;
    write_json(
        &dir.join("status.json"),
        &Status {
            id: task.clone(),
            state: "starting".into(),
            prompt: prompt.into(),
            pending: None,
            last_message: String::new(),
            pid: None,
            outcome: None,
            updated_at_ms: now_ms(),
            generation: 1,
            control_instance: None, control_version: None,
            expected_outputs: serde_json::from_value(
                args.get("expected_outputs").cloned().unwrap_or(json!([])),
            )?,
            error: None,
        },
    )?;
    let log = OpenOptions::new()
        .create_new(true)
        .write(true)
        .mode(0o600)
        .open(dir.join("worker.log"))?;
    let mut command = std::process::Command::new(std::env::current_exe()?);
    command
        .arg("--task-worker")
        .arg(&dir)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(log);
    unsafe {
        command.pre_exec(|| {
            if libc::setsid() == -1 {
                return Err(std::io::Error::last_os_error());
            }
            Ok(())
        });
    }
    let mut child = command.spawn().context("Cannot start task worker")?;
    // A detached OS thread reaps the daemon without keeping Tokio's runtime alive.
    std::thread::spawn(move || {
        let _ = child.wait();
    });
    drop(launch_lock);
    for _ in 0..100 {
        if socket(&task)?.exists() {
            return Ok(json!({"ok":true,"task_id":task,"permission":permission,"persistent":true}));
        }
        tokio::time::sleep(Duration::from_millis(30)).await;
    }
    bail!("Task worker did not start; inspect task worker.log. It was not retried.")
}
pub async fn control(root: &Path, task: &str, input: Value) -> Result<Value> {
    let current = status(root, task)?;
    if !matches!(
        current.state.as_str(),
        "running" | "waiting" | "idle" | "starting"
    ) {
        bail!("Task is not running ({})", current.state);
    }
    let mut connection = tokio::net::UnixStream::connect(socket(task)?)
        .await
        .context("Task control socket unavailable; command was not retried")?;
    connection
        .write_all(format!("{input}\n").as_bytes())
        .await?;
    let mut reader = BufReader::new(connection);
    let line = tokio::time::timeout(Duration::from_secs(5), crate::mcp::line(&mut reader, 65536))
        .await
        .context("Task reply timed out; delivery is uncertain and was not retried")??
        .context("Task closed connection")?;
    Ok(serde_json::from_str(&line)?)
}
pub fn approval_details(root: &Path, args: &Value) -> Result<Value> {
    let task = args["task_id"].as_str().context("Missing task ID")?;
    let current = status(root, task)?;
    let pending = current
        .pending
        .context("Task is not waiting for user input")?;
    let wanted = args["request_id"].as_str().context("Missing request ID")?;
    if pending["approval_id"] != wanted && pending["request_id"] != wanted {
        bail!("Stale task request");
    }
    Ok(pending)
}
pub async fn execute(root: &Path, name: &str, args: &Value) -> Result<Value> {
    if name == "task_list" {
        return list(root);
    }
    let task = args["task_id"].as_str().context("Missing task ID")?;
    match name {
        "task_status" => {
            let seconds = args.get("wait_seconds").map_or(Ok(0), |v| {
                v.as_u64()
                    .filter(|s| *s <= 30)
                    .context("wait_seconds must be an integer between 0 and 30")
            })?;
            wait_status(root, task, seconds).await
        }
        "task_send" => control(
            root,
            task,
            json!({"type":"prompt","text":args["text"].as_str().context("Missing task message")?}),
        )
        .await,
        "task_stop" => control(root, task, json!({"type":"stop"})).await,
        "task_reply" => {
            let pending = approval_details(root, args)?;
            if pending["type"] == "approval_required" {
                let decision = args["decision"].as_str().context("Missing decision")?;
                if !matches!(decision, "allow_once" | "deny") {
                    bail!("Task replies allow only allow_once or deny");
                }
                control(
                    root,
                    task,
                    json!({"type":"approval","approval_id":args["request_id"],"decision":decision}),
                )
                .await
            } else {
                control(root,task,json!({"type":"user_input","request_id":args["request_id"],"answers":args["answers"],"cancelled":false})).await
            }
        }
        _ => bail!("Unknown task operation"),
    }
}
pub fn control_receipt(root: &Path, request: &crate::task_control::Request) -> Result<Option<crate::task_control::Receipt>> {
    let dir=job_dir(root,&request.task_id)?;
    let found=crate::task_control::read(&dir,&request.request_id)?;
    anyhow::ensure!(found.as_ref().is_none_or(|r| &r.request==request),"Worker receipt identity mismatch");Ok(found)
}
pub async fn reliable_control(root: &Path, r: &crate::task_control::Request) -> Result<Value> {
    r.check_task(&status(root,&r.task_id)?)?;
    control(root,&r.task_id,json!({"type":"task_control","request":r})).await
}
pub async fn worker(dir: PathBuf) -> Result<()> {
    let dir = dir.canonicalize()?;
    let task = dir
        .file_name()
        .and_then(|p| p.to_str())
        .context("Invalid task directory")?
        .to_owned();
    let parent = dir
        .parent()
        .and_then(Path::parent)
        .context("Invalid task directory")?;
    if job_dir(parent, &task)? != dir {
        bail!("Invalid task path");
    }
    let lock = OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .mode(0o600)
        .open(dir.join("worker.lock"))?;
    lock.try_lock().context("Task worker already running")?;
    let spec: Spec = serde_json::from_slice(&std::fs::read(dir.join("spec.json"))?)?;
    let trace = crate::trace::Trace::open(&dir.join("supervisor"), &spec.config)?;
    write_json(&dir.join("config.json"), &spec.config)?;
    let path = socket(&task)?;
    if path.exists() {
        std::fs::remove_file(&path)?;
    }
    let listener = tokio::net::UnixListener::bind(&path)?;
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600))?;
    let control_instance=id("worker");
    let mut child = tokio::process::Command::new(std::env::current_exe()?);
    child
        .env("TEXO_AGENT_TEAM_ROOT", parent)
        .env("TEXO_AGENT_WORKER", "1")
        .env("TEXO_AGENT_CONTROL_INSTANCE", &control_instance);
    child
        .arg("--stdio")
        .arg("--config")
        .arg(dir.join("config.json"))
        .arg("--cwd")
        .arg(&spec.cwd)
        .arg("--home")
        .arg(dir.join("sessions"))
        .arg("--session")
        .arg("worker")
        .arg("--permission")
        .arg(serde_json::to_value(spec.permission)?.as_str().unwrap())
        .arg("--max-rounds")
        .arg(spec.max_rounds.to_string())
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);
    for name in [
        "TEXO_AGENT_PROVIDER",
        "TEXO_AGENT_PROFILE_ID",
        "TEXO_AGENT_API_KEY",
        "TEXO_AGENT_MODEL",
        "TEXO_AGENT_BASE_URL",
        "TEXO_AGENT_HOME",
        "OPENAI_API_KEY",
        "ANTHROPIC_API_KEY",
        "OPENCODE_API_KEY",
    ] {
        child.env_remove(name);
    }
    child.as_std_mut().process_group(0);
    let mut child = child.spawn()?;
    let stderr = crate::trace::CURRENT
        .scope(trace.clone(), async {
            crate::trace::stderr(child.stderr.take().unwrap(), "worker")
        })
        .await?;
    let _group = crate::tools::ProcessGroup(child.id().context("No task runtime PID")?);
    let mut input = child.stdin.take().unwrap();
    let mut output = BufReader::new(child.stdout.take().unwrap());
    let (events_tx, mut events_rx) = tokio::sync::mpsc::channel(32);
    tokio::spawn(async move {
        loop {
            let item = crate::mcp::line(&mut output, 18 * 1024 * 1024).await;
            match item {
                Ok(Some(line)) => {
                    if events_tx.send(Ok(line)).await.is_err() {
                        break;
                    }
                }
                Ok(None) => break,
                Err(e) => {
                    let _ = events_tx.send(Err(e)).await;
                    break;
                }
            }
        }
    });
    let previous = status(parent, &task)?;
    let generation = if previous.state == "starting" {
        previous.generation.max(1)
    } else {
        previous.generation.saturating_add(1)
    };
    let expected_outputs = previous.expected_outputs;
    let mut status = Status {
        id: task,
        state: "running".into(),
        prompt: spec.prompt.clone(),
        pending: None,
        last_message: String::new(),
        pid: Some(std::process::id()),
        outcome: None,
        updated_at_ms: now_ms(),
        generation,
        control_instance: Some(control_instance), control_version: Some(3),
        expected_outputs,
        error: None,
    };
    let mut log = OpenOptions::new()
        .create(true)
        .append(true)
        .mode(0o600)
        .open(dir.join("events.jsonl"))?;
    let mut control_log = OpenOptions::new()
        .create(true)
        .append(true)
        .mode(0o600)
        .open(dir.join("controls.jsonl"))?;
    write_json(&dir.join("status.json"), &status)?;
    input
        .write_all(format!("{}\n", json!({"type":"prompt","text":spec.prompt})).as_bytes())
        .await?;
    let mut stopping = false;
    let mut handled_stop = None;
    let mut stop_at = None;
    let result=async {
        loop {
            tokio::select! {
                line=events_rx.recv()=> {
                    let Some(line)=line else {break;};
                    let line=line?;
                    let event:Value=serde_json::from_str(&line)?;
                    log.write_all(line.as_bytes())?;log.sync_data()?;
                    if let Err(error)=crate::task_control::observe(&dir,&event,status.control_instance.as_deref().unwrap_or("")) {status.error=Some(format!("Control receipt unavailable: {error}"));}
                    if event["type"]=="user_message" && event["request_id"].as_str().is_some() {
                        if let Some(r)=crate::task_control::read(&dir,event["request_id"].as_str().unwrap())? {if r.request.action=="task_send" && r.phase=="confirmed" && r.request.task_instance==status.control_instance.clone().unwrap_or_default() && status.generation==r.request.task_generation {status.prompt=r.request.text.unwrap_or_default();status.generation=status.generation.saturating_add(1);}}
                    }
                    let changed = match event["type"].as_str() {
                        Some("turn_started")=>{status.state="running".into();status.pending=None;status.outcome=None;status.error=None;status.last_message.clear();true},
                        Some("approval_required"|"user_input_required")=>{status.state="waiting".into();status.pending=Some(event.clone());true},
                        Some("approval_resolved"|"user_input_resolved")=>{status.state="running".into();status.pending=None;true},
                        Some("assistant_message")=>{status.last_message=crate::tools::clip(event["text"].as_str().unwrap_or(""));true},
                        Some("turn_completed"|"turn_cancelled"|"turn_failed")=>{
                            status.state="idle".into();status.pending=None;
                            status.error=event["message"].as_str().map(|s| s.chars().take(2000).collect());
                            status.outcome=Some(event["stop_reason"].as_str().unwrap_or(event["type"].as_str().unwrap_or("unknown")).into());
                            if stopping {input.shutdown().await?;break;}
                            true
                        },
                        _=>false,
                    };
                    if changed {
                        status.updated_at_ms=now_ms();
                        write_json(&dir.join("status.json"),&status)?;
                    }
                },
                connection=listener.accept()=> {
                    let (connection,_)=connection?;
                    let mut reader=BufReader::new(connection);
                    let line=tokio::time::timeout(Duration::from_secs(5),crate::mcp::line(&mut reader,256*1024)).await;
                    let reply=async {
                        let raw:Value=serde_json::from_str(&line.context("Task input timeout")??.context("Empty task input")?)?;
                        if raw["type"]=="task_control" {
                            let r:crate::task_control::Request=serde_json::from_value(raw["request"].clone())?;
                            let (receipt,dispatched)=crate::task_control::deliver(&dir,&status,&r,&mut input).await?;
                            if dispatched && r.action=="task_stop" {handled_stop=Some(r.clone());stopping=true;stop_at=Some(tokio::time::Instant::now());}
                            return Ok(serde_json::to_value(receipt)?);
                        }
                        if raw["type"]=="stop" {
                            stopping=true;stop_at=Some(tokio::time::Instant::now());
                            if status.state=="idle" {input.shutdown().await?;} else {input.write_all(b"{\"type\":\"cancel\"}\n").await?;}
                            return Ok::<Value,anyhow::Error>(json!({"ok":true,"stopping":true}));
                        }
                        let parsed:Input=serde_json::from_value(raw.clone())?;
                        match &parsed {
                            Input::Prompt{text,..} if !text.is_empty() && text.len()<=32*1024=>{},
                            Input::Approval{approval_id,..} if status.pending.as_ref().is_some_and(|p|p["approval_id"]==approval_id.as_str())=>{},
                            Input::Answer{request_id,..} if status.pending.as_ref().is_some_and(|p|p["request_id"]==request_id.as_str())=>{},
                            _=>bail!("Task input is stale or not permitted"),
                        }
                        // Audit delivery intent. On crash uncertain inputs are never automatically replayed.
                        let mut audit=trace.redact(&serde_json::to_vec(&raw)?);audit.push(b'\n');
                        control_log.write_all(&audit)?;control_log.sync_data()?;
                        input.write_all(format!("{raw}\n").as_bytes()).await?;
                        let was_idle=status.state=="idle";
                        if let Input::Prompt{text,..}=&parsed {
                            status.prompt=text.clone();
                            status.generation=status.generation.saturating_add(1);
                            status.error=None;
                        }
                        if was_idle {
                            status.state="running".into();status.pending=None;
                            status.outcome=None;
                            if was_idle {status.last_message.clear();}
                        }
                        if was_idle || matches!(parsed,Input::Prompt{..}|Input::Approval{..}|Input::Answer{..}) {
                            status.updated_at_ms=now_ms();
                            write_json(&dir.join("status.json"),&status)?;
                        }
                        Ok(json!({"ok":true,"delivered":true}))
                    }.await.unwrap_or_else(|e|json!({"ok":false,"error":e.to_string()}));
                    reader.get_mut().write_all(format!("{reply}\n").as_bytes()).await?;
                    if stopping && status.state=="idle" {break;}
                },
                _=tokio::time::sleep(Duration::from_millis(200))=>{
                    if stop_at.is_some_and(|t|t.elapsed()>Duration::from_secs(5)) {break;}
                },
            }
        }
        Ok::<(),anyhow::Error>(())
    }.await;
    let _ = input.shutdown().await;
    let exited = match tokio::time::timeout(Duration::from_secs(3), child.wait()).await {
        Ok(Ok(_))=>true,
        _=>{let _=child.start_kill();matches!(tokio::time::timeout(Duration::from_secs(3),child.wait()).await,Ok(Ok(_)))},
    };
    let _ = tokio::time::timeout(Duration::from_secs(2), stderr).await;
    if let Err(error) = &result {
        status.error = Some(format!("{error:#}").chars().take(2000).collect());
    }
    status.state = if stopping { "stopped" } else { "interrupted" }.into();
    status.pending = None;
    status.updated_at_ms = now_ms();
    write_json(&dir.join("status.json"), &status)?;
    crate::task_control::finish_stops(&dir,status.control_instance.as_deref().unwrap_or(""),handled_stop.as_ref(),exited)?;
    let _ = std::fs::remove_file(path);
    result
}

/// Rewind must quiesce its linked durable workers before checking any after-image.
pub async fn stop_checkpoint(root: &Path, checkpoint: &str) -> Result<()> {
    let tasks = list(root)?;
    for task in tasks["tasks"].as_array().context("Invalid task list")? {
        let id = task["id"].as_str().context("Missing task ID")?;
        let spec: Spec =
            serde_json::from_slice(&std::fs::read(job_dir(root, id)?.join("spec.json"))?)?;
        if spec.checkpoint.as_deref() != Some(checkpoint) {
            continue;
        }
        if matches!(
            task["state"].as_str(),
            Some("running" | "waiting" | "idle" | "starting")
        ) {
            control(root, id, json!({"type":"stop"})).await?;
            tokio::time::timeout(Duration::from_secs(12), async {
                loop {
                    if !matches!(
                        status(root, id)?.state.as_str(),
                        "running" | "waiting" | "idle" | "starting"
                    ) {
                        return Ok::<(), anyhow::Error>(());
                    }
                    tokio::time::sleep(Duration::from_millis(50)).await;
                }
            })
            .await
            .context("Worker did not stop; rewind was not started")??;
        }
    }
    Ok(())
}

#[cfg(test)]
mod policy_tests {
    use super::*;
    fn fixture(root: &Path, n: usize, state: &str, updated: u64) -> std::fs::File {
        let id = format!("task-{n:032x}");
        let dir = job_dir(root, &id).unwrap();
        private_dir(&dir).unwrap();
        write_json(
            &dir.join("status.json"),
            &json!({
                "id":id,"state":state,"prompt":"required dependency",
                "pending":null,"last_message":"component ready; integration not tested",
                "pid":null,"outcome":"turn_completed","updated_at_ms":updated
            }),
        )
        .unwrap();
        let lock = OpenOptions::new()
            .create(true)
            .truncate(false)
            .read(true)
            .write(true)
            .open(dir.join("worker.lock"))
            .unwrap();
        lock.try_lock().unwrap();
        lock
    }

    #[test]
    fn model_context_preserves_results_and_prioritizes_active_then_recent_tasks() {
        let root = tempfile::tempdir().unwrap();
        let locks = (0..40)
            .map(|n| {
                fixture(
                    root.path(),
                    n,
                    if n == 0 { "running" } else { "idle" },
                    n as u64,
                )
            })
            .collect::<Vec<_>>();
        let values = model_status(root.path()).unwrap();
        assert_eq!(values.len(), 32);
        assert_eq!(values[0]["task_id"], format!("task-{:032x}", 0));
        assert_eq!(values[1]["task_id"], format!("task-{:032x}", 39));
        assert_eq!(values[1]["prompt_excerpt"], "required dependency");
        assert_eq!(
            values[1]["last_message_excerpt"],
            "component ready; integration not tested"
        );
        drop(locks);
    }

    #[test]
    fn model_context_bounds_escaped_unicode_and_keeps_legacy_status_compatible() {
        let root = tempfile::tempdir().unwrap();
        let locks = (0..32)
            .map(|n| fixture(root.path(), n, "idle", n as u64))
            .collect::<Vec<_>>();
        for n in 0..32 {
            let path = job_dir(root.path(), &format!("task-{n:032x}"))
                .unwrap()
                .join("status.json");
            let mut value: Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
            value["prompt"] = "界\u{0001}\"".repeat(2000).into();
            value["last_message"] = "界\u{0001}\"".repeat(6000).into();
            value.as_object_mut().unwrap().remove("updated_at_ms");
            write_json(&path, &value).unwrap();
        }
        let values = model_status(root.path()).unwrap();
        assert!(serde_json::to_vec(&values).unwrap().len() <= 16 * 1024);
        assert!(values.iter().any(|v| v["details_omitted"] == true));
        assert!(
            values
                .iter()
                .all(|v| v["task_id"].is_string() && v["state"] == "idle")
        );
        assert_eq!(
            status(root.path(), &format!("task-{:032x}", 0))
                .unwrap()
                .updated_at_ms,
            0
        );
        drop(locks);
    }

    #[tokio::test]
    async fn status_wait_returns_on_completion_approval_and_timeout() {
        let root = tempfile::tempdir().unwrap();
        let _lock = fixture(root.path(), 0, "running", 0);
        let id = format!("task-{:032x}", 0);
        let dir = job_dir(root.path(), &id).unwrap();
        let wait = wait_status(root.path(), &id, 2);
        let complete = async {
            tokio::time::sleep(Duration::from_millis(100)).await;
            let mut current = status(root.path(), &id).unwrap();
            current.state = "idle".into();
            write_json(&dir.join("status.json"), &current).unwrap();
        };
        let (result, _) = tokio::join!(wait, complete);
        assert_eq!(result.unwrap()["task"]["state"], "idle");
        let mut current = status(root.path(), &id).unwrap();
        current.state = "waiting".into();
        current.pending = Some(json!({"type":"approval_required"}));
        write_json(&dir.join("status.json"), &current).unwrap();
        let result = tokio::time::timeout(
            Duration::from_millis(100),
            wait_status(root.path(), &id, 30),
        )
        .await
        .unwrap()
        .unwrap();
        assert_eq!(result["task"]["pending"]["type"], "approval_required");
        assert_eq!(result["wait_timed_out"], false);
        current.state = "running".into();
        write_json(&dir.join("status.json"), &current).unwrap();
        assert_eq!(
            wait_status(root.path(), &id, 1).await.unwrap()["wait_timed_out"],
            true
        );
        assert_eq!(
            wait_status(root.path(), &id, 0).await.unwrap()["wait_timed_out"],
            false
        );
        assert!(
            execute(
                root.path(),
                "task_status",
                &json!({"task_id":id,"wait_seconds":31})
            )
            .await
            .is_err()
        );
    }

    #[test]
    fn worker_policy_is_selected_by_user_not_model() {
        for mode in [Mode::Auto, Mode::Default, Mode::AcceptEdits] {
            for request in [
                None,
                Some(json!("inherit")),
                Some(json!("auto")),
                Some(json!("default")),
                Some(json!("accept-edits")),
            ] {
                assert_eq!(worker_permission(mode, request.as_ref()).unwrap(), mode);
            }
            assert_eq!(
                worker_permission(mode, Some(&json!("read-only"))).unwrap(),
                Mode::ReadOnly
            );
        }
        assert_eq!(worker_permission(Mode::Plan, None).unwrap(), Mode::ReadOnly);
        assert!(worker_permission(Mode::Auto, Some(&json!("unsafe"))).is_err());
    }
}
