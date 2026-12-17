//!

use std::path::PathBuf;
use std::sync::Mutex;
use std::time::Instant;

use anyhow::{Context, Result};
use base64::Engine;
use texo_proto::broker::{Envelope, Event, Request, Response};
use texo_proto::{Liveness, Session, SessionId, SessionKind, SessionState};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::{UnixListener, UnixStream};
use tokio::sync::broadcast;

use crate::hosts;
use crate::remotes::Remotes;
use crate::state::{Update, Workspace};
use crate::title_gate::{Offer, TitleGate};

#[path = "session_lifecycle.rs"]
mod session_lifecycle;
#[path = "session_cleanup.rs"]
mod session_cleanup;
#[path = "restart_intent.rs"]
mod restart_intent;
#[path = "auto_recovery.rs"]
mod auto_recovery;
#[path = "shell_resume.rs"]
mod shell_resume;
#[path = "supervision.rs"]
mod supervision;
#[path = "teams.rs"]
mod teams;
#[path="web_commands.rs"]
mod web_commands;
#[path="runtime_source.rs"]
mod runtime_source;
#[path="attach_admission.rs"]
mod attach_admission;
#[path = "file_preview.rs"]
mod file_preview;
#[path = "host_memory.rs"]
mod host_memory;

const EVENT_DEPTH: usize = 256;

const DEAD_HOST_SWEEP: std::time::Duration = std::time::Duration::from_secs(15);

pub struct Broker {
    runtime_source: Option<std::sync::Arc<runtime_source::Binding>>,
    pub(crate) workspace: std::sync::Arc<Mutex<Workspace>>,
    git_epoch: String,
    file_previews: std::sync::Arc<Mutex<file_preview::Leases>>,
    agent_files: tokio::sync::Mutex<crate::agent_files::Collector>,
    #[cfg(target_os = "macos")]
    isolation_standby: std::sync::Arc<session_cleanup::standby::Pool>,
    creating: tokio::sync::Mutex<()>,
    restarting: tokio::sync::Mutex<()>,
    host_memory: host_memory::Gate,
    browser_commands:tokio::sync::Mutex<()>,
    pub(crate) agent_sending: tokio::sync::Mutex<()>,
    supervision_history: std::sync::Arc<crate::agent_history::HistoryCache>,
    team_wake: std::sync::Arc<tokio::sync::Notify>,
    team_receipts: tokio::sync::watch::Sender<()>,
    #[cfg(texo_internal)]
    pub(crate) dispatch_wake: std::sync::Arc<tokio::sync::Notify>,
    #[cfg(texo_internal)]
    pub(crate) dispatcher: std::sync::Arc<crate::control_plane::dispatcher::DispatcherState>,
    #[cfg(test)]
    team_passes: std::sync::atomic::AtomicUsize,
    #[cfg(test)]
    team_scans: std::sync::atomic::AtomicUsize,
    supervision_cursor: Mutex<std::collections::HashMap<SessionId,usize>>,
    pub(crate) agent_history: std::sync::Arc<crate::agent_history::HistoryCache>,
    pub(crate) state_path: PathBuf,
    pub(crate) events: broadcast::Sender<Event>,
    ///
    pub(crate) remotes: std::sync::Arc<Remotes>,
    pub(crate) layout_engine: std::sync::Arc<crate::layout_engine::LayoutEngine>,
    pub(crate) settings_engine: std::sync::Arc<crate::settings_engine::SettingsEngine>,
    sync_engine: std::sync::Arc<crate::sync_engine::SyncEngine>,
    /// Serialize dirty-batch capture, SQLite commit and generation acknowledgment.
    /// The workspace lock is released during IO; changes made then remain dirty.
    saving: tokio::sync::Mutex<()>,
    ///
    shutdown: tokio::sync::Notify,
    titles: Mutex<TitleGate>,
    title_wake: tokio::sync::Notify,
    ///
    agent_archiver: AgentArchiver,
}

pub type AgentArchiver = Box<dyn Fn(texo_proto::AgentSession, bool, Liveness) + Send + Sync>;

impl Broker {
    pub fn new(mut workspace: Workspace, state_path: PathBuf) -> Self {
        let (events, _) = broadcast::channel(EVENT_DEPTH);
        let root = state_path
            .parent()
            .unwrap_or_else(|| std::path::Path::new("."))
            .to_path_buf();
        // Host-owned journal survives a broker outage followed by machine restart.
        let shell_ids: Vec<_> = workspace.sessions().iter().filter(|s| s.is_shell_session()).map(|s| s.id.clone()).collect();
        for id in shell_ids {
            let path = root.join("shell-commands").join(format!("{id}.json"));
            if let Ok(bytes) = std::fs::read(path) {
                if bytes.len() > 1024 * 1024 { continue; }
                if let Ok(commands) = serde_json::from_slice::<Vec<texo_proto::model::ShellCommand>>(&bytes)
                    && commands.len() <= 10 && commands.iter().all(|c| c.valid()) {
                    let _ = workspace.update_session(&id, |s| s.shell_commands = commands);
                }
            }
        }
        let remotes_file = root.join("remotes.json");
        let layout_engine = std::sync::Arc::new(crate::layout_engine::LayoutEngine::new(root.clone()));
        let settings_engine = std::sync::Arc::new(crate::settings_engine::SettingsEngine::new(root.clone()));
        let sync_engine = crate::sync_engine::SyncEngine::new(root, events.clone());
        let mut broker=Self {
            runtime_source:None,
            workspace: std::sync::Arc::new(Mutex::new(workspace)),
            git_epoch: texo_proto::creation::Intent::new(None, None).request_id,
            file_previews: Default::default(),
            agent_files: tokio::sync::Mutex::new(Default::default()),
            #[cfg(target_os = "macos")]
            isolation_standby: Default::default(),
            creating: tokio::sync::Mutex::new(()),
            restarting: tokio::sync::Mutex::new(()),
            host_memory: host_memory::Gate::default(),
            browser_commands:tokio::sync::Mutex::new(()),
            agent_sending: tokio::sync::Mutex::new(()),
            supervision_history: std::sync::Arc::new(crate::agent_history::HistoryCache::observations()),
            team_wake: Default::default(),
            team_receipts: tokio::sync::watch::channel(()).0,
            #[cfg(texo_internal)]
            dispatch_wake: Default::default(),
            #[cfg(texo_internal)]
            dispatcher: Default::default(),
            #[cfg(test)]
            team_passes: Default::default(),
            #[cfg(test)]
            team_scans: Default::default(),
            supervision_cursor: Mutex::new(Default::default()),
            agent_history: Default::default(),
            state_path,
            remotes: Remotes::load(remotes_file, events.clone()),
            layout_engine,
            settings_engine,
            sync_engine,
            events,
            saving: tokio::sync::Mutex::new(()),
            shutdown: tokio::sync::Notify::new(),
            titles: Mutex::new(TitleGate::default()),
            title_wake: tokio::sync::Notify::new(),
            agent_archiver: Box::new(|_, _, _| {}),
        };
        #[cfg(target_os = "macos")]
        session_cleanup::standby::Pool::recover(broker.cleanup_data_root());
        broker.runtime_source=runtime_source::Binding::capture(&broker).map(std::sync::Arc::new).ok();
        broker
    }

    pub fn with_agent_archiver(mut self, archiver: AgentArchiver) -> Self {
        self.agent_archiver = archiver;
        self
    }

    pub fn remotes(&self) -> &std::sync::Arc<Remotes> {
        &self.remotes
    }

    pub fn sync_engine(&self) -> &std::sync::Arc<crate::sync_engine::SyncEngine> {
        &self.sync_engine
    }

    pub async fn shutdown_requested(&self) {
        self.shutdown.notified().await
    }

    pub fn session_count(&self) -> usize {
        self.lock().sessions().len()
    }

    pub async fn serve(self: std::sync::Arc<Self>, listener: UnixListener) -> Result<()> {
        self.host_memory.sample(&self.events);
        tokio::spawn(self.clone().run_teams());
        #[cfg(texo_internal)]
        tokio::spawn(self.clone().run_auto_dispatcher());
        tokio::spawn(self.clone().flush_titles());
        tokio::spawn(self.clone().refresh_agent_files());
        tokio::spawn(self.clone().reap_dead_hosts());
        tokio::select! {
            result = self.clone().accept_clients(listener) => result,
            () = self.host_memory.monitor(&self.events) => unreachable!(),
        }
    }

    async fn accept_clients(self: std::sync::Arc<Self>, listener: UnixListener) -> Result<()> {
        loop {
            let (stream, _) = listener.accept().await.context("Failed to accept connection")?;
            #[cfg(unix)]
            if let Err(e) = crate::verify_peer_uid(&stream) {
                tracing::warn!("Rejected broker connection: {e:#}");
                drop(stream);
                continue;
            }
            let broker = self.clone();
            tokio::spawn(async move {
                if let Err(e) = broker.serve_client(stream).await {
                    tracing::debug!("Client disconnected: {e:#}");
                }
            });
        }
    }

    ///
    ///
    async fn reap_dead_hosts(self: std::sync::Arc<Self>) {
        let mut suspected = std::collections::HashSet::new();
        let mut tick = tokio::time::interval(DEAD_HOST_SWEEP);
        tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        loop {
            tokio::select! {
                _ = tick.tick() => {
                    if let Ok(mut leases) = self.file_previews.try_lock() { leases.reap(); }
                    self.reap_idle_histories().await;
                    self.reap_dead_hosts_once(&mut suspected).await;
                }
                (id, pid, admission) = hosts::next_host_exit() => {
                    suspected.remove(&id);
                    self.mark_unreachable_host(&id, Some((pid, admission.as_str()))).await;
                }
            }
            self.recover_dead_agent_hosts().await;
        }
    }

    async fn reap_idle_histories(&self) {
        let histories = [self.agent_history.clone(), self.supervision_history.clone()];
        // Deallocating cached transcripts must not occupy a Tokio worker or the
        // workspace lock. Reuse the existing maintenance tick; no new poller.
        match tokio::task::spawn_blocking(move || -> Result<()> {
            for cache in histories { cache.reap_idle()?; }
            Ok(())
        }).await {
            Ok(Ok(())) => {},
            result => tracing::warn!(?result, "Failed to reclaim idle history cache; will retry next iteration"),
        }
    }

    async fn reap_dead_hosts_once(&self, suspected: &mut std::collections::HashSet<SessionId>) {
        let hosted: Vec<(SessionId, PathBuf)> = self
            .lock()
            .sessions()
            .iter()
            .filter_map(|s| match &s.liveness {
                Liveness::Hosted { socket, .. } => Some((s.id.clone(), socket.clone())),
                _ => None,
            })
            .collect();
        if hosted.is_empty() {
            suspected.clear();
            return;
        }
        let unreachable = tokio::task::spawn_blocking(move || {
            hosted
                .into_iter()
                .filter(|(_, socket)| !crate::state::socket_is_live(socket))
                .map(|(id, _)| id)
                .collect::<Vec<_>>()
        })
        .await
        .unwrap_or_default();

        suspected.retain(|id| unreachable.contains(id));
        let mut confirmed = Vec::new();
        for id in unreachable {
            if suspected.insert(id.clone()) {
                continue; // Keep it after the first failed connection. Mark it dead only if the failure persists on the next pass.
            }
            suspected.remove(&id);
            confirmed.push(id);
        }
        for id in confirmed {
            self.mark_unreachable_host(&id, None).await;
        }
    }

    /// A wait() receipt can retire only that exact host generation. In
    /// particular a late exit from the old host cannot retire its replacement.
    async fn mark_unreachable_host(&self, id: &SessionId, expected: Option<(u32, &str)>) {
            let updated = self.lock().update_session(&id, |s| {
                if matches!(&s.liveness, Liveness::Hosted { socket, pid, admission }
                    if expected.is_none_or(|(expected_pid, birth)| expected_pid == *pid && admission.as_deref() == Some(birth))
                    && !crate::state::socket_is_live(socket)) {
                    s.liveness = Liveness::Restorable;
                    s.state = SessionState::Exited { code: -1 };
                }
            });
            let Update::Changed(session) = updated else {
                return;
            };
            tracing::info!(session = %session.id, "Host is no longer running; marking session as exited");
            if let Err(e) = self.save().await {
                tracing::warn!(session = %session.id, "Failed to persist exit state: {e:#}");
            }
            let _ = self.events.send(Event::SessionChanged { session });
    }

    async fn refresh_agent_files(self: std::sync::Arc<Self>) {
        let Some(root) = self.state_path.parent() else { return; };
        let mut activity = crate::agent_file_watch::Activity::new(root);
        let mut events = self.events.subscribe();
        let mut tick = tokio::time::interval(std::time::Duration::from_secs(30));
        tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        let mut next = tokio::time::Instant::now();
        loop {
            tokio::select! {
                _ = tick.tick() => {},
                _ = activity.changed() => {},
                event = events.recv() => match event {
                    // A restored session can point at an already-existing log;
                    // its metadata change must not wait for the slow fallback.
                    Ok(Event::SessionAdded { .. } | Event::SessionChanged { .. } | Event::SessionRemoved { .. })
                        | Err(broadcast::error::RecvError::Lagged(_)) => {},
                    _ => continue,
                },
            }
            // Busy streams retain the previous maximum collection rate. A
            // mutation during collection stays queued for the following pass.
            tokio::time::sleep_until(next).await;
            activity.reconcile(); activity.drain();
            for _ in 0..EVENT_DEPTH { if events.try_recv().is_err() { break; } }
            if let Err(error) = self.refresh_agent_files_once(&mut *self.agent_files.lock().await).await {
                tracing::debug!("Session file recovery deferred: {error:#}");
            }
            next = tokio::time::Instant::now() + std::time::Duration::from_secs(2);
        }
    }

    async fn refresh_agent_files_once(&self, collector: &mut crate::agent_files::Collector) -> Result<()> {
        let sessions: Vec<_> = self.lock().sessions().iter()
            .filter(|s| s.is_native_codex() && !s.archived && s.agent.is_some()).cloned().collect();
        collector.retain(&sessions);
        for query in sessions {
            if let Err(error) = self.refresh_agent_file_once(collector, query).await {
                tracing::debug!("Session file recovery deferred: {error:#}");
            }
        }
        Ok(())
    }

    async fn refresh_agent_file_once(&self, collector: &mut crate::agent_files::Collector, query: Session) -> Result<()> {
        let Some(root) = self.state_path.parent() else { return Ok(()) };
        let snapshot = match collector.collect(root, &query).await? {
            Some(snapshot) if snapshot.seen_own => snapshot,
            _ => return Ok(()),
        };
        let cursor = snapshot.file_cursor.clone();
        let updated = {
            let mut workspace = self.lock();
            let mut applied = false;
            let updated = workspace.update_session(&query.id, |s| {
                // IO can overlap a clear, archive or thread switch. Never apply
                // evidence collected against the state before that operation.
                if s.archived || !s.is_native_codex() || s.agent != query.agent
                    || s.touched_after != query.touched_after { return; }
                applied = true;
                let thread = s.agent.as_ref().map(|a| a.id.clone());
                let trusted = s.touched_thread == thread;
                if trusted && s.touched.is_empty() && s.touched_after.is_none() {
                    // Compatibility with explicit clears made before cursors
                    // existed. Future clears persist their exact event boundary.
                    s.touched_after = Some(snapshot.cursor);
                    return;
                }
                let mut files = snapshot.files;
                if trusted {
                    // A direct callback can precede its journal completion.
                    for path in &s.touched {
                        if !files.contains(path) { files.push(path.clone()); }
                    }
                }
                files.truncate(texo_proto::model::MAX_TOUCHED);
                s.touched = files;
                s.touched_thread = thread;
            });
            if applied { workspace.observe_touched_cursor(&query.id, cursor); }
            updated
        };
        self.changed(query.id, updated).await?;
        Ok(())
    }

    async fn file_change_cursor(&self, session: &SessionId) -> Option<texo_proto::model::FileChangeCursor> {
        let path = self.state_path.parent()?.join("agents").join(session.as_str()).join("events.jsonl");
        tokio::task::spawn_blocking(move || crate::agent_files::cursor(&path)).await.ok()?.ok()
    }

    ///
    pub async fn replay_pending_hooks(&self) -> Result<usize> {
        let Some(root) = self.state_path.parent() else { return Ok(0) };
        let dir = root.join("pending-hooks");
        let entries = match std::fs::read_dir(&dir) {
            Ok(entries) => entries,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(0),
            Err(e) => return Err(e).with_context(|| format!("Failed to read {}", dir.display())),
        };
        let mut paths = entries
            .filter_map(|entry| entry.ok().map(|e| e.path()))
            .filter(|path| path.extension().and_then(|s| s.to_str()) == Some("json"))
            .collect::<Vec<_>>();
        paths.sort();

        let mut replayed = 0;
        for path in paths {
            let requests: Vec<Request> = match std::fs::read(&path)
                .with_context(|| format!("Failed to read {}", path.display()))
                .and_then(|bytes| {
                    serde_json::from_slice(&bytes)
                        .with_context(|| format!("Failed to parse {}", path.display()))
                }) {
                Ok(requests) => requests,
                Err(e) => {
                    tracing::warn!("Corrupt queued hook: {e:#}");
                    let _ = std::fs::rename(&path, path.with_extension("bad"));
                    continue;
                }
            };

            let mut valid = true;
            for request in requests {
                if !matches!(
                    &request,
                    Request::SetSessionTask { .. }
                        | Request::SetSessionHandoff { .. }
                        | Request::SetSessionAgent { .. }
                        | Request::SetSessionState { .. }
                        | Request::TouchedFiles { .. }
                        | Request::CodexTouchedFiles { .. }
                ) {
                    tracing::warn!(file = %path.display(), "Queued hook contains out-of-scope requests; skipping");
                    valid = false;
                    break;
                }
                match self.try_handle(request).await? {
                    Response::Error { message } => {
                        tracing::warn!(file = %path.display(), %message, "Queued hook was not applied");
                    }
                    _ => {}
                }
            }
            if valid {
                std::fs::remove_file(&path)
                    .with_context(|| format!("Failed to delete {}", path.display()))?;
                replayed += 1;
            } else {
                let _ = std::fs::rename(&path, path.with_extension("bad"));
            }
        }
        Ok(replayed)
    }

