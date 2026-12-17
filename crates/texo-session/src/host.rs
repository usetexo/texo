//!
//!
//!
//!
//!
//!

use std::io::{Read, Write};
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::mpsc;
use std::time::Duration;

use anyhow::{Context, Result};
use texo_proto::attach::{ClientFrame, HostFrame};
use portable_pty::{CommandBuilder, MasterPty, PtySize, native_pty_system};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{UnixListener, UnixStream};
use tokio::sync::{broadcast, oneshot, watch};

use crate::screen::ScreenState;

const BROADCAST_DEPTH: usize = 256;

///
#[derive(Clone)]
pub enum Chunk {
    Output(Arc<[u8]>),
    Snapshot(Arc<[u8]>),
}

impl Chunk {
    fn into_frame(self) -> HostFrame {
        match self {
            Self::Output(b) => HostFrame::Output(b.to_vec()),
            Self::Snapshot(b) => HostFrame::Restore(b.to_vec()),
        }
    }
}

const READ_CHUNK: usize = 64 * 1024;

///
const EOF_GRACE: Duration = Duration::from_millis(500);

///
///
const FLUSH_GRACE: Duration = Duration::from_secs(10);

///
const CLIENT_DRAIN_GRACE: Duration = Duration::from_secs(5);

pub type ScreenFactory = Box<dyn FnOnce() -> Box<dyn ScreenState> + Send>;

enum ScreenMsg {
    Capture { styled: bool, history: bool, reply: oneshot::Sender<Result<(String, (u16, u16))>> },
    Feed(Vec<u8>),
    Resize { cols: u16, rows: u16 },
    ///
    Attach {
        history: bool,
        reply: oneshot::Sender<(broadcast::Receiver<Chunk>, Vec<u8>, Vec<u8>)>,
    },
    Flush(mpsc::Sender<()>),
    PasteMode(mpsc::Sender<bool>),
    PromptReady(Arc<ShellPrompt>, u64),
}

struct Attachment {
    rx: broadcast::Receiver<Chunk>,
    restore: Vec<u8>,
    history: Vec<u8>,
    size: PtySize,
}

struct ShellPrompt {
    // Low bit = ready; remaining bits = input epoch. One atomic transition keeps
    // a delayed screen-thread readiness update from winning over new input.
    state: AtomicU64,
    command_epoch: AtomicU64,
}

impl ShellPrompt {
    fn new() -> Self { Self { state: AtomicU64::new(0), command_epoch: AtomicU64::new(u64::MAX) } }
    // Clear ready and advance the epoch in one transition. An explicit CAS loop, not
    // `fetch_update`: newer toolchains deprecate that name (now `try_update`), and the
    // new name does not exist on the older toolchains the release hosts still build with.
    fn input(&self) {
        let mut state = self.state.load(Ordering::Acquire);
        loop {
            let next = (state & !1).wrapping_add(2);
            match self.state.compare_exchange_weak(state, next, Ordering::AcqRel, Ordering::Acquire) {
                Ok(_) => return,
                Err(actual) => state = actual,
            }
        }
    }
    fn started(&self) { let epoch = self.state.fetch_and(!1, Ordering::AcqRel) & !1; self.command_epoch.store(epoch, Ordering::Release); }
    fn finished(&self) -> Option<u64> {
        let epoch = self.state.load(Ordering::Acquire) & !1;
        (epoch == 0 || self.command_epoch.load(Ordering::Acquire) == epoch).then_some(epoch)
    }
    fn arm(&self, epoch: u64) { let _ = self.state.compare_exchange(epoch, epoch | 1, Ordering::AcqRel, Ordering::Acquire); }
    fn take_ready(&self) -> bool { self.state.fetch_and(!1, Ordering::AcqRel) & 1 != 0 }
    #[cfg(test)]
    fn is_ready(&self) -> bool { self.state.load(Ordering::Acquire) & 1 != 0 }
}

enum PtyWrite {
    Input(Vec<u8>),
    Reply(Vec<u8>),
    Paste(Vec<u8>, oneshot::Sender<bool>),
}

pub struct Inner {
    screen: mpsc::Sender<ScreenMsg>,
    size: std::sync::Mutex<PtySize>,
    master: std::sync::Mutex<Box<dyn MasterPty + Send>>,
    to_pty: mpsc::Sender<PtyWrite>,
    child_pid: Option<i32>,
    fill_file: Option<std::path::PathBuf>,
    fill_ack: std::sync::Mutex<Option<(String, mpsc::Sender<bool>)>>,
    prompt: Arc<ShellPrompt>,
    exited: watch::Sender<Option<i32>>,
}

impl Inner {
    fn publish(&self, bytes: &[u8]) {
        let _ = self.screen.send(ScreenMsg::Feed(bytes.to_vec()));
    }

    async fn attach(&self, history: bool) -> Option<Attachment> {
        let (tx, rx) = oneshot::channel();
        self.screen
            .send(ScreenMsg::Attach {
                history,
                reply: tx,
            })
            .ok()?;
        let (bus, restore, history) = rx.await.ok()?;
        Some(Attachment {
            rx: bus,
            restore,
            history,
            size: *self.size.lock().unwrap(),
        })
    }

