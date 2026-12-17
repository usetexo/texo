//!

use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use anyhow::{Context, Result, bail};
use serde::Deserialize;
use serde_json::{Value, json};
use tokio::io::AsyncWriteExt;
use tokio::sync::Mutex;

pub(crate) const MAX_REPLAY_EVENTS: usize = 4000;
pub(crate) const MAX_OUTPUT_BYTES: usize = 128 * 1024;

pub(crate) const REPLAY_BEGIN: &str = "replay_begin";
pub(crate) const REPLAY_END: &str = "replay_end";

#[derive(Clone, Debug, Deserialize)]
pub(crate) struct AttachmentInput {
    pub(crate) name: String,
    #[serde(default)]
    pub(crate) mime: String,
    pub(crate) base64: String,
}

pub(crate) const MAX_ATTACHMENT_BYTES: usize = 20 * 1024 * 1024;

pub(crate) const MAX_ATTACHMENTS: usize = 8;

pub(crate) struct PromptAttachments {
    pub image_paths: Vec<PathBuf>,
    pub images: Vec<AttachmentRef>,
    pub file_paths: Vec<PathBuf>,
    pub files: Vec<AttachmentRef>,
}

impl PromptAttachments {
    pub fn text(&self, text: &str) -> String {
        if self.files.is_empty() {
            return text.to_string();
        }
        let files: Vec<Value> = self.files.iter().zip(&self.file_paths)
            .map(|(file, path)| json!({"name": file.name, "mime": file.mime, "path": path}))
            .collect();
        format!("{text}\n\nUser attachments (saved on the execution machine; accessible with file tools):\n{}", json!(files))
    }
}

pub(crate) async fn save_prompt_attachments(
    dir: &Path,
    images: &[AttachmentInput],
    files: &[AttachmentInput],
) -> Result<PromptAttachments> {
    if images.len() + files.len() > MAX_ATTACHMENTS {
        bail!("At most {MAX_ATTACHMENTS} attachments per message");
    }
    let (mut paths, mut refs) = save_attachments(dir, images.iter().chain(files)).await?;
    let file_paths = paths.split_off(images.len());
    let files = refs.split_off(images.len());
    Ok(PromptAttachments { image_paths: paths, images: refs, file_paths, files })
}

#[derive(Clone, Copy, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub(crate) enum ApprovalDecision {
    AllowOnce,
    AllowSession,
    Deny,
}

impl ApprovalDecision {
    pub(crate) fn label(self) -> &'static str {
        match self {
            Self::AllowOnce => "allow_once",
            Self::AllowSession => "allow_session",
            Self::Deny => "deny",
        }
    }
}


pub use texo_agent_protocol::{Event, ev};

pub(crate) fn str_of(value: &Value, key: &str) -> Option<String> {
    value.get(key).and_then(Value::as_str).map(str::to_string)
}

pub(crate) fn compact_json(value: &Value) -> String {
    match value {
        Value::String(s) => s.clone(),
        other => serde_json::to_string(other).unwrap_or_default(),
    }
}

pub(crate) const EVENTS_FILE: &str = "events.jsonl";

///
pub(crate) const MAX_TITLE_CHARS: usize = 120;

///
pub(crate) fn derive_title(text: &str) -> Option<String> {
    let line = text.lines().map(str::trim).find(|l| !l.is_empty())?;
    let title: String = line.chars().filter(|c| !c.is_control()).take(MAX_TITLE_CHARS).collect();
    let title = title.trim().to_string();
    (!title.is_empty()).then_some(title)
}

///
///
pub(crate) async fn relengthened_title(dir: &Path, stored: &str) -> Option<String> {
    let raw = tokio::fs::read_to_string(dir.join(EVENTS_FILE)).await.ok()?;
    let first = raw.lines().find_map(|line| {
        let value: Value = serde_json::from_str(line).ok()?;
        if value.get("type").and_then(Value::as_str)? != "user_message" {
            return None;
        }
        str_of(&value, "text")
    })?;
    let derived = derive_title(&first)?;
    (derived.chars().count() > stored.chars().count() && derived.starts_with(stored))
        .then_some(derived)
}

///
pub(crate) fn clean_title(raw: &str) -> Option<String> {
    let mut line = raw.lines().map(str::trim).filter(|l| !l.is_empty()).next_back()?;
    loop {
        let next = line
            .trim_matches(|c: char| {
                matches!(c, '"' | '\'' | '`' | '「' | '」' | '“' | '”' | '‘' | '’' | '《' | '》')
            })
            .trim_end_matches(|c: char| matches!(c, '。' | '.' | '！' | '!' | '，' | ',' | '：' | ':'))
            .trim();
        if next == line {
            break;
        }
        line = next;
    }
    derive_title(line)
}

pub(crate) fn truncate(mut text: String) -> String {
    if text.len() > MAX_OUTPUT_BYTES {
        let mut cut = MAX_OUTPUT_BYTES;
        while !text.is_char_boundary(cut) {
            cut -= 1;
        }
        text.truncate(cut);
        text.push_str("\n… (truncated)");
    }
    text
}


#[derive(Clone, Debug, serde::Serialize, Deserialize)]
pub(crate) struct AttachmentRef {
    pub(crate) id: String,
    pub(crate) name: String,
    pub(crate) mime: String,
}

