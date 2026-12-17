//!
//!

use std::collections::VecDeque;
use std::io::{BufRead, BufReader, Read, Write};
use std::os::unix::net::UnixStream;
use std::sync::mpsc;
use std::time::{Duration, Instant};

use texo_proto::broker::{Envelope, Request};
use texo_proto::model::{SessionState, TerminalProgress};
use texo_proto::{SessionId, paths};

use crate::shell::ShellEvent;

const CONNECT_TIMEOUT: Duration = Duration::from_millis(200);

const RETRY: Duration = Duration::from_secs(2);

const OUTBOX_MAX: usize = 8;

pub enum Update {
    Flush(mpsc::Sender<()>),
    State(ShellEvent),
    Foreground(Option<String>),
    ///
    Cwd(std::path::PathBuf),
    ///
    StreamState(SessionState),
}

///
pub fn spawn(id: SessionId) -> mpsc::Sender<Update> {
    spawn_with(id, send)
}

fn spawn_with(
    id: SessionId,
    send: impl Fn(&str) -> std::io::Result<()> + Send + 'static,
) -> mpsc::Sender<Update> {
    let (tx, rx) = mpsc::channel::<Update>();
    let _ = std::thread::Builder::new()
        .name("report".into())
        .spawn(move || {
            let mut last_sent: Option<String> = None;
            let journal = paths::root().join("shell-commands").join(format!("{id}.json"));
            let mut commands: Vec<texo_proto::model::ShellCommand> = std::fs::read(&journal).ok()
                .filter(|bytes| bytes.len() <= 1024 * 1024)
                .and_then(|bytes| serde_json::from_slice(&bytes).ok()).unwrap_or_default();
            commands.retain(texo_proto::model::ShellCommand::valid);
            commands.truncate(10);
            let mut titles = TitleGate::default();
            let mut progress = ProgressGate::default();
            let mut outbox = Outbox::default();
            let mut retry_at: Option<Instant> = None;
            loop {
                let next = earliest(earliest(titles.deadline(), progress.deadline()), retry_at);
                let (update, closed) = match next {
                    None => match rx.recv() {
                        Ok(update) => (Some(update), false),
                        Err(_) => (None, true),
                    },
                    Some(deadline) => {
                        let wait = deadline.saturating_duration_since(Instant::now());
                        match rx.recv_timeout(wait) {
                            Ok(update) => (Some(update), false),
                            Err(mpsc::RecvTimeoutError::Timeout) => (None, false),
                            Err(mpsc::RecvTimeoutError::Disconnected) => (None, true),
                        }
                    }
                };
                match update {
                    Some(Update::Flush(ack)) => {
                        outbox.flush(&mut last_sent, &send);
                        let _ = ack.send(());
                    }
                    Some(Update::State(ShellEvent::PasteAcknowledged { .. })) => {}
                    Some(Update::State(ShellEvent::Command(command))) => {
                        commands.insert(0, command);
                        commands.truncate(10);
                        if let Err(error) = persist_commands(&journal, &commands) {
                            tracing::warn!("保存 shell 命令记录失败：{error}");
                        }
                        outbox.push(OutboxKind::Commands, Request::SetShellCommands {
                            session: id.clone(), commands: commands.clone(),
                        });
                    }
                    Some(Update::State(ShellEvent::TitleChanged(title))) => {
                        titles.offer(title, Instant::now());
                    }
                    Some(Update::State(ShellEvent::Progress(value))) => {
                        if let Some(value) = progress.offer(value, Instant::now()) {
                            outbox.push(OutboxKind::Progress, progress_request(&id, value));
                        }
                    }
                    Some(update) => {
                        if matches!(update, Update::Foreground(_))
                            && let Some(value) = progress.foreground_changed(Instant::now())
                        {
                            outbox.push(OutboxKind::Progress, progress_request(&id, value));
                        }
                        let kind = match &update {
                            Update::State(ShellEvent::Program { .. }) => OutboxKind::Program,
                            Update::StreamState(_) | Update::State(_) => OutboxKind::State,
                            _ => OutboxKind::Other,
                        };
                        outbox.push(kind, request_for(&id, update));
                    }
                    None => {}
                }
                if let Some(value) = progress.take_due(Instant::now()) {
                    outbox.push(OutboxKind::Progress, progress_request(&id, value));
                }
                if let Some(title) = titles.take_due(Instant::now()) {
                    outbox.push(
                        OutboxKind::Other,
                        Request::SetSessionContentTitle {
                            session: id.clone(),
                            title: Some(title),
                        },
                    );
                }
                outbox.flush(&mut last_sent, &send);
                retry_at = (!outbox.is_empty()).then(|| Instant::now() + RETRY);
                if closed {
                    if !outbox.is_empty() {
                        tracing::debug!("Report thread shutting down with {} undelivered messages", outbox.len());
                    }
                    break;
                }
            }
        });
    tx
}