    fn write_to_pty(&self, bytes: Vec<u8>) {
        let _ = self.to_pty.send(PtyWrite::Input(bytes));
    }

    fn reply_to_pty(&self, bytes: Vec<u8>) {
        let _ = self.to_pty.send(PtyWrite::Reply(bytes));
    }

    fn resize(&self, cols: u16, rows: u16) -> Result<()> {
        if cols == 0 || rows == 0 {
            return Ok(()); // Some clients report zero when minimized. Applying that size would break the TUI.
        }
        let size = PtySize {
            rows,
            cols,
            pixel_width: 0,
            pixel_height: 0,
        };
        //
        if *self.size.lock().unwrap() == size {
            return Ok(());
        }
        *self.size.lock().unwrap() = size;
        let _ = self.screen.send(ScreenMsg::Resize { cols, rows });
        self.master
            .lock()
            .unwrap()
            .resize(size)
            .context("Failed to resize PTY")
    }
}

pub struct Host {
    inner: Arc<Inner>,
    exited_rx: watch::Receiver<Option<i32>>,
    pub(crate) child_pid: Option<u32>,
    child_birth: Option<String>,
    native_scope: Option<String>,
}

impl Host {
    ///
    pub fn spawn(
        command: CommandBuilder,
        size: PtySize,
        screen: ScreenFactory,
        shell_events: Option<mpsc::Sender<crate::report::Update>>,
        foreground: Option<ForegroundProbe>,
    ) -> Result<Self> {
        let fill_file = command.get_env("TEXO_SHELL_FILL_FILE").map(std::path::PathBuf::from);
        let pair = native_pty_system().openpty(size).context("Failed to open PTY")?;

        let mut child = pair
            .slave
            .spawn_command(command)
            .context("Failed to start child process in PTY")?;
        let child_pid = child.process_id().map(|pid| pid as i32);
        // Capture before the wait thread can reap this child and release its PID.
        let child_birth=child_pid.and_then(|pid|texo_processes::process_identity(pid as u32));
        drop(pair.slave);

        let reader = pair
            .master
            .try_clone_reader()
            .context("Failed to clone PTY reader")?;
        let writer = pair.master.take_writer().context("Failed to obtain PTY writer")?;

        let (to_pty, from_clients) = mpsc::channel::<PtyWrite>();
        let (exited, exited_rx) = watch::channel(None);
        let screen_tx = spawn_screen_thread_with_writer(screen, Some(to_pty.clone()))?;

        let inner = Arc::new(Inner {
            screen: screen_tx,
            size: std::sync::Mutex::new(size),
            master: std::sync::Mutex::new(pair.master),
            to_pty,
            child_pid,
            fill_file,
            fill_ack: std::sync::Mutex::new(None),
            prompt: Arc::new(ShellPrompt::new()),
            exited,
        });

        let (eof_tx, eof_rx) = mpsc::channel::<()>();
        spawn_pty_reader(inner.clone(), reader, eof_tx, shell_events.clone())?;
        spawn_pty_writer(writer, from_clients, inner.clone())?;
        if let Some(tx) = shell_events {
            spawn_foreground_poller(inner.clone(), tx, foreground, child_pid)?;
        }

        //
        let done = inner.clone();
        std::thread::Builder::new()
            .name("child-wait".into())
            .spawn(move || {
                let code = child.wait().map(|s| s.exit_code() as i32).unwrap_or(-1);
                let _ = eof_rx.recv_timeout(EOF_GRACE);
                let (ack_tx, ack_rx) = mpsc::channel();
                if done.screen.send(ScreenMsg::Flush(ack_tx)).is_ok() {
                    let _ = ack_rx.recv_timeout(FLUSH_GRACE);
                }
                let _ = done.exited.send(Some(code));
            })
            .context("Failed to start child-wait thread")?;

        Ok(Self { inner, exited_rx, child_pid: child_pid.map(|p| p as u32), child_birth, native_scope: None })
    }

    pub(crate) fn dead(&self) -> bool { self.exited_rx.borrow().is_some() }

    /// Foreground job, rather than the internal launcher shell. A zero/missing
    /// job during shell startup must never authorize Agent input or discovery.
    pub(crate) fn active_pid(&self) -> Option<u32> {
        if self.dead() || !self.original_child() { return None; }
        let pid = self.inner.master.lock().unwrap().process_group_leader()?;
        (pid > 0 && Some(pid as u32) != self.child_pid).then_some(pid as u32)
    }

    fn original_child(&self) -> bool {
        self.child_pid.zip(self.child_birth.as_deref()).is_some_and(|(pid,birth)|
            texo_processes::process_identity(pid).as_deref()==Some(birth))
    }

    async fn wait_original_exit(&self) -> Result<()> {
        let mut exited=self.exited_rx.clone();
        tokio::time::timeout(FLUSH_GRACE+EOF_GRACE+Duration::from_secs(1),async {
            while exited.borrow().is_none() { exited.changed().await?; }
            Ok::<_,anyhow::Error>(())
        }).await.context("Claude exit and reaping are unconfirmed")?
    }