    async fn serve_client(&self, stream: UnixStream) -> Result<()> {
        let (rd, mut wr) = stream.into_split();
        let mut lines = BufReader::new(rd).lines();
        // Owned by the request connection, so closing a client releases its watches.
        let mut git_watch: Option<crate::git_watch::GitWatch> = None;

        while let Some(line) = lines.next_line().await.context("Failed to read from client")? {
            if line.trim().is_empty() {
                continue;
            }
            let envelope: Envelope<Request> = match serde_json::from_str(&line) {
                Ok(e) => e,
                Err(e) => {
                    let res = Envelope::bare(Response::Error {
                        message: format!("Failed to parse request: {e}"),
                    });
                    write_line(&mut wr, &res).await?;
                    continue;
                }
            };

            if let Request::WatchGit { paths } = &envelope.body {
                let paths = paths.clone();
                let events = self.events.clone();
                let previous = git_watch.take();
                let (watch, result) = tokio::task::spawn_blocking(move || {
                    crate::git_watch::GitWatch::replace(previous, paths, events)
                }).await?;
                git_watch = watch;
                let body = match result {
                    Ok(()) => Response::Ok,
                    Err(e) => Response::Error { message: format!("Git watch: {e:#}") },
                };
                write_line(&mut wr, &Envelope { seq: envelope.seq, body }).await?;
                continue;
            }

            if let Request::Subscribe { git_changes } = envelope.body {
                write_line(&mut wr, &Envelope { seq: envelope.seq, body: Response::Ok }).await?;
                return self.stream_events(wr, git_changes).await;
            }

            let attach=match &envelope.body {Request::AttachSession{session,runtime}|Request::AttachAgent{session,runtime,..}=>Some((session,runtime.as_ref())),Request::AttachRuntime{session,runtime,..}=>Some((session,Some(runtime))),_=>None};
            if let Some((session,runtime))=attach {
                let _creating=if runtime.is_some(){Some(self.creating.lock().await)}else{None};
                let _restarting=if runtime.is_some(){Some(self.restarting.lock().await)}else{None};
                let target = if let Some(a)=runtime {if session.as_str()!=a.session {Err("runtime envelope target differs".into())}else{self.validate_attach(a).map_err(|e|e.to_string())}}else{self.host_socket(session)};
                let socket = match target {
                    Ok(socket) => socket,
                    Err(message) => {
                        write_line(
                            &mut wr,
                            &Envelope { seq: envelope.seq, body: Response::Error { message } },
                        )
                        .await?;
                        continue;
                    }
                };
                let mut upstream = match UnixStream::connect(&socket).await {
                    Ok(stream) => stream,
                    Err(e) => {
                        write_line(
                            &mut wr,
                            &Envelope {
                                seq: envelope.seq,
                                body: Response::Error {
                                    message: format!("Failed to connect to {}: {e}", socket.display()),
                                },
                            },
                        )
                        .await?;
                        continue;
                    }
                };
                if let Some(a)=runtime {
                    if let Err(error)=self.handshake_attach(&mut upstream,a).await {
                        write_line(&mut wr,&Envelope{seq:envelope.seq,body:Response::Error{message:format!("Original runtime is unconfirmed; did not attach: {error}")}}).await?;continue;
                    }
                }
                drop(_restarting);drop(_creating);
                write_line(&mut wr, &Envelope { seq: envelope.seq, body: Response::Ok }).await?;
                let reader = lines.into_inner();
                let pending = reader.buffer().to_vec();
                let sync = match &envelope.body {
                    Request::AttachAgent { after, epoch, before, first, .. } => Some((*after, epoch.clone(), *before, *first)),
                    Request::AttachRuntime { history: true, after, epoch, before, .. } => Some((*after, epoch.clone(), *before, false)),
                    _ => None,
                };
                if let Some((after, epoch, before, first)) = sync {
                    let path = self.state_path.parent().context("missing state root")?
                        .join("agents").join(session.as_str()).join("events.jsonl");
                    let validate=||self.validate_attach(runtime.unwrap()).map(|_|());
                    return crate::agent_history::serve_checked(self.agent_history.clone(), path,
                        reader.into_inner(), wr, upstream, pending, after, epoch, before, first,
                        runtime.as_ref().map(|_|&validate as &(dyn Fn()->Result<()>+Send+Sync))).await;
                }
                return if let Some(a)=runtime {self.splice_attached(reader.into_inner(),wr,upstream,pending,a.clone()).await}else{splice(reader.into_inner(), wr, upstream, pending).await};
            }

            if matches!(envelope.body, Request::Shutdown) {
                write_line(&mut wr, &Envelope { seq: envelope.seq, body: Response::Ok }).await?;
                tracing::info!("Received shutdown request (the client may be replacing Core after a version mismatch)");
                self.shutdown.notify_one();
                return Ok(());
            }

            let response = self.handle(envelope.body).await;
            write_line(&mut wr, &Envelope { seq: envelope.seq, body: response }).await?;
        }
        Ok(())
    }

    async fn stream_events(&self, mut wr: tokio::net::unix::OwnedWriteHalf, git_changes: bool) -> Result<()> {
        let mut rx = self.events.subscribe();
        loop {
            match rx.recv().await {
                Ok(Event::GitChanged { .. }) if !git_changes => continue,
                Ok(event) => write_line(&mut wr, &Envelope::bare(event)).await?,
                Err(broadcast::error::RecvError::Lagged(n)) => {
                    tracing::warn!("Subscriber is {n} events behind; disconnecting so it can reload the full state");
                    return Ok(());
                }
                Err(broadcast::error::RecvError::Closed) => return Ok(()),
            }
        }
    }

    async fn handle(&self, req: Request) -> Response {
        match self.try_handle(req).await {
            Ok(res) => res,
            Err(e) => Response::Error {
                message: format!("{e:#}"),
            },
        }
    }

