//! Stdio staging only. No fragment reaches the runtime. A verified commit writes
//! one existing attach Input frame, preserving stream-host stdin atomicity.
use anyhow::{Context, Result, bail, ensure};
use base64::Engine;
use texo_proto::attach::{ClientFrame, HostFrame, MAX_INPUT_PAYLOAD};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    collections::HashMap,
    path::Path,
    sync::{Arc, Mutex},
    time::{Duration, SystemTime, UNIX_EPOCH},
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::unix::OwnedWriteHalf,
    task::JoinHandle,
    time::Instant,
};

// Transport resource budgets, not runtime attachment limits. Existing native
// attachment limits are read from the target's actual session_started event.
const CHUNK_BYTES: usize = 256 * 1024;
const UPLOAD_TTL: Duration = Duration::from_secs(120);
const RECEIPT_TTL: Duration = Duration::from_secs(600);
const IO_TIMEOUT: Duration = Duration::from_secs(10);
const MAX_ACTIVE: usize = 4;
const MAX_RECEIPTS: usize = 1024;
const MAX_PARTS: usize = 1024;

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
pub(crate) struct Identity {
    version: u32,
    instance: String,
    key: String,
    // Logical server timestamp + UUID. Expired identities cannot be restarted,
    // even after their small receipt tombstones have been reclaimed.
    intent: String,
    bytes: usize,
    sha256: String,
    epoch: Option<String>,
    #[serde(default)] runtime:Option<texo_proto::runtime::Attach>,
}
impl Identity {
    fn slot(&self) -> String {
        format!("{}/{}", self.key, self.intent)
    }
    fn created(&self) -> Result<u64> {
        let (time, id) = self
            .intent
            .split_once('-')
            .context("input intent requires timestamp and UUID")?;
        ensure!(
            time.len() <= 20
                && !time.is_empty()
                && time.bytes().all(|b| b.is_ascii_digit())
                && (time.len() == 1 || !time.starts_with('0'))
                && valid_uuid(id),
            "invalid input intent UUID"
        );
        Ok(time.parse()?)
    }
    fn validate(&self) -> Result<()> {
        ensure!(
            valid_uuid(&self.instance) && self.intent.len() <= 57,
            "invalid upload instance or input intent length"
        );
        let (machine, session) = self
            .key
            .split_once('/')
            .context("input target requires machine/session")?;
        ensure!(
            self.version == 1
                && self.key.len() <= 256
                && !machine.is_empty()
                && machine
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
                && !session.is_empty()
                && session.bytes().all(|b| b.is_ascii_alphanumeric()),
            "invalid input target/version"
        );
        ensure!(
            self.bytes > 0 && self.bytes <= MAX_INPUT_PAYLOAD && valid_hash(&self.sha256),
            "input exceeds native attach budget or has invalid digest"
        );
        ensure!(
            self.epoch.as_ref().is_none_or(|s| s.len() <= 256),
            "invalid runtime epoch"
        );
        self.created()?;
        Ok(())
    }
}
fn valid_uuid(value: &str) -> bool {
    value.len() == 36
        && value.bytes().enumerate().all(|(i, b)| {
            if [8, 13, 18, 23].contains(&i) {
                b == b'-'
            } else {
                b.is_ascii_hexdigit()
            }
        })
}
fn valid_hash(value: &str) -> bool {
    value.len() == 64
        && value
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}
fn hash(bytes: &[u8]) -> String {
    format!("{:x}", Sha256::digest(bytes))
}
fn bounded_message(message: impl Into<String>) -> String {
    message.into().chars().take(2048).collect()
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Phase {
    Preparing,
    Receiving,
    Ready,
    Committing,
    Written,
    Rejected,
    Cancelled,
    Expired,
    Unknown,
}
impl Phase {
    fn name(self) -> &'static str {
        match self {
            Self::Preparing => "preparing",
            Self::Receiving => "receiving",
            Self::Ready => "ready",
            Self::Committing => "committing",
            Self::Written => "written",
            Self::Rejected => "rejected",
            Self::Cancelled => "cancelled",
            Self::Expired => "expired",
            Self::Unknown => "unknown",
        }
    }
    fn delivery(self) -> &'static str {
        match self {
            Self::Written => "written",
            Self::Rejected | Self::Cancelled | Self::Expired => "not_sent",
            Self::Preparing | Self::Receiving | Self::Ready => "staged",
            Self::Committing | Self::Unknown => "unknown",
        }
    }
    fn active(self) -> bool {
        matches!(
            self,
            Self::Preparing | Self::Receiving | Self::Ready | Self::Committing
        )
    }
}
struct Part {
    offset: usize,
    bytes: usize,
    sha256: String,
}
struct Record {
    info: Identity,
    phase: Phase,
    body: Vec<u8>,
    received: usize,
    parts: Vec<Part>,
    part_count: usize,
    connection: Option<Connection>,
    epoch: Option<String>,
    deadline: Instant,
    retain_until: Instant,
    message: String,
}
impl Record {
    fn preparing(info: Identity, remaining: Duration) -> Self {
        let now = Instant::now();
        Self {
            info,
            phase: Phase::Preparing,
            body: Vec::new(),
            received: 0,
            parts: Vec::new(),
            part_count: 0,
            connection: None,
            epoch: None,
            deadline: now + remaining,
            retain_until: now + RECEIPT_TTL,
            message: String::new(),
        }
    }
    fn finish(&mut self, phase: Phase, message: impl Into<String>) {
        self.phase = phase;
        // Receipt metadata is bounded independently of the staged body. Keep
        // Unicode intact and never echo an unbounded upstream diagnostic.
        self.message = bounded_message(message);
        self.body = Vec::new();
        self.connection = None;
        self.parts = Vec::new();
    }
    fn reply(&self, fresh: bool) -> Value {
        json!({"version":1,"upload":self.info,"state":self.phase.name(),"delivery":self.phase.delivery(),"received":self.received,"next":self.part_count,"fresh":fresh,"message":self.message})
    }
}
type Store = Arc<Mutex<HashMap<String, Record>>>;
pub(crate) struct Uploads {
    store: Store,
    instance: String,
    started: Instant,
    wall_origin: u64,
    requests: Arc<tokio::sync::Semaphore>,
}
impl Uploads {
    pub(crate) fn new() -> Self {
        let store: Store = Arc::new(Mutex::new(HashMap::new()));
        let weak = Arc::downgrade(&store);
        tokio::spawn(async move {
            let mut ticks = tokio::time::interval(Duration::from_secs(5));
            loop {
                ticks.tick().await;
                let Some(store) = weak.upgrade() else { break };
                sweep(&mut store.lock().unwrap(), Instant::now());
            }
        });
        Self {
            store,
            instance: texo_proto::creation::format_id(&rand::random::<[u8; 16]>()),
            started: Instant::now(),
            wall_origin: SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap_or_default()
                .as_millis() as u64,
            requests: Arc::new(tokio::sync::Semaphore::new(MAX_ACTIVE * 2)),
        }
    }
    fn now_ms(&self) -> u64 {
        self.wall_origin
            .saturating_add(self.started.elapsed().as_millis() as u64)
    }
    pub(crate) fn capabilities(&self) -> Value {
        json!({"version":1,"instance":self.instance,"server_time_ms":self.now_ms(),"frame_bytes":texo_proto::stdio::MAX_PAYLOAD,"chunk_bytes":CHUNK_BYTES,"max_parts":MAX_PARTS,"max_input_bytes":MAX_INPUT_PAYLOAD,"upload_ttl_ms":UPLOAD_TTL.as_millis(),"receipt_ttl_ms":RECEIPT_TTL.as_millis()})
    }
    pub(crate) fn runtime_capabilities(&self)->Value{let mut value=self.capabilities();value["runtime_attach"]=json!(1);value}
    pub(crate) async fn handle_runtime(&self,run_dir:&Path,body:&str)->(u16,Vec<u8>){
        let valid=(||->Result<()>{let info:Identity=serde_json::from_str(body)?;info.validate()?;crate::serve::require_runtime(&info.key,info.runtime.as_ref(),"agent_stream")?;Ok(())})();
        if let Err(error)=valid{return(400,serde_json::to_vec(&json!({"version":1,"delivery":"not_sent","message":bounded_message(format!("{error:#}"))})).unwrap());}
        self.handle(run_dir,body).await
    }
    pub(crate) async fn handle(&self, run_dir: &Path, body: &str) -> (u16, Vec<u8>) {
        let Ok(_permit) = self.requests.clone().try_acquire_owned() else {
            return (503,br#"{"version":1,"delivery":"unknown","message":"input upload request budget occupied"}"#.to_vec());
        };
        let result = self.apply(run_dir, body).await;
        let (status, value) = match result {
            Ok(pair) => pair,
            Err(error) => (
                400,
                json!({"version":1,"delivery":"not_sent","message":bounded_message(format!("{error:#}"))}),
            ),
        };
        (status, serde_json::to_vec(&value).expect("upload JSON"))
    }
    async fn apply(&self, run_dir: &Path, body: &str) -> Result<(u16, Value)> {
        let request: Value = serde_json::from_str(body)?;
        let info: Identity = serde_json::from_value(request.clone())
            .map_err(|_| anyhow::anyhow!("invalid input upload identity"))?;
        info.validate()?;
        if info.instance != self.instance {
            return Ok((
                200,
                unknown(
                    &info,
                    "Core identity changed; check the original session, do not resend",
                ),
            ));
        }
        {
            sweep(&mut self.store.lock().unwrap(), Instant::now());
        }
        let op = request["op"].as_str().context("missing upload operation")?;
        if op == "begin" {
            return self.begin(run_dir, info).await;
        }
        if op == "commit" {
            return self.commit(run_dir, info).await;
        }
        let mut records = self.store.lock().unwrap();
        // Cancellation may overtake begin on the multiplexed stdio connection.
        // A fresh identity absent from this instance has never been delivered:
        // receipts outlive every valid begin timestamp. Reserve a tombstone so a
        // delayed begin cannot revive it. Old/missing receipts remain unknown.
        if op == "cancel" && !records.contains_key(&info.slot()) {
            let now_ms = self.now_ms();
            let created = info.created()?;
            if created <= now_ms.saturating_add(5_000)
                && now_ms.saturating_sub(created) < UPLOAD_TTL.as_millis() as u64
                && records.len() < MAX_RECEIPTS
            {
                let mut record = Record::preparing(info.clone(), UPLOAD_TTL);
                record.finish(
                    Phase::Cancelled,
                    "upload cancelled before begin/runtime delivery",
                );
                records.insert(info.slot(), record);
            }
        }
        let Some(record) = records.get_mut(&info.slot()) else {
            return Ok((
                200,
                unknown(
                    &info,
                    "upload receipt is unavailable; check the original session",
                ),
            ));
        };
        if record.info != info {
            return Ok((
                409,
                unknown(
                    &info,
                    "upload identity does not match its original target/input",
                ),
            ));
        }
        match op {
            "status" => Ok((200, record.reply(false))),
            "cancel" => {
                if matches!(
                    record.phase,
                    Phase::Preparing | Phase::Receiving | Phase::Ready
                ) {
                    record.finish(Phase::Cancelled, "upload cancelled before runtime delivery");
                }
                Ok((200, record.reply(false)))
            }
            "part" => {
                if !matches!(record.phase, Phase::Receiving | Phase::Ready) {
                    return Ok((200, record.reply(false)));
                }
                let accepted = accept_part(record, &request);
                if let Err(error) = accepted {
                    record.finish(Phase::Rejected, format!("{error:#}"));
                    return Ok((409, record.reply(false)));
                }
                Ok((200, record.reply(false)))
            }
            _ => bail!("unsupported upload operation"),
        }
    }
    async fn begin(&self, run_dir: &Path, info: Identity) -> Result<(u16, Value)> {
        {
            let mut records = self.store.lock().unwrap();
            if let Some(record) = records.get(&info.slot()) {
                return Ok(if record.info == info {
                    (200, record.reply(false))
                } else {
                    (
                        409,
                        unknown(&info, "input intent was already bound to another payload"),
                    )
                });
            }
            let created = info.created()?;
            let now_ms = self.now_ms();
            if created > now_ms.saturating_add(5_000)
                || now_ms.saturating_sub(created) >= UPLOAD_TTL.as_millis() as u64
            {
                return Ok((
                    200,
                    unknown(
                        &info,
                        "input intent is expired or has an invalid timestamp; never replay it",
                    ),
                ));
            }
            ensure!(
                records.len() < MAX_RECEIPTS
                    && records.values().filter(|r| r.phase.active()).count() < MAX_ACTIVE,
                "input upload resource budget is occupied"
            );
            let remaining =
                UPLOAD_TTL.saturating_sub(Duration::from_millis(now_ms.saturating_sub(created)));
            records.insert(info.slot(), Record::preparing(info.clone(), remaining));
        }
        let mut guard = OperationGuard {
            store: self.store.clone(),
            slot: info.slot(),
            committing: false,
            complete: false,
        };
        let prepared = tokio::time::timeout(IO_TIMEOUT, async {
            let policy = read_policy(run_dir, &info.key,info.runtime.as_ref()).await?;
            if let Some(expected) = &info.epoch {
                ensure!(
                    policy.epoch == *expected,
                    "runtime history changed before upload"
                );
            }
            let connection = Connection::open(run_dir, &info.key, info.bytes,info.runtime.as_ref()).await?;
            Ok::<_, anyhow::Error>((policy, connection))
        })
        .await;
        let mut records = self.store.lock().unwrap();
        let record = records
            .get_mut(&info.slot())
            .context("upload no longer available")?;
        if record.phase != Phase::Preparing {
            guard.complete = true;
            return Ok((200, record.reply(false)));
        }
        match prepared {
            Ok(Ok((policy, connection))) => {
                record.body = Vec::with_capacity(info.bytes);
                record.connection = Some(connection);
                record.epoch = Some(policy.epoch);
                record.phase = Phase::Receiving;
            }
            Ok(Err(error)) => record.finish(
                Phase::Rejected,
                format!("target cannot accept this upload: {error:#}"),
            ),
            Err(_) => record.finish(
                Phase::Rejected,
                "target input capability check timed out; no prompt was sent",
            ),
        }
        guard.complete = true;
        Ok((200, record.reply(true)))
    }
    async fn commit(&self, run_dir: &Path, info: Identity) -> Result<(u16, Value)> {
        let epoch = {
            let mut records = self.store.lock().unwrap();
            let Some(record) = records.get_mut(&info.slot()) else {
                return Ok((200, unknown(&info, "upload receipt unavailable")));
            };
            if record.info != info {
                return Ok((409, unknown(&info, "upload identity mismatch")));
            }
            if record.phase != Phase::Ready {
                if record.phase == Phase::Receiving {
                    record.finish(
                        Phase::Rejected,
                        "input is incomplete; missing fragments were not delivered",
                    );
                }
                return Ok((200, record.reply(false)));
            }
            record.epoch.clone().context("missing runtime identity")?
        };
        // Recheck the actual runtime directory at dispatch, not a client-supplied
        // attachment ceiling. A cancel can still win while this read is pending.
        let policy = tokio::time::timeout(IO_TIMEOUT, read_policy(run_dir, &info.key,info.runtime.as_ref())).await;
        let (mut connection, bytes) = {
            let mut records = self.store.lock().unwrap();
            sweep(&mut records, Instant::now());
            let record = records.get_mut(&info.slot()).context("upload expired")?;
            if record.phase != Phase::Ready {
                return Ok((200, record.reply(false)));
            }
            let validation = match policy {
                Ok(Ok(policy)) => {
                    if policy.epoch != epoch {
                        Err(anyhow::anyhow!("runtime changed during upload"))
                    } else {
                        policy.validate(&record.body)
                    }
                }
                Ok(Err(error)) => Err(error),
                Err(_) => Err(anyhow::anyhow!(
                    "runtime directory check timed out before delivery"
                )),
            };
            if let Err(error) = validation {
                record.finish(Phase::Rejected, format!("{error:#}"));
                return Ok((200, record.reply(false)));
            }
            let connection = record
                .connection
                .take()
                .context("input connection missing")?;
            if connection
                .reader
                .as_ref()
                .is_none_or(JoinHandle::is_finished)
            {
                record.finish(
                    Phase::Rejected,
                    "original stream host disconnected before delivery",
                );
                return Ok((200, record.reply(false)));
            }
            record.phase = Phase::Committing;
            (connection, std::mem::take(&mut record.body))
        };
        let mut guard = OperationGuard {
            store: self.store.clone(),
            slot: info.slot(),
            committing: true,
            complete: false,
        };
        let sent = tokio::time::timeout(IO_TIMEOUT, connection.deliver(&bytes)).await;
        let mut records = self.store.lock().unwrap();
        let record = records
            .get_mut(&info.slot())
            .context("input receipt no longer available")?;
        match sent {
            Ok(Ok(())) => record.finish(
                Phase::Written,
                "host transport received the complete input; await runtime user_message",
            ),
            Ok(Err(error)) => record.finish(
                Phase::Unknown,
                format!("input delivery is unconfirmed: {error:#}"),
            ),
            Err(_) => record.finish(Phase::Unknown, "input delivery timed out; do not resend"),
        }
        guard.complete = true;
        Ok((200, record.reply(false)))
    }
}
fn unknown(info: &Identity, message: &str) -> Value {
    json!({"version":1,"upload":info,"state":"unknown","delivery":"unknown","message":message})
}
fn sweep(records: &mut HashMap<String, Record>, now: Instant) {
    for record in records.values_mut() {
        if now >= record.deadline && record.phase.active() {
            let phase = if record.phase == Phase::Committing {
                Phase::Unknown
            } else {
                Phase::Expired
            };
            record.finish(phase, "input upload deadline expired");
        }
    }
    records.retain(|_, record| now < record.retain_until || record.phase.active());
}
struct OperationGuard {
    store: Store,
    slot: String,
    committing: bool,
    complete: bool,
}
impl Drop for OperationGuard {
    fn drop(&mut self) {
        if self.complete {
            return;
        }
        if let Some(record) = self.store.lock().unwrap().get_mut(&self.slot) {
            if matches!(record.phase, Phase::Preparing | Phase::Committing) {
                record.finish(
                    if self.committing {
                        Phase::Unknown
                    } else {
                        Phase::Rejected
                    },
                    "input operation disconnected before confirmation",
                );
            }
        }
    }
}
fn accept_part(record: &mut Record, request: &Value) -> Result<()> {
    let index = usize::try_from(
        request["index"]
            .as_u64()
            .context("missing fragment index")?,
    )?;
    let offset = usize::try_from(
        request["offset"]
            .as_u64()
            .context("missing fragment offset")?,
    )?;
    let digest = request["chunk_sha256"]
        .as_str()
        .context("missing fragment digest")?;
    let encoded = request["data"].as_str().context("missing fragment bytes")?;
    ensure!(
        valid_hash(digest) && encoded.len() <= CHUNK_BYTES.div_ceil(3) * 4,
        "fragment is too large or has invalid digest"
    );
    let bytes = base64::engine::general_purpose::STANDARD.decode(encoded)?;
    ensure!(
        !bytes.is_empty() && bytes.len() <= CHUNK_BYTES && hash(&bytes) == digest,
        "fragment checksum mismatch"
    );
    if index < record.parts.len() {
        let previous = &record.parts[index];
        ensure!(
            previous.offset == offset
                && previous.bytes == bytes.len()
                && previous.sha256 == digest
                && record.body.get(offset..offset.saturating_add(bytes.len()))
                    == Some(bytes.as_slice()),
            "conflicting duplicate fragment"
        );
        return Ok(());
    }
    ensure!(
        record.phase == Phase::Receiving
            && index == record.parts.len()
            && offset == record.body.len(),
        "fragment is out of order or a preceding fragment is missing"
    );
    ensure!(
        record.parts.len() < MAX_PARTS,
        "input fragment count exceeds transport budget"
    );
    ensure!(
        record.body.len().saturating_add(bytes.len()) <= record.info.bytes,
        "fragment exceeds declared input length"
    );
    record.body.extend_from_slice(&bytes);
    record.received = record.body.len();
    record.parts.push(Part {
        offset,
        bytes: bytes.len(),
        sha256: digest.to_owned(),
    });
    record.part_count = record.parts.len();
    if record.body.len() == record.info.bytes {
        ensure!(
            hash(&record.body) == record.info.sha256,
            "complete input checksum mismatch"
        );
        record.phase = Phase::Ready;
    }
    Ok(())
}

struct Policy {
    epoch: String,
    images: bool,
    files: bool,
    steer: bool,
    each: usize,
    total: Option<usize>,
    ready: bool,
    blocked: bool,
    busy: bool,
    turn: Option<String>,
    expected_turn: bool,
}
impl Policy {
    fn from_snapshot(value: &Value) -> Result<Self> {
        ensure!(
            value["type"] == "panel_snapshot" && value["version"] == 1,
            "target does not provide an authoritative runtime directory"
        );
        let session = value["state"]
            .as_array()
            .and_then(|rows| {
                rows.iter()
                    .rev()
                    .find(|row| row["type"] == "session_started")
            })
            .context("runtime directory is unavailable")?;
        let state = value["state"].as_array().context("runtime state missing")?;
        let configuration = state.iter().rev().find(|row| {
            matches!(
                row["type"].as_str(),
                Some("configuration_applied" | "configuration_required" | "configuration_error")
            )
        });
        let ready = configuration
            .is_some_and(|c| c["type"] == "configuration_applied" || c["ready"] == true);
        let blocked = state.iter().any(|row| {
            row["type"] == "approval_required"
                || row["type"] == "user_input_required" && row["delivery"] != "async"
        });
        let start = state.iter().rev().find(|row| row["type"] == "turn_started");
        let end = state
            .iter()
            .filter(|row| {
                matches!(
                    row["type"].as_str(),
                    Some(
                        "turn_completed" | "turn_cancelled" | "turn_failed" | "background_cleared"
                    )
                )
            })
            .filter_map(|row| row["seq"].as_u64())
            .max()
            .unwrap_or(0);
        let busy = start.is_some_and(|row| row["seq"].as_u64().unwrap_or(0) > end);
        let turn = start
            .and_then(|row| row["turn_id"].as_str())
            .map(str::to_owned);
        let supports = |feature: &str| {
            session["capabilities"]
                .as_array()
                .is_some_and(|caps| caps.iter().any(|c| c == feature))
        };
        let legacy_ctx =
            session["agent"] == "texo-agent" && session.get("protocol_version").is_none();
        let each = session["limits"]["attachment_bytes"]
            .as_u64()
            .and_then(|n| usize::try_from(n).ok())
            .unwrap_or(if legacy_ctx {
                6 * 1024 * 1024
            } else {
                crate::agent_panel::MAX_ATTACHMENT_BYTES
            })
            .clamp(1, crate::agent_panel::MAX_ATTACHMENT_BYTES);
        let total = session["limits"]["attachments_total_bytes"]
            .as_u64()
            .and_then(|n| usize::try_from(n).ok())
            .or(if legacy_ctx {
                Some(12 * 1024 * 1024)
            } else {
                None
            });
        Ok(Self {
            epoch: value["epoch"]
                .as_str()
                .context("runtime epoch missing")?
                .to_owned(),
            images: supports("images"),
            files: supports("files"),
            steer: supports("steer"),
            each,
            total,
            ready,
            blocked,
            busy,
            turn,
            expected_turn: supports("steer_expected_turn"),
        })
    }
    fn validate(&self, bytes: &[u8]) -> Result<()> {
        ensure!(
            bytes.last() == Some(&b'\n'),
            "input must include its NDJSON command terminator"
        );
        let input: Value = serde_json::from_slice(bytes)
            .context("input must be exactly one complete JSON command")?;
        ensure!(
            self.ready && !self.blocked,
            "runtime is not ready or is waiting for approval/answers; staged input was not delivered"
        );
        ensure!(
            matches!(input["type"].as_str(), Some("prompt" | "steer")),
            "chunk upload only accepts chat prompt/steer commands"
        );
        ensure!(
            input["type"] != "steer" || self.steer,
            "runtime does not support steering"
        );
        ensure!(
            !self.busy || self.steer,
            "runtime cannot accept input while busy"
        );
        ensure!(
            input["type"] != "steer" || self.busy,
            "steer requires an active turn"
        );
        if self.busy && self.expected_turn {
            ensure!(
                input["type"] == "steer"
                    && self
                        .turn
                        .as_deref()
                        .is_some_and(|id| input["expected_turn_id"] == id),
                "active turn changed during upload"
            );
        }
        let mut count = 0;
        let mut total = 0usize;
        for (kind, supported) in [("images", self.images), ("files", self.files)] {
            if input.get(kind).is_none() {
                continue;
            }
            let rows = input[kind].as_array().context("invalid attachments")?;
            ensure!(
                rows.is_empty() || supported,
                "runtime does not support this attachment kind"
            );
            for attachment in rows {
                count += 1;
                ensure!(
                    count <= crate::agent_panel::MAX_ATTACHMENTS,
                    "too many attachments"
                );
                ensure!(
                    attachment["name"].as_str().is_some() && attachment["mime"].as_str().is_some(),
                    "attachment metadata is incomplete"
                );
                let encoded = attachment["base64"]
                    .as_str()
                    .context("attachment data is missing")?;
                let decoded = base64::engine::general_purpose::STANDARD.decode(encoded)?;
                ensure!(
                    decoded.len() <= self.each,
                    "attachment exceeds the current runtime per-file limit"
                );
                total = total
                    .checked_add(decoded.len())
                    .context("attachment total overflow")?;
                ensure!(
                    self.total.is_none_or(|limit| total <= limit),
                    "attachments exceed the current runtime total limit"
                );
            }
        }
        ensure!(
            count > 0 || input["text"].as_str().is_some_and(|s| !s.trim().is_empty()),
            "empty chat input"
        );
        Ok(())
    }
}

async fn read_policy(run_dir: &Path, key: &str,runtime:Option<&texo_proto::runtime::Attach>) -> Result<Policy> {
    let mut socket = crate::serve::attach_bound(run_dir, &format!("{key}?sync=1"),runtime).await?;
    let mut frames = Vec::new();
    let mut lines = Vec::new();
    let mut staged: Option<String> = None;
    let mut chunk = [0; 16 * 1024];
    loop {
        let n = socket.read(&mut chunk).await?;
        ensure!(n > 0, "runtime directory disconnected");
        frames.extend_from_slice(&chunk[..n]);
        while let Some((frame, used)) = HostFrame::decode(&frames)? {
            frames.drain(..used);
            if let HostFrame::Output(bytes) = frame {
                lines.extend_from_slice(&bytes);
                ensure!(
                    lines.len() <= MAX_INPUT_PAYLOAD,
                    "runtime directory exceeds its bounded envelope"
                );
                while let Some(end) = lines.iter().position(|b| *b == b'\n') {
                    let line: Vec<u8> = lines.drain(..=end).collect();
                    let value: Value = serde_json::from_slice(&line)?;
                    match value["type"].as_str() {
                        Some("panel_sync_begin") => staged = Some(String::new()),
                        Some("panel_sync_part") => {
                            let text = value["data"]
                                .as_str()
                                .context("invalid directory fragment")?;
                            let buffer = staged
                                .as_mut()
                                .context("missing directory fragment start")?;
                            ensure!(
                                buffer.len() + text.len() <= MAX_INPUT_PAYLOAD,
                                "runtime directory exceeds its bounded envelope"
                            );
                            buffer.push_str(text);
                        }
                        Some("panel_sync_end") => {
                            return Policy::from_snapshot(&serde_json::from_str(
                                &staged.take().context("missing directory fragments")?,
                            )?);
                        }
                        Some("panel_snapshot") => return Policy::from_snapshot(&value),
                        Some("panel_error") => bail!("runtime directory rejected the query"),
                        _ => bail!("target lacks the runtime directory protocol"),
                    }
                }
            } else {
                bail!("runtime directory is not an agent stream");
            }
        }
    }
}
struct Connection {
    writer: OwnedWriteHalf,
    reader: Option<JoinHandle<Result<()>>>,
    receipt_nonce: [u8; 16],
    confirmation: Option<tokio::sync::oneshot::Receiver<()>>,
}
impl Connection {
    async fn open(run_dir: &Path, key: &str, bytes: usize,runtime:Option<&texo_proto::runtime::Attach>) -> Result<Self> {
        let mut socket = crate::serve::attach_bound(run_dir, key,runtime).await?;
        let nonce: [u8; 16] = rand::random();
        let expected: String = nonce.iter().map(|b| format!("{b:02x}")).collect();
        socket
            .write_all(&ClientFrame::ProbeAgentInput { nonce }.to_bytes())
            .await?;
        let mut frames = Vec::new();
        let mut chunk = [0; 16 * 1024];
        'probe: loop {
            let n = socket.read(&mut chunk).await?;
            ensure!(
                n > 0,
                "stream host does not support verified large input; update/reopen it before sending"
            );
            frames.extend_from_slice(&chunk[..n]);
            while let Some((frame, used)) = HostFrame::decode(&frames)? {
                frames.drain(..used);
                if let HostFrame::Output(data) = frame {
                    if let Ok(value) = serde_json::from_slice::<Value>(&data) {
                        if value["type"] == "agent_input_transport" && value["nonce"] == expected {
                            ensure!(
                                value["version"] == 1
                                    && value["input_barrier"] == true
                                    && value["max_input_bytes"]
                                        .as_u64()
                                        .is_some_and(|max| bytes as u64 <= max),
                                "target host cannot accept this complete input"
                            );
                            break 'probe;
                        }
                    }
                }
            }
        }
        let (mut read, writer) = socket.into_split();
        let receipt_nonce: [u8; 16] = rand::random();
        let expected: String = receipt_nonce.iter().map(|b| format!("{b:02x}")).collect();
        let (confirmed, confirmation) = tokio::sync::oneshot::channel();
        // Always drain replay/output, including during staging. Otherwise a host
        // blocked on its replay cannot consume the eventual Input/Detach.
        let reader = tokio::spawn(async move {
            let mut discard = [0; 16 * 1024];
            let mut confirmed = Some(confirmed);
            loop {
                while let Some((frame, used)) = HostFrame::decode(&frames)? {
                    frames.drain(..used);
                    if let HostFrame::Output(data) = frame {
                        if let Ok(value) = serde_json::from_slice::<Value>(&data) {
                            if value["type"] == "agent_input_transport"
                                && value["version"] == 1
                                && value["input_barrier"] == true
                                && value["nonce"] == expected
                            {
                                if let Some(sender) = confirmed.take() {
                                    let _ = sender.send(());
                                }
                            }
                        }
                    }
                }
                let n = read.read(&mut discard).await?;
                if n == 0 {
                    return Ok(());
                }
                frames.extend_from_slice(&discard[..n]);
            }
        });
        Ok(Self {
            writer,
            reader: Some(reader),
            receipt_nonce,
            confirmation: Some(confirmation),
        })
    }
    async fn deliver(&mut self, bytes: &[u8]) -> Result<()> {
        let mut header = ClientFrame::Input(Vec::new()).to_bytes();
        header[1..5].copy_from_slice(&(bytes.len() as u32).to_be_bytes());
        self.writer.write_all(&header).await?;
        self.writer.write_all(bytes).await?;
        // A second nonce is an ordered barrier after this complete Input, not
        // another input. EOF alone cannot prove the host consumed the command.
        self.writer
            .write_all(
                &ClientFrame::ProbeAgentInput {
                    nonce: self.receipt_nonce,
                }
                .to_bytes(),
            )
            .await?;
        self.writer
            .write_all(&ClientFrame::Detach.to_bytes())
            .await?;
        self.writer.flush().await?;
        self.confirmation
            .take()
            .context("missing host receipt")?
            .await
            .context("host closed without confirming the complete input")?;
        self.reader
            .as_mut()
            .context("input receipt reader unavailable")?
            .await??;
        self.reader.take();
        Ok(())
    }
}
impl Drop for Connection {
    fn drop(&mut self) {
        if let Some(reader) = self.reader.take() {
            reader.abort();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::{AsyncBufReadExt, BufReader};
    use tokio::net::UnixListener;

    struct Broker {
        root: tempfile::TempDir,
        task: JoinHandle<()>,
        inputs: Arc<Mutex<Vec<(String, Vec<u8>)>>>,
        receipt_gate: Arc<tokio::sync::Notify>,
        policy: Arc<Mutex<Option<Value>>>,
        acknowledge_input: Arc<std::sync::atomic::AtomicBool>,
    }
    impl Drop for Broker {
        fn drop(&mut self) {
            self.task.abort();
            self.receipt_gate.notify_waiters();
        }
    }
    fn policy_snapshot(session: &str, each: usize, total: usize) -> Value {
        json!({"type":"panel_snapshot","version":1,"epoch":format!("epoch-{session}"),"sequence":2,"events":[],
            "state":[{"seq":1,"type":"session_started","agent":"offline-adapter","protocol_version":1,
                "capabilities":["prompt","files","images","steer"],"limits":{"attachment_bytes":each,"attachments_total_bytes":total}},
                {"seq":2,"type":"configuration_applied"}]})
    }
    async fn make_broker(probe: bool, hold_receipt: bool, each: usize, total: usize) -> Broker {
        let root = tempfile::tempdir_in("/tmp").unwrap();
        let listener = UnixListener::bind(root.path().join("broker.sock")).unwrap();
        let inputs = Arc::new(Mutex::new(Vec::new()));
        let received = inputs.clone();
        let receipt_gate = Arc::new(tokio::sync::Notify::new());
        let gate = receipt_gate.clone();
        let policy = Arc::new(Mutex::new(None::<Value>));
        let policies = policy.clone();
        let acknowledge_input = Arc::new(std::sync::atomic::AtomicBool::new(true));
        let acknowledgements = acknowledge_input.clone();
        let task = tokio::spawn(async move {
            let mut tasks = tokio::task::JoinSet::new();
            loop {
                tokio::select! {
                    connection = listener.accept() => {
                        let (socket,_) = connection.unwrap(); let received = received.clone(); let gate = gate.clone(); let policies = policies.clone(); let acknowledgements = acknowledgements.clone();
                        tasks.spawn(async move {
                            let mut reader = BufReader::new(socket); let mut line = String::new();
                            reader.read_line(&mut line).await.unwrap(); let request: Value = serde_json::from_str(&line).unwrap();
                            let session = request["session"].as_str().unwrap().to_owned();
                            reader.get_mut().write_all(b"{\"res\":\"ok\"}\n").await.unwrap();
                            if request["req"] == "attach_agent" {
                                let snapshot = policies.lock().unwrap().clone().unwrap_or_else(|| policy_snapshot(&session,each,total));
                                reader.get_mut().write_all(&HostFrame::Output(format!("{snapshot}\n").into_bytes()).to_bytes()).await.unwrap(); return;
                            }
                            let mut bytes = Vec::new(); let mut chunk = [0;65536];
                            loop {
                                let n = reader.read(&mut chunk).await.unwrap(); if n == 0 { return; } bytes.extend_from_slice(&chunk[..n]);
                                while let Some((frame,used)) = ClientFrame::decode(&bytes).unwrap() {
                                    bytes.drain(..used);
                                    match frame {
                                        ClientFrame::ProbeAgentInput { nonce } => {
                                            if !probe { return; }
                                            let nonce: String = nonce.iter().map(|b| format!("{b:02x}")).collect();
                                            let value = json!({"type":"agent_input_transport","version":1,"nonce":nonce,"max_input_bytes":MAX_INPUT_PAYLOAD,"input_barrier":true});
                                            reader.get_mut().write_all(&HostFrame::Output(format!("{value}\n").into_bytes()).to_bytes()).await.unwrap();
                                        }
                                        ClientFrame::Input(input) => {
                                            received.lock().unwrap().push((session.clone(),input));
                                            if !acknowledgements.load(std::sync::atomic::Ordering::SeqCst) { return; }
                                        }
                                        ClientFrame::Detach => { if hold_receipt { gate.notified().await; } return; }
                                        _ => {}
                                    }
                                }
                            }
                        });
                    }
                    Some(_) = tasks.join_next(), if !tasks.is_empty() => {}
                }
            }
        });
        Broker {
            root,
            task,
            inputs,
            receipt_gate,
            policy,
            acknowledge_input,
        }
    }
    fn info(service: &Uploads, session: &str, body: &[u8]) -> Identity {
        Identity {
            version: 1,
            instance: service.instance.clone(),
            key: format!("local/{session}"),
            intent: format!(
                "{}-{}",
                service.now_ms(),
                texo_proto::creation::format_id(&rand::random::<[u8; 16]>())
            ),
            bytes: body.len(),
            sha256: hash(body),
            epoch: Some(format!("epoch-{session}")),runtime:None,
        }
    }
    async fn op(
        service: &Uploads,
        broker: &Broker,
        info: &Identity,
        op: &str,
        fields: Value,
    ) -> Value {
        let mut value = serde_json::to_value(info).unwrap();
        value["op"] = op.into();
        for (key, value2) in fields.as_object().unwrap() {
            value[key] = value2.clone();
        }
        let (_, reply) = tokio::time::timeout(
            Duration::from_secs(5),
            service.handle(broker.root.path(), &value.to_string()),
        )
        .await
        .expect("bounded upload test");
        serde_json::from_slice(&reply).unwrap()
    }
    async fn stage(service: &Uploads, broker: &Broker, info: &Identity, body: &[u8], size: usize) {
        assert_eq!(
            op(service, broker, info, "begin", json!({})).await["state"],
            "receiving"
        );
        for (index, part) in body.chunks(size).enumerate() {
            let reply = op(service,broker,info,"part",json!({"index":index,"offset":index*size,"chunk_sha256":hash(part),"data":base64::engine::general_purpose::STANDARD.encode(part)})).await;
            assert!(
                reply["state"] == "receiving" || reply["state"] == "ready",
                "{reply}"
            );
        }
        assert!(
            broker.inputs.lock().unwrap().is_empty(),
            "staging must never forward a partial prompt"
        );
    }
    fn prompt(raw_bytes: usize) -> Vec<u8> {
        format!("{}\n",json!({"type":"prompt","text":"中文🦀","files":[{"name":"input.bin","mime":"application/octet-stream","base64":base64::engine::general_purpose::STANDARD.encode(vec![7;raw_bytes])}]})).into_bytes()
    }

    #[tokio::test]
    async fn identity_and_receipt_metadata_are_bounded_before_echo_or_storage() {
        let service = Uploads::new();
        let target = info(&service, "a123", &prompt(1));
        for field in ["instance", "intent", "epoch", "key", "version", "bytes"] {
            let mut request = serde_json::to_value(&target).unwrap();
            request["op"] = "begin".into();
            request[field] = "x".repeat(texo_proto::stdio::MAX_PAYLOAD - 4096).into();
            let request = request.to_string();
            assert!(request.len() < texo_proto::stdio::MAX_PAYLOAD);
            let (status, reply) = service.handle(Path::new("/nonexistent"), &request).await;
            assert_eq!(status, 400, "{field}");
            assert!(
                reply.len() < 1024,
                "oversized identity must never be reflected into a stdio response"
            );
            assert!(service.store.lock().unwrap().is_empty());
        }
        let mut alias = target.clone();
        alias.intent = format!("0{}", alias.intent);
        assert!(
            alias.validate().is_err(),
            "timestamp identities require canonical decimal representation"
        );
        let mut record = Record::preparing(target, UPLOAD_TTL);
        record.finish(Phase::Rejected, "诊断".repeat(16000));
        assert_eq!(record.message.chars().count(), 2048);
        assert!(record.reply(false).to_string().len() < 16 * 1024);
    }

    #[tokio::test]
    async fn normal_and_large_inputs_use_equivalent_fragments_and_commit_once() {
        for (raw, size) in [
            (12, 7),
            (3_200_000, CHUNK_BYTES),
            (3_200_000, CHUNK_BYTES - 17),
        ] {
            let broker = make_broker(true, false, 6 * 1024 * 1024, 12 * 1024 * 1024).await;
            let service = Uploads::new();
            let body = prompt(raw);
            let info = info(&service, "a123", &body);
            stage(&service, &broker, &info, &body, size).await;
            assert_eq!(
                op(&service, &broker, &info, "commit", json!({})).await["delivery"],
                "written"
            );
            assert_eq!(
                op(&service, &broker, &info, "commit", json!({})).await["delivery"],
                "written"
            );
            assert_eq!(*broker.inputs.lock().unwrap(), [("a123".into(), body)]);
        }
    }
    #[tokio::test]
    async fn duplicate_fragment_is_idempotent_but_conflicts_and_missing_fragments_never_deliver() {
        let broker = make_broker(true, false, 1024, 2048).await;
        let service = Uploads::new();
        let body = prompt(64);
        let first = info(&service, "a123", &body);
        op(&service, &broker, &first, "begin", json!({})).await;
        let part = &body[..20];
        let fields = json!({"index":0,"offset":0,"chunk_sha256":hash(part),"data":base64::engine::general_purpose::STANDARD.encode(part)});
        let one = op(&service, &broker, &first, "part", fields.clone()).await;
        assert_eq!(
            op(&service, &broker, &first, "part", fields.clone()).await["received"],
            one["received"]
        );
        let corrupt = json!({"index":0,"offset":0,"chunk_sha256":hash(b"different"),"data":base64::engine::general_purpose::STANDARD.encode(b"different")});
        assert_eq!(
            op(&service, &broker, &first, "part", corrupt).await["delivery"],
            "not_sent"
        );
        assert_eq!(
            op(&service, &broker, &first, "commit", json!({})).await["delivery"],
            "not_sent"
        );
        let second = info(&service, "a123", &body);
        op(&service, &broker, &second, "begin", json!({})).await;
        assert_eq!(op(&service,&broker,&second,"part",json!({"index":1,"offset":20,"chunk_sha256":hash(part),"data":base64::engine::general_purpose::STANDARD.encode(part)})).await["delivery"],"not_sent");
        let third = info(&service, "a123", &body);
        op(&service, &broker, &third, "begin", json!({})).await;
        op(&service, &broker, &third, "part", fields).await;
        assert_eq!(
            op(&service, &broker, &third, "commit", json!({})).await["delivery"],
            "not_sent"
        );
        assert!(broker.inputs.lock().unwrap().is_empty());
    }
    #[tokio::test]
    async fn session_binding_digest_and_runtime_limits_are_checked_at_commit() {
        let broker = make_broker(true, false, 32, 64).await;
        let service = Uploads::new();
        let body = prompt(40);
        let a = info(&service, "a123", &body);
        let mut b = a.clone();
        b.key = "local/b123".into();
        b.epoch = Some("epoch-b123".into());
        stage(&service, &broker, &a, &body, 64).await;
        assert_eq!(
            op(&service, &broker, &b, "status", json!({})).await["delivery"],
            "unknown"
        );
        assert_eq!(
            op(&service, &broker, &a, "commit", json!({})).await["delivery"],
            "not_sent"
        );
        assert!(broker.inputs.lock().unwrap().is_empty());
        let mut bad_digest = info(&service, "a123", &body);
        bad_digest.sha256 = "0".repeat(64);
        op(&service, &broker, &bad_digest, "begin", json!({})).await;
        let response = op(&service,&broker,&bad_digest,"part",json!({"index":0,"offset":0,"chunk_sha256":hash(&body),"data":base64::engine::general_purpose::STANDARD.encode(&body)})).await;
        assert_eq!(response["delivery"], "not_sent");
        let corrupt = info(&service, "a123", &body);
        op(&service, &broker, &corrupt, "begin", json!({})).await;
        assert_eq!(op(&service,&broker,&corrupt,"part",json!({"index":0,"offset":0,"chunk_sha256":"0".repeat(64),"data":base64::engine::general_purpose::STANDARD.encode(&body)})).await["delivery"],"not_sent");
        assert!(broker.inputs.lock().unwrap().is_empty());
    }
    #[tokio::test]
    async fn changed_runtime_limits_identity_approval_or_readiness_never_bypass_dispatch_validation()
     {
        for change in ["limit", "epoch", "approval", "question", "configuration"] {
            let broker = make_broker(true, false, 1024, 2048).await;
            let service = Uploads::new();
            let body = prompt(40);
            let a = info(&service, "a123", &body);
            stage(&service, &broker, &a, &body, 64).await;
            let mut policy = policy_snapshot("a123", 1024, 2048);
            match change {
                "limit" => policy["state"][0]["limits"]["attachments_total_bytes"] = 20.into(),
                "epoch" => policy["epoch"] = "new-runtime".into(),
                "approval" => policy["state"]
                    .as_array_mut()
                    .unwrap()
                    .push(json!({"type":"approval_required","seq":3,"approval_id":"must-confirm"})),
                "question" => policy["state"]
                    .as_array_mut()
                    .unwrap()
                    .push(json!({"type":"user_input_required","seq":3,"request_id":"must-answer"})),
                "configuration" => policy["state"][1]["type"] = "configuration_required".into(),
                _ => unreachable!(),
            }
            *broker.policy.lock().unwrap() = Some(policy);
            assert_eq!(
                op(&service, &broker, &a, "commit", json!({})).await["delivery"],
                "not_sent",
                "{change}"
            );
            assert!(broker.inputs.lock().unwrap().is_empty(), "{change}");
        }
    }
    #[test]
    fn native_attachment_budgets_steer_turn_and_single_complete_command_are_preserved() {
        let mut snapshot = policy_snapshot("a123", 6 * 1024 * 1024, 12 * 1024 * 1024);
        let policy = Policy::from_snapshot(&snapshot).unwrap();
        let mut input: Value = serde_json::from_slice(&prompt(6 * 1024 * 1024)).unwrap();
        let second = input["files"][0].clone();
        input["files"].as_array_mut().unwrap().push(second);
        let encode = |v: &Value| format!("{v}\n").into_bytes();
        assert!(
            policy.validate(&encode(&input)).is_ok(),
            "the actual 12 MiB total is supported, not a new small transport ceiling"
        );
        input["files"][0]["base64"] = base64::engine::general_purpose::STANDARD
            .encode(vec![7; 6 * 1024 * 1024 + 1])
            .into();
        assert!(policy.validate(&encode(&input)).is_err());
        assert!(
            policy
                .validate(b"{\"type\":\"prompt\",\"text\":\"unterminated\"}")
                .is_err()
        );
        assert!(policy.validate(b"{\"type\":\"prompt\",\"text\":\"one\"}\n{\"type\":\"prompt\",\"text\":\"two\"}\n").is_err());
        snapshot["state"][0]["capabilities"]
            .as_array_mut()
            .unwrap()
            .push("steer_expected_turn".into());
        snapshot["state"]
            .as_array_mut()
            .unwrap()
            .push(json!({"type":"turn_started","seq":3,"turn_id":"current"}));
        let policy = Policy::from_snapshot(&snapshot).unwrap();
        assert!(policy.validate(b"{\"type\":\"steer\",\"expected_turn_id\":\"current\",\"text\":\"continue\"}\n").is_ok());
        assert!(policy.validate(b"{\"type\":\"steer\",\"expected_turn_id\":\"previous\",\"text\":\"continue\"}\n").is_err());
        assert!(
            policy
                .validate(b"{\"type\":\"approval\",\"decision\":\"allow_once\"}\n")
                .is_err()
        );
        snapshot["state"][0]["capabilities"] = json!(["prompt"]);
        assert!(
            Policy::from_snapshot(&snapshot)
                .unwrap()
                .validate(&prompt(1))
                .is_err()
        );
    }
    #[tokio::test]
    async fn concurrent_sessions_share_neither_staged_bytes_nor_cancel_or_commit_receipts() {
        let broker = make_broker(true, false, 1024, 2048).await;
        let service = Uploads::new();
        let body_a = prompt(20);
        let body_b = prompt(30);
        let a = info(&service, "a123", &body_a);
        let mut b = info(&service, "b123", &body_b);
        b.intent = a.intent.clone();
        stage(&service, &broker, &a, &body_a, 31).await;
        stage(&service, &broker, &b, &body_b, 47).await;
        op(&service, &broker, &a, "cancel", json!({})).await;
        assert_eq!(
            op(&service, &broker, &b, "commit", json!({})).await["delivery"],
            "written"
        );
        assert_eq!(
            op(&service, &broker, &a, "status", json!({})).await["state"],
            "cancelled"
        );
        assert_eq!(*broker.inputs.lock().unwrap(), [("b123".into(), body_b)]);
    }
    #[tokio::test]
    async fn cancel_expiry_old_host_and_late_parts_are_not_sent() {
        let broker = make_broker(true, false, 1024, 2048).await;
        let service = Uploads::new();
        let body = prompt(64);
        let a = info(&service, "a123", &body);
        let overtaken = info(&service, "early", &body);
        assert_eq!(
            op(&service, &broker, &overtaken, "cancel", json!({})).await["state"],
            "cancelled"
        );
        assert_eq!(
            op(&service, &broker, &overtaken, "begin", json!({})).await["delivery"],
            "not_sent",
            "late begin must not revive an explicit cancellation"
        );
        stage(&service, &broker, &a, &body, 64).await;
        assert_eq!(
            op(&service, &broker, &a, "cancel", json!({})).await["state"],
            "cancelled"
        );
        assert_eq!(
            op(&service, &broker, &a, "commit", json!({})).await["delivery"],
            "not_sent"
        );
        assert_eq!(op(&service,&broker,&a,"part",json!({"index":0,"offset":0,"chunk_sha256":hash(&body),"data":base64::engine::general_purpose::STANDARD.encode(&body)})).await["state"],"cancelled");
        let b = info(&service, "b123", &body);
        stage(&service, &broker, &b, &body, 64).await;
        tokio::time::pause();
        tokio::time::advance(UPLOAD_TTL + Duration::from_secs(1)).await;
        assert_eq!(
            op(&service, &broker, &b, "status", json!({})).await["state"],
            "expired"
        );
        assert_eq!(
            op(&service, &broker, &b, "begin", json!({})).await["state"],
            "expired"
        );
        assert!(broker.inputs.lock().unwrap().is_empty());
        tokio::time::resume();
        let old = make_broker(false, false, 1024, 2048).await;
        let old_info = info(&service, "c123", &body);
        assert_eq!(
            op(&service, &old, &old_info, "begin", json!({})).await["delivery"],
            "not_sent"
        );
        assert!(old.inputs.lock().unwrap().is_empty());
    }
    #[tokio::test]
    async fn active_uploads_fragment_metadata_and_expired_intent_replays_are_bounded() {
        let broker = make_broker(true, false, 1024, 2048).await;
        let service = Uploads::new();
        let body = prompt(1);
        let mut targets = Vec::new();
        for i in 0..MAX_ACTIVE {
            let target = info(&service, &format!("a{i}"), &body);
            assert_eq!(
                op(&service, &broker, &target, "begin", json!({})).await["state"],
                "receiving"
            );
            targets.push(target);
        }
        let extra = info(&service, "extra", &body);
        assert_eq!(
            op(&service, &broker, &extra, "begin", json!({})).await["delivery"],
            "not_sent"
        );
        op(&service, &broker, &targets[0], "cancel", json!({})).await;
        assert_eq!(
            op(&service, &broker, &extra, "begin", json!({})).await["state"],
            "receiving"
        );
        tokio::time::pause();
        tokio::time::advance(RECEIPT_TTL + Duration::from_secs(1)).await;
        assert_eq!(
            op(&service, &broker, &extra, "begin", json!({})).await["delivery"],
            "unknown",
            "an expired identity cannot restart after its receipt is pruned"
        );
        tokio::time::resume();
        let body = format!(
            "{}\n",
            json!({"type":"prompt","text":"x".repeat(MAX_PARTS+100)})
        )
        .into_bytes();
        let target = info(&service, "parts", &body);
        op(&service, &broker, &target, "begin", json!({})).await;
        for (index, byte) in body[..=MAX_PARTS].iter().enumerate() {
            let reply = op(&service,&broker,&target,"part",json!({"index":index,"offset":index,"chunk_sha256":hash(&[*byte]),"data":base64::engine::general_purpose::STANDARD.encode([*byte])})).await;
            assert_eq!(
                reply["delivery"],
                if index == MAX_PARTS {
                    "not_sent"
                } else {
                    "staged"
                }
            );
        }
        assert!(broker.inputs.lock().unwrap().is_empty());
    }
    #[tokio::test]
    async fn eof_without_the_ordered_host_receipt_is_unknown_even_after_a_complete_input() {
        let broker = make_broker(true, false, 1024, 2048).await;
        let service = Uploads::new();
        let body = prompt(64);
        let target = info(&service, "a123", &body);
        stage(&service, &broker, &target, &body, 64).await;
        broker
            .acknowledge_input
            .store(false, std::sync::atomic::Ordering::SeqCst);
        assert_eq!(
            op(&service, &broker, &target, "commit", json!({})).await["delivery"],
            "unknown"
        );
        assert_eq!(
            op(&service, &broker, &target, "commit", json!({})).await["delivery"],
            "unknown"
        );
        assert_eq!(broker.inputs.lock().unwrap().len(), 1);
    }
    #[tokio::test]
    async fn lost_commit_receipt_is_unknown_and_never_replays_the_input() {
        let broker = make_broker(true, true, 1024, 2048).await;
        let service = Arc::new(Uploads::new());
        let body = prompt(64);
        let info = info(&service, "a123", &body);
        stage(&service, &broker, &info, &body, 64).await;
        let service2 = service.clone();
        let root = broker.root.path().to_owned();
        let mut request = serde_json::to_value(&info).unwrap();
        request["op"] = "commit".into();
        let task = tokio::spawn(async move { service2.handle(&root, &request.to_string()).await });
        tokio::time::timeout(Duration::from_secs(5), async {
            while broker.inputs.lock().unwrap().is_empty() {
                tokio::task::yield_now().await;
            }
        })
        .await
        .unwrap();
        task.abort();
        let _ = task.await;
        assert_eq!(
            op(&service, &broker, &info, "status", json!({})).await["delivery"],
            "unknown"
        );
        assert_eq!(
            op(&service, &broker, &info, "commit", json!({})).await["delivery"],
            "unknown"
        );
        assert_eq!(broker.inputs.lock().unwrap().len(), 1);
        let restarted = Uploads::new();
        assert_eq!(
            op(&restarted, &broker, &info, "status", json!({})).await["delivery"],
            "unknown"
        );
    }
}