pub(crate) async fn save_attachments<'a>(
    dir: &Path,
    inputs: impl IntoIterator<Item = &'a AttachmentInput>,
) -> Result<(Vec<PathBuf>, Vec<AttachmentRef>)> {
    use base64::Engine;
    let images: Vec<_> = inputs.into_iter().collect();
    if images.is_empty() { return Ok((Vec::new(), Vec::new())); }
    let mut decoded = Vec::with_capacity(images.len());
    for image in &images {
        if image.base64.trim().len() > MAX_ATTACHMENT_BYTES.div_ceil(3) * 4 {
            bail!("{} exceeds the 20 MB limit", image.name);
        }
        let bytes = base64::engine::general_purpose::STANDARD
            .decode(image.base64.trim())
            .with_context(|| format!("Failed to decode base64 for {}", image.name))?;
        if bytes.len() > MAX_ATTACHMENT_BYTES {
            bail!("{} exceeds the 20 MB limit", image.name);
        }
        decoded.push(bytes);
    }
    let attachments = std::path::absolute(dir.join("attachments"))?;
    tokio::fs::create_dir_all(&attachments).await?;
    let mut paths = Vec::new();
    let mut refs = Vec::new();
    let stamp = rand::random::<u128>();
    for (index, (image, bytes)) in images.iter().zip(decoded).enumerate() {
        let safe: String = image
            .name
            .chars()
            .map(|c| if c.is_alphanumeric() || c == '.' || c == '-' || c == '_' { c } else { '_' })
            .collect();
        let safe = if safe.len() > 180 {
            let mut suffix: String = safe.chars().rev().take(40).collect();
            suffix = suffix.chars().rev().collect();
            suffix
        } else { safe };
        let id = format!("{stamp:x}-{index}-{}", if safe.is_empty() { "attachment".into() } else { safe });
        let path = attachments.join(&id);
        if let Err(error) = tokio::fs::write(&path, &bytes).await {
            for written in paths.iter().chain(std::iter::once(&path)) {
                let _ = tokio::fs::remove_file(written).await;
            }
            return Err(error).with_context(|| format!("Failed to save attachment {}", image.name));
        }
        paths.push(path);
        refs.push(AttachmentRef {
            id,
            name: image.name.clone(),
            mime: image.mime.clone(),
        });
    }
    Ok((paths, refs))
}


// ---------------------------------------------------------------------------
// ---------------------------------------------------------------------------

#[derive(Clone)]
pub(crate) enum Sink {
    Host(crate::panel_host::Output),
    Stdout,
    #[cfg_attr(not(test), allow(dead_code))]
    Buffer(Arc<std::sync::Mutex<Vec<String>>>),
}

pub(crate) struct EventLog {
    // A lost host can leave its old adapter briefly alive. Hold one kernel
    // lock for the runtime's lifetime so a replacement cannot send a second
    // turn while that adapter is still draining or stopping its tools.
    _runtime_lock: Option<std::fs::File>,
    path: PathBuf,
    seq: Mutex<u64>,
    sink: Sink,
    receipts: Mutex<crate::agent_delivery::Receipts>,
    recovery: Mutex<Option<crate::agent_recovery::Decision>>,
    instance: String,
    journal_generation: Option<String>,
    initial_allowed: bool,
    unresolved_configuration_error: Mutex<Option<(Option<String>, String)>>,
    agent_name: Mutex<Option<String>>,
    pending_turn_tokens: Mutex<u64>,
}

fn is_provisional_configuration_applied(value: &Value) -> bool {
    value["provisional"] == true
        || (matches!(
            value["source"].as_str(),
            Some("antigravity" | "opencode" | "grok" | "minimax" | "kimi" | "deepseek")
        ) && value.get("model").is_none())
}

fn configuration_error_key(value: &Value) -> Option<(Option<String>, String)> {
    if value["type"] != "configuration_error"
        || value["ready"] == true
        || !value.get("request_id").is_none_or(Value::is_null)
    {
        return None;
    }
    let reason = value["reason"].as_str().map(str::to_owned);
    let message = value["message"].as_str().unwrap_or_default().to_owned();
    Some((reason, message))
}

fn observe_configuration_state(slot: &mut Option<(Option<String>, String)>, value: &Value) {
    if let Some(key) = configuration_error_key(value) {
        *slot = Some(key);
        return;
    }
    match value["type"].as_str() {
        Some("configuration_applied") if !is_provisional_configuration_applied(value) => {
            *slot = None;
        }
        Some(
            "user_message"
            | "turn_started"
            | "turn_completed"
            | "assistant_message"
            | "tool_requested"
            | "tool_completed",
        ) => {
            *slot = None;
        }
        _ => {}
    }
}

impl EventLog {
    pub(crate) async fn open(dir: &Path, sink: Sink) -> Result<Self> {
        // `Sink::Buffer` is test-only; ignore ambient `TEXO_AGENT_RECOVERY=1`
        // inherited when `cargo test` runs inside a recovered Texo agent session.
        let recover = matches!(&sink, Sink::Stdout | Sink::Host(_))
            && std::env::var("TEXO_AGENT_RECOVERY").as_deref() == Ok("1");
        Self::open_mode(dir, sink, recover).await
    }