fn earliest(a: Option<Instant>, b: Option<Instant>) -> Option<Instant> {
    match (a, b) {
        (None, None) => None,
        (Some(a), Some(b)) => Some(a.min(b)),
        (Some(a), None) => Some(a),
        (None, Some(b)) => Some(b),
    }
}

///
#[derive(Default)]
struct Outbox {
    items: VecDeque<(OutboxKind, Request)>,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum OutboxKind {
    Program,
    Commands,
    State,
    Progress,
    Other,
}

impl Outbox {
    fn push(&mut self, kind: OutboxKind, request: Request) {
        if kind != OutboxKind::Other {
            self.items.retain(|(old, _)| *old != kind);
        }
        if self.items.len() >= OUTBOX_MAX {
            self.items.pop_front();
        }
        self.items.push_back((kind, request));
    }

    fn is_empty(&self) -> bool {
        self.items.is_empty()
    }

    fn len(&self) -> usize {
        self.items.len()
    }

    fn flush<F: Fn(&str) -> std::io::Result<()>>(&mut self, last: &mut Option<String>, send: &F) {
        while let Some((_, request)) = self.items.front() {
            if send_once(request.clone(), last, &send) {
                self.items.pop_front();
            } else {
                break;
            }
        }
    }
}

fn request_for(id: &SessionId, update: Update) -> Request {
    match update {
        Update::Flush(_) => unreachable!("handled by the reporter"),
        Update::State(ShellEvent::Command(command)) => Request::SetShellCommands {
            session: id.clone(), commands: vec![command],
        },
        Update::State(ShellEvent::TitleChanged(title)) => Request::SetSessionContentTitle {
            session: id.clone(),
            title: Some(title),
        },
        Update::State(ShellEvent::Progress(progress)) => progress_request(id, progress),
        Update::State(ShellEvent::Program { state, active, records, .. }) => Request::SetSessionState {
            program_records: Some(records),
            source: if active { texo_proto::broker::StatusSource::Program } else { texo_proto::broker::StatusSource::Shell },
            session: id.clone(), state,
        },
        Update::State(event) => Request::SetSessionState {
            program_records: None,
            source: texo_proto::broker::StatusSource::Shell,
            session: id.clone(),
            state: state_for(event),
        },
        Update::Foreground(program) => Request::SetSessionForeground {
            session: id.clone(),
            program,
        },
        Update::Cwd(cwd) => Request::SetSessionCwd {
            session: id.clone(),
            cwd,
        },
        Update::StreamState(state) => Request::SetSessionState {
            program_records: None,
            source: texo_proto::broker::StatusSource::Explicit,
            session: id.clone(),
            state,
        },
    }
}

fn progress_request(id: &SessionId, progress: Option<TerminalProgress>) -> Request {
    Request::SetSessionProgress { session: id.clone(), progress }
}

const PROGRESS_INTERVAL: Duration = Duration::from_secs(1);
const PROGRESS_STALE: Duration = Duration::from_secs(3);

///
///
#[derive(Default)]
struct ProgressGate {
    sent: Option<TerminalProgress>,
    sent_at: Option<Instant>,
    pending: Option<TerminalProgress>,
    reported_at: Option<Instant>,
    expires_at: Option<Instant>,
}

impl ProgressGate {
    fn offer(&mut self, progress: Option<TerminalProgress>, now: Instant) -> Option<Option<TerminalProgress>> {
        self.expires_at = None;
        self.reported_at = progress.is_some().then_some(now);
        if progress == self.sent {
            self.pending = None;
            return None;
        }
        let same_state = matches!((progress, self.sent), (Some(new), Some(old)) if new.state == old.state);
        if same_state && self.sent_at.is_some_and(|at| now < at + PROGRESS_INTERVAL) {
            self.pending = progress;
            return None;
        }
        Some(self.send(progress, now))
    }

