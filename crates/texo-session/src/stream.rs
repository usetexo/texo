//!
//!
//!
//!
//!
//!
//!

use std::io::{BufRead, BufReader, Write};
use std::process::{Child, Command, Stdio};
use std::os::unix::process::CommandExt;
use std::sync::mpsc;
use std::sync::{Arc, Mutex};
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering};

use anyhow::{Context, Result, bail};
use texo_proto::attach::{ClientFrame, HostFrame};
use texo_proto::model::SessionState;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{UnixListener, UnixStream};
use tokio::sync::{broadcast, watch};

use crate::report;
use crate::shell::ShellEvent;

const BROADCAST_DEPTH: usize = 1024;

///
const HISTORY_LINES: usize = 2000;

const CLIENT_DRAIN_GRACE: std::time::Duration = std::time::Duration::from_millis(300);

struct Inner {
    bus: broadcast::Sender<Arc<[u8]>>,
    history: Mutex<std::collections::VecDeque<Arc<[u8]>>>,
    to_child: Mutex<Option<mpsc::Sender<Vec<u8>>>>,
    exited: watch::Sender<Option<i32>>,
    stopping: AtomicBool,
    child_pid: AtomicU32,
    generation: AtomicU64,
    monitor: Mutex<crate::recovery::Monitor>,
    recovery_serial: AtomicU64,
    recovering: AtomicBool,
    launch: Mutex<()>,
    embedded: bool,
    adapter: Mutex<Option<tokio::task::AbortHandle>>,
    crashed: AtomicBool,
}

pub struct StreamHost {
    inner: Arc<Inner>,
    exited_rx: watch::Receiver<Option<i32>>,
}

impl StreamHost {
    ///
    #[cfg(test)]
    pub fn spawn(command: Command, reports: Option<mpsc::Sender<report::Update>>) -> Result<Self> {
        Self::spawn_with_recovery(command, reports, false)
    }

    pub fn spawn_with_recovery(mut command: Command, reports: Option<mpsc::Sender<report::Update>>, recover: bool) -> Result<Self> {
        command.stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::inherit());

        // Explicit archive/close must also stop runtimes that never read stdin.
        // Give this owned runtime its own group; ordinary client detach sends no signal.
        command.process_group(0);
        let mut child = command.spawn().context("Failed to start agent child process")?;
        let child_pid=child.id();
        let stdout = child.stdout.take().context("Failed to obtain child stdout")?;
        let stdin = child.stdin.take().context("Failed to obtain child stdin")?;

        let (bus, _) = broadcast::channel(BROADCAST_DEPTH);
        let (to_child, from_clients) = mpsc::channel::<Vec<u8>>();
        let (exited, exited_rx) = watch::channel(None);

        let inner = Arc::new(Inner {
            bus,
            history: Mutex::new(std::collections::VecDeque::with_capacity(HISTORY_LINES)),
            to_child: Mutex::new(Some(to_child)),
            exited,
            stopping: AtomicBool::new(false),
            child_pid: AtomicU32::new(child_pid),
            generation: AtomicU64::new(0),
            monitor: Mutex::new(Default::default()),
            recovery_serial: AtomicU64::new(0),
            recovering: AtomicBool::new(false),
            launch: Mutex::new(()),
            embedded: false,
            adapter: Mutex::new(None),
            crashed: AtomicBool::new(false),
        });

        let drained = spawn_reader(inner.clone(), stdout, reports.clone(), 0)?;
        spawn_writer(stdin, from_clients)?;
        spawn_waiter(inner.clone(), child, command, reports, drained, recover)?;

        Ok(Self { inner, exited_rx })
    }

    /// Adapter and attach transport share this host process and Tokio runtime.
    /// Keep the public socket/framing, admission and input barrier unchanged.
    pub fn spawn_embedded(
        panel: texo_cli::panel_host::Panel,
        reports: Option<mpsc::Sender<report::Update>>,
        journal_generation: Option<String>,
    ) -> Result<Self> {
        let (bus, _) = broadcast::channel(BROADCAST_DEPTH);
        let (to_child, from_clients) = mpsc::channel::<Vec<u8>>();
        let (exited, exited_rx) = watch::channel(None);
        let inner = Arc::new(Inner {
            bus, history: Mutex::new(std::collections::VecDeque::with_capacity(HISTORY_LINES)),
            to_child: Mutex::new(Some(to_child)), exited, stopping: AtomicBool::new(false),
            child_pid: AtomicU32::new(0), generation: AtomicU64::new(0), monitor: Mutex::new(Default::default()),
            recovery_serial: AtomicU64::new(0), recovering: AtomicBool::new(false), launch: Mutex::new(()),
            embedded: true, adapter: Mutex::new(None), crashed: AtomicBool::new(false),
        });
        let (input, writer) = std::os::unix::net::UnixStream::pair()?;
        input.set_nonblocking(true)?;
        let input = UnixStream::from_std(input)?;
        spawn_writer(writer, from_clients)?;
        let activity = Arc::new(Mutex::new(LiveActivity::default()));
        let output = {
            let inner = inner.clone(); let reports = reports.clone();
            Arc::new(move |line: &str| {
                let mut activity = activity.lock().unwrap_or_else(|e| e.into_inner());
                accept_line(&inner, line, &mut activity, reports.as_ref());
                Ok(())
            }) as texo_cli::panel_host::Output
        };
        let adapter = tokio::spawn(panel.run(texo_cli::panel_host::Io::hosted(input, output, journal_generation)));
        *inner.adapter.lock().unwrap_or_else(|e| e.into_inner()) = Some(adapter.abort_handle());
        let watched = inner.clone();
        tokio::spawn(async move {
            let result = adapter.await;
            watched.to_child.lock().unwrap_or_else(|e| e.into_inner()).take();
            let stopped = watched.stopping.load(Ordering::SeqCst);
            let code = if matches!(result, Ok(Ok(()))) || stopped { 0 } else { 1 };
            if code != 0 { tracing::warn!(?result, "Built-in Agent execution process exited abnormally"); }
            if let Err(error) = texo_cli::panel_host::terminate_processes().await {
                tracing::error!(%error, "Failed to clean up built-in Agent child process");
                watched.crashed.store(true, Ordering::SeqCst);
            }
            if !stopped && watched.monitor.lock().unwrap_or_else(|e| e.into_inner()).retryable(code) {
                watched.crashed.store(true, Ordering::SeqCst);
                let delay = {
                    let path = texo_proto::paths::root().join("agents").join(std::env::var("TEXO_SESSION").unwrap_or_default()).join("host-recovery-attempt");
                    let monitor = watched.monitor.lock().unwrap_or_else(|e| e.into_inner());
                    crate::recovery::host_delay(&path, &monitor).unwrap_or(std::time::Duration::from_secs(60))
                };
                recovery_event(&watched, "retrying", 1, "正在自动接回会话", reports.as_ref());
                let until = tokio::time::Instant::now() + delay;
                while tokio::time::Instant::now() < until && !watched.stopping.load(Ordering::SeqCst) {
                    tokio::time::sleep(std::time::Duration::from_millis(25)).await;
                }
            }
            let _ = watched.exited.send(Some(code));
        });
        Ok(Self { inner, exited_rx })
    }

    pub fn runtime_crashed(&self) -> bool { self.inner.crashed.load(Ordering::SeqCst) }

    /// Only an explicit host termination calls this. No Drop/detach path kills
    /// the runtime; a caller cancelling serve is not an archive operation.
    pub async fn terminate(&self) {
        if self.inner.embedded {
            self.inner.stopping.store(true, Ordering::SeqCst);
            self.inner.to_child.lock().unwrap_or_else(|e| e.into_inner()).take();
            if let Some(adapter) = self.inner.adapter.lock().unwrap_or_else(|e| e.into_inner()).as_ref() { adapter.abort(); }
            let mut exited = self.exited_rx.clone();
            if exited.borrow().is_none() { let _ = tokio::time::timeout(std::time::Duration::from_secs(3), exited.changed()).await; }
            return;
        }
        let child_pid = {
            let _launch = self.inner.launch.lock().unwrap_or_else(|e| e.into_inner());
            self.inner.stopping.store(true, Ordering::SeqCst);
            self.inner.child_pid.load(Ordering::SeqCst)
        };
        let mut exited=self.exited_rx.clone();
        if exited.borrow().is_some() {return;}
        let Some(pid)=rustix::process::Pid::from_raw(child_pid as i32) else {return;};
        let _=rustix::process::kill_process_group(pid,rustix::process::Signal::TERM);
        if tokio::time::timeout(std::time::Duration::from_secs(1),exited.changed()).await.is_err()
            && exited.borrow().is_none() {
            let _=rustix::process::kill_process_group(pid,rustix::process::Signal::KILL);
            let _=tokio::time::timeout(std::time::Duration::from_secs(1),exited.changed()).await;
        }
    }

    #[cfg(test)]
    pub async fn serve(&self, listener: UnixListener) -> Result<i32> {
        self.serve_with_admission(listener,None).await
    }
    pub async fn serve_with_admission(&self, listener:UnixListener,guard:Option<(UnixListener,Arc<crate::admission::Admission>)>)->Result<i32> {
        let mut exited = self.exited_rx.clone();
        let mut clients = tokio::task::JoinSet::new();

        loop {
            tokio::select! {
                accepted = listener.accept() => {
                    let (stream, _) = accepted.context("Failed to accept connection")?;
                    #[cfg(unix)]
                    if let Err(e) = crate::verify_peer_uid(&stream) {
                        tracing::warn!("Rejected stream session connection: {e:#}");
                        drop(stream);
                        continue;
                    }
                    let inner = self.inner.clone();
                    let exited_rx = self.exited_rx.clone();
                    clients.spawn(async move {
                        if let Err(e) = serve_client(inner, exited_rx, stream,None).await {
                            tracing::debug!("Client disconnected: {e:#}");
                        }
                    });
                }
                accepted=crate::admission::next(&guard)=>{
                    let (mut stream,admission)=accepted?;let inner=self.inner.clone();let exited_rx=self.exited_rx.clone();
                    clients.spawn(async move{if let Ok(connection)=admission.accept(&mut stream).await{let _=serve_client(inner,exited_rx,stream,Some(connection)).await;}});
                }
                Some(_) = clients.join_next(), if !clients.is_empty() => {}
                _ = exited.changed() => {
                    let code = *exited.borrow_and_update();
                    if let Some(code) = code {
                        let _ = tokio::time::timeout(CLIENT_DRAIN_GRACE, async {
                            while clients.join_next().await.is_some() {}
                        })
                        .await;
                        return Ok(code);
                    }
                }
            }
        }
    }
}