    pub(crate) async fn open_mode(dir: &Path, sink: Sink, recover: bool) -> Result<Self> {
        let initial_allowed = !recover;
        tokio::fs::create_dir_all(dir)
            .await
            .with_context(|| format!("Failed to create agent session directory {}", dir.display()))?;
        let runtime_lock = if matches!(&sink, Sink::Stdout | Sink::Host(_)) {
            use std::os::unix::fs::OpenOptionsExt;
            let file = std::fs::OpenOptions::new().create(true).truncate(false)
                .read(true).write(true).mode(0o600).open(dir.join("runtime.lock"))?;
            file.try_lock().context("The previous session process is still shutting down; reconnection will resume automatically")?;
            if matches!(&sink, Sink::Host(_)) { crate::panel_host::recover_processes(&file).await?; }
            Some(file)
        } else { None };
        let path = dir.join(EVENTS_FILE);
        let seq = last_seq(&path).await.unwrap_or(0);
        let mut receipts = crate::agent_delivery::Receipts::default();
        let mut journal = crate::agent_recovery::Journal::default();
        let mut first_owned_session = None;
        let mut unresolved_configuration_error = None;
        if let Ok(file) = tokio::fs::File::open(&path).await {
            use tokio::io::AsyncBufReadExt;
            let mut lines = tokio::io::BufReader::new(file).lines();
            while let Some(line) = lines.next_line().await? {
                // A damaged receipt history must never authorize another send.
                let value: Value = serde_json::from_str(&line).context("Message receipt log is corrupt; cannot retry safely")?;
                receipts.observe(&value);
                journal.observe(&value);
                observe_configuration_state(&mut unresolved_configuration_error, &value);
                if first_owned_session.is_none() && value["type"] == "session_started"
                    && value["session_id"].as_str() == dir.file_name().and_then(|name| name.to_str()) {
                    first_owned_session = value["seq"].as_u64();
                }
            }
        }
        // Copied history is context, not a user goal assigned to the new fork.
        let recover = recover && (!dir.join(FORK_FILE).exists() || journal.goal_after(first_owned_session));
        Ok(Self {
            _runtime_lock: runtime_lock,
            path,
            seq: Mutex::new(seq),
            sink,
            receipts: Mutex::new(receipts),
            recovery: Mutex::new(recover.then(|| journal.decision()).flatten()),
            instance: format!("{:032x}", rand::random::<u128>()),
            journal_generation: None,
            initial_allowed,
            unresolved_configuration_error: Mutex::new(unresolved_configuration_error),
            agent_name: Mutex::new(None),
            pending_turn_tokens: Mutex::new(0),
        })
    }

    pub(crate) fn with_journal_generation(mut self, generation: Option<String>) -> Self {
        self.journal_generation = generation;
        self
    }

    pub(crate) fn journal_generation(&self) -> Option<&str> {
        self.journal_generation.as_deref()
    }

    pub(crate) fn initial_prompt(&self, initial: Option<String>) -> Option<String> {
        // The supervisor reuses argv. A startup prompt is not a new user request
        // and must never be replayed merely because its process was restarted.
        if self.initial_allowed { initial } else { None }
    }

    pub(crate) fn is_recovery(&self) -> bool { !self.initial_allowed }

    pub(crate) async fn take_recovery(&self) -> Option<crate::agent_recovery::Decision> {
        self.recovery.lock().await.take()
    }

    pub(crate) async fn admit_input(&self, line: &str) -> Result<bool> {
        let Ok(input) = serde_json::from_str::<Value>(line) else { return Ok(true); };
        let kind = input["type"].as_str().unwrap_or_default();
        if !matches!(kind, "prompt" | "prompt_with_model" | "steer" | "prompt_status") { return Ok(true); }
        let Some(id) = input["request_id"].as_str() else { return Ok(true); };
        anyhow::ensure!(texo_proto::agent_session::valid_request_id(id), "Invalid message ID");
        if kind == "prompt_status" {
            self.prompt_status_scoped(id, input["instance"].as_str()).await?;
            return Ok(false);
        }
        let fingerprint = crate::agent_delivery::Receipts::fingerprint(&input);
        if !self.receipts.lock().await.is_new(id, &fingerprint)? {
            self.prompt_status(id).await?;
            return Ok(false);
        }
        self.emit(ev("prompt_received", json!({"request_id":id,"fingerprint":fingerprint}))).await?;
        Ok(true)
    }

    pub(crate) async fn prompt_status(&self, id: &str) -> Result<()> {
        self.prompt_status_scoped(id, None).await
    }

    async fn prompt_status_scoped(&self, id: &str, expected_instance: Option<&str>) -> Result<()> {
        let receipts = self.receipts.lock().await;
        let status = if receipts.status(id) == "not_received" && expected_instance.is_some_and(|id| id != self.instance) {
            "unknown" // Another process cannot prove absence in the original process.
        } else { receipts.status(id) };
        self.print(&json!({"type":"prompt_delivery","request_id":id,"status":status,
            "event":receipts.event(id),"instance":self.instance}).to_string())
    }

    ///
    ///
    ///
    pub(crate) async fn replay(&self) -> Result<()> {
        self.replay_from(None).await
    }

    pub(crate) async fn replay_from(&self, after: Option<u64>) -> Result<()> {
        let Ok(raw) = tokio::fs::read_to_string(&self.path).await else {
            return Ok(());
        };
        let lines: Vec<&str> = raw.lines().collect();
        let compacted = texo_agent_protocol::compact_journal_history(&self.path, &lines);
        if let Some(floor) = after {
            if let Some((_, line)) = compacted.iter().enumerate().rev().find(|(_, line)| {
                serde_json::from_str::<Value>(line).is_ok_and(|v| v["type"] == "tasks_updated")
            }) {
                self.print(line)?;
            }
            for line in &compacted {
                if seq_of(line).is_some_and(|seq| seq > floor) { self.print(line)?; }
            }
            return Ok(());
        }
        self.print(&json!({ "type": REPLAY_BEGIN }).to_string())?;
        let start = compacted.len().saturating_sub(MAX_REPLAY_EVENTS);
        // Task state is independent of transcript pagination. Restore the latest
        // snapshot even when the task last changed more than a page ago.
        if let Some((index, line)) = compacted.iter().enumerate().rev().find(|(_, line)| {
            serde_json::from_str::<Value>(line).is_ok_and(|v| v["type"] == "tasks_updated")
        }) {
            if index < start { self.print(line)?; }
        }
        for line in compacted.iter().skip(start) {
            self.print(line)?;
        }
        self.print(&json!({ "type": REPLAY_END }).to_string())?;
        Ok(())
    }

    pub(crate) async fn current_sequence(&self) -> u64 { *self.seq.lock().await }

    pub(crate) async fn has_unresolved_configuration_error(&self) -> bool {
        self.unresolved_configuration_error.lock().await.is_some()
    }