    fn foreground_changed(&mut self, now: Instant) -> Option<Option<TerminalProgress>> {
        if self.pending.or(self.sent).is_none() {
            return None;
        }
        if self.reported_at.is_some_and(|at| now < at + PROGRESS_STALE) {
            self.expires_at = Some(now + PROGRESS_STALE);
            return None;
        }
        Some(self.send(None, now))
    }

    fn deadline(&self) -> Option<Instant> {
        let pending = self.pending.and(self.sent_at).map(|at| at + PROGRESS_INTERVAL);
        earliest(pending, self.expires_at)
    }

    fn take_due(&mut self, now: Instant) -> Option<Option<TerminalProgress>> {
        if self.expires_at.is_some_and(|at| now >= at) {
            return Some(self.send(None, now));
        }
        let at = self.sent_at? + PROGRESS_INTERVAL;
        if now < at {
            return None;
        }
        let progress = self.pending.take()?;
        Some(self.send(Some(progress), now))
    }

    fn send(&mut self, progress: Option<TerminalProgress>, now: Instant) -> Option<TerminalProgress> {
        self.sent = progress;
        self.sent_at = Some(now);
        self.pending = None;
        self.expires_at = None;
        if progress.is_none() {
            self.reported_at = None;
        }
        progress
    }
}

///
///
#[derive(Default)]
struct TitleGate {
    pending: Option<PendingTitle>,
}

struct PendingTitle {
    title: String,
    burst_start: Instant,
    last_change: Instant,
}

const TITLE_SETTLE: Duration = Duration::from_millis(1500);
const TITLE_MAX_WAIT: Duration = Duration::from_secs(10);

impl TitleGate {
    fn offer(&mut self, title: String, now: Instant) {
        match &mut self.pending {
            Some(pending) if pending.title == title => {}
            Some(pending) => {
                pending.title = title;
                pending.last_change = now;
            }
            None => {
                self.pending = Some(PendingTitle {
                    title,
                    burst_start: now,
                    last_change: now,
                });
            }
        }
    }

    fn deadline(&self) -> Option<Instant> {
        self.pending
            .as_ref()
            .map(|p| (p.last_change + TITLE_SETTLE).min(p.burst_start + TITLE_MAX_WAIT))
    }

    fn take_due(&mut self, now: Instant) -> Option<String> {
        let deadline = self.deadline()?;
        if now < deadline {
            return None;
        }
        self.pending.take().map(|p| p.title)
    }
}

///
///
///
///
///
fn send_once(
    request: Request,
    last: &mut Option<String>,
    send: impl Fn(&str) -> std::io::Result<()>,
) -> bool {
    let line = match serde_json::to_string(&Envelope::new(1, request)) {
        Ok(line) => line,
        Err(e) => {
            tracing::debug!("Failed to serialize report: {e}");
            return false;
        }
    };
    if last.as_deref() == Some(line.as_str()) {
        return true;
    }
    match send(&line) {
        Ok(()) => {
            *last = Some(line);
            true
        }
        Err(e) => {
            tracing::debug!("Report failed (broker unavailable?): {e}");
            false
        }
    }
}

fn state_for(event: ShellEvent) -> SessionState {
    match event {
        ShellEvent::Program { state, .. } => state,
        ShellEvent::Command(_) | ShellEvent::CommandStarted => SessionState::Busy { what: None },
        ShellEvent::CommandFinished { .. } => SessionState::Idle,
        ShellEvent::TitleChanged(_) => SessionState::Idle,
        ShellEvent::Progress(_) | ShellEvent::PasteAcknowledged { .. } => SessionState::Idle,
    }
}

/// Atomic private journal: the host can record while the broker is unavailable.
fn persist_commands(path: &std::path::Path, commands: &[texo_proto::model::ShellCommand]) -> std::io::Result<()> {
    use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};
    let parent = path.parent().ok_or_else(|| std::io::Error::other("命令记录路径无效"))?;
    std::fs::DirBuilder::new().recursive(true).mode(0o700).create(parent)?;
    let temporary = path.with_extension(format!("{}.tmp", std::process::id()));
    let result = (|| {
        let mut file = std::fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(&temporary)?;
        let bytes = serde_json::to_vec(commands)?;
        file.write_all(&bytes)?;
        file.sync_all()?;
        std::fs::rename(&temporary, path)?;
        std::fs::File::open(parent)?.sync_all()
    })();
    if result.is_err() { let _ = std::fs::remove_file(temporary); }
    result
}