fn spawn_reader(
    inner: Arc<Inner>,
    stdout: std::process::ChildStdout,
    reports: Option<mpsc::Sender<report::Update>>,
    generation: u64,
) -> Result<mpsc::Receiver<()>> {
    let (done, drained) = mpsc::channel();
    std::thread::Builder::new()
        .name("stream-reader".into())
        .spawn(move || {
            let mut lines = BufReader::new(stdout).lines();
            let mut activity = LiveActivity::default();
            while let Some(Ok(line)) = lines.next() {
                if inner.generation.load(Ordering::SeqCst) != generation { break; }
                if line.trim().is_empty() {
                    continue;
                }
                accept_line(&inner, &line, &mut activity, reports.as_ref());
            }
            let _ = done.send(());
        })
        .context("Failed to start stream-reader thread")?;
    Ok(drained)
}

/// One projection of adapter events for both the legacy pipe and hosted IO.
fn accept_line(inner: &Arc<Inner>, line: &str, activity: &mut LiveActivity,
    reports: Option<&mpsc::Sender<report::Update>>) {
                let update = activity.update(&line);
                if let Some(tx) = reports
                    && let Some(update) = update
                {
                    let _ = tx.send(update);
                }
                let ready = inner.monitor.lock().unwrap_or_else(|e| e.into_inner()).observe(&line);
                if ready && inner.recovering.swap(false, Ordering::SeqCst) {
                    recovery_event(&inner, "restored", 0, "会话已接回", None);
                }
                let mut bytes = line.as_bytes().to_vec();
                bytes.push(b'\n');
                let chunk: Arc<[u8]> = Arc::from(bytes.as_slice());

                if let Ok(mut history) = inner.history.lock() {
                    if history.len() == HISTORY_LINES {
                        history.pop_front();
                    }
                    history.push_back(chunk.clone());
                }
                let _ = inner.bus.send(chunk);
}

fn spawn_writer(mut stdin: impl Write + Send + 'static, from_clients: mpsc::Receiver<Vec<u8>>) -> Result<()> {
    std::thread::Builder::new()
        .name("stream-writer".into())
        .spawn(move || {
            for bytes in from_clients {
                if stdin.write_all(&bytes).is_err() || stdin.flush().is_err() {
                    break; // The child has exited, so writes can no longer succeed.
                }
            }
        })
        .context("Failed to start stream-writer thread")?;
    Ok(())
}

fn recovery_event(inner: &Inner, phase: &str, attempt: usize, message: &str, reports: Option<&mpsc::Sender<report::Update>>) {
    let serial = inner.recovery_serial.fetch_add(1, Ordering::SeqCst) + 1;
    let value = serde_json::json!({"type":"runtime_recovery", "serial":serial,
        "phase":phase,"attempt":attempt,"message":message});
    let bytes: Arc<[u8]> = Arc::from(format!("{value}\n").into_bytes());
    if let Ok(mut history) = inner.history.lock() {
        if history.len() == HISTORY_LINES { history.pop_front(); }
        history.push_back(bytes.clone());
    }
    let _ = inner.bus.send(bytes);
    if let Some(reports) = reports {
        let _ = reports.send(report::Update::StreamState(if phase == "failed" {
            SessionState::Waiting { why: Some(message.into()) }
        } else { SessionState::Busy { what: Some(message.into()) } }));
    }
}