    pub(crate) async fn emit(&self, event: Event) -> Result<()> {
        if !texo_agent_protocol::should_emit(event.kind, &event.fields) { return Ok(()); }
        let mut seq = self.seq.lock().await;
        if event.kind == "configuration_error" {
            let mut probe = if event.fields.is_object() {
                event.fields.clone()
            } else {
                json!({})
            };
            probe["type"] = "configuration_error".into();
            if let Some(key) = configuration_error_key(&probe) {
                let unresolved = self.unresolved_configuration_error.lock().await;
                if unresolved.as_ref() == Some(&key) {
                    probe["repeated"] = json!(true);
                    return self.print(&serde_json::to_string(&probe)?);
                }
            }
        }
        *seq += 1;
        let mut value = texo_agent_protocol::envelope(event.kind, event.fields, *seq);
        if event.kind == "session_started" {
            value["prompt_instance"] = json!(self.instance);
            if let Some(generation) = &self.journal_generation {
                value["journal_generation"] = json!(generation);
            }
        }
        let line = serde_json::to_string(&value)?;
        append_event_line(&self.path, &line, matches!(event.kind,"user_message"|"prompt_received"|"prompt_accepted"|"prompt_rejected"|"recovery_attempted"|"wake_deferred"|"wake_unknown")).await?;
        self.receipts.lock().await.observe(&value);
        observe_configuration_state(&mut *self.unresolved_configuration_error.lock().await, &value);
        if matches!(&self.sink, Sink::Host(_) | Sink::Stdout) {
            self.record_passive_quota(event.kind, &value).await;
        }
        self.print(&line)
    }

    async fn record_passive_quota(&self, kind: &str, value: &Value) {
        match kind {
            "session_started" => {
                if let Some(agent) = value.get("agent").and_then(Value::as_str).filter(|s| !s.is_empty()) {
                    *self.agent_name.lock().await = Some(agent.to_owned());
                }
            }
            "context_usage" => {
                if let Some(tokens) = value.get("used_tokens").and_then(Value::as_u64) {
                    *self.pending_turn_tokens.lock().await = tokens;
                }
            }
            "rate_limit" => {
                let Some(agent) = self.agent_name.lock().await.clone() else { return };
                let event = value.clone();
                tokio::task::spawn_blocking(move || {
                    crate::agent_router::observations::record_passive_rate_limit(&agent, &event);
                });
            }
            "turn_completed" => {
                let Some(agent) = self.agent_name.lock().await.clone() else { return };
                let tokens = std::mem::take(&mut *self.pending_turn_tokens.lock().await);
                tokio::task::spawn_blocking(move || {
                    crate::agent_router::observations::record_passive_turn_activity(&agent, tokens);
                });
            }
            "turn_failed"
                if value.get("code").and_then(Value::as_str) == Some("quota_exhausted")
                    || value.get("reason").and_then(Value::as_str) == Some("quota_exhausted") =>
            {
                let Some(agent) = self.agent_name.lock().await.clone() else { return };
                let retry_after = value.get("retry_after_seconds").and_then(Value::as_u64);
                let message = value.get("message").and_then(Value::as_str).map(str::to_owned);
                tokio::task::spawn_blocking(move || {
                    crate::agent_router::observations::record_passive_exhaustion(
                        &agent,
                        retry_after,
                        message.as_deref(),
                    );
                });
            }
            _ => {}
        }
    }

    pub(crate) async fn emit_all(&self, events: Vec<Event>) -> Result<()> {
        for event in events {
            self.emit(event).await?;
        }
        Ok(())
    }

    pub(crate) fn print(&self, line: &str) -> Result<()> {
        match &self.sink {
            Sink::Host(output) => output(line)?,
            Sink::Stdout => {
                let mut stdout = std::io::stdout().lock();
                stdout.write_all(line.as_bytes())?;
                stdout.write_all(b"\n")?;
                stdout.flush()?;
            }
            Sink::Buffer(buffer) => buffer.lock().expect("buffer lock").push(line.to_string()),
        }
        Ok(())
    }
}

///
#[cfg(test)]
pub(crate) use texo_agent_protocol::compact_history;

fn seq_of(line: &str) -> Option<u64> {
    serde_json::from_str::<Value>(line).ok().and_then(|v| v["seq"].as_u64())
}

async fn append_event_line(path: &Path, line: &str, durable: bool) -> Result<()> {
    let mut file = tokio::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(path)
        .await?;
    file.write_all(line.as_bytes()).await?;
    file.write_all(b"\n").await?;
    file.flush().await?;
    if durable {file.sync_data().await?;}
    Ok(())
}

pub(crate) async fn last_seq(path: &Path) -> Option<u64> {
    let raw = tokio::fs::read_to_string(path).await.ok()?;
    raw.lines().rev().find_map(|line| {
        serde_json::from_str::<Value>(line)
            .ok()?
            .get("seq")?
            .as_u64()
    })
}

// ---------------------------------------------------------------------------
// ---------------------------------------------------------------------------

///
pub(crate) const FORK_FILE: &str = "fork.json";

#[derive(Clone, Debug, Default, Deserialize, serde::Serialize)]
pub(crate) struct Fork {
    pub(crate) source: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) agent_session: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) record: Option<Value>,
}

impl Fork {
    pub(crate) async fn load(dir: &Path) -> Option<Self> {
        let raw = tokio::fs::read(dir.join(FORK_FILE)).await.ok()?;
        serde_json::from_slice(&raw).ok()
    }

    pub(crate) fn inherited(&self, key: &str) -> Option<String> {
        self.record.as_ref().and_then(|r| str_of(r, key))
    }
}

