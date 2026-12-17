use crate::protocol::Message;
use anyhow::{Context, Result, bail};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::os::unix::fs::PermissionsExt;
use std::{
    fs::{File, OpenOptions},
    io::{BufRead, BufReader, Write},
    path::{Path, PathBuf},
};

/// Checkpoint for a model request or a continuation from recorded tool results.
#[derive(Clone, Serialize, Deserialize)]
pub struct Recovery {
    pub model: String,
    pub base_url: String,
    pub provider: crate::config::ProviderKind,
    pub round: usize,
    #[serde(default)]
    pub finalizing: Option<String>,
    #[serde(default)]
    pub finalizing_budget: Option<usize>,
    /// Absolute deadline survives recovery; restarting never grants fresh time.
    #[serde(default)]
    pub work_deadline_ms: Option<u64>,
    /// Stable leading date context for all requests in this user turn.
    #[serde(default)]
    pub clock: Option<String>,
    #[serde(default)]
    pub reasoning_effort: Option<String>,
    #[serde(default)]
    pub effort_profile: crate::reasoning::Profile,
}

#[derive(Clone, Serialize, Deserialize)]
pub struct ModelSelection {
    pub model: String,
    pub base_url: String,
    pub provider: crate::config::ProviderKind,
    pub reasoning_effort: Option<String>,
    #[serde(default)]
    pub effort_profile: crate::reasoning::Profile,
    #[serde(default)]
    pub context_limits: Option<crate::context_budget::Limits>,
}