fn spawn_waiter(inner: Arc<Inner>, mut child: Child, mut command: Command,
    reports: Option<mpsc::Sender<report::Update>>, mut drained: mpsc::Receiver<()>, recover: bool) -> Result<()> {
    std::thread::Builder::new()
        .name("stream-wait".into())
        .spawn(move || {
            let mut attempts = 0;
            loop {
                let previous_pid = child.id();
                let code = child.wait().map(|s| s.code().unwrap_or(-1)).unwrap_or(-1);
                inner.child_pid.store(0, Ordering::SeqCst);
                // Capture trailing cancellation/authentication diagnostics before
                // deciding to retry. A descendant holding stdout cannot stall us.
                let _ = drained.recv_timeout(std::time::Duration::from_secs(1));
                inner.to_child.lock().unwrap_or_else(|e| e.into_inner()).take();
                let retryable = {
                    let monitor = inner.monitor.lock().unwrap_or_else(|e| e.into_inner());
                    if monitor.ready_since.is_some_and(|since| since.elapsed() >= crate::recovery::STABLE) { attempts = 0; }
                    if monitor.blocked { attempts = attempts.max(4); }
                    monitor.retryable(code)
                };
                if !recover || !retryable || inner.stopping.load(Ordering::SeqCst) {
                    let _ = inner.exited.send(Some(code));
                    break;
                }
                // The wrapper may have crashed before dropping its upstream
                // process. Retire this owned group before another generation.
                if let Some(pid) = rustix::process::Pid::from_raw(previous_pid as i32) {
                    if rustix::process::test_kill_process_group(pid).is_ok() {
                        let _ = rustix::process::kill_process_group(pid, rustix::process::Signal::TERM);
                        let until = std::time::Instant::now() + std::time::Duration::from_secs(1);
                        while rustix::process::test_kill_process_group(pid).is_ok() && std::time::Instant::now() < until {
                            std::thread::sleep(std::time::Duration::from_millis(25));
                        }
                        if rustix::process::test_kill_process_group(pid).is_ok() {
                            let _ = rustix::process::kill_process_group(pid, rustix::process::Signal::KILL);
                        }
                    }
                }
                let mut spawned = None;
                loop {
                    let delay = crate::recovery::delay(attempts);
                    attempts = attempts.saturating_add(1);
                    inner.recovering.store(true, Ordering::SeqCst);
                    recovery_event(&inner, "retrying", attempts, "正在自动接回会话", reports.as_ref());
                    let until = std::time::Instant::now() + delay;
                    while std::time::Instant::now() < until && !inner.stopping.load(Ordering::SeqCst)
                        && !inner.monitor.lock().unwrap_or_else(|e| e.into_inner()).stopped {
                        std::thread::sleep(std::time::Duration::from_millis(25));
                    }
                    let _launch = inner.launch.lock().unwrap_or_else(|e| e.into_inner());
                    if inner.stopping.load(Ordering::SeqCst)
                        || inner.monitor.lock().unwrap_or_else(|e| e.into_inner()).stopped { break; }
                    // Each generation has its own writer. Bytes queued for the
                    // dead process can never fall through to its replacement.
                    let generation = inner.generation.fetch_add(1, Ordering::SeqCst) + 1;
                    *inner.monitor.lock().unwrap_or_else(|e| e.into_inner()) = Default::default();
                    command.env("TEXO_AGENT_RECOVERY", "1");
                    match command.spawn() {
                        Ok(mut next) => {
                            inner.child_pid.store(next.id(), Ordering::SeqCst);
                            let stdout = next.stdout.take().expect("piped stdout");
                            let stdin = next.stdin.take().expect("piped stdin");
                            let (tx, rx) = mpsc::channel();
                            let started = spawn_writer(stdin, rx).and_then(|()| {
                                *inner.to_child.lock().unwrap_or_else(|e| e.into_inner()) = Some(tx);
                                spawn_reader(inner.clone(), stdout, reports.clone(), generation)
                            });
                            match started {
                                Ok(done) => {
                                    drained = done;
                                    spawned = Some(next);
                                    break;
                                }
                                Err(error) => {
                                    inner.to_child.lock().unwrap_or_else(|e| e.into_inner()).take();
                                    let _ = next.kill(); let _ = next.wait(); tracing::warn!("Failed to restore pipes: {error:#}");
                                }
                            }
                        }
                        Err(error) => tracing::warn!("Failed to restore agent: {error:#}"),
                    }
                }
                if let Some(next) = spawned { child = next; }
                else {
                    let stopped = inner.stopping.load(Ordering::SeqCst)
                        || inner.monitor.lock().unwrap_or_else(|e| e.into_inner()).stopped;
                    if !stopped {
                        recovery_event(&inner, "failed", attempts, "自动恢复失败，请查看详情后重试", reports.as_ref());
                    }
                    let _ = inner.exited.send(Some(if stopped { 0 } else { code }));
                    break;
                }
            }
        })
        .context("Failed to start stream-wait thread")?;
    Ok(())
}

/// Runtime lifecycle events own foreground activity. Tool/message events may arrive
/// after a turn ends (e.g. a Codex background command reports its exit much later).
/// Keep forwarding those events, but never let them reopen a finished turn.
#[derive(Default)]
struct LiveActivity {
    replaying: bool,
    turn_ended: bool,
    // Match the panel snapshot lifetime: approvals and synchronous questions end
    // with their turn, asynchronous questions survive until their own receipt.
    approvals: std::collections::HashSet<String>,
    questions: std::collections::HashMap<String, bool>,
    ended_state: Option<SessionState>,
    ///
    ongoing: Option<SessionState>,
}

impl LiveActivity {
    fn update(&mut self, line: &str) -> Option<report::Update> {
        // Most replay lines are tool output; skip parsing them altogether.
        if self.replaying && !line.contains("replay_") {
            return None;
        }
        let value: serde_json::Value = serde_json::from_str(line).ok()?;
        let kind = value.get("type")?.as_str()?;
        match kind {
            "replay_begin" => {
                self.replaying = true;
                return None;
            }
            "replay_end" => {
                self.replaying = false;
                return None;
            }
            _ if self.replaying => return None,
            "session_started" => {
                self.turn_ended = false;
                self.ongoing = None;
                self.approvals.clear();
                self.questions.clear();
                self.ended_state = None;
            }
            "turn_started" => self.turn_ended = false,
            // These failures concern a control request, not the active turn.
            "protocol_error" if matches!(value["operation"].as_str(), Some("workspace_trust" | "replay"))
                || value["message"].as_str().is_some_and(|message| message.contains("replay")) => return None,
            // texo-agent rejects a configuration change during active work while
            // keeping its configured provider, turn, and approval cards alive.
            "configuration_error" if value["ready"] == true => return None,
            "turn_completed"
            | "turn_cancelled"
            | "turn_failed"
            | "protocol_error"
            | "configuration_error" => {
                self.turn_ended = true;
                self.approvals.clear();
                self.questions.retain(|_, asynchronous| *asynchronous);
            }
            "background_cleared" => self.turn_ended = true,
            _ => {}
        }
        let resolved = match kind {
            "approval_required" => {
                if let Some(id) = value["approval_id"].as_str() { self.approvals.insert(id.into()); }
                false
            }
            "user_input_required" => {
                if let Some(id) = value["request_id"].as_str() {
                    self.questions.insert(id.into(), value["delivery"] == "async");
                }
                false
            }
            "approval_resolved" | "approval_skipped" | "approval_ignored" =>
                value["approval_id"].as_str().is_some_and(|id| self.approvals.remove(id)),
            "user_input_resolved" =>
                value["request_id"].as_str().is_some_and(|id| self.questions.remove(id).is_some()),
            _ => false,
        };
        let update = if resolved && self.turn_ended {
            Some(report::Update::StreamState(self.ended_state.clone().unwrap_or(SessionState::Idle)))
        } else if resolved && kind == "approval_ignored" {
            Some(report::Update::StreamState(SessionState::Busy { what: None }))
        } else if self.turn_ended && is_foreground_progress(kind) {
            None
        } else if kind == "notice" {
            self.ongoing_notice(&value)
        } else {
            state_for(&value, self.ongoing.as_ref())
        };
        if let Some(report::Update::StreamState(state)) = &update {
            if self.turn_ended && !matches!(kind, "approval_required" | "user_input_required") {
                self.ended_state = Some(state.clone());
            }
            let reason = if !self.approvals.is_empty() { "需要批准" }
                else if !self.questions.is_empty() { "在问你" }
                else { return update };
            // Deltas can keep arriving while a question is open. They cannot
            // replace the pending request or repeatedly wake the reporter.
            if is_foreground_progress(kind) && !resolved { return None }
            return Some(report::Update::StreamState(SessionState::Waiting { why: Some(reason.into()) }));
        }
        update
    }

