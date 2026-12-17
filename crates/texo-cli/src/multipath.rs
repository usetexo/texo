//! A resumable ordered byte stream over authenticated relay / WebRTC carriers.
//! No cryptography lives here: each carrier must already authenticate its peer.
//! A session capability is scoped to one host process and travels only encrypted.
//! Wire v1: [body_len:u32][kind:u8][byte_offset:u64][payload <= 16 KiB].
//! ACK is cumulative acceptance into an in-memory queue, not an execution receipt.
use anyhow::{Context, Result, bail};
use base64::Engine as _;
use bytes::Bytes;
use std::{
    collections::{HashMap, VecDeque},
    sync::{Mutex, Arc, atomic::{AtomicBool, Ordering}},
    time::Duration,
};
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, DuplexStream},
    sync::{mpsc, watch},
    time::Instant,
};

const CHUNK: usize = 16 * 1024;
const WINDOW: usize = 2 * 1024 * 1024;
const DATA: u8 = 1;
const ACK: u8 = 2;
const PING: u8 = 3;
const PONG: u8 = 4;
const DATA_ZSTD: u8 = 5;
const ZSTD_OFFER: u64 = u64::from_be_bytes(*b"CTXZS001");
const ZSTD_ACK: u64 = u64::from_be_bytes(*b"CTXZA001");

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Kind {
    Relay,
    Direct,
    Network,
}
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Status {
    pub active: Option<Kind>,
    pub relay: bool,
    pub direct: bool,
    pub network: bool,
    pub direct_failures: u64,
    pub network_failures: u64,
    pub compressed: bool,
}
#[derive(Clone, Copy)]
struct Timing {
    heartbeat: Duration,
    path: Duration,
    session: Duration,
    replay: Duration,
    probation: Duration,
}
impl Default for Timing {
    fn default() -> Self {
        Self {
            heartbeat: Duration::from_secs(1),
            path: Duration::from_secs(5),
            session: Duration::from_secs(45),
            replay: Duration::from_secs(2),
            probation: Duration::from_secs(5),
        }
    }
}

/// Own the transport as well as the stream: dropping a path cancels all its IO.
pub struct Carrier {
    stream: DuplexStream,
    _owner: Box<dyn Send>,
}
impl Carrier {
    pub fn new(stream: DuplexStream, owner: impl Send + 'static) -> Self {
        Self {
            stream,
            _owner: Box::new(owner),
        }
    }
    pub fn from_io<R, W>(mut input: R, mut output: W) -> Self
    where
        R: AsyncRead + Unpin + Send + 'static,
        W: AsyncWrite + Unpin + Send + 'static,
    {
        let (stream, wire) = tokio::io::duplex(256 * 1024);
        let (mut read, mut write) = tokio::io::split(wire);
        let task = tokio::spawn(async move {
            tokio::select! {
                result = tokio::io::copy(&mut input, &mut write) => { result?; },
                result = tokio::io::copy(&mut read, &mut output) => { result?; },
            }
            Ok(())
        });
        Self::new(stream, crate::p2p::AbortTask(task))
    }
}