    pub(crate) async fn try_handle(&self, req: Request) -> Result<Response> {
        match req {
            #[cfg(texo_internal)]
            Request::ControlPlaneQuery { query } => {
                if query.op == "dispatch.status" {
                    return Ok(Response::ControlPlaneReply {
                        reply: self.dispatcher_status().await?,
                    });
                }
                Ok(Response::ControlPlaneReply {
                    reply: crate::control_plane::query(self.state_path.parent().context("broker root")?, &self.creation_scope()?, &query).await?,
                })
            }
            #[cfg(texo_internal)]
            Request::ControlPlaneCommand { command } => {
                if command.op == "dispatch.tick" {
                    return Ok(Response::ControlPlaneReply {
                        reply: self.dispatcher_tick().await?,
                    });
                }
                if command.op == "dispatch.accept" {
                    return Ok(Response::ControlPlaneReply {
                        reply: self.handle_dispatch_accept(&command).await?,
                    });
                }
                let root = self.state_path.parent().context("broker root")?;
                let result = crate::control_plane::command(root, &self.creation_scope()?, &command).await;
                // Also notify partial durable changes (e.g. saved completion, failed release).
                self.sync_engine().local_control_plane_changed();
                self.dispatch_wake.notify_one();
                Ok(Response::ControlPlaneReply { reply: result? })
            }
            #[cfg(not(texo_internal))]
            Request::ControlPlaneQuery { .. } | Request::ControlPlaneCommand { .. } => {
                Ok(Response::Error {
                    message: "capability_missing: control plane is not available in this edition"
                        .into(),
                })
            }
            Request::ListSessions { include_archived } => {
                let state = self.lock();
                Ok(Response::Sessions {
                    sessions: state
                        .sessions()
                        .iter()
                        .filter(|s| include_archived || !s.archived)
                        .cloned()
                        .collect(),
                })
            }

            Request::Hello => Ok(Response::Hello {
                build: texo_proto::BUILD_SHA.to_string(),
                pid: std::process::id(),
                exe: std::env::current_exe()
                    .ok()
                    .map(|p| p.display().to_string()),
                features: texo_proto::broker::FEATURES.iter().map(|s| s.to_string()).collect(),
            }),

            Request::ReadAgentHistory {session,epoch,before} => {
                let target=self.lock().sessions().iter().find(|s|s.id==session).cloned().context("Session not found")?;
                anyhow::ensure!(matches!(target.kind,SessionKind::AgentStream{..}),"Only event-stream session history is supported");
                let path=self.state_path.parent().context("missing state root")?.join("agents").join(session.as_str()).join("events.jsonl");
                let cache=self.agent_history.clone();
                let page=tokio::task::spawn_blocking(move||cache.read(&path,None,epoch.as_deref(),before)).await??;
                Ok(Response::AgentHistory{session,page})
            }
            Request::AgentTeam { control } => Ok(Response::AgentTeam { result: self.team_action(control).await? }),
            Request::AgentTeamRelay {command} => Ok(Response::AgentTeam {result:self.team_relay(command)?}),
            Request::SessionSupervision {control} => Ok(Response::SessionSupervision {result:self.supervision_action(control).await?}),
            Request::AgentSession { session, control } => {
                let target = self.lock().sessions().iter().find(|s| s.id == session).cloned()
                    .context("Session not found")?;
                anyhow::ensure!(matches!(target.kind, SessionKind::AgentStream { .. }), "Only native Agent sessions are supported; terminal keystrokes are not injected");
                let root = self.state_path.parent().context("missing state root")?;
                let socket = self.host_socket(&session).ok();
                use texo_proto::agent_session::Action;
                let reading = matches!(control, Action::Read { .. } | Action::Observe);
                let mut result = if matches!(control, Action::Observe) {
                    self.observe_session(&session).await?
                } else if matches!(control, Action::ReadModel | Action::SetModel { .. }) {
                    let generation = match &target.liveness {
                        Liveness::Hosted { admission: Some(host), .. } if !target.archived =>
                            Some(texo_proto::runtime::journal_generation(host)),
                        _ => None,
                    };
                    crate::agent_control::model_control(root, &session, socket.as_deref(),
                        generation.as_deref(), &self.agent_history, control).await?
                }
                    else { crate::agent_control::run(root, &session, socket.as_deref(), &self.agent_history, &self.agent_sending, control).await? };
                if reading {result["session_archived"]=serde_json::json!(target.archived);
                    result["session_exited"]=serde_json::json!(matches!(target.liveness,Liveness::Restorable) && matches!(target.state,SessionState::Exited{..}));}
                Ok(Response::AgentSession { result })
            }
            Request::SessionLifecycle {control} => self.lifecycle(control).await,
            Request::SessionCleanup {control} => self.handle_session_cleanup(control).await,
            Request::CreateSessionOnce { kind, title, parent, creation, source, spawn_fingerprint } =>
                self.create_once(kind, title, parent, creation, source, spawn_fingerprint).await,
            Request::ReadRuntime{origin,epoch,before}=>self.read_runtime(origin,epoch,before).await,
            Request::ReadRuntimeDraftProof(request)=>self.read_runtime_draft_proof(request).await,
            Request::RuntimeSessions => self.runtime_sessions(),
            Request::RuntimeCatalog { include_archived } => self.runtime_catalog(include_archived),
            Request::CreationScope => Ok(Response::CreationScope{scope:self.creation_scope()?}),
            Request::RestartSessionOnce {session,cols,rows,restart} => self.restart_once(session,cols,rows,restart).await,
            Request::GetRestart {request_id,resource} => self.get_restart(&request_id,&resource),
            Request::GetCreation {request_id,resource} => {
                anyhow::ensure!(resource.as_ref().is_none_or(|id| self.creation_scope().is_ok_and(|scope| *id == scope)), "creation resource changed");
                let _guard=self.creating.lock().await;
                let receipt=self.creation_receipt(&request_id)?;
                let session=receipt.as_ref().and_then(|r|self.lock().sessions().iter().find(|s|s.id==r.session&&(!r.specification.get("source").is_some()||s.creation.as_ref()==Some(&r.intent))).cloned());
                Ok(Response::Creation{receipt:receipt.map(Box::new),session:session.map(Box::new)})
            }
            Request::CreateSession {
                kind,
                title,
                parent,
            } => self.create_session(kind, title, parent, None, false).await,

            Request::CloseSession { session } => {
                if !self.lock().sessions().iter().any(|s| s.id == session) {
                    return Ok(Response::Error {
                        message: format!("Session {session} not found"),
                    });
                }
                let report = self.close_session_with_cleanup(&session, false, false).await?;
                if !report.warnings.is_empty() {
                    tracing::warn!(session = %session, warnings = ?report.warnings, "Session deletion cleanup warnings");
                }
                Ok(Response::Ok)
            }

            Request::SetSessionArchived { session, archived } => {
                if !self.lock().sessions().iter().any(|s| s.id == session) {
                    return Ok(Response::Error {
                        message: format!("Session {session} not found"),
                    });
                }
                let report = if archived {
                    self.archive_session_with_cleanup(&session, false, false).await?
                } else {
                    self.unarchive_session_with_restore(&session).await?
                };
                if !report.warnings.is_empty() {
                    tracing::warn!(session = %session, archived, warnings = ?report.warnings, "Session archival cleanup warnings");
                }
                Ok(Response::Ok)
            }

            Request::RestartSession {
                session,
                cols,
                rows,
            } => {
                let _guard = self.restarting.lock().await;
                self.restart_session(session, cols, rows).await
            },

            Request::AcknowledgeSession { session } => {
                let updated = self
                    .lock()
                    .update_session(&session, |s| s.state.acknowledge_on_open());
                self.changed(session, updated).await
            }

            Request::RenameSession { session, title } => {
                let updated = match title {
                    Some(title) => {
                        let trimmed = texo_proto::model::sanitize_title(&title);
                        if trimmed.is_empty() {
                            return Ok(Response::Error {
                                message: "Name must not be empty".into(),
                            });
                        }
                        self.lock().update_session(&session, |s| {
                            s.title = trimmed;
                            s.renamed = true;
                        })
                    }
                    None => self.lock().update_session(&session, |s| {
                        s.renamed = false;
                        s.title = Workspace::default_title(&s.kind);
                    }),
                };
                self.changed(session, updated).await
            }

            Request::SetSessionContentTitle { session, title } => {
                let title = Self::clean_opt(title);
                let terminal_title = self.lock().sessions().iter().find(|s| s.id == session).and_then(|s| {
                    matches!(s.kind, SessionKind::Terminal { .. }).then(|| s.content_title.clone())
                });
                if let Some(current) = terminal_title {
                    let offer = self.titles().offer(&session, title.clone(), current.as_deref(), Instant::now());
                    if offer == Offer::Held {
                        self.title_wake.notify_one();
                        return Ok(Response::Ok);
                    }
                }
                self.set_content_title(session, title).await
            }

            Request::WebSessionCommand {intent,mutation}=>self.web_command(intent,Some(mutation)).await,
            Request::WebSessionQuery {intent}=>self.web_command(intent,None).await,
            Request::WebSessions => {
                let resource=self.creation_scope()?;
                let sessions:Vec<_>=self.lock().sessions().iter().filter(|s|matches!(s.kind,SessionKind::Web{..})).cloned().collect();
                let binding_generations=sessions.iter().filter_map(|s|match s.kind {SessionKind::Web{binding_generation,..}=>Some((s.id.clone(),binding_generation)),_=>None}).collect();
                let metadata_revisions=sessions.iter().filter_map(|s|match s.kind {SessionKind::Web{metadata_revision,..}=>Some((s.id.clone(),metadata_revision)),_=>None}).collect();
                Ok(Response::WebSessions {resource,sessions,binding_generations,metadata_revisions,profile_reference_clear_archived:true})
            }

            Request::SetSessionUrl { session, url } => {
                let url = texo_proto::normalize_url(&url);
                let mut wrong_kind = false;
                let updated = self.lock().update_session(&session, |s| {
                    let SessionKind::Web { url: current, .. } = &mut s.kind else {
                        wrong_kind = true;
                        return;
                    };
                    *current = url.clone();
                    if !s.renamed {
                        s.title = url.clone();
                    }
                });
                if wrong_kind {
                    return Ok(Response::Error {
                        message: format!("Session {session} is not a web session and has no URL"),
                    });
                }
                self.changed(session, updated).await
            }

            Request::SetShellCommands { session, commands } => {
                if commands.len() > 10 || commands.iter().any(|c| !c.valid()) {
                    return Ok(Response::Error { message: "命令记录无效或超过上限".into() });
                }
                let updated = self.lock().update_session(&session, |s| {
                    if s.is_shell_session() && !s.archived { s.shell_commands = commands; }
                });
                self.changed(session, updated).await
            }

            Request::SetSessionCwd { session, cwd } => {
                //
                if !cwd.is_absolute() {
                    return Ok(Response::Error {
                        message: format!("cwd must be an absolute path: {}", cwd.display()),
                    });
                }
                let mut wrong_kind = false;
                let updated = self.lock().update_session(&session, |s| {
                    let SessionKind::Terminal { cwd: current, .. } = &mut s.kind else {
                        wrong_kind = true;
                        return;
                    };
                    if !s.archived {
                        *current = cwd.clone();
                    }
                });
                if wrong_kind {
                    return Ok(Response::Error {
                        message: format!("Session {session} is not a terminal session and has no cwd"),
                    });
                }
                self.changed(session, updated).await
            }

            Request::SetSessionWebProfile { session, profile } => {
                let profile = Self::clean_opt(profile);
                let mut wrong_kind = false;
                let updated = self.lock().update_session(&session, |s| {
                    let SessionKind::Web {
                        profile: current, ..
                    } = &mut s.kind
                    else {
                        wrong_kind = true;
                        return;
                    };
                    *current = profile.clone();
                });
                if wrong_kind {
                    return Ok(Response::Error {
                        message: format!("Session {session} is not a web session and has no browser profile"),
                    });
                }
                self.changed(session, updated).await
            }

            Request::SetSessionTask { session, task } => {
                let task = Self::clean_opt(task);
                let updated = self.lock().update_session(&session, |s| {
                    if !s.archived { s.task = task }
                });
                self.changed(session, updated).await
            }

            Request::SetSessionHandoff { session, handoff } => {
                let handoff = handoff
                    .as_deref()
                    .map(texo_proto::model::sanitize_handoff)
                    .filter(|h| !h.is_empty());
                let updated = self.lock().update_session(&session, |s| {
                    if !s.archived { s.handoff = handoff }
                });
                self.changed(session, updated).await
            }

            Request::TouchedFiles { session, paths } => {
                let updated = self.lock().update_touched_session(&session, |s| {
                    // Old hosts can outlive this broker. Their shell observations
                    // cannot prove ownership and must not repopulate a native list.
                    if s.is_native_codex() { return false; }
                    for path in &paths {
                        s.touched.retain(|p| p != path);
                        s.touched.insert(0, path.clone());
                    }
                    s.touched.truncate(texo_proto::model::MAX_TOUCHED);
                    !paths.is_empty()
                });
                self.changed(session, updated).await
            }

            Request::CodexTouchedFiles { session, thread_id, paths, replay } => {
                let updated = self.lock().update_touched_session(&session, |s| {
                    if !s.is_native_codex()
                        || s.agent.as_ref().is_none_or(|agent| agent.id != thread_id)
                    { return false; }
                    let initialized = s.touched_thread.as_ref() == Some(&thread_id);
                    if replay && initialized { return false; }
                    if !initialized {
                        s.touched.clear();
                        s.touched_thread = Some(thread_id);
                    }
                    for path in paths.iter().filter(|p| std::path::Path::new(p).is_absolute()) {
                        s.touched.retain(|p| p != path);
                        s.touched.insert(0, path.clone());
                    }
                    s.touched.truncate(texo_proto::model::MAX_TOUCHED);
                    paths.iter().any(|p| std::path::Path::new(p).is_absolute())
                });
                self.changed(session, updated).await
            }

            Request::ClearTouchedFiles { session } => {
                let cursor = self.file_change_cursor(&session).await;
                let updated = self
                    .lock()
                    .update_session(&session, |s| {
                        s.touched.clear();
                        if s.is_native_codex() {
                            s.touched_thread = s.agent.as_ref().map(|agent| agent.id.clone());
                            s.touched_after = cursor;
                        }
                    });
                self.changed(session, updated).await
            }

            Request::SetSessionAgent { session, agent } => {
                if let Some(agent) = &agent
                    && !texo_proto::model::valid_agent_id(&agent.id)
                {
                    return Ok(Response::Error {
                        message: format!("Invalid agent session ID: {:?}", agent.id),
                    });
                }
                if let Some(handle) = &agent
                    && self.lock().sessions().iter().any(|s| s.id == session && !s.archived && s.is_shell_session())
                {
                    self.note_shell_agent(&session, &handle.id);
                }
                let changing_thread = self.lock().sessions().iter().find(|s| s.id == session)
                    .is_some_and(|s| s.agent.is_some() && s.agent.as_ref().map(|a| (&a.tool, &a.id))
                        != agent.as_ref().map(|a| (&a.tool, &a.id)));
                let cursor = if changing_thread { self.file_change_cursor(&session).await } else { None };
                let updated = self.lock().update_session(&session, |s| {
                    if !s.archived {
                        let changed_thread = s.agent.as_ref().map(|a| (&a.tool, &a.id))
                            != agent.as_ref().map(|a| (&a.tool, &a.id));
                        s.agent = agent;
                        if changed_thread && s.is_native_codex() {
                            s.touched.clear();
                            s.touched_thread = None;
                            if changing_thread { s.touched_after = cursor; }
                        }
                    }
                });
                self.changed(session, updated).await
            }

            Request::SetSessionProgress { session, progress } => {
                match self.lock().set_progress(&session, progress) {
                    Update::Missing => Ok(Response::Error { message: format!("Session {session} not found") }),
                    Update::Unchanged => Ok(Response::Ok),
                    Update::Changed(updated) => {
                        let _ = self.events.send(Event::SessionChanged { session: updated });
                        Ok(Response::Ok)
                    }
                }
            }

            Request::SetSessionForeground { session, program } => {
                let updated = self.lock().update_session(&session, |s| {
                    if !s.archived { s.foreground = program }
                });
                self.changed(session, updated).await
            }

            Request::SetSessionState { session, state, source, program_records } => {
                if let Some(records) = &program_records {
                    anyhow::ensure!(matches!(source, texo_proto::broker::StatusSource::Program | texo_proto::broker::StatusSource::Shell)
                        && texo_proto::program_status::valid_snapshot(records), "invalid program status records");
                }
                let updated = self.lock().update_session(&session, |s| {
                    use texo_proto::broker::StatusSource;
                    if s.archived || (source != StatusSource::Explicit && matches!(s.state, SessionState::Exited { .. })) { return; }
                    match source {
                        StatusSource::Hook if s.terminal_reports => return,
                        StatusSource::Program => s.terminal_reports = true,
                        StatusSource::Shell => s.terminal_reports = false,
                        _ => {}
                    }
                    if let Some(records) = program_records { s.program_records = records; }
                    s.state = state;
                });
                self.changed(session, updated).await
            }

            Request::PutSnapshot { session, snapshot } => {
                let updated = self
                    .lock()
                    .update_session(&session, |s| s.snapshot = Some(snapshot));
                match updated {
                    Update::Missing => {
                        return Ok(Response::Error {
                            message: format!("Session {session} not found"),
                        });
                    }
                    Update::Unchanged => return Ok(Response::Ok),
                    Update::Changed(_) => self.save().await?,
                }
                Ok(Response::Ok)
            }

            Request::ListDir { path } => Ok(Response::Dir {
                dir: crate::dirs::list(&path)?,
            }),

            Request::PathsExist { paths } => Ok(Response::Exists {
                exists: paths.iter().map(|p| p.is_dir()).collect(),
            }),

            Request::FilePreview { source, command } => {
                let command: file_preview::Command = serde_json::from_value(command)?;
                let workspace = self.workspace.clone();
                let leases = self.file_previews.clone();
                let binding=self.runtime_source.clone().context("original file preview runtime unconfirmed")?;
                let (value,source) = tokio::task::spawn_blocking(move || -> Result<(serde_json::Value,texo_proto::broker::RuntimeSource)> {
                    let mut book = leases.lock().unwrap_or_else(|e| e.into_inner());
                    if let Err(error)=binding.current(){book.retire_all();return Err(error);}
                    binding.check_source(&source)?;
                    let session_id = command.session().to_owned();
                    let id = command.id().to_owned();
                    let closing = matches!(command, file_preview::Command::Close { .. });
                    let snapshot = || workspace.lock().unwrap_or_else(|e| e.into_inner())
                        .sessions().iter().find(|s| s.id.as_str() == session_id).cloned();
                    let before = snapshot();
                    let result = book.call(command, before.as_ref());
                    if let Err(error)=binding.current(){book.retire_all();return Err(error);}
                    if !closing && !file_preview::same_source(before.as_ref(), snapshot().as_ref()) {
                        book.retire(&id);
                        anyhow::bail!("File session changed during the read; the original source is no longer valid");
                    }
                    Ok((result?,source))
                }).await??;
                Ok(Response::FilePreview { source, value })
            }

            Request::ReadFile { path, offset, len } => {
                let chunk = crate::file_read::read(&path, offset, len)?;
                Ok(Response::File {
                    data: base64::engine::general_purpose::STANDARD.encode(chunk.data),
                    size: chunk.size,
                })
            }

            Request::ReadAttachment { session, name, offset, len } => {
                let path = crate::file_read::attachment(session.as_str(), &name)?;
                let chunk = crate::file_read::read(&path, offset, len)?;
                Ok(Response::File {
                    data: base64::engine::general_purpose::STANDARD.encode(chunk.data),
                    size: chunk.size,
                })
            }

            Request::Transcript { session, limit } => {
                let agent = self
                    .lock()
                    .sessions()
                    .iter()
                    .find(|s| s.id == session)
                    .ok_or_else(|| anyhow::anyhow!("Session not found: {session}"))?
                    .agent
                    .clone();
                Ok(Response::Transcript {
                    turns: crate::transcript::session_transcript(agent.as_ref(), limit)?,
                })
            }

            Request::RunGit { cwd, args } => {
                let (stdout, stderr, code, truncated) = crate::git::run(&cwd, &args).await?;
                Ok(Response::Git {
                    stdout,
                    stderr,
                    code,
                    truncated,
                })
            }

            Request::SessionGit { session, expected_cwd, expected_created, action } => {
                let mut original = self.lock().sessions().iter().find(|s| s.id == session)
                    .cloned().context("Original session no longer exists")?;
                crate::git_session::verify(&original, &expected_cwd, expected_created)?;
                if let texo_proto::broker::SessionGitAction::Clear { paths, observation } = &action {
                    anyhow::ensure!(crate::git_session::agent(&original), "This session has no Agent change history");
                    let updated = {
                        let mut workspace = self.lock();
                        let current = workspace.sessions().iter().find(|s| s.id == session).context("Original session has closed")?;
                        crate::git_session::verify(current, &expected_cwd, expected_created)?;
                        anyhow::ensure!(crate::git_session::agent(current), "This session has no Agent change history");
                        let (revision, cursor) = workspace.touched_observation(&session);
                        anyhow::ensure!(*observation == format!("{}:{revision}", self.git_epoch)
                            && &current.touched == paths, "Change history was updated; refresh before clearing it");
                        let updated = workspace.update_session(&session, |s| {
                            s.touched.clear();
                            if s.is_native_codex() {
                                s.touched_thread = s.agent.as_ref().map(|a| a.id.clone());
                                // Clear only journal evidence represented by this
                                // list. An append after observation must replay,
                                // even if it repeats the very same path.
                                s.touched_after = Some(cursor.unwrap_or(texo_proto::model::FileChangeCursor {
                                    generation: String::new(), sequence: 0,
                                }));
                            }
                        });
                        updated
                    };
                    return self.changed(session, updated).await;
                }
                // Reuse the production collector. Its cursor covers exactly the
                // journal evidence merged into the authoritative session, not a
                // newer cursor read at clear time that could swallow a new touch.
                if original.is_native_codex() {
                    self.refresh_agent_file_once(&mut *self.agent_files.lock().await, original.clone()).await?;
                }
                let revision = {
                    let workspace = self.lock();
                    original = workspace.sessions().iter().find(|s| s.id == session).cloned().context("Original session has closed")?;
                    crate::git_session::verify(&original, &expected_cwd, expected_created)?;
                    workspace.touched_observation(&session).0
                };
                let is_list = matches!(action, texo_proto::broker::SessionGitAction::List);
                let mut value = crate::git_session::inspect(&original, action).await?;
                if is_list { value["observation"] = serde_json::json!(format!("{}:{revision}", self.git_epoch)); }
                // Escape-heavy paths/text can grow sixfold in JSON. Leave half
                // of the stdio 4MiB envelope for wrapping and remote forwarding.
                anyhow::ensure!(serde_json::to_vec(&value)?.len() <= 2*1024*1024,
                    "Diff or change list exceeds the transport limit; view the full content on the original machine");
                let workspace = self.lock();
                let current = workspace.sessions().iter().find(|s| s.id == session).context("Original session has closed")?;
                crate::git_session::verify(&current, &expected_cwd, expected_created)?;
                anyhow::ensure!(revision == workspace.touched_observation(&session).0, "File source changed; refresh the original session");
                Ok(Response::SessionGit { value })
            }

            Request::ReloadRelay => {
                self.remotes.reload_relay()?;
                Ok(Response::Ok)
            }

            Request::ListRemotes => Ok(Response::Remotes {
                remotes: self.remotes.list(),
            }),

            Request::AddRemote { spec } => {
                let name = spec.name.clone();
                self.remotes.add(spec).await.map(|remote| Response::Remote {
                    remote: Box::new(remote),
                })
                .or_else(|e| match self.remotes.get(&name) {
                    Some(remote) => Ok(Response::Remote {
                        remote: Box::new(remote),
                    }),
                    None => Err(e),
                })
            }

            Request::RemoveRemote { name } => {
                self.remotes.remove(&name)?;
                Ok(Response::Ok)
            }

            Request::ConnectRemote { name } => {
                self.remotes.connect(&name).await?;
                Ok(Response::Remote {
                    remote: Box::new(
                        self.remotes
                            .get(&name)
                            .context("Remote disappeared after connecting")?,
                    ),
                })
            }

            Request::DisconnectRemote { name } => Ok(Response::Remote {
                remote: Box::new(self.remotes.disconnect(&name)?),
            }),

            Request::EngineLayoutQuery => {
                let engine = self.layout_engine.clone();
                let (value, revision) =
                    tokio::task::spawn_blocking(move || engine.query()).await??;
                Ok(Response::EngineLayout { value, revision })
            }

            Request::EngineLayoutCommand { request } => {
                let engine = self.layout_engine.clone();
                let (value, revision, mutated) =
                    tokio::task::spawn_blocking(move || engine.command(&request)).await??;
                if mutated {
                    let _ = self.events.send(Event::LayoutChanged { revision });
                }
                Ok(Response::EngineLayout { value, revision })
            }

            Request::EngineWorkspacesLoad => {
                let engine = self.layout_engine.clone();
                let (workspaces, revision) =
                    tokio::task::spawn_blocking(move || engine.load_workspaces()).await??;
                Ok(Response::EngineWorkspaces {
                    workspaces,
                    revision,
                })
            }

            Request::EngineWorkspacesSave {
                workspaces,
                intentionally_removed_folders,
            } => {
                let engine = self.layout_engine.clone();
                let revision = tokio::task::spawn_blocking(move || {
                    engine.save_workspaces(&workspaces, &intentionally_removed_folders)
                })
                .await??;
                let _ = self.events.send(Event::LayoutChanged { revision });
                Ok(Response::EngineWorkspaces {
                    workspaces: None,
                    revision,
                })
            }

            Request::EngineSettingsGet => {
                let engine = self.settings_engine.clone();
                let (value, revision) =
                    tokio::task::spawn_blocking(move || engine.get()).await??;
                Ok(Response::EngineSettings { value, revision })
            }

            Request::EngineSettingsPatch { patch } => {
                let engine = self.settings_engine.clone();
                let (value, revision) =
                    tokio::task::spawn_blocking(move || engine.patch(&patch)).await??;
                let _ = self.events.send(Event::SettingsChanged { revision });
                #[cfg(texo_internal)]
                self.dispatch_wake.notify_one();
                Ok(Response::EngineSettings { value, revision })
            }

            Request::EngineSyncStatus => Ok(Response::EngineSync {
                status: self.sync_engine.status(),
            }),

            Request::EngineSyncNow { reason } => {
                let status = self.sync_engine.sync_now(reason.as_deref()).await;
                Ok(Response::EngineSync { status })
            }

            Request::EngineSyncReload => Ok(Response::EngineSync {
                status: self.sync_engine.reload_account(),
            }),

            Request::WatchGit { .. } | Request::Subscribe { .. } | Request::Shutdown | Request::AttachSession { .. } | Request::AttachAgent { .. } | Request::AttachRuntime { .. } => {
                unreachable!("Already dispatched in serve_client")
            }
        }
    }

    ///
    pub(crate) fn host_socket(&self, id: &SessionId) -> Result<PathBuf, String> {
        let session = self
            .lock()
            .sessions()
            .iter()
            .find(|s| &s.id == id)
            .cloned()
            .ok_or_else(|| format!("Session {id} not found"))?;
        match &session.liveness {
            Liveness::Hosted { socket, .. } => Ok(socket.clone()),
            _ => Err(format!(
                "Session {id} has no running host ({}) and cannot be attached; restart it first.",
                session.kind.tag()
            )),
        }
    }