fn send(line: &str) -> std::io::Result<()> {
    let socket = paths::broker_socket();
    let mut stream = connect(&socket)?;
    stream.write_all(line.as_bytes())?;
    stream.write_all(b"\n")?;
    stream.flush()?;
    // Wait on the reporting thread only. Separate sockets otherwise let an
    // older update reach the broker after a newer replacement or clear.
    stream.set_read_timeout(Some(CONNECT_TIMEOUT))?;
    let mut line = String::new();
    BufReader::new(stream.take(8192)).read_line(&mut line)?;
    let reply: Envelope<texo_proto::broker::Response> = serde_json::from_str(&line)?;
    // A permanent rejection (e.g. an older broker) cannot be fixed by retrying
    // the same request. Leave the queue free for subsequent supported reports.
    if let texo_proto::broker::Response::Error { message } = reply.body {
        tracing::debug!("Broker declined report: {message}");
    }
    Ok(())
}

/// Drain queued terminal results while the child exit is still being observed.
pub fn flush_program(tx: &mpsc::Sender<Update>) {
    let (ack, receipt) = mpsc::channel();
    if tx.send(Update::Flush(ack)).is_ok() { let _ = receipt.recv_timeout(CONNECT_TIMEOUT * 2); }
}

fn connect(socket: &std::path::Path) -> std::io::Result<UnixStream> {
    let stream = UnixStream::connect(socket)?;
    stream.set_write_timeout(Some(CONNECT_TIMEOUT))?;
    Ok(stream)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_started_command_reads_as_busy() {
        assert_eq!(
            state_for(ShellEvent::CommandStarted),
            SessionState::Busy { what: None }
        );
    }

    #[test]
    fn a_finished_command_returns_to_idle_not_exited() {
        assert_eq!(
            state_for(ShellEvent::CommandFinished { code: Some(1) }),
            SessionState::Idle
        );
        assert_eq!(
            state_for(ShellEvent::CommandFinished { code: Some(0) }),
            SessionState::Idle
        );
    }

    fn idle() -> Request {
        Request::SetSessionState {
            program_records: None,
            source: Default::default(),
            session: SessionId::from_raw("a3f9k2"),
            state: SessionState::Idle,
        }
    }

    fn title(text: &str) -> Request {
        Request::SetSessionContentTitle {
            session: SessionId::from_raw("a3f9k2"),
            title: Some(text.into()),
        }
    }

    type Sent = std::rc::Rc<std::cell::RefCell<Vec<String>>>;

    fn recorder() -> (Sent, impl Fn(&str) -> std::io::Result<()>) {
        let sent: Sent = Default::default();
        let handle = sent.clone();
        (sent, move |line: &str| {
            handle.borrow_mut().push(line.to_string());
            Ok(())
        })
    }

    fn broker_is_down(_: &str) -> std::io::Result<()> {
        Err(std::io::Error::other("connection refused"))
    }

    #[test]
    fn the_same_report_twice_only_goes_out_once() {
        let (sent, send) = recorder();
        let mut last = None;
        send_once(title("Claude Code"), &mut last, &send);
        send_once(title("Claude Code"), &mut last, &send);
        assert_eq!(sent.borrow().len(), 1, "重复的那条该被吃掉");

        send_once(title("整理今日的热门新闻"), &mut last, &send);
        assert_eq!(sent.borrow().len(), 2);

        send_once(title("Claude Code"), &mut last, &send);
        assert_eq!(sent.borrow().len(), 3);
    }

    #[test]
    fn different_kinds_of_report_do_not_shadow_each_other() {
        let (sent, send) = recorder();
        let mut last = None;
        send_once(title("x"), &mut last, &send);
        send_once(idle(), &mut last, &send);
        send_once(title("x"), &mut last, &send);
        assert_eq!(sent.borrow().len(), 3, "中间隔了一条别的，标题就得重发");
    }

    #[test]
    fn a_report_that_never_reached_the_broker_is_not_remembered_as_sent() {
        let mut last = None;
        send_once(idle(), &mut last, broker_is_down);
        assert_eq!(last, None, "没送到就不能记成送到了");

        let (sent, send) = recorder();
        send_once(idle(), &mut last, &send);
        assert_eq!(sent.borrow().len(), 1);
    }

    fn t0() -> Instant {
        Instant::now()
    }

    fn secs(s: f64) -> Duration {
        Duration::from_secs_f64(s)
    }

    #[test]
    fn a_title_goes_out_once_it_has_settled() {
        let mut gate = TitleGate::default();
        let start = t0();
        gate.offer("~/proj".into(), start);
        assert_eq!(gate.take_due(start + secs(1.0)), None, "还没坐稳");
        assert_eq!(gate.take_due(start + secs(1.6)).as_deref(), Some("~/proj"));
        assert_eq!(gate.take_due(start + secs(5.0)), None, "交出去就没了");
    }

    #[test]
    fn the_same_title_offered_again_does_not_restart_the_clock() {
        let mut gate = TitleGate::default();
        let start = t0();
        gate.offer("Claude Code".into(), start);
        gate.offer("Claude Code".into(), start + secs(0.96));
        assert_eq!(
            gate.take_due(start + secs(1.6)).as_deref(),
            Some("Claude Code")
        );
    }

    #[test]
    fn a_blinking_title_is_throttled_to_one_report_per_max_wait() {
        let mut gate = TitleGate::default();
        let start = t0();
        let mut released = Vec::new();
        for tick in 0..30 {
            let now = start + secs(tick as f64);
            let text = if tick % 2 == 0 {
                "[ ! ] Action Required"
            } else {
                "[ . ] Action Required"
            };
            gate.offer(text.into(), now);
            if let Some(t) = gate.take_due(now) {
                released.push((tick, t));
            }
        }
        assert!(
            released.len() <= 3,
            "三十秒的闪烁最多放三条出去，实际 {released:?}"
        );
        assert!(
            !released.is_empty(),
            "也不能一条都不放：一直变的标题得看得到它在动"
        );
    }

    #[test]
    fn once_blinking_stops_the_final_title_still_lands() {
        let mut gate = TitleGate::default();
        let start = t0();
        for tick in 0..4 {
            let text = if tick % 2 == 0 { "[ ! ] x" } else { "[ . ] x" };
            gate.offer(text.into(), start + secs(tick as f64));
            let _ = gate.take_due(start + secs(tick as f64));
        }
        gate.offer("codex".into(), start + secs(4.0));
        assert_eq!(gate.take_due(start + secs(5.0)), None);
        assert_eq!(gate.take_due(start + secs(5.6)).as_deref(), Some("codex"));
    }

    #[test]
    fn reporting_with_no_broker_around_fails_quietly_instead_of_panicking() {
        let missing = std::path::Path::new("/tmp/texo-no-broker-here-9z8y.sock");
        assert!(connect(missing).is_err());
    }

    fn waiting() -> Request {
        Request::SetSessionState {
            program_records: None,
            source: Default::default(),
            session: SessionId::from_raw("a3f9k2"),
            state: SessionState::Waiting {
                why: Some("查看结果".into()),
            },
        }
    }

    #[test]
    fn a_report_held_while_the_broker_is_down_goes_out_after_it_comes_back() {
        let mut outbox = Outbox::default();
        let mut last = None;
        outbox.push(OutboxKind::State, waiting());
        outbox.flush(&mut last, &broker_is_down);
        assert!(!outbox.is_empty(), "没送到就得留在队里");
        assert_eq!(last, None, "没送到就不能记成送到了");

        let (sent, send) = recorder();
        outbox.flush(&mut last, &send);
        assert_eq!(sent.borrow().len(), 1);
        assert!(outbox.is_empty());
        outbox.flush(&mut last, &send);
        assert_eq!(sent.borrow().len(), 1, "送出去了就不该重复");
    }

    #[test]
    fn a_newer_state_replaces_the_stale_one_waiting_for_the_broker() {
        let mut outbox = Outbox::default();
        let mut last = None;
        outbox.push(OutboxKind::State, idle());
        outbox.push(OutboxKind::State, waiting());
        assert_eq!(outbox.len(), 1, "状态只留最后一条");

        let (sent, send) = recorder();
        outbox.flush(&mut last, &send);
        assert_eq!(sent.borrow().len(), 1);
        assert!(
            sent.borrow()[0].contains("waiting"),
            "补上去的得是最后那条：{:?}",
            sent.borrow()
        );
    }

    #[test]
    fn a_title_does_not_get_swallowed_by_a_waiting_state() {
        let mut outbox = Outbox::default();
        let mut last = None;
        outbox.push(OutboxKind::State, waiting());
        outbox.push(OutboxKind::Other, title("更新 ai-ranking"));
        outbox.flush(&mut last, &broker_is_down);
        assert_eq!(outbox.len(), 2, "两种东西各留各的");

        let (sent, send) = recorder();
        outbox.flush(&mut last, &send);
        assert_eq!(sent.borrow().len(), 2);
        assert!(sent.borrow()[1].contains("更新 ai-ranking"));
    }

    #[test]
    fn the_outbox_does_not_grow_without_bound() {
        let mut outbox = Outbox::default();
        let mut last = None;
        for i in 0..(OUTBOX_MAX + 4) {
            outbox.push(OutboxKind::Other, title(&format!("t{i}")));
        }
        outbox.flush(&mut last, &broker_is_down);
        assert_eq!(outbox.len(), OUTBOX_MAX);
    }

    #[test]
    fn the_report_thread_retries_until_the_broker_comes_back() {
        use std::sync::atomic::{AtomicBool, Ordering};
        use std::sync::{Arc, Mutex};

        let down = Arc::new(AtomicBool::new(true));
        let delivered = Arc::new(Mutex::new(Vec::<String>::new()));
        let (flag, out) = (down.clone(), delivered.clone());
        let tx = spawn_with(SessionId::from_raw("a3f9k2"), move |line: &str| {
            if flag.load(Ordering::SeqCst) {
                return Err(std::io::Error::other("connection refused"));
            }
            out.lock().unwrap().push(line.to_string());
            Ok(())
        });
        tx.send(Update::StreamState(SessionState::Waiting {
            why: Some("查看结果".into()),
        }))
        .unwrap();
        std::thread::sleep(Duration::from_millis(300));
        assert!(
            delivered.lock().unwrap().is_empty(),
            "broker 不在的时候一条都不该送到"
        );

        down.store(false, Ordering::SeqCst);
        let deadline = Instant::now() + RETRY + Duration::from_millis(700);
        while Instant::now() < deadline && delivered.lock().unwrap().is_empty() {
            std::thread::sleep(Duration::from_millis(50));
        }
        let lines = delivered.lock().unwrap().clone();
        assert_eq!(lines.len(), 1, "broker 回来后该补上一条，实际 {lines:?}");
        assert!(lines[0].contains("waiting"), "补的得是那条状态：{lines:?}");
    }

    fn bar(state: texo_proto::model::ProgressState, percent: Option<u8>) -> Option<TerminalProgress> {
        Some(TerminalProgress { state, percent })
    }

    fn normal(percent: u8) -> Option<TerminalProgress> {
        bar(texo_proto::model::ProgressState::Normal, Some(percent))
    }

    #[test]
    fn progress_percent_is_throttled_but_the_latest_value_still_lands() {
        let mut gate = ProgressGate::default();
        let t0 = Instant::now();
        assert_eq!(gate.offer(normal(1), t0), Some(normal(1)), "第一条立刻发");
        assert_eq!(gate.offer(normal(2), t0 + Duration::from_millis(100)), None);
        assert_eq!(gate.offer(normal(3), t0 + Duration::from_millis(200)), None);
        assert_eq!(gate.deadline(), Some(t0 + PROGRESS_INTERVAL));
        assert_eq!(gate.take_due(t0 + Duration::from_millis(900)), None, "没到点不发");
        assert_eq!(gate.take_due(t0 + PROGRESS_INTERVAL), Some(normal(3)), "到点补发最新那条");
        assert_eq!(gate.deadline(), None, "补完就没有压着的了");
        assert_eq!(gate.offer(normal(3), t0 + Duration::from_secs(5)), None, "同值不重发");
    }

    #[test]
    fn a_progress_state_change_or_clear_goes_out_at_once() {
        use texo_proto::model::ProgressState;
        let mut gate = ProgressGate::default();
        let t0 = Instant::now();
        gate.offer(normal(40), t0);
        let err = bar(ProgressState::Error, Some(40));
        assert_eq!(gate.offer(err, t0 + Duration::from_millis(10)), Some(err), "变红要马上看到");
        assert_eq!(gate.offer(normal(41), t0 + Duration::from_millis(20)), Some(normal(41)));
        assert_eq!(gate.offer(normal(42), t0 + Duration::from_millis(30)), None);
        assert_eq!(gate.offer(None, t0 + Duration::from_millis(40)), Some(None), "清除不等");
        assert_eq!(gate.deadline(), None, "清掉之后不能再补发压着的 42%");
        assert_eq!(gate.offer(None, t0 + Duration::from_millis(50)), None, "没有进度时清除不重发");
    }

    #[test]
    fn a_foreground_change_clears_progress_nobody_reports_any_more() {
        let mut gate = ProgressGate::default();
        let t0 = Instant::now();
        assert_eq!(gate.foreground_changed(t0), None, "没有进度什么都不做");
        gate.offer(normal(100), t0);
        assert_eq!(gate.foreground_changed(t0 + PROGRESS_STALE), Some(None), "早就不报了，立刻清");
    }

    #[test]
    fn a_foreground_change_right_after_a_report_waits_for_silence() {
        let mut gate = ProgressGate::default();
        let t0 = Instant::now();
        gate.offer(normal(10), t0);
        let changed = t0 + Duration::from_millis(800);
        assert_eq!(gate.foreground_changed(changed), None);
        assert_eq!(gate.deadline(), Some(changed + PROGRESS_STALE));
        assert_eq!(gate.offer(normal(10), changed + Duration::from_secs(1)), None);
        assert_eq!(gate.deadline(), None, "还在报就不过期");

        let last = t0 + Duration::from_secs(10);
        assert_eq!(gate.offer(normal(100), last), Some(normal(100)));
        let back = last + Duration::from_secs(1);
        assert_eq!(gate.foreground_changed(back), None);
        assert_eq!(gate.take_due(back + Duration::from_secs(1)), None);
        assert_eq!(gate.take_due(back + PROGRESS_STALE), Some(None), "没人再报就清掉");
        assert_eq!(gate.deadline(), None);
    }

    #[test]
    fn progress_and_state_wait_for_the_broker_side_by_side() {
        let id = SessionId::from_raw("a3f9k2");
        let mut outbox = Outbox::default();
        let mut last = None;
        outbox.push(OutboxKind::Progress, progress_request(&id, normal(10)));
        outbox.push(OutboxKind::State, waiting());
        outbox.push(OutboxKind::Progress, progress_request(&id, normal(20)));
        outbox.flush(&mut last, &broker_is_down);
        assert_eq!(outbox.len(), 2, "进度只留最新一条，也不能顶掉状态");

        let (sent, send) = recorder();
        outbox.flush(&mut last, &send);
        let sent = sent.borrow();
        assert!(sent[0].contains("waiting"));
        assert!(sent[1].contains("set_session_progress") && sent[1].contains("\"percent\":20"), "{sent:?}");
    }
}

#[cfg(test)]
mod command_journal_tests {
    use super::*;
    #[test]
    fn maximum_history_is_private_atomic_and_survives_reload() {
        use std::os::unix::fs::PermissionsExt;
        let root = std::env::temp_dir().join(format!("texo-command-journal-{}-{}", std::process::id(), texo_proto::now_millis()));
        let path = root.join("history.json");
        let record = texo_proto::model::ShellCommand { command: format!("x{}", "\n".repeat(8191)), cwd: format!("/{}", "d".repeat(4095)).into(), started_at:1 };
        assert!(record.valid());
        let history = vec![record; 10];
        persist_commands(&path, &history).unwrap();
        let bytes = std::fs::read(&path).unwrap();
        assert!(bytes.len() > 128 * 1024 && bytes.len() < 1024 * 1024);
        assert_eq!(serde_json::from_slice::<Vec<texo_proto::model::ShellCommand>>(&bytes).unwrap(), history);
        assert_eq!(std::fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o600);
        assert_eq!(std::fs::read_dir(&root).unwrap().count(), 1, "no stale partial file");
        std::fs::remove_dir_all(root).unwrap();
    }
}
