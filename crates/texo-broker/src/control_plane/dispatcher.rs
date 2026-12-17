//! Light-kernel event-driven control-plane auto-dispatcher (Mode A).
//! Sleeps with zero timers when disabled or dormant; invokes `texo internal-dispatch-select`
//! on demand for multi-host/provider selection and keeps lease/lifecycle authority in Broker.

use super::{Command, client, ha, locks, tasks};
use crate::lease_client::LeaseError;
use crate::server::Broker;
use anyhow::{Context, Result, bail, ensure};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, HashMap};
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use texo_layout::control_plane as cp;
use texo_proto::broker::{Envelope, Event, Request, Response};
use texo_proto::cleanup::{Action as CleanupAction, IsolationMode, IsolationSpec, PreparedIsolation};
use texo_proto::control_plane::ControlPlaneCommand;
use texo_proto::creation::Intent;
use texo_proto::RemoteStatus;
use texo_proto::{Liveness, SessionId, SessionKind, SessionState};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::UnixStream;
use tokio::process::Command as ProcessCommand;

const HA_RENEW_INTERVAL: Duration = Duration::from_secs(30);
const TASK_RENEW_INTERVAL: Duration = Duration::from_secs(40);
const ACTIVE_CHECK_INTERVAL: Duration = Duration::from_secs(5);
const IDLE_LEADER_GRACE: Duration = Duration::from_secs(60);
const BACKOFF_BASE_SECS: u64 = 30;
const BACKOFF_MAX_SECS: u64 = 300;
const SELECTOR_TIMEOUT: Duration = Duration::from_secs(45);

#[cfg(test)]
pub(crate) type SelectorFn = Arc<
    dyn Fn(Value) -> std::pin::Pin<Box<dyn std::future::Future<Output = Result<Value>> + Send>>
        + Send
        + Sync,
>;

#[cfg(test)]
pub(crate) type SpawnerFn = Arc<
    dyn Fn(
            &Broker,
            SessionKind,
            Option<String>,
            Intent,
            Option<String>,
        ) -> std::pin::Pin<Box<dyn std::future::Future<Output = Result<Response>> + Send>>
        + Send
        + Sync,
>;

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(default)]
pub(crate) struct AutoDispatchSettings {
    pub enabled: bool,
    pub accept_remote_dispatch: bool,
    pub scope_id: String,
    pub max_concurrent_tasks: usize,
    pub daily_dispatch_cap: u32,
    pub default_agent: String,
    pub default_isolation: String,
    pub allowed_workspaces: Vec<String>,
    pub router_policies: BTreeMap<String, Value>,
}

impl Default for AutoDispatchSettings {
    fn default() -> Self {
        Self {
            enabled: false,
            accept_remote_dispatch: false,
            scope_id: "global".into(),
            max_concurrent_tasks: 2,
            daily_dispatch_cap: 10,
            default_agent: "antigravity".into(),
            default_isolation: "cow".into(),
            allowed_workspaces: Vec::new(),
            router_policies: BTreeMap::new(),
        }
    }
}

impl AutoDispatchSettings {
    fn normalized(mut self) -> Self {
        self.max_concurrent_tasks = self.max_concurrent_tasks.clamp(1, 16);
        self.daily_dispatch_cap = self.daily_dispatch_cap.clamp(1, 500);
        if !matches!(self.default_isolation.as_str(), "cow" | "worktree" | "none") {
            self.default_isolation = "cow".into();
        }
        if self.default_agent.trim().is_empty() {
            self.default_agent = "antigravity".into();
        }
        if !texo_proto::control_plane::valid_id(&self.scope_id) {
            self.scope_id = "global".into();
        }
        self
    }
}

#[derive(Clone, Debug)]
pub(crate) struct TrackedTask {
    pub task_id: String,
    pub session_id: SessionId,
    pub fencing_token: i64,
    pub creation_request_id: String,
    pub effective_cwd: String,
    pub effective_agent: String,
    pub last_waiting: Option<String>,
    pub last_renew: Instant,
}

#[derive(Clone, Debug)]
pub(crate) struct BackoffEntry {
    pub until: Instant,
    pub attempts: u32,
    pub reason: String,
}

#[derive(Default)]
pub(crate) struct DispatcherState {
    pub tracked: Mutex<HashMap<String, TrackedTask>>,
    pub backoff: Mutex<HashMap<String, BackoffEntry>>,
    pub ha_role: Mutex<Option<ha::HaRole>>,
    pub idle_leader_since: Mutex<Option<Instant>>,
    pub last_ha_tick: Mutex<Option<Instant>>,
    pub dispatch_gate: tokio::sync::Mutex<()>,
    #[cfg(test)]
    pub selector: Mutex<Option<SelectorFn>>,
    #[cfg(test)]
    pub spawner: Mutex<Option<SpawnerFn>>,
    #[cfg(test)]
    pub passes: std::sync::atomic::AtomicUsize,
}

#[derive(Clone, Debug, Deserialize)]
struct DispatchAcceptSpec {
    task_id: String,
    expected_fence: i64,
    cwd: PathBuf,
    agent: String,
    #[serde(default)]
    model: Option<String>,
    #[serde(default)]
    isolation: Option<String>,
}

enum CandidateResolution {
    Ready(Vec<(String, PathBuf)>),
    Deferred(&'static str),
    MissingBinding,
}

fn local_execution_excluded() -> bool {
    let system = rustix::system::uname();
    texo_proto::control_plane::execution_host_excluded(&system.nodename().to_string_lossy())
}

fn truncate_utf8(s: &str, max_bytes: usize) -> String {
    if s.len() <= max_bytes {
        return s.to_owned();
    }
    let mut end = max_bytes;
    while end > 0 && !s.is_char_boundary(end) {
        end -= 1;
    }
    let mut out = s[..end].to_owned();
    out.push('…');
    out
}

fn op_request_id(tag: &str, task_id: &str, fence: i64) -> String {
    format!("disp:{tag}:{task_id}:{fence}")
}

fn is_valid_agent_name(agent: &str) -> bool {
    matches!(
        agent,
        "texo-agent"
            | "codex"
            | "claude"
            | "antigravity"
            | "opencode"
            | "deepseek"
            | "minimax"
            | "kimi"
            | "grok"
    )
}

fn agent_stream_command(agent: &str) -> Result<Vec<String>> {
    ensure!(is_valid_agent_name(agent), "Unsupported agent: {agent}");
    let texo = crate::hosts::texo_binary();
    if agent == "texo-agent" {
        let sibling = texo.with_file_name("texo-agent");
        let exe = if sibling.is_file() {
            sibling.display().to_string()
        } else {
            "texo-agent".into()
        };
        return Ok(vec![exe, "--stdio".into()]);
    }
    Ok(vec![texo.display().to_string(), format!("{agent}-app")])
}

fn safe_source_cwd(cwd: &Path) -> Result<()> {
    ensure!(cwd.is_absolute() && cwd.is_dir(), "Task directory does not exist: {}", cwd.display());
    let home = crate::hosts::home_dir();
    ensure!(
        cwd != home && cwd != Path::new("/"),
        "Refusing to dispatch in home or filesystem root: {}",
        cwd.display()
    );
    Ok(())
}

async fn run_selector_subprocess(payload: Value) -> Result<Value> {
    let exe = crate::hosts::texo_binary();
    let mut child = ProcessCommand::new(exe)
        .arg("internal-dispatch-select")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true)
        .spawn()
        .context("Failed to spawn texo internal-dispatch-select")?;
    if let Some(mut stdin) = child.stdin.take() {
        let bytes = serde_json::to_vec(&payload)?;
        stdin.write_all(&bytes).await?;
        stdin.shutdown().await?;
    }
    let output = tokio::time::timeout(SELECTOR_TIMEOUT, child.wait_with_output())
        .await
        .context("dispatch-select timed out")??;
    if !output.status.success() {
        let err = String::from_utf8_lossy(&output.stderr);
        bail!("dispatch-select failed ({}): {}", output.status, err.trim());
    }
    serde_json::from_slice(&output.stdout).context("Invalid dispatch-select JSON output")
}