#[derive(Clone)]
pub struct Control(mpsc::Sender<Command>);
impl Control {
    pub async fn attach(&self, kind: Kind, carrier: Carrier) -> Result<()> {
        self.0
            .send(Command::Attach(kind, carrier))
            .await
            .map_err(|_| anyhow::anyhow!("Logical connection ended"))
    }
    /// Close non-active carriers of `kind` without counting as a failure.
    pub async fn retire(&self, kind: Kind) {
        let _ = self.0.send(Command::Retire(kind)).await;
    }
    pub async fn fail(&self, message: String) {
        let _ = self.0.send(Command::Fail(message)).await;
    }
    fn alive(&self) -> bool {
        !self.0.is_closed()
    }
}
enum Command {
    Attach(Kind, Carrier),
    Retire(Kind),
    Fail(String),
    #[cfg(test)]
    Cut(Kind),
}
struct Frame {
    kind: u8,
    offset: u64,
    bytes: Bytes,
}
impl Frame {
    fn control(kind: u8, offset: u64) -> Self {
        Self {
            kind,
            offset,
            bytes: Bytes::new(),
        }
    }
}
async fn read_frame(input: &mut (impl AsyncRead + Unpin)) -> Result<Frame> {
    let len = input.read_u32().await? as usize;
    if !(9..=9 + CHUNK).contains(&len) {
        bail!("Invalid multipath frame length");
    }
    let kind = input.read_u8().await?;
    let offset = input.read_u64().await?;
    if !matches!(kind, DATA | ACK | PING | PONG | DATA_ZSTD)
        || (!matches!(kind, DATA | DATA_ZSTD) && len != 9)
        || (matches!(kind, DATA | DATA_ZSTD) && len == 9)
    {
        bail!("Invalid multipath frame type");
    }
    let mut bytes = vec![0; len - 9];
    input.read_exact(&mut bytes).await?;
    Ok(Frame {
        kind,
        offset,
        bytes: bytes.into(),
    })
}
async fn write_frame(out: &mut (impl AsyncWrite + Unpin), frame: Frame) -> Result<()> {
    let mut bytes = Vec::with_capacity(13 + frame.bytes.len());
    bytes.extend_from_slice(&((9 + frame.bytes.len()) as u32).to_be_bytes());
    bytes.push(frame.kind);
    bytes.extend_from_slice(&frame.offset.to_be_bytes());
    bytes.extend_from_slice(&frame.bytes);
    out.write_all(&bytes).await?;
    out.flush().await?;
    Ok(())
}
enum Event {
    Frame(u64, Frame),
    Lost(u64),
    AppClosed,
}
struct Tasks(Vec<tokio::task::JoinHandle<()>>);
impl Drop for Tasks {
    fn drop(&mut self) {
        for task in &self.0 {
            task.abort();
        }
    }
}
struct Path {
    kind: Kind,
    data: mpsc::Sender<Frame>,
    control: mpsc::Sender<Frame>,
    ack: watch::Sender<u64>,
    confirmed: Option<Instant>,
    born: Instant,
    first_confirmed: Option<Instant>,
    confirmations: u64,
    can_compress: Arc<AtomicBool>,
    nonce: u64,
    pending: Option<u64>,
    _tasks: Tasks,
    _owner: Box<dyn Send>,
}
fn path(id: u64, kind: Kind, carrier: Carrier, events: mpsc::Sender<Event>, received: u64) -> Path {
    let (mut read, mut write) = tokio::io::split(carrier.stream);
    let (data, mut data_rx) = mpsc::channel::<Frame>(WINDOW / CHUNK);
    let (control, mut control_rx) = mpsc::channel::<Frame>(16);
    let (ack, mut ack_rx) = watch::channel(received);
    let tx = events.clone();
    let can_compress = Arc::new(AtomicBool::new(false));
    let compression_enabled = can_compress.clone();
    let reader = tokio::spawn(async move {
        let mut offered = false;
        let mut decoder = None;
        while let Ok(mut frame) = read_frame(&mut read).await {
            if frame.kind == PING && frame.offset == ZSTD_OFFER { offered = true; }
            if frame.kind == PONG && frame.offset == ZSTD_ACK { compression_enabled.store(true, Ordering::Relaxed); }
            if frame.kind == DATA_ZSTD {
                if !offered || frame.bytes.len() < 5 { break; }
                let expected = u32::from_be_bytes(frame.bytes[..4].try_into().unwrap()) as usize;
                if expected > CHUNK { break; }
                match crate::network_stream::decode_compressed(&frame.bytes, &mut decoder) {
                    Ok(bytes) => { frame.kind = DATA; frame.bytes = bytes.into(); },
                    Err(_) => break,
                }
            }
            if tx.send(Event::Frame(id, frame)).await.is_err() {
                return;
            }
        }
        let _ = tx.send(Event::Lost(id)).await;
    });
    let compression_enabled = can_compress.clone();
    let writer = tokio::spawn(async move {
        let mut compressor = None;
        loop {
            // Fair scheduling also matters when cumulative ACKs stay continuously ready.
            let mut frame = tokio::select! {
                frame = control_rx.recv() => { let Some(frame) = frame else { break }; frame },
                changed = ack_rx.changed() => { if changed.is_err() { break; } Frame::control(ACK, *ack_rx.borrow_and_update()) },
                frame = data_rx.recv() => { let Some(frame) = frame else { break }; frame },
            };
            if frame.kind == DATA && compression_enabled.load(Ordering::Relaxed) {
                match crate::network_stream::encode_data(&frame.bytes, true, &mut compressor) {
                    Ok(bytes) if bytes[0] == 4 => { frame.kind = DATA_ZSTD; frame.bytes = Bytes::copy_from_slice(&bytes[1..]); },
                    Ok(_) => {},
                    Err(_) => break,
                }
            }
            if write_frame(&mut write, frame).await.is_err() {
                break;
            }
        }
        let _ = events.send(Event::Lost(id)).await;
    });
    // Probe immediately; do not add a heartbeat interval to connection latency.
    let _ = control.try_send(Frame::control(PING, 1));
    let _ = control.try_send(Frame::control(PING, ZSTD_OFFER));
    Path {
        kind,
        data,
        control,
        ack,
        confirmed: None,
        first_confirmed: None,
        confirmations: 0,
        can_compress,
        born: Instant::now(),
        nonce: 1,
        pending: Some(1),
        _tasks: Tasks(vec![reader, writer]),
        _owner: carrier._owner,
    }
}
struct Pending {
    offset: u64,
    bytes: Bytes,
    sent: Option<u64>,
}