    fn ongoing_notice(&mut self, value: &serde_json::Value) -> Option<report::Update> {
        if value.get("reason").and_then(serde_json::Value::as_str) != Some("activity_status") {
            return None;
        }
        let activity = value.get("activity")?;
        let state = match activity.get("state").and_then(serde_json::Value::as_str)? {
            "running" | "waiting" => SessionState::Scheduled {
                next_at_ms: activity
                    .get("next_wake_at_ms")
                    .and_then(serde_json::Value::as_u64),
                interval_seconds: activity
                    .get("interval_seconds")
                    .and_then(serde_json::Value::as_u64),
            },
            "suspended" => SessionState::Waiting {
                why: Some(texo_proto::model::ONGOING_SUSPENDED.into()),
            },
            _ => {
                self.ongoing = None;
                return None;
            }
        };
        self.ongoing = Some(state.clone());
        Some(report::Update::StreamState(state))
    }
}

fn is_foreground_progress(kind: &str) -> bool {
    matches!(
        kind,
        "assistant_delta"
            | "assistant_message"
            | "reasoning_delta"
            | "reasoning_message"
            | "tool_requested"
            | "tool_started"
            | "tool_completed"
            | "approval_resolved"
            | "approval_skipped"
            | "user_input_resolved"
    )
}

///
///
fn state_for(value: &serde_json::Value, ongoing: Option<&SessionState>) -> Option<report::Update> {
    let kind = value.get("type")?.as_str()?;
    if kind == "title" {
        let text = value.get("text")?.as_str()?.trim();
        if text.is_empty() {
            return None;
        }
        return Some(report::Update::State(ShellEvent::TitleChanged(
            texo_proto::model::sanitize_title(text),
        )));
    }
    let state = match kind {
        "result" => SessionState::Waiting {
            why: Some("查看结果".into()),
        },
        "assistant" => SessionState::Busy { what: None },
        "user" => SessionState::Busy { what: None },
        "turn_started" => SessionState::Busy { what: None },
        kind if is_foreground_progress(kind) => SessionState::Busy { what: None },
        "approval_required" => SessionState::Waiting {
            why: Some("需要批准".into()),
        },
        "user_input_required" => SessionState::Waiting {
            why: Some("在问你".into()),
        },
        "configuration_required" => SessionState::Waiting {
            why: Some("需要配置".into()),
        },
        "recovery_blocked" => SessionState::Waiting { why: Some("恢复后待核对".into()) },
        "configuration_applied" => SessionState::Idle,
        //
        //
        // A bridge reconnect can observe background work without a new turn.
        "background_started" => SessionState::Busy {
            what: Some(texo_proto::BACKGROUND_WORK.into()),
        },
        "turn_completed" if value["cancelled"] == true => SessionState::Waiting {
            why: Some(texo_proto::model::STOPPED_REASON.into()),
        },
        "turn_completed"
            if value.get("background").and_then(serde_json::Value::as_bool) == Some(true) =>
        {
            SessionState::Busy {
                what: Some(texo_proto::BACKGROUND_WORK.into()),
            }
        }
        "background_cleared" => settled(ongoing),
        "turn_completed" => settled(ongoing),
        "turn_cancelled" => SessionState::Waiting {
            why: Some(texo_proto::model::STOPPED_REASON.into()),
        },
        "turn_failed" | "protocol_error" | "configuration_error" => SessionState::Waiting {
            why: Some("agent 出错".into()),
        },
        _ => return None,
    };
    Some(report::Update::StreamState(state))
}

///
///
fn settled(ongoing: Option<&SessionState>) -> SessionState {
    match ongoing {
        Some(state) => state.clone(),
        None => SessionState::Waiting {
            why: Some("查看结果".into()),
        },
    }
}

async fn serve_client(
    inner: Arc<Inner>,
    mut exited: watch::Receiver<Option<i32>>,
    stream: UnixStream,
    guard:Option<Arc<crate::admission::Connection>>,
) -> Result<()> {
    let (mut rd, mut wr) = stream.into_split();

    let mut rx = inner.bus.subscribe();
    let history: Vec<Arc<[u8]>> = inner
        .history
        .lock()
        .map(|h| h.iter().cloned().collect())
        .unwrap_or_default();

    for chunk in history {
        write_output(&mut wr, &chunk).await?;
    }

    let mut buf = vec![0u8; 16 * 1024];
    let mut pending = Vec::new();
    loop {
        tokio::select! {
            read = rd.read(&mut buf) => {
                let n = read.context("Failed to read client")?;
                if n == 0 {
                    return Ok(());
                }
                if let Some(guard)=&guard {guard.check()?;}
                pending.extend_from_slice(&buf[..n]);
                let mut probes = Vec::new();
                let attached = drain_client_frames(&inner, &mut pending, &mut probes)?;
                for nonce in probes {
                    let nonce: String = nonce.iter().map(|b| format!("{b:02x}")).collect();
                    let reply = serde_json::json!({"type":"agent_input_transport", "version":1,
                        "nonce":nonce, "max_input_bytes":texo_proto::attach::MAX_INPUT_PAYLOAD, "input_barrier":true});
                    write_output(&mut wr, format!("{reply}\n").as_bytes()).await?;
                }
                if !attached {
                    return Ok(()); // Received Detach
                }
            }
            event = rx.recv() => {
                match event {
                    Ok(chunk) => write_output(&mut wr, &chunk).await?,
                    Err(broadcast::error::RecvError::Lagged(_)) => continue,
                    Err(broadcast::error::RecvError::Closed) => return Ok(()),
                }
            }
            changed = exited.changed() => {
                changed.ok();
                let code = { *exited.borrow_and_update() };
                if let Some(code) = code {
                    write_frame(&mut wr, &HostFrame::Exited { code }).await?;
                    return Ok(());
                }
            }
        }
    }
}

fn drain_client_frames(
    inner: &Arc<Inner>,
    pending: &mut Vec<u8>,
    probes: &mut Vec<[u8; 16]>,
) -> Result<bool> {
    loop {
        match ClientFrame::decode(pending) {
            Ok(Some((frame, used))) => {
                pending.drain(..used);
                match frame {
                    ClientFrame::Input(bytes) => {
                        if let Some(tx) = inner.to_child.lock().unwrap_or_else(|e| e.into_inner()).as_ref() {
                            tx.send(bytes).context("runtime stdin queue closed")?;
                        } else {
                            // A recovery generation has no stdin queue yet.
                            // Preserve the upstream stop intent during backoff,
                            // but never claim this Input entered a runtime queue.
                            if serde_json::from_slice::<serde_json::Value>(&bytes).is_ok_and(|v| v["type"] == "cancel") {
                                inner.monitor.lock().unwrap_or_else(|e| e.into_inner()).stopped = true;
                            }
                            bail!("runtime stdin queue unavailable during recovery");
                        }
                    }
                    ClientFrame::PasteShellCommand(_) => anyhow::bail!("shell 命令填回仅支持交互终端"),
                    ClientFrame::Resize { .. } => {}
                    ClientFrame::Detach => return Ok(false),
                    ClientFrame::ProbeAgentInput { nonce } => probes.push(nonce),
                }
            }
            Ok(None) => return Ok(true), // Partial frame. Wait for more bytes.
            Err(e) => bail!("Cannot decode client frame: {e}"),
        }
    }
}