    pub(crate) fn with_native_scope(mut self, scope: String) -> Self { self.native_scope=Some(scope); self }

    /// A launcher shell and its foreground job have different process groups.
    /// Capture the job's birth identity while it still belongs to this PTY;
    /// never kill an unverified or subsequently reused foreground PID/group.
    async fn stop_foreground(&self) -> Result<()> {
        let Some(raw) = self.active_pid() else { return Ok(()); };
        let Some(birth) = texo_processes::process_identity(raw) else { return Ok(()); };
        let pid = rustix::process::Pid::from_raw(raw as i32).context("invalid foreground PID")?;
        anyhow::ensure!(self.active_pid() == Some(raw) && rustix::process::getpgid(Some(pid)).ok() == Some(pid),
            "PTY foreground identity changed; stop is unconfirmed");
        for signal in [rustix::process::Signal::TERM, rustix::process::Signal::KILL] {
            if texo_processes::process_identity(raw).as_deref() != Some(&birth) { return Ok(()); }
            match rustix::process::kill_process_group(pid, signal) {
                Ok(()) | Err(rustix::io::Errno::SRCH) => {},
                Err(error) => return Err(error.into()),
            }
            let deadline = tokio::time::Instant::now() + Duration::from_millis(400);
            while tokio::time::Instant::now() < deadline {
                if texo_processes::process_identity(raw).as_deref() != Some(&birth) { return Ok(()); }
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
        }
        anyhow::bail!("PTY foreground exit is unconfirmed")
    }

    pub(crate) async fn stop_native(&self) -> Result<()> {
        if let Some(scope)=&self.native_scope {
            let (_,remaining)=texo_processes::terminate_named_scope(texo_proto::pane::PROCESS_SCOPE_ENV,scope,&[]).await;
            anyhow::ensure!(remaining.is_empty(),"Claude associated process exit is unconfirmed; retaining the execution lock");
        }
        self.stop_foreground().await?;
        if self.dead() { return Ok(()); }
        if !self.original_child() { return self.wait_original_exit().await; }
        let pid=rustix::process::Pid::from_raw(self.child_pid.context("missing PTY child pid")? as i32)
            .context("invalid PTY child pid")?;
        // portable-pty creates this child as its own session/process-group leader.
        // Never signal an unverified group (or the owner's/client's process group).
        let mut exited=self.exited_rx.clone();
        match rustix::process::getpgid(Some(pid)) {
            Ok(group) if group==pid => {},
            Err(rustix::io::Errno::SRCH) => {
                tokio::time::timeout(FLUSH_GRACE+EOF_GRACE+Duration::from_secs(1),async {
                    while exited.borrow().is_none() { exited.changed().await?; }
                    Ok::<_,anyhow::Error>(())
                }).await.context("Claude exit and reaping are unconfirmed")??;
                return Ok(());
            },
            _=>anyhow::bail!("Claude PTY process group identity changed"),
        }
        for signal in [rustix::process::Signal::TERM, rustix::process::Signal::KILL] {
            if !self.original_child() { return self.wait_original_exit().await; }
            match rustix::process::kill_process_group(pid,signal) {
                Ok(()) | Err(rustix::io::Errno::SRCH) => {},
                Err(e) => return Err(e.into()),
            }
            let wait=async {
                loop {
                    if exited.borrow().is_some() { return Ok::<_,anyhow::Error>(()); }
                    exited.changed().await?;
                }
            };
            let timeout=if signal==rustix::process::Signal::TERM { Duration::from_secs(1) } else { FLUSH_GRACE+EOF_GRACE+Duration::from_secs(1) };
            if let Ok(result)=tokio::time::timeout(timeout,wait).await { return result; }
        }
        anyhow::bail!("Claude PTY process exit is unconfirmed; retaining the execution lock")
    }

    pub(crate) fn input(&self, bytes: Vec<u8>) { self.inner.write_to_pty(bytes); }

    pub(crate) async fn capture(&self, styled: bool, history: bool) -> Result<(String, (u16, u16))> {
        let (reply, receive) = oneshot::channel();
        self.inner.screen.send(ScreenMsg::Capture { styled, history, reply })?;
        receive.await?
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
                        tracing::warn!("Rejected session host connection: {e:#}");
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

fn spawn_screen_thread_with_writer(factory: ScreenFactory, writer: Option<mpsc::Sender<PtyWrite>>) -> Result<mpsc::Sender<ScreenMsg>> {
    let (tx, rx) = mpsc::channel::<ScreenMsg>();
    std::thread::Builder::new()
        .name("screen".into())
        .spawn(move || {
            let mut screen = factory();
            if let Some(writer)=writer { screen.set_pty_writer(Box::new(move |bytes| { let _ = writer.send(PtyWrite::Reply(bytes)); })); }
            let (bus, _) = broadcast::channel(BROADCAST_DEPTH);
            while let Ok(msg) = rx.recv() {
                match msg {
                    ScreenMsg::Capture { styled, history, reply } => { let _ = reply.send(screen.capture(styled, history)); }
                    ScreenMsg::Feed(bytes) => {
                        let bytes=screen.feed_for_viewers(bytes);
                        if !bytes.is_empty() { let _ = bus.send(Chunk::Output(Arc::from(bytes.as_slice()))); }
                    }
                    ScreenMsg::Resize { cols, rows } => {
                        screen.resize(cols, rows);
                        //
                        //
                        //
                        let repaint = screen.restore_bytes();
                        if !repaint.is_empty() {
                            let _ = bus.send(Chunk::Snapshot(Arc::from(repaint.as_slice())));
                        }
                    }
                    ScreenMsg::Attach { history, reply } => {
                        let subscriber = bus.subscribe();
                        let history = if history {
                            screen.history_bytes()
                        } else {
                            Vec::new()
                        };
                        let restore = screen.restore_bytes();
                        let _ = reply.send((subscriber, restore, history));
                    }
                    ScreenMsg::PromptReady(prompt, epoch) => prompt.arm(epoch),
                    ScreenMsg::PasteMode(reply) => { let _ = reply.send(screen.bracketed_paste()); }
                    ScreenMsg::Flush(ack) => {
                        let _ = ack.send(());
                    }
                }
            }
        })
        .context("Failed to start screen thread")?;
    Ok(tx)
}

fn spawn_pty_reader(
    inner: Arc<Inner>,
    mut reader: Box<dyn Read + Send>,
    eof: mpsc::Sender<()>,
    shell_events: Option<mpsc::Sender<crate::report::Update>>,
) -> Result<()> {
    std::thread::Builder::new()
        .name("pty-reader".into())
        .spawn(move || {
            let mut buf = vec![0u8; READ_CHUNK];
            let mut scanner = crate::shell::TerminalScanner::default();
            let mut visible = Vec::new();
            loop {
                match reader.read(&mut buf) {
                    Ok(0) => break,
                    Ok(n) => {
                        let chunk = &buf[..n];
                        if let Some(tx) = &shell_events {
                            visible.clear();
                            let mut prompt_finished = None;
                            let mut events = Vec::new();
                            scanner.process(chunk, &mut visible,
                                |event| {
                                    if let crate::shell::ShellEvent::PasteAcknowledged { nonce, accepted } = &event {
                                        let mut pending = inner.fill_ack.lock().unwrap();
                                        if pending.as_ref().is_some_and(|(expected, _)| expected == nonce)
                                            && let Some((_, reply)) = pending.take() { let _ = reply.send(*accepted); }
                                        return;
                                    }
                                    match &event {
                                        crate::shell::ShellEvent::CommandStarted | crate::shell::ShellEvent::Command(_) => { inner.prompt.started(); prompt_finished = None; },
                                        crate::shell::ShellEvent::CommandFinished { .. } => prompt_finished = inner.prompt.finished(),
                                        _ => {}
                                    }
                                    events.push(event);
                                },
                                || inner.reply_to_pty(crate::program_status::REPLY.to_vec()));
                            if !visible.is_empty() { inner.publish(&visible); }
                            // Mode changes and readiness are published on the screen's FIFO.
                            if let Some(epoch) = prompt_finished { let _ = inner.screen.send(ScreenMsg::PromptReady(inner.prompt.clone(), epoch)); }
                            for event in events { let _ = tx.send(crate::report::Update::State(event)); }
                        } else { inner.publish(chunk); }
                    }
                    Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
                    Err(_) => break, // A PTY master read error is normal after the child exits.
                }
            }
            let mut tail = Vec::new();
            if let Some(tx) = &shell_events && scanner.reported_program() {
                if let Some(event) = scanner.process_exit() {
                    let _ = tx.send(crate::report::Update::State(event));
                }
                crate::report::flush_program(tx);
            }
            scanner.finish(&mut tail);
            if !tail.is_empty() { inner.publish(&tail); }
            let _ = eof.send(());
        })
        .context("Failed to start pty-reader thread")?;
    Ok(())
}

pub type ForegroundProbe = Box<dyn Fn() -> Foreground + Send>;

///
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct Foreground {
    pub program: Option<String>,
    pub cwd: Option<std::path::PathBuf>,
}

///
///
fn spawn_foreground_poller(
    inner: Arc<Inner>,
    tx: mpsc::Sender<crate::report::Update>,
    probe: Option<ForegroundProbe>,
    child_pid: Option<i32>,
) -> Result<()> {
    std::thread::Builder::new()
        .name("foreground".into())
        .spawn(move || {
            let mut last = Foreground::default();
            loop {
                std::thread::sleep(crate::foreground::POLL_INTERVAL);

                if inner.exited.borrow().is_some() {
                    return;
                }

                let current = match &probe {
                    Some(probe) => probe(),
                    None => {
                        let leader = inner.master.lock().unwrap().process_group_leader();
                        Foreground {
                            program: leader.and_then(crate::foreground::program_name),
                            cwd: child_pid.and_then(crate::foreground::cwd),
                        }
                    }
                };
                // A managed pane relay reports its own inner foreground and cwd.
                if probe.is_some()
                    && matches!(current.program.as_deref(), Some("texo-session" | "texo"))
                {
                    continue;
                }
                if current.program != last.program {
                    let _ = tx.send(crate::report::Update::Foreground(current.program.clone()));
                }
                if let Some(cwd) = &current.cwd
                    && current.cwd != last.cwd
                {
                    let _ = tx.send(crate::report::Update::Cwd(cwd.clone()));
                }
                last = Foreground {
                    program: current.program,
                    cwd: current.cwd.or(last.cwd),
                };
            }
        })
        .context("Failed to start foreground thread")?;
    Ok(())
}

fn stage_shell_fill(path: &std::path::Path, nonce: &str, command: &[u8]) -> std::io::Result<()> {
    use std::os::unix::fs::OpenOptionsExt;
    let temporary = path.with_extension(format!("{nonce}.tmp"));
    let result = (|| {
        let mut file = std::fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(&temporary)?;
        file.write_all(nonce.as_bytes())?; file.write_all(b"\n")?; file.write_all(command)?;
        file.flush()?; std::fs::rename(&temporary, path)
    })();
    if result.is_err() { let _ = std::fs::remove_file(temporary); }
    result
}

fn spawn_pty_writer(mut writer: Box<dyn Write + Send>, rx: mpsc::Receiver<PtyWrite>, inner: Arc<Inner>) -> Result<()> {
    let inner = Arc::downgrade(&inner);
    std::thread::Builder::new().name("pty-writer".into()).spawn(move || {
        let mut sequence = 0u64;
        while let Ok(request) = rx.recv() {
            let Some(inner) = inner.upgrade() else { break; };
            match request {
                PtyWrite::Input(bytes) => {
                    if !bytes.is_empty() { inner.prompt.input(); }
                    if writer.write_all(&bytes).and_then(|_| writer.flush()).is_err() { break; }
                }
                PtyWrite::Reply(bytes) => {
                    if writer.write_all(&bytes).and_then(|_| writer.flush()).is_err() { break; }
                }
                PtyWrite::Paste(command, reply) => {
                    let (tx, rx) = mpsc::channel();
                    let mode = inner.screen.send(ScreenMsg::PasteMode(tx)).is_ok()
                        && rx.recv_timeout(Duration::from_millis(500)).unwrap_or(false);
                    let root_foreground = inner.child_pid.is_some_and(|pid| {
                        inner.master.lock().unwrap().process_group_leader() == Some(pid)
                            && crate::foreground::program_name(pid).is_some_and(|name| matches!(name.as_str(), "zsh" | "bash" | "sh" | "fish" | "dash" | "ksh"))
                    });
                    let text = std::str::from_utf8(&command).ok();
                    let valid = text.is_some_and(|text| !text.trim().is_empty() && text.len() <= 8192
                        && !text.chars().any(|c| c.is_control() && c != '\n' && c != '\t'));
                    let allowed = mode && root_foreground && valid && inner.prompt.take_ready();
                    let accepted = if allowed && let Some(path) = &inner.fill_file {
                        sequence = sequence.wrapping_add(1);
                        let nonce = format!("{:x}{:x}{sequence:x}", std::process::id(), texo_proto::now_millis());
                        let (ack_tx, ack_rx) = mpsc::channel();
                        *inner.fill_ack.lock().unwrap() = Some((nonce.clone(), ack_tx));
                        let staged = stage_shell_fill(path, &nonce, &command);
                        // Only the editor widget trigger is sent as terminal input. Even
                        // a stale C/D cannot inject a command's embedded LF into a program.
                        let written = staged.is_ok() && writer.write_all(b"\x1b[777~").and_then(|_| writer.flush()).is_ok();
                        let result = if written { ack_rx.recv_timeout(Duration::from_secs(2)).ok() } else { None };
                        *inner.fill_ack.lock().unwrap() = None;
                        let _ = std::fs::remove_file(path);
                        match result { Some(accepted) => accepted, None => { drop(reply); continue; } }
                    } else { false };
                    let _ = reply.send(accepted);
                }
            }
        }
    }).context("Failed to start pty-writer thread")?;
    Ok(())
}

async fn serve_client(
    inner: Arc<Inner>,
    mut exited: watch::Receiver<Option<i32>>,
    stream: UnixStream,
    guard:Option<Arc<crate::admission::Connection>>,
) -> Result<()> {
    let (mut rd, mut wr) = stream.into_split();

    let Some(att) = inner.attach(true).await else {
        return Ok(()); // The screen thread has exited and the session is shutting down.
    };

    send(
        &mut wr,
        &HostFrame::Size {
            cols: att.size.cols,
            rows: att.size.rows,
        },
    )
    .await?;
    if !att.history.is_empty() {
        send(&mut wr, &HostFrame::History(att.history)).await?;
    }
    if !att.restore.is_empty() {
        send(&mut wr, &HostFrame::Restore(att.restore)).await?;
    }

    let (paste_tx, mut paste_rx) = tokio::sync::mpsc::unbounded_channel();
    tokio::select! {
        result = read_from_client(&inner, &mut rd,guard.as_deref(), paste_tx) => result,
        result = write_to_client(&inner, &mut wr, att.rx, &mut exited, &mut paste_rx) => result,
    }
}

async fn read_from_client(
    inner: &Arc<Inner>,
    rd: &mut tokio::net::unix::OwnedReadHalf,
    guard:Option<&crate::admission::Connection>,
    paste_tx: tokio::sync::mpsc::UnboundedSender<bool>,
) -> Result<()> {
    let mut pending = Vec::new();
    let mut buf = vec![0u8; 16 * 1024];
    loop {
        let n = rd.read(&mut buf).await.context("Failed to read client")?;
        if n == 0 {
            return Ok(()); // Treat an abrupt client disconnect as a detach.
        }
        if let Some(guard)=guard {guard.check()?;}
        pending.extend_from_slice(&buf[..n]);
        loop {
            match drain_frames(inner, &mut pending)? {
                ClientOutcome::Continue => break,
                ClientOutcome::Detach => return Ok(()),
                ClientOutcome::Paste(command) => {
                    let (tx, rx) = oneshot::channel();
                    inner.to_pty.send(PtyWrite::Paste(command, tx)).context("终端写入通道已关闭")?;
                    let accepted = rx.await.context("命令填回结果尚未确认")?;
                    let _ = paste_tx.send(accepted);
                }
            }
        }
    }
}

async fn write_to_client(
    inner: &Arc<Inner>,
    wr: &mut tokio::net::unix::OwnedWriteHalf,
    mut rx: broadcast::Receiver<Chunk>,
    exited: &mut watch::Receiver<Option<i32>>,
    paste_rx: &mut tokio::sync::mpsc::UnboundedReceiver<bool>,
) -> Result<()> {
    loop {
        tokio::select! {
            Some(accepted) = paste_rx.recv() => { send(wr, &HostFrame::ShellCommandPasted(accepted)).await?; }
            msg = rx.recv() => {
                match msg {
                    Ok(chunk) => send(wr, &chunk.into_frame()).await?,
                    Err(broadcast::error::RecvError::Lagged(dropped)) => {
                        tracing::warn!("Client is {dropped} frames behind; resending snapshot");
                        let Some(fresh) = inner.attach(false).await else { return Ok(()) };
                        rx = fresh.rx;
                        send(wr, &HostFrame::Restore(fresh.restore)).await?;
                    }
                    Err(broadcast::error::RecvError::Closed) => return Ok(()),
                }
            }
            _ = exited.changed() => {
                let code = *exited.borrow_and_update();
                if let Some(code) = code {
                    drain_remaining(inner, wr, &mut rx).await?;
                    send(wr, &HostFrame::Exited { code }).await?;
                    let _ = wr.flush().await;
                    return Ok(());
                }
            }
        }
    }
}

///
async fn drain_remaining(
    inner: &Arc<Inner>,
    wr: &mut tokio::net::unix::OwnedWriteHalf,
    rx: &mut broadcast::Receiver<Chunk>,
) -> Result<()> {
    loop {
        match rx.try_recv() {
            Ok(chunk) => send(wr, &chunk.into_frame()).await?,
            Err(broadcast::error::TryRecvError::Lagged(dropped)) => {
                tracing::warn!("Client is {dropped} frames behind during shutdown; resending snapshot");
                let Some(fresh) = inner.attach(false).await else { return Ok(()) };
                *rx = fresh.rx;
                send(wr, &HostFrame::Restore(fresh.restore)).await?;
            }
            Err(_) => return Ok(()),
        }
    }
}

enum ClientOutcome {
    Paste(Vec<u8>),
    Continue,
    Detach,
}

fn drain_frames(inner: &Arc<Inner>, pending: &mut Vec<u8>) -> Result<ClientOutcome> {
    let mut consumed = 0;
    let outcome = loop {
        match ClientFrame::decode(&pending[consumed..])? {
            None => break ClientOutcome::Continue,
            Some((frame, n)) => {
                consumed += n;
                match frame {
                    ClientFrame::Input(bytes) => inner.write_to_pty(bytes),
                    ClientFrame::PasteShellCommand(command) => break ClientOutcome::Paste(command),
                    ClientFrame::Resize { cols, rows } => inner.resize(cols, rows)?,
                    ClientFrame::Detach => break ClientOutcome::Detach,
                    ClientFrame::ProbeAgentInput { .. } => {
                        anyhow::bail!("agent input upload requires a stream host")
                    }
                }
            }
        }
    };
    pending.drain(..consumed);
    Ok(outcome)
}

async fn send(wr: &mut tokio::net::unix::OwnedWriteHalf, frame: &HostFrame) -> Result<()> {
    wr.write_all(&frame.to_bytes())
        .await
        .context("Failed to write client")
}

#[cfg(test)]
mod identity_tests {
    use super::*;
    fn sleeper(seconds:&str) -> Host {
        let mut command=CommandBuilder::new("/bin/sh");
        command.args(["-c",&format!("sleep {seconds}")]);
        Host::spawn(command,PtySize {cols:80,rows:24,pixel_width:0,pixel_height:0},
            Box::new(||Box::new(crate::screen::RawTail::default())),None,None).unwrap()
    }

    #[tokio::test]
    async fn a_reused_group_leader_pid_never_receives_the_original_childs_stop() {
        let mut original=sleeper("0.4");
        tokio::time::sleep(Duration::from_millis(50)).await;
        let unrelated=sleeper("30");
        assert_ne!(original.child_birth,unrelated.child_birth);
        // Deterministically simulate PID reuse while the old output is draining.
        original.child_pid=unrelated.child_pid;
        assert!(!original.dead());
        original.stop_native().await.unwrap();
        assert!(original.dead());
        assert!(unrelated.original_child(),"reused PID/group belongs to another live child");
        unrelated.stop_native().await.unwrap();
    }
}

#[cfg(test)]
mod shell_paste_tests {
    use super::*;
    use crate::shell::ShellEvent;

    #[tokio::test]
    async fn program_records_from_a_real_pty_retain_only_results_at_eof() {
        let mut command = CommandBuilder::new("/bin/sh");
        command.args(["-c", r"printf '\033]7501;state=working:app=build\007\033]7501;state=done:id=test:msg=b2s=\007'"]);
        let (tx, rx) = mpsc::channel();
        let _host = Host::spawn(command, PtySize { rows: 24, cols: 80, pixel_width: 0, pixel_height: 0 },
            Box::new(|| Box::new(crate::vt::GhosttyScreen::new(80,24).unwrap())), Some(tx), None).unwrap();
        let mut last = Vec::new();
        let mut saw_parent = false;
        loop {
            match rx.recv_timeout(Duration::from_secs(3)).unwrap() {
                crate::report::Update::State(ShellEvent::Program { records, .. }) => {
                    saw_parent |= records.iter().any(|r| r.inherited_app.as_deref() == Some("build"));
                    last = records;
                }
                crate::report::Update::Flush(ack) => { ack.send(()).unwrap(); break; }
                _ => {}
            }
        }
        assert!(saw_parent);
        assert_eq!(last.len(), 1);
        assert_eq!(last[0].id, "test");
        assert_eq!(last[0].msg.as_deref(), Some("ok"));
        assert!(last[0].inherited_app.is_none());
    }

    #[tokio::test]
    async fn native_query_replies_preserve_shell_prompt_readiness() {
        let mut command = CommandBuilder::new("/bin/sh");
        command.args(["-c", "stty -echo; printf 'query-ready\\n'; IFS= read -r line; test -n \"$line\" && printf 'query-received\\n'; sleep 30"]);
        let host = Host::spawn(command, PtySize { rows:24, cols:80, pixel_width:0, pixel_height:0 },
            Box::new(|| Box::new(crate::vt::GhosttyScreen::answering(80,24).unwrap())), None, None).unwrap();
        let mut attachment = host.inner.attach(false).await.unwrap();
        let mut output = attachment.restore;
        async fn until(rx: &mut broadcast::Receiver<Chunk>, output: &mut Vec<u8>, marker: &[u8]) {
            while !output.windows(marker.len()).any(|part| part == marker) {
                let chunk = rx.recv().await.unwrap();
                let bytes = match chunk { Chunk::Output(bytes) | Chunk::Snapshot(bytes) => bytes };
                output.extend_from_slice(&bytes);
            }
        }
        tokio::time::timeout(Duration::from_secs(3), until(&mut attachment.rx, &mut output, b"query-ready")).await.unwrap();
        host.inner.prompt.arm(0);
        host.inner.publish(b"\x1b[6n");
        let (tx, flushed) = mpsc::channel();
        host.inner.screen.send(ScreenMsg::Flush(tx)).unwrap();
        flushed.recv_timeout(Duration::from_secs(1)).unwrap();
        // Finish the child's line only after the owner has enqueued its CPR reply.
        host.inner.to_pty.send(PtyWrite::Reply(b"\n".to_vec())).unwrap();
        let observed = tokio::time::timeout(Duration::from_secs(3),
            until(&mut attachment.rx, &mut output, b"query-received")).await;
        let ready = host.inner.prompt.is_ready();
        host.stop_native().await.unwrap();
        observed.expect("native owner reply must reach the PTY exactly through its writer");
        assert!(ready, "terminal query replies are not user input and must preserve prompt readiness");
    }

    #[test]
    fn stale_prompt_and_delayed_screen_message_cannot_rearm_after_input() {
        let prompt = ShellPrompt::new();
        let initial = prompt.finished().unwrap(); prompt.arm(initial);
        assert!(prompt.is_ready());
        prompt.input();
        assert!(prompt.finished().is_none(), "old D without a new C cannot arm input");
        prompt.arm(initial); assert!(!prompt.is_ready());
        prompt.started(); let current = prompt.finished().unwrap();
        prompt.input(); prompt.arm(current); assert!(!prompt.is_ready());
        prompt.started(); prompt.arm(prompt.finished().unwrap());
        assert!(prompt.is_ready());
    }

    #[tokio::test]
    async fn guarded_multiline_paste_waits_for_enter_and_refuses_prior_input() {
        if !std::path::Path::new("/bin/zsh").exists() { return; }
        let path = std::env::temp_dir().join(format!("texo-paste-{}-{}", std::process::id(), texo_proto::now_millis()));
        let fill = path.with_extension("fill");
        let mut command = CommandBuilder::new("/bin/zsh"); command.args(["-f", "-i"]);
        command.env("TEXO_SHELL_FILL_FILE", &fill);
        let (tx, rx) = mpsc::channel();
        let host = Host::spawn(command, PtySize { rows:24, cols:80, pixel_width:0,pixel_height:0 },
            Box::new(|| Box::new(crate::vt::GhosttyScreen::new(80,24).unwrap())), Some(tx), None).unwrap();
        let scripts = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("src/shell-integration");
        host.inner.write_to_pty(format!("source {}; source {}\n", texo_proto::sh_quote(&scripts.join("command.sh").to_string_lossy()), texo_proto::sh_quote(&scripts.join("zsh.sh").to_string_lossy())).into_bytes());
        loop { if matches!(rx.recv_timeout(Duration::from_secs(3)).unwrap(), crate::report::Update::State(ShellEvent::CommandFinished { .. })) { break; } }
        host.inner.write_to_pty(b"printf '\\033]7501;?\\007'\n".to_vec());
        loop { if matches!(rx.recv_timeout(Duration::from_secs(3)).unwrap(), crate::report::Update::State(ShellEvent::CommandFinished { .. })) { break; } }
        // ZLE enables paste mode after precmd reports Idle; wait for the actual
        // editor rather than equating a broker status report with readiness.
        let deadline = std::time::Instant::now() + Duration::from_secs(3);
        loop {
            let (tx, mode) = mpsc::channel(); host.inner.screen.send(ScreenMsg::PasteMode(tx)).unwrap();
            if mode.recv_timeout(Duration::from_secs(1)).unwrap() && host.inner.prompt.is_ready() { break; }
            assert!(std::time::Instant::now() < deadline, "root editor did not become ready");
            std::thread::sleep(Duration::from_millis(2));
        }
        let text = format!("touch {}\nprintf pasted", texo_proto::sh_quote(&path.to_string_lossy()));
        let (tx, ack) = oneshot::channel(); host.inner.to_pty.send(PtyWrite::Paste(text.into_bytes(), tx)).unwrap();
        assert!(ack.await.unwrap(), "idle root shell must accept literal paste");
        assert!(!path.exists(), "paste must not execute the embedded newline");
        host.inner.write_to_pty(b"\n".to_vec());
        loop { if matches!(rx.recv_timeout(Duration::from_secs(3)).unwrap(), crate::report::Update::State(ShellEvent::CommandFinished { .. })) { break; } }
        assert!(path.exists(), "explicit Enter executes the filled command");
        host.inner.write_to_pty(b"sleep 1\n".to_vec());
        let (tx, ack) = oneshot::channel(); host.inner.to_pty.send(PtyWrite::Paste(b"echo must-not-reach-sleep".to_vec(), tx)).unwrap();
        assert!(!ack.await.unwrap(), "queued input invalidates the prompt before paste");
        // Simulate a falsely observed prompt while root zsh is in a blocking
        // builtin, outside ZLE. Even forced stale mode/state must not send source.
        loop { if matches!(rx.recv_timeout(Duration::from_secs(3)).unwrap(), crate::report::Update::State(ShellEvent::CommandFinished { .. })) { break; } }
        host.inner.write_to_pty(b"read -r dummy\n".to_vec());
        loop { if matches!(rx.recv_timeout(Duration::from_secs(3)).unwrap(), crate::report::Update::State(ShellEvent::CommandStarted)) { break; } }
        host.inner.publish(b"\x1b[?2004h");
        let (barrier, done) = mpsc::channel(); host.inner.screen.send(ScreenMsg::Flush(barrier)).unwrap(); done.recv_timeout(Duration::from_secs(1)).unwrap();
        host.inner.prompt.arm(host.inner.prompt.finished().unwrap());
        let (tx, ack) = oneshot::channel(); host.inner.to_pty.send(PtyWrite::Paste(format!("touch {}\necho source", texo_proto::sh_quote(&path.with_extension("bad").to_string_lossy())).into_bytes(), tx)).unwrap();
        assert!(ack.await.is_err(), "no editor receipt means unknown, never success");
        assert!(!fill.exists(), "expired transient source must be removed");
        assert!(!path.with_extension("bad").exists(), "source never reaches a busy root builtin");
        host.inner.write_to_pty(b"\nexit\n".to_vec());
        let _ = std::fs::remove_file(path);
    }
}