/// The returned stream never changes when the selected underlying carrier changes.
pub fn start(
    initial: Option<(Kind, Carrier)>,
    trace: bool,
) -> (
    DuplexStream,
    Control,
    watch::Receiver<Status>,
    tokio::task::JoinHandle<Result<()>>,
) {
    start_with_timing(initial, trace, Timing::default())
}
fn start_with_timing(
    initial: Option<(Kind, Carrier)>,
    trace: bool,
    timing: Timing,
) -> (
    DuplexStream,
    Control,
    watch::Receiver<Status>,
    tokio::task::JoinHandle<Result<()>>,
) {
    let (application, wire) = tokio::io::duplex(256 * 1024);
    let (commands, command_rx) = mpsc::channel(8);
    let initial_status = Status {
        relay: initial.as_ref().is_some_and(|(k, _)| *k == Kind::Relay),
        direct: initial.as_ref().is_some_and(|(k, _)| *k == Kind::Direct),
        network: initial.as_ref().is_some_and(|(k, _)| *k == Kind::Network),
        active: None,
        ..Status::default()
    };
    let (status_tx, status) = watch::channel(initial_status);
    let task = tokio::spawn(actor(wire, command_rx, status_tx, initial, trace, timing));
    (application, Control(commands), status, task)
}
async fn actor(
    wire: DuplexStream,
    mut commands: mpsc::Receiver<Command>,
    status: watch::Sender<Status>,
    initial: Option<(Kind, Carrier)>,
    trace: bool,
    timing: Timing,
) -> Result<()> {
    let (mut app_read, mut app_write) = tokio::io::split(wire);
    let (outgoing, mut output) = mpsc::channel::<Bytes>(16);
    let (input, mut incoming) = mpsc::channel::<Bytes>(WINDOW / CHUNK);
    let (events, mut event_rx) = mpsc::channel(128);
    let tx = events.clone();
    let reader = tokio::spawn(async move {
        let mut bytes = vec![0; CHUNK];
        loop {
            match app_read.read(&mut bytes).await {
                Ok(n) if n > 0 => {
                    if outgoing
                        .send(Bytes::copy_from_slice(&bytes[..n]))
                        .await
                        .is_err()
                    {
                        return;
                    }
                }
                _ => {
                    let _ = tx.send(Event::AppClosed).await;
                    return;
                }
            }
        }
    });
    let tx = events.clone();
    let writer = tokio::spawn(async move {
        while let Some(bytes) = incoming.recv().await {
            if app_write.write_all(&bytes).await.is_err() {
                break;
            }
        }
        let _ = tx.send(Event::AppClosed).await;
    });
    let _app_tasks = Tasks(vec![reader, writer]);
    let mut paths = HashMap::<u64, Path>::new();
    let mut next_id = 0u64;
    if let Some((kind, carrier)) = initial {
        paths.insert(next_id, path(next_id, kind, carrier, events.clone(), 0));
        next_id += 1;
    }
    let mut pending = VecDeque::<Pending>::new();
    let (mut sent, mut acknowledged, mut received) = (0u64, 0u64, 0u64);
    let mut active = None;
    let mut direct_failures = 0u64;
    let mut network_failures = 0u64;
    let mut disconnected = Some(Instant::now());
    let mut progress = Instant::now();
    let mut tick = tokio::time::interval(timing.heartbeat);
    tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    loop {
        tokio::select! {
            command = commands.recv() => match command {
                Some(Command::Attach(kind, carrier)) => {
                    // At most one validated and one probing carrier of each kind.
                    let mut same: Vec<_> = paths.iter().filter(|(_, p)| p.kind == kind).map(|(id, _)| *id).collect();
                    same.sort_unstable();
                    while same.len() >= 2 { paths.remove(&same.remove(0)); }
                    paths.insert(next_id, path(next_id, kind, carrier, events.clone(), received)); next_id += 1;
                }
                Some(Command::Retire(kind)) => {
                    paths.retain(|id, p| p.kind != kind || Some(*id) == active);
                }
                Some(Command::Fail(message)) => bail!("{message}"),
                #[cfg(test)] Some(Command::Cut(kind)) => paths.retain(|_, p| p.kind != kind),
                None => return Ok(()),
            },
            bytes = output.recv(), if sent - acknowledged <= (WINDOW - CHUNK) as u64 && pending.len() < WINDOW / CHUNK => {
                let Some(bytes) = bytes else { return Ok(()) };
                let offset = sent;
                sent = sent.checked_add(bytes.len() as u64).context("Multipath sequence number overflow")?;
                pending.push_back(Pending { offset, bytes, sent: None });
            },
            event = event_rx.recv() => match event {
                Some(Event::AppClosed) | None => return Ok(()),
                Some(Event::Lost(id)) => {
                    if let Some(p) = paths.remove(&id) {
                        match p.kind {
                            Kind::Direct => direct_failures += 1,
                            Kind::Network => network_failures += 1,
                            Kind::Relay => {}
                        }
                    }
                },
                Some(Event::Frame(id, frame)) => {
                    if let Some(p) = paths.get_mut(&id) {
                        match frame.kind {
                            PING => {
                                if p.control.try_send(Frame::control(PONG, if frame.offset == ZSTD_OFFER { ZSTD_ACK } else { frame.offset })).is_err() {
                                    if let Some(p) = paths.remove(&id) {
                                        match p.kind {
                                            Kind::Direct => direct_failures += 1,
                                            Kind::Network => network_failures += 1,
                                            Kind::Relay => {}
                                        }
                                    }
                                }
                            },
                            PONG => if p.pending == Some(frame.offset) {
                                p.pending = None; p.confirmed = Some(Instant::now());
                                p.first_confirmed.get_or_insert_with(Instant::now); p.confirmations += 1;
                            },
                            ACK => {
                                if frame.offset > sent || (frame.offset > acknowledged && !pending.iter().any(|c| c.offset + c.bytes.len() as u64 == frame.offset)) {
                                    // Malformed input kills only this carrier; never discard unacknowledged bytes.
                                    if let Some(p) = paths.remove(&id) {
                                        match p.kind {
                                            Kind::Direct => direct_failures += 1,
                                            Kind::Network => network_failures += 1,
                                            Kind::Relay => {}
                                        }
                                    }
                                } else if frame.offset > acknowledged {
                                    acknowledged = frame.offset; progress = Instant::now();
                                    while pending.front().is_some_and(|c| c.offset + c.bytes.len() as u64 <= acknowledged) { pending.pop_front(); }
                                }
                            }
                            DATA => {
                                let end = frame.offset.checked_add(frame.bytes.len() as u64).context("Multipath sequence number overflow")?;
                                if frame.offset == received && input.try_send(frame.bytes).is_ok() { received = end; }
                                // ACK only bytes accepted once into the bounded application queue.
                                // Future / duplicate chunks are dropped; replay repairs any gap.
                                p.ack.send_replace(received);
                            }
                            _ => unreachable!(),
                        }
                    }
                }
            },
            _ = tick.tick() => {
                paths.retain(|_, p| {
                    let keep = p.confirmed.unwrap_or(p.born).elapsed() < timing.path;
                    if !keep {
                        match p.kind {
                            Kind::Direct => direct_failures += 1,
                            Kind::Network => network_failures += 1,
                            Kind::Relay => {}
                        }
                    }
                    keep
                });
                for p in paths.values_mut() {
                    let nonce = *p.pending.get_or_insert_with(|| { p.nonce = p.nonce.wrapping_add(1); p.nonce });
                    let _ = p.control.try_send(Frame::control(PING, nonce));
                }
                if !pending.is_empty() && progress.elapsed() >= timing.replay {
                    for c in &mut pending { c.sent = None; }
                    progress = Instant::now();
                }
            }
        }
        // Validate bidirectional reachability before using a new carrier. The
        // newest validated direct path wins; keep a warm relay for fast fallback.
        let relay_ready = paths.values().any(|p| p.kind == Kind::Relay && p.confirmed.is_some());
        let selected = paths
            .iter()
            .filter(|(_, p)| p.confirmed.is_some() && (p.kind != Kind::Direct || !relay_ready ||
                (p.confirmations >= 3 && p.first_confirmed.is_some_and(|t| t.elapsed() >= timing.probation))))
            .max_by_key(|(id, p)| {
                (
                    match p.kind {
                        Kind::Relay => 0,
                        Kind::Direct => 1,
                        Kind::Network => 2,
                    },
                    **id,
                )
            })
            .map(|(id, _)| *id);
        if selected != active {
            active = selected;
            for c in &mut pending {
                c.sent = None;
            }
        }
        if let Some(id) = active {
            disconnected = None;
            let kind = paths[&id].kind;
            // Once replacement is usable, retire the older carrier of that kind.
            paths.retain(|other, p| p.kind != kind || *other == id);
            let p = &paths[&id];
            for c in &mut pending {
                if c.sent != Some(id) {
                    if p.data
                        .try_send(Frame {
                            kind: DATA,
                            offset: c.offset,
                            bytes: c.bytes.clone(),
                        })
                        .is_err()
                    {
                        break;
                    }
                    c.sent = Some(id);
                }
            }
        } else if disconnected.get_or_insert_with(Instant::now).elapsed() >= timing.session {
            bail!("All network paths remain unavailable; logical connection expired");
        }
        let next = Status {
            active: active.map(|id| paths[&id].kind),
            relay: paths.values().any(|p| p.kind == Kind::Relay),
            direct: paths.values().any(|p| p.kind == Kind::Direct),
            network: paths.values().any(|p| p.kind == Kind::Network),
            direct_failures,
            network_failures,
            compressed: active.is_some_and(|id| paths[&id].can_compress.load(Ordering::Relaxed)),
        };
        let old = *status.borrow();
        if next != old {
            if trace && next.active != old.active {
                eprintln!(
                    "Connection path switched: {:?} → {:?} (logical session retained)",
                    old.active, next.active
                );
            }
            status.send_replace(next);
        }
    }
}