    pub(crate) fn creation_scope(&self)->Result<String> {
        use std::io::Write;
        use std::os::unix::fs::OpenOptionsExt;
        let path=self.state_path.with_file_name("creation-resource-id");
        std::fs::create_dir_all(path.parent().unwrap())?;
        let directory=std::fs::File::open(path.parent().unwrap())?;
        rustix::fs::flock(&directory,rustix::fs::FlockOperation::LockExclusive)?;
        match std::fs::read_to_string(&path) {
            Ok(id)=>{let id=id.trim();anyhow::ensure!(!id.is_empty() && id.len()<=160,"invalid resource creation identity");Ok(id.into())}
            Err(e) if e.kind()==std::io::ErrorKind::NotFound=>{
                let id=texo_proto::creation::Intent::new(None,None).request_id;
                let tmp=path.with_extension("tmp");
                let mut f=std::fs::OpenOptions::new().create(true).truncate(true).write(true).mode(0o600).open(&tmp)?;
                f.write_all(id.as_bytes())?;f.sync_all()?;std::fs::rename(tmp,path)?;directory.sync_all()?;Ok(id)
            }
            Err(e)=>Err(e.into()),
        }
    }
    fn receipt_store(&self) -> Result<texo_storage::Store> {
        let legacy = self.state_path.with_file_name("creation-receipts.json");
        let mut db =
            texo_storage::Store::open(&texo_storage::database_path(&legacy), "creation-receipts")?;
        db.transaction(|tx| {
            if texo_storage::meta(tx, "imported")?.is_some() {
                return Ok(());
            }
            let receipts: std::collections::BTreeMap<String, serde_json::Value> =
                match std::fs::read(&legacy) {
                    Ok(bytes) => serde_json::from_slice(&bytes)?,
                    Err(e) if e.kind() == std::io::ErrorKind::NotFound => Default::default(),
                    Err(e) => return Err(e.into()),
                };
            for (id, receipt) in receipts {
                texo_storage::put(tx, "receipts", &id, &serde_json::to_vec(&receipt)?, 0)?;
            }
            texo_storage::set_meta(tx, "imported", b"1")
        })?;
        Ok(db)
    }
    pub(crate) fn creation_receipt(&self, id: &str) -> Result<Option<texo_proto::creation::Receipt>> {
        texo_storage::get(self.receipt_store()?.connection(), "receipts", id)?
            .map(|bytes| serde_json::from_slice(&bytes).map_err(Into::into))
            .transpose()
    }
    fn save_creation_receipt(&self, receipt: &texo_proto::creation::Receipt) -> Result<()> {
        let mut db = self.receipt_store()?;
        db.transaction(|tx| {
            let known = serde_json::to_value(receipt)?;
            let raw = match texo_storage::get(tx, "receipts", &receipt.intent.request_id)? {
                Some(bytes) => {
                    let raw: serde_json::Value = serde_json::from_slice(&bytes)?;
                    let old: texo_proto::creation::Receipt = serde_json::from_value(raw.clone())?;
                    texo_storage::preserve_fields(&raw, &serde_json::to_value(old)?, &known)
                }
                None => known,
            };
            texo_storage::put(
                tx,
                "receipts",
                &receipt.intent.request_id,
                &serde_json::to_vec(&raw)?,
                0,
            )
        })
    }
    pub(crate) async fn create_once(
        &self,
        kind: SessionKind,
        title: Option<String>,
        parent: Option<SessionId>,
        creation: texo_proto::creation::Intent,
        source: Option<texo_proto::lifecycle::Target>,
        spawn_fingerprint: Option<String>,
    ) -> Result<Response> {
        anyhow::ensure!(creation.valid(), "invalid creation intent");
        anyhow::ensure!(
            creation
                .resource
                .as_ref()
                .is_none_or(|id| self.creation_scope().is_ok_and(|scope| *id == scope)),
            "creation resource changed; no session started"
        );
        let manual_title = spawn_fingerprint.is_some();
        if let Some(fingerprint) = &spawn_fingerprint {
            anyhow::ensure!(
                matches!(&kind, SessionKind::AgentStream { .. }) && source.is_none()
                    && fingerprint.len() == 64 && fingerprint.bytes().all(|b| b.is_ascii_hexdigit())
                    && title.as_deref().is_some_and(|s| !texo_proto::model::sanitize_title(s).is_empty()),
                "invalid Agent spawn specification"
            );
        }
        let _guard = self.creating.lock().await;
        let mut specification = serde_json::json!({"kind":kind,"title":title,"parent":parent});
        if let Some(source)=&source {specification["source"]=serde_json::to_value(source)?;}
        if let Some(fingerprint) = spawn_fingerprint {
            specification["spawn_fingerprint"] = serde_json::json!(fingerprint);
        }
        if let Some(receipt) = self.creation_receipt(&creation.request_id)? {
            anyhow::ensure!(
                receipt.intent == creation && receipt.specification == specification,
                "creation request ID content conflict"
            );
            if let Some(session) = self
                .lock()
                .sessions()
                .iter()
                .find(|s| s.id == receipt.session && (receipt.specification.get("source").is_none() || s.creation.as_ref()==Some(&receipt.intent)))
                .cloned()
            {
                return Ok(Response::Session {
                    session: Box::new(session),
                });
            }
            return Ok(Response::Creation {
                receipt: Some(Box::new(receipt.clone())),
                session: None,
            });
        }
        let id = SessionId::generate();
        let mut receipt = texo_proto::creation::Receipt {
            intent: creation.clone(),
            session: id.clone(),
            status: "accepted".into(),
            error: None,
            specification,
        };
        if let Some(source)=source {
            let matches=receipt.intent.resource.is_some() && parent.as_ref().is_none_or(|id|*id==source.session)
                && self.lock().sessions().iter().any(|s|s.id==source.session&&s.created_at==source.expected_created&&!s.archived);
            if !matches {
                receipt.status="failed".into();receipt.error=Some("content link source changed; no session created".into());self.save_creation_receipt(&receipt)?;
                return Ok(Response::Creation{receipt:Some(Box::new(receipt)),session:None});
            }
        }
        // Durably reserve the ID before any executable side effect. After a crash,
        // an accepted receipt is uncertain and is never automatically replayed.
        self.save_creation_receipt(&receipt)?;
        let result = self
            .create_session(kind, title, parent, Some((creation, id)), manual_title)
            .await;
        receipt.status = if result.is_ok() { "ready" } else { "failed" }.into();
        receipt.error = result.as_ref().err().map(ToString::to_string);
        self.save_creation_receipt(&receipt)?;
        result
    }
    async fn create_session(
        &self,
        kind: SessionKind,
        title: Option<String>,
        parent: Option<SessionId>,
        reserved: Option<(texo_proto::creation::Intent, SessionId)>,
        manual_title: bool,
    ) -> Result<Response> {
        let (creation, id) = match reserved {
            Some((intent, id)) => (Some(intent), id),
            None => (None, SessionId::generate()),
        };
        let title = if manual_title {
            title.map(|s| texo_proto::model::sanitize_title(&s))
        } else {
            title
        };
        let kind = match kind {
            SessionKind::Web { url, profile, on_host, .. } => SessionKind::Web {
                url: texo_proto::normalize_url(&url),
                profile: Self::clean_opt(profile),
                on_host,
                binding_generation: 0, metadata_revision:0,
            },
            other => other,
        };
        //
        let session = Session {
            creation,
            title: title.unwrap_or_else(|| Workspace::default_title(&kind)),
            id: id.clone(),
            kind: kind.clone(),
            archived: false,
            foreground: None,
            shell_commands: Vec::new(),
            program_records: vec![],
            terminal_reports: false,
            renamed: manual_title,
            content_title: None,
            task: None,
            state: SessionState::Idle,
            liveness: Liveness::Restorable,
            created_at: texo_proto::now_millis(),
            snapshot: None,
            parent,
            agent: None,
            host_build: None,
            touched: Vec::new(),
            touched_thread: None,
            touched_after: None,
            handoff: None,
            progress: None,
        };
        let birth = if kind.needs_host() {
            self.host_memory.admit()?;
            Some(self.host_birth(&session)?)
        } else {
            None
        };
        {
            let mut state = self.lock();
            if let Some(parent) = session.parent.as_ref().and_then(|id|state.sessions().iter().find(|s| &s.id == id)) {
                if let SessionKind::AgentStream { env, .. } = &parent.kind {
                    if let Some(limit) = env.iter().find(|(key,_)|key == "TEXO_LOOP_MAX_ACTIVE_CHILDREN")
                        .and_then(|(_,v)|v.parse::<usize>().ok()) {
                        let active = state.sessions().iter().filter(|child|child.parent.as_ref() == Some(&parent.id)
                            && !child.archived && !matches!(child.state, SessionState::Exited { .. })).count();
                        anyhow::ensure!(active < limit, "Loop has reached its active child session limit of {limit}; complete or archive existing child sessions first");
                    }
                }
            }
            state.insert_session(session.clone());
        }
        self.save().await?;
        // Register before starting executable work, including sessions made by a
        // native client. A failed registration cannot leave a running orphan.
        if let Err(error) = self.follow_local_child(&session).await {
            self.lock().remove_session(&id);
            self.save().await?;
            return Err(error);
        }
        let _ = self.events.send(Event::SessionAdded {
            session: Box::new(session.clone()),
        });

        let Some(birth) = birth else {
            return Ok(Response::Session {
                session: Box::new(session),
            });
        };

        let spawned = {
            let kind = kind.clone();
            let id = id.clone();
            tokio::task::spawn_blocking(move || {
                hosts::spawn(&id, &kind, (hosts::DEFAULT_COLS, hosts::DEFAULT_ROWS), birth, None)
            })
            .await
            .context("spawn_blocking failed")?
        };

        let liveness = match spawned {
            Ok(liveness) => liveness,
            Err(e) => {
                self.lock().remove_session(&id);
                self.save().await?;
                let _ = self.events.send(Event::SessionRemoved { session: id });
                return Err(e);
            }
        };

        //
        let updated = match self.lock().update_session(&id, |s| {
            s.liveness = liveness;
            s.host_build = Some(texo_proto::BUILD_SHA.to_string());
        }) {
            Update::Changed(session) => *session,
            Update::Missing | Update::Unchanged => session,
        };
        self.save().await?;
        let _ = self.events.send(Event::SessionChanged {
            session: Box::new(updated.clone()),
        });
        Ok(Response::Session {
            session: Box::new(updated),
        })
    }

    ///
    ///
    ///
    async fn restart_session(
        &self,
        id: SessionId,
        cols: Option<u16>,
        rows: Option<u16>,
    ) -> Result<Response> {
        self.restart_session_expected(id,cols,rows,None).await
    }
    async fn restart_session_expected(&self,id:SessionId,cols:Option<u16>,rows:Option<u16>,expected_created:Option<u64>)->Result<Response> {
        let Some(session) = self.lock().sessions().iter().find(|s| s.id == id).cloned() else {
            return Ok(Response::Error {
                message: format!("Session {id} not found"),
            });
        };
        if expected_created.is_some_and(|expected|expected!=session.created_at) {return Ok(Response::Error{message:"session incarnation changed".into()});}
        if session.archived {
            return Ok(Response::Error {
                message: format!("Session {id} is archived; unarchive it before restarting"),
            });
        }
        if let Liveness::Hosted { socket, .. } = &session.liveness
            && crate::state::socket_is_live(socket)
        {
            return Ok(Response::Error {
                message: format!("Session {id} is still running and does not need a restart"),
            });
        }

        let (kind, restore)=match self.restart_plan(&session){Ok(kind)=>kind,Err(error)=>return Ok(Response::Error{message:error.to_string()})};

        self.host_memory.admit()?;
        let birth=self.host_birth(&session)?;
        let spawned = {
            let id = id.clone();
            let size = (
                cols.unwrap_or(hosts::DEFAULT_COLS),
                rows.unwrap_or(hosts::DEFAULT_ROWS),
            );
            tokio::task::spawn_blocking(move || hosts::spawn(&id, &kind, size, birth, restore))
                .await
                .context("spawn_blocking failed")?
        };
        let liveness = spawned?;

        let updated = {
            let mut workspace=self.lock();
            if expected_created.is_some() && !workspace.sessions().iter().any(|s|s.id==id&&s.created_at==session.created_at&&!s.archived) {None}
            else {Some(workspace.update_session(&id, |s| {
                s.liveness = liveness.clone();
                s.program_records.clear();
                s.terminal_reports = false;
                s.state = SessionState::Idle;
                s.host_build = Some(texo_proto::BUILD_SHA.to_string());
            }))}
        };
        let Some(updated)=updated else {hosts::terminate(&liveness);return Ok(Response::Error{message:"session incarnation changed during resume".into()});};
        let updated = match updated {
            Update::Changed(session) => *session,
            Update::Missing | Update::Unchanged => session,
        };
        self.save().await?;
        let _ = self.events.send(Event::SessionChanged {
            session: Box::new(updated.clone()),
        });
        Ok(Response::Session {
            session: Box::new(updated),
        })
    }

    fn resume_kind(session:&Session)->Result<SessionKind> {
        Ok(match &session.kind {
            SessionKind::Terminal {
                command,
                cwd,
                env,
                login,
                tmux,
            } => {
                let restored = session.agent.as_ref().and_then(|agent| {
                    agent
                        .restore_argv(&texo_proto::login_shell())
                        .map(|argv| (argv, agent.cwd.clone(), false))
                });
                let (command, cwd, login) = restored.unwrap_or_else(|| {
                    // MCode's OSC status has no conversation ID. Let the user select
                    // the saved conversation without replaying the startup prompt.
                    let argv = if command.first().and_then(|p| std::path::Path::new(p).file_name())
                        .is_some_and(|name| name == "texo")
                        && command.get(1).is_some_and(|sub| sub == "minimax-tui")
                    {
                        vec![command[0].clone(), command[1].clone(), "--pick-session".into()]
                    } else {
                        command.clone()
                    };
                    (argv, cwd.clone(), *login)
                });
                SessionKind::Terminal {
                    command,
                    cwd,
                    env: env.clone(),
                    login,
                    tmux: *tmux,
                }
            }
            kind @ SessionKind::AgentStream { .. } => hosts::restart_stream_kind(kind),
            SessionKind::Web { .. } | SessionKind::File { .. } | SessionKind::Page { .. } => anyhow::bail!("session has no resumable host"),
        })
    }

    fn clean_opt(raw: Option<String>) -> Option<String> {
        let cleaned = texo_proto::model::sanitize_title(raw.as_deref()?);
        (!cleaned.is_empty()).then_some(cleaned)
    }

    ///
    async fn set_content_title(&self, session: SessionId, title: Option<String>) -> Result<Response> {
        let updated = self.lock().update_session(&session, |s| {
            if !s.archived { s.content_title = title }
        });
        self.changed(session, updated).await
    }

    async fn flush_titles(self: std::sync::Arc<Self>) {
        loop {
            let deadline = self.titles().deadline();
            match deadline {
                None => self.title_wake.notified().await,
                Some(at) => {
                    tokio::select! {
                        _ = tokio::time::sleep_until(tokio::time::Instant::from_std(at)) => {}
                        _ = self.title_wake.notified() => {}
                    }
                }
            }
            let due = self.titles().take_due(Instant::now());
            for (session, title) in due {
                if let Err(e) = self.set_content_title(session, title).await {
                    tracing::debug!("Failed to release pending title: {e:#}");
                }
            }
        }
    }

    fn titles(&self) -> std::sync::MutexGuard<'_, TitleGate> {
        self.titles.lock().unwrap_or_else(|e| e.into_inner())
    }

    async fn changed(&self, id: SessionId, updated: Update) -> Result<Response> {
        let updated = match updated {
            Update::Missing => {
                return Ok(Response::Error {
                    message: format!("Session {id} not found"),
                });
            }
            Update::Unchanged => return Ok(Response::Ok),
            Update::Changed(session) => session,
        };
        self.save().await?;
        let _ = self.events.send(Event::SessionChanged { session: updated });
        Ok(Response::Ok)
    }

    pub async fn persist_now(&self) -> Result<()> {
        self.save().await
    }

    pub(crate) fn lock(&self) -> std::sync::MutexGuard<'_, Workspace> {
        self.workspace.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// Commit changed sessions without holding the workspace mutex across IO.
    async fn save(&self) -> Result<()> {
        let source=self.runtime_source.clone().context("original broker source unconfirmed")?;source.current()?;
        let _serialized = self.saving.lock().await;
        let batch = self.lock().pending()?;
        let path=self.state_path.clone();
        let batch=tokio::task::spawn_blocking(move || -> Result<_> {source.current()?;batch.persist(&path)?;source.current()?;Ok(batch)}).await??;
        self.lock().committed(batch);
        Ok(())
    }
}

///
///
async fn splice(
    mut client_rd: tokio::net::unix::OwnedReadHalf,
    mut client_wr: tokio::net::unix::OwnedWriteHalf,
    upstream: UnixStream,
    pending: Vec<u8>,
) -> Result<()> {
    let (mut host_rd, mut host_wr) = upstream.into_split();
    if !pending.is_empty() {
        host_wr
            .write_all(&pending)
            .await
            .context("Failed to forward buffered client frames to host")?;
    }
    tokio::select! {
        r = tokio::io::copy(&mut client_rd, &mut host_wr) => { r.context("Client → host")?; }
        r = tokio::io::copy(&mut host_rd, &mut client_wr) => { r.context("Host → client")?; }
    }
    Ok(())
}

async fn write_line<T: serde::Serialize>(
    wr: &mut tokio::net::unix::OwnedWriteHalf,
    value: &Envelope<T>,
) -> Result<()> {
    let mut line = serde_json::to_string(value).context("Failed to serialize response")?;
    line.push('\n');
    wr.write_all(line.as_bytes())
        .await
        .context("Failed to write to client")
}