fn sanitize_short_title(title: &str) -> String {
    let cleaned = texo_proto::model::sanitize_title(title);
    if cleaned.is_empty() {
        "自动任务".into()
    } else {
        cleaned
    }
}

fn build_delivery_prompt(task: &Value) -> String {
    let prompt = task["prompt"].as_str().unwrap_or("").trim();
    let review_note = task["review_note"].as_str().map(str::trim).filter(|s| !s.is_empty());
    let Some(note) = review_note else {
        return prompt.to_owned();
    };
    let history: Vec<&str> = task["history_sessions"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(Value::as_str)
        .collect();
    if history.is_empty() {
        format!("[打回重做] 审阅意见：{note}\n\n原始任务：\n{prompt}")
    } else {
        format!(
            "[打回重做] 审阅意见：{note}\n关联历史会话：{}\n\n原始任务：\n{prompt}",
            history.join(", ")
        )
    }
}

impl Broker {
    fn broker_root(&self) -> Result<&Path> {
        self.state_path.parent().context("broker root unavailable")
    }

    async fn auto_dispatch_settings(&self) -> Result<AutoDispatchSettings> {
        let engine = self.settings_engine.clone();
        let (value, _) = tokio::task::spawn_blocking(move || engine.get()).await??;
        let parsed = value
            .get("auto_dispatch")
            .cloned()
            .map(serde_json::from_value::<AutoDispatchSettings>)
            .transpose()?
            .unwrap_or_default()
            .normalized();
        Ok(parsed)
    }

    async fn cp_cmd(&self, op: &str, request_id: &str, args: Value) -> Result<Value> {
        let root = self.broker_root()?;
        let node = self.creation_scope()?;
        let cmd = Command {
            v: 1,
            request_id: request_id.into(),
            op: op.into(),
            args,
        };
        let mut last_err = None;
        for attempt in 0..4 {
            match super::command(root, &node, &cmd).await {
                Ok(value) => {
                    self.sync_engine().local_control_plane_changed();
                    return Ok(value);
                }
                Err(err) => {
                    let msg = format!("{err:#}");
                    if msg.contains("control plane busy") && attempt < 3 {
                        tokio::time::sleep(Duration::from_millis(50)).await;
                        last_err = Some(err);
                        continue;
                    }
                    self.sync_engine().local_control_plane_changed();
                    return Err(err);
                }
            }
        }
        Err(last_err.unwrap_or_else(|| anyhow::anyhow!("control plane busy")))
    }

    #[cfg(test)]
    pub(crate) fn set_dispatch_selector(&self, selector: SelectorFn) {
        *self.dispatcher.selector.lock().unwrap_or_else(|e| e.into_inner()) = Some(selector);
    }

    #[cfg(test)]
    pub(crate) fn set_dispatch_spawner(&self, spawner: SpawnerFn) {
        *self.dispatcher.spawner.lock().unwrap_or_else(|e| e.into_inner()) = Some(spawner);
    }

    #[cfg(test)]
    pub(crate) fn dispatch_passes(&self) -> usize {
        self.dispatcher
            .passes
            .load(std::sync::atomic::Ordering::Relaxed)
    }

    pub(crate) async fn dispatcher_status(&self) -> Result<Value> {
        let root = self.broker_root()?;
        let settings = self.auto_dispatch_settings().await?;
        let daily_dispatched = super::daily_dispatch_count(root)?;
        let ha_role = self
            .dispatcher
            .ha_role
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone();
        let tracked: Vec<Value> = self
            .dispatcher
            .tracked
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .values()
            .map(|t| {
                json!({
                    "task_id": t.task_id,
                    "session_id": t.session_id,
                    "fencing_token": t.fencing_token,
                    "creation_request_id": t.creation_request_id,
                    "effective_cwd": t.effective_cwd,
                    "effective_agent": t.effective_agent,
                    "waiting_reason": t.last_waiting,
                })
            })
            .collect();
        let now = Instant::now();
        let deferred: Vec<Value> = self
            .dispatcher
            .backoff
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .iter()
            .filter(|(_, entry)| entry.until > now)
            .map(|(task_id, entry)| {
                json!({
                    "task_id": task_id,
                    "reason": entry.reason,
                    "attempts": entry.attempts,
                    "retry_in_secs": entry.until.saturating_duration_since(now).as_secs(),
                })
            })
            .collect();
        let dormant = !settings.enabled
            || (ha_role.is_none() && tracked.is_empty() && deferred.is_empty());
        Ok(json!({
            "enabled": settings.enabled,
            "accept_remote_dispatch": settings.accept_remote_dispatch,
            "scope_id": settings.scope_id,
            "max_concurrent_tasks": settings.max_concurrent_tasks,
            "daily_dispatch_cap": settings.daily_dispatch_cap,
            "daily_dispatched": daily_dispatched,
            "default_agent": settings.default_agent,
            "default_isolation": settings.default_isolation,
            "ha_role": ha_role,
            "dormant": dormant,
            "active_tracked": tracked.len(),
            "tracked_tasks": tracked,
            "deferred": deferred,
        }))
    }

    pub(crate) async fn dispatcher_tick(&self) -> Result<Value> {
        let _gate = self.dispatcher.dispatch_gate.lock().await;
        self.dispatch_pass_once().await?;
        self.dispatcher_status().await
    }

    pub(crate) async fn handle_dispatch_accept(&self, command: &ControlPlaneCommand) -> Result<Value> {
        let spec: DispatchAcceptSpec =
            serde_json::from_value(command.args.clone()).context("Invalid dispatch.accept payload")?;
        let task = self.execute_dispatched_task(spec, true).await?;
        self.dispatch_wake.notify_one();
        Ok(task)
    }

    pub(crate) async fn run_auto_dispatcher(self: Arc<Self>) {
        let mut events = self.events.subscribe();
        let mut was_enabled = false;
        loop {
            let settings = match self.auto_dispatch_settings().await {
                Ok(s) => s,
                Err(error) => {
                    tracing::warn!(%error, "Failed to read auto_dispatch settings");
                    tokio::time::sleep(Duration::from_secs(5)).await;
                    continue;
                }
            };
            let has_tracked = !self
                .dispatcher
                .tracked
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .is_empty();

            if !settings.enabled && !has_tracked {
                was_enabled = false;
                self.release_leader_if_held(&settings).await;
                loop {
                    tokio::select! {
                        _ = self.dispatch_wake.notified() => break,
                        event = events.recv() => match event {
                            Ok(Event::SettingsChanged { .. })
                            | Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => break,
                            Ok(_) => {}
                            Err(tokio::sync::broadcast::error::RecvError::Closed) => return,
                        }
                    }
                }
                continue;
            }

            if settings.enabled && !was_enabled {
                was_enabled = true;
                if let (Ok(root), Ok(node)) = (self.broker_root(), self.creation_scope()) {
                    let _ = ha::resume_candidate(root, &settings.scope_id, &node).await;
                }
                if let Err(error) = self.reconcile_startup().await {
                    tracing::warn!(%error, "Auto-dispatch startup reconciliation warning");
                }
            }

            {
                let _gate = self.dispatcher.dispatch_gate.lock().await;
                #[cfg(test)]
                self.dispatcher
                    .passes
                    .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                if let Err(error) = self.dispatch_pass_once().await {
                    tracing::warn!(%error, "Auto-dispatch pass error");
                }
            }

            let (queued_count, global_running_count) = self.queue_counts().unwrap_or((0, 0));
            let tracked_snapshot: Vec<(SessionId, Instant)> = self
                .dispatcher
                .tracked
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .values()
                .map(|t| (t.session_id.clone(), t.last_renew))
                .collect();
            let has_tracked = !tracked_snapshot.is_empty();

            if queued_count == 0 && global_running_count == 0 && !has_tracked {
                let holding_leader = matches!(
                    *self.dispatcher.ha_role.lock().unwrap_or_else(|e| e.into_inner()),
                    Some(ha::HaRole::Leader { .. })
                );
                if holding_leader {
                    let idle_since = {
                        let mut slot = self
                            .dispatcher
                            .idle_leader_since
                            .lock()
                            .unwrap_or_else(|e| e.into_inner());
                        *slot.get_or_insert_with(Instant::now)
                    };
                    if idle_since.elapsed() >= IDLE_LEADER_GRACE {
                        self.release_leader_if_held(&settings).await;
                    } else {
                        let deadline = tokio::time::Instant::from_std(idle_since + IDLE_LEADER_GRACE);
                        self.wait_with_deadline(&mut events, &[], Some(deadline)).await;
                        continue;
                    }
                }
                // Zero-timer infinite dormancy while queue & tracked tasks are empty.
                self.wait_with_deadline(&mut events, &[], None).await;
                continue;
            }

            *self
                .dispatcher
                .idle_leader_since
                .lock()
                .unwrap_or_else(|e| e.into_inner()) = None;

            let now = Instant::now();
            let mut next_wake = now + Duration::from_secs(30);
            if settings.enabled && (queued_count > 0 || global_running_count > 0) {
                let ha_due = self
                    .dispatcher
                    .last_ha_tick
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .map_or(now, |t| t + HA_RENEW_INTERVAL);
                next_wake = next_wake.min(ha_due);
            }
            if has_tracked {
                next_wake = next_wake.min(now + ACTIVE_CHECK_INTERVAL);
                if let Some(earliest_renew) = tracked_snapshot
                    .iter()
                    .map(|(_, last)| *last + TASK_RENEW_INTERVAL)
                    .min()
                {
                    next_wake = next_wake.min(earliest_renew);
                }
            }
            if queued_count > 0
                && let Some(earliest_backoff) = self
                    .dispatcher
                    .backoff
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .values()
                    .map(|b| b.until)
                    .filter(|u| *u > now)
                    .min()
            {
                next_wake = next_wake.min(earliest_backoff);
            }
            let tracked_ids: Vec<SessionId> = tracked_snapshot.into_iter().map(|(id, _)| id).collect();
            self.wait_with_deadline(
                &mut events,
                &tracked_ids,
                Some(tokio::time::Instant::from_std(next_wake)),
            )
            .await;
        }
    }

    async fn wait_with_deadline(
        &self,
        events: &mut tokio::sync::broadcast::Receiver<Event>,
        tracked_ids: &[SessionId],
        deadline: Option<tokio::time::Instant>,
    ) {
        let relevant = |ev: Event| match ev {
            Event::ControlPlaneChanged { .. } | Event::SettingsChanged { .. } => Some(true),
            Event::RemoteChanged { remote } if remote.state.is_up() => Some(false),
            Event::SessionChanged { session } if tracked_ids.contains(&session.id) => Some(false),
            Event::SessionRemoved { session } if tracked_ids.contains(&session) => Some(false),
            _ => None,
        };
        let debounce_cp = |is_cp: bool| async move {
            if is_cp {
                tokio::time::sleep(Duration::from_millis(200)).await;
            }
        };
        match deadline {
            Some(at) => {
                loop {
                    tokio::select! {
                        _ = tokio::time::sleep_until(at) => break,
                        _ = self.dispatch_wake.notified() => break,
                        event = events.recv() => match event {
                            Ok(ev) => if let Some(is_cp) = relevant(ev) { debounce_cp(is_cp).await; break; }
                            Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => break,
                            Err(tokio::sync::broadcast::error::RecvError::Closed) => break,
                        }
                    }
                }
            }
            None => {
                loop {
                    tokio::select! {
                        _ = self.dispatch_wake.notified() => break,
                        event = events.recv() => match event {
                            Ok(ev) => if let Some(is_cp) = relevant(ev) { debounce_cp(is_cp).await; break; }
                            Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => break,
                            Err(tokio::sync::broadcast::error::RecvError::Closed) => break,
                        }
                    }
                }
            }
        }
    }

    async fn release_leader_if_held(&self, settings: &AutoDispatchSettings) {
        let was_leader = matches!(
            *self.dispatcher.ha_role.lock().unwrap_or_else(|e| e.into_inner()),
            Some(ha::HaRole::Leader { .. })
        );
        if was_leader
            && let (Ok(root), Ok(node)) = (self.broker_root(), self.creation_scope())
            && let Ok(Some(c)) = client(root)
        {
            let _ = ha::release_idle_leader(root, &c, &settings.scope_id, &node).await;
        }
        *self.dispatcher.ha_role.lock().unwrap_or_else(|e| e.into_inner()) = None;
        *self
            .dispatcher
            .idle_leader_since
            .lock()
            .unwrap_or_else(|e| e.into_inner()) = None;
        *self
            .dispatcher
            .last_ha_tick
            .lock()
            .unwrap_or_else(|e| e.into_inner()) = None;
    }

    fn queue_counts(&self) -> Result<(usize, usize)> {
        let root = self.broker_root()?;
        if !texo_layout::host::host_dir(root)
            .join("control-plane.sqlite3")
            .is_file()
        {
            return Ok((0, 0));
        }
        let queued = cp::list(root, "task", Some("queued"), None)?
            .as_array()
            .map_or(0, Vec::len);
        let running = cp::list(root, "task", Some("running"), None)?
            .as_array()
            .map_or(0, Vec::len);
        Ok((queued, running))
    }

    async fn reconcile_startup(&self) -> Result<()> {
        let root = self.broker_root()?;
        let node = self.creation_scope()?;
        if texo_layout::host::host_dir(root)
            .join("control-plane.sqlite3")
            .is_file()
        {
            let running = cp::list(root, "task", Some("running"), None)?
                .as_array()
                .cloned()
                .unwrap_or_default();
            for task in running {
                if task["runner_node"] != node {
                    continue;
                }
                let Some(task_id) = task["entity_id"].as_str() else { continue };
                let fence = task["fencing_token"].as_i64().unwrap_or(0);
                if let Some(session_raw) = task["session_id"].as_str() {
                    let session_id = SessionId::from_raw(session_raw);
                    let renewed = tasks::renew_lease(root, &node, task_id, fence)
                        .await
                        .unwrap_or(false);
                    let alive = self
                        .lock()
                        .sessions()
                        .iter()
                        .find(|s| s.id == session_id)
                        .is_some_and(|s| !s.archived && !matches!(s.state, SessionState::Exited { .. }));
                    let completed = self
                        .supervision_state(&session_id)
                        .await
                        .ok()
                        .is_some_and(|obs| obs["status"] == "completed");
                    if renewed && (alive || completed) {
                        self.dispatcher.tracked.lock().unwrap_or_else(|e| e.into_inner()).insert(
                            task_id.to_owned(),
                            TrackedTask {
                                task_id: task_id.to_owned(),
                                session_id,
                                fencing_token: fence,
                                creation_request_id: task["creation_request_id"]
                                    .as_str()
                                    .unwrap_or_default()
                                    .to_owned(),
                                effective_cwd: task["effective_cwd"]
                                    .as_str()
                                    .unwrap_or_default()
                                    .to_owned(),
                                effective_agent: task["effective_agent"]
                                    .as_str()
                                    .unwrap_or_default()
                                    .to_owned(),
                                last_waiting: task["waiting_reason"].as_str().map(str::to_owned),
                                last_renew: Instant::now(),
                            },
                        );
                    } else {
                        let _ = self
                            .cp_cmd(
                                "task.mark_attention",
                                &op_request_id("rec-lost", task_id, fence),
                                json!({
                                    "id": task_id,
                                    "attention_reason": if renewed { "session_exited_before_completion" } else { "lease_lost_during_restart" },
                                    "fencing_token": fence,
                                    "release_lease": renewed,
                                }),
                            )
                            .await;
                    }
                    continue;
                }
                if let Some(creation_id) = task["creation_request_id"].as_str() {
                    let receipt = self.creation_receipt(creation_id).ok().flatten();
                    let found = receipt.and_then(|r| {
                        self.lock()
                            .sessions()
                            .iter()
                            .find(|s| s.id == r.session && !s.archived)
                            .cloned()
                    });
                    if let Some(session) = found {
                        let _ = self
                            .cp_cmd(
                                "task.bind_session",
                                &op_request_id("rec-bind", task_id, fence),
                                json!({
                                    "id": task_id,
                                    "fencing_token": fence,
                                    "session_id": session.id,
                                }),
                            )
                            .await;
                        let _ = super::clear_dispatch_reservation(root, task_id, fence);
                        let read = crate::agent_control::run(
                            root,
                            &session.id,
                            self.host_socket(&session.id).ok().as_deref(),
                            &self.agent_history,
                            &self.agent_sending,
                            texo_proto::agent_session::Action::Read {
                                request_id: Some(creation_id.into()),
                            },
                        )
                        .await;
                        let accepted = read
                            .as_ref()
                            .is_ok_and(|v| v["accepted"] == true || v["status"] == "completed");
                        if accepted && tasks::renew_lease(root, &node, task_id, fence).await.unwrap_or(false) {
                            self.dispatcher.tracked.lock().unwrap_or_else(|e| e.into_inner()).insert(
                                task_id.to_owned(),
                                TrackedTask {
                                    task_id: task_id.to_owned(),
                                    session_id: session.id,
                                    fencing_token: fence,
                                    creation_request_id: creation_id.to_owned(),
                                    effective_cwd: task["effective_cwd"].as_str().unwrap_or_default().to_owned(),
                                    effective_agent: task["effective_agent"].as_str().unwrap_or_default().to_owned(),
                                    last_waiting: None,
                                    last_renew: Instant::now(),
                                },
                            );
                        } else {
                            let _ = self
                                .cp_cmd(
                                    "task.mark_attention",
                                    &op_request_id("rec-deliv", task_id, fence),
                                    json!({
                                        "id": task_id,
                                        "attention_reason": "dispatch_interrupted_before_delivery",
                                        "fencing_token": fence,
                                        "release_lease": true,
                                    }),
                                )
                                .await;
                        }
                    } else {
                        let _ = self
                            .cp_cmd(
                                "task.mark_attention",
                                &op_request_id("rec-confirm", task_id, fence),
                                json!({
                                    "id": task_id,
                                    "attention_reason": "dispatch_interrupted_before_confirm",
                                    "fencing_token": fence,
                                    "release_lease": true,
                                }),
                            )
                            .await;
                        let _ = super::clear_dispatch_reservation(root, task_id, fence);
                    }
                }
            }
        }
        for (task_id, fence, _) in super::pending_dispatch_reservations(root)? {
            let item = cp::get(root, "task", &task_id).unwrap_or(Value::Null);
            if item["status"] != "running" {
                let _ = super::clear_dispatch_reservation(root, &task_id, fence);
            }
        }
        Ok(())
    }

    pub(crate) async fn dispatch_pass_once(&self) -> Result<()> {
        let settings = self.auto_dispatch_settings().await?;
        let root = self.broker_root()?;
        let node = self.creation_scope()?;

        self.check_tracked_tasks().await;

        if !settings.enabled || local_execution_excluded() {
            return Ok(());
        }

        let (queued_count, global_running_count) = self.queue_counts()?;
        if queued_count == 0 && global_running_count == 0 {
            return Ok(());
        }

        let lease_client = client(root)?;
        let role = ha::ha_tick(root, lease_client.as_ref(), &settings.scope_id, &node, 60).await?;
        *self.dispatcher.ha_role.lock().unwrap_or_else(|e| e.into_inner()) = Some(role.clone());
        *self.dispatcher.last_ha_tick.lock().unwrap_or_else(|e| e.into_inner()) = Some(Instant::now());

        if !role.can_dispatch() || queued_count == 0 {
            return Ok(());
        }

        let mut queued = cp::list(root, "task", Some("queued"), None)?
            .as_array()
            .cloned()
            .unwrap_or_default();
        queued.sort_by(|a, b| {
            let pa = a["priority"].as_u64().unwrap_or(1);
            let pb = b["priority"].as_u64().unwrap_or(1);
            let ca = a["created_ms"].as_i64().unwrap_or(0);
            let cb = b["created_ms"].as_i64().unwrap_or(0);
            let ia = a["entity_id"].as_str().unwrap_or("");
            let ib = b["entity_id"].as_str().unwrap_or("");
            pa.cmp(&pb).then(ca.cmp(&cb)).then(ia.cmp(ib))
        });

        for task in queued {
            let Some(task_id) = task["entity_id"].as_str().map(str::to_owned) else {
                continue;
            };
            let ws = task["workspace"].as_str().unwrap_or("");
            if !settings.allowed_workspaces.is_empty()
                && !settings.allowed_workspaces.iter().any(|w| w == ws)
            {
                continue;
            }
            let now = Instant::now();
            if let Some(entry) = self
                .dispatcher
                .backoff
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .get(&task_id)
                .filter(|b| b.until > now)
            {
                let _ = entry;
                continue;
            }

            let expected_fence = task["fencing_token"].as_i64().unwrap_or(0) + 1;
            let isolation = task["constraints"]["isolation"]
                .as_str()
                .map(str::to_owned)
                .unwrap_or_else(|| settings.default_isolation.clone());

            match self.resolve_candidate_cwds(&task, &settings) {
                CandidateResolution::MissingBinding => {
                    let _ = self
                        .cp_cmd(
                            "task.mark_attention",
                            &op_request_id("nocwd", &task_id, expected_fence),
                            json!({
                                "id": task_id,
                                "attention_reason": "missing_project_cwd_binding",
                                "dispatch_error": "Workspace or folder has no bound project directory on any candidate machine.",
                            }),
                        )
                        .await;
                }
                CandidateResolution::Deferred(reason) => {
                    self.record_backoff(&task_id, reason, None);
                }
                CandidateResolution::Ready(candidates) => {
                    let selected = self.select_candidate(&task, &settings, &candidates).await;
                    match selected {
                        Ok(Some((machine, agent, model, source_cwd))) => {
                            let spec = DispatchAcceptSpec {
                                task_id: task_id.clone(),
                                expected_fence,
                                cwd: source_cwd,
                                agent,
                                model,
                                isolation: Some(isolation),
                            };
                            let outcome = if machine == "local" {
                                self.execute_dispatched_task(spec, false).await
                            } else {
                                self.delegate_remote(&machine, &spec).await
                            };
                            match outcome {
                                Ok(_) => {
                                    self.dispatcher
                                        .backoff
                                        .lock()
                                        .unwrap_or_else(|e| e.into_inner())
                                        .remove(&task_id);
                                }
                                Err(error) => {
                                    self.record_backoff(
                                        &task_id,
                                        &truncate_utf8(&format!("{error:#}"), 200),
                                        None,
                                    );
                                }
                            }
                        }
                        Ok(None) => {
                            // Reason/retry_after already recorded inside select_candidate.
                        }
                        Err(error) => {
                            self.record_backoff(
                                &task_id,
                                &truncate_utf8(&format!("{error:#}"), 200),
                                None,
                            );
                        }
                    }
                }
            }
        }
        Ok(())
    }

    fn record_backoff(&self, task_id: &str, reason: &str, retry_after_secs: Option<u64>) {
        let mut map = self
            .dispatcher
            .backoff
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let attempts = map.get(task_id).map_or(0, |b| b.attempts).saturating_add(1);
        let exp = BACKOFF_BASE_SECS.saturating_mul(1_u64 << (attempts - 1).min(4)).min(BACKOFF_MAX_SECS);
        let delay_secs = retry_after_secs.map_or(exp, |s| s.clamp(10, BACKOFF_MAX_SECS));
        map.insert(
            task_id.to_owned(),
            BackoffEntry {
                until: Instant::now() + Duration::from_secs(delay_secs),
                attempts,
                reason: reason.to_owned(),
            },
        );
    }

    fn is_self_machine(&self, name: &str, remotes: &[RemoteStatus]) -> bool {
        name == "local"
            || remotes.iter().any(|r| r.is_self && r.spec.name == name)
            || self.creation_scope().is_ok_and(|scope| scope == name)
    }

    fn resolve_candidate_cwds(
        &self,
        task: &Value,
        settings: &AutoDispatchSettings,
    ) -> CandidateResolution {
        let constraints = &task["constraints"];
        let explicit_machine = constraints["machine"].as_str().map(str::trim).filter(|s| !s.is_empty());
        let explicit_cwd = constraints["cwd"].as_str().map(str::trim).filter(|s| !s.is_empty());
        let remotes = self.remotes.list();

        if let (Some(machine), Some(cwd)) = (explicit_machine, explicit_cwd) {
            if self.is_self_machine(machine, &remotes) {
                return CandidateResolution::Ready(vec![("local".into(), PathBuf::from(cwd))]);
            }
            if remotes.iter().any(|r| r.spec.name == machine && !r.is_self && r.state.is_up()) {
                return CandidateResolution::Ready(vec![(machine.to_owned(), PathBuf::from(cwd))]);
            }
            if remotes.iter().any(|r| r.spec.name == machine && !r.is_self) {
                return CandidateResolution::Deferred("target_machine_offline");
            }
            return CandidateResolution::MissingBinding;
        }

        let Ok((layout_root, _)) = self.layout_engine.query() else {
            return CandidateResolution::Deferred("layout_unavailable");
        };
        let ws_id = task["workspace"].as_str().unwrap_or("");
        let Some(ws) = layout_root["list"]
            .as_array()
            .and_then(|list| list.iter().find(|w| w["id"] == ws_id))
        else {
            return CandidateResolution::MissingBinding;
        };
        let folder = task["folder"].as_str().filter(|s| !s.trim().is_empty());
        let ws_layout = &ws["layout"];

        if let Some(machine) = explicit_machine {
            if self.is_self_machine(machine, &remotes) {
                let resolved = texo_layout::context::resolve(ws_layout, ws, folder, "local");
                let Some(cwd) = resolved["cwd"].as_str().filter(|s| !s.is_empty()) else {
                    return CandidateResolution::MissingBinding;
                };
                return CandidateResolution::Ready(vec![("local".into(), PathBuf::from(cwd))]);
            }
            let resolved = texo_layout::context::resolve(ws_layout, ws, folder, machine);
            let Some(cwd) = resolved["cwd"].as_str().filter(|s| !s.is_empty()) else {
                return CandidateResolution::MissingBinding;
            };
            if !remotes.iter().any(|r| r.spec.name == machine && !r.is_self && r.state.is_up()) {
                return if remotes.iter().any(|r| r.spec.name == machine && !r.is_self) {
                    CandidateResolution::Deferred("target_machine_offline")
                } else {
                    CandidateResolution::MissingBinding
                };
            }
            return CandidateResolution::Ready(vec![(machine.to_owned(), PathBuf::from(cwd))]);
        }

        let mut ready = Vec::new();
        let mut any_bound_offline = false;
        if settings.enabled && !local_execution_excluded() {
            let local = texo_layout::context::resolve(ws_layout, ws, folder, "local");
            if let Some(cwd) = local["cwd"].as_str().filter(|s| !s.is_empty()) {
                ready.push(("local".into(), PathBuf::from(cwd)));
            }
        }
        for remote in remotes.into_iter().filter(|r| !r.is_self) {
            let resolved = texo_layout::context::resolve(ws_layout, ws, folder, &remote.spec.name);
            if let Some(cwd) = resolved["cwd"].as_str().filter(|s| !s.is_empty()) {
                if remote.state.is_up() {
                    ready.push((remote.spec.name, PathBuf::from(cwd)));
                } else {
                    any_bound_offline = true;
                }
            }
        }

        if !ready.is_empty() {
            CandidateResolution::Ready(ready)
        } else if any_bound_offline {
            CandidateResolution::Deferred("bound_machine_offline")
        } else {
            CandidateResolution::MissingBinding
        }
    }

    async fn select_candidate(
        &self,
        task: &Value,
        settings: &AutoDispatchSettings,
        candidates: &[(String, PathBuf)],
    ) -> Result<Option<(String, String, Option<String>, PathBuf)>> {
        let task_id = task["entity_id"].as_str().unwrap_or("");
        let constraints = &task["constraints"];
        let agent = constraints["agent"].as_str().map(str::to_owned);
        let model = constraints["model"].as_str().map(str::to_owned);
        let policy = if let Some(name) = constraints["router_policy"].as_str() {
            Some(
                settings
                    .router_policies
                    .get(name)
                    .cloned()
                    .with_context(|| format!("Unknown router_policy: {name}"))?,
            )
        } else if agent.is_none() {
            settings.router_policies.get("default").cloned()
        } else {
            None
        };

        let payload = json!({
            "candidates": candidates.iter().map(|(m, c)| json!({"machine": m, "cwd": c})).collect::<Vec<_>>(),
            "agent": agent,
            "model": model,
            "policy": policy,
            "default_agent": settings.default_agent,
        });

        #[cfg(test)]
        let output = {
            let custom = self
                .dispatcher
                .selector
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .clone();
            if let Some(sel) = custom {
                sel(payload).await?
            } else {
                run_selector_subprocess(payload).await?
            }
        };
        #[cfg(not(test))]
        let output = run_selector_subprocess(payload).await?;

        if let Some(sel) = output.get("selected").filter(|v| v.is_object()) {
            let machine = sel["machine"].as_str().context("Missing selected machine")?.to_owned();
            let chosen_agent = sel["agent"].as_str().context("Missing selected agent")?.to_owned();
            let chosen_model = sel["model"].as_str().map(str::to_owned);
            let cwd = PathBuf::from(sel["cwd"].as_str().context("Missing selected cwd")?);
            return Ok(Some((machine, chosen_agent, chosen_model, cwd)));
        }
        let reason = output["reason"].as_str().unwrap_or("no_eligible_host");
        let retry_after = output["retry_after_secs"].as_u64();
        self.record_backoff(task_id, reason, retry_after);
        Ok(None)
    }

    async fn delegate_remote(&self, remote: &str, spec: &DispatchAcceptSpec) -> Result<Value> {
        let root = self.broker_root()?;
        texo_proto::validate_remote_name(remote).map_err(anyhow::Error::msg)?;
        let socket = texo_proto::paths::remote_socket_in(&root.join("run"), remote);
        let request = Request::ControlPlaneCommand {
            command: ControlPlaneCommand {
                v: 1,
                request_id: op_request_id("accept", &spec.task_id, spec.expected_fence),
                op: "dispatch.accept".into(),
                args: json!({
                    "task_id": spec.task_id,
                    "expected_fence": spec.expected_fence,
                    "cwd": spec.cwd,
                    "agent": spec.agent,
                    "model": spec.model,
                    "isolation": spec.isolation,
                }),
            },
        };
        tokio::time::timeout(Duration::from_secs(30), async {
            let stream = UnixStream::connect(&socket)
                .await
                .with_context(|| format!("Cannot connect to remote worker {remote}"))?;
            let (rd, mut wr) = stream.into_split();
            let mut lines = BufReader::new(rd).lines();
            let line = format!("{}\n", serde_json::to_string(&Envelope::new(1, request))?);
            wr.write_all(line.as_bytes()).await?;
            while let Some(raw) = lines.next_line().await? {
                let resp: Envelope<Response> = serde_json::from_str(&raw)?;
                if resp.seq == Some(1) {
                    return match resp.body {
                        Response::ControlPlaneReply { reply } => Ok(reply),
                        Response::Error { message } => bail!("{message}"),
                        _ => bail!("Unexpected remote dispatch reply"),
                    };
                }
            }
            bail!("Remote worker {remote} disconnected during dispatch.accept")
        })
        .await
        .context("Remote dispatch.accept timed out")?
    }

    async fn execute_dispatched_task(&self, spec: DispatchAcceptSpec, from_remote: bool) -> Result<Value> {
        ensure!(
            !local_execution_excluded(),
            texo_proto::control_plane::HOST_DISPATCH_DENIED
        );
        let root = self.broker_root()?;
        let node = self.creation_scope()?;
        let settings = self.auto_dispatch_settings().await?;
        if from_remote {
            ensure!(settings.accept_remote_dispatch, "accept_remote_dispatch_disabled");
        } else {
            ensure!(settings.enabled, "auto_dispatch_disabled");
        }

        safe_source_cwd(&spec.cwd)?;
        ensure!(is_valid_agent_name(&spec.agent), "Unsupported agent");

        let task = cp::get(root, "task", &spec.task_id)?;
        ensure!(!task.is_null(), "Task does not exist");

        let expected_creation_id = tasks::dispatch_creation_id(&spec.task_id, spec.expected_fence);
        if task["status"] == "running"
            && task["runner_node"] == node
            && task["fencing_token"] == spec.expected_fence
            && task["creation_request_id"] == expected_creation_id
        {
            return Ok(task);
        }

        ensure!(task["status"] == "queued", "Task is no longer queued");
        let current_fence = task["fencing_token"].as_i64().unwrap_or(0);
        ensure!(current_fence + 1 == spec.expected_fence, "Task fencing generation changed");

        let workspace = task["workspace"].as_str().unwrap_or("texo-shared-default").to_owned();
        if !settings.allowed_workspaces.is_empty() {
            ensure!(
                settings.allowed_workspaces.iter().any(|w| w == &workspace),
                "workspace_not_allowed"
            );
        }
        {
            let tracked = self.dispatcher.tracked.lock().unwrap_or_else(|e| e.into_inner());
            ensure!(
                tracked.len() < settings.max_concurrent_tasks,
                "concurrency_limit"
            );
        }
        ensure!(
            super::daily_dispatch_count(root)? < settings.daily_dispatch_cap,
            "daily_dispatch_cap_reached"
        );

        let isolation_mode = spec
            .isolation
            .clone()
            .filter(|s| matches!(s.as_str(), "cow" | "worktree" | "none"))
            .unwrap_or_else(|| settings.default_isolation.clone());
        let folder = task["folder"].as_str().map(str::to_owned);
        let task_title = task["title"].as_str().unwrap_or("自动任务");
        let short_title = sanitize_short_title(task_title);

        let creation_request_id =
            super::reserve_dispatch_creation(root, &spec.task_id, spec.expected_fence)?;

        let local_only = matches!(
            crate::lease_client::LeaseClient::<crate::lease_client::HttpLeaseTransport>::load(root),
            Err(LeaseError::NotLoggedIn)
        );
        let claim_args = json!({
            "id": spec.task_id,
            "runner_node": node,
            "creation_request_id": creation_request_id,
            "local_only": local_only,
            "effective_agent": spec.agent,
            "effective_model": spec.model,
            "isolation_mode": isolation_mode,
        });
        if let Err(err) = self
            .cp_cmd(
                "task.claim",
                &op_request_id("claim", &spec.task_id, spec.expected_fence),
                claim_args,
            )
            .await
        {
            let _ = super::clear_dispatch_reservation(root, &spec.task_id, spec.expected_fence);
            return Err(err);
        }

        let prepared_isolation: Option<PreparedIsolation> = if isolation_mode != "none" {
            let mode = if isolation_mode == "worktree" {
                IsolationMode::Worktree
            } else {
                IsolationMode::Cow
            };
            match self
                .handle_session_cleanup(CleanupAction::PrepareIsolated {
                    source: spec.cwd.clone(),
                    spec: IsolationSpec { mode, root: None },
                    label: Some(short_title.clone()),
                })
                .await
            {
                Ok(Response::SessionCleanup { result }) => {
                    match serde_json::from_value::<PreparedIsolation>(result) {
                        Ok(prep) => Some(prep),
                        Err(e) => {
                            self.fail_claimed_task(
                                &spec.task_id,
                                spec.expected_fence,
                                "isolation_prepare_failed",
                                &format!("{e:#}"),
                            )
                            .await;
                            let _ = super::clear_dispatch_reservation(
                                root,
                                &spec.task_id,
                                spec.expected_fence,
                            );
                            return Err(e.into());
                        }
                    }
                }
                Ok(_) => {
                    self.fail_claimed_task(
                        &spec.task_id,
                        spec.expected_fence,
                        "isolation_prepare_failed",
                        "Unexpected session cleanup reply",
                    )
                    .await;
                    let _ = super::clear_dispatch_reservation(
                        root,
                        &spec.task_id,
                        spec.expected_fence,
                    );
                    bail!("Unexpected session cleanup reply");
                }
                Err(err) => {
                    self.fail_claimed_task(
                        &spec.task_id,
                        spec.expected_fence,
                        "isolation_prepare_failed",
                        &format!("{err:#}"),
                    )
                    .await;
                    let _ = super::clear_dispatch_reservation(
                        root,
                        &spec.task_id,
                        spec.expected_fence,
                    );
                    return Err(err);
                }
            }
        } else {
            None
        };

        let effective_cwd = prepared_isolation
            .as_ref()
            .map(|p| p.managed.path.clone())
            .unwrap_or_else(|| spec.cwd.clone());

        let command = match agent_stream_command(&spec.agent) {
            Ok(cmd) => cmd,
            Err(err) => {
                self.fail_claimed_task(
                    &spec.task_id,
                    spec.expected_fence,
                    "session_create_failed",
                    &format!("{err:#}"),
                )
                .await;
                let _ = super::clear_dispatch_reservation(root, &spec.task_id, spec.expected_fence);
                return Err(err);
            }
        };

        let delivery_prompt = build_delivery_prompt(&task);
        let fp = format!(
            "{:x}",
            Sha256::digest(
                json!({
                    "task_id": spec.task_id,
                    "agent": spec.agent,
                    "model": spec.model,
                    "cwd": effective_cwd,
                    "prompt": delivery_prompt,
                })
                .to_string()
                .as_bytes()
            )
        );
        let intent = Intent {
            request_id: creation_request_id.clone(),
            resource: Some(node.clone()),
            workspace: Some(workspace.clone()),
            folder: folder.clone(),
        };

        let session_result = {
            #[cfg(test)]
            let custom_spawner = self
                .dispatcher
                .spawner
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .clone();
            #[cfg(test)]
            if let Some(spawner) = custom_spawner {
                spawner(
                    self,
                    SessionKind::AgentStream {
                        command,
                        cwd: effective_cwd.clone(),
                        env: Vec::new(),
                        login: true,
                    },
                    Some(short_title),
                    intent,
                    Some(fp),
                )
                .await
            } else {
                self.create_once(
                    SessionKind::AgentStream {
                        command,
                        cwd: effective_cwd.clone(),
                        env: Vec::new(),
                        login: true,
                    },
                    Some(short_title),
                    None,
                    intent,
                    None,
                    Some(fp),
                )
                .await
            }
            #[cfg(not(test))]
            {
                self.create_once(
                    SessionKind::AgentStream {
                        command,
                        cwd: effective_cwd.clone(),
                        env: Vec::new(),
                        login: true,
                    },
                    Some(short_title),
                    None,
                    intent,
                    None,
                    Some(fp),
                )
                .await
            }
        };

        let session = match session_result {
            Ok(Response::Session { session }) => *session,
            Ok(Response::Creation { receipt, session: None }) => {
                let reason = receipt
                    .and_then(|r| r.error)
                    .unwrap_or_else(|| "session_create_failed".into());
                self.fail_claimed_task(
                    &spec.task_id,
                    spec.expected_fence,
                    "session_create_failed",
                    &reason,
                )
                .await;
                let _ = super::clear_dispatch_reservation(root, &spec.task_id, spec.expected_fence);
                bail!("{reason}");
            }
            Ok(_) => {
                self.fail_claimed_task(
                    &spec.task_id,
                    spec.expected_fence,
                    "session_create_failed",
                    "Unexpected create_once response",
                )
                .await;
                let _ = super::clear_dispatch_reservation(root, &spec.task_id, spec.expected_fence);
                bail!("Unexpected create_once response");
            }
            Err(err) => {
                self.fail_claimed_task(
                    &spec.task_id,
                    spec.expected_fence,
                    "session_create_failed",
                    &format!("{err:#}"),
                )
                .await;
                let _ = super::clear_dispatch_reservation(root, &spec.task_id, spec.expected_fence);
                return Err(err);
            }
        };

        if let Some(prep) = &prepared_isolation {
            let m = &prep.managed;
            if let Err(err) = self
                .handle_session_cleanup(CleanupAction::AddPath {
                    session: session.id.clone(),
                    path: m.path.clone(),
                    kind: m.kind,
                    source: m.source.clone(),
                    source_head: m.source_head.clone(),
                    isolation_mode: m.isolation_mode,
                    share_group: m.share_group.clone(),
                })
                .await
            {
                tracing::warn!(session = %session.id, error = %format!("{err:#}"), "Failed to register isolated directory");
            }
        }

        self.place_session_best_effort(
            &session.id,
            &workspace,
            folder.as_deref(),
            &creation_request_id,
        )
        .await;

        let effective_cwd_str = effective_cwd.display().to_string();
        let bound = self
            .cp_cmd(
                "task.bind_session",
                &op_request_id("bind", &spec.task_id, spec.expected_fence),
                json!({
                    "id": spec.task_id,
                    "fencing_token": spec.expected_fence,
                    "session_id": session.id,
                    "effective_cwd": effective_cwd_str,
                    "effective_agent": spec.agent,
                    "effective_model": spec.model,
                    "isolation_mode": isolation_mode,
                }),
            )
            .await?;
        let _ = super::clear_dispatch_reservation(root, &spec.task_id, spec.expected_fence);

        let socket = self.host_socket(&session.id).ok();
        if let Some(model) = &spec.model {
            let selected = crate::agent_control::run(
                root,
                &session.id,
                socket.as_deref(),
                &self.agent_history,
                &self.agent_sending,
                texo_proto::agent_session::Action::SelectModel {
                    model: model.clone(),
                },
            )
            .await;
            if selected.as_ref().is_err() || selected.as_ref().is_ok_and(|v| v["configured"] != true) {
                let msg = selected
                    .err()
                    .map(|e| format!("{e:#}"))
                    .unwrap_or_else(|| "Model selection unconfirmed".into());
                self.fail_claimed_task(
                    &spec.task_id,
                    spec.expected_fence,
                    "model_selection_failed",
                    &msg,
                )
                .await;
                bail!("{msg}");
            }
        }

        if spec.agent == "claude" {
            let deadline = Instant::now() + Duration::from_secs(15);
            loop {
                let read = crate::agent_control::run(
                    root,
                    &session.id,
                    socket.as_deref(),
                    &self.agent_history,
                    &self.agent_sending,
                    texo_proto::agent_session::Action::Read { request_id: None },
                )
                .await;
                let unknown = read.as_ref().is_ok_and(|v| {
                    texo_proto::teams::claude_quota_reason(&v["quota"], texo_proto::now_millis() / 1000)
                        == Some("claude_quota_unknown")
                });
                if !unknown || Instant::now() >= deadline {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(250)).await;
            }
        }

        let delivery = crate::agent_control::run(
            root,
            &session.id,
            socket.as_deref(),
            &self.agent_history,
            &self.agent_sending,
            texo_proto::agent_session::Action::Send {
                request_id: creation_request_id.clone(),
                text: delivery_prompt,
                allow_quota_override: false,
            },
        )
        .await;

        match delivery {
            Ok(result) if result["status"] == "rejected" => {
                let detail = result["reason"].as_str().unwrap_or("Prompt rejected");
                self.fail_claimed_task(
                    &spec.task_id,
                    spec.expected_fence,
                    "task_delivery_rejected",
                    detail,
                )
                .await;
                bail!("Task delivery rejected: {detail}");
            }
            Ok(result) if result["status"] == "unknown" && result["accepted"] != true => {
                self.fail_claimed_task(
                    &spec.task_id,
                    spec.expected_fence,
                    "task_delivery_unknown",
                    "Delivery outcome unknown; inspect original request ID without replaying",
                )
                .await;
                bail!("Task delivery outcome unknown");
            }
            Err(err) => {
                let msg = format!("{err:#}");
                self.fail_claimed_task(
                    &spec.task_id,
                    spec.expected_fence,
                    "task_delivery_failed",
                    &msg,
                )
                .await;
                return Err(err);
            }
            Ok(_) => {}
        }

        let _ = super::increment_daily_dispatch(root);
        self.dispatcher.tracked.lock().unwrap_or_else(|e| e.into_inner()).insert(
            spec.task_id.clone(),
            TrackedTask {
                task_id: spec.task_id,
                session_id: session.id,
                fencing_token: spec.expected_fence,
                creation_request_id,
                effective_cwd: effective_cwd_str,
                effective_agent: spec.agent,
                last_waiting: None,
                last_renew: Instant::now(),
            },
        );
        Ok(bound)
    }

    async fn place_session_best_effort(
        &self,
        session_id: &SessionId,
        workspace: &str,
        folder: Option<&str>,
        creation_id: &str,
    ) {
        let engine = self.layout_engine.clone();
        let sid = session_id.as_str().to_owned();
        let ws = workspace.to_owned();
        let fld = folder.map(str::to_owned);
        let cid = creation_id.to_owned();
        let events = self.events.clone();
        let res = tokio::task::spawn_blocking(move || -> Result<Option<u64>> {
            let mut req = json!({
                "op": "place_session",
                "session": sid,
                "to": ws,
                "creationID": cid,
            });
            if let Some(f) = fld.as_deref().filter(|s| !s.is_empty()) {
                req["folder"] = json!(f);
            }
            match engine.command(&req) {
                Ok((_, rev, mutated)) => Ok(mutated.then_some(rev)),
                Err(_) if req.get("folder").is_some() => {
                    req.as_object_mut().unwrap().remove("folder");
                    let (_, rev, mutated) = engine.command(&req)?;
                    Ok(mutated.then_some(rev))
                }
                Err(e) => Err(e),
            }
        })
        .await;
        match res {
            Ok(Ok(Some(revision))) => {
                let _ = events.send(Event::LayoutChanged { revision });
            }
            Ok(Ok(None)) => {}
            Ok(Err(error)) => {
                tracing::warn!(session = %session_id, %error, "Best-effort session layout placement failed");
            }
            Err(error) => {
                tracing::warn!(session = %session_id, %error, "Layout placement task panicked");
            }
        }
    }

    async fn fail_claimed_task(&self, task_id: &str, fence: i64, reason: &str, detail: &str) {
        let _ = self
            .cp_cmd(
                "task.mark_attention",
                &op_request_id("fail", task_id, fence),
                json!({
                    "id": task_id,
                    "attention_reason": reason,
                    "dispatch_error": truncate_utf8(detail, 500),
                    "fencing_token": fence,
                    "release_lease": true,
                }),
            )
            .await;
    }

    async fn check_tracked_tasks(&self) {
        let snapshot: Vec<TrackedTask> = self
            .dispatcher
            .tracked
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .values()
            .cloned()
            .collect();
        if snapshot.is_empty() {
            return;
        }
        let Ok(root) = self.broker_root() else { return };
        let Ok(node) = self.creation_scope() else { return };

        for task in snapshot {
            if task.last_renew.elapsed() >= TASK_RENEW_INTERVAL {
                match tasks::renew_lease(root, &node, &task.task_id, task.fencing_token).await {
                    Ok(true) => {
                        if let Some(entry) = self
                            .dispatcher
                            .tracked
                            .lock()
                            .unwrap_or_else(|e| e.into_inner())
                            .get_mut(&task.task_id)
                        {
                            entry.last_renew = Instant::now();
                        }
                    }
                    Ok(false) => {
                        let _ = self
                            .cp_cmd(
                                "task.mark_attention",
                                &op_request_id("preempt", &task.task_id, task.fencing_token),
                                json!({
                                    "id": task.task_id,
                                    "attention_reason": "lease_preempted",
                                    "dispatch_error": "Task lease expired or was preempted; session left intact for inspection.",
                                }),
                            )
                            .await;
                        self.dispatcher
                            .tracked
                            .lock()
                            .unwrap_or_else(|e| e.into_inner())
                            .remove(&task.task_id);
                        continue;
                    }
                    Err(error) => {
                        tracing::warn!(task = %task.task_id, %error, "Transient lease renewal error");
                    }
                }
            }

            let session_meta = self
                .lock()
                .sessions()
                .iter()
                .find(|s| s.id == task.session_id)
                .cloned();
            let Some(session_meta) = session_meta else {
                self.fail_claimed_task(
                    &task.task_id,
                    task.fencing_token,
                    "session_removed",
                    "Associated agent session was removed",
                )
                .await;
                self.dispatcher
                    .tracked
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .remove(&task.task_id);
                continue;
            };
            if session_meta.archived {
                self.fail_claimed_task(
                    &task.task_id,
                    task.fencing_token,
                    "session_archived_before_completion",
                    "Associated agent session was archived before completing",
                )
                .await;
                self.dispatcher
                    .tracked
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .remove(&task.task_id);
                continue;
            }

            let obs = self
                .supervision_state(&task.session_id)
                .await
                .unwrap_or_else(|_| json!({}));
            let status = obs["status"].as_str().unwrap_or("");
            let pending = obs["pending"].as_array().cloned().unwrap_or_default();

            if status == "completed" && pending.is_empty() {
                let mut raw_answer = obs["answer"].as_str().unwrap_or("").trim().to_owned();
                if raw_answer.is_empty()
                    && let Ok(full) = self.supervision_answer(&task.session_id).await
                {
                    raw_answer = full["answer"].as_str().unwrap_or("").trim().to_owned();
                }
                let summary = if raw_answer.is_empty() {
                    "任务已完成，请审阅关联会话与隔离工作区产物。".to_owned()
                } else {
                    truncate_utf8(&raw_answer, 2048)
                };
                let evidence = json!([
                    format!("session:{}", task.session_id),
                    format!("cwd:{}", task.effective_cwd),
                ]);
                if self
                    .cp_cmd(
                        "task.complete_review",
                        &op_request_id("review", &task.task_id, task.fencing_token),
                        json!({
                            "id": task.task_id,
                            "fencing_token": task.fencing_token,
                            "summary": summary,
                            "evidence_refs": evidence,
                        }),
                    )
                    .await
                    .is_ok()
                {
                    self.dispatcher
                        .tracked
                        .lock()
                        .unwrap_or_else(|e| e.into_inner())
                        .remove(&task.task_id);
                }
                continue;
            }

            if status == "waiting" || !pending.is_empty() {
                let reason = if pending.iter().any(|p| {
                    p["type"] == "approval_required"
                        || p.get("approval_id").is_some_and(|v| !v.is_null())
                }) {
                    "approval_required"
                } else {
                    "user_input_required"
                };
                if task.last_waiting.as_deref() != Some(reason)
                    && self
                        .cp_cmd(
                            "task.set_waiting",
                            &op_request_id(
                                &format!("wait-{reason}"),
                                &task.task_id,
                                task.fencing_token,
                            ),
                            json!({
                                "id": task.task_id,
                                "fencing_token": task.fencing_token,
                                "waiting_reason": reason,
                            }),
                        )
                        .await
                        .is_ok()
                    && let Some(entry) = self
                        .dispatcher
                        .tracked
                        .lock()
                        .unwrap_or_else(|e| e.into_inner())
                        .get_mut(&task.task_id)
                {
                    entry.last_waiting = Some(reason.to_owned());
                }
                continue;
            }

            if matches!(status, "running" | "accepted" | "background") {
                if task.last_waiting.is_some()
                    && self
                        .cp_cmd(
                            "task.set_waiting",
                            &op_request_id("wait-clear", &task.task_id, task.fencing_token),
                            json!({
                                "id": task.task_id,
                                "fencing_token": task.fencing_token,
                                "waiting_reason": null,
                            }),
                        )
                        .await
                        .is_ok()
                    && let Some(entry) = self
                        .dispatcher
                        .tracked
                        .lock()
                        .unwrap_or_else(|e| e.into_inner())
                        .get_mut(&task.task_id)
                {
                    entry.last_waiting = None;
                }
                if matches!(session_meta.liveness, Liveness::Restorable)
                    && matches!(session_meta.state, SessionState::Exited { .. })
                {
                    self.fail_claimed_task(
                        &task.task_id,
                        task.fencing_token,
                        "session_exited_before_completion",
                        "Agent host exited while task was running",
                    )
                    .await;
                    self.dispatcher
                        .tracked
                        .lock()
                        .unwrap_or_else(|e| e.into_inner())
                        .remove(&task.task_id);
                }
                continue;
            }

            if matches!(
                status,
                "failed" | "cancelled" | "interrupted" | "superseded" | "incomplete"
            ) || (matches!(session_meta.liveness, Liveness::Restorable)
                && matches!(session_meta.state, SessionState::Exited { .. }))
            {
                let error_code = obs["error_code"].as_str().unwrap_or("");
                let detail = obs["error"].as_str().unwrap_or(status);
                let reason = if error_code == "quota_exhausted" {
                    let now_secs = texo_proto::now_millis() / 1000;
                    let reset_at = obs["retry_at_ms"]
                        .as_u64()
                        .map(|ms| ms / 1000)
                        .filter(|s| *s > now_secs)
                        .unwrap_or(now_secs + 1800);
                    let _ = locks::quota_sync(
                        root,
                        &node,
                        &json!({
                            "pool_key": format!("agent:{}", task.effective_agent),
                            "reset_at": reset_at,
                            "hard": true,
                            "remaining": 0.0,
                        }),
                    );
                    "quota_exhausted"
                } else if status == "cancelled" {
                    "session_cancelled"
                } else {
                    "session_exited_before_completion"
                };
                self.fail_claimed_task(&task.task_id, task.fencing_token, reason, detail)
                    .await;
                self.dispatcher
                    .tracked
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .remove(&task.task_id);
            }
        }
    }
}

#[cfg(test)]
#[path = "dispatcher_tests.rs"]
mod tests;