///
///
pub(crate) async fn adopt_fork(
    dir: &Path,
    source: &str,
    record_file: &str,
    id_field: &str,
) -> Result<Fork> {
    if !texo_proto::model::valid_agent_id(source) {
        bail!("--fork-from is not a session ID: {source}");
    }
    tokio::fs::create_dir_all(dir)
        .await
        .with_context(|| format!("Failed to create agent session directory {}", dir.display()))?;
    if let Some(existing) = Fork::load(dir).await {
        return Ok(existing);
    }
    let from = dir
        .parent()
        .context("Agent session directory has no parent; cannot locate the source session")?
        .join(source);
    if !tokio::fs::try_exists(&from).await.unwrap_or(false) {
        bail!("Fork source session {source} has no panel record on this machine");
    }
    let record: Option<Value> = match tokio::fs::read(from.join(record_file)).await {
        Ok(raw) => serde_json::from_slice(&raw).ok(),
        Err(_) => None,
    };
    let fork = Fork {
        source: source.to_string(),
        agent_session: record
            .as_ref()
            .and_then(|r| str_of(r, id_field))
            .filter(|id| texo_proto::model::valid_agent_id(id)),
        record,
    };

    let events = dir.join("events.jsonl");
    if !tokio::fs::try_exists(&events).await.unwrap_or(false) {
        if let Ok(raw) = tokio::fs::read(from.join("events.jsonl")).await {
            let tmp = dir.join(format!("events.jsonl.{}.fork", std::process::id()));
            tokio::fs::write(&tmp, &raw).await?;
            tokio::fs::rename(&tmp, &events).await?;
        }
        copy_attachments(&from.join("attachments"), &dir.join("attachments")).await;
    }
    let tmp = dir.join(format!("{FORK_FILE}.{}.tmp", std::process::id()));
    tokio::fs::write(&tmp, serde_json::to_vec_pretty(&fork)?).await?;
    tokio::fs::rename(&tmp, dir.join(FORK_FILE)).await?;
    Ok(fork)
}

///
pub(crate) async fn adopt_fork_or_report(
    dir: &Path,
    source: &str,
    record_file: &str,
    id_field: &str,
    sink: Sink,
) -> Result<()> {
    let Err(error) = adopt_fork(dir, source, record_file, id_field).await else {
        return Ok(());
    };
    if let Ok(log) = EventLog::open(dir, sink).await {
        let _ = log
            .emit(ev(
                "configuration_error",
                json!({ "message": format!("Fork failed: {error:#}") }),
            ))
            .await;
    }
    Err(error).context("Fork failed")
}

async fn copy_attachments(from: &Path, to: &Path) {
    let Ok(mut entries) = tokio::fs::read_dir(from).await else { return };
    if tokio::fs::create_dir_all(to).await.is_err() {
        return;
    }
    while let Ok(Some(entry)) = entries.next_entry().await {
        if !entry.file_type().await.map(|t| t.is_file()).unwrap_or(false) {
            continue;
        }
        let _ = tokio::fs::copy(entry.path(), to.join(entry.file_name())).await;
    }
}

#[cfg(test)]
mod tests {
    #[tokio::test]
    async fn fork_replay_keeps_conversation_and_own_selection_errors() {
        let temp = tempfile::tempdir().unwrap();
        let dir = temp.path().join("child");
        std::fs::create_dir(&dir).unwrap();
        std::fs::write(dir.join(FORK_FILE), r#"{"source":"parent"}"#).unwrap();
        let events = concat!(
            "{\"seq\":1,\"type\":\"session_started\",\"session_id\":\"parent\"}\n",
            "{\"seq\":2,\"type\":\"assistant_message\",\"text\":\"inherited reply\"}\n",
            "{\"seq\":3,\"type\":\"model_selection_error\",\"message\":\"source failure\"}\n",
            "{\"seq\":4,\"type\":\"session_started\",\"session_id\":\"child\"}\n",
            "{\"seq\":5,\"type\":\"model_selection_error\",\"message\":\"child failure\"}\n",
        );
        let path = dir.join(EVENTS_FILE);
        std::fs::write(&path, events).unwrap();
        let sink = Arc::new(std::sync::Mutex::new(Vec::new()));
        let log = EventLog::open_mode(&dir, Sink::Buffer(sink.clone()), false).await.unwrap();
        log.replay().await.unwrap();
        let sequences = || sink.lock().unwrap().iter()
            .filter_map(|line| seq_of(line)).collect::<Vec<_>>();
        assert_eq!(sequences(), [1, 2, 4, 5]);
        sink.lock().unwrap().clear();
        log.replay_from(Some(2)).await.unwrap();
        assert_eq!(sequences(), [4, 5]);
        assert_eq!(std::fs::read_to_string(&path).unwrap(), events);
    }

    #[tokio::test]
    async fn a_fork_cannot_automatically_continue_its_parents_unfinished_goal() {
        let temp = tempfile::tempdir().unwrap(); let dir = temp.path().join("child");
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join(FORK_FILE), "{}").unwrap();
        let inherited = "{\"type\":\"session_started\",\"session_id\":\"parent\",\"seq\":1}\n{\"type\":\"user_message\",\"seq\":2}\n{\"type\":\"turn_started\",\"seq\":3}\n{\"type\":\"session_started\",\"session_id\":\"child\",\"seq\":4}\n";
        std::fs::write(dir.join(EVENTS_FILE), inherited).unwrap();
        let sink = || Sink::Buffer(Arc::new(std::sync::Mutex::new(Vec::new())));
        let log = EventLog::open_mode(&dir, sink(), true).await.unwrap();
        assert!(log.take_recovery().await.is_none());
        std::fs::write(dir.join(EVENTS_FILE), format!("{inherited}{{\"type\":\"user_message\",\"seq\":5}}\n{{\"type\":\"turn_started\",\"seq\":6}}\n")).unwrap();
        let log = EventLog::open_mode(&dir, sink(), true).await.unwrap();
        assert_eq!(log.take_recovery().await, Some(crate::agent_recovery::Decision::Continue(5)));
    }