///
fn agent_syncs_archive(tool: &texo_proto::AgentTool, archived: bool) -> bool {
    match tool {
        texo_proto::AgentTool::Codex => true,
        texo_proto::AgentTool::OpenCode => archived,
        _ => false,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn memory_refusal_is_a_durable_creation_result_without_a_session() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("state.json");
        let broker = Broker::new(Workspace::default(), path.clone());
        let mut events = broker.events.subscribe();
        broker.host_memory.update(tokio::time::Instant::now(), Err(host_memory::Denied::Pressure("test".into())), &broker.events);
        let kind = SessionKind::Terminal {
            command: vec![], cwd: dir.path().into(), env: vec![], login: false, tmux: false,
        };
        let legacy = Request::CreateSession { kind: kind.clone(), title: None, parent: None };
        assert!(matches!(broker.handle(legacy).await, Response::Error { message } if message.starts_with("HOST_MEMORY_LOW:")));
        let creation = texo_proto::creation::Intent::new(None, None);
        let request = Request::CreateSessionOnce {
            kind, title: None, parent: None, creation: creation.clone(), source: None, spawn_fingerprint: None,
        };
        assert!(matches!(broker.handle(request.clone()).await, Response::Error { message } if message.starts_with("HOST_MEMORY_LOW:")));
        assert_eq!(broker.session_count(), 0);
        assert!(matches!(
            events.try_recv(),
            Ok(Event::HostMemoryChanged {
                blocked: true,
                reason: Some(ref reason),
            }) if reason.starts_with("HOST_MEMORY_LOW:")
        ));
        assert!(events.try_recv().is_err());
        let broker = Broker::new(Workspace::load(&path).unwrap(), path);
        for request in [Request::GetCreation { request_id: creation.request_id, resource: None }, request] {
            let Response::Creation { receipt: Some(receipt), session: None } = broker.handle(request).await
                else { panic!("missing creation refusal receipt") };
            assert_eq!(receipt.status, "failed");
            assert!(receipt.error.unwrap().starts_with("HOST_MEMORY_LOW:"));
        }
        assert!(matches!(broker.handle(Request::CreateSession {
            kind: SessionKind::Page { page: "playlist".into() }, title: None, parent: None,
        }).await, Response::Session { .. }));
    }
    use tokio::io::AsyncReadExt;

    ///
    #[tokio::test]
    async fn creation_retries_survive_restart_and_close_without_replaying() {
        let dir=tempfile::tempdir().unwrap();let path=dir.path().join("state.json");
        let broker=Broker::new(Workspace::default(),path.clone());
        let intent=texo_proto::creation::Intent{resource:None,request_id:"c6de4f93-ec77-4816-97d3-1d2c35c2d84e".into(),workspace:Some("proton".into()),folder:Some("folder".into())};
        let request=Request::CreateSessionOnce {source:None,spawn_fingerprint:None,kind:SessionKind::Page{page:"playlist".into()},title:None,parent:None,creation:intent.clone()};
        let mut events=broker.events.subscribe();
        let (a,b)=tokio::join!(broker.try_handle(request.clone()),broker.try_handle(request.clone()));
        let Response::Session{session:a}=a.unwrap() else {panic!()};
        let Response::Session{session:b}=b.unwrap() else {panic!()};
        assert_eq!(a.id,b.id);assert_eq!(a.creation,Some(intent.clone()));assert_eq!(broker.session_count(),1);
        let Event::SessionAdded{session}=events.try_recv().unwrap() else {panic!()};assert_eq!(session.creation,Some(intent.clone()));assert!(events.try_recv().is_err());
        let broker=Broker::new(Workspace::load(&path).unwrap(),path);
        let Response::Session{session:c}=broker.try_handle(request.clone()).await.unwrap() else {panic!()};assert_eq!(a.id,c.id);
        broker.try_handle(Request::CloseSession{session:a.id.clone()}).await.unwrap();
        let Response::Creation{receipt,session}=broker.try_handle(request).await.unwrap() else {panic!()};
        assert!(session.is_none());assert_eq!(receipt.unwrap().status,"ready");assert_eq!(broker.session_count(),0);
    }
    #[tokio::test]
    async fn web_identity_creation_preserves_parent_placement_and_deduplication() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("state.json");
        let broker = Broker::new(Workspace::default(), path.clone());
        let Response::Session { session: parent } = broker.try_handle(Request::CreateSession {
            kind: SessionKind::Page { page: "playlist".into() }, title: None, parent: None,
        }).await.unwrap() else { panic!() };
        let profile = "11111111-1111-1111-1111-111111111111".to_string();
        let intent = texo_proto::creation::Intent::new(Some("workspace".into()), Some("folder".into()));
        let request = Request::CreateSessionOnce {
            source: None,
            spawn_fingerprint: None,
            kind: SessionKind::Web {url: "https://example.invalid/".into(), profile: Some(profile.clone()), on_host: false,
                binding_generation: 0, metadata_revision: 0},
            title: None, parent: Some(parent.id.clone()), creation: intent.clone(),
        };
        let Response::Session { session: first } = broker.try_handle(request.clone()).await.unwrap() else { panic!() };
        let Response::Session { session: replay } = broker.try_handle(request.clone()).await.unwrap() else { panic!() };
        assert_eq!(first.id, replay.id);
        assert_eq!(first.parent, Some(parent.id));
        assert_eq!(first.creation, Some(intent.clone()));
        assert!(matches!(&first.kind, SessionKind::Web {profile:Some(p), ..} if p == &profile));
        let mut conflict = request.clone();
        if let Request::CreateSessionOnce {kind:SessionKind::Web {profile,..},..} = &mut conflict { *profile = None; }
        assert!(broker.try_handle(conflict).await.is_err());
        let restarted = Broker::new(Workspace::load(&path).unwrap(), path);
        let Response::Session {session: after} = restarted.try_handle(request).await.unwrap() else {panic!()};
        assert_eq!(after.id, first.id);
        assert_eq!(after.creation, Some(intent));
        assert_eq!(restarted.session_count(), 2);
    }

    #[tokio::test]
    async fn interrupted_creation_reservation_is_query_only_and_immutable() {
        let dir=tempfile::tempdir().unwrap();let path=dir.path().join("state.json");
        let broker=Broker::new(Workspace::default(),path);
        let intent=texo_proto::creation::Intent{resource:None,request_id:"a6de4f93-ec77-4816-97d3-1d2c35c2d84e".into(),workspace:Some("proton".into()),folder:None};
        let kind=SessionKind::Page{page:"playlist".into()};
        let receipt=texo_proto::creation::Receipt{intent:intent.clone(),session:SessionId::generate(),status:"accepted".into(),error:None,specification:serde_json::json!({"kind":kind,"title":null,"parent":null})};
        let legacy=serde_json::to_vec(&std::collections::BTreeMap::from([(intent.request_id.clone(),receipt)])).unwrap();
        let legacy_path=broker.state_path.with_file_name("creation-receipts.json");
        std::fs::write(&legacy_path,&legacy).unwrap();
        let result=broker.try_handle(Request::CreateSessionOnce{source:None,spawn_fingerprint:None,kind:kind.clone(),title:None,parent:None,creation:intent.clone()}).await.unwrap();
        assert!(matches!(result,Response::Creation{session:None,..}));assert_eq!(broker.session_count(),0);
        assert_eq!(std::fs::read(&legacy_path).unwrap(),legacy);
        // Import is one-time: changing the backup cannot erase an uncertain reservation.
        std::fs::write(&legacy_path,b"{}").unwrap();
        assert_eq!(broker.creation_receipt(&intent.request_id).unwrap().unwrap().status,"accepted");
        assert!(broker.try_handle(Request::CreateSessionOnce{source:None,spawn_fingerprint:None,kind,title:Some("changed".into()),parent:None,creation:intent}).await.is_err());
    }

    #[tokio::test]
    async fn resource_identity_survives_restart_and_changed_routes_cannot_execute_an_intent() {
        let dir=tempfile::tempdir().unwrap();let path=dir.path().join("state.json");
        let first=Broker::new(Workspace::default(),path.clone());
        let scope=first.creation_scope().unwrap();assert_eq!(scope,first.creation_scope().unwrap());
        let restarted=Broker::new(Workspace::load(&path).unwrap(),path);
        assert_eq!(restarted.creation_scope().unwrap(),scope);
        let other=tempfile::tempdir().unwrap();let other=Broker::new(Workspace::default(),other.path().join("state.json"));
        assert_ne!(other.creation_scope().unwrap(),scope);
        let mut intent=texo_proto::creation::Intent::new(Some("workspace".into()),None);intent.resource=Some(scope.clone());
        let request=Request::CreateSessionOnce{source:None,spawn_fingerprint:None,kind:SessionKind::Page{page:"playlist".into()},title:None,parent:None,creation:intent};
        assert!(other.try_handle(request.clone()).await.is_err());assert_eq!(other.session_count(),0);
        assert!(matches!(restarted.try_handle(request).await.unwrap(),Response::Session{..}));
    }

    fn broker() -> Broker {
        use std::sync::atomic::{AtomicU64, Ordering};
        static SEQ: AtomicU64 = AtomicU64::new(0);
        let dir = std::env::temp_dir().join(format!(
            "texo-server-test-{}-{}",
            std::process::id(),
            SEQ.fetch_add(1, Ordering::Relaxed)
        ));
        Broker::new(Workspace::default(), dir.join("state.json"))
    }

    #[tokio::test]
    async fn git_watches_are_released_when_the_request_socket_closes() {
        let root = tempfile::tempdir().unwrap();
        std::fs::create_dir(root.path().join(".git")).unwrap();
        let broker = std::sync::Arc::new(broker());
        let mut events = broker.events.subscribe();
        let (mut client, server) = UnixStream::pair().unwrap();
        let serving = broker.clone();
        let task = tokio::spawn(async move { serving.serve_client(server).await });
        let request = Envelope::new(1, Request::WatchGit { paths: vec![root.path().into()] });
        let line = serde_json::to_string(&request).unwrap() + "\n";
        client.write_all(line.as_bytes()).await.unwrap();
        let mut reader = BufReader::new(client);
        let mut reply = String::new();
        reader.read_line(&mut reply).await.unwrap();
        assert!(matches!(serde_json::from_str::<Envelope<Response>>(&reply).unwrap().body, Response::Ok));
        std::fs::write(root.path().join("file.rs"), "one").unwrap();
        let event = tokio::time::timeout(std::time::Duration::from_secs(5), events.recv()).await.unwrap().unwrap();
        assert!(matches!(event, Event::GitChanged { .. }));
        drop(reader);
        tokio::time::timeout(std::time::Duration::from_secs(2), task).await.unwrap().unwrap().unwrap();
        while events.try_recv().is_ok() {}
        std::fs::write(root.path().join("file.rs"), "two").unwrap();
        assert!(tokio::time::timeout(std::time::Duration::from_millis(900), events.recv()).await.is_err());
    }

    #[tokio::test]
    async fn old_subscribers_do_not_receive_new_git_events() {
        let broker = std::sync::Arc::new(broker());
        for enabled in [false, true] {
            let (client, server) = UnixStream::pair().unwrap();
            let (_, write) = server.into_split();
            let serving = broker.clone();
            let task = tokio::spawn(async move { serving.stream_events(write, enabled).await });
            tokio::task::yield_now().await;
            broker.events.send(Event::GitChanged { paths: vec!["/repo".into()] }).unwrap();
            broker.events.send(Event::RemoteRemoved { remote: "dev".into() }).unwrap();
            let mut reader = BufReader::new(client);
            let mut line = String::new();
            tokio::time::timeout(std::time::Duration::from_secs(2), reader.read_line(&mut line)).await.unwrap().unwrap();
            assert_eq!(line.contains("git_changed"), enabled, "{line}");
            task.abort();
        }
    }

    #[tokio::test]
    async fn a_page_session_gets_no_host() {
        let broker = broker();
        let res = broker
            .try_handle(Request::CreateSession {
                kind: SessionKind::Page {
                    page: "settings".into(),
                },
                title: None,
                parent: None,
            })
            .await
            .unwrap();
        let session = match res {
            Response::Session { session } => *session,
            other => panic!("该建出一个会话，实际 {other:?}"),
        };
        assert!(matches!(session.kind, SessionKind::Page { .. }));
        assert!(
            matches!(session.liveness, texo_proto::Liveness::Restorable),
            "页面不该有 host：{:?}",
            session.liveness
        );
        assert_eq!(session.title, "settings");
    }

    async fn web_session(broker: &Broker, url: &str) -> Session {
        let res = broker
            .try_handle(Request::CreateSession {
                kind: SessionKind::Web {
                    url: url.into(),
                    profile: None,
                    on_host: false,
                    binding_generation: 0, metadata_revision:0,
                },
                title: None,
                parent: None,
            })
            .await
            .unwrap();
        match res {
            Response::Session { session } => *session,
            other => panic!("该建出一个会话，实际 {other:?}"),
        }
    }

    #[tokio::test]
    async fn web_binding_generation_persists_unobserved_profile_and_archive_aba() {
        let broker=broker();
        let session=web_session(&broker,"localhost:3000").await;
        for profile in ["A","B","A"] {
            broker.try_handle(Request::SetSessionWebProfile {session:session.id.clone(),profile:Some(profile.into())}).await.unwrap();
        }
        let generation=|s:&Session| match &s.kind {SessionKind::Web {binding_generation,..}=>*binding_generation,_=>panic!("not web")};
        assert_eq!(generation(&broker.lock().sessions()[0]),3);
        let Response::WebSessions {binding_generations,resource,..}=broker.try_handle(Request::WebSessions).await.unwrap() else {panic!("source snapshot")};
        assert_eq!(binding_generations.get(&session.id),Some(&3));assert!(!resource.is_empty());
        assert!(serde_json::to_value(&session.kind).unwrap().get("binding_generation").is_none(),"legacy create intent specification stays byte compatible at generation zero");
        broker.try_handle(Request::SetSessionWebProfile {session:session.id.clone(),profile:Some("A".into())}).await.unwrap();
        broker.try_handle(Request::SetSessionUrl {session:session.id.clone(),url:"localhost:3000/next".into()}).await.unwrap();
        assert_eq!(generation(&broker.lock().sessions()[0]),3,"same profile and navigation preserve runtime source");
        for archived in [true,false] {
            broker.try_handle(Request::SetSessionArchived {session:session.id.clone(),archived}).await.unwrap();
        }
        assert_eq!(generation(&broker.lock().sessions()[0]),5);
        let loaded=Workspace::load(&broker.state_path).unwrap();
        assert_eq!(generation(&loaded.sessions()[0]),5,"real owning SQLite generation survives restart");
        let mut legacy=serde_json::to_value(&session).unwrap();legacy.as_object_mut().unwrap().remove("binding_generation");
        let decoded:Session=serde_json::from_value(legacy).unwrap();assert_eq!(generation(&decoded),0);
    }

    #[tokio::test]
    async fn explicit_web_host_binding_survives_creation_navigation_and_persistence() {
        let broker = broker();
        let response = broker.try_handle(Request::CreateSession {
            kind: SessionKind::Web { url: "localhost:3000".into(), profile: None, on_host: true, binding_generation: 0, metadata_revision:0, },
            title: None, parent: None,
        }).await.unwrap();
        let Response::Session { session } = response else { panic!("not a session") };
        assert!(matches!(session.kind, SessionKind::Web { on_host: true, .. }));
        broker.try_handle(Request::SetSessionUrl { session: session.id.clone(), url: "example.com/next".into() }).await.unwrap();
        broker.try_handle(Request::SetSessionWebProfile { session: session.id.clone(), profile: Some("work".into()) }).await.unwrap();
        let saved = serde_json::to_value(broker.lock().sessions()).unwrap();
        let restored: Vec<Session> = serde_json::from_value(saved).unwrap();
        assert!(matches!(&restored[0].kind, SessionKind::Web { url, profile: Some(profile), on_host: true, .. }
            if url == "https://example.com/next" && profile == "work"));
        let ordinary = web_session(&broker, "example.com").await;
        let mut legacy = serde_json::to_value(&ordinary).unwrap();
        assert!(legacy.get("on_host").is_none());
        legacy.as_object_mut().unwrap().remove("on_host");
        let restored: Session = serde_json::from_value(legacy).unwrap();
        assert!(matches!(restored.kind, SessionKind::Web { on_host: false, .. }));
    }

    #[tokio::test]
    async fn a_web_session_needs_no_host_and_gets_its_address_completed() {
        let broker = broker();
        let session = web_session(&broker, "localhost:3000").await;

        assert_eq!(session.liveness, Liveness::Restorable);
        assert_eq!(
            session.kind,
            SessionKind::Web {
                url: "http://localhost:3000".into(),
                profile: None,
                on_host: false,
                binding_generation: 0, metadata_revision:0,
            },
            "scheme 在 broker 这道边界上补齐，两个客户端就不用各补各的"
        );
        assert_eq!(session.display_name(), "http://localhost:3000");
    }

    #[tokio::test]
    async fn program_reports_take_precedence_until_the_shell_returns() {
        use texo_proto::broker::StatusSource::*;
        let broker = broker();
        let session = web_session(&broker, "localhost:3000").await;
        let waiting = SessionState::Waiting { why: Some("approval".into()) };
        for (source, state, expected) in [
            (Hook, SessionState::Idle, SessionState::Idle),
            (Program, waiting.clone(), waiting.clone()),
            (Hook, SessionState::Idle, waiting.clone()),
            (Shell, SessionState::Idle, SessionState::Idle),
            (Hook, waiting.clone(), waiting),
        ] {
            broker.try_handle(Request::SetSessionState { program_records: None, session: session.id.clone(), state, source }).await.unwrap();
            assert_eq!(broker.lock().sessions()[0].state, expected);
        }
    }

    #[tokio::test]
    async fn program_records_roundtrip_broker_events_storage_and_exit() {
        let broker = broker();
        let session = web_session(&broker, "localhost").await;
        let mut events = broker.events.subscribe();
        let set: Request = serde_json::from_value(serde_json::json!({
            "req":"set_session_state", "source":"program", "session":session.id,
            "state":"busy", "program_records":[
                {"id":"job", "state":"working", "app":"tool", "progress":0},
                {"id":"build", "state":"done", "title":"Build", "msg":"complete"}
            ]
        })).unwrap();
        broker.try_handle(set).await.unwrap();
        let Event::SessionChanged { session: published } = events.try_recv().unwrap() else { panic!() };
        assert_eq!(published.program_records[0].progress, Some(0));
        assert_eq!(published.program_records[1].title.as_deref(), Some("Build"));
        let loaded = crate::state::Workspace::load(&broker.state_path).unwrap();
        assert_eq!(loaded.sessions()[0].program_records, published.program_records);
        assert!(matches!(broker.lock().update_session(&session.id, |s| s.state = SessionState::Exited { code: 0 }), Update::Changed(_)));
        let after_exit = broker.lock().sessions()[0].program_records.clone();
        assert_eq!(after_exit.len(), 1);
        assert_eq!(after_exit[0].msg.as_deref(), Some("complete"));
    }

    #[tokio::test]
    async fn progress_reports_are_broadcast_and_deduplicated() {
        use texo_proto::model::{ProgressState, TerminalProgress};
        let broker = broker();
        let session = web_session(&broker, "localhost:3000").await;
        let mut events = broker.events.subscribe();
        let progress = Some(TerminalProgress { state: ProgressState::Normal, percent: Some(30) });
        let request = || Request::SetSessionProgress { session: session.id.clone(), progress };
        assert!(matches!(broker.try_handle(request()).await.unwrap(), Response::Ok));
        match events.try_recv().unwrap() {
            Event::SessionChanged { session } => assert_eq!(session.progress, progress),
            other => panic!("应该广播会话变化：{other:?}"),
        }
        assert!(matches!(broker.try_handle(request()).await.unwrap(), Response::Ok));
        assert!(events.try_recv().is_err(), "同样的进度不重复广播");
        let missing = Request::SetSessionProgress { session: SessionId::from_raw("gone00"), progress: None };
        assert!(matches!(broker.try_handle(missing).await.unwrap(), Response::Error { .. }));
    }

    #[tokio::test]
    async fn opening_a_review_pending_session_consumes_only_that_wait() {
        let broker = broker();
        let session = web_session(&broker, "localhost:3000").await;

        broker
            .try_handle(Request::SetSessionState {
                program_records: None,
                source: Default::default(),
                session: session.id.clone(),
                state: SessionState::Waiting {
                    why: Some(texo_proto::REVIEW_PENDING_REASON.into()),
                },
            })
            .await
            .unwrap();
        broker
            .try_handle(Request::AcknowledgeSession {
                session: session.id.clone(),
            })
            .await
            .unwrap();
        let after_review = broker.lock().sessions()[0].state.clone();
        assert_eq!(after_review, SessionState::Idle);

        broker
            .try_handle(Request::SetSessionState {
                program_records: None,
                source: Default::default(),
                session: session.id.clone(),
                state: SessionState::Waiting {
                    why: Some("批 Bash 权限".into()),
                },
            })
            .await
            .unwrap();
        broker
            .try_handle(Request::AcknowledgeSession {
                session: session.id,
            })
            .await
            .unwrap();
        assert_eq!(
            broker.lock().sessions()[0].state,
            SessionState::Waiting {
                why: Some("批 Bash 权限".into())
            }
        );
    }

    #[tokio::test]
    async fn the_same_file_edited_twice_stays_one_row_and_moves_to_the_top() {
        let broker = broker();
        let session = web_session(&broker, "localhost:3000").await;
        let touch = |paths: Vec<&str>| Request::TouchedFiles {
            session: session.id.clone(),
            paths: paths.into_iter().map(String::from).collect(),
        };

        broker.try_handle(touch(vec!["/p/a.rs", "/p/b.rs"])).await.unwrap();
        broker.try_handle(touch(vec!["/p/a.rs"])).await.unwrap();

        assert_eq!(broker.lock().sessions()[0].touched, ["/p/a.rs", "/p/b.rs"]);

        broker
            .try_handle(Request::ClearTouchedFiles { session: session.id })
            .await
            .unwrap();
        assert!(broker.lock().sessions()[0].touched.is_empty());
    }

    fn git_fixture(native: bool) -> (tempfile::TempDir, Broker, Session, String) {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("own.txt").to_string_lossy().into_owned();
        std::fs::write(&path, "own contents\n").unwrap();
        let mut session = crate::agent_files::tests::native("abc123", dir.path());
        if !native {
            session.kind = SessionKind::Terminal { command: vec!["/bin/sleep".into(), "180".into()],
                cwd: dir.path().into(), env: vec![], login: false, tmux: false };
        }
        let mut workspace = Workspace::default();
        session.touched = vec![path.clone()];
        if native { session.touched_thread = Some("thread-a".into()); }
        workspace.insert_session(session.clone());
        let broker = Broker::new(workspace, dir.path().join("state.json"));
        (dir, broker, session, path)
    }

    fn git_request(session: &Session, action: texo_proto::broker::SessionGitAction) -> Request {
        Request::SessionGit { session: session.id.clone(), expected_cwd: match &session.kind {
            SessionKind::Terminal { cwd, .. } | SessionKind::AgentStream { cwd, .. } => cwd.to_string_lossy().into_owned(),
            _ => unreachable!(),
        }, expected_created: session.created_at, action }
    }

    async fn git_list(broker: &Broker, session: &Session) -> serde_json::Value {
        match broker.try_handle(git_request(session, texo_proto::broker::SessionGitAction::List)).await.unwrap() {
            Response::SessionGit { value } => value,
            _ => panic!("must return a real Git observation"),
        }
    }

    fn git_clear(session: &Session, list: &serde_json::Value) -> Request {
        git_request(session, texo_proto::broker::SessionGitAction::Clear {
            paths: serde_json::from_value(list["touchedPaths"].clone()).unwrap(),
            observation: list["observation"].as_str().unwrap().into(),
        })
    }

    #[tokio::test]
    async fn git_clear_rejects_same_path_retouch_aba_pending_hook_and_old_broker_epoch() {
        let (dir, broker, session, path) = git_fixture(false);
        let first = git_list(&broker, &session).await;
        broker.try_handle(Request::TouchedFiles { session: session.id.clone(), paths: vec![path.clone()] }).await.unwrap();
        assert_eq!(broker.lock().sessions()[0].touched, [path.clone()]);
        assert!(broker.try_handle(git_clear(&session, &first)).await.is_err(), "same paths are newer evidence");
        let second = git_list(&broker, &session).await;
        assert_ne!(first["observation"], second["observation"]);
        broker.try_handle(git_clear(&session, &second)).await.unwrap();
        assert!(broker.lock().sessions()[0].touched.is_empty());
        broker.try_handle(Request::TouchedFiles { session: session.id.clone(), paths: vec![path.clone()] }).await.unwrap();
        assert!(broker.try_handle(git_clear(&session, &second)).await.is_err(), "A/clear/A must reject late old clear");
        let before_hook = git_list(&broker, &session).await;
        let pending = dir.path().join("pending-hooks");std::fs::create_dir_all(&pending).unwrap();
        std::fs::write(pending.join("own.json"), serde_json::to_vec(&vec![Request::TouchedFiles {
            session: session.id.clone(), paths: vec![path.clone()],
        }]).unwrap()).unwrap();
        assert_eq!(broker.replay_pending_hooks().await.unwrap(), 1);
        assert!(broker.try_handle(git_clear(&session, &before_hook)).await.is_err(), "offline hook is a new event");
        let last = git_list(&broker, &session).await;
        let restarted = Broker::new(Workspace::load(&dir.path().join("state.json")).unwrap(), dir.path().join("state.json"));
        assert!(restarted.try_handle(git_clear(&session, &last)).await.is_err(), "old process token cannot clear a restarted ledger");
        assert_eq!(restarted.lock().sessions()[0].touched, [path]);
        let fresh = git_list(&restarted, &session).await;
        restarted.try_handle(git_clear(&session, &fresh)).await.unwrap();
        assert!(restarted.lock().sessions()[0].touched.is_empty());
    }

    #[tokio::test]
    async fn git_clear_native_callback_and_journal_boundaries_preserve_same_path_new_rounds() {
        use crate::agent_files::tests::append;
        use serde_json::json;
        let (dir, broker, session, path) = git_fixture(true);
        let journal = dir.path().join("agents/abc123/events.jsonl");
        append(&journal, &[
            json!({"seq":1,"type":"session_started","session_id":"abc123"}),
            json!({"seq":2,"type":"tool_requested","call_id":"first","name":"apply_patch","summary":format!("修改 {path}")}),
            json!({"seq":3,"type":"tool_completed","call_id":"first","success":true}),
        ]);
        let first = git_list(&broker, &session).await;
        let callback = |thread: &str, replay| Request::CodexTouchedFiles { session:session.id.clone(),
            thread_id:thread.into(), paths:vec![path.clone()], replay };
        broker.try_handle(callback("wrong-thread", false)).await.unwrap();
        broker.try_handle(callback("thread-a", true)).await.unwrap();
        assert_eq!(git_list(&broker, &session).await["observation"], first["observation"], "ignored evidence must not invalidate clear");
        broker.try_handle(callback("thread-a", false)).await.unwrap();
        assert!(broker.try_handle(git_clear(&session, &first)).await.is_err());
        let observed = git_list(&broker, &session).await;
        append(&journal, &[json!({"seq":4,"type":"assistant_delta","text":"unrelated own fixture text"})]);
        assert_eq!(git_list(&broker, &session).await["observation"], observed["observation"], "ordinary chat cannot invalidate a file clear");
        append(&journal, &[
            json!({"seq":5,"type":"tool_requested","call_id":"second","name":"apply_patch","summary":format!("修改 {path}")}),
            json!({"seq":6,"type":"tool_completed","call_id":"second","success":true}),
        ]);
        // No callback or collector has observed this second same-path event yet.
        broker.try_handle(git_clear(&session, &observed)).await.unwrap();
        assert_eq!(broker.lock().sessions()[0].touched_after.as_ref().unwrap().sequence, 3);
        let saved = Workspace::load(&dir.path().join("state.json")).unwrap();
        let restarted = Broker::new(saved, dir.path().join("state.json"));
        let next = git_list(&restarted, &session).await;
        assert_eq!(next["touchedPaths"], json!([path.clone()]), "a late journal event survives clear and restart");
        append(&journal, &[
            json!({"seq":7,"type":"tool_requested","call_id":"third","name":"apply_patch","summary":format!("修改 {path}")}),
            json!({"seq":8,"type":"tool_completed","call_id":"third","success":true}),
        ]);
        let latest = git_list(&restarted, &session).await;
        assert_eq!(next["touchedPaths"], latest["touchedPaths"]);
        assert_ne!(next["observation"], latest["observation"]);
        assert!(restarted.try_handle(git_clear(&session, &next)).await.is_err(), "a journal-only retouch invalidates the observed token");
        restarted.try_handle(git_clear(&session, &latest)).await.unwrap();
        assert!(git_list(&restarted, &session).await["touchedPaths"].as_array().unwrap().is_empty());
    }

    #[tokio::test]
    async fn a_very_long_run_keeps_only_the_most_recent_files() {
        let broker = broker();
        let session = web_session(&broker, "localhost:3000").await;
        for i in 0..texo_proto::model::MAX_TOUCHED + 50 {
            broker
                .try_handle(Request::TouchedFiles {
                    session: session.id.clone(),
                    paths: vec![format!("/p/f{i}.rs")],
                })
                .await
                .unwrap();
        }
        let touched = broker.lock().sessions()[0].touched.clone();
        assert_eq!(touched.len(), texo_proto::model::MAX_TOUCHED);
        assert_eq!(
            touched[0],
            format!("/p/f{}.rs", texo_proto::model::MAX_TOUCHED + 49),
            "最近改的在最前面"
        );
    }

    #[tokio::test]
    async fn old_live_host_recovers_automatically_and_clear_survives_restart() {
        use crate::agent_files::tests::{append, native};
        use serde_json::json;
        let dir = tempfile::tempdir().unwrap();
        let mut workspace = Workspace::default();
        let mut session = native("abc123", dir.path());
        session.host_build = Some("old-host".into());
        session.touched = vec!["/repo/another-session.rs".into()];
        workspace.insert_session(session.clone());
        let broker = std::sync::Arc::new(Broker::new(workspace, dir.path().join("state.json")));
        let journal = dir.path().join("agents/abc123/events.jsonl");
        append(&journal, &[
            json!({"seq":1,"type":"session_started","session_id":"abc123"}),
            json!({"seq":2,"type":"tool_requested","call_id":"own","name":"apply_patch","summary":"修改 /repo/own.rs"}),
            json!({"seq":3,"type":"tool_completed","call_id":"own","success":true}),
        ]);
        // Exercise serve's production background task, without reconnecting or
        // replacing the old host or issuing a new file callback.
        let listener = UnixListener::bind(dir.path().join("broker.sock")).unwrap();
        let serving = tokio::spawn(broker.clone().serve(listener));
        tokio::time::timeout(std::time::Duration::from_secs(5), async {
            loop {
                if broker.lock().sessions()[0].touched == ["/repo/own.rs"] { break; }
                tokio::time::sleep(std::time::Duration::from_millis(20)).await;
            }
        }).await.expect("old host's own file list must become nonempty automatically");
        assert_eq!(broker.lock().sessions()[0].host_build.as_deref(), Some("old-host"));
        broker.try_handle(Request::ClearTouchedFiles { session:session.id.clone() }).await.unwrap();
        let saved = Workspace::load(&dir.path().join("state.json")).unwrap();
        let restarted = Broker::new(saved, dir.path().join("state.json"));
        let mut collector = crate::agent_files::Collector::default();
        restarted.refresh_agent_files_once(&mut collector).await.unwrap();
        assert!(restarted.lock().sessions()[0].touched.is_empty());
        append(&journal, &[
            json!({"seq":4,"type":"tool_requested","call_id":"next","name":"apply_patch","summary":"修改 /repo/next.rs"}),
            json!({"seq":5,"type":"tool_completed","call_id":"next","success":true}),
        ]);
        restarted.refresh_agent_files_once(&mut collector).await.unwrap();
        assert_eq!(restarted.lock().sessions()[0].touched, ["/repo/next.rs"]);
        restarted.try_handle(Request::CodexTouchedFiles { session:session.id.clone(), thread_id:"thread-a".into(),
            paths:vec!["/repo/callback-before-journal.rs".into()], replay:false }).await.unwrap();
        restarted.refresh_agent_files_once(&mut collector).await.unwrap();
        assert_eq!(restarted.lock().sessions()[0].touched.len(), 2, "direct callback must survive journal lag");
        restarted.try_handle(Request::SetSessionAgent { session:session.id.clone(), agent:Some(texo_proto::AgentSession {
            tool:texo_proto::AgentTool::Codex, id:"thread-b".into(), cwd:dir.path().into(),
        }) }).await.unwrap();
        restarted.refresh_agent_files_once(&mut collector).await.unwrap();
        assert!(restarted.lock().sessions()[0].touched.is_empty(), "new thread must not inherit old evidence");
        append(&journal, &[
            json!({"seq":6,"type":"tool_requested","call_id":"new-thread","name":"apply_patch","summary":"修改 /repo/new-thread.rs"}),
            json!({"seq":7,"type":"tool_completed","call_id":"new-thread","success":true}),
        ]);
        restarted.refresh_agent_files_once(&mut collector).await.unwrap();
        assert_eq!(restarted.lock().sessions()[0].touched, ["/repo/new-thread.rs"]);
        serving.abort();
    }

    #[tokio::test]
    async fn native_codex_files_belong_to_one_thread_and_replay_only_once() {
        let broker = broker();
        let first = web_session(&broker, "localhost:3000").await;
        let second = web_session(&broker, "localhost:3001").await;
        for (session, thread) in [(&first, "thread-a"), (&second, "thread-b")] {
            let _ = broker.lock().update_session(&session.id, |s| {
                s.kind = SessionKind::AgentStream {
                    command: vec!["texo".into(), "codex-app".into()], cwd: "/shared/repo".into(), env: vec![], login: false,
                };
                s.agent = Some(texo_proto::AgentSession {
                    tool: texo_proto::AgentTool::Codex, id: thread.into(), cwd: "/shared/repo".into(),
                });
                s.touched = vec!["/shared/repo/unowned.rs".into()];
            });
        }
        let report = |thread: &str, paths: Vec<&str>, replay| Request::CodexTouchedFiles {
            session: first.id.clone(), thread_id: thread.into(),
            paths: paths.into_iter().map(String::from).collect(), replay,
        };
        broker.try_handle(report("thread-b", vec!["/shared/repo/theirs.rs"], false)).await.unwrap();
        broker.try_handle(report("thread-a", vec!["/shared/repo/own.rs", "relative.rs"], true)).await.unwrap();
        broker.try_handle(Request::TouchedFiles {
            session: first.id.clone(), paths: vec!["/shared/repo/old-host-watch.rs".into()],
        }).await.unwrap();
        assert_eq!(broker.lock().sessions()[0].touched, ["/shared/repo/own.rs"]);
        assert_eq!(broker.lock().sessions()[1].touched, ["/shared/repo/unowned.rs"]);
        broker.try_handle(Request::SetSessionAgent {
            session: first.id.clone(), agent: Some(texo_proto::AgentSession {
                tool: texo_proto::AgentTool::Codex, id: "thread-a".into(), cwd: "/shared/repo/sub".into(),
            }),
        }).await.unwrap();
        assert_eq!(broker.lock().sessions()[0].touched, ["/shared/repo/own.rs"], "a cwd update is not a different thread");
        broker.try_handle(Request::ClearTouchedFiles { session: second.id.clone() }).await.unwrap();
        broker.try_handle(Request::CodexTouchedFiles {
            session: second.id.clone(), thread_id: "thread-b".into(),
            paths: vec!["/shared/repo/old.rs".into()], replay: true,
        }).await.unwrap();
        assert!(broker.lock().sessions()[1].touched.is_empty(), "clearing before the first replay must also be remembered");
        broker.try_handle(Request::ClearTouchedFiles { session: first.id.clone() }).await.unwrap();
        broker.try_handle(report("thread-a", vec!["/shared/repo/own.rs"], true)).await.unwrap();
        assert!(broker.lock().sessions()[0].touched.is_empty(), "resume must respect a user-cleared list");
        broker.try_handle(report("thread-a", vec!["/shared/repo/new.rs"], false)).await.unwrap();
        assert_eq!(broker.lock().sessions()[0].touched, ["/shared/repo/new.rs"]);
        broker.try_handle(Request::SetSessionAgent {
            session: first.id.clone(), agent: Some(texo_proto::AgentSession {
                tool: texo_proto::AgentTool::Codex, id: "thread-new".into(), cwd: "/shared/repo".into(),
            }),
        }).await.unwrap();
        broker.try_handle(report("thread-a", vec!["/shared/repo/stale.rs"], false)).await.unwrap();
        assert!(broker.lock().sessions()[0].touched.is_empty(), "late reports from a former thread must not leak");
    }

    #[tokio::test]
    async fn navigating_moves_the_address_and_the_fallback_name_with_it() {
        let broker = broker();
        let session = web_session(&broker, "https://ghostty.org").await;

        broker
            .try_handle(Request::SetSessionUrl {
                session: session.id.clone(),
                url: "https://ghostty.org/docs".into(),
            })
            .await
            .unwrap();

        let after = broker.lock().sessions()[0].clone();
        assert_eq!(
            after.kind,
            SessionKind::Web {
                url: "https://ghostty.org/docs".into(),
                profile: None,
                on_host: false,
                binding_generation: 0, metadata_revision:1,
            },
            "重开 app 要回到他离开的那一页，不是开 tab 时那个初始地址"
        );
        assert_eq!(
            after.title, "https://ghostty.org/docs",
            "自动名字的最后一环跟着地址走，否则会一直挂着上一页"
        );
    }

    #[tokio::test]
    async fn a_hand_picked_name_survives_navigation() {
        let broker = broker();
        let session = web_session(&broker, "https://ghostty.org").await;
        broker
            .try_handle(Request::RenameSession {
                session: session.id.clone(),
                title: Some("文档".into()),
            })
            .await
            .unwrap();

        broker
            .try_handle(Request::SetSessionUrl {
                session: session.id.clone(),
                url: "https://ghostty.org/docs".into(),
            })
            .await
            .unwrap();

        let after = broker.lock().sessions()[0].clone();
        assert_eq!(after.title, "文档");
        assert_eq!(after.display_name(), "文档");
    }

    #[tokio::test]
    async fn a_terminal_has_no_address_to_set() {
        let broker = broker();
        let res = broker
            .try_handle(Request::CreateSession {
                kind: SessionKind::Web {
                    url: "https://ghostty.org".into(),
                    profile: None,
                    on_host: false,
                    binding_generation: 0, metadata_revision:0,
                },
                title: None,
                parent: None,
            })
            .await
            .unwrap();
        let Response::Session { session } = res else {
            panic!("该建出一个会话")
        };
        let _ = broker.lock().update_session(&session.id, |s| {
            s.kind = SessionKind::Terminal {
                command: vec!["zsh".into()],
                cwd: "/tmp".into(),
                env: vec![],
                login: false,
                tmux: false,
            };
        });

        let res = broker
            .try_handle(Request::SetSessionUrl {
                session: session.id.clone(),
                url: "https://ghostty.org".into(),
            })
            .await
            .unwrap();
        assert!(matches!(res, Response::Error { .. }), "实际 {res:?}");
    }

    async fn terminal_session(broker: &Broker, cwd: &str) -> Session {
        let session = web_session(broker, "https://ghostty.org").await;
        let updated = broker.lock().update_session(&session.id, |s| {
            s.kind = SessionKind::Terminal {
                command: vec!["zsh".into()],
                cwd: cwd.into(),
                env: vec![],
                login: false,
                tmux: false,
            };
        });
        match updated {
            Update::Changed(s) => *s,
            _ => panic!("该改成终端会话"),
        }
    }

    #[tokio::test]
    async fn a_cd_in_the_shell_moves_the_recorded_directory() {
        let broker = broker();
        let session = terminal_session(&broker, "/Users/me").await;
        let mut events = broker.events.subscribe();

        let res = broker
            .try_handle(Request::SetSessionCwd {
                session: session.id.clone(),
                cwd: "/Users/me/proj".into(),
            })
            .await
            .unwrap();
        assert!(matches!(res, Response::Ok), "实际 {res:?}");

        let after = broker.lock().sessions()[0].clone();
        assert_eq!(
            after.kind,
            SessionKind::Terminal {
                command: vec!["zsh".into()],
                cwd: "/Users/me/proj".into(),
                env: vec![],
                login: false,
                tmux: false,
            },
            "重开要起在他离开时的目录，不是开 tab 时那个"
        );
        let Ok(Event::SessionChanged { session: changed }) = events.try_recv() else {
            panic!("cwd 变了该广播一条 SessionChanged");
        };
        assert_eq!(changed.id, session.id);
    }

    #[tokio::test]
    async fn the_same_directory_reported_again_changes_nothing() {
        let broker = broker();
        let session = terminal_session(&broker, "/Users/me/proj").await;
        let mut events = broker.events.subscribe();
        broker
            .try_handle(Request::SetSessionCwd {
                session: session.id.clone(),
                cwd: "/Users/me/proj".into(),
            })
            .await
            .unwrap();
        assert!(events.try_recv().is_err(), "没变就不该广播");
    }

    #[tokio::test]
    async fn a_web_session_has_no_directory_to_set() {
        let broker = broker();
        let session = web_session(&broker, "https://ghostty.org").await;
        let res = broker
            .try_handle(Request::SetSessionCwd {
                session: session.id.clone(),
                cwd: "/tmp".into(),
            })
            .await
            .unwrap();
        assert!(matches!(res, Response::Error { .. }), "实际 {res:?}");
    }

    #[tokio::test]
    async fn a_relative_directory_is_refused() {
        let broker = broker();
        let session = terminal_session(&broker, "/Users/me").await;
        let res = broker
            .try_handle(Request::SetSessionCwd {
                session: session.id.clone(),
                cwd: "proj".into(),
            })
            .await
            .unwrap();
        assert!(matches!(res, Response::Error { .. }), "实际 {res:?}");
        let SessionKind::Terminal { cwd, .. } = broker.lock().sessions()[0].kind.clone() else {
            panic!()
        };
        assert_eq!(cwd, std::path::PathBuf::from("/Users/me"), "拒了就不能动账本");
    }

    #[tokio::test]
    async fn a_web_session_keeps_its_browsing_identity_across_navigations() {
        let broker = broker();
        let session = web_session(&broker, "https://mail.google.com").await;
        let profile = "6f1a2b3c-4d5e-4f60-8a91-b2c3d4e5f607";

        broker
            .try_handle(Request::SetSessionWebProfile {
                session: session.id.clone(),
                profile: Some(profile.into()),
            })
            .await
            .unwrap();
        broker
            .try_handle(Request::SetSessionUrl {
                session: session.id.clone(),
                url: "https://mail.google.com/inbox".into(),
            })
            .await
            .unwrap();

        assert_eq!(
            broker.lock().sessions()[0].kind,
            SessionKind::Web {
                url: "https://mail.google.com/inbox".into(),
                profile: Some(profile.into()),
                on_host: false,
                binding_generation: 1, metadata_revision:2,
            }
        );

        broker
            .try_handle(Request::SetSessionWebProfile {
                session: session.id.clone(),
                profile: None,
            })
            .await
            .unwrap();
        assert_eq!(
            broker.lock().sessions()[0].kind,
            SessionKind::Web {
                url: "https://mail.google.com/inbox".into(),
                profile: None,
                on_host: false,
                binding_generation: 2, metadata_revision:3,
            }
        );
    }

    #[tokio::test]
    async fn a_terminal_has_no_browsing_identity_to_set() {
        let broker = broker();
        let session = web_session(&broker, "https://ghostty.org").await;
        let _ = broker.lock().update_session(&session.id, |s| {
            s.kind = SessionKind::Terminal {
                command: vec!["zsh".into()],
                cwd: "/tmp".into(),
                env: vec![],
                login: false,
                tmux: false,
            };
        });

        let res = broker
            .try_handle(Request::SetSessionWebProfile {
                session: session.id.clone(),
                profile: Some("6f1a2b3c-4d5e-4f60-8a91-b2c3d4e5f607".into()),
            })
            .await
            .unwrap();
        assert!(matches!(res, Response::Error { .. }), "实际 {res:?}");
    }

    #[tokio::test]
    async fn a_hook_missed_while_the_broker_was_down_is_replayed_on_startup() {
        let broker = broker();
        let session = web_session(&broker, "https://example.com").await;
        broker
            .try_handle(Request::SetSessionState {
                program_records: None,
                source: Default::default(),
                session: session.id.clone(),
                state: SessionState::Busy {
                    what: Some("Bash".into()),
                },
            })
            .await
            .unwrap();

        let dir = broker.state_path.parent().unwrap().join("pending-hooks");
        std::fs::create_dir_all(&dir).unwrap();
        let pending = dir.join("00000000000000000001-0000000001.json");
        std::fs::write(
            &pending,
            serde_json::to_vec(&vec![Request::SetSessionState {
                program_records: None,
                source: Default::default(),
                session: session.id,
                state: SessionState::Waiting {
                    why: Some("查看结果".into()),
                },
            }])
            .unwrap(),
        )
        .unwrap();

        assert_eq!(broker.replay_pending_hooks().await.unwrap(), 1);
        assert_eq!(
            broker.lock().sessions()[0].state,
            SessionState::Waiting {
                why: Some("查看结果".into())
            }
        );
        assert!(!pending.exists(), "重放成功的文件要消费掉");
    }


    ///
    async fn fake_host(socket: PathBuf, greeting: &[u8]) -> tokio::task::JoinHandle<()> {
        let listener = UnixListener::bind(&socket).unwrap();
        let greeting = greeting.to_vec();
        tokio::spawn(async move {
            let mut clients = tokio::task::JoinSet::new();
            loop {
                tokio::select! {
                    accepted = listener.accept() => {
                        let (mut stream, _) = accepted.unwrap();
                        let greeting = greeting.clone();
                        clients.spawn(async move {
                            // Liveness probes connect then close without reading.
                            // The real attach still has to receive every byte below.
                            if stream.write_all(&greeting).await.is_err() { return; }
                            let mut buf = [0u8; 64];
                            loop {
                                match stream.read(&mut buf).await {
                                    Ok(0) | Err(_) => return,
                                    Ok(n) => {
                                        if stream.write_all(&buf[..n]).await.is_err() { return; }
                                    }
                                }
                            }
                        });
                    }
                    Some(client) = clients.join_next() => { client.unwrap(); }
                }
            }
        })
    }

    async fn serving_broker() -> (std::sync::Arc<Broker>, PathBuf, PathBuf) {
        use std::sync::atomic::{AtomicU64, Ordering};
        static SEQ: AtomicU64 = AtomicU64::new(0);
        let dir = std::env::temp_dir().join(format!(
            "texo-attach-test-{}-{}",
            std::process::id(),
            SEQ.fetch_add(1, Ordering::Relaxed)
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let broker = std::sync::Arc::new(Broker::new(Workspace::default(), dir.join("state.json")));
        let socket = dir.join("b.sock");
        let listener = UnixListener::bind(&socket).unwrap();
        tokio::spawn(broker.clone().serve(listener));
        (broker, socket, dir)
    }

    #[test]
    fn minimax_tui_restart_selects_history_without_replaying_the_prompt() {
        let mut session = hosted_session("abc123", "/tmp/sock".into());
        let SessionKind::Terminal { command, .. } = &mut session.kind else { unreachable!() };
        *command = ["/core/texo", "minimax-tui", "--", "send once"].map(str::to_owned).to_vec();
        let SessionKind::Terminal { command, .. } = Broker::resume_kind(&session).unwrap() else { unreachable!() };
        assert_eq!(command, ["/core/texo", "minimax-tui", "--pick-session"]);
        session.foreground = Some("node".into());
        assert_eq!(session.terminal_agent_brand(), Some("minimax"));
    }

    fn hosted_session(id: &str, socket: PathBuf) -> Session {
        Session {
            creation: None,
            id: SessionId::from_raw(id),
            kind: SessionKind::Terminal {
                command: vec!["zsh".into()],
                cwd: "/tmp".into(),
                env: vec![],
                login: false,
                tmux: false,
            },
            title: "zsh".into(),
            archived: false,
            renamed: false,
            content_title: None,
            task: None,
            foreground: None,
            shell_commands: Vec::new(),
            program_records: vec![],
            terminal_reports: false,
            state: SessionState::Idle,
            liveness: Liveness::Hosted { socket, pid: 1, admission:None },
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

    async fn read_line(stream: &mut UnixStream) -> String {
        let mut line = Vec::new();
        let mut byte = [0u8; 1];
        loop {
            assert_eq!(stream.read(&mut byte).await.unwrap(), 1, "对面断了");
            if byte[0] == b'\n' {
                return String::from_utf8(line).unwrap();
            }
            line.push(byte[0]);
        }
    }

    #[tokio::test]
    async fn attaching_through_the_broker_pipes_bytes_both_ways() {
        let (broker, broker_socket, dir) = serving_broker().await;
        let host_socket = dir.join("s-a3f9k2.sock");
        let host = fake_host(host_socket.clone(), b"\x82\x00\x00\x00\x05hello").await;
        broker
            .lock()
            .insert_session(hosted_session("a3f9k2", host_socket));

        // A real host also accepts the broker's connect-and-close health probe.
        // Force that ordering: it must not consume the later attach connection.
        broker.reap_dead_hosts_once(&mut std::collections::HashSet::new()).await;

        let mut client = UnixStream::connect(&broker_socket).await.unwrap();
        client
            .write_all(
                b"{\"seq\":7,\"req\":\"attach_session\",\"session\":\"a3f9k2\"}\n",
            )
            .await
            .unwrap();

        let reply = read_line(&mut client).await;
        assert!(reply.contains("\"ok\""), "接上之前要先回执：{reply}");
        assert!(reply.contains("\"seq\":7"), "回执得带回序号：{reply}");

        let mut buf = [0u8; 10];
        client.read_exact(&mut buf).await.unwrap();
        assert_eq!(&buf, b"\x82\x00\x00\x00\x05hello");

        client.write_all(b"ping").await.unwrap();
        let mut back = [0u8; 4];
        client.read_exact(&mut back).await.unwrap();
        assert_eq!(&back, b"ping");

        drop(client);
        host.abort();
        let _ = std::fs::remove_dir_all(dir);
    }

    #[tokio::test]
    async fn agent_attach_sends_a_snapshot_instead_of_the_hosts_old_tail() {
        let (broker, broker_socket, dir) = serving_broker().await;
        let host_socket = dir.join("s-a3f9k2.sock");
        let tail = texo_proto::attach::HostFrame::Output(b"{\"seq\":1,\"type\":\"assistant_delta\",\"text\":\"partial\"}\n".to_vec()).to_bytes();
        let host = fake_host(host_socket.clone(), &tail).await;
        broker.lock().insert_session(hosted_session("a3f9k2", host_socket));
        let journal = dir.join("agents/a3f9k2");
        std::fs::create_dir_all(&journal).unwrap();
        std::fs::write(journal.join("events.jsonl"), "{\"seq\":1,\"type\":\"user_message\",\"text\":\"complete\"}\n").unwrap();
        let mut client = UnixStream::connect(&broker_socket).await.unwrap();
        client.write_all(b"{\"seq\":7,\"req\":\"attach_agent\",\"session\":\"a3f9k2\"}\n").await.unwrap();
        let reply = read_line(&mut client).await;
        assert!(reply.contains("\"ok\""));
        let mut header = [0;5]; client.read_exact(&mut header).await.unwrap();
        let length = u32::from_be_bytes(header[1..].try_into().unwrap()) as usize;
        let mut payload = vec![0;length]; client.read_exact(&mut payload).await.unwrap();
        let snapshot: serde_json::Value = serde_json::from_slice(&payload).unwrap();
        assert_eq!(snapshot["type"], "panel_snapshot");
        assert_eq!(snapshot["events"][0]["text"], "complete");
        drop(client); host.abort();
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn agent_attach_with_first_answers_the_origin_page_and_closes() {
        let (broker, broker_socket, dir) = serving_broker().await;
        let host_socket = dir.join("s-a3f9k2.sock");
        let tail = texo_proto::attach::HostFrame::Output(b"{\"seq\":999,\"type\":\"assistant_delta\",\"text\":\"tail\"}\n".to_vec()).to_bytes();
        let host = fake_host(host_socket.clone(), &tail).await;
        broker.lock().insert_session(hosted_session("a3f9k2", host_socket));
        let journal = dir.join("agents/a3f9k2");
        std::fs::create_dir_all(&journal).unwrap();
        let mut log = String::from("{\"seq\":1,\"type\":\"session_started\",\"agent\":\"codex\"}\n");
        for turn in 0..30 {
            log.push_str(&format!("{{\"seq\":{},\"type\":\"user_message\",\"text\":\"第 {turn} 句\"}}\n", turn * 2 + 2));
            log.push_str(&format!("{{\"seq\":{},\"type\":\"assistant_message\",\"item\":\"a-{turn}\",\"text\":\"答\"}}\n", turn * 2 + 3));
        }
        std::fs::write(journal.join("events.jsonl"), log).unwrap();
        let mut client = UnixStream::connect(&broker_socket).await.unwrap();
        client.write_all(b"{\"seq\":7,\"req\":\"attach_agent\",\"session\":\"a3f9k2\",\"first\":true}\n").await.unwrap();
        let reply = read_line(&mut client).await;
        assert!(reply.contains("\"ok\""));
        let mut header = [0;5]; client.read_exact(&mut header).await.unwrap();
        let length = u32::from_be_bytes(header[1..].try_into().unwrap()) as usize;
        let mut payload = vec![0;length]; client.read_exact(&mut payload).await.unwrap();
        let origin: serde_json::Value = serde_json::from_slice(&payload).unwrap();
        assert_eq!(origin["type"], "panel_origin");
        assert_eq!(origin["origin_complete"], true);
        assert_eq!(origin["events"][0]["text"], "第 0 句");
        assert_eq!(origin["events"].as_array().unwrap().len(), 2);
        let mut rest = Vec::new();
        client.read_to_end(&mut rest).await.unwrap();
        assert!(rest.is_empty(), "origin 之后不该再有帧：{rest:?}");
        drop(client); host.abort();
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn a_failed_attach_leaves_the_connection_usable() {
        let (_broker, broker_socket, dir) = serving_broker().await;
        let mut client = UnixStream::connect(&broker_socket).await.unwrap();
        client
            .write_all(b"{\"seq\":1,\"req\":\"attach_session\",\"session\":\"nosuch\"}\n")
            .await
            .unwrap();
        let reply = read_line(&mut client).await;
        assert!(reply.contains("error"), "{reply}");

        client
            .write_all(b"{\"seq\":2,\"req\":\"list_sessions\"}\n")
            .await
            .unwrap();
        let reply = read_line(&mut client).await;
        assert!(reply.contains("\"sessions\""), "连接该还能用：{reply}");
        let _ = std::fs::remove_dir_all(dir);
    }

    #[tokio::test]
    async fn attaching_to_a_dead_session_says_so_instead_of_hanging() {
        let (broker, broker_socket, dir) = serving_broker().await;
        broker
            .lock()
            .insert_session(hosted_session("b7m2xq", dir.join("s-gone.sock")));

        let mut client = UnixStream::connect(&broker_socket).await.unwrap();
        client
            .write_all(b"{\"seq\":1,\"req\":\"attach_session\",\"session\":\"b7m2xq\"}\n")
            .await
            .unwrap();
        let reply = read_line(&mut client).await;
        assert!(reply.contains("error"), "{reply}");
        assert!(
            reply.contains("s-gone.sock"),
            "得说清是连哪个 socket 失败了：{reply}"
        );
        let _ = std::fs::remove_dir_all(dir);
    }

    #[tokio::test]
    async fn list_sessions_can_leave_archived_ones_out_and_defaults_to_sending_them() {
        let broker = broker();
        let live = web_session(&broker, "https://example.com").await;
        let gone = web_session(&broker, "https://example.com/old").await;
        broker
            .try_handle(Request::SetSessionArchived {
                session: gone.id.clone(),
                archived: true,
            })
            .await
            .unwrap();

        let ids = |res: Response| match res {
            Response::Sessions { sessions } => sessions.into_iter().map(|s| s.id).collect::<Vec<_>>(),
            other => panic!("要的是会话列表，拿到 {other:?}"),
        };
        let all = ids(
            broker
                .try_handle(Request::ListSessions { include_archived: true })
                .await
                .unwrap(),
        );
        assert_eq!(all.len(), 2, "要全量时归档那条也得在：{all:?}");
        let live_only = ids(
            broker
                .try_handle(Request::ListSessions { include_archived: false })
                .await
                .unwrap(),
        );
        assert_eq!(live_only, vec![live.id.clone()], "归档那条不该出现在这份列表里");
    }

    #[tokio::test]
    async fn archive_flips_are_synced_to_agents_that_have_an_archive() {
        use std::sync::{Arc, Mutex};
        let calls: Arc<Mutex<Vec<(String, bool)>>> = Arc::default();
        let seen = Arc::clone(&calls);
        let broker = broker().with_agent_archiver(Box::new(move |agent, archived, _| {
            seen.lock().unwrap().push((agent.tool.as_str().to_string(), archived));
        }));
        let mut ids = vec![];
        for tool in [texo_proto::AgentTool::Codex, texo_proto::AgentTool::OpenCode, texo_proto::AgentTool::Claude] {
            let session = web_session(&broker, "https://example.com").await;
            let _ = broker.lock().update_session(&session.id, |s| {
                s.agent = Some(texo_proto::AgentSession { tool, id: "t".into(), cwd: "/tmp".into() });
            });
            ids.push(session.id);
        }
        let set = |id: &SessionId, archived: bool| Request::SetSessionArchived { session: id.clone(), archived };
        for id in &ids {
            broker.try_handle(set(id, true)).await.unwrap();
            broker.try_handle(set(id, true)).await.unwrap();
            broker.try_handle(set(id, false)).await.unwrap();
        }
        assert_eq!(
            *calls.lock().unwrap(),
            vec![
                ("codex".to_string(), true),
                ("codex".to_string(), false),
                ("opencode".to_string(), true),
            ]
        );
    }

    #[tokio::test]
    async fn archiving_keeps_the_agent_handle_and_deleting_removes_the_record() {
        let broker = broker();
        let session = web_session(&broker, "https://example.com").await;
        let _ = broker.lock().update_session(&session.id, |s| {
            s.kind = SessionKind::Terminal {
                command: vec!["claude".into()],
                cwd: "/tmp".into(),
                env: vec![],
                login: true,
                tmux: false,
            };
            s.agent = Some(texo_proto::AgentSession {
                tool: texo_proto::AgentTool::Claude,
                id: "conversation-1".into(),
                cwd: "/tmp".into(),
            });
        });

        broker
            .try_handle(Request::SetSessionArchived {
                session: session.id.clone(),
                archived: true,
            })
            .await
            .unwrap();
        let archived = broker.lock().sessions()[0].clone();
        assert!(archived.archived);
        assert!(archived.agent.is_some(), "归档不能丢掉接回对话的把手");
        assert_eq!(archived.state, SessionState::Exited { code: 0 });
        assert_eq!(archived.liveness, Liveness::Restorable);

        broker
            .try_handle(Request::SetSessionAgent {
                session: session.id.clone(),
                agent: None,
            })
            .await
            .unwrap();
        assert!(broker.lock().sessions()[0].agent.is_some());

        broker
            .try_handle(Request::SetSessionArchived {
                session: session.id.clone(),
                archived: false,
            })
            .await
            .unwrap();
        assert!(!broker.lock().sessions()[0].archived);
        assert!(broker.lock().sessions()[0].agent.is_some());

        broker
            .try_handle(Request::CloseSession {
                session: session.id,
            })
            .await
            .unwrap();
        assert!(broker.lock().sessions().is_empty());
    }

    #[tokio::test]
    async fn a_session_whose_host_is_gone_is_marked_exited_after_two_sweeps() {
        let broker = broker();
        let mut session = hosted_session("d34d01", std::env::temp_dir().join("texo-no-such-host.sock"));
        session.state = SessionState::Busy { what: None };
        broker.lock().insert_session(session);
        let mut events = broker.events.subscribe();
        let mut suspected = std::collections::HashSet::new();

        broker.reap_dead_hosts_once(&mut suspected).await;
        assert!(matches!(broker.lock().sessions()[0].state, SessionState::Busy { .. }));
        assert!(matches!(broker.lock().sessions()[0].liveness, Liveness::Hosted { .. }));
        assert!(events.try_recv().is_err(), "头一轮什么都不该广播");

        broker.reap_dead_hosts_once(&mut suspected).await;
        assert_eq!(broker.lock().sessions()[0].state, SessionState::Exited { code: -1 });
        assert!(matches!(broker.lock().sessions()[0].liveness, Liveness::Restorable));
        assert!(matches!(events.try_recv(), Ok(Event::SessionChanged { .. })));
    }

    #[tokio::test]
    async fn a_live_host_is_never_marked_exited() {
        let dir = tempfile::tempdir().unwrap();
        let socket = dir.path().join("s-l1v3h0.sock");
        let _listener = UnixListener::bind(&socket).unwrap();
        let broker = broker();
        broker.lock().insert_session(hosted_session("l1v3h0", socket));
        let mut suspected = std::collections::HashSet::new();
        for _ in 0..3 {
            broker.reap_dead_hosts_once(&mut suspected).await;
        }
        assert!(matches!(broker.lock().sessions()[0].liveness, Liveness::Hosted { .. }));
        assert!(suspected.is_empty(), "连得上的不该留在嫌疑名单里");
    }

    #[tokio::test]
    async fn blinking_terminal_title_is_held_then_settles() {
        let (broker, _socket, dir) = serving_broker().await;
        broker
            .lock()
            .insert_session(hosted_session("e8rxys", dir.join("s-e8rxys.sock")));
        let mut events = broker.events.subscribe();
        let title = |t: &str| Request::SetSessionContentTitle {
            session: SessionId::from_raw("e8rxys"),
            title: Some(t.into()),
        };
        let ledger = |b: &Broker| b.lock().sessions()[0].content_title.clone();

        broker.try_handle(title("[ ! ] Action Required")).await.unwrap();
        assert_eq!(ledger(&broker).as_deref(), Some("[ ! ] Action Required"));
        assert!(matches!(events.try_recv(), Ok(Event::SessionChanged { .. })));

        broker.try_handle(title("[ . ] Action Required")).await.unwrap();
        broker.try_handle(title("[ ! ] Action Required")).await.unwrap();
        broker.try_handle(title("[ . ] Action Required")).await.unwrap();
        assert_eq!(ledger(&broker).as_deref(), Some("[ ! ] Action Required"));
        assert!(events.try_recv().is_err(), "翻着的那几条不该逐条广播");

        tokio::time::sleep(crate::title_gate::SETTLE + std::time::Duration::from_millis(300)).await;
        assert_eq!(ledger(&broker).as_deref(), Some("[ . ] Action Required"));
        assert!(matches!(events.try_recv(), Ok(Event::SessionChanged { .. })));
        assert!(events.try_recv().is_err());
    }

    #[tokio::test]
    async fn web_titles_are_not_held() {
        let broker = broker();
        let mut web = hosted_session("w3bw3b", PathBuf::from("/tmp/unused.sock"));
        web.kind = SessionKind::Web { url: "https://example.com".into(), profile: None, on_host: false, binding_generation: 0, metadata_revision:0, };
        broker.lock().insert_session(web);
        for t in ["", "Example Domain", "Example Domain · 第二页"] {
            broker
                .try_handle(Request::SetSessionContentTitle {
                    session: SessionId::from_raw("w3bw3b"),
                    title: Some(t.into()),
                })
                .await
                .unwrap();
        }
        assert_eq!(
            broker.lock().sessions()[0].content_title.as_deref(),
            Some("Example Domain · 第二页")
        );
    }
}

#[cfg(test)]
mod shell_command_recovery_tests {
    use super::*;
    use texo_proto::model::ShellCommand;
    #[tokio::test]
    async fn offline_host_journal_survives_restart_in_the_original_tab() {
        let dir = tempfile::tempdir().unwrap();
        let mut workspace = Workspace::default();
        let session: Session = serde_json::from_value(serde_json::json!({
            "id":"recalltest", "title":"shell", "kind":"terminal", "command":[], "cwd":"/work",
            "created_at":1,"state":"idle","liveness":"restorable"
        })).unwrap();
        workspace.insert_session(session.clone());
        let commands = vec![ShellCommand { command:"python app.py | tee out.log\necho done".into(), cwd:"/work/a b".into(), started_at:5 }];
        std::fs::create_dir(dir.path().join("shell-commands")).unwrap();
        std::fs::write(dir.path().join("shell-commands/recalltest.json"), serde_json::to_vec(&commands).unwrap()).unwrap();
        let broker = Broker::new(workspace, dir.path().join("state.json"));
        assert_eq!(broker.lock().sessions()[0].shell_commands, commands);
        broker.save().await.unwrap();
        let restored = Workspace::load(&dir.path().join("state.json")).unwrap();
        assert_eq!(restored.sessions()[0].id, session.id);
        assert_eq!(restored.sessions()[0].shell_commands, commands);
        let bad = broker.try_handle(Request::SetShellCommands {session:session.id, commands:vec![ShellCommand {command:"echo\u{1b}evil".into(),cwd:"/work".into(),started_at:6}]}).await.unwrap();
        assert!(matches!(bad,Response::Error { .. }));
        assert_eq!(broker.lock().sessions()[0].shell_commands, commands);
    }
}

#[cfg(test)]
mod control_plane_edition_gating_tests {
    use super::*;
    use texo_proto::control_plane::{ControlPlaneCommand, ControlPlaneQuery};

    #[cfg(not(texo_internal))]
    #[tokio::test]
    async fn external_edition_rejects_control_plane_rpcs_without_side_effects() {
        let dir = tempfile::tempdir().unwrap();
        let broker = Broker::new(Workspace::default(), dir.path().join("state.json"));

        let Response::Hello { features, .. } = broker.try_handle(Request::Hello).await.unwrap()
        else {
            panic!("expected Hello response");
        };
        assert!(
            !features.iter().any(|f| f == "control_plane_auto_dispatch_v1"),
            "external broker must not advertise control_plane_auto_dispatch_v1"
        );

        for op in ["dispatch.status", "task.list"] {
            let res = broker
                .try_handle(Request::ControlPlaneQuery {
                    query: ControlPlaneQuery {
                        v: 1,
                        op: op.into(),
                        args: serde_json::json!({}),
                    },
                })
                .await
                .unwrap();
            match res {
                Response::Error { message } => {
                    assert!(
                        message.contains("not available"),
                        "unexpected error message for {op}: {message}"
                    );
                }
                other => panic!("external query {op} must return Error, got {other:?}"),
            }
        }

        for (op, args) in [
            ("dispatch.tick", serde_json::json!({})),
            ("dispatch.accept", serde_json::json!({})),
            (
                "task.create",
                serde_json::json!({"title": "blocked", "prompt": "noop"}),
            ),
        ] {
            let res = broker
                .try_handle(Request::ControlPlaneCommand {
                    command: ControlPlaneCommand {
                        v: 1,
                        request_id: format!("ext-{op}"),
                        op: op.into(),
                        args,
                    },
                })
                .await
                .unwrap();
            match res {
                Response::Error { message } => {
                    assert!(
                        message.contains("not available"),
                        "unexpected error message for {op}: {message}"
                    );
                }
                other => panic!("external command {op} must return Error, got {other:?}"),
            }
        }

        let host_dir = texo_layout::host::host_dir(dir.path());
        assert!(!host_dir.join("control-plane.sqlite3").exists());
        assert!(!host_dir.join("control-plane-ops.sqlite3").exists());
    }

    #[cfg(texo_internal)]
    #[tokio::test]
    async fn internal_edition_serves_control_plane_rpcs() {
        let dir = tempfile::tempdir().unwrap();
        let broker = Broker::new(Workspace::default(), dir.path().join("state.json"));

        let Response::Hello { features, .. } = broker.try_handle(Request::Hello).await.unwrap()
        else {
            panic!("expected Hello response");
        };
        assert!(
            features.iter().any(|f| f == "control_plane_auto_dispatch_v1"),
            "internal broker must advertise control_plane_auto_dispatch_v1"
        );

        let Response::ControlPlaneReply { reply: status } = broker
            .try_handle(Request::ControlPlaneQuery {
                query: ControlPlaneQuery {
                    v: 1,
                    op: "dispatch.status".into(),
                    args: serde_json::json!({}),
                },
            })
            .await
            .unwrap()
        else {
            panic!("expected ControlPlaneReply for dispatch.status");
        };
        assert_eq!(status["enabled"], serde_json::json!(false));

        let Response::ControlPlaneReply { reply: created } = broker
            .try_handle(Request::ControlPlaneCommand {
                command: ControlPlaneCommand {
                    v: 1,
                    request_id: "int-create-1".into(),
                    op: "task.create".into(),
                    args: serde_json::json!({
                        "title": "internal task",
                        "prompt": "verify internal rpc",
                    }),
                },
            })
            .await
            .unwrap()
        else {
            panic!("expected ControlPlaneReply for task.create");
        };
        let task_id = created["entity_id"].as_str().expect("created task id");

        let Response::ControlPlaneReply { reply: listed } = broker
            .try_handle(Request::ControlPlaneQuery {
                query: ControlPlaneQuery {
                    v: 1,
                    op: "task.list".into(),
                    args: serde_json::json!({}),
                },
            })
            .await
            .unwrap()
        else {
            panic!("expected ControlPlaneReply for task.list");
        };
        assert!(
            listed
                .as_array()
                .is_some_and(|rows| rows.iter().any(|row| row["entity_id"] == task_id))
        );
    }
}