// One field list keeps the in-memory state and its small persistence header in sync.
macro_rules! define_state {
    ($( $(#[$attribute:meta])* pub $field:ident: $kind:ty, )*) => {
        #[derive(Default, Serialize, Deserialize)]
        pub struct State {
            pub messages: crate::message_history::MessageHistory,
            $( $(#[$attribute])* pub $field: $kind, )*
        }
        #[derive(Serialize)]
        struct StateHeader<'a> {
            $( $(#[$attribute])* $field: &'a $kind, )*
        }
        impl State {
            fn header(&self) -> Result<Value> {
                Ok(serde_json::to_value(StateHeader { $( $field: &self.$field, )* })?)
            }
        }
    }
}
define_state! {
    pub version: u32,
    #[serde(default)]
    pub configuration_receipts: crate::configuration_receipts::Ledger,
    #[serde(default)]
    pub turn_cancel_receipts: crate::turn_cancel::Ledger,
    pub cwd: PathBuf,
    #[serde(default)]
    pub title: Option<String>,
    /// Keep the original user text independently of compaction and skill expansion.
    #[serde(default)]
    pub title_prompt: Option<String>,
    #[serde(default)]
    pub title_named: bool,
    /// Id of the turn that is currently running (codex's `Turn.id`). A steer submission must
    /// name it, so a message can never be appended to a turn the client did not observe.
    /// Cleared when the turn ends; its absence means "no active turn".
    #[serde(default)]
    pub turn_id: Option<String>,
    /// Previously announced host tools, not a connection or execution grant.
    #[serde(default)]
    pub announced_host_tools: std::collections::BTreeSet<String>,
    /// Discovery state only; never permissions or proof of a live capability.
    #[serde(default)]
    pub loaded_tool_groups: Vec<String>,
    /// Persisted before executing any tool. An interrupted action is never automatically rerun.
    pub pending: Vec<crate::protocol::Call>,
    #[serde(default)]
    pub queued: Vec<Message>,
    #[serde(default)]
    pub checkpoints: Vec<crate::checkpoint::Checkpoint>,
    /// File rewind leaves durable tasks alive; retain their original ownership evidence.
    #[serde(default)]
    pub rewound_checkpoints: Vec<String>,
    #[serde(default)]
    pub plan: Value,
    #[serde(default)]
    pub compact_count: usize,
    /// Last command projections appended to history, reset by a new compaction generation.
    #[serde(default)]
    pub command_context: crate::commands::ContextCursor,
    /// Actual reported nonpasses, separate from model-authored acceptance notes.
    #[serde(default)]
    pub observed_check_failures: crate::check_attention::Failures,
    #[serde(default)]
    pub context_refill: crate::context_cleanup::RefillGuard,
    #[serde(default)]
    pub goal: Option<crate::completion::Goal>,
    #[serde(default)]
    pub activity: Option<crate::activity::Activity>,
    #[serde(default)]
    pub permission_mode: Option<crate::protocol::Mode>,
    #[serde(default)]
    pub memory_policy: crate::memory::Policy,
    #[serde(default)]
    pub source_policy: crate::source_policy::Policy,
    #[serde(default)]
    pub source_start: usize,
    #[serde(default)]
    pub source_request_start: usize,
    #[serde(default)]
    pub source_handles: std::collections::BTreeSet<String>,
    #[serde(default)]
    pub recovery: Option<Recovery>,
    /// Original turn budget/configuration, retained while tools run. Recovery
    /// asks the model to inspect unknown outcomes; it never replays tool calls.
    #[serde(default)]
    pub continuation: Option<Recovery>,
    #[serde(default)]
    pub model_selection: Option<ModelSelection>,
    /// Actual endpoint refusals; never discard original transcript attachments.
    #[serde(default)]
    pub image_rejections: Vec<crate::image_support::Rejection>,
    #[serde(default)]
    pub context_observation: Option<crate::context_budget::Observation>,
    /// Runtime-observed file provenance survives context compaction. Values are SHA-256.
    #[serde(default)]
    pub created_files: std::collections::BTreeMap<String, String>,
    /// Actual approval decisions are separate from model-written summaries.
    #[serde(default)]
    pub approval_records: Vec<Value>,
    /// Bounded recoveries and repeated nonretryable failures in the current turn.
    /// Persisted through request recovery; a new user turn or fork clears them.
    #[serde(default)]
    pub runtime_failure_counts: std::collections::BTreeMap<String, usize>,
    /// Numeric provider evidence for a discarded generation, not its reasoning or tools.
    #[serde(default)]
    pub output_limit_profile: Option<crate::output_recovery::Profile>,
    /// Evidence-linked model assessments, separate from summaries and permissions.
    #[serde(default)]
    pub verification: crate::verification::Ledger,
    #[serde(default)]
    pub task_delivery: crate::task_delivery::Ledger,
    /// Short model-authored investigation notes, separate from history and permissions.
    #[serde(default)]
    pub handoff: Option<crate::handoff::Handoff>,
}

/// What the recovery writes into the transcript for an interrupted call that could
/// have changed something, and for one that provably could not.
const RECOVERED_ACTION_MAY_HAVE_HAPPENED: &str = "Agent was interrupted before recording the result. The action may have happened. Inspect current state before retrying.";
const RECOVERED_NOTHING_TO_INSPECT: &str = "Agent was interrupted before recording the result. This call cannot have changed anything; nothing needs inspection.";
/// The banner that used to accompany every recovery, whatever it had been waiting on.
const RECOVERED_TURN_FAILURE: &str = "Recovered an interrupted turn; unrecorded actions will not be replayed.";

/// Events that end the stretch of a turn a recovery could have been waiting in.
fn ends_recovery_run(kind: &str) -> bool {
    matches!(
        kind,
        "session_started"
            | "session_ended"
            | "turn_started"
            | "turn_completed"
            | "turn_cancelled"
            | "turn_failed"
            | "user_message"
    )
}

/// A recovery is recorded as one `turn_failed` line, and it reads the same whether the
/// turn was waiting on a `shell` or on a `read_file`. The log does record which calls were
/// requested before it, so replay re-decides there: a recovery whose interrupted calls
/// could not have changed anything is reported as a stopped turn, not a failure.
///
/// **Display only** — `events.jsonl` is the audit record and stays untouched; without a
/// requested call to judge (an old log, or a boundary in between) the red line is kept.
fn soften_effect_free_recoveries(lines: &[&str]) -> Vec<String> {
    let mut out = Vec::with_capacity(lines.len());
    // The calls the log requested but never saw finish: exactly what the recovery was
    // waiting on. Everything already answered is not part of the interruption.
    let mut open: Vec<(String, String)> = Vec::new();
    for line in lines {
        let Ok(value) = serde_json::from_str::<Value>(line) else {
            out.push((*line).to_string());
            continue;
        };
        let kind = value["type"].as_str().unwrap_or_default();
        let call_id = value["call_id"].as_str().unwrap_or_default();
        if kind == "tool_requested" {
            open.push((
                call_id.to_string(),
                value["name"].as_str().unwrap_or_default().to_string(),
            ));
        } else if matches!(kind, "tool_completed" | "tool_result" | "tool_failed" | "tool_denied") {
            open.retain(|(id, _)| id != call_id);
        } else if kind == "turn_failed" && value["message"].as_str() == Some(RECOVERED_TURN_FAILURE) {
            if open.is_empty() || open.iter().any(|(_, name)| crate::tools::may_have_effects(name)) {
                out.push((*line).to_string());
            } else {
                let mut event = json!({"type": "turn_cancelled"});
                for key in ["seq", "timestamp_ms"] {
                    if let Some(value) = value.get(key) {
                        event[key] = value.clone();
                    }
                }
                out.push(event.to_string());
            }
            open.clear();
            continue;
        } else if ends_recovery_run(kind) {
            open.clear();
        }
        out.push((*line).to_string());
    }
    out
}

pub struct Store {
    pub dir: PathBuf,
    pub state: State,
    pub is_new: bool,
    pub user_requests: crate::user_requests::Index,
    seq: u64,
    pub control_pending: std::collections::BTreeMap<String, (String,u64)>,
    _lock: File,
    log: File,
    stdio: bool,
    pub terminal_status: bool,
    // Receipt-bearing steers are admitted only while this turn still consumes input.
    pub closed_steer_target: Option<String>,
    pub trace: Option<crate::trace::Trace>,
    timing: crate::turn_timing::Timing,
    snapshot: std::cell::RefCell<crate::snapshot::Cache>,
}
impl Store {
    #[cfg(test)]
    pub fn open(dir: PathBuf, cwd: &Path, stdio: bool) -> Result<Self> {
        Self::open_with_recovery(dir, cwd, stdio, false)
    }

    pub fn open_with_recovery(dir: PathBuf, cwd: &Path, stdio: bool, recover: bool) -> Result<Self> {
        std::fs::create_dir_all(&dir)?;
        let dir = dir.canonicalize()?;
        let lock = OpenOptions::new()
            .create(true)
            .truncate(false)
            .read(true)
            .write(true)
            .open(dir.join("texo-agent.lock"))?;
        lock.try_lock()
            .context("This session is already open in another agent process")?;
        let state_path = dir.join("texo-agent-state.json");
        let forked = dir.join(FORK_FILE).is_file();
        let is_new = !state_path.exists() && !forked;
        let mut legacy = false;
        let mut state = if state_path.exists() {
            let value = crate::snapshot::load(&state_path).context("Invalid session state")?;
            legacy = value.get("recovery").is_none();
            let state: State = serde_json::from_value(value)?;
            if state.version != 1 {
                bail!("Unsupported session version {}", state.version);
            }
            if state.cwd != cwd {
                bail!(
                    "Session belongs to {}, not {}",
                    state.cwd.display(),
                    cwd.display()
                );
            }
            state
        } else {
            State {
                version: 1,
                cwd: cwd.into(),
                ..State::default()
            }
        };
        // Old summaries masqueraded as assistant turns without provider reasoning.
        // Keep them as explicitly untrusted continuation context instead.
        for message in &mut state.messages {
            if message.role == "assistant"
                && message.calls.is_empty()
                && message
                    .text
                    .starts_with("Prior conversation summary (original transcript preserved):")
            {
                message.role = "user".into();
                message.context_summary = true;
            }
        }
        let log_path = dir.join("events.jsonl");
        // Only a truncated last line can be repaired. Never silently discard valid history.
        let mut log = OpenOptions::new()
            .create(true)
            .truncate(false)
            .read(true)
            .append(true)
            .open(&log_path)?;
        let mut offset = 0u64;
        let mut seq = 0;
        let mut configuration = Value::Null;
        let mut model = String::new();
        let mut round = 0;
        let mut work_deadline_ms = None;
        let mut recoverable = None;
        let mut interrupted = false;
        let mut terminal = false;
        let mut cancelled = false;
        let mut reader = BufReader::new(File::open(&log_path)?);
        let mut user_requests = crate::user_requests::Index::default();
        loop {
            let mut line = String::new();
            let n = reader.read_line(&mut line)?;
            if n == 0 {
                break;
            }
            if !line.ends_with('\n') {
                log.set_len(offset)?;
                break;
            }
            let event: Value = serde_json::from_str(&line).context("Invalid event history")?;
            let next = event["seq"].as_u64().context("Missing event sequence")?;
            if next <= seq {
                bail!("Non-monotonic event history");
            }
            seq = next;
            match event["type"].as_str() {
                Some("user_message") => cancelled = false,
                Some("turn_started") if !cancelled => { interrupted = true; terminal = false; },
                Some("turn_completed" | "turn_failed") => { interrupted = false; terminal = true; },
                Some("turn_cancelled" | "cancel_requested" | "team_exited") => {
                    interrupted = false; terminal = true; cancelled = true;
                },
                _ => {}
            }
            user_requests.observe(&event, offset);
            offset += n as u64;
            // Upgrade older sessions from their original transcript, not a compacted
            // summary, tool output, or an expanded skill in state.messages.
            //
            if !forked && state.title_prompt.is_none() && event["type"] == "user_message" {
                state.title_prompt = event["text"].as_str().and_then(crate::title::prompt);
            }
            if legacy {
                match event["type"].as_str() {
                    Some("configuration_applied") => configuration = event.clone(),
                    Some("turn_started") => {
                        model = event["model"].as_str().unwrap_or_default().into();
                        round = 0;
                        work_deadline_ms = None;
                        recoverable = None;
                    }
                    Some("notice") if event["reason"] == "work_budget" => {
                        work_deadline_ms = event["work_deadline_ms"].as_u64();
                    }
                    Some("model_usage") => round = event["round"].as_u64().unwrap_or(0) as usize,
                    Some("model_activity") if event["phase"] == "waiting" => {
                        recoverable = configuration["base_url"]
                            .as_str()
                            .and_then(|base_url| {
                                Some(Recovery {
                                    model: model.clone(),
                                    base_url: base_url.into(),
                                    provider: serde_json::from_value(
                                        configuration["provider"].clone(),
                                    )
                                    .ok()?,
                                    round,
                                    finalizing: None,
                                    finalizing_budget: None,
                                    work_deadline_ms,
                                    clock: None,
                                    reasoning_effort: None,
                                    effort_profile: crate::reasoning::Profile::default(),
                                })
                            })
                            .filter(|r| !r.model.is_empty());
                    }
                    Some(
                        "assistant_delta" | "assistant_message" | "tool_requested"
                        | "turn_completed" | "turn_cancelled" | "turn_failed",
                    ) => recoverable = None,
                    _ => {}
                }
            }
        }
        if legacy
            && state.pending.is_empty()
            && !state.checkpoints.is_empty()
            && state
                .messages
                .last()
                .is_some_and(|m| m.role == "tool" || m.role == "user")
        {
            state.recovery = recoverable;
        }
        log.set_permissions(std::fs::Permissions::from_mode(0o600))?;
        log.flush()?;
        let mut store = Self {
            dir,
            state,
            is_new,
            user_requests,
            seq,
            _lock: lock,
            log,
            stdio,
            terminal_status: false,
            closed_steer_target: None,
            trace: None,
            timing: crate::turn_timing::Timing::default(),
            snapshot: Default::default(),
            control_pending: Default::default(),
        };
        // The terminal journal record wins even if the process died before
        // clearing a model-request checkpoint. No pending tool is required for
        // this cancellation race, and a late start cannot revoke the stop.
        if terminal && (store.state.recovery.is_some() || store.state.continuation.is_some()) {
            store.state.recovery = None;
            store.state.continuation = None;
            store.save()?;
        }
        let continuing = recover && interrupted && store.state.continuation.is_some();
        if continuing {
            store.state.recovery = store.state.continuation.clone();
        }
        if !store.state.pending.is_empty() {
            if !continuing { store.state.recovery = None; }
            let pending = std::mem::take(&mut store.state.pending);
            // Only calls that could have touched something keep both the "may have happened"
            // result and the failure banner. An interrupted read or question leaves nothing to
            // inspect, so reporting it as an error would be a false alarm.
            let mut effects = false;
            for call in pending {
                let error = if crate::tools::may_have_effects(&call.name) {
                    effects = true;
                    RECOVERED_ACTION_MAY_HAVE_HAPPENED
                } else {
                    RECOVERED_NOTHING_TO_INSPECT
                };
                store.state.messages.push(Message::result(
                    &call,
                    json!({"ok": false, "error": error}).to_string(),
                ));
            }
            store.save()?;
            if continuing {
                store.event("notice", json!({"reason":"session_recovery",
                    "message":"会话已自动接回，正在核对中断前的执行结果。"}))?;
            } else if effects {
                store.event("turn_failed", json!({"message": RECOVERED_TURN_FAILURE, "reason": "turn_interrupted"}))?;
            } else {
                // Nothing pending could have changed the workspace: a stopped turn is the
                // honest report, and the client already renders it as a neutral notice.
                store.event("turn_cancelled", json!({}))?;
            }
        }
        Ok(store)
    }
    pub fn save(&self) -> Result<()> {
        self.snapshot.borrow_mut().save(
            &self.dir, self.state.header()?, &self.state.messages, self.trace.as_ref(),
        )
    }

    pub fn current_sequence(&self) -> u64 { self.seq }

    pub fn event(&mut self, kind: &str, fields: Value) -> Result<()> {
        if !texo_agent_protocol::should_emit(kind, &fields) {
            return Ok(());
        }
        self.seq += 1;
        let mut event = texo_agent_protocol::envelope(kind, fields, self.seq);
        let now=event["timestamp_ms"].as_u64().unwrap_or(crate::trace::now_ms() as u64);
        self.timing.observe(kind,&event,now);
        if kind=="turn_metrics" {
            if let Some(metrics)=self.timing.metrics(now).as_object() {
                for (key,value) in metrics { event[key]=value.clone(); }
            }
        }
        if let Some(trace) = &self.trace {
            event = trace.redact_json(event);
            if trace.enabled() { trace.record("event", event.clone())?; }
        }
        let request_offset = if kind == "user_message" { Some(self.log.metadata()?.len()) } else { None };
        crate::json_io::write(&mut self.log, &event)?;
        writeln!(self.log)?;
        self.log.sync_data()?;
        if let Some(offset) = request_offset { self.user_requests.observe(&event, offset); }
        match kind {
            "approval_required" | "user_input_required"=>{if let Some(id)=event["approval_id"].as_str().or_else(||event["request_id"].as_str()) {self.control_pending.insert(id.into(),(kind.into(),self.seq));}},
            "approval_resolved" | "user_input_resolved"=>{if let Some(id)=event["approval_id"].as_str().or_else(||event["request_id"].as_str()) {self.control_pending.remove(id);}},
            "turn_completed" | "turn_cancelled" | "turn_failed"=>self.control_pending.clear(),
            _=>{},
        }
        self.print(&event)
    }
    fn print(&self, event: &Value) -> Result<()> {
        let mut out = std::io::stdout().lock();
        if self.stdio {
            writeln!(out, "{event}")?;
        } else {
            use std::io::IsTerminal;
            let kind = event["type"].as_str().unwrap_or("");
            if self.terminal_status && out.is_terminal() {
                let status = match kind {
                    "session_started" => Some("idle"),
                    "turn_started" => Some("working"),
                    "approval_resolved" | "user_input_resolved" if self.control_pending.is_empty() => Some("working"),
                    "approval_required" => Some("blocked:kind=permission"),
                    "user_input_required" => Some("blocked:kind=question"),
                    "turn_completed" => Some("done"),
                    "turn_cancelled" => Some("idle"),
                    "turn_failed" => Some("error"),
                    _ => None,
                };
                if let Some(state) = status { write!(out, "\x1b]7501;app=texo-agent:state={state}\x07")?; }
            }
            match kind {
                "user_input_required" => {
                    let questions = event["questions"].as_array().cloned().unwrap_or_default();
                    let mut lines: Vec<String> = Vec::new();
                    for (index, question) in questions.iter().enumerate() {
                        let text = question["question"].as_str().unwrap_or("");
                        lines.push(if questions.len() > 1 {
                            format!("{}. {text}", index + 1)
                        } else {
                            text.to_string()
                        });
                        for (n, option) in question["options"]
                            .as_array()
                            .into_iter()
                            .flatten()
                            .enumerate()
                        {
                            let label = option["label"].as_str().unwrap_or("");
                            let description = option["description"].as_str().unwrap_or("");
                            let note = if description.is_empty() {
                                String::new()
                            } else {
                                format!(" — {description}")
                            };
                            lines.push(format!("   {}. {label}{note}", n + 1));
                        }
                    }
                    lines.push("/answer <your answer>".into());
                    writeln!(out, "\n{}", lines.join("\n"))?;
                }
                "assistant_delta" => write!(out, "{}", event["text"].as_str().unwrap_or(""))?,
                "tool_requested" => writeln!(
                    out,
                    "\n→ {} {}",
                    event["name"].as_str().unwrap_or(""),
                    event["summary"].as_str().unwrap_or("")
                )?,
                "approval_required" => writeln!(
                    out,
                    "Approval {}: /allow, /allow-session or /deny",
                    event["approval_id"].as_str().unwrap_or("")
                )?,
                "turn_failed"
                | "protocol_error"
                | "model_selection_error"
                | "permission_mode_error"
                | "configuration_required"
                | "notice" => writeln!(out, "\n{}", event["message"].as_str().unwrap_or(""))?,
                "turn_completed" | "turn_cancelled" => writeln!(out, "\n> ")?,
                _ => {}
            }
        }
        out.flush()?;
        Ok(())
    }
    pub fn replay(&self) -> Result<()> {
        if !self.stdio {
            return Ok(());
        }

        println!("{}", json!({"type":"replay_begin"}));
        let lines = BufReader::new(File::open(self.dir.join("events.jsonl"))?)
            .lines()
            .collect::<std::io::Result<Vec<_>>>()?;
        let lines = lines.iter().map(String::as_str).collect::<Vec<_>>();
        let lines = soften_effect_free_recoveries(&lines);
        let lines = lines.iter().map(String::as_str).collect::<Vec<_>>();
        for line in texo_agent_protocol::compact_history(&lines) {
            self.print(&serde_json::from_str::<Value>(&line)?)?;
        }
        println!("{}", json!({"type":"replay_end"}));
        Ok(())
    }
}

// ---------------------------------------------------------------------------
// ---------------------------------------------------------------------------

///
pub const FORK_FILE: &str = "fork.json";

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Fork {
    pub source: String,
    #[serde(default)]
    pub created_ms: u64,
}

///
pub fn valid_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= 128
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))
}

///
pub fn adopt_fork(home: &Path, session: &str, source: &str, cwd: &Path) -> Result<()> {
    if !valid_id(source) {
        bail!("--fork-from 给的不是一个会话 id：{source}");
    }
    if source == session {
        bail!("分叉的源会话不能是自己");
    }
    let dir = home.join(session);
    if dir.join(FORK_FILE).is_file() {
        return Ok(());
    }
    let from = home.join(source);
    let source_state = from.join("texo-agent-state.json");
    if !source_state.is_file() {
        bail!("分叉的源会话 {source} 在这台机器上没有对话记录");
    }
    std::fs::create_dir_all(&dir)?;
    if dir.join("texo-agent-state.json").is_file() {
        bail!("会话 {session} 已经有对话记录，不能分叉进去");
    }

    let events = std::fs::read(from.join("events.jsonl"))
        .context("分叉的源会话没有事件记录")?;
    write_atomic(&dir.join("events.jsonl"), &events, 0o600)?;
    for entry in ["tool-outputs", "attachments"] {
        copy_dir(&from.join(entry), &dir.join(entry));
    }
    if let Ok(entries) = std::fs::read_dir(&from) {
        for entry in entries.flatten() {
            let name = entry.file_name();
            let name = name.to_string_lossy();
            if !name.starts_with("context-archive-") || !entry.path().is_file() {
                continue;
            }
            let _ = std::fs::copy(entry.path(), dir.join(name.as_ref()));
        }
    }
    let mut state: State =
        serde_json::from_value(crate::snapshot::load(&source_state)?).context("Invalid session state")?;
    prepare_fork(&mut state, cwd)?;
    write_atomic(
        &dir.join("texo-agent-state.json"),
        &serde_json::to_vec(&state)?,
        0o600,
    )?;
    let fork = Fork {
        source: source.into(),
        created_ms: crate::trace::now_ms() as u64,
    };
    write_atomic(&dir.join(FORK_FILE), &serde_json::to_vec_pretty(&fork)?, 0o600)?;
    Ok(())
}

fn prepare_fork(state: &mut State, cwd: &Path) -> Result<()> {
    if state.version != 1 {
        bail!("Unsupported session version {}", state.version);
    }
    if state.cwd != cwd {
        bail!(
            "Session belongs to {}, not {}",
            state.cwd.display(),
            cwd.display()
        );
    }
    state.pending.clear();
    state.queued.clear();
    state.checkpoints.clear();
    state.rewound_checkpoints.clear();
    state.runtime_failure_counts.clear();
    state.output_limit_profile = None;
    state.recovery = None;
    state.continuation = None;
    state.activity = None;
    state.goal = None;
    state.verification = Default::default();
    state.task_delivery = Default::default();
    state.title = None;
    state.title_prompt = None;
    state.title_named = false;
    Ok(())
}

fn write_atomic(path: &Path, bytes: &[u8], mode: u32) -> Result<()> {
    let tmp = path.with_extension(format!("{}.tmp", std::process::id()));
    let mut file = File::create(&tmp)?;
    file.set_permissions(std::fs::Permissions::from_mode(mode))?;
    file.write_all(bytes)?;
    file.sync_all()?;
    std::fs::rename(&tmp, path)?;
    Ok(())
}

fn copy_dir(from: &Path, to: &Path) {
    let Ok(entries) = std::fs::read_dir(from) else {
        return;
    };
    if std::fs::create_dir_all(to).is_err() {
        return;
    }
    for entry in entries.flatten() {
        if !entry.path().is_file() {
            continue;
        }
        let _ = std::fs::copy(entry.path(), to.join(entry.file_name()));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::protocol::Call;

    #[test]
    fn storage_header_retains_every_state_field_and_old_readers_cannot_drop_history() {
        let temp = tempfile::tempdir().unwrap(); let root = temp.path().canonicalize().unwrap();
        let mut store = Store::open(root.join("session"), &root, false).unwrap();
        store.state.messages.push(Message::text("user", "retained history"));
        let mut expected = serde_json::to_value(&store.state).unwrap();
        expected.as_object_mut().unwrap().remove("messages");
        assert_eq!(store.state.header().unwrap(), expected);
        store.save().unwrap();
        let path = store.dir.join("texo-agent-state.json");
        assert!(serde_json::from_slice::<State>(&std::fs::read(&path).unwrap()).is_err());
        let restored: State = serde_json::from_value(crate::snapshot::load(&path).unwrap()).unwrap();
        assert_eq!(serde_json::to_value(restored).unwrap(), serde_json::to_value(&store.state).unwrap());
    }

    #[test]
    #[ignore = "local persistence comparison; optional TEXO_SNAPSHOT_BENCH_INPUT points at a read-only snapshot"]
    fn incremental_snapshot_benchmark() {
        let temp = tempfile::tempdir().unwrap();
        let dir = temp.path().join("incremental"); std::fs::create_dir(&dir).unwrap();
        let mut state: State = if let Some(path) = std::env::var_os("TEXO_SNAPSHOT_BENCH_INPUT") {
            serde_json::from_value(crate::snapshot::load(Path::new(&path)).unwrap()).unwrap()
        } else {
            let mut state = State { version: 1, cwd: temp.path().into(), ..Default::default() };
            state.messages = (0..4096).map(|i| Message::text("assistant", format!("{i}:{}", "history\n\"value\"\\path\t".repeat(192)))).collect();
            state
        };
        let trace = crate::trace::Trace::open_internal(temp.path(), &crate::config::Config::default()).unwrap();
        trace.secret("isolated-persistence-key");
        let baseline = temp.path().join("full.json");
        let mut cache = crate::snapshot::Cache::default();
        let chunk_bytes = || std::fs::read_dir(dir.join("state-chunks")).unwrap().map(|e| e.unwrap().metadata().unwrap().len()).sum::<u64>();
        for scenario in ["migration", "queued_input", "append", "metadata"] {
            match scenario {
                "queued_input" => state.queued.push(Message::text("user", "Please continue.")),
                "append" => state.messages.push(state.queued.pop().unwrap()),
                "metadata" => state.title = Some("Updated title".into()),
                _ => {},
            }
            let start = std::time::Instant::now();
            let value = trace.redact_json(serde_json::to_value(&state).unwrap());
            let mut file = File::create(&baseline).unwrap();
            crate::json_io::write(&mut file, &value).unwrap(); file.sync_all().unwrap();
            let full_ms = start.elapsed().as_millis();
            let before = if dir.join("state-chunks").exists() { chunk_bytes() } else { 0 };
            let start = std::time::Instant::now();
            cache.save(&dir, state.header().unwrap(), &state.messages, Some(&trace)).unwrap();
            let incremental_ms = start.elapsed().as_millis();
            let header_bytes = std::fs::metadata(dir.join("texo-agent-state.json")).unwrap().len();
            let new_chunk_bytes = chunk_bytes() - before;
            assert_eq!(crate::snapshot::load(&dir.join("texo-agent-state.json")).unwrap(), value);
            eprintln!("scenario={scenario} full_bytes={} full_ms={full_ms} header_bytes={header_bytes} new_chunk_bytes={new_chunk_bytes} incremental_ms={incremental_ms}", std::fs::metadata(&baseline).unwrap().len());
        }
    }

    #[test]
    #[ignore = "local storage timing; uses only synthetic history and a private temporary directory"]
    fn hot_snapshot_benchmark() {
        let temp = tempfile::tempdir().unwrap();
        let mut state = State { version: 1, cwd: temp.path().into(), ..Default::default() };
        state.messages = (0..2048).map(|i| Message::text("assistant",
            format!("{i}:{}", "history 中文\n\"value\"\\path\t".repeat(384)))).collect();
        let history_bytes = serde_json::to_vec(&state.messages).unwrap().len();
        let mut cache = crate::snapshot::Cache::default();
        cache.save(temp.path(), state.header().unwrap(), &state.messages, None).unwrap();
        for scenario in ["metadata", "append", "edit"] {
            let mut samples = Vec::new();
            for i in 0..7 {
                match scenario {
                    "metadata" => state.title = Some(format!("title {i}")),
                    "append" => state.messages.push(Message::text("user", format!("Continue {i}"))),
                    "edit" => state.messages[0].text.push('!'),
                    _ => unreachable!(),
                }
                let start = std::time::Instant::now();
                cache.save(temp.path(), state.header().unwrap(), &state.messages, None).unwrap();
                samples.push(start.elapsed().as_micros());
            }
            assert_eq!(crate::snapshot::load(&temp.path().join("texo-agent-state.json")).unwrap()["messages"],
                serde_json::to_value(&state.messages).unwrap());
            eprintln!("hot_snapshot scenario={scenario} history_bytes={history_bytes} samples_us={samples:?}");
        }
    }

    #[test]
    fn managed_recovery_continues_from_unknown_tool_results_with_the_original_budget() {
        for (terminal, pending) in [None, Some("cancel_requested"), Some("turn_cancelled"), Some("turn_completed"), Some("team_exited")]
            .into_iter().flat_map(|terminal| [(terminal, true), (terminal, false)]) {
            let temp = tempfile::tempdir().unwrap();
            let root = temp.path().canonicalize().unwrap();
            let dir = root.join("session");
            {
                let mut store = Store::open(dir.clone(), &root, false).unwrap();
                store.state.continuation = Some(Recovery {
                    model:"m".into(), base_url:"https://example.invalid/v1".into(),
                    provider:crate::config::ProviderKind::Openai, round:7,
                    finalizing:None, finalizing_budget:None, work_deadline_ms:Some(123456),
                    clock:Some("original clock".into()), reasoning_effort:None, effort_profile:Default::default(),
                });
                store.state.recovery = store.state.continuation.clone();
                if pending {
                    store.state.pending.push(Call { id:"original-tool".into(), name:"shell".into(),
                        arguments:json!({"command":"never replay this command"}) });
                }
                store.event("turn_started", json!({})).unwrap();
                if let Some(kind) = terminal {
                    store.event(kind, json!({})).unwrap();
                    if kind == "cancel_requested" { store.event("turn_started", json!({})).unwrap(); }
                }
                store.save().unwrap();
            }
            let store = Store::open_with_recovery(dir, &root, false, true).unwrap();
            assert!(store.state.pending.is_empty());
            assert_eq!(store.state.recovery.is_some(), terminal.is_none());
            if let Some(recovery) = &store.state.recovery {
                assert_eq!(recovery.work_deadline_ms, Some(123456));
                assert_eq!(recovery.round, 7);
                assert_eq!(recovery.clock.as_deref(), Some("original clock"));
            }
            if pending {
                let result = store.state.messages.last().unwrap();
                assert_eq!(result.call_id.as_deref(), Some("original-tool"));
                assert!(result.text.contains("may have happened"));
            }
        }
    }

    #[test]
    fn interrupted_tool_is_recovered_without_reexecution_and_session_is_exclusive() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let dir = root.join("session");
        let call = Call {
            id: "interrupted".into(),
            name: "shell".into(),
            arguments: json!({"command":"some command"}),
        };
        {
            let mut store = Store::open(dir.clone(), &root, false).unwrap();
            assert!(Store::open(dir.clone(), &root, false).is_err());
            store.state.messages.push(Message {
                role: "assistant".into(),
                text: String::new(),
                calls: vec![call.clone()],
                call_id: None,
                images: vec![],
                documents: vec![],
                response_items: vec![],
                response_scope: None,
                anthropic_blocks: vec![],
                reasoning_content: None,
                context_summary: false,
                runtime_context: None,
                cache_breakpoint: false,
            });
            store.state.pending.push(call);
            store.save().unwrap();
        }
        let store = Store::open(dir, &root, false).unwrap();
        assert!(store.state.pending.is_empty());
        let result = store.state.messages.last().unwrap();
        assert_eq!(result.call_id.as_deref(), Some("interrupted"));
        assert!(result.text.contains("may have happened"));
    }

    #[test]
    fn interrupted_read_only_call_is_reported_as_a_stop_not_a_failure() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let dir = root.join("session");
        let call = Call {
            id: "question".into(),
            name: "request_user_input".into(),
            arguments: json!({"question":"Which one?","options":["A","B"]}),
        };
        {
            let mut store = Store::open(dir.clone(), &root, false).unwrap();
            store.state.pending.push(call);
            store.save().unwrap();
        }
        let store = Store::open(dir.clone(), &root, false).unwrap();
        assert!(store.state.pending.is_empty());
        let result = store.state.messages.last().unwrap();
        assert_eq!(result.call_id.as_deref(), Some("question"));
        assert!(result.text.contains("nothing needs inspection"));
        let events = std::fs::read_to_string(dir.join("events.jsonl")).unwrap();
        assert!(events.contains("\"turn_cancelled\""));
        assert!(!events.contains("\"turn_failed\""));
    }

    fn recovery_log(answered: &[&str], open: &[&str]) -> Vec<String> {
        let mut lines = vec![
            r#"{"seq":1,"type":"session_started"}"#.to_string(),
            r#"{"seq":2,"type":"turn_started"}"#.to_string(),
        ];
        let mut seq = 3u64;
        // Calls this turn already saw finish: they are not what the recovery was waiting on.
        for (index, name) in answered.iter().enumerate() {
            let id = format!("answered-{index}");
            lines.push(json!({"seq": seq, "type": "tool_requested", "call_id": id, "name": name}).to_string());
            seq += 1;
            lines.push(json!({"seq": seq, "type": "tool_completed", "call_id": id, "name": name}).to_string());
            seq += 1;
        }
        for (index, name) in open.iter().enumerate() {
            let id = format!("open-{index}");
            lines.push(json!({"seq": seq, "type": "tool_requested", "call_id": id, "name": name}).to_string());
            seq += 1;
            lines.push(json!({"seq": seq, "type": "tool_started", "call_id": id, "name": name}).to_string());
            seq += 1;
        }
        lines.push(
            json!({
                "seq": seq,
                "timestamp_ms": 99,
                "type": "turn_failed",
                "message": super::RECOVERED_TURN_FAILURE,
            })
            .to_string(),
        );
        lines
    }

    #[test]
    fn replay_reports_an_old_effect_free_recovery_as_a_stop() {
        // The shape of the real akfw2g log: a turn full of finished `shell` calls, killed
        // while the model waited for an answer to `request_user_input`.
        let lines = recovery_log(&["shell", "search_text"], &["request_user_input"]);
        let refs = lines.iter().map(String::as_str).collect::<Vec<_>>();
        let softened = super::soften_effect_free_recoveries(&refs);
        let last = softened.last().unwrap();
        assert!(last.contains("\"turn_cancelled\""), "{last}");
        assert!(!last.contains("Recovered an interrupted turn"), "{last}");
        // The client places events by sequence; dropping it would move the stop in the transcript.
        assert!(last.contains("\"timestamp_ms\":99"), "{last}");
        assert_eq!(softened.len(), lines.len());
        assert_eq!(softened[1..softened.len() - 1], lines[1..lines.len() - 1]);
    }

    #[test]
    fn replay_keeps_the_warning_when_the_interrupted_call_may_have_run() {
        for open in [vec!["shell"], vec!["read_file", "edit_file"]] {
            let lines = recovery_log(&["request_user_input"], &open);
            let refs = lines.iter().map(String::as_str).collect::<Vec<_>>();
            assert_eq!(super::soften_effect_free_recoveries(&refs), lines, "{open:?}");
        }
    }

    #[test]
    fn replay_keeps_the_warning_when_no_call_proves_it_was_read_only() {
        let lines = recovery_log(&["read_file"], &[]);
        let refs = lines.iter().map(String::as_str).collect::<Vec<_>>();
        assert_eq!(super::soften_effect_free_recoveries(&refs), lines);
    }

    #[test]
    fn replay_leaves_other_failures_and_stops_alone() {
        let lines = vec![
            r#"{"seq":1,"type":"tool_requested","call_id":"c1","name":"read_file"}"#.to_string(),
            r#"{"seq":2,"type":"turn_failed","message":"Model refused the request."}"#.to_string(),
            r#"{"seq":3,"type":"turn_cancelled"}"#.to_string(),
        ];
        let refs = lines.iter().map(String::as_str).collect::<Vec<_>>();
        assert_eq!(super::soften_effect_free_recoveries(&refs), lines);
    }

    #[test]
    fn replay_keeps_an_undecided_recovery_after_a_turn_boundary() {
        let lines = vec![
            r#"{"seq":1,"type":"tool_requested","call_id":"c1","name":"read_file"}"#.to_string(),
            r#"{"seq":2,"type":"turn_completed"}"#.to_string(),
            json!({"seq":3,"type":"turn_failed","message":super::RECOVERED_TURN_FAILURE}).to_string(),
        ];
        let refs = lines.iter().map(String::as_str).collect::<Vec<_>>();
        assert_eq!(super::soften_effect_free_recoveries(&refs), lines);
    }

    #[test]
    fn recovery_with_effectful_tool_marks_turn_interrupted_reason() {
        let temp = tempfile::tempdir().unwrap();
        let dir = temp.path().join("session");
        let cwd = temp.path().join("work");
        std::fs::create_dir_all(&cwd).unwrap();
        {
            let mut store = super::Store::open(dir.clone(), &cwd, false).unwrap();
            store.state.pending.push(crate::protocol::Call {
                id: "call-shell".into(),
                name: "shell".into(),
                arguments: json!({"command": "touch marker"}),
            });
            store.save().unwrap();
        }
        let _recovered = super::Store::open(dir.clone(), &cwd, false).unwrap();
        let events = std::fs::read_to_string(dir.join("events.jsonl")).unwrap();
        let last: Value = serde_json::from_str(events.lines().last().unwrap()).unwrap();
        assert_eq!(last["type"], "turn_failed");
        assert_eq!(last["message"], super::RECOVERED_TURN_FAILURE);
        assert_eq!(last["reason"], "turn_interrupted");
    }

    #[test]
    fn fork_copies_the_transcript_once_and_drops_source_runtime_state() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let home = root.join("agents");
        let cwd = root.join("work");
        std::fs::create_dir_all(&cwd).unwrap();
        {
            let mut store = Store::open(home.join("source"), &cwd, false).unwrap();
            store.state.messages.push(crate::protocol::Message::text("user", "hello"));
            store.event("user_message", json!({"text":"hello"})).unwrap();
            store.state.queued.push(crate::protocol::Message::text("user", "next"));
            store.state.rewound_checkpoints.push("old".into());
            store
                .state
                .runtime_failure_counts
                .insert("boom".into(), 2);
            store.state.output_limit_profile = Some(crate::output_recovery::Profile {
                output_tokens: Some(71), reasoning_tokens: Some(71),
            });
            store.state.recovery = Some(Recovery {
                model: "m".into(),
                base_url: "https://example.invalid/v1".into(),
                provider: crate::config::ProviderKind::Openai,
                round: 1,
                finalizing: None,
                finalizing_budget: None,
                work_deadline_ms: None,
                clock: None,
                reasoning_effort: None,
                effort_profile: Default::default(),
            });
            store.state.title = Some("源会话".into());
            store.state.title_prompt = Some("hello".into());
            store.state.title_named = true;
            store.save().unwrap();
        }
        let source_events = std::fs::read(home.join("source/events.jsonl")).unwrap();

        adopt_fork(&home, "forked", "source", &cwd).unwrap();

        let fork: Fork = serde_json::from_slice(
            &std::fs::read(home.join("forked").join(FORK_FILE)).unwrap(),
        )
        .unwrap();
        assert_eq!(fork.source, "source");
        assert_eq!(
            std::fs::read(home.join("forked/events.jsonl")).unwrap(),
            source_events,
            "面板历史要原样抄一份"
        );
        let state: State = serde_json::from_slice(
            &std::fs::read(home.join("forked/texo-agent-state.json")).unwrap(),
        )
        .unwrap();
        assert_eq!(state.messages.len(), 1);
        assert_eq!(state.messages[0].text, "hello");
        assert!(state.queued.is_empty());
        assert!(state.rewound_checkpoints.is_empty());
        assert!(state.runtime_failure_counts.is_empty());
        assert!(state.output_limit_profile.is_none());
        assert!(state.recovery.is_none());
        assert_eq!(state.title, None);
        assert_eq!(state.title_prompt, None);
        assert!(!state.title_named);

        {
            let mut store = Store::open(home.join("forked"), &cwd, false).unwrap();
            assert_eq!(store.state.title, None);
            assert_eq!(store.state.title_prompt, None);
            store.event("turn_completed", json!({})).unwrap();
        }
        let grown = std::fs::read(home.join("forked/events.jsonl")).unwrap();
        adopt_fork(&home, "forked", "source", &cwd).unwrap();
        assert_eq!(std::fs::read(home.join("forked/events.jsonl")).unwrap(), grown);
    }

    #[test]
    fn fork_refuses_bad_sources_and_existing_sessions() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let home = root.join("agents");
        let cwd = root.join("work");
        std::fs::create_dir_all(&cwd).unwrap();
        assert!(adopt_fork(&home, "forked", "../escape", &cwd).is_err());
        assert!(adopt_fork(&home, "forked", "forked", &cwd).is_err());
        assert!(adopt_fork(&home, "forked", "missing", &cwd).is_err());
        {
            let store = Store::open(home.join("source"), &cwd, false).unwrap();
            store.save().unwrap();
        }
        {
            let store = Store::open(home.join("taken"), &cwd, false).unwrap();
            store.save().unwrap();
        }
        let error = adopt_fork(&home, "taken", "source", &cwd).unwrap_err();
        assert!(error.to_string().contains("已经有对话记录"), "{error}");
        assert!(adopt_fork(&home, "elsewhere", "source", &root).is_err());
    }
}