    #[tokio::test]
    async fn durable_message_receipts_reconcile_without_replaying_execution() {
        let dir = tempfile::tempdir().unwrap();
        let seen = Arc::new(std::sync::Mutex::new(Vec::new()));
        let log = EventLog::open(dir.path(), Sink::Buffer(seen.clone())).await.unwrap();
        let input = json!({"type":"prompt","request_id":"original-message","text":"run exactly once"}).to_string();
        assert!(log.admit_input(&input).await.unwrap());
        assert!(!log.admit_input(&input).await.unwrap());
        log.prompt_status("original-message").await.unwrap();
        assert!(seen.lock().unwrap().last().unwrap().contains("unknown"));
        let first_instance = log.instance.clone();
        log.emit(ev("user_message", json!({"request_id":"original-message","text":"run exactly once"}))).await.unwrap();
        drop(log);
        let restarted = EventLog::open(dir.path(), Sink::Buffer(seen.clone())).await.unwrap();
        assert!(!restarted.admit_input(&input).await.unwrap());
        let receipt: Value = serde_json::from_str(seen.lock().unwrap().last().unwrap()).unwrap();
        assert_eq!(receipt["status"], "accepted");
        assert_eq!(receipt["event"]["text"], "run exactly once");
        assert_ne!(receipt["instance"], first_instance);
        assert!(restarted.admit_input(&json!({"type":"prompt","request_id":"original-message","text":"changed"}).to_string()).await.is_err());
        let query = json!({"type":"prompt_status","request_id":"missing-message"}).to_string();
        assert!(!restarted.admit_input(&query).await.unwrap());
        assert!(seen.lock().unwrap().last().unwrap().contains("not_received"));
        assert!(!restarted.admit_input(&json!({"type":"prompt_status","request_id":"absent-in-new-process","instance":first_instance}).to_string()).await.unwrap());
        assert!(seen.lock().unwrap().last().unwrap().contains("unknown"));
        assert!(restarted.admit_input(r#"{"type":"prompt","text":"legacy"}"#).await.unwrap());
    }

    #[tokio::test]
    async fn attachments_keep_bytes_names_and_unique_paths_without_logging_payloads() {
        let dir = tempfile::tempdir().unwrap();
        let image = AttachmentInput { name: "../同名.png".into(), mime: "image/png".into(), base64: "aGk=".into() };
        let file = AttachmentInput { name: "../同名.png".into(), mime: "application/octet-stream".into(), base64: "AAEC/w==".into() };
        let saved = save_prompt_attachments(dir.path(), &[image], &[file.clone()]).await.unwrap();
        assert_eq!(std::fs::read(&saved.image_paths[0]).unwrap(), b"hi");
        assert_eq!(std::fs::read(&saved.file_paths[0]).unwrap(), [0, 1, 2, 255]);
        assert_ne!(saved.image_paths[0], saved.file_paths[0]);
        assert_eq!(saved.file_paths[0].parent().unwrap(), dir.path().join("attachments"));
        assert_eq!(saved.files[0].name, "../同名.png");
        assert!(!serde_json::to_string(&saved.files).unwrap().contains("base64"));
        let prompt = saved.text("");
        let metadata: Value = serde_json::from_str(prompt.lines().last().unwrap()).unwrap();
        assert_eq!(metadata[0]["path"], saved.file_paths[0].to_str().unwrap());
        let again = save_prompt_attachments(dir.path(), &[], &[file]).await.unwrap();
        assert_ne!(saved.file_paths, again.file_paths);
        let empty = AttachmentInput { name: "空.txt".into(), mime: "text/plain".into(), base64: "".into() };
        let saved = save_prompt_attachments(dir.path(), &[], &[empty]).await.unwrap();
        assert_eq!(std::fs::metadata(&saved.file_paths[0]).unwrap().len(), 0);
    }

    #[tokio::test]
    async fn invalid_attachment_batches_are_rejected_before_writing() {
        let dir = tempfile::tempdir().unwrap();
        let good = AttachmentInput { name: "ok.txt".into(), mime: "text/plain".into(), base64: "aGk=".into() };
        let mut bad = good.clone();
        bad.base64 = "invalid!".into();
        assert!(save_prompt_attachments(dir.path(), &[good.clone()], &[bad.clone()]).await.is_err());
        bad.base64 = "A".repeat(MAX_ATTACHMENT_BYTES.div_ceil(3) * 4 + 4);
        assert!(save_prompt_attachments(dir.path(), &[], &[bad]).await.is_err());
        assert!(save_prompt_attachments(dir.path(), &[], &vec![good; MAX_ATTACHMENTS + 1]).await.is_err());
        assert!(!dir.path().join("attachments").exists());
    }

    #[test]
    fn a_models_title_is_washed_before_it_becomes_a_tab_name() {
        assert_eq!(clean_title("「修 CI」").as_deref(), Some("修 CI"), "剥掉成对的引号");
        assert_eq!(
            clean_title("好的，这段对话的标题是：\n\"改发布脚本的锁\"。").as_deref(),
            Some("改发布脚本的锁"),
            "前面那句客套不算，末尾的句号也不算"
        );
        assert_eq!(clean_title("  \n ").as_deref(), None, "什么都没说就当它没起名");
        assert_eq!(
            clean_title(&"很长".repeat(MAX_TITLE_CHARS)).unwrap().chars().count(),
            MAX_TITLE_CHARS,
            "再长也按 tab 的长度截"
        );
    }
    use super::*;

    fn write(path: &Path, body: &str) {
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(path, body).unwrap();
    }

    #[tokio::test]
    async fn an_old_title_cut_by_the_previous_cap_grows_back_but_a_renamed_one_is_left_alone() {
        let home = tempfile::tempdir().unwrap();
        let dir = home.path().join("sess");
        let first = "把顶栏那两行并成一行，内容包括标题和目录以及是在本地还是远程机器就行了，最右边再留一个操作菜单";
        write(
            &dir.join(EVENTS_FILE),
            &format!(
                "{}\n{}\n",
                json!({ "type": "session_started", "seq": 1 }),
                json!({ "type": "user_message", "seq": 2, "text": first })
            ),
        );

        let stored: String = first.chars().take(40).collect();
        let grown = relengthened_title(&dir, &stored).await.expect("该补长");
        assert!(grown.starts_with(&stored), "{grown}");
        assert_eq!(grown.chars().count(), first.chars().count().min(MAX_TITLE_CHARS));

        assert_eq!(relengthened_title(&dir, "改顶栏").await, None);
        assert_eq!(relengthened_title(&dir, "Claude").await, None);
        assert_eq!(relengthened_title(&dir, &grown).await, None);
        assert_eq!(relengthened_title(&home.path().join("empty"), "随便").await, None);
    }

    #[tokio::test]
    async fn replay_keeps_latest_tasks_outside_the_transcript_window() {
        let dir = tempfile::tempdir().unwrap();
        let seen = Arc::new(std::sync::Mutex::new(Vec::new()));
        let log = EventLog::open(dir.path(), Sink::Buffer(seen.clone())).await.unwrap();
        let mut lines = vec![json!({"type":"tasks_updated","seq":1,"tasks":[{"id":"a","state":"completed"}]}).to_string()];
        for seq in 2..MAX_REPLAY_EVENTS + 20 { lines.push(json!({"type":"notice","seq":seq}).to_string()); }
        std::fs::write(dir.path().join("events.jsonl"), lines.join("\n") + "\n").unwrap();
        log.replay().await.unwrap();
        let out = seen.lock().unwrap();
        let tasks: Vec<Value> = out.iter().filter_map(|v| serde_json::from_str::<Value>(v).ok()).filter(|v| v["type"] == "tasks_updated").collect();
        assert_eq!(tasks.len(), 1);
        assert_eq!(tasks[0]["tasks"][0]["id"], "a");
    }

    #[tokio::test]
    async fn a_replay_announces_itself_before_the_history_and_leaves_no_trace_in_the_log() {
        let home = tempfile::tempdir().unwrap();
        let dir = home.path().join("agents").join("s");
        write(
            &dir.join("events.jsonl"),
            "{\"type\":\"user_message\",\"seq\":1,\"text\":\"嗨\"}\n\
             {\"type\":\"assistant_message\",\"seq\":2,\"item\":\"m1\",\"text\":\"在\"}\n",
        );
        let seen = Arc::new(std::sync::Mutex::new(Vec::new()));
        let log = EventLog::open(&dir, Sink::Buffer(seen.clone())).await.unwrap();
        log.replay().await.unwrap();

        let out = seen.lock().unwrap().clone();
        let kinds: Vec<String> = out
            .iter()
            .map(|l| serde_json::from_str::<Value>(l).unwrap()["type"].as_str().unwrap().to_string())
            .collect();
        assert_eq!(
            kinds,
            [REPLAY_BEGIN, "user_message", "assistant_message", REPLAY_END],
            "界线必须走在完整历史前面 —— 收的人靠它知道该把手上那段丢掉重搭"
        );
        let logged = tokio::fs::read_to_string(dir.join("events.jsonl")).await.unwrap();
        assert!(!logged.contains(REPLAY_BEGIN), "界线不该落盘");

        let empty_dir = home.path().join("agents").join("new");
        let empty_seen = Arc::new(std::sync::Mutex::new(Vec::new()));
        let empty = EventLog::open(&empty_dir, Sink::Buffer(empty_seen.clone())).await.unwrap();
        empty.replay().await.unwrap();
        assert!(empty_seen.lock().unwrap().is_empty(), "没有历史就不发界线");
    }

    #[tokio::test]
    async fn incremental_replay_sends_only_what_the_client_is_missing() {
        let dir = tempfile::tempdir().unwrap();
        let seen = Arc::new(std::sync::Mutex::new(Vec::new()));
        let log = EventLog::open(dir.path(), Sink::Buffer(seen.clone())).await.unwrap();
        let mut lines = vec![json!({"type":"tasks_updated","seq":1,"tasks":[]}).to_string()];
        for seq in 2..=10u64 {
            lines.push(json!({"type":"notice","seq":seq}).to_string());
        }
        std::fs::write(dir.path().join("events.jsonl"), lines.join("\n") + "\n").unwrap();

        log.replay_from(Some(7)).await.unwrap();
        let out = seen.lock().unwrap().clone();
        let kinds: Vec<String> = out
            .iter()
            .map(|l| serde_json::from_str::<Value>(l).unwrap()["type"].as_str().unwrap().to_string())
            .collect();
        assert!(!kinds.iter().any(|k| k == REPLAY_BEGIN || k == REPLAY_END));
        assert_eq!(kinds.iter().filter(|k| *k == "tasks_updated").count(), 1);
        let seqs: Vec<u64> = out
            .iter()
            .filter_map(|l| serde_json::from_str::<Value>(l).ok())
            .filter(|v| v["type"] == "notice")
            .filter_map(|v| v["seq"].as_u64())
            .collect();
        assert_eq!(seqs, vec![8, 9, 10], "只要水位之后的增量");
    }

    #[tokio::test]
    async fn a_fork_copies_the_transcript_once_and_remembers_the_vendor_id() {
        let home = tempfile::tempdir().unwrap();
        let agents = home.path().join("agents");
        let from = agents.join("src");
        write(&from.join("events.jsonl"), "{\"type\":\"user_message\",\"seq\":1,\"text\":\"嗨\"}\n");
        write(&from.join("claude.json"), r#"{"session_id":"sid-1","model":"claude-opus-5","title":"改 CI"}"#);
        write(&from.join("attachments").join("1-0-a.png"), "png");

        let dir = agents.join("dst");
        let fork = adopt_fork(&dir, "src", "claude.json", "session_id").await.unwrap();
        assert_eq!(fork.agent_session.as_deref(), Some("sid-1"));
        assert_eq!(fork.inherited("model").as_deref(), Some("claude-opus-5"));
        assert_eq!(fork.inherited("title").as_deref(), Some("改 CI"));
        assert_eq!(last_seq(&dir.join("events.jsonl")).await, Some(1), "历史抄过来了，seq 从 1 接着数");
        assert!(dir.join("attachments").join("1-0-a.png").exists(), "图一起抄，回放时才画得出来");

        write(&from.join("events.jsonl"), "{\"seq\":1}\n{\"seq\":2}\n");
        let again = adopt_fork(&dir, "src", "claude.json", "session_id").await.unwrap();
        assert_eq!(again.agent_session.as_deref(), Some("sid-1"));
        assert_eq!(last_seq(&dir.join("events.jsonl")).await, Some(1), "第二趟一个字都不抄");
    }

    #[tokio::test]
    async fn a_source_without_a_vendor_record_still_forks_the_panel_history() {
        let home = tempfile::tempdir().unwrap();
        let agents = home.path().join("agents");
        write(&agents.join("src").join("events.jsonl"), "{\"seq\":7}\n");
        let dir = agents.join("dst");
        let fork = adopt_fork(&dir, "src", "codex.json", "thread_id").await.unwrap();
        assert!(fork.agent_session.is_none(), "厂商那头没对上号，分叉只搬得动面板历史");
        assert_eq!(last_seq(&dir.join("events.jsonl")).await, Some(7));
    }

    #[tokio::test]
    async fn a_bogus_source_is_refused_before_it_touches_the_filesystem() {
        let home = tempfile::tempdir().unwrap();
        let dir = home.path().join("agents").join("dst");
        assert!(adopt_fork(&dir, "../../etc", "claude.json", "session_id").await.is_err());
        assert!(adopt_fork(&dir, "没见过的会话", "claude.json", "session_id").await.is_err());
        assert!(adopt_fork(&dir, "nosuch", "claude.json", "session_id").await.is_err());
        assert!(!dir.join(FORK_FILE).exists(), "失败的那一趟不留 fork.json，下次还能重来");
    }

    #[tokio::test]
    async fn duplicate_startup_configuration_error_is_suppressed_across_reopen_until_confirmed_recovery() {
        let dir = tempfile::tempdir().unwrap();
        let buffer1 = Arc::new(std::sync::Mutex::new(Vec::new()));
        let log1 = EventLog::open(dir.path(), Sink::Buffer(buffer1.clone())).await.unwrap();
        assert!(!log1.has_unresolved_configuration_error().await);
        log1.emit(ev("configuration_error", json!({
            "message": "Antigravity is not signed in; run `agy acp --login` on the execution machine, then reconnect this session.",
            "reason": "auth_required",
        }))).await.unwrap();
        assert!(log1.has_unresolved_configuration_error().await);
        // Same error emitted again in the same process does not append to events.jsonl.
        log1.emit(ev("configuration_error", json!({
            "message": "Antigravity is not signed in; run `agy acp --login` on the execution machine, then reconnect this session.",
            "reason": "auth_required",
        }))).await.unwrap();
        assert_eq!(log1.current_sequence().await, 1);
        let out1 = buffer1.lock().unwrap().clone();
        assert_eq!(out1.len(), 2);
        let repeated: Value = serde_json::from_str(&out1[1]).unwrap();
        assert_eq!(repeated["repeated"], true);
        assert!(repeated.get("seq").is_none());

        // Reopen (like recovery restart) remembers the unresolved error and suppresses appending again.
        let buffer2 = Arc::new(std::sync::Mutex::new(Vec::new()));
        let log2 = EventLog::open(dir.path(), Sink::Buffer(buffer2.clone())).await.unwrap();
        assert!(log2.has_unresolved_configuration_error().await);
        log2.emit(ev("configuration_error", json!({
            "message": "Antigravity is not signed in; run `agy acp --login` on the execution machine, then reconnect this session.",
            "reason": "auth_required",
        }))).await.unwrap();
        assert_eq!(log2.current_sequence().await, 1);

        // Provisional configuration_applied does NOT clear the unresolved state.
        log2.emit(ev("configuration_applied", json!({
            "source": "antigravity",
            "provisional": true,
        }))).await.unwrap();
        assert!(log2.has_unresolved_configuration_error().await);

        // Interactive (ready: true) or request-scoped configuration_error is never suppressed.
        log2.emit(ev("configuration_error", json!({
            "message": "任务中不能改配置",
            "ready": true,
        }))).await.unwrap();
        log2.emit(ev("configuration_error", json!({
            "message": "任务中不能改配置",
            "ready": true,
        }))).await.unwrap();
        log2.emit(ev("configuration_error", json!({
            "message": "profile failed",
            "request_id": "req-1",
        }))).await.unwrap();
        log2.emit(ev("configuration_error", json!({
            "message": "profile failed",
            "request_id": "req-1",
        }))).await.unwrap();
        assert_eq!(log2.current_sequence().await, 6);
        assert!(log2.has_unresolved_configuration_error().await);

        // Confirmed configuration_applied clears the unresolved startup error, so a later auth error can record again.
        log2.emit(ev("configuration_applied", json!({
            "source": "antigravity",
            "model": "gemini-test",
            "thread_id": "agy-1",
        }))).await.unwrap();
        assert!(!log2.has_unresolved_configuration_error().await);
        log2.emit(ev("configuration_error", json!({
            "message": "Antigravity is not signed in; run `agy acp --login` on the execution machine, then reconnect this session.",
            "reason": "auth_required",
        }))).await.unwrap();
        assert_eq!(log2.current_sequence().await, 8);
    }
}