struct Hosted {
    control: Control,
    #[cfg(test)]
    status: watch::Receiver<Status>,
    _task: crate::p2p::AbortTask,
}
#[derive(Default)]
pub struct HostSessions {
    sessions: Mutex<HashMap<String, Hosted>>,
    shared: bool,
    #[cfg(test)]
    run_dir: Option<std::path::PathBuf>,
}
impl HostSessions {
    pub fn shared() -> Self {
        Self {
            shared: true,
            ..Self::default()
        }
    }
    pub fn is_shared(&self) -> bool {
        self.shared
    }
    #[cfg(test)]
    pub fn at(run_dir: std::path::PathBuf) -> Self {
        Self {
            sessions: Mutex::default(),
            shared: false,
            run_dir: Some(run_dir),
        }
    }
    pub fn create(&self) -> Result<String> {
        let mut sessions = self.sessions.lock().unwrap();
        sessions.retain(|_, s| s.control.alive());
        if sessions.len() >= 64 {
            bail!("Logical connection limit reached");
        }
        let secret: [u8; 32] = rand::random();
        let secret = base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(secret);
        let (stream, control, _status, actor) = start(None, false);
        let mut actor = crate::p2p::AbortTask(actor);
        #[cfg(test)]
        let run_dir = self.run_dir.clone();
        let task = tokio::spawn(async move {
            let (read, write) = tokio::io::split(stream);
            let serve = async move {
                #[cfg(test)]
                if let Some(run_dir) = run_dir {
                    return crate::serve_stdio::serve_at(read, write, run_dir).await;
                }
                crate::serve_stdio::serve(read, write).await
            };
            tokio::select! {
                result = serve => result,
                result = &mut actor.0 => { result.context("Logical connection task exited")? }
            }
        });
        sessions.insert(
            secret.clone(),
            Hosted {
                control,
                #[cfg(test)]
                status: _status,
                _task: crate::p2p::AbortTask(task),
            },
        );
        Ok(secret)
    }
    #[cfg(test)]
    pub fn statuses(&self) -> Vec<Status> {
        self.sessions
            .lock()
            .unwrap()
            .values()
            .filter(|s| s.control.alive())
            .map(|s| *s.status.borrow())
            .collect()
    }
    #[cfg(test)]
    pub async fn cut(&self, kind: Kind) {
        let controls: Vec<_> = self
            .sessions
            .lock()
            .unwrap()
            .values()
            .map(|s| s.control.clone())
            .collect();
        for control in controls {
            let _ = control.0.send(Command::Cut(kind)).await;
        }
    }
    pub fn get(&self, secret: &str) -> Option<Control> {
        if secret.len() != 43 {
            return None;
        }
        self.sessions
            .lock()
            .unwrap()
            .get(secret)
            .filter(|s| s.control.alive())
            .map(|s| s.control.clone())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::{
        Arc,
        atomic::{AtomicU8, Ordering},
    };
    fn timing() -> Timing {
        Timing {
            heartbeat: Duration::from_millis(10),
            path: Duration::from_millis(100),
            session: Duration::from_millis(500),
            replay: Duration::from_millis(40),
            probation: Duration::from_millis(40),
        }
    }
    struct Endpoint {
        app: DuplexStream,
        control: Control,
        status: watch::Receiver<Status>,
        task: crate::p2p::AbortTask,
    }
    fn endpoint() -> Endpoint {
        let (app, control, status, task) = start_with_timing(None, false, timing());
        Endpoint {
            app,
            control,
            status,
            task: crate::p2p::AbortTask(task),
        }
    }
    struct Link {
        _task: crate::p2p::AbortTask,
        mode: Arc<AtomicU8>,
        bytes: Arc<std::sync::atomic::AtomicUsize>,
    }
    async fn link(a: &Endpoint, b: &Endpoint, kind: Kind) -> Link {
        let (as_, aw) = tokio::io::duplex(WINDOW * 2);
        let (bs, bw) = tokio::io::duplex(WINDOW * 2);
        let (ar, at) = tokio::io::split(aw);
        let (br, bt) = tokio::io::split(bw);
        let mode = Arc::new(AtomicU8::new(0));
        let bytes = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let forward = |mut read: tokio::io::ReadHalf<DuplexStream>,
                       mut write: tokio::io::WriteHalf<DuplexStream>,
                       mode: Arc<AtomicU8>, bytes: Arc<std::sync::atomic::AtomicUsize>| async move {
            loop {
                let frame = read_frame(&mut read).await?;
                bytes.fetch_add(13 + frame.bytes.len(), Ordering::Relaxed);
                let mode = mode.load(Ordering::SeqCst);
                if mode == 1 || mode == 2 && frame.kind == ACK {
                    continue;
                }
                write_frame(&mut write, frame).await?;
            }
            #[allow(unreachable_code)]
            Ok::<(), anyhow::Error>(())
        };
        let (m1, m2) = (mode.clone(), mode.clone());
        let (b1, b2) = (bytes.clone(), bytes.clone());
        let task = tokio::spawn(async move {
            tokio::select! { r = forward(ar, bt, m1, b1) => r, r = forward(br, at, m2, b2) => r }
        });
        a.control.attach(kind, Carrier::new(as_, ())).await.unwrap();
        b.control.attach(kind, Carrier::new(bs, ())).await.unwrap();
        Link {
            _task: crate::p2p::AbortTask(task),
            mode,
            bytes,
        }
    }
    async fn selected(endpoint: &mut Endpoint, kind: Kind) {
        tokio::time::timeout(Duration::from_secs(2), async {
            loop {
                if endpoint.status.borrow_and_update().active == Some(kind) {
                    return;
                }
                endpoint.status.changed().await.unwrap();
            }
        })
        .await
        .unwrap();
    }
    async fn roundtrip(a: &mut Endpoint, b: &mut Endpoint, bytes: &[u8]) {
        tokio::time::timeout(Duration::from_secs(2), async {
            a.app.write_all(bytes).await.unwrap();
            let mut received = vec![0; bytes.len()];
            b.app.read_exact(&mut received).await.unwrap();
            assert_eq!(received, bytes);
            b.app.write_all(bytes).await.unwrap();
            a.app.read_exact(&mut received).await.unwrap();
            assert_eq!(received, bytes);
        })
        .await
        .unwrap();
    }
    #[tokio::test]
    async fn short_lived_direct_path_never_takes_over_a_usable_relay() {
        let (mut a, mut b) = (endpoint(), endpoint());
        let _relay = link(&a, &b, Kind::Relay).await;
        selected(&mut a, Kind::Relay).await;
        let direct = link(&a, &b, Kind::Direct).await;
        tokio::time::sleep(Duration::from_millis(20)).await;
        assert_eq!(a.status.borrow().active, Some(Kind::Relay));
        roundtrip(&mut a, &mut b, b"still on relay during probation").await;
        drop(direct);
        tokio::time::timeout(Duration::from_secs(2), async {
            while a.status.borrow().direct_failures == 0 { a.status.changed().await.unwrap(); }
        }).await.unwrap();
        assert_eq!(a.status.borrow().active, Some(Kind::Relay));
        roundtrip(&mut a, &mut b, b"no logical reconnect after a failed candidate").await;
    }

    #[tokio::test]
    async fn negotiated_zstd_reduces_wire_bytes_and_survives_path_replacement() {
        let (mut a, mut b) = (endpoint(), endpoint());
        let relay = link(&a, &b, Kind::Relay).await;
        selected(&mut a, Kind::Relay).await;
        tokio::time::timeout(Duration::from_secs(2), async {
            while !a.status.borrow().compressed { a.status.changed().await.unwrap(); }
        }).await.unwrap();
        let text = b"{\"type\":\"tool_output\",\"text\":\"repeated test transcript line\"}\n".repeat(6000);
        roundtrip(&mut a, &mut b, &text).await;
        let bytes = relay.bytes.load(Ordering::Relaxed);
        assert!(bytes < text.len() / 2, "two-way wire {bytes}, one-way plain {}", text.len());
        let direct = link(&a, &b, Kind::Direct).await;
        selected(&mut a, Kind::Direct).await;
        roundtrip(&mut a, &mut b, &text).await;
        drop(direct);
        selected(&mut a, Kind::Relay).await;
        roundtrip(&mut a, &mut b, b"tail after compressed replay").await;
    }

    #[tokio::test]
    async fn a_legacy_echo_peer_never_receives_compressed_frames() {
        let mut a = endpoint();
        let (carrier, mut peer) = tokio::io::duplex(16384);
        a.control.attach(Kind::Relay, Carrier::new(carrier, ())).await.unwrap();
        let payload = vec![b'x'; 2048];
        a.app.write_all(&payload).await.unwrap();
        tokio::time::timeout(Duration::from_secs(2), async {
            loop {
                let frame = read_frame(&mut peer).await.unwrap();
                if frame.kind == PING {
                    write_frame(&mut peer, Frame::control(PONG, frame.offset)).await.unwrap();
                } else if frame.kind == DATA {
                    assert_eq!(frame.bytes.as_ref(), payload);
                    assert!(!a.status.borrow_and_update().compressed);
                    break;
                } else { assert_ne!(frame.kind, DATA_ZSTD); }
            }
        }).await.unwrap();
    }

    #[tokio::test]
    async fn unsolicited_or_oversized_compression_retires_only_its_carrier() {
        for (offer, expected) in [(false, 1024u32), (true, (CHUNK + 1) as u32)] {
            let mut a = endpoint();
            let (carrier, mut wire) = tokio::io::duplex(4096);
            a.control.attach(Kind::Direct, Carrier::new(carrier, ())).await.unwrap();
            if offer { write_frame(&mut wire, Frame::control(PING, ZSTD_OFFER)).await.unwrap(); }
            let mut bytes = expected.to_be_bytes().to_vec();
            bytes.extend(zstd::bulk::compress(&vec![b'x'; expected as usize], 1).unwrap());
            write_frame(&mut wire, Frame { kind: DATA_ZSTD, offset: 0, bytes: bytes.into() }).await.unwrap();
            tokio::time::timeout(Duration::from_secs(2), async {
                while a.status.borrow().direct_failures == 0 { a.status.changed().await.unwrap(); }
            }).await.unwrap();
            assert!(!a.status.borrow().direct);
        }
    }

    #[tokio::test]
    async fn relay_is_usable_before_upgrade_and_direct_loss_keeps_the_same_stream() {
        let (mut a, mut b) = (endpoint(), endpoint());
        let _relay = link(&a, &b, Kind::Relay).await;
        selected(&mut a, Kind::Relay).await;
        roundtrip(&mut a, &mut b, b"relay before ICE").await;
        let direct = link(&a, &b, Kind::Direct).await;
        selected(&mut a, Kind::Direct).await;
        selected(&mut b, Kind::Direct).await;
        roundtrip(&mut a, &mut b, b"direct").await;
        drop(direct);
        selected(&mut a, Kind::Relay).await;
        roundtrip(&mut a, &mut b, b"same stdio after direct dies").await;
        let _direct = link(&a, &b, Kind::Direct).await;
        selected(&mut a, Kind::Direct).await;
        roundtrip(&mut a, &mut b, b"upgrade again").await;
    }
    #[tokio::test]
    async fn silent_blackhole_is_detected_and_unacknowledged_input_is_replayed_once() {
        let (mut a, mut b) = (endpoint(), endpoint());
        let _relay = link(&a, &b, Kind::Relay).await;
        let direct = link(&a, &b, Kind::Direct).await;
        selected(&mut a, Kind::Direct).await;
        selected(&mut b, Kind::Direct).await;
        direct.mode.store(1, Ordering::SeqCst);
        a.app.write_all(b"execute-once").await.unwrap();
        selected(&mut a, Kind::Relay).await;
        let mut bytes = [0; 12];
        tokio::time::timeout(Duration::from_secs(1), b.app.read_exact(&mut bytes))
            .await
            .unwrap()
            .unwrap();
        assert_eq!(&bytes, b"execute-once");
        assert!(
            tokio::time::timeout(Duration::from_millis(120), b.app.read_u8())
                .await
                .is_err()
        );
    }
    #[tokio::test]
    async fn lost_ack_and_handover_do_not_duplicate_delivered_bytes() {
        let (mut a, mut b) = (endpoint(), endpoint());
        let _relay = link(&a, &b, Kind::Relay).await;
        let direct = link(&a, &b, Kind::Direct).await;
        selected(&mut a, Kind::Direct).await;
        selected(&mut b, Kind::Direct).await;
        direct.mode.store(2, Ordering::SeqCst);
        a.app.write_all(b"non-idempotent input").await.unwrap();
        let mut bytes = [0; 20];
        b.app.read_exact(&mut bytes).await.unwrap();
        assert_eq!(&bytes, b"non-idempotent input");
        drop(direct);
        selected(&mut a, Kind::Relay).await;
        a.app.write_all(b"next").await.unwrap();
        let mut next = [0; 4];
        tokio::time::timeout(Duration::from_secs(1), b.app.read_exact(&mut next))
            .await
            .unwrap()
            .unwrap();
        assert_eq!(&next, b"next");
        assert!(
            tokio::time::timeout(Duration::from_millis(120), b.app.read_u8())
                .await
                .is_err()
        );
    }
    #[tokio::test]
    async fn all_paths_can_reconnect_during_grace_and_expire_after_it() {
        let (mut a, mut b) = (endpoint(), endpoint());
        let relay = link(&a, &b, Kind::Relay).await;
        selected(&mut a, Kind::Relay).await;
        roundtrip(&mut a, &mut b, b"before").await;
        drop(relay);
        tokio::time::sleep(Duration::from_millis(50)).await;
        a.app.write_all(b"buffered").await.unwrap();
        let relay = link(&a, &b, Kind::Relay).await;
        selected(&mut a, Kind::Relay).await;
        let mut bytes = [0; 8];
        tokio::time::timeout(Duration::from_secs(1), b.app.read_exact(&mut bytes))
            .await
            .unwrap()
            .unwrap();
        assert_eq!(&bytes, b"buffered");
        drop(relay);
        let result = tokio::time::timeout(Duration::from_secs(2), &mut a.task.0)
            .await
            .unwrap()
            .unwrap();
        assert!(result.unwrap_err().to_string().contains("expired"));
    }
    #[tokio::test]
    async fn relay_loss_does_not_interrupt_direct_and_warm_relay_can_be_replaced() {
        let (mut a, mut b) = (endpoint(), endpoint());
        let relay = link(&a, &b, Kind::Relay).await;
        let direct = link(&a, &b, Kind::Direct).await;
        selected(&mut a, Kind::Direct).await;
        selected(&mut b, Kind::Direct).await;
        drop(relay);
        roundtrip(&mut a, &mut b, b"survives upstream reconnect").await;
        let _relay = link(&a, &b, Kind::Relay).await;
        tokio::time::sleep(Duration::from_millis(40)).await;
        drop(direct);
        selected(&mut a, Kind::Relay).await;
        roundtrip(&mut a, &mut b, b"new relay same session").await;
    }
    #[tokio::test]
    async fn backpressure_is_bounded_and_does_not_block_reverse_traffic_or_heartbeats() {
        let (mut a, b) = (endpoint(), endpoint());
        let _relay = link(&a, &b, Kind::Relay).await;
        selected(&mut a, Kind::Relay).await;
        let (mut ar, mut aw) = tokio::io::split(a.app);
        let (mut br, mut bw) = tokio::io::split(b.app);
        let large = vec![42u8; WINDOW * 4];
        let write = tokio::spawn(async move {
            aw.write_all(&large).await.unwrap();
            aw
        });
        tokio::time::sleep(Duration::from_millis(250)).await;
        assert!(
            !write.is_finished(),
            "bounded window must backpressure unread application output"
        );
        bw.write_all(b"keyboard").await.unwrap();
        let mut key = [0; 8];
        tokio::time::timeout(Duration::from_secs(1), ar.read_exact(&mut key))
            .await
            .unwrap()
            .unwrap();
        assert_eq!(&key, b"keyboard");
        assert_eq!(a.status.borrow().active, Some(Kind::Relay));
        let mut received = vec![0; WINDOW * 4];
        tokio::time::timeout(Duration::from_secs(4), br.read_exact(&mut received))
            .await
            .unwrap()
            .unwrap();
        assert!(received.iter().all(|b| *b == 42));
        let _aw = write.await.unwrap();
    }
    #[tokio::test]
    async fn sustained_duplex_output_does_not_starve_either_direction() {
        let (mut a, b) = (endpoint(), endpoint());
        let _relay = link(&a, &b, Kind::Relay).await;
        selected(&mut a, Kind::Relay).await;
        let (mut ar, mut aw) = tokio::io::split(a.app);
        let (mut br, mut bw) = tokio::io::split(b.app);
        let (a_bytes, b_bytes) = (vec![0x55; WINDOW * 4], vec![0xaa; WINDOW * 4]);
        let (mut a_read, mut b_read) = (vec![0; b_bytes.len()], vec![0; a_bytes.len()]);
        tokio::time::timeout(Duration::from_secs(4), async {
            tokio::try_join!(
                aw.write_all(&a_bytes),
                ar.read_exact(&mut a_read),
                bw.write_all(&b_bytes),
                br.read_exact(&mut b_read)
            )
            .unwrap();
        })
        .await
        .unwrap();
        assert_eq!(a_read, b_bytes);
        assert_eq!(b_read, a_bytes);
    }
    #[tokio::test]
    async fn oversized_frames_invalid_ack_and_unvalidated_paths_are_rejected() {
        let mut a = endpoint();
        let (stream, mut attacker) = tokio::io::duplex(1024);
        a.control
            .attach(Kind::Direct, Carrier::new(stream, ()))
            .await
            .unwrap();
        attacker.write_u32(u32::MAX).await.unwrap();
        tokio::time::sleep(Duration::from_millis(40)).await;
        assert!(!a.status.borrow().direct);
        assert_eq!(a.status.borrow().active, None);
        let (stream, mut attacker) = tokio::io::duplex(1024);
        a.control
            .attach(Kind::Relay, Carrier::new(stream, ()))
            .await
            .unwrap();
        write_frame(&mut attacker, Frame::control(ACK, 1))
            .await
            .unwrap();
        tokio::time::sleep(Duration::from_millis(40)).await;
        assert!(!a.status.borrow().relay);
        a.control.fail("test fatal".into()).await;
        assert!(
            (&mut a.task.0)
                .await
                .unwrap()
                .unwrap_err()
                .to_string()
                .contains("test fatal")
        );
    }
    #[tokio::test]
    async fn abandoned_session_table_has_a_hard_limit() {
        let sessions = HostSessions::default();
        for _ in 0..64 {
            sessions.create().unwrap();
        }
        assert!(sessions.create().unwrap_err().to_string().contains("limit"));
    }
    #[tokio::test]
    async fn session_capabilities_are_isolated_and_restart_never_creates_a_replay_target() {
        let sessions = HostSessions::default();
        let a = sessions.create().unwrap();
        let b = sessions.create().unwrap();
        assert_ne!(a, b);
        assert!(sessions.get(&a).is_some());
        assert!(sessions.get(&b).is_some());
        assert!(sessions.get(&"x".repeat(43)).is_none());
        assert!(HostSessions::default().get(&a).is_none());
        sessions.get(&a).unwrap().fail("closed".into()).await;
        tokio::task::yield_now().await;
        assert!(sessions.get(&a).is_none());
        assert!(sessions.get(&b).is_some());
    }
}