async fn write_frame(wr: &mut tokio::net::unix::OwnedWriteHalf, frame: &HostFrame) -> Result<()> {
    wr.write_all(&frame.to_bytes())
        .await
        .context("Failed to write client")
}

/// Runtime records can exceed one attach payload. Preserve every original byte
/// and its delimiter while keeping each wire frame within the existing bound.
/// Replay and live output share this writer; neither is a smaller transcript.
async fn write_output(wr: &mut tokio::net::unix::OwnedWriteHalf, bytes: &[u8]) -> Result<()> {
    if bytes.is_empty() {
        return write_frame(wr, &HostFrame::Output(Vec::new())).await;
    }
    for chunk in bytes.chunks(texo_proto::attach::MAX_PAYLOAD) {
        write_frame(wr, &HostFrame::Output(chunk.to_vec())).await?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    #[tokio::test]
    async fn explicit_termination_stops_nonreading_runtime_but_not_its_peer() {
        let mut command=std::process::Command::new("/bin/sleep");command.arg("30");
        let host=super::StreamHost::spawn(command,None).unwrap();
        let mut other=std::process::Command::new("/bin/sleep");other.arg("30");
        let peer=super::StreamHost::spawn(other,None).unwrap();
        host.terminate().await;
        let stopped=host.exited_rx.borrow().is_some();
        let peer_alive=peer.exited_rx.borrow().is_none();
        peer.terminate().await;
        assert!(stopped,"EOF alone cannot stop a nonreading runtime");
        assert!(peer_alive,"explicit termination must not signal another session");
    }
    #[tokio::test]
    async fn explicit_termination_escalates_for_runtime_ignoring_term() {
        let mut command=std::process::Command::new("/bin/sh");
        command.args(["-c","trap '' TERM; exec /bin/sleep 30"]);
        let host=super::StreamHost::spawn(command,None).unwrap();
        tokio::time::sleep(std::time::Duration::from_millis(100)).await;
        host.terminate().await;
        assert!(host.exited_rx.borrow().is_some());
    }
    #[tokio::test]
    async fn detach_or_cancelled_serve_does_not_terminate_runtime() {
        let mut command=std::process::Command::new("/bin/sleep");command.arg("30");
        let host=std::sync::Arc::new(super::StreamHost::spawn(command,None).unwrap());
        let path=std::env::temp_dir().join(format!("texo-stream-detach-{}-{}.sock",std::process::id(),std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()));
        let listener=tokio::net::UnixListener::bind(&path).unwrap();let serving=host.clone();
        let task=tokio::spawn(async move {serving.serve(listener).await});
        let client=tokio::net::UnixStream::connect(&path).await.unwrap();drop(client);
        tokio::time::sleep(std::time::Duration::from_millis(50)).await;task.abort();let _=task.await;
        let alive=host.exited_rx.borrow().is_none();host.terminate().await;
        let _=std::fs::remove_file(path);
        assert!(alive,"disconnect/cancellation is not an explicit archive or close");
    }
    use super::*;

    #[tokio::test]
    async fn owned_agent_restarts_with_the_same_host_and_explicit_stop_ends_recovery() {
        let root = std::env::temp_dir().join(format!("texo-recovery-{}-{}", std::process::id(), rand_stamp()));
        std::fs::create_dir_all(&root).unwrap();
        let count = root.join("count");
        let mut command = Command::new("/bin/sh");
        command.env("COUNT_FILE", &count).args(["-c", r#"
            n=0; test ! -f "$COUNT_FILE" || n=$(cat "$COUNT_FILE")
            n=$((n+1)); echo "$n" > "$COUNT_FILE"
            echo '{"type":"session_started","seq":1}'
            echo '{"type":"configuration_applied","seq":2}'
            test "$n" -ge 5 || exit 1
            cat
        "#]);
        let host = StreamHost::spawn_with_recovery(command, None, true).unwrap();
        let until = tokio::time::Instant::now() + std::time::Duration::from_secs(55);
        while std::fs::read_to_string(&count).unwrap_or_default().trim() != "5"
            || host.inner.recovering.load(Ordering::SeqCst) {
            assert!(tokio::time::Instant::now() < until, "agent did not recover");
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
        assert!(host.exited_rx.borrow().is_none());
        assert_eq!(host.inner.generation.load(Ordering::SeqCst), 4);
        host.terminate().await;
        tokio::time::sleep(std::time::Duration::from_millis(100)).await;
        assert_eq!(std::fs::read_to_string(&count).unwrap().trim(), "5");
        assert!(host.exited_rx.borrow().is_some());
        std::fs::remove_dir_all(root).unwrap();
    }

    #[tokio::test]
    async fn stop_during_backoff_never_spawns_another_runtime() {
        let mut command = Command::new("/bin/sh");
        command.args(["-c", "exit 1"]);
        let stopped = StreamHost::spawn_with_recovery(command, None, true).unwrap();
        while !stopped.inner.recovering.load(Ordering::SeqCst) {
            tokio::time::sleep(std::time::Duration::from_millis(10)).await;
        }
        stopped.terminate().await;
        tokio::time::sleep(std::time::Duration::from_millis(100)).await;
        assert_eq!(stopped.inner.generation.load(Ordering::SeqCst), 0);
    }

    fn rand_stamp() -> u128 {
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()
    }

    #[tokio::test]
    async fn replay_and_live_writer_preserve_full_bytes_across_utf8_and_frame_boundaries() {
        use tokio::io::AsyncReadExt;
        let (client,host)=tokio::net::UnixStream::pair().unwrap();
        let (_read,mut writer)=host.into_split();
        let mut expected=vec![b'x';texo_proto::attach::MAX_PAYLOAD-1];
        expected.extend_from_slice("原文 e\u{301}".as_bytes());
        expected.extend(std::iter::repeat_n(b'y',7*1024*1024));
        expected.push(b'\n');
        let bytes=expected.clone();
        let producer=tokio::spawn(async move {
            write_output(&mut writer,&bytes).await.unwrap();
            write_output(&mut writer,b"").await.unwrap();
            write_output(&mut writer,b"unterminated tail").await.unwrap();
        });
        let (mut reader,_write)=client.into_split();let mut wire=Vec::new();
        reader.read_to_end(&mut wire).await.unwrap();producer.await.unwrap();
        let mut actual=Vec::new();let mut sizes=Vec::new();let mut used=0;
        while let Some((frame,n))=HostFrame::decode(&wire[used..]).unwrap() {
            used+=n;
            let HostFrame::Output(bytes)=frame else {panic!("only Output");};
            sizes.push(bytes.len());assert!(bytes.len()<=texo_proto::attach::MAX_PAYLOAD);
            actual.extend_from_slice(&bytes);
        }
        expected.extend_from_slice(b"unterminated tail");
        assert_eq!(actual,expected);assert_eq!(used,wire.len());
        assert_eq!(sizes,[texo_proto::attach::MAX_PAYLOAD,texo_proto::attach::MAX_PAYLOAD,
            expected.len()-b"unterminated tail".len()-2*texo_proto::attach::MAX_PAYLOAD,0,b"unterminated tail".len()]);
        assert!(std::str::from_utf8(&actual).is_ok());
    }

    #[test]
    fn recovery_without_an_input_queue_cannot_acknowledge_input_or_revive_a_cancelled_backoff() {
        for (payload, cancelled) in [
            (b"{\"type\":\"prompt\",\"text\":\"one\"}\n".to_vec(), false),
            (b"{\"type\":\"cancel\"}\n".to_vec(), true),
        ] {
            let (bus, _) = broadcast::channel(4);
            let (exited, _) = watch::channel(None);
            let inner = Arc::new(Inner {
                bus,
                history: Mutex::new(Default::default()),
                to_child: Mutex::new(None),
                exited,
                stopping: AtomicBool::new(false),
                child_pid: AtomicU32::new(0),
                generation: AtomicU64::new(1),
                monitor: Mutex::new(Default::default()),
                recovery_serial: AtomicU64::new(0),
                recovering: AtomicBool::new(true),
                launch: Mutex::new(()),
                embedded: false, adapter: Mutex::new(None), crashed: AtomicBool::new(false),
            });
            let mut pending = ClientFrame::Input(payload).to_bytes();
            pending.extend_from_slice(&ClientFrame::ProbeAgentInput { nonce: [9; 16] }.to_bytes());
            pending.extend_from_slice(&ClientFrame::Detach.to_bytes());
            let mut probes = Vec::new();
            assert!(drain_client_frames(&inner, &mut pending, &mut probes).is_err());
            assert!(probes.is_empty(), "an unavailable queue must not confirm a nonce barrier");
            assert_eq!(inner.monitor.lock().unwrap().stopped, cancelled);
        }
    }

    #[test]
    fn verified_large_input_stays_whole_and_other_clients_cannot_interleave_its_bytes() {
        let (bus, _) = broadcast::channel(4);
        let (to_child, received) = mpsc::channel();
        let (exited, _) = watch::channel(None);
        let inner = Arc::new(Inner {
            bus,
            history: Mutex::new(std::collections::VecDeque::new()),
            to_child: Mutex::new(Some(to_child)),
            exited,
            stopping: AtomicBool::new(false),
            child_pid: AtomicU32::new(0),
            generation: AtomicU64::new(0),
            monitor: Mutex::new(Default::default()),
            recovery_serial: AtomicU64::new(0),
            recovering: AtomicBool::new(false),
            launch: Mutex::new(()),
            embedded: false, adapter: Mutex::new(None), crashed: AtomicBool::new(false),
        });
        let payload = vec![b'x'; texo_proto::attach::MAX_PAYLOAD + 37];
        let frame = ClientFrame::Input(payload.clone()).to_bytes();
        let mut probes = Vec::new();
        let mut a = frame[..frame.len() - 1].to_vec();
        assert!(drain_client_frames(&inner, &mut a, &mut probes).unwrap());
        assert!(
            received.try_recv().is_err(),
            "a partial attach frame must not enter shared stdin"
        );
        let nonce = [7; 16];
        let mut b = ClientFrame::ProbeAgentInput { nonce }.to_bytes();
        assert!(drain_client_frames(&inner, &mut b, &mut probes).unwrap());
        assert_eq!(probes, [nonce]);
        assert!(
            received.try_recv().is_err(),
            "probe is never a runtime command"
        );
        b = ClientFrame::Input(b"other complete command\n".to_vec()).to_bytes();
        drain_client_frames(&inner, &mut b, &mut probes).unwrap();
        a.push(*frame.last().unwrap());
        let barrier = [8;16];
        a.extend_from_slice(&ClientFrame::ProbeAgentInput { nonce:barrier }.to_bytes());
        drain_client_frames(&inner, &mut a, &mut probes).unwrap();
        assert_eq!(probes,[nonce,barrier]);
        assert_eq!(received.try_recv().unwrap(), b"other complete command\n".to_vec());
        assert_eq!(received.try_recv().unwrap(), payload);
        assert!(received.try_recv().is_err());
        drop(received); probes.clear();
        let mut closed = ClientFrame::Input(b"not queued\n".to_vec()).to_bytes();
        closed.extend_from_slice(&ClientFrame::ProbeAgentInput { nonce:barrier }.to_bytes());
        assert!(drain_client_frames(&inner,&mut closed,&mut probes).is_err());
        assert!(probes.is_empty(),"a closed runtime input queue must never acknowledge the barrier");
    }

    fn state(line: &str) -> Option<SessionState> {
        match state_for(&serde_json::from_str(line).ok()?, None) {
            Some(report::Update::StreamState(s)) => Some(s),
            _ => None,
        }
    }

    fn ongoing_notice(state: &str, next_at: Option<u64>) -> String {
        serde_json::json!({
            "type":"notice",
            "reason":"activity_status",
            "activity":{"state":state,"interval_seconds":240,"next_wake_at_ms":next_at}
        })
        .to_string()
    }

    fn update_state(activity: &mut LiveActivity, line: &str) -> Option<SessionState> {
        match activity.update(line) {
            Some(report::Update::StreamState(state)) => Some(state),
            _ => None,
        }
    }

    #[test]
    fn an_ongoing_activity_waits_for_its_own_wake_not_for_the_user() {
        let mut activity = LiveActivity::default();
        assert_eq!(live(&mut activity, "turn_started"), Some(SessionState::Busy { what: None }));
        assert_eq!(
            update_state(&mut activity, &ongoing_notice("waiting", Some(1793847490063))),
            Some(SessionState::Scheduled {
                next_at_ms: Some(1793847490063),
                interval_seconds: Some(240)
            })
        );
        assert_eq!(
            live(&mut activity, "turn_completed"),
            Some(SessionState::Scheduled {
                next_at_ms: Some(1793847490063),
                interval_seconds: Some(240)
            })
        );
        assert_eq!(live(&mut activity, "turn_started"), Some(SessionState::Busy { what: None }));
        assert_eq!(
            update_state(&mut activity, &ongoing_notice("waiting", Some(1793847730063))),
            Some(SessionState::Scheduled {
                next_at_ms: Some(1793847730063),
                interval_seconds: Some(240)
            })
        );
        assert_eq!(
            live(&mut activity, "turn_completed"),
            Some(SessionState::Scheduled {
                next_at_ms: Some(1793847730063),
                interval_seconds: Some(240)
            })
        );
    }

    #[test]
    fn a_session_without_ongoing_work_still_waits_for_the_user() {
        let mut activity = LiveActivity::default();
        live(&mut activity, "turn_started");
        assert_eq!(
            live(&mut activity, "turn_completed"),
            Some(SessionState::Waiting {
                why: Some("查看结果".into())
            })
        );
    }

    #[test]
    fn a_stopped_activity_hands_the_state_back_to_the_turn() {
        let mut activity = LiveActivity::default();
        live(&mut activity, "turn_started");
        update_state(&mut activity, &ongoing_notice("waiting", Some(1)));
        assert_eq!(update_state(&mut activity, &ongoing_notice("stopped", None)), None);
        assert_eq!(
            live(&mut activity, "turn_completed"),
            Some(SessionState::Waiting {
                why: Some("查看结果".into())
            })
        );
    }

    #[test]
    fn a_suspended_activity_really_is_waiting_for_a_human() {
        let mut activity = LiveActivity::default();
        let state = update_state(&mut activity, &ongoing_notice("suspended", None));
        assert_eq!(
            state,
            Some(SessionState::Waiting {
                why: Some(texo_proto::model::ONGOING_SUSPENDED.into())
            })
        );
        assert!(state.unwrap().wants_attention());
        assert!(!SessionState::Scheduled { next_at_ms: None, interval_seconds: Some(240) }.wants_attention());
    }

    #[test]
    fn approval_still_wins_over_an_ongoing_activity() {
        let mut activity = LiveActivity::default();
        live(&mut activity, "turn_started");
        update_state(&mut activity, &ongoing_notice("running", None));
        assert_eq!(
            live(&mut activity, "approval_required"),
            Some(SessionState::Waiting {
                why: Some("需要批准".into())
            })
        );
    }

    #[test]
    fn history_being_replayed_never_rewrites_the_state() {
        let mut activity = LiveActivity::default();
        assert!(activity.update(r#"{"type":"replay_begin"}"#).is_none());
        assert!(
            activity
                .update(r#"{"type":"turn_completed","seq":9}"#)
                .is_none(),
            "回放里的旧事不算数"
        );
        assert!(
            activity
                .update(r#"{"type":"assistant_delta","seq":10,"text":"旧"}"#)
                .is_none()
        );
        assert!(activity.update(r#"{"type":"replay_end"}"#).is_none());
        assert_eq!(
            match activity.update(r#"{"type":"turn_started","seq":11}"#) {
                Some(report::Update::StreamState(s)) => Some(s),
                _ => None,
            },
            Some(SessionState::Busy { what: None })
        );
    }

    fn live(activity: &mut LiveActivity, kind: &str) -> Option<SessionState> {
        match activity.update(&serde_json::json!({"type":kind}).to_string()) {
            Some(report::Update::StreamState(state)) => Some(state),
            _ => None,
        }
    }

    #[test]
    fn terminal_errors_settle_turn_requests_but_keep_async_questions() {
        for kind in ["protocol_error", "configuration_error"] {
            let mut activity = LiveActivity::default();
            live(&mut activity, "turn_started");
            update_state(&mut activity, r#"{"type":"approval_required","approval_id":"a"}"#);
            update_state(&mut activity, r#"{"type":"user_input_required","request_id":"sync"}"#);
            update_state(&mut activity, r#"{"type":"user_input_required","request_id":"async","delivery":"async"}"#);
            assert_eq!(live(&mut activity, kind), Some(SessionState::Waiting { why: Some("在问你".into()) }), "{kind}");
            assert_eq!(update_state(&mut activity, r#"{"type":"user_input_resolved","request_id":"async"}"#),
                       Some(SessionState::Waiting { why: Some("agent 出错".into()) }), "{kind}");
            assert_eq!(live(&mut activity, "tool_started"), None);
        }
    }

    #[test]
    fn nonterminal_errors_leave_the_current_turn_and_requests_intact() {
        for error in [
            r#"{"type":"protocol_error","operation":"workspace_trust","message":"cannot save trust"}"#,
            r#"{"type":"protocol_error","message":"unknown variant replay"}"#,
            r#"{"type":"protocol_error","operation":"replay"}"#,
            r#"{"type":"configuration_error","ready":true}"#,
        ] {
            let mut activity = LiveActivity::default();
            live(&mut activity, "turn_started");
            update_state(&mut activity, r#"{"type":"approval_required","approval_id":"a"}"#);
            update_state(&mut activity, r#"{"type":"user_input_required","request_id":"sync"}"#);
            assert_eq!(update_state(&mut activity, error), None, "{error}");
            assert_eq!(update_state(&mut activity, r#"{"type":"approval_resolved","approval_id":"a"}"#),
                       Some(SessionState::Waiting { why: Some("在问你".into()) }));
            assert_eq!(update_state(&mut activity, r#"{"type":"user_input_resolved","request_id":"sync"}"#),
                       Some(SessionState::Busy { what: None }));
        }
    }

    #[test]
    fn opening_a_cancelled_turn_keeps_outstanding_async_questions() {
        let mut activity = LiveActivity::default();
        live(&mut activity, "turn_started");
        update_state(&mut activity, r#"{"type":"user_input_required","request_id":"q","delivery":"async"}"#);
        let mut waiting = live(&mut activity, "turn_cancelled").unwrap();
        waiting.acknowledge_on_open();
        assert_eq!(waiting, SessionState::Waiting { why: Some("在问你".into()) });
        let mut stopped = update_state(&mut activity, r#"{"type":"user_input_resolved","request_id":"q"}"#).unwrap();
        assert_eq!(stopped, SessionState::Waiting { why: Some("已停止".into()) });
        stopped.acknowledge_on_open();
        assert_eq!(stopped, SessionState::Idle);
        assert_eq!(live(&mut activity, "turn_started"), Some(SessionState::Busy { what: None }));
    }

    #[test]
    fn late_progress_cannot_reopen_a_finished_turn() {
        for terminal in [
            "turn_completed",
            "turn_cancelled",
            "turn_failed",
            "protocol_error",
            "configuration_error",
        ] {
            let mut activity = LiveActivity::default();
            assert!(matches!(
                live(&mut activity, "turn_started"),
                Some(SessionState::Busy { .. })
            ));
            assert!(matches!(
                live(&mut activity, terminal),
                Some(SessionState::Waiting { .. })
            ));
            // Codex can emit all three for a command whose result arrives after
            // turn/completed, including a synthesized start for a forgotten item.
            for kind in [
                "tool_requested",
                "tool_started",
                "tool_completed",
                "assistant_delta",
                "assistant_message",
                "reasoning_delta",
                "reasoning_message",
                "approval_resolved",
                "approval_skipped",
                "user_input_resolved",
            ] {
                assert_eq!(live(&mut activity, kind), None, "{terminal} then {kind}");
            }
            assert!(matches!(
                live(&mut activity, "turn_started"),
                Some(SessionState::Busy { .. })
            ));
            assert!(matches!(
                live(&mut activity, "tool_completed"),
                Some(SessionState::Busy { .. })
            ));
        }
    }

    #[test]
    fn explicit_background_work_survives_late_tool_results() {
        let mut activity = LiveActivity::default();
        live(&mut activity, "turn_started");
        assert!(matches!(
            activity.update(r#"{"type":"turn_completed","background":true}"#),
            Some(report::Update::StreamState(SessionState::Busy {
                what: Some(_)
            }))
        ));
        assert_eq!(live(&mut activity, "tool_completed"), None);
        assert!(matches!(
            live(&mut activity, "background_cleared"),
            Some(SessionState::Waiting { .. })
        ));
        assert!(matches!(
            live(&mut activity, "background_started"),
            Some(SessionState::Busy { what: Some(_) })
        ));
        assert_eq!(live(&mut activity, "tool_started"), None);
        assert_eq!(live(&mut activity, "tool_completed"), None);
        assert!(matches!(
            live(&mut activity, "background_cleared"),
            Some(SessionState::Waiting { .. })
        ));
    }

    #[test]
    fn replay_cannot_open_or_close_the_live_turn() {
        let mut activity = LiveActivity::default();
        live(&mut activity, "turn_completed");
        for kind in [
            "replay_begin",
            "session_started",
            "turn_started",
            "tool_started",
            "replay_end",
        ] {
            assert_eq!(live(&mut activity, kind), None);
        }
        assert_eq!(live(&mut activity, "tool_completed"), None);
        live(&mut activity, "turn_started");
        for kind in ["replay_begin", "turn_completed", "replay_end"] {
            assert_eq!(live(&mut activity, kind), None);
        }
        assert!(matches!(
            live(&mut activity, "tool_completed"),
            Some(SessionState::Busy { .. })
        ));
    }

    #[test]
    fn approvals_async_questions_and_legacy_streams_keep_their_behavior() {
        let mut activity = LiveActivity::default();
        // Before any observed terminal boundary, preserve progress reporting.
        assert!(matches!(
            live(&mut activity, "tool_started"),
            Some(SessionState::Busy { .. })
        ));
        live(&mut activity, "turn_started");
        assert!(matches!(
            live(&mut activity, "approval_required"),
            Some(SessionState::Waiting { .. })
        ));
        assert!(matches!(
            live(&mut activity, "approval_resolved"),
            Some(SessionState::Busy { .. })
        ));
        live(&mut activity, "turn_completed");
        assert!(matches!(
            live(&mut activity, "user_input_required"),
            Some(SessionState::Waiting { .. })
        ));
        assert_eq!(live(&mut activity, "user_input_resolved"), None);
        live(&mut activity, "session_started");
        assert!(matches!(
            live(&mut activity, "tool_started"),
            Some(SessionState::Busy { .. })
        ));
        // The legacy Claude stream has no turn_started event.
        for kind in ["assistant", "user", "result", "assistant"] {
            assert!(live(&mut activity, kind).is_some());
        }
    }

    #[test]
    fn stream_reader_forwards_late_results_without_reporting_busy() {
        let events = [
            r#"{"type":"turn_started","seq":1}"#,
            r#"{"type":"turn_completed","seq":2}"#,
            r#"{"type":"tool_requested","seq":3,"call_id":"late","name":"shell","summary":"preview server"}"#,
            r#"{"type":"tool_started","seq":4,"call_id":"late"}"#,
            r#"{"type":"tool_completed","seq":5,"call_id":"late","success":false}"#,
        ];
        let transcript = events.join("\n") + "\n";
        let mut command = Command::new("/bin/sh");
        command
            .arg("-c")
            .arg(format!("cat <<'EVENTS'\n{transcript}EVENTS\n"));
        let (tx, rx) = mpsc::channel();
        let host = StreamHost::spawn(command, Some(tx)).unwrap();
        let mut states = Vec::new();
        loop {
            match rx.recv_timeout(std::time::Duration::from_secs(5)) {
                Ok(report::Update::StreamState(state)) => states.push(state),
                Ok(_) => {}
                Err(mpsc::RecvTimeoutError::Disconnected) => break,
                Err(error) => panic!("stream reader did not finish: {error}"),
            }
        }
        assert_eq!(
            states,
            vec![
                SessionState::Busy { what: None },
                SessionState::Waiting {
                    why: Some("查看结果".into())
                }
            ]
        );
        let forwarded: Vec<u8> = host
            .inner
            .history
            .lock()
            .unwrap()
            .iter()
            .flat_map(|chunk| chunk.iter().copied())
            .collect();
        assert_eq!(
            forwarded,
            transcript.as_bytes(),
            "late output still reaches the transcript"
        );
    }

    #[test]
    fn a_finished_turn_asks_for_attention_rather_than_going_quiet() {
        assert_eq!(
            state(r#"{"type":"result","subtype":"success"}"#),
            Some(SessionState::Waiting {
                why: Some("查看结果".into())
            })
        );
    }

    #[test]
    fn talking_and_tool_results_both_count_as_working() {
        assert_eq!(
            state(r#"{"type":"assistant","message":{}}"#),
            Some(SessionState::Busy { what: None })
        );
        assert_eq!(
            state(r#"{"type":"user","message":{}}"#),
            Some(SessionState::Busy { what: None })
        );
    }

    ///
    #[test]
    fn a_turn_that_leaves_background_work_is_still_busy() {
        let mut activity = LiveActivity::default();
        assert!(matches!(
            activity.update(r#"{"type":"background_started","seq":8}"#),
            Some(report::Update::StreamState(SessionState::Busy {
                what: Some(_)
            }))
        ));
        activity.replaying = true;
        assert!(
            activity
                .update(r#"{"type":"background_started","seq":8}"#)
                .is_none()
        );
        assert_eq!(
            state(r#"{"type":"turn_completed","seq":4,"background":true}"#),
            Some(SessionState::Busy {
                what: Some("后台".into())
            })
        );
        for line in [
            r#"{"type":"turn_completed","seq":4}"#,
            r#"{"type":"turn_completed","seq":4,"background":false}"#,
            r#"{"type":"turn_completed","seq":4,"background":"yes"}"#,
        ] {
            assert_eq!(
                state(line),
                Some(SessionState::Waiting {
                    why: Some("查看结果".into())
                }),
                "{line}"
            );
        }
        assert_eq!(
            state(r#"{"type":"background_cleared","seq":7}"#),
            Some(SessionState::Waiting {
                why: Some("查看结果".into())
            })
        );
        assert_eq!(
            state(r#"{"type":"turn_failed","seq":5,"background":true}"#),
            Some(SessionState::Waiting {
                why: Some("agent 出错".into())
            })
        );
        assert_eq!(
            state(r#"{"type":"turn_cancelled","seq":6,"background":true}"#),
            Some(SessionState::Waiting {
                why: Some("已停止".into())
            })
        );
    }

    #[test]
    fn an_unfamiliar_event_changes_nothing_instead_of_guessing() {
        assert!(state(r#"{"type":"system","subtype":"init"}"#).is_none());
        assert!(state(r#"{"type":"something_new_in_a_later_version"}"#).is_none());
    }

    #[test]
    fn panel_events_drive_the_same_sidebar_state_machine() {
        assert_eq!(
            state(r#"{"type":"assistant_message","seq":2,"item":"m1","text":"全文"}"#),
            Some(SessionState::Busy { what: None })
        );
        assert_eq!(
            state(r#"{"type":"turn_started","seq":3}"#),
            Some(SessionState::Busy { what: None })
        );
        assert_eq!(
            state(r#"{"type":"turn_completed","seq":4}"#),
            Some(SessionState::Waiting {
                why: Some("查看结果".into())
            })
        );
        assert_eq!(
            state(r#"{"type":"approval_required","seq":5}"#),
            Some(SessionState::Waiting {
                why: Some("需要批准".into())
            })
        );
        assert_eq!(
            state(r#"{"type":"turn_cancelled","seq":6}"#),
            Some(SessionState::Waiting {
                why: Some("已停止".into())
            })
        );
        assert_eq!(
            state(r#"{"type":"configuration_required","seq":7}"#),
            Some(SessionState::Waiting {
                why: Some("需要配置".into())
            })
        );
        assert_eq!(
            state(r#"{"type":"configuration_applied","seq":8}"#),
            Some(SessionState::Idle)
        );
    }

    #[test]
    fn a_title_event_renames_the_session_instead_of_changing_its_state() {
        match state_for(&serde_json::json!({"type":"title","seq":9,"text":"  修 CI\u{0007} "}), None) {
            Some(report::Update::State(ShellEvent::TitleChanged(title))) => {
                assert_eq!(title, "修 CI", "洗掉控制字符和首尾空白");
            }
            Some(_) => panic!("title 该映射成改名，实际映射成了别的上报"),
            None => panic!("title 该映射成改名，实际被当成不认识的事件丢了"),
        }
        assert!(
            state_for(&serde_json::json!({"type":"title","seq":10,"text":"   "}), None).is_none(),
            "空名字不报，免得把已有的名字洗掉"
        );
    }

    #[test]
    fn a_line_that_is_not_json_is_ignored_rather_than_crashing_the_reader() {
        assert!(state("这不是 JSON").is_none());
        assert!(state("").is_none());
    }
}
