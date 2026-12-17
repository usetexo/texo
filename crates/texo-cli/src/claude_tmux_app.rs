//! Native chat over the interactive Claude TUI. A native PTY host owns the process; this bridge
//! owns only the panel connection. Messages come from each pane's JSONL; private
//! lifecycle hooks narrow terminal checks to transitions and input safety.
//! Interactive decisions use process-local JSON hooks; no global settings change.
//! The legacy hook receiver remains available for already running old panes.
#[cfg(test)]
use crate::agent_panel::Sink;

use std::collections::{BTreeMap, HashMap, HashSet, VecDeque};
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use anyhow::{Context, Result, bail};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::process::Command;

use crate::agent_panel::{
    ApprovalDecision, AttachmentInput, EventLog, Fork, adopt_fork_or_report, derive_title, ev,
    save_prompt_attachments,
};
use crate::claude_app::Input;

const RECORD: &str = "claude-tmux.json";
const HOOK_TIMEOUT: u64 = 600;
const HOOK_DIR_ENV: &str = "TEXO_CLAUDE_TMUX_HOOK_DIR";
const HOOK_BIN_ENV: &str = "TEXO_CLAUDE_TMUX_HOOK_BIN";
/// Poll cadence while a turn, delivery, approval, selection or screen check is in flight.
const TICK_ACTIVE: Duration = Duration::from_millis(150);
/// Idle panes only wait for hooks typed in the terminal, exits and usage changes.
/// Panel input still wakes the loop immediately and restores the active cadence.
const TICK_IDLE: Duration = Duration::from_secs(1);
/// An exited Claude only needs a restart request, which arrives as panel input.
const TICK_EXITED: Duration = Duration::from_secs(5);
/// Keep the active cadence briefly after activity so follow-up transitions are prompt.
const ACTIVE_GRACE: Duration = Duration::from_secs(5);
/// While idle, a live pane pid is trusted this long before asking tmux again.
const PANE_IDLE_RECHECK: Duration = Duration::from_secs(5);
/// Bounded wait for a pasted prompt to be confirmed in the composer (or for
/// an already-attempted Enter to produce a native receipt) before releasing
/// the serial delivery gate without re-pasting or repeating Enter.
const PENDING_PASTE_TIMEOUT: Duration = Duration::from_secs(15);
mod compaction;
mod composer;
mod interactions;
mod lifecycle;
mod notification;
mod observe;
mod picker;
mod session;
mod terminal;
mod workspace_trust;
pub(crate) mod usage;

fn uuid() -> String {
    let mut bytes = rand::random::<[u8; 16]>();
    bytes[6] = (bytes[6] & 15) | 64;
    bytes[8] = (bytes[8] & 63) | 128;
    let hex = bytes.iter().map(|b| format!("{b:02x}")).collect::<String>();
    format!(
        "{}-{}-{}-{}-{}",
        &hex[..8],
        &hex[8..12],
        &hex[12..16],
        &hex[16..20],
        &hex[20..]
    )
}

fn session_dir() -> Result<(String, PathBuf)> {
    let id = std::env::var("TEXO_SESSION").context("Claude interactive panel must be launched by a texo session")?;
    if id.is_empty()
        || !id
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_')
    {
        bail!("Invalid texo session ID");
    }
    Ok((id.clone(), texo_proto::paths::root().join("agents").join(id)))
}

fn private_dir(path: &Path) -> Result<()> {
    std::fs::create_dir_all(path)?;
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o700))?;
    Ok(())
}

fn write_json(path: &Path, value: &impl Serialize) -> Result<()> {
    write_bytes(path, &serde_json::to_vec(value)?)
}

fn write_bytes(path: &Path, bytes: &[u8]) -> Result<()> {
    let temp = path.with_extension(format!("{}.tmp", uuid()));
    let mut file = std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(&temp)?;
    file.set_permissions(std::fs::Permissions::from_mode(0o600))?;
    std::io::Write::write_all(&mut file, bytes)?;
    file.sync_all()?;
    std::fs::rename(temp, path)?;
    Ok(())
}

fn text(value: &Value, key: &str) -> String {
    value
        .get(key)
        .and_then(Value::as_str)
        .unwrap_or_default()
        .to_owned()
}

#[derive(Debug, Default, Clone, Serialize, Deserialize)]
struct PendingSelection {
    model: Option<String>,
    effort: Option<String>,
    permission_mode: Option<String>,
}

fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as u64
}

/// Saved before writing to the PTY. An empty or delayed screen is not proof
/// that a paste was dropped, so this operation may only resume with Enter.
#[derive(Debug, Clone, Serialize, Deserialize)]
struct PendingPaste {
    generation: String,
    text: String,
    prompt: String,
    image_paths: Vec<PathBuf>,
    images: Vec<crate::agent_panel::AttachmentRef>,
    files: Vec<crate::agent_panel::AttachmentRef>,
    request_id: Option<String>,
    origin: Option<String>,
    enter_attempted: bool,
    #[serde(default)]
    pasted_at_ms: u64,
}

#[derive(Debug, Serialize, Deserialize)]
struct Record {
    session_id: String,
    /// /clear was sent to the live CLI; never resume/read its previous UUID
    /// while waiting for the process record to announce the replacement.
    #[serde(default)]
    clear_from: Option<String>,
    generation: String,
    #[serde(default)]
    model: Option<String>,
    #[serde(default)]
    effort: Option<String>,
    #[serde(default)]
    permission_mode: Option<String>,
    #[serde(default)]
    ready: bool,
    #[serde(default)]
    transcript: Option<PathBuf>,
    #[serde(default)]
    transcript_offset: u64,
    /// A native fork copies JSONL context; only its own submit hook ends replay.
    #[serde(default)]
    fork_pending_prompt: bool,
    #[serde(default)]
    fork_skip_partial: bool,
    #[serde(default)]
    submitted: Option<String>,
    #[serde(default)]
    pending_paste: Option<PendingPaste>,
    #[serde(default)]
    team_delivery: Option<Value>,
    #[serde(default)]
    prompt_delivery: Option<Value>,
    #[serde(default)]
    team_exiting: bool,
    #[serde(default)]
    selection: Option<PendingSelection>,
    #[serde(default)]
    selection_check: Option<picker::Check>,
    /// Missing in old records: keep their live hook channel until process restart.
    #[serde(default)]
    terminal: bool,
    /// Only processes launched with this private JSON decision channel can answer in-panel.
    #[serde(default)]
    json_interactions: bool,
    /// Set only after this pane's private SessionStart hook actually arrives.
    /// Disabled/missing hooks and old processes retain screen-state compatibility.
    #[serde(default)]
    json_observation: bool,
    /// Attempts spent on the current submission: one retry after a lost paste.
    #[serde(default)]
    submit_retry: u8,
    /// Confirm the live composer at startup, after a stop/cancel, or a local command.
    #[serde(default)]
    screen_check: Option<lifecycle::Check>,
    #[serde(default)]
    background_work: Option<lifecycle::Background>,
    #[serde(default)]
    turn_error: Option<String>,
    #[serde(default)]
    workspace_trust: Option<workspace_trust::Request>,
    #[serde(default)]
    startup_cancelled: bool,
    #[serde(default)]
    startup_prompt: Option<String>,
    #[serde(default)]
    turn_item: Option<String>,
    #[serde(default)]
    text_blocks: Vec<(String, String)>,
    #[serde(default)]
    turn_observed: bool,
    /// Terminal screen text can include old replies and tool progress after
    /// the first tool. Persist this boundary across bridge reconnects.
    #[serde(default)]
    tool_seen_in_turn: bool,
    /// Name -> stable native subtask ID and last displayed progress. Not prose.
    #[serde(default)]
    terminal_tasks: HashMap<String, (String, String)>,
}

impl Default for Record {
    fn default() -> Self {
        Self {
            session_id: String::new(),
            clear_from: None,
            generation: uuid(),
            model: None,
            effort: None,
            permission_mode: None,
            ready: false,
            transcript: None,
            transcript_offset: 0,
            fork_pending_prompt: false,
            fork_skip_partial: false,
            submitted: None,
            pending_paste: None,
            team_delivery: None,
            prompt_delivery: None,
            team_exiting: false,
            selection: None,
            selection_check: None,
            terminal: true,
            json_interactions: false,
            json_observation: false,
            submit_retry: 0,
            screen_check: None,
            background_work: None,
            turn_error: None,
            workspace_trust: None,
            startup_cancelled: false,
            startup_prompt: None,
            turn_item: None,
            text_blocks: Vec::new(),
            turn_observed: false,
            tool_seen_in_turn: false,
            terminal_tasks: HashMap::new(),
        }
    }
}

mod pane;
use pane::Pane;

///
#[derive(Clone, Debug, PartialEq, Eq)]
enum Launch {
    Fresh,
    Resume(String),
    Fork(String),
}

///
fn launch_for(record: &Record, fork: Option<&Fork>) -> Launch {
    if record.clear_from.is_none()
        && !record.session_id.is_empty()
        && record
            .transcript
            .as_ref()
            .is_some_and(|p| resumable_transcript(p))
    {
        return Launch::Resume(record.session_id.clone());
    }
    if record.clear_from.is_none()
        && record.session_id.is_empty()
        && let Some(source) = fork.and_then(|f| f.agent_session.clone())
    {
        return Launch::Fork(source);
    }
    Launch::Fresh
}

fn claude_args(launch: &Launch) -> Vec<String> {
    match launch {
        // Claude chooses its UUID. Bind the transcript through its PID record.
        Launch::Fresh => Vec::new(),
        Launch::Resume(id) => vec!["--resume".into(), id.clone()],
        Launch::Fork(id) => vec!["--resume".into(), id.clone(), "--fork-session".into()],
    }
}

fn resumable_transcript(path: &Path) -> bool {
    use std::io::BufRead;
    let Ok(file) = std::fs::File::open(path) else {
        return false;
    };
    std::io::BufReader::new(file)
        .lines()
        .map_while(Result::ok)
        .any(|line| {
            serde_json::from_str::<Value>(&line).is_ok_and(|v| {
                matches!(v["type"].as_str(), Some("user" | "assistant")) && v["isSidechain"] != true
            })
        })
}

/// Text of the live composer: from the prompt marker down to the separator that
/// closes the input box, wrapped rows included. Whitespace is dropped because
/// widths differ between panes.
fn composer_text(screen: &str) -> String {
    let rows: Vec<&str> = screen.lines().collect();
    let Some(start) = rows.iter().rposition(|row| row.trim_start().starts_with('❯')) else {
        return String::new();
    };
    let mut text = String::new();
    for row in &rows[start..] {
        if is_rule(row) {
            break;
        }
        text.push_str(row);
    }
    text.trim_start_matches(|c: char| c == '❯' || c.is_whitespace())
        .to_string()
}

fn packed(text: &str) -> String {
    text.chars().filter(|c| !c.is_whitespace()).collect()
}

fn is_rule(row: &str) -> bool {
    row.trim().chars().take(8).count() == 8
        && row
            .trim()
            .chars()
            .all(|c| matches!(c, '─' | '━' | '╌' | '═' | '-' | ' '))
}

/// Claude drops the tail of a long paste into a placeholder; short ones stay
/// inline. A prefix match would also accept a duplicated or edited draft.
fn composer_shows(screen: &str, text: &str) -> bool {
    let want = packed(text);
    if want.is_empty() {
        return false;
    }
    let raw = composer_text(screen);
    if raw.contains("[Pasted text") {
        return true;
    }
    let got = packed(&raw);
    got == want
}

/// Claude can replace pasted image paths with attachment chips before Enter.
/// Only accept that rewrite for this message's saved images, with every other
/// character and the number of converted attachments accounted for.
fn composer_shows_images(screen: &str, text: &str, images: &[PathBuf]) -> bool {
    if images.is_empty() {
        return composer_shows(screen, text);
    }
    let raw = composer_text(screen);
    if raw.contains("[Pasted text") {
        return true;
    }
    let raw = packed(&raw);
    let mut want = packed(text);
    let mut converted = 0;
    for path in images {
        let path = packed(&path.to_string_lossy());
        if path.is_empty() || !want.contains(&path) {
            return false;
        }
        if !raw.contains(&path) {
            want = want.replacen(&path, "", 1);
            converted += 1;
        }
    }
    // Attachment chips precede the remaining draft. Strip only the converted
    // paths' chips, leaving any literal "[Image #n]" in the user's text intact.
    let mut got = raw.as_str();
    let mut numbers = HashSet::new();
    for _ in 0..converted {
        let Some(after) = got.strip_prefix("[Image#") else { return false; };
        let Some((number, after)) = after.split_once(']') else { return false; };
        if !number.bytes().all(|c| c.is_ascii_digit()) { return false; }
        let Ok(number) = number.parse::<usize>() else { return false; };
        if number == 0 || !numbers.insert(number) {
            return false;
        }
        got = after;
    }
    got == want
}

#[cfg(test)]
#[test]
fn pasted_text_is_confirmed_in_the_composer_before_enter() {
    let idle = "⏺ 已经写好\n────────────────\n❯ 可以，开始写全文\n────────────────\n  ⏵⏵ auto mode on";
    assert!(composer_shows(idle, "可以，开始写全文"));
    assert!(!composer_shows(&idle.replace("可以，开始写全文", "可以，开始写全文可以，开始写全文"), "可以，开始写全文"));
    assert!(!composer_shows(&idle.replace("可以，开始写全文", "可以，开始写全文，另有修改"), "可以，开始写全文"));
    // An idle composer that never took the paste must not be submitted.
    let empty = "⏺ 已经写好\n────────────────\n❯ \n────────────────\n  ⏵⏵ auto mode on";
    assert!(!composer_shows(empty, "可以，开始写全文"));
    // Claude collapses very long pastes behind a placeholder.
    assert!(composer_shows("❯ [Pasted text #1 +200 lines]", &"字".repeat(400)));
}

#[cfg(test)]
#[test]
fn image_chips_confirm_only_the_expected_attachment_rewrite() {
    let images = vec![PathBuf::from("/tmp/one.png"), PathBuf::from("/tmp/two.png")];
    let prompt = "Compare these.\n请读取随消息附上的图片文件：\n/tmp/one.png\n/tmp/two.png\n";
    let screen = |input: &str| format!("────────────────\n❯ {input}\n────────────────\n? for shortcuts");
    assert!(composer_shows_images(&screen("[Image #4][Image #5]Compare these.\n请读取随消息附上的图片文件："), prompt, &images));
    assert!(composer_shows_images(&screen("[Image #4]Compare these.\n请读取随消息附上的图片文件：\n/tmp/two.png"), prompt, &images));
    assert!(composer_shows_images(&screen(prompt), prompt, &images));
    assert!(!composer_shows_images(&screen("[Image #4]Compare these.\n请读取随消息附上的图片文件："), prompt, &images));
    assert!(!composer_shows_images(&screen("[Image #4][Image #5]Another draft."), prompt, &images));
    assert!(!composer_shows_images(&screen("[Image #4][Image #5]Compare these.\n请读取随消息附上的图片文件： extra"), prompt, &images));
    assert!(!composer_shows_images(&screen("Compare these.\n/tmp/two.png"), prompt, &images));
    assert!(!composer_shows_images(&screen("[Image #4][Image #4]Compare these.\n请读取随消息附上的图片文件："), prompt, &images));
    assert!(!composer_shows_images(&screen(""), prompt, &images));
    assert!(!composer_shows_images(&screen("[Image #4]Compare these."), prompt, &[]));
    let only_image = "\n\n请读取随消息附上的图片文件：\n/tmp/one.png\n";
    assert!(composer_shows_images(&screen("[Image #2]请读取随消息附上的图片文件："), only_image, &images[..1]));
    assert!(composer_shows_images(&screen("[Image #2][Image #7]请读取随消息附上的图片文件："), &format!("[Image #7]{only_image}"), &images[..1]));
}

fn blocking(value: &Value) -> bool {
    matches!(text(value, "hook_event_name").as_str(), "PermissionRequest" | "Elicitation")
        || (text(value, "hook_event_name") == "PreToolUse"
            && matches!(
                text(value, "tool_name").as_str(),
                "AskUserQuestion" | "ExitPlanMode"
            ))
}

fn denied(value: &Value, reason: &str) -> Value {
    let event = text(value, "hook_event_name");
    if event == "Elicitation" {
        json!({"hookSpecificOutput":{"hookEventName":event,"action":"cancel"}})
    } else if event == "PermissionRequest" {
        json!({ "hookSpecificOutput": { "hookEventName": event,
            "decision": { "behavior": "deny", "message": reason, "interrupt": true } } })
    } else {
        json!({ "hookSpecificOutput": { "hookEventName": event,
            "permissionDecision": "deny", "permissionDecisionReason": reason } })
    }
}

/// Each hook durably queues its input before returning. Approval hooks wait for a
/// decision from the *user*. A missing/disconnected panel never means approval.
pub async fn hook(dir: &Path) -> Result<()> {
    let mut bytes = Vec::new();
    tokio::io::stdin()
        .take(4 * 1024 * 1024)
        .read_to_end(&mut bytes)
        .await?;
    let mut value: Value = serde_json::from_slice(&bytes)?;
    lifecycle::stamp_submit_boundary(&mut value);
    let queue = dir.join("queue");
    private_dir(&queue)?;
    let id = format!(
        "{:020}-{}",
        SystemTime::now().duration_since(UNIX_EPOCH)?.as_nanos(),
        uuid()
    );
    write_json(&queue.join(format!("{id}.json")), &value)?;
    if !blocking(&value) {
        println!("{{}}");
        return Ok(());
    }
    let response = dir.join("responses").join(format!("{id}.json"));
    let until = Instant::now() + Duration::from_secs(HOOK_TIMEOUT);
    loop {
        if let Ok(raw) = tokio::fs::read(&response).await {
            let answer: Value = serde_json::from_slice(&raw)?;
            println!("{answer}");
            // Keep the durable decision. If the bridge crashes between writing
            // it and retiring the pending card, reconnect must not ask again.
            return Ok(());
        }
        if Instant::now() >= until {
            // Keep the cancellation alongside the request so the panel also
            // retires it when it reconnects later.
            write_json(&dir.join(format!("{id}.expired")), &json!({}))?;
            println!(
                "{}",
                denied(&value, "Confirmation in texo timed out; request again. This action was not performed")
            );
            return Ok(());
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
}

struct Bridge {
    id: String,
    cwd: PathBuf,
    trust_config: PathBuf,
    dir: PathBuf,
    record: Record,
    fork: Option<Fork>,
    pane: Pane,
    log: EventLog,
    seen: HashSet<String>,
    messages: HashMap<String, String>,
    tools: HashMap<String, String>,
    pending: BTreeMap<String, Value>,
    shown: Option<String>,
    screen_request: Option<String>,
    screen_poll: Instant,
    /// Separate throttle for the send gates; never disturbs observation polling.
    gate_poll: Instant,
    running: bool,
    cancelling: bool,
    queue: VecDeque<(String, Vec<AttachmentInput>, Vec<AttachmentInput>, Option<String>, Option<&'static str>)>,
    last_activity: Instant,
    exited: bool,
    observer: observe::Observer,
    usage: usage::Monitor,
    idle: IdleCost,
}

/// Idle-cost bookkeeping only; losing it costs one extra write or tmux query.
#[derive(Default)]
struct IdleCost {
    /// Bytes last written to `claude-tmux.json`. Only this bridge writes the
    /// record, so an identical save is skipped instead of fsync + rename.
    saved: std::sync::Mutex<Option<Vec<u8>>>,
    /// Last live `#{pane_dead} #{pane_pid}` answer, when it was asked and the pid.
    pane: Option<(Instant, u32, String)>,
    report_agent: bool,
    announced_agent: Option<String>,
}

fn process_alive(pid: u32) -> bool {
    let Ok(pid) = libc::pid_t::try_from(pid) else { return false };
    // Signal 0 only checks existence; EPERM still means the pid exists.
    let exists = unsafe { libc::kill(pid, 0) } == 0;
    exists || std::io::Error::last_os_error().raw_os_error() == Some(libc::EPERM)
}

impl Bridge {
    fn run_dir(&self) -> PathBuf {
        self.dir.join(format!("run-{}", self.record.generation))
    }
    fn save(&self) -> Result<()> {
        let bytes = serde_json::to_vec(&self.record)?;
        let mut saved = self.idle.saved.lock().unwrap_or_else(|e| e.into_inner());
        if saved.as_deref() == Some(bytes.as_slice()) {
            return Ok(());
        }
        write_bytes(&self.dir.join(RECORD), &bytes)?;
        *saved = Some(bytes);
        Ok(())
    }

    /// Anything in flight, or recently active, keeps the original 150 ms cadence.
    fn active(&self) -> bool {
        if self.exited || self.record.startup_cancelled {
            return false;
        }
        self.running
            || self.cancelling
            || !self.record.ready
            || !self.queue.is_empty()
            || !self.pending.is_empty()
            || self.shown.is_some()
            || self.screen_request.is_some()
            || self.record.submitted.is_some()
            || self.record.pending_paste.is_some()
            || self.record.prompt_delivery.is_some()
            || self.record.team_delivery.is_some()
            || self.record.selection.is_some()
            || self.record.selection_check.is_some()
            || self.record.screen_check.is_some()
            || self.record.workspace_trust.is_some()
            || self.last_activity.elapsed() < ACTIVE_GRACE
    }

    fn tick_interval(&self) -> Duration {
        if self.exited || self.record.startup_cancelled {
            TICK_EXITED
        } else if self.active() {
            TICK_ACTIVE
        } else {
            TICK_IDLE
        }
    }

    /// One tmux query per tick serves both exit detection and session discovery.
    /// While idle, a live pane is re-asked only after `PANE_IDLE_RECHECK` or once
    /// its pid disappears; active ticks always ask tmux.
    async fn pane_state(&mut self, active: bool) -> Result<String> {
        if !active {
            if let Some((asked, pid, answer)) = &self.idle.pane {
                if asked.elapsed() < PANE_IDLE_RECHECK && process_alive(*pid) {
                    return Ok(answer.clone());
                }
            }
        }
        let answer = self
            .pane
            .call(&["display-message", "-p", "-t", "claude", "#{pane_dead} #{pane_pid}"])
            .await;
        self.idle.pane = answer.as_ref().ok().and_then(|answer| {
            let ("0", pid) = answer.trim().split_once(' ')? else { return None };
            let pid = pid.parse::<u32>().ok().filter(|pid| *pid > 0)?;
            Some((Instant::now(), pid, answer.clone()))
        });
        answer
    }

    async fn emit(
        &mut self,
        source: Option<String>,
        kind: &'static str,
        mut fields: Value,
    ) -> Result<()> {
        if let Some(source) = &source {
            if self.seen.contains(source) {
                return Ok(());
            }
            fields["tmux_source"] = json!(source);
        }
        self.log.emit(ev(kind, fields)).await?;
        if let Some(source) = source {
            self.seen.insert(source);
        }
        Ok(())
    }

    /// Keep inherited prose for deduplication, but recover live state only
    /// after this fork's own session_started boundary.
    fn restore_events(&mut self, raw: &str) {
        let mut owned = self.fork.is_none();
        for line in raw.lines() {
            let Ok(v) = serde_json::from_str::<Value>(line) else {
                continue;
            };
            if let Some(id) = v["tmux_source"].as_str() {
                self.seen.insert(id.into());
            }
            if v["type"] == "session_started" && v["session_id"] == self.id { owned = true; }
            let item = text(&v, "item");
            match text(&v, "type").as_str() {
                "assistant_delta" => self
                    .messages
                    .entry(item)
                    .or_default()
                    .push_str(&text(&v, "text")),
                "assistant_message" => {
                    self.messages.insert(item, text(&v, "text"));
                }
                _ if !owned => {}
                "tool_requested" => {
                    if self.running {
                        self.record.tool_seen_in_turn = true;
                    }
                    self
                        .observer
                        .tools
                        .insert(text(&v, "call_id"), text(&v, "name"));
                    if let Some(key) = v["tmux_tool_key"].as_str() {
                        self.tools.insert(key.into(), text(&v, "call_id"));
                    }
                }
                "turn_started" => {
                    self.running = true;
                    self.record.tool_seen_in_turn = false;
                    self.record.terminal_tasks.clear();
                }
                "subagent_progress" => {
                    self.record.terminal_tasks.insert(text(&v, "task"), (text(&v, "parent_call"), text(&v, "progress")));
                }
                "turn_completed" | "turn_cancelled" | "turn_failed" => {
                    self.running = false;
                    if v["background"] == true { self.observer.background = Some(true); }
                }
                "background_started" => self.observer.background = Some(true),
                "background_cleared" => self.observer.background = Some(false),
                "user_input_required" if text(&v, "request_id").starts_with("terminal-") => {
                    self.screen_request = Some(text(&v, "request_id"));
                }
                "user_input_resolved"
                    if self.screen_request.as_deref() == v["request_id"].as_str() =>
                {
                    self.screen_request = None;
                }
                _ => {}
            }
        }
    }

    async fn start(&mut self) -> Result<()> {
        self.start_with_options(false, false).await
    }

    // Only the explicit home-directory action can open its native trust dialog.
    async fn start_with_home_terminal(&mut self, home_terminal: bool) -> Result<()> {
        self.start_with_options(home_terminal, false).await
    }

    async fn start_with_recovery(&mut self, recovering: bool) -> Result<()> {
        self.start_with_options(false, recovering).await
    }

    async fn start_with_options(&mut self, home_terminal: bool, recovering: bool) -> Result<()> {
        if self.pane.alive().await {
            if self
                .pane
                .call(&["display-message", "-p", "-t", "claude", "#{pane_dead}"])
                .await?
                .trim()
                == "0"
            {
                if self.record.terminal {
                    // Reconnect must reconcile persisted busy state against
                    // this live pane, even if its last Stop hook was lost.
                    self.record.screen_check = Some(lifecycle::Check::Startup);
                    self.save()?;
                }
                return Ok(());
            }
            self.pane.kill().await?;
        }
        self.pane.ensure_no_legacy().await?;
        if self.record.startup_cancelled || self.record.workspace_trust.is_some() { return Ok(()); }
        if !home_terminal && !workspace_trust::accepted(&self.trust_config, &self.cwd)? {
            self.record.workspace_trust = Some(workspace_trust::Request::new(&self.cwd)?);
            self.save()?;
            return Ok(());
        }
        let replacing_process = self.run_dir().is_dir();
        let launch = launch_for(&self.record, self.fork.as_ref());
        let resume = matches!(launch, Launch::Resume(_));
        if !resume {
            // Model changes before the first message may leave an empty file
            // that Claude cannot --resume. There is no conversation to lose.
            self.record.session_id.clear();
            self.record.transcript = None;
            self.record.transcript_offset = 0;
            self.record.fork_pending_prompt = matches!(launch, Launch::Fork(_));
            self.record.fork_skip_partial = false;
        }
        self.record.generation = uuid();
        self.record.terminal = true;
        self.record.json_interactions = true;
        self.record.json_observation = false;
        self.record.screen_check = Some(lifecycle::Check::Startup);
        self.record.background_work = None;
        self.record.turn_error = None;
        self.record.clear_from = None;
        self.record.ready = false;
        self.record.submitted = None;
        self.record.pending_paste = None;
        // The receipt ledger keeps the old request unknown. Its per-process
        // serial gate must not prevent a new explicit request in this process.
        self.record.prompt_delivery = None;
        self.record.submit_retry = 0;
        self.shown = None;
        self.pending.clear();
        self.screen_request = None;
        self.running = false;
        self.exited = false;
        self.last_activity = Instant::now();
        self.observer = observe::Observer::default();
        self.record.selection_check = None;
        if self.record.selection.is_none()
            && (self.record.model.is_some() || self.record.effort.is_some())
        {
            self.record.selection = Some(PendingSelection {
                model: self.record.model.clone(),
                effort: self.record.effort.clone(),
                permission_mode: None,
            });
        }
        let run = self.run_dir();
        for name in ["queue", "pending", "responses"] {
            private_dir(&run.join(name))?;
        }
        self.save()?;
        let bin = crate::agent_tools::program(crate::agent_tools::Tool::Claude);
        let line = interactions::command(&bin, &launch, &run)?;
        self.pane.start(&self.cwd, &line).await?;
        if replacing_process && !recovering {
            // A resumed process has no live approval from the exited process.
            // Retire those cards after replay, using a newer durable sequence.
            self.emit(None, "turn_completed", json!({"cancelled": true}))
                .await?;
        }
        Ok(())
    }

    async fn announce(&mut self) -> Result<()> {
        let mut session = json!({ "session_id": self.id, "agent": "claude", "cwd": self.cwd,
            "capabilities": ["session_control_v1", "prompt_receipts_v1", "team_message_v1", "team_exit_v1", "prompt", "cancel", "approval", "persistent_transcript", "remote",
                "streaming", "reasoning", "replay", "user_input", "images", "files", "model_select", "model_select_next_turn", "effort_select_next_turn", "usage", "refresh_usage"] });
        if self.record.json_interactions {
            session["capabilities"].as_array_mut().unwrap().push(json!("json_interactions"));
        }
        if self.record.terminal {
            session["capabilities"].as_array_mut().unwrap().push(json!("steer"));
        }
        self.emit(None, "session_started", session).await?;
        self.log.replay().await?;
        self.clear_screen_request().await?;
        if !self.record.json_interactions && self.record.workspace_trust.is_none() && !self.record.startup_cancelled {
            self.emit(None, "notice", json!({"text":"This Claude process has not enabled JSON questions. Handle the current confirmation in Claude TUI, then reopen the interactive session to enable them."})).await?;
        }
        let models = crate::claude_catalog::load(&crate::claude_costs::config_dir(), None);
        self.emit(None, "model_catalog", json!({"models": crate::claude_app::catalog_json_options(&models, self.record.model.as_deref(), false)})).await?;
        self.emit(None, "permission_modes", json!({"modes": []}))
            .await?;
        self.selection().await?;
        self.shown = None;
        Ok(())
    }

    async fn selection(&mut self) -> Result<()> {
        self.emit(
            None,
            "model_selected",
            json!({"model": self.record.selection.as_ref().and_then(|s|s.model.as_ref()).or(self.record.model.as_ref()), "effort": self.record.selection.as_ref().and_then(|s|s.effort.as_ref()).or(self.record.effort.as_ref()), "pending":self.record.selection.is_some()}),
        )
        .await?;
        self.emit(
            None,
            "permission_mode_selected",
            json!({"mode": self.record.selection.as_ref().and_then(|s|s.permission_mode.as_deref()).or(self.record.permission_mode.as_deref()).unwrap_or("default"), "pending":self.record.selection.is_some()}),
        )
        .await
    }

    async fn confirm_team_delivery(&mut self,_hook:&str,prompt:&str)->Result<()> {
        if let Some(delivery)=self.record.team_delivery.take() {
            let request=delivery["request_id"].as_str().context("Missing team delivery ID")?;
            if delivery["text"]==prompt {
                self.emit(Some(format!("team-message:{request}")),"agent_message",json!({"text":prompt,"request_id":request,"origin":"texo_team"})).await?;
            } else {self.emit(Some(format!("team-unknown:{request}")),"wake_unknown",json!({"request_id":request,"reason":"different_prompt_submitted"})).await?;}
        }
        Ok(())
    }

    async fn confirm_prompt_delivery(&mut self, source: String, prompt: &str) -> Result<bool> {
        if self.seen.contains(&source) || !self.record.prompt_delivery.as_ref().is_some_and(|delivery| delivery["submitted_prompt"] == prompt) {
            return Ok(false);
        }
        let mut delivery = self.record.prompt_delivery.take().unwrap();
        if self.record.pending_paste.as_ref().is_some_and(|p| p.request_id.as_deref() == delivery["request_id"].as_str()) {
            self.record.pending_paste = None;
        }
        delivery.as_object_mut().unwrap().remove("submitted_prompt");
        self.emit(Some(source), if delivery["origin"] == "texo_recovery" {"agent_message"} else {"user_message"}, delivery).await?;
        self.save()?;
        Ok(true)
    }
    async fn fail(&mut self, message: impl ToString) -> Result<()> {
        self.emit(
            None,
            "configuration_error",
            json!({"message": message.to_string()}),
        )
        .await
    }

    async fn drain_hooks(&mut self) -> Result<()> {
        // A fast native hook can beat PID-record discovery, especially after
        // /clear. Keep it queued until this pane's identity is established.
        if self.record.json_interactions
            && (self.record.session_id.is_empty() || self.record.clear_from.is_some())
        {
            return Ok(());
        }
        let run = self.run_dir();
        let mut queued = std::fs::read_dir(run.join("queue"))?
            .filter_map(|e| e.ok())
            .map(|e| e.path())
            .filter(|p| p.extension().is_some_and(|x| x == "json"))
            .collect::<Vec<_>>();
        queued.sort();
        for path in queued {
            let id = path
                .file_stem()
                .context("hook filename")?
                .to_string_lossy()
                .into_owned();
            let value: Value = serde_json::from_slice(&tokio::fs::read(&path).await?)?;
            let incoming_id = text(&value, "session_id");
            if text(&value, "hook_event_name") == "SessionStart"
                && text(&value, "agent_id").is_empty()
                && !incoming_id.is_empty()
                && incoming_id != self.record.session_id
            {
                // /clear and /resume may change the Claude id within this
                // run's private hook channel; keep the same ctx chat panel.
                let reset_turn =
                    self.record.ready || self.running || self.record.transcript.is_some();
                self.record.session_id = incoming_id.clone();
                self.record.transcript = None;
                self.record.transcript_offset = 0;
                self.record.fork_skip_partial = false;
                self.record.submitted = None;
                self.running = false;
                self.report_agent_handle().await;
                if reset_turn {
                    self.emit(Some(format!("{id}:reset")), "turn_completed", json!({}))
                        .await?;
                }
            }
            // Subagents inherit hooks. Their replies must not become the main
            // conversation's messages or finish its turn.
            if (!incoming_id.is_empty() && incoming_id != self.record.session_id)
                || (!text(&value, "agent_id").is_empty()
                    && !(self.record.json_observation && value["hook_event_name"] == "SubagentStop"))
            {
                if blocking(&value) {
                    write_json(
                        &run.join("responses").join(format!("{id}.json")),
                        &denied(&value, "Request human confirmation in the main session"),
                    )?;
                }
                std::fs::remove_file(path)?;
                continue;
            }
            if self.record.json_interactions && value["hook_event_name"] == "SessionStart" {
                self.record.json_observation = true;
            }
            if self.record.json_observation {
                self.observe_lifecycle(&id, &value).await?;
            } else if !self.record.terminal {
                self.on_hook(&id, &value).await?;
            }
            if blocking(&value) {
                std::fs::rename(&path, run.join("pending").join(format!("{id}.json")))?;
                self.pending.insert(id, value);
            } else {
                std::fs::remove_file(path)?;
            }
        }
        self.show_pending().await
    }

    async fn on_hook(&mut self, id: &str, value: &Value) -> Result<()> {
        let event = text(value, "hook_event_name");
        let source = |suffix: &str| Some(format!("{id}:{suffix}"));
        let subagent = !text(value, "agent_id").is_empty();
        if subagent
            && !matches!(
                event.as_str(),
                "PreToolUse" | "PostToolUse" | "PostToolUseFailure" | "PermissionRequest"
            )
        {
            return Ok(());
        }
        self.last_activity = Instant::now();
        if !subagent && let Some(effort) = value["effort"]["level"].as_str() {
            self.record.effort = Some(effort.into());
        }
        if !subagent && let Some(path) = value.get("transcript_path").and_then(Value::as_str) {
            self.record.transcript = Some(PathBuf::from(path));
        }
        match event.as_str() {
            "SessionStart" => {
                self.record.ready = true;
                if let Some(model) = value.get("model").and_then(Value::as_str) {
                    self.record.model = Some(model.into());
                }
                self.clear_screen_request().await?;
                self.selection().await?;
            }
            "UserPromptSubmit" => {
                self.record.ready = true;
                self.running = true;
                let prompt = text(value, "prompt");
                self.confirm_team_delivery(id,&prompt).await?;
                let delivered = self.confirm_prompt_delivery(format!("{id}:user"), &prompt).await?;
                if !delivered && self.record.submitted.as_deref() != Some(&prompt)
                    && !self.seen.contains(&format!("{id}:turn"))
                {
                    self.emit(source("user"), "user_message", json!({"text": prompt}))
                        .await?;
                }
                self.record.submitted = None;
                self.clear_screen_request().await?;
                self.emit(
                    source("turn"),
                    "turn_started",
                    json!({"model": self.record.model}),
                )
                .await?;
            }
            "MessageDisplay" => {
                let item = format!("tui:{}", text(value, "message_id"));
                let delta = text(value, "delta");
                if !self.seen.contains(&format!("{id}:delta")) {
                    self.messages
                        .entry(item.clone())
                        .or_default()
                        .push_str(&delta);
                }
                self.emit(
                    source("delta"),
                    "assistant_delta",
                    json!({"item": item, "text": delta}),
                )
                .await?;
                if value["final"] == true {
                    self.emit(
                        source("message"),
                        "assistant_message",
                        json!({"item": item, "text": self.messages.get(&item)}),
                    )
                    .await?;
                }
            }
            "PreToolUse" => {
                if !self.running {
                    self.running = true;
                    self.emit(
                        source("turn"),
                        "turn_started",
                        json!({"model": self.record.model}),
                    )
                    .await?;
                }
                let input = value.get("tool_input").cloned().unwrap_or(json!({}));
                let name = text(value, "tool_name");
                let call = text(value, "tool_use_id");
                let call = if call.is_empty() { id.into() } else { call };
                let key = format!("{name}:{input}");
                self.tools.insert(key.clone(), call.clone());
                self.emit(
                    source("tool"),
                    "tool_requested",
                    json!({"call_id": call, "name": name,
                    "summary": summary(&name, &input), "tmux_tool_key": key}),
                )
                .await?;
            }
            "PostToolUse" | "PostToolUseFailure" => {
                let call = self.call_id(id, value);
                let result = value
                    .get("tool_response")
                    .cloned()
                    .unwrap_or_else(|| json!(text(value, "error")));
                let result = result
                    .as_str()
                    .map(str::to_owned)
                    .unwrap_or_else(|| result.to_string());
                self.emit(source("done"), "tool_completed", json!({"call_id": call, "name": text(value,"tool_name"),
                    "success": event == "PostToolUse", "output": crate::agent_panel::truncate(result)})).await?;
            }
            "Stop" | "StopFailure" => {
                if event == "StopFailure" {
                    let message = ["last_assistant_message", "error_details", "error"]
                        .iter()
                        .map(|k| text(value, k))
                        .find(|s| !s.is_empty())
                        .unwrap_or_else(|| "Claude Code turn failed".into());
                    self.emit(source("error"), "turn_failed", json!({"message": message}))
                        .await?;
                }
                self.emit(
                    source("stop"),
                    "turn_completed",
                    json!({"cancelled": self.cancelling}),
                )
                .await?;
                self.running = false;
                self.cancelling = false;
            }
            "SessionEnd" => {
                self.record.ready = false;
            }
            "PostCompact" => {
                self.emit(source("compact"), "context_compacted", json!({}))
                    .await?;
            }
            "PostModelSwitch" => {
                if let Some(model) = value
                    .get("model")
                    .or_else(|| value.get("new_model"))
                    .and_then(Value::as_str)
                {
                    self.record.model = Some(model.into());
                    self.selection().await?;
                }
            }
            _ => {}
        }
        if !subagent && let Some(mode) = value.get("permission_mode").and_then(Value::as_str) {
            if self.record.permission_mode.as_deref() != Some(mode) {
                self.record.permission_mode = Some(mode.into());
                self.selection().await?;
            }
        }
        self.save()
    }

    fn call_id(&self, id: &str, value: &Value) -> String {
        let call = text(value, "tool_use_id");
        if !call.is_empty() {
            return call;
        }
        let key = format!(
            "{}:{}",
            text(value, "tool_name"),
            value.get("tool_input").unwrap_or(&Value::Null)
        );
        self.tools.get(&key).cloned().unwrap_or_else(|| id.into())
    }

    async fn show_pending(&mut self) -> Result<()> {
        if self.record.workspace_trust.is_some() { return self.show_workspace_trust().await; }
        let Some((id, value)) = self
            .pending
            .first_key_value()
            .map(|(a, b)| (a.clone(), b.clone()))
        else {
            self.shown = None;
            return Ok(());
        };
        if let Ok(raw) = std::fs::read(self.run_dir().join("responses").join(format!("{id}.json")))
        {
            self.respond(&id, serde_json::from_slice(&raw)?, "restored")
                .await?;
            return Ok(());
        }
        if self.run_dir().join(format!("{id}.expired")).exists() {
            self.respond(&id, denied(&value, "Confirmation timed out"), "cancelled")
                .await?;
            return Ok(());
        }
        if self.shown.as_deref() == Some(&id) {
            return Ok(());
        }
        self.clear_screen_request().await?;
        let call = self.call_id(&id, &value);
        let name = text(&value, "tool_name");
        if name == "AskUserQuestion" || text(&value, "hook_event_name") == "Elicitation" {
            let questions = interactions::questions(&value)?;
            self.emit(
                None,
                "user_input_required",
                json!({"request_id":id, "call_id":call,
                "questions": questions}),
            )
            .await?;
        } else {
            let input = &value["tool_input"];
            let summary = if name == "ExitPlanMode" {
                text(input, "plan")
            } else {
                summary(&name, input)
            };
            self.emit(
                None,
                "approval_required",
                json!({"approval_id":id,"call_id":call,"name":name,"summary":summary}),
            )
            .await?;
        }
        self.shown = Some(id);
        Ok(())
    }

    async fn respond(&mut self, id: &str, response: Value, decision: &str) -> Result<()> {
        let Some(value) = self.pending.get(id).cloned() else {
            return Ok(());
        };
        let run = self.run_dir();
        let response_path = run.join("responses").join(format!("{id}.json"));
        let response = if let Ok(raw) = std::fs::read(&response_path) {
            serde_json::from_slice(&raw)?
        } else {
            write_json(&response_path, &response)?;
            response
        };
        let input = text(&value, "tool_name") == "AskUserQuestion" || text(&value, "hook_event_name") == "Elicitation";
        let cancelled = matches!(response["hookSpecificOutput"]["action"].as_str(), Some("cancel" | "decline"))
            || response["hookSpecificOutput"]["permissionDecision"] == "deny"
            || response["hookSpecificOutput"]["decision"]["behavior"] == "deny";
        let decision = if cancelled { "deny" } else { decision };
        self.emit(Some(format!("{id}:resolved")), if input {"user_input_resolved"} else {"approval_resolved"},
            json!({"request_id":id,"approval_id":id,"call_id":self.call_id(id,&value),"decision":decision,"cancelled":cancelled})).await?;
        self.pending.remove(id);
        let _ = std::fs::remove_file(run.join("pending").join(format!("{id}.json")));
        self.shown = None;
        Ok(())
    }

    async fn clear_screen_request(&mut self) -> Result<()> {
        if let Some(id) = self.screen_request.take() {
            self.emit(None, "user_input_resolved", json!({"request_id":id}))
                .await?;
        }
        Ok(())
    }


}

fn summary(name: &str, input: &Value) -> String {
    for key in ["command", "file_path", "pattern", "description"] {
        let s = text(input, key);
        if !s.is_empty() {
            return s.chars().take(1200).collect();
        }
    }
    format!("{name}: {input}").chars().take(1200).collect()
}

fn approval_reply(value: &Value, decision: ApprovalDecision) -> Value {
    if decision == ApprovalDecision::Deny {
        return denied(value, "User denied this action");
    }
    let input = value.get("tool_input").cloned().unwrap_or(json!({}));
    let event = text(value, "hook_event_name");
    if event == "PreToolUse" {
        // ExitPlanMode needs updatedInput as well as the user's affirmative
        // decision. No global permission or settings changes are made here.
        return json!({"hookSpecificOutput":{"hookEventName":event,
            "permissionDecision":"allow","updatedInput":input}});
    }
    let mut answer = json!({"behavior":"allow","updatedInput":input});
    if decision == ApprovalDecision::AllowSession {
        let mut updates = value
            .get("permission_suggestions")
            .and_then(Value::as_array)
            .cloned()
            .unwrap_or_default();
        if updates.is_empty() {
            updates.push(json!({"type":"addRules","rules":[{"toolName":text(value,"tool_name")}],"behavior":"allow"}));
        }
        for update in &mut updates {
            update["destination"] = json!("session");
        }
        answer["updatedPermissions"] = json!(updates);
    }
    json!({"hookSpecificOutput":{"hookEventName":event,"decision":answer}})
}

fn question_reply(
    value: &Value,
    answers: &serde_json::Map<String, Value>,
    cancel: bool,
) -> Result<Value> {
    if cancel {
        return Ok(denied(value, "User cancelled the answer"));
    }
    let mut input = value.get("tool_input").cloned().unwrap_or(json!({}));
    for q in input["questions"].as_array().context("Invalid question format")? {
        let question = text(q, "question");
        if answers
            .get(&question)
            .and_then(Value::as_str)
            .is_none_or(|v| v.trim().is_empty())
        {
            bail!("Answer all questions");
        }
    }
    input["answers"] = json!(answers);
    Ok(json!({"hookSpecificOutput":{"hookEventName":"PreToolUse",
        "permissionDecision":"allow","updatedInput":input}}))
}

impl Bridge {
    async fn input(&mut self, input: Input) -> Result<()> {
        match input {
            Input::Configure {} | Input::ResetConfiguration => {}
            Input::Replay { .. } => {
                self.log.replay().await?;
                self.shown = None;
            }
            Input::TeamExit {request_id,after_sequence} => {
                if !texo_proto::agent_session::valid_request_id(&request_id) || self.running || self.cancelling || !self.queue.is_empty() || !self.pending.is_empty() || self.screen_request.is_some() || self.record.selection.is_some() || self.record.background_work.as_ref().is_some_and(lifecycle::Background::active) || self.log.current_sequence().await!=after_sequence || !self.pane.input_snapshot().await.as_ref().is_some_and(composer::Snapshot::empty) {
                    self.emit(None,"wake_deferred",json!({"request_id":request_id,"reason":"runtime_busy_or_changed"})).await?;
                } else {
                    self.pane.kill().await?;self.record.team_exiting=true;self.exited=true;self.record.ready=false;self.record.startup_cancelled=true;self.save()?;
                    self.emit(None,"team_exited",json!({"request_id":request_id})).await?;
                }
            }
            Input::TeamMessage {request_id,text,after_sequence} => {
                let reason=if !texo_agent_protocol::valid_team_input(&request_id,&text){Some("invalid_notification")}
                    else if !self.record.json_observation || !self.record.ready || self.exited || self.record.startup_cancelled {Some("hooks_or_live_session_required")}
                    else if self.running || self.cancelling || !self.queue.is_empty() || !self.pending.is_empty() || self.screen_request.is_some()
                        || self.record.selection.is_some() || self.record.team_delivery.is_some() || self.record.background_work.as_ref().is_some_and(lifecycle::Background::active) {Some("runtime_busy")}
                    else if self.log.current_sequence().await!=after_sequence {Some("state_changed")}
                    else if !self.pane.input_snapshot().await.as_ref().is_some_and(composer::Snapshot::empty) {Some("composer_not_empty")}else{None};
                if let Some(reason)=reason {
                    self.emit(None,"wake_deferred",json!({"request_id":request_id,"reason":reason})).await?;
                } else {
                    // Persist before touching the composer. A crash or missing
                    // UserPromptSubmit receipt is unknown, never a blind retry.
                    self.record.team_delivery=Some(json!({"request_id":request_id,"text":text}));self.save()?;
                    self.emit(None,"team_delivery_attempted",json!({"request_id":request_id})).await?;
                    self.pane.paste_text(&text).await?;
                    if !self.composer_holds(&text,&[]).await {
                        self.emit(None,"wake_unknown",json!({"request_id":request_id,"reason":"composer_not_confirmed"})).await?;
                    } else {
                        self.pane.submit().await?;
                        self.record.submitted=Some(text);self.record.screen_check=Some(lifecycle::Check::Submission);
                        self.running=true;self.last_activity=Instant::now();self.save()?;
                    }
                }
            }
            Input::Prompt {
                text,
                images,
                files,
                request_id,
            } => {
                if !text.trim().is_empty() || !images.is_empty() || !files.is_empty() {
                    if self.record.startup_cancelled {
                        self.reject_queued("startup_cancelled").await?;
                        self.record.startup_cancelled = false;
                        // A new explicit prompt replaces the canceled launch input.
                        self.record.startup_prompt = None;
                        self.start().await?;
                        self.show_workspace_trust().await?;
                    }
                    if self.exited {
                        self.pane.kill().await?;
                        self.start().await?;
                    }
                    self.queue.push_back((text, images, files, request_id, None));
                }
            }
            Input::Cancel => {
                self.reject_queued("cancelled").await?;
                if self.record.pending_paste.take().is_some() || self.record.submit_retry > 0 {
                    self.record.prompt_delivery = None;
                    self.record.submit_retry = 0;
                    if !self.running { self.emit(None, "cancel_requested", json!({})).await?; }
                }
                self.save()?;
                self.cancel_selection().await?;
                for (id, value) in self.pending.clone() {
                    self.respond(&id, denied(&value, "User interrupted this turn"), "cancelled")
                        .await?;
                }
                self.clear_screen_request().await?;
                if self.running {
                    self.cancelling = true;
                    self.record.screen_check = Some(lifecycle::Check::Settle);
                    self.pane
                        .call(&["send-keys", "-t", "claude", "Escape"])
                        .await?;
                    self.emit(None, "cancel_requested", json!({})).await?;
                    // The transcript records the actual interruption. Until it
                    // does, keep the turn busy and do not send a queued prompt.
                }
            }
            Input::Approval {
                approval_id,
                decision,
            } => {
                if self.decide_workspace_trust(&approval_id, decision).await? { return Ok(()); }
                if let Some(value) = self.pending.get(&approval_id).cloned() {
                    self.respond(
                        &approval_id,
                        approval_reply(&value, decision),
                        decision.label(),
                    )
                    .await?;
                } else if self.record.terminal {
                    bail!("This JSON confirmation request has ended; handle the current request");
                }
            }
            Input::UserInput {
                request_id,
                answers,
                cancel,
            } => {
                if let Some(value) = self.pending.get(&request_id).cloned() {
                    let response = interactions::answer(&value, &answers, cancel)?;
                    self.respond(&request_id, response, if cancel { "cancelled" } else { "answered" }).await?;
                } else if request_id.starts_with("terminal-") {
                    bail!("This terminal menu is disabled; handle it in Claude TUI. The new question interface only accepts JSON requests");
                }

            }
            Input::SelectModel { model, effort } => {
                if self.record.selection_check.is_some() {
                    bail!("Handle the current model-switch confirmation screen first");
                }
                if let Some(model) = &model {
                    if model.trim().is_empty() || model.chars().any(char::is_control) {
                        bail!("Invalid model name");
                    }
                }
                if let Some(effort) = &effort {
                    if !["low", "medium", "high", "xhigh", "max"].contains(&effort.as_str()) {
                        bail!("Unsupported reasoning effort");
                    }
                }
                let selection = self
                    .record
                    .selection
                    .get_or_insert_with(PendingSelection::default);
                if model.is_some() {
                    selection.model = model;
                }
                if effort.is_some() {
                    selection.effort = effort;
                }
                self.save()?;
                self.selection().await?;
                self.apply_selection().await?;
            }
            Input::RestoreTeamPermissions{..}=>bail!("Interactive Claude keeps native permission settings; conditional restoration requires the SDK adapter"),
            Input::SelectPermissionMode { mode, .. } => {
                bail!(
                    "Interactive Claude uses Claude's own permission configuration; use the embedded terminal to change permission mode (requested: {mode})"
                );
            }
            Input::Task { .. } => {
                bail!("Interactive Claude background tasks are managed inside Claude TUI");
            }
        }
        self.show_pending().await
    }

    async fn apply_selection(&mut self) -> Result<()> {
        if !self.pending.is_empty()
            || self.screen_request.is_some()
            || (self.record.selection_check.is_none() && (self.running || !self.record.ready))
        {
            return Ok(());
        }
        if self.record.selection.is_none() {
            return Ok(());
        }
        if !self.pane.empty_composer().await {
            return Ok(());
        }
        let selection = self.record.selection.as_ref().unwrap().clone();
        self.record.ready = false;
        if self.record.selection_check.is_none() {
            match self.pane.prepare_selection(&selection).await {
                Ok(check) => {
                    // Persist before pressing s. A disconnected bridge can
                    // resume verification after Claude's cache-warning dialog.
                    self.record.selection_check = Some(check.clone());
                    self.save()?;
                    if let Err(error) = self.pane.confirm_picker(&check).await {
                        self.record.selection = None;
                        self.record.selection_check = None;
                        if self.record.terminal {
                            self.record.screen_check.get_or_insert(lifecycle::Check::Settle);
                        }
                        self.save()?;
                        self.emit(
                            None,
                            "model_selection_error",
                            json!({"message":format!("{error:#}")}),
                        )
                        .await?;
                        self.selection().await?;
                    }
                    return Ok(());
                }
                Err(error) => {
                    self.record.selection = None;
                    if self.record.terminal {
                        self.record.screen_check.get_or_insert(lifecycle::Check::Settle);
                    }
                    self.save()?;
                    self.emit(
                        None,
                        "model_selection_error",
                        json!({"message":format!("{error:#}")}),
                    )
                    .await?;
                    return self.selection().await;
                }
            }
        }
        let result = self
            .pane
            .verify_picker(self.record.selection_check.as_ref().unwrap())
            .await;
        self.record.selection = None;
        self.record.selection_check = None;
        match result {
            Ok((model, effort)) => {
                self.record.model = Some(model);
                self.record.effort = effort;
                // verify_picker confirmed an empty idle composer via wait_composer.
                self.record.ready = true;
            }
            Err(error) => {
                if self.record.terminal {
                    self.record.screen_check.get_or_insert(lifecycle::Check::Settle);
                }
                self.emit(
                    None,
                    "model_selection_error",
                    json!({"message":format!("{error:#}")}),
                )
                .await?;
            }
        }
        self.save()?;
        self.selection().await
    }

    async fn cancel_selection(&mut self) -> Result<()> {
        if self.record.selection_check.take().is_some() {
            self.record.selection = None;
            if self.record.terminal {
                self.record.screen_check.get_or_insert(lifecycle::Check::Settle);
            }
            self.save()?;
            self.selection().await?;
        }
        Ok(())
    }

    /// Read the live composer until it holds the text we just pasted. Claude
    /// collapses very long pastes behind a placeholder, so that marker counts.
    async fn composer_holds(&self, text: &str, images: &[PathBuf]) -> bool {
        for _ in 0..12 {
            if composer_shows_images(&self.pane.screen().await, text, images) {
                return true;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        false
    }

    /// The pane is idle and no turn ever ran: the paste or the Enter was lost.
    /// Report it and hand the text back once, instead of holding the session
    /// "running" forever with nothing to show for it.
    async fn submit_lost(&mut self) -> Result<()> {
        let text = self.record.submitted.take().unwrap_or_default();
        self.record.pending_paste = None;
        self.running = false;
        self.cancelling = false;
        self.record.screen_check = None;
        self.record.turn_item = None;
        self.record.text_blocks.clear();
        self.record.turn_error = None;
        if let Some(delivery)=self.record.team_delivery.take() {
            self.emit(None,"wake_unknown",json!({"request_id":delivery["request_id"],"reason":"submit_not_confirmed"})).await?;
            return self.save();
        }
        if self.record.submit_retry == 0 && !text.is_empty()
            && self.pane.input_snapshot().await.is_some_and(|s|
                terminal::state(&s.plain) == terminal::State::Idle && composer_shows(&s.plain, &text))
        {
            self.record.submit_retry = 1;
            let request_id = self.record.prompt_delivery.as_ref().and_then(|v| v["request_id"].as_str()).map(str::to_owned);
            self.queue.push_front((text, Vec::new(), Vec::new(), request_id, None));
            self.emit(
                None,
                "notice",
                json!({"message":"Claude has not confirmed submission; checking the original message retained in the input field."}),
            )
            .await?;
        } else {
            self.record.submit_retry = 0;
            let request_id = self
                .record
                .prompt_delivery
                .take()
                .and_then(|v| v["request_id"].as_str().map(str::to_owned));
            self.save()?;
            if let Some(request_id) = request_id.as_deref() {
                self.log.prompt_status(request_id).await?;
            }
            self.emit(
                None,
                "turn_failed",
                json!({"message":"Claude message receipt is unverified; original request status is still unknown; no duplicate paste was sent."}),
            )
            .await?;
            return Ok(());
        }
        self.save()
    }

    /// The request whose paste is in flight, or whose lost submit was handed back
    /// for its single retry. It may already have reached Claude, so it is never
    /// reported as rejected; its receipt stays with the native submit hook.
    fn in_flight(&self, id: &str) -> bool {
        self.record.prompt_delivery.as_ref().and_then(|v| v["request_id"].as_str()) == Some(id)
    }

    /// Drop everything still waiting to be typed. Those requests never reached the
    /// terminal, so Core (`session send`, `spawn`) gets a definite `prompt_rejected`
    /// and may retry, instead of an "unknown" it can never resolve.
    async fn reject_queued(&mut self, reason: &str) -> Result<()> {
        let dropped: Vec<String> = self.queue.drain(..).filter_map(|queued| queued.3).collect();
        let dropped: Vec<String> = dropped.into_iter().filter(|id| !self.in_flight(id)).collect();
        for id in dropped {
            self.emit(None, "prompt_rejected", json!({"request_id": id, "reason": reason})).await?;
        }
        Ok(())
    }

    async fn send_queued(&mut self) -> Result<()> {
        if self.record.pending_paste.is_some() {
            if self.gate_poll.elapsed() < Duration::from_millis(250) { return Ok(()); }
            self.gate_poll = Instant::now();
            return self.resume_pending_paste().await;
        }
        self.apply_selection().await?;
        let steering = self.running;
        if self.cancelling
            || (self.record.selection.is_some() && !steering)
            || !self.pending.is_empty()
            || self.screen_request.is_some()
            || (self.record.terminal
                && (self.record.session_id.is_empty() || self.record.clear_from.is_some()))
        {
            return Ok(());
        }
        if !self.record.ready || self.queue.is_empty() {
            return Ok(());
        }
        if let Some(delivery) = &self.record.prompt_delivery {
            // One native receipt at a time. A second steer must not overwrite
            // the first submission while its UserPromptSubmit hook is in flight.
            let retrying_same = !self.running && self.record.submitted.is_none()
                && self.queue.front().and_then(|prompt| prompt.3.as_deref()) == delivery["request_id"].as_str();
            if !retrying_same { return Ok(()); }
        }
        // A cached frame can still show the empty composer from before a dialog
        // or menu appeared. Read the pane here instead, throttled so a queue
        // waiting on a busy composer cannot turn into a capture storm.
        let live = if self.record.terminal {
            if self.gate_poll.elapsed() < Duration::from_millis(250) {
                return Ok(());
            }
            let snapshot = self.pane.input_snapshot().await;
            self.gate_poll = Instant::now();
            snapshot
        } else {
            None
        };
        let mut already_in_composer = false;
        if steering {
            // Enter in Claude's live busy composer queues another user message
            // in the current run. Never paste into a dialog, a nonempty draft,
            // an unrecognized layout, or the legacy hook-based process. Slash
            // commands and model selection still wait for a confirmed idle turn.
            if !self.record.terminal
                || self.queue.front().is_some_and(|(text, _, _, _, _)| text.trim_start().starts_with('/'))
                || self.last_activity.elapsed() < Duration::from_millis(300)
                || !live.as_ref().is_some_and(|s| terminal::can_steer(&s.plain))
            {
                return Ok(());
            }
        } else if self.record.terminal {
            let front_text = self
                .queue
                .front()
                .map(|(text, _, _, _, _)| text.as_str())
                .unwrap_or("");
            let retry_holds = self.record.submit_retry > 0
                && !front_text.is_empty()
                && live.as_ref().is_some_and(|s| {
                    terminal::state(&s.plain) == terminal::State::Idle
                        && composer_shows(&s.plain, front_text)
                });
            if retry_holds {
                already_in_composer = true;
            } else if self.record.submit_retry > 0 || !live.as_ref().is_some_and(composer::Snapshot::empty) {
                // JSON readiness is not evidence that a human has left the TUI
                // composer empty. Read the screen now; never paste into a draft or
                // dialog. A retry whose held text disappeared remains unknown;
                // an empty frame still cannot authorize another paste.
                return Ok(());
            }
        }
        let Some((text, images, files, request_id, origin)) = self.queue.pop_front() else {
            return Ok(());
        };
        let attachments = match save_prompt_attachments(&self.dir, &images, &files).await {
            Ok(saved) => saved,
            Err(error) => {
                if let Some(id) = request_id.as_deref().filter(|id| !self.in_flight(id)) {
                    self.emit(None, "prompt_rejected", json!({"request_id": id, "reason": "attachment_failed"})).await?;
                }
                return self
                    .emit(
                        None,
                        "protocol_error",
                        json!({"message": format!("Attachment rejected: {error:#}")}),
                    )
                    .await;
            }
        };
        let mut prompt = attachments.text(&text);
        if !attachments.image_paths.is_empty() {
            prompt.push_str("\n\nRead the image files attached to this message:\n");
            for path in &attachments.image_paths {
                prompt.push_str(&format!("{}\n", path.display()));
            }
        }
        if self.record.terminal && prompt.trim() == "/clear" {
            self.record.clear_from = Some(self.record.session_id.clone());
            self.record.transcript = None;
            self.record.transcript_offset = 0;
            self.record.fork_skip_partial = false;
            // Persist before delivering the command: a disconnected bridge must
            // not resume the old conversation or bind its stale PID-file UUID.
            self.save()?;
        }
        if let Some(request_id) = &request_id {
            if self.record.prompt_delivery.as_ref().is_some_and(|v| v["request_id"] == *request_id) {
                self.record.prompt_delivery.as_mut().unwrap()["submitted_prompt"] = json!(prompt);
            } else {
                self.record.prompt_delivery = Some(json!({"request_id":request_id,"text":text,
                    "images":attachments.images,"files":attachments.files,"submitted_prompt":prompt,"origin":origin,
                    "resumes_sequence":crate::agent_recovery::source(Some(request_id), origin)}));
            }
            self.save()?; // Before either paste or Enter can have an effect.
        }
        let prepared = PendingPaste {
            generation: self.record.generation.clone(), text, prompt,
            image_paths: attachments.image_paths, images: attachments.images, files: attachments.files,
            request_id, origin: origin.map(str::to_owned), enter_attempted: false,
            pasted_at_ms: now_ms(),
        };
        if already_in_composer {
            if live.as_ref().is_some_and(composer::Snapshot::cursor_at_home) {
                self.pane.nudge_cursor_right().await?;
                tokio::time::sleep(Duration::from_millis(50)).await;
            }
            self.pane.submit().await?;
        } else if self.record.terminal && !steering {
            // Persist the original prepared bytes/references before the first
            // PTY write. Polls and bridge reconnects must never paste them again.
            self.record.pending_paste = Some(prepared.clone());
            self.save()?;
            self.pane.paste_text(&prepared.prompt).await?;
            if !self.composer_holds(&prepared.prompt, &prepared.image_paths).await {
                self.emit(None, "notice", json!({"message":
                    "Checking whether Claude received the message; original message and attachments are retained."})).await?;
                return Ok(());
            }
            return self.resume_pending_paste().await;
        } else {
            self.pane.paste_text(&prepared.prompt).await?;
            tokio::time::sleep(Duration::from_millis(150)).await;
            self.pane.submit().await?;
        }
        self.finish_submission(prepared, steering).await
    }

    async fn resume_pending_paste(&mut self) -> Result<()> {
        let Some(prepared) = self.record.pending_paste.clone() else { return Ok(()); };
        if prepared.generation != self.record.generation
            || self.running || self.cancelling || !self.pending.is_empty()
            || self.screen_request.is_some()
            || self.record.workspace_trust.is_some()
            || self.record.selection_check.is_some()
            || self.record.startup_cancelled || self.exited
        { return Ok(()); }
        if !prepared.enter_attempted {
            if let Some(live) = self.pane.input_snapshot().await
                && terminal::state(&live.plain) == terminal::State::Idle
                && composer_shows_images(&live.plain, &prepared.prompt, &prepared.image_paths)
            {
                let mut confirmed = true;
                if live.cursor_at_home() {
                    self.pane.nudge_cursor_right().await?;
                    tokio::time::sleep(Duration::from_millis(50)).await;
                    confirmed = self.pane.input_snapshot().await.is_some_and(|current| {
                        terminal::state(&current.plain) == terminal::State::Idle
                            && composer_shows_images(&current.plain, &prepared.prompt, &prepared.image_paths)
                    });
                }
                if confirmed {
                    // The live idle composer positively holds our exact paste;
                    // a stale ready=false flag must not deadlock submission.
                    self.record.ready = true;
                    // A crash or a failed tmux reply after this boundary is unknown. Read
                    // native receipts/state; do not issue another Enter on reconnect.
                    if let Some(pending) = self.record.pending_paste.as_mut() {
                        pending.enter_attempted = true;
                        pending.pasted_at_ms = now_ms();
                    }
                    self.record.submitted = Some(prepared.prompt.clone());
                    if self.record.json_observation {
                        self.record.screen_check = Some(lifecycle::Check::Submission);
                    }
                    self.save()?;
                    self.pane.submit().await?;
                    return self.finish_submission(prepared, false).await;
                }
            }
        }
        // Not confirmed (or Enter was already attempted and its reply/receipt
        // never arrived). Never re-paste or send another Enter; enforce a
        // bounded wait so a lost/edited paste cannot wedge the session forever.
        let now = now_ms();
        let started = if prepared.pasted_at_ms == 0 {
            if let Some(pending) = self.record.pending_paste.as_mut() {
                pending.pasted_at_ms = now;
            }
            self.save()?;
            now
        } else {
            prepared.pasted_at_ms
        };
        if now.saturating_sub(started) >= PENDING_PASTE_TIMEOUT.as_millis() as u64 {
            return self.abandon_pending_paste(prepared).await;
        }
        Ok(())
    }

    async fn abandon_pending_paste(&mut self, prepared: PendingPaste) -> Result<()> {
        self.record.pending_paste = None;
        if prepared.request_id.is_none()
            || self
                .record
                .prompt_delivery
                .as_ref()
                .and_then(|v| v["request_id"].as_str())
                == prepared.request_id.as_deref()
        {
            // Keep the receipt ledger's unknown status for this request_id,
            // while releasing this process's serial gate for later explicit input.
            self.record.prompt_delivery = None;
        }
        if self.record.submitted.as_deref() == Some(prepared.prompt.as_str()) {
            self.record.submitted = None;
        }
        self.record.submit_retry = 0;
        if self.record.terminal && !self.record.ready {
            self.record.screen_check.get_or_insert(lifecycle::Check::Settle);
        }
        self.save()?;
        if let Some(request_id) = prepared.request_id.as_deref() {
            self.log.prompt_status(request_id).await?;
        }
        let message = if prepared.enter_attempted {
            "Claude message receipt is unverified; original request status is still unknown; Enter was not pressed again."
        } else {
            "Timed out waiting to confirm the pasted message; original request status is still unknown; no duplicate paste or automatic submission was sent."
        };
        self.emit(None, "turn_failed", json!({"message": message})).await
    }

    async fn finish_submission(&mut self, prepared: PendingPaste, steering: bool) -> Result<()> {
        let PendingPaste { text, prompt, images, files, request_id, origin, .. } = prepared;
        self.record.pending_paste = None;
        if self.record.json_observation {
            // Native slash commands may never enter the model/hook loop.
            self.record.screen_check = Some(if prompt.trim_start().starts_with('/') { lifecycle::Check::LocalCommand } else { lifecycle::Check::Submission });
        }
        self.record.submitted = Some(prompt);
        if self.record.terminal && !steering {
            self.record.turn_item = Some(format!("terminal-{}", uuid()));
            self.record.text_blocks.clear();
            self.record.turn_observed = false;
            self.record.tool_seen_in_turn = false;
            self.record.terminal_tasks.clear();
            self.observer.reset_turn();
            self.record.turn_error = None;
        }
        self.save()?;
        self.running = true;
        self.last_activity = Instant::now();
        // New clients wait for UserPromptSubmit; an Enter keystroke alone is
        // not a receipt from Claude. Keep the legacy projection for old clients.
        if request_id.is_none() && self.record.submit_retry == 0 {
            self.emit(None, if origin.is_some() {"agent_message"} else {"user_message"}, json!({"text":text,"images":images,
                "files":files,"request_id":request_id,"origin":origin,
                "resumes_sequence":crate::agent_recovery::source(request_id.as_deref(), origin.as_deref())})).await?;
            self.record.prompt_delivery = None;
            self.save()?;
        }
        if self.fork.is_none()
            && let Some(title) = derive_title(&text)
            && !self.dir.join("title-set").exists()
        {
            self.emit(None, "title", json!({"text":title})).await?;
            std::fs::write(self.dir.join("title-set"), b"")?;
        }
        if !steering {
            self.emit(None, "turn_started", json!({"model":self.record.model})).await?;
        }
        Ok(())
    }

    async fn transcript(&mut self) -> Result<()> {
        let Some(path) = &self.record.transcript else {
            self.observer.transcript_readable = false;
            return Ok(());
        };
        let Ok(mut file) = tokio::fs::File::open(path).await else {
            self.observer.transcript_readable = false;
            return Ok(());
        };
        self.observer.transcript_readable = true;
        // The panel already copied this context. Do not turn inherited users,
        // tools or synthetic responses into current activity. The submit hook
        // records an exact prefix before Claude can generate the first reply.
        if self.record.fork_pending_prompt {
            return Ok(());
        }
        use tokio::io::AsyncSeekExt;
        if file.metadata().await?.len() < self.record.transcript_offset {
            self.record.transcript_offset = 0;
        }
        file.seek(std::io::SeekFrom::Start(self.record.transcript_offset))
            .await?;
        let mut reader = BufReader::new(file);
        let mut line = String::new();
        // Read complete records only; partial trailing writes are retried.
        for _ in 0..256 {
            if self.record.fork_skip_partial {
                // The snapshot can end inside a UTF-8 code point. Discard the
                // historical remainder as bytes before decoding any live JSONL.
                let mut remainder = Vec::new();
                let n = reader.read_until(b'\n', &mut remainder).await?;
                if n == 0 || remainder.last() != Some(&b'\n') { break; }
                self.record.transcript_offset += n as u64;
                self.record.fork_skip_partial = false;
                continue;
            }
            line.clear();
            let n = reader.read_line(&mut line).await?;
            if n == 0 || !line.ends_with('\n') {
                break;
            }
            self.record.transcript_offset += n as u64;
            let Ok(v) = serde_json::from_str::<Value>(&line) else {
                continue;
            };
            let id = text(&v, "uuid");
            if id.is_empty() {
                continue;
            }
            if v["isSidechain"] == true || v["parent_tool_use_id"].is_string() {
                continue;
            }
            if self.record.terminal {
                self.observe_record(&v).await?;
                continue;
            }
            if v["type"] == "user" {
                let content = &v["message"]["content"];
                let interrupted = content.as_str().is_some_and(interruption)
                    || content.as_array().is_some_and(|parts| {
                        parts
                            .iter()
                            .any(|p| p["text"].as_str().is_some_and(interruption))
                    });
                if interrupted && self.running && !self.seen.contains(&format!("transcript:{id}")) {
                    self.emit(
                        Some(format!("transcript:{id}")),
                        "turn_cancelled",
                        json!({}),
                    )
                    .await?;
                    self.running = false;
                    self.cancelling = false;
                    self.record.submitted = None;
                }
            }
            if v["type"] == "assistant" {
                if let Some(content) = v["message"]["content"].as_array() {
                    for (i, block) in content.iter().enumerate() {
                        if block["type"] == "thinking" {
                            self.emit(
                                Some(format!("transcript:{id}:{i}")),
                                "reasoning_message",
                                json!({"item":format!("{id}:{i}"),"text":block["thinking"]}),
                            )
                            .await?;
                        }
                    }
                }
            }
        }
        self.save()
    }

    async fn tick(&mut self) -> Result<()> {
        if self.record.workspace_trust.as_ref().is_some_and(|request| !request.terminal_started) {
            return self.show_workspace_trust().await;
        }
        if self.record.startup_cancelled { return Ok(()); }
        if let Some(snapshot) = self.usage.poll().await {
            self.emit(None, "rate_limit", snapshot).await?;
        }
        // Sampled before draining hooks and the transcript, so records written
        // just before an exit are still read before the exit is reported.
        let active = self.active();
        let pane = self.pane_state(active).await;
        if self.record.terminal {
            self.refresh_session(pane.as_deref().ok()).await?;
            self.locate_transcript();
        }
        self.drain_hooks().await?;
        self.transcript().await?;
        if !pane.as_ref().is_ok_and(|s| s.split_whitespace().next() == Some("0")) {
            if let Some(request) = self.record.workspace_trust.as_mut().filter(|r| r.terminal_started) {
                request.process_exited();
                let id = request.id.clone();
                self.record.ready = false;
                self.shown = None;
                self.save()?;
                self.emit(None, "protocol_error", json!({"operation":"workspace_trust","approval_id":id,
                    "message":"Claude exited before directory trust completed. Confirm again or cancel startup."})).await?;
                return self.show_workspace_trust().await;
            }
            if !self.exited {
                self.exited = true;
                self.record.ready = false;
                let screen = self.pane.exit_screen().await;
                self.running = false;
                self.reject_queued("runtime_exited").await?;
                self.emit(
                    None,
                    "turn_failed",
                    json!({
                        "message": format!("Claude Code exited. {}", screen.trim()),
                        "reason": "runtime_exited",
                    }),
                )
                .await?;
                self.save()?;
            }
            return Ok(());
        }
        self.advance_home_trust().await?;
        if self.record.workspace_trust.is_some() { return Ok(()); }
        if self.record.terminal {
            self.observe_screen().await?;
        }
        self.send_queued().await
    }
}

fn interruption(s: &str) -> bool {
    s.starts_with("[Request interrupted by user")
}

pub async fn stop() -> Result<()> {
    let (id, _) = session_dir()?;
    Pane::for_session(&id)?.kill().await
}

/// Finish an explicitly hosted terminal created by an older release. This only
/// attaches an existing exact session; it never creates a tmux server or pane.
pub async fn legacy_terminal_argv(id: &str) -> Result<Option<Vec<String>>> {
    let run=texo_proto::paths::root().join("run");
    let entries=match std::fs::read_dir(run) {
        Ok(entries)=>entries,
        Err(error) if error.kind()==std::io::ErrorKind::NotFound=>return Ok(None),
        Err(error)=>return Err(error.into()),
    };
    let mut live=Vec::new(); let mut dead=Vec::new();
    let target=format!("={id}");
    for entry in entries {
        let entry=entry?; let socket=entry.path();
        let name=entry.file_name(); let name=name.to_string_lossy();
        if !name.starts_with("tmux-") || !name.ends_with(".sock") {continue;}
        if !pane::socket_live(&socket).await? {continue;}
        let mut compatible=false;
        for bin in Pane::legacy_bins()?.into_iter().filter(|p|p.is_file()) {
            let old=pane::Legacy {bin,socket:socket.clone(),config:PathBuf::from("/dev/null")};
            let Ok(sessions)=old.call(&["list-sessions","-F","#{session_name}"]).await else {continue};
            compatible=true;
            if !sessions.lines().any(|name|name==id) {break;}
            let states=old.call(&["list-panes","-s","-t",&target,"-F","#{pane_dead}"]).await?;
            let states=states.lines().collect::<Vec<_>>();
            anyhow::ensure!(!states.is_empty() && states.iter().all(|s|matches!(*s,"0"|"1")),"Legacy terminal state is unconfirmed; the command was not started again");
            if states.contains(&"0") {live.push(old);} else {dead.push(old);}
            break;
        }
        anyhow::ensure!(compatible,"Legacy terminal owner is still running but compatibility access is unavailable; the command was not started again");
    }
    anyhow::ensure!(live.len()<=1,"Multiple legacy owners have a running terminal with this name; no terminal was selected or command restarted");
    if let Some(old)=live.pop() {
        let bin=Pane::pin_legacy(&old.bin)?;
        return Ok(Some(vec![bin.to_string_lossy().into_owned(),"-S".into(),old.socket.to_string_lossy().into_owned(),
            "-f".into(),"/dev/null".into(),"attach-session".into(),"-t".into(),target]));
    }
    for old in dead {
        let states=old.call(&["list-panes","-s","-t",&target,"-F","#{pane_dead}"]).await?;
        anyhow::ensure!(!states.trim().is_empty() && states.lines().all(|s|s=="1"),"Legacy terminal state changed; the command was not started again");
        old.call(&["kill-session","-t",&target]).await?;
    }
    Ok(None)
}

pub async fn stop_legacy_terminal(argv: &[String]) -> Result<()> {
    let old=pane::Legacy {bin:PathBuf::from(&argv[0]),socket:PathBuf::from(&argv[2]),config:PathBuf::from("/dev/null")};
    old.call(&["kill-session","-t",argv.last().context("legacy target")?]).await?;
    Ok(())
}

/// Attach a child terminal to an existing panel's TUI, never start another Claude.
pub async fn attach(id: &str) -> Result<()> {
    if id.is_empty() || !id.bytes().all(|c| c.is_ascii_alphanumeric() || c == b'-' || c == b'_') {
        bail!("Invalid Claude panel session ID");
    }
    let pane = Pane::for_session(id)?;
    if !pane.alive().await { bail!("Original Claude process has not started or has exited; return to the original session and retry"); }
    pane.attach().await

}

pub async fn run(initial: Option<String>, fork_from: Option<String>, io: crate::panel_host::Io) -> Result<()> {
    let (id, dir) = session_dir()?;
    private_dir(&dir)?;
    let cwd = std::env::current_dir()?.canonicalize()?;
    if let Some(source) = fork_from.as_deref() {
        adopt_fork_or_report(&dir, source, RECORD, "session_id", io.sink.clone()).await?;
    }
    let fork = Fork::load(&dir).await;
    let mut record = match tokio::fs::read(dir.join(RECORD)).await {
        Ok(raw) => {
            serde_json::from_slice(&raw).context("Claude tmux session record is corrupt; nothing was created or overwritten")?
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Record::default(),
        Err(e) => return Err(e.into()),
    };
    // Earlier menu readback could persist a prose description instead of an ID.
    let valid_model = |model: &String| !model.is_empty() && !model.chars().any(char::is_whitespace);
    record.model = record.model.filter(valid_model);
    if let Some(fork) = &fork {
        record.model = record.model.take().or_else(|| fork.inherited("model").filter(valid_model));
        record.effort = record.effort.take().or_else(|| fork.inherited("effort"));
    }
    let log = EventLog::open(&dir, io.sink.clone()).await?;
        let mut bridge = Bridge {
        pane: Pane::for_session(&id)?,
        id,
        cwd,
        trust_config: workspace_trust::config_path(),
        dir,
        record,
        fork,
        log,
        seen: HashSet::new(),
        messages: HashMap::new(),
        tools: HashMap::new(),
        pending: BTreeMap::new(),
        shown: None,
        screen_request: None,
        screen_poll: Instant::now(),
        gate_poll: Instant::now(),
        running: false,
        cancelling: false,
        queue: VecDeque::new(),
        last_activity: Instant::now(),
        exited: false,
        observer: observe::Observer::default(),
        usage: usage::Monitor::default(),
        idle: IdleCost { report_agent: true, ..Default::default() },
    };
    // Replay never resends user prompts or imports a parent's live requests.
    if let Ok(raw) = tokio::fs::read_to_string(bridge.dir.join("events.jsonl")).await {
        bridge.restore_events(&raw);
    }
    if let Some(selection) = &mut bridge.record.selection {
        selection.permission_mode = None;
        if selection.model.is_none() && selection.effort.is_none() {
            bridge.record.selection = None;
        }
    }
    bridge.record.team_exiting=false;
    let native_was_alive = bridge.pane.alive().await && bridge.pane
        .call(&["display-message", "-p", "-t", "claude", "#{pane_dead}"]).await.is_ok_and(|s| s.trim() == "0");
    let recovering = bridge.log.is_recovery();
    if let Err(e) = bridge.start_with_recovery(recovering).await {
        bridge.fail(format!("Claude interactive startup failed: {e:#}")).await?;
        return Ok(());
    }
    let pending_dir = bridge.run_dir().join("pending");
    for entry in std::fs::read_dir(pending_dir)
        .into_iter()
        .flatten()
        .flatten()
    {
        if entry.path().extension().is_none_or(|x| x != "json") {
            continue;
        }
        let value = serde_json::from_slice(&std::fs::read(entry.path())?)?;
        let id = entry
            .path()
            .file_stem()
            .context("pending hook")?
            .to_string_lossy()
            .into_owned();
        bridge.pending.insert(id, value);
    }
    bridge.announce().await?;
    bridge.report_agent_handle().await;
    bridge
        .emit(
            None,
            "configuration_applied",
            json!({"source":"claude-tmux","model":bridge.record.model,"session_id":(!bridge.record.session_id.is_empty()).then_some(&bridge.record.session_id)}),
        )
        .await?;
    bridge.show_workspace_trust().await?;
    if let Some(initial) = bridge.log.initial_prompt(initial) {
        if bridge.record.workspace_trust.is_some() || bridge.record.startup_cancelled {
            if bridge.record.startup_prompt.is_none() { bridge.record.startup_prompt = Some(initial); bridge.save()?; }
        } else { bridge.queue.push_back((initial, Vec::new(), Vec::new(), None, None)); }
    }
    if let Some(recovery) = bridge.log.take_recovery().await {
        use crate::agent_recovery::Decision;
        if native_was_alive && bridge.running {
            // Observe the existing native turn; do not submit another model request.
            bridge.emit(None,"turn_started",json!({"model":bridge.record.model,"recovered":true})).await?;
        }
        if !native_was_alive {
            bridge.running = false;
            match recovery {
                Decision::Continue(source) if bridge.pending.is_empty() && !bridge.record.session_id.is_empty()
                    && bridge.record.workspace_trust.is_none() && !bridge.record.startup_cancelled => {
                    if let Some(message) = usage::recovery_problem().await {
                        bridge.emit(None,"recovery_blocked",json!({"message":message})).await?;
                    } else {
                    bridge.emit(None,"recovery_attempted",json!({"source_sequence":source})).await?;
                    bridge.queue.push_back((crate::agent_recovery::CONTINUE.into(), vec![], vec![],
                        Some(format!("recovery-{source}")), Some("texo_recovery")));
                    }
                }
                Decision::Check(message) => bridge.emit(None,"recovery_blocked",json!({"message":message})).await?,
                Decision::Continue(_) => bridge.emit(None,"recovery_blocked",json!({"message":"Original conversation or pending permission is unverified; check before continuing"})).await?,
            }
        }
    }
    let mut lines = BufReader::new(io.input).lines();
    // Cadence follows state: idle and exited panes poll less, and panel input
    // pulls the next tick back to the active cadence.
    let mut next_tick = tokio::time::Instant::now() + TICK_ACTIVE;
    loop {
        tokio::select! {
            line = lines.next_line() => {
                let Some(line) = line? else { break; }; // Disconnect keeps tmux alive.
                next_tick = next_tick.min(tokio::time::Instant::now() + TICK_ACTIVE);
                if serde_json::from_str::<Value>(&line).is_ok_and(|v| v["type"] == "refresh_usage") {
                    bridge.usage.refresh();
                    continue;
                }
                match bridge.log.admit_input(&line).await {
                    Ok(false) => continue,
                    Ok(true) => {},
                    Err(error) => { bridge.emit(None,"protocol_error",json!({"message":format!("{error:#}")})).await?; continue; }
                }
                let input = serde_json::from_str::<Input>(&line);
                let workspace_trust_id = match &input {
                    Ok(Input::Approval { approval_id, .. }) => bridge.record.workspace_trust.as_ref()
                        .filter(|request| request.id == *approval_id).map(|request| request.id.clone()),
                    _ => None,
                };
                let error_kind = match &input {
                    Ok(Input::SelectModel { .. }) => "model_selection_error",
                    Ok(Input::SelectPermissionMode { .. }) => "permission_mode_error",
                    _ => "protocol_error",
                };
                let result = match input {
                    Ok(input) => bridge.input(input).await,
                    Err(e) => Err(e.into()),
                };
                if let Err(e) = result {
                    bridge.emit(None,error_kind,json!({"message":format!("{e:#}"),
                        "operation":workspace_trust_id.as_ref().map(|_| "workspace_trust"),
                        "approval_id":workspace_trust_id})).await?;
                    if bridge.running && error_kind == "protocol_error" { bridge.emit(None,"turn_started",json!({"model":bridge.record.model})).await?; }
                    bridge.shown = None;
                    // A rejected JSON answer is reissued with the same identity.
                }
            }
            _ = tokio::time::sleep_until(next_tick) => {
                bridge.tick().await?;
                next_tick = tokio::time::Instant::now() + bridge.tick_interval();
            }
        }
        if bridge.record.team_exiting {break;}
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn queued_requests_are_rejected_but_the_one_being_typed_stays_unknown() {
        let temp = tempfile::tempdir().unwrap();
        let sink = std::sync::Arc::new(std::sync::Mutex::new(Vec::new()));
        let mut bridge = observe::tests::bridge(temp.path(), sink.clone()).await;
        // A lost submit hands its request back to the queue for one retry; it may
        // already be in Claude's history, so it must not be reported as rejected.
        bridge.record.prompt_delivery = Some(json!({"request_id":"typed-request","text":"typed",
            "submitted_prompt":"typed","images":[],"files":[]}));
        bridge.queue.push_back(("typed".into(), vec![], vec![], Some("typed-request".into()), None));
        bridge.queue.push_back(("waiting".into(), vec![], vec![], Some("waiting-request".into()), None));
        bridge.queue.push_back(("legacy".into(), vec![], vec![], None, None));
        bridge.reject_queued("cancelled").await.unwrap();
        assert!(bridge.queue.is_empty());
        let events: Vec<Value> = sink.lock().unwrap().iter().map(|line| serde_json::from_str(line).unwrap()).collect();
        let rejected: Vec<_> = events.iter().filter(|e| e["type"] == "prompt_rejected").collect();
        assert_eq!(rejected.len(), 1, "{events:?}");
        assert_eq!(rejected[0]["request_id"], "waiting-request");
        assert_eq!(rejected[0]["reason"], "cancelled");
        let journal = std::fs::read_to_string(temp.path().join("events.jsonl")).unwrap_or_default();
        assert!(journal.contains("waiting-request"), "rejection must be journaled for Core: {journal}");
    }

    #[tokio::test]
    async fn the_runtime_declares_core_task_control() {
        let temp = tempfile::tempdir().unwrap();
        let sink = std::sync::Arc::new(std::sync::Mutex::new(Vec::new()));
        let mut bridge = observe::tests::bridge(temp.path(), sink.clone()).await;
        bridge.announce().await.unwrap();
        let events: Vec<Value> = sink.lock().unwrap().iter().map(|line| serde_json::from_str(line).unwrap()).collect();
        let started = events.iter().find(|e| e["type"] == "session_started").unwrap();
        let caps: Vec<&str> = started["capabilities"].as_array().unwrap().iter().filter_map(Value::as_str).collect();
        for cap in ["session_control_v1", "prompt_receipts_v1", "team_message_v1", "team_exit_v1"] {
            assert!(caps.contains(&cap), "{cap} missing from {caps:?}");
        }
    }

    #[tokio::test]
    async fn identified_tmux_prompt_waits_for_the_native_submit_receipt() {
        for path in ["hook", "lifecycle"] {
            let temp = tempfile::tempdir().unwrap();
            let sink = std::sync::Arc::new(std::sync::Mutex::new(Vec::new()));
            let mut bridge = observe::tests::bridge(temp.path(), sink.clone()).await;
            bridge.record.ready = true;
            bridge.record.submitted = Some("submitted text".into());
            bridge.record.prompt_delivery = Some(json!({"request_id":"first-message","text":"original text",
                "submitted_prompt":"submitted text","images":[],"files":[]}));
            bridge.queue.push_back(("second message".into(), vec![], vec![], Some("second-message".into()), None));
            bridge.send_queued().await.unwrap();
            assert_eq!(bridge.queue.len(), 1, "do not overwrite the first pending receipt");
            let hook = json!({"hook_event_name":"UserPromptSubmit","prompt":"submitted text"});
            for _ in 0..2 {
                match path {
                    "hook" => bridge.on_hook("first-submit", &hook).await.unwrap(),
                    "lifecycle" => bridge.observe_lifecycle("first-submit", &hook).await.unwrap(),
                    _ => unreachable!(),
                }
            }
            let events: Vec<Value> = sink.lock().unwrap().iter().map(|line| serde_json::from_str(line).unwrap()).collect();
            let user: Vec<_> = events.iter().filter(|e| e["type"] == "user_message").collect();
            assert_eq!(user.len(), 1, "duplicate receipt in {path}");
            assert_eq!(user[0]["request_id"], "first-message");
            assert_eq!(user[0]["text"], "original text");
            assert!(bridge.record.prompt_delivery.is_none());
            bridge.record.prompt_delivery = Some(json!({"request_id":"later-identical-message","text":"same text",
                "submitted_prompt":"submitted text","images":[],"files":[]}));
            if path == "hook" { bridge.on_hook("first-submit", &hook).await.unwrap(); }
            else { bridge.observe_lifecycle("first-submit", &hook).await.unwrap(); }
            assert_eq!(bridge.record.prompt_delivery.as_ref().unwrap()["request_id"], "later-identical-message");
        }
    }

    #[tokio::test]
    async fn steering_preserves_turn_state_and_respects_input_barriers() {
        use std::sync::{Arc, Mutex};
        let temp = tempfile::tempdir().unwrap();
        let dir = temp.path();
        let sink = Arc::new(Mutex::new(Vec::new()));
        let mut bridge = observe::tests::bridge(dir, sink.clone()).await;
        let screen = dir.join("screen");
        let pasted = dir.join("pasted");
        std::fs::write(&screen, "✻ Thinking… (esc to interrupt)\n────────────────────\n❯ \n────────────────────\n? for shortcuts").unwrap();
        std::fs::write(&bridge.pane.bin, format!(
            "#!/bin/sh\ncase \"$5\" in\ncapture-pane) cat '{}'; printf '\n2,2\n' ;;\nload-buffer) cat >> '{}' ;;\nesac\n",
            screen.display(), pasted.display())).unwrap();
        std::fs::set_permissions(&bridge.pane.bin, std::fs::Permissions::from_mode(0o700)).unwrap();
        std::fs::write(dir.join("title-set"), b"").unwrap();
        bridge.running = true;
        bridge.record.ready = true;
        bridge.record.session_id = uuid();
        bridge.record.turn_item = Some("same-turn".into());
        bridge.record.text_blocks = vec![("old-block".into(), "已有正文".into())];
        bridge.record.tool_seen_in_turn = true;
        bridge.record.turn_observed = true;
        bridge.record.selection = Some(PendingSelection { model: Some("next-model".into()), ..Default::default() });
        bridge.last_activity = Instant::now() - Duration::from_secs(2);
        bridge.queue.push_back(("追加内容".into(), vec![], vec![], None, None));
        bridge.record.terminal = false;
        bridge.send_queued().await.unwrap();
        bridge.record.terminal = true;
        bridge.cancelling = true;
        bridge.send_queued().await.unwrap();
        bridge.cancelling = false;
        bridge.pending.insert("approval".into(), json!({}));
        bridge.send_queued().await.unwrap();
        bridge.pending.clear();
        bridge.screen_request = Some("question".into());
        bridge.send_queued().await.unwrap();
        bridge.screen_request = None;
        assert!(!pasted.exists());
        assert_eq!(bridge.queue.len(), 1);
        bridge.observe_screen().await.unwrap();
        assert!(bridge.observer.fresh_screen(bridge.screen_poll).is_some_and(terminal::can_steer),
            "steering requires a fresh busy composer; ready={}, elapsed={:?}, screen={:?}",
            bridge.record.ready, bridge.screen_poll.elapsed(), bridge.observer.fresh_screen(bridge.screen_poll));
        bridge.gate_poll = Instant::now() - Duration::from_secs(1);
        bridge.send_queued().await.unwrap();
        assert_eq!(std::fs::read_to_string(&pasted).unwrap(), "追加内容");
        assert!(bridge.queue.is_empty());
        assert!(bridge.running && bridge.record.turn_observed && bridge.record.tool_seen_in_turn);
        assert_eq!(bridge.record.turn_item.as_deref(), Some("same-turn"));
        assert_eq!(bridge.record.text_blocks, vec![("old-block".into(), "已有正文".into())]);
        assert!(bridge.record.selection.is_some(), "next-turn model choice is still deferred");
        let events: Vec<Value> = sink.lock().unwrap().iter().map(|line| serde_json::from_str(line).unwrap()).collect();
        assert_eq!(events.len(), 1);
        assert_eq!(events[0]["type"], "user_message");
        bridge.queue.push_back(("/clear".into(), vec![], vec![], None, None));
        bridge.last_activity = Instant::now() - Duration::from_secs(2);
        bridge.send_queued().await.unwrap();
        assert_eq!(bridge.queue.len(), 1, "slash commands wait for idle");
        assert!(bridge.record.clear_from.is_none());
    }

    #[tokio::test]
    async fn running_selections_wait_for_a_confirmed_idle_composer() {
        use std::sync::{Arc, Mutex};
        let temp = tempfile::tempdir().unwrap();
        let dir = temp.path();
        let sink = Arc::new(Mutex::new(Vec::new()));
        let bin = dir.join("fake-tmux");
        // No Claude process is launched: capture the tmux command boundaries.
        std::fs::write(
            &bin,
            format!(
                "#!/bin/sh\nfor arg do [ \"$arg\" != -e ] || exit 64; done\nprintf '%s\\n' \"$5\" >> '{}'\n[ \"$5\" != has-session ]\n",
                dir.join("commands").display()
            ),
        )
        .unwrap();
        std::fs::set_permissions(&bin, std::fs::Permissions::from_mode(0o700)).unwrap();
        let mut bridge = Bridge {
            id: "selection-test".into(),
            cwd: dir.into(),
            trust_config: dir.join("claude-config.json"),
            dir: dir.into(),
            record: Record {
                model: Some("old-model".into()),
                permission_mode: Some("default".into()),
                ..Record::default()
            },
            fork: None,
            pane: Pane {
                legacy: Default::default(),
                bin,
                socket: dir.join("tmux.sock"),
                config: dir.join("tmux.conf"),
            },
            log: EventLog::open(dir, Sink::Buffer(sink.clone()))
                .await
                .unwrap(),
            seen: HashSet::new(),
            messages: HashMap::new(),
            tools: HashMap::new(),
            pending: BTreeMap::new(),
            shown: None,
            screen_request: None,
                screen_poll: Instant::now(),
                gate_poll: Instant::now(),
            running: true,
            cancelling: false,
            queue: VecDeque::new(),
            last_activity: Instant::now(),
            exited: false,
            observer: observe::Observer::default(),
            usage: usage::Monitor::default(),
            idle: IdleCost::default(),
        };
        bridge
            .input(Input::SelectModel {
                model: Some("first-model".into()),
                effort: None,
            })
            .await
            .unwrap();
        bridge
            .input(Input::SelectModel {
                model: Some("last-model".into()),
                effort: Some("high".into()),
            })
            .await
            .unwrap();
        bridge
            .input(Input::SelectPermissionMode {
                remember: true,
                mode: "auto".into(),
            })
            .await
            .unwrap_err();
        assert!(
            !dir.join("commands").exists(),
            "selection must not interrupt a running pane"
        );
        assert!(bridge.running);
        assert_eq!(bridge.record.model.as_deref(), Some("old-model"));
        // Hooks from the current turn cannot overwrite the pending user choice.
        bridge
            .on_hook(
                "old-hook",
                &json!({"hook_event_name":"Notification","permission_mode":"plan"}),
            )
            .await
            .unwrap();
        let saved: Record =
            serde_json::from_slice(&std::fs::read(dir.join(RECORD)).unwrap()).unwrap();
        assert_eq!(
            saved.selection.as_ref().unwrap().model.as_deref(),
            Some("last-model")
        );
        assert_eq!(saved.selection.as_ref().unwrap().permission_mode, None);
        bridge.record = saved;
        bridge.running = false;
        bridge.screen_request = Some("question".into());
        bridge.apply_selection().await.unwrap();
        assert!(
            !dir.join("commands").exists(),
            "do not dismiss an unanswered setup card"
        );
        bridge.screen_request = None;
        bridge.record.ready = false;
        bridge.send_queued().await.unwrap();
        assert!(
            !dir.join("commands").exists(),
            "wait for a positively idle composer"
        );
        assert!(bridge.record.selection.is_some());
    }

    #[test]
    fn a_cold_pane_starts_bare_and_a_live_one_resumes_itself() {
        assert!(claude_args(&launch_for(&Record::default(), None)).is_empty());
        let temp = tempfile::tempdir().unwrap();
        let transcript = temp.path().join("t.jsonl");
        std::fs::write(&transcript, "{\"type\":\"user\"}\n").unwrap();
        let r = Record {
            session_id: uuid(),
            transcript: Some(transcript),
            ..Record::default()
        };
        assert_eq!(
            claude_args(&launch_for(&r, None)),
            vec!["--resume".to_owned(), r.session_id.clone()]
        );
    }

    #[test]
    fn a_fork_takes_the_source_conversation_until_the_pane_has_its_own() {
        let source = uuid();
        let fork = Fork {
            source: "src".into(),
            agent_session: Some(source.clone()),
            record: None,
        };
        assert_eq!(
            claude_args(&launch_for(&Record::default(), Some(&fork))),
            vec![
                "--resume".to_owned(),
                source.clone(),
                "--fork-session".to_owned()
            ]
        );
        let temp = tempfile::tempdir().unwrap();
        let transcript = temp.path().join("t.jsonl");
        std::fs::write(&transcript, "{\"type\":\"assistant\"}\n").unwrap();
        let own = Record {
            session_id: uuid(),
            transcript: Some(transcript),
            ..Record::default()
        };
        assert_eq!(
            claude_args(&launch_for(&own, Some(&fork))),
            vec!["--resume".to_owned(), own.session_id.clone()]
        );
        let cleared = Record {
            clear_from: Some(source),
            ..Record::default()
        };
        assert!(
            claude_args(&launch_for(&cleared, Some(&fork))).is_empty(),
            "清掉的对话不能靠重新分叉又接回来"
        );
        let bare = Fork {
            source: "src".into(),
            agent_session: None,
            record: None,
        };
        assert!(claude_args(&launch_for(&Record::default(), Some(&bare))).is_empty());
    }

    #[tokio::test]
    async fn a_forked_pane_hands_tmux_the_source_and_the_fork_flag() {
        use std::sync::{Arc, Mutex};
        let temp = tempfile::tempdir().unwrap();
        let dir = temp.path();
        let sink = Arc::new(Mutex::new(Vec::new()));
        let mut bridge = observe::tests::bridge(dir, sink).await;
        let calls = dir.join("calls");
        std::fs::write(
            &bridge.pane.bin,
            format!("#!/bin/sh\necho \"$*\" >> '{}'\n", calls.display()),
        )
        .unwrap();
        std::fs::set_permissions(&bridge.pane.bin, std::fs::Permissions::from_mode(0o700)).unwrap();
        let cwd = bridge.cwd.canonicalize().unwrap();
        let mut projects = serde_json::Map::new();
        projects.insert(
            cwd.to_string_lossy().into_owned(),
            json!({"hasTrustDialogAccepted": true}),
        );
        std::fs::write(
            &bridge.trust_config,
            serde_json::to_vec(&json!({"projects": projects})).unwrap(),
        )
        .unwrap();
        let source = uuid();
        bridge.fork = Some(Fork {
            source: "src".into(),
            agent_session: Some(source.clone()),
            record: None,
        });
        bridge.start().await.unwrap();
        let line = std::fs::read_to_string(&calls).unwrap();
        assert!(line.contains("--fork-session"), "{line}");
        assert!(line.contains(&source), "接的必须是源会话：{line}");
        let own = uuid();
        let transcript = dir.join("own.jsonl");
        std::fs::write(&transcript, "{\"type\":\"user\"}\n").unwrap();
        bridge.record.session_id = own.clone();
        bridge.record.transcript = Some(transcript);
        std::fs::write(&calls, "").unwrap();
        bridge.start().await.unwrap();
        let line = std::fs::read_to_string(&calls).unwrap();
        assert!(!line.contains("--fork-session"), "{line}");
        assert!(line.contains(&own), "{line}");
        let before = bridge.log.current_sequence().await;
        bridge.start_with_recovery(true).await.unwrap();
        let events = std::fs::read_to_string(dir.join("events.jsonl")).unwrap();
        assert!(!events.lines().filter_map(|line| serde_json::from_str::<Value>(line).ok())
            .any(|event| event["seq"].as_u64().unwrap_or(0) > before && event["type"] == "turn_completed"),
            "automatic recovery must not finalize the original task before continuing it");
    }

    #[test]
    fn pane_environment_is_literal_local_and_compatible_with_old_tmux() {
        let temp = tempfile::tempdir().unwrap();
        let bin = temp.path().join("fake claude ' binary");
        std::fs::write(&bin, "#!/bin/sh\nexec /usr/bin/env\n").unwrap();
        std::fs::set_permissions(&bin, std::fs::Permissions::from_mode(0o700)).unwrap();
        let model = "model ' \" ; $(exit 91) `exit 92` $TEXO_SESSION";
        for explicit in [false, true] {
            let _record = Record {
                model: explicit.then(|| model.to_owned()),
                effort: explicit.then(|| "high".to_owned()),
                ..Record::default()
            };
            let run = temp.path().join("private hook ' channel");
            private_dir(&run).unwrap();
            let command = interactions::command(bin.to_str().unwrap(), &Launch::Fresh, &run).unwrap();
            let out = std::process::Command::new("/bin/sh")
                .args(["-c", &command])
                .env("TEXO_SESSION", "panel-27")
                .env(HOOK_DIR_ENV, "old-bridge-dir")
                .env(HOOK_BIN_ENV, "old-bridge-bin")
                .env("ANTHROPIC_MODEL", "user-default")
                .env("CLAUDE_CODE_EFFORT_LEVEL", "medium")
                .output()
                .unwrap();
            assert!(out.status.success(), "{out:?}");
            let text = String::from_utf8(out.stdout).unwrap();
            let lines: Vec<_> = text.lines().collect();
            assert!(lines.contains(&"TEXO_SESSION=panel-27"));
            assert!(lines.contains(&format!("{HOOK_DIR_ENV}=").as_str()));
            assert!(lines.contains(&format!("{HOOK_BIN_ENV}=").as_str()));
            assert!(lines.contains(&format!("ANTHROPIC_MODEL={}", "user-default").as_str()));
            assert!(lines.contains(&format!("CLAUDE_CODE_EFFORT_LEVEL={}", "medium").as_str()));
        }
    }

    #[test]
    fn approvals_are_explicit_and_session_grants_never_write_user_settings() {
        let request = json!({"hook_event_name":"PermissionRequest","tool_name":"Bash",
            "tool_input":{"command":"echo test"},"permission_suggestions":[{
                "type":"addRules","destination":"userSettings","behavior":"allow","rules":[{"toolName":"Bash"}]}]});
        assert_eq!(
            denied(&request, "timeout")["hookSpecificOutput"]["decision"]["behavior"],
            "deny"
        );
        let allow = approval_reply(&request, ApprovalDecision::AllowSession);
        assert_eq!(
            allow["hookSpecificOutput"]["decision"]["updatedPermissions"][0]["destination"],
            "session"
        );
        assert_eq!(
            approval_reply(&request, ApprovalDecision::AllowOnce)["hookSpecificOutput"]["decision"]
                ["updatedPermissions"],
            Value::Null
        );
    }

    #[test]
    fn answers_preserve_question_input_and_refuse_missing_answers() {
        let v = json!({"hook_event_name":"PreToolUse","tool_name":"AskUserQuestion",
            "tool_input":{"questions":[{"question":"Which?","options":[{"label":"A"}]}]}});
        assert!(question_reply(&v, &serde_json::Map::new(), false).is_err());
        let answers = serde_json::from_value(json!({"Which?":"A"})).unwrap();
        let result = question_reply(&v, &answers, false).unwrap();
        assert_eq!(
            result["hookSpecificOutput"]["updatedInput"]["questions"],
            v["tool_input"]["questions"]
        );
        assert_eq!(
            result["hookSpecificOutput"]["updatedInput"]["answers"]["Which?"],
            "A"
        );
        assert_eq!(
            question_reply(&v, &answers, true).unwrap()["hookSpecificOutput"]["permissionDecision"],
            "deny"
        );
    }

    #[test]
    fn only_interactive_decisions_block_hooks() {
        assert!(!blocking(
            &json!({"hook_event_name":"PreToolUse","tool_name":"Read"})
        ));
        assert!(blocking(
            &json!({"hook_event_name":"PreToolUse","tool_name":"AskUserQuestion"})
        ));
        assert!(blocking(
            &json!({"hook_event_name":"PermissionRequest","tool_name":"Bash"})
        ));
        assert!(!blocking(&json!({"hook_event_name":"MessageDisplay"})));
    }

    #[tokio::test]
    async fn unchanged_record_is_not_rewritten() {
        use std::os::unix::fs::MetadataExt;
        let temp = tempfile::tempdir().unwrap();
        let sink = std::sync::Arc::new(std::sync::Mutex::new(Vec::new()));
        let mut bridge = observe::tests::bridge(temp.path(), sink).await;
        let path = temp.path().join(RECORD);
        bridge.save().unwrap();
        let first = std::fs::metadata(&path).unwrap().ino();
        for _ in 0..3 {
            bridge.save().unwrap();
        }
        assert_eq!(std::fs::metadata(&path).unwrap().ino(), first, "identical saves skip the atomic replace");
        bridge.record.transcript_offset += 1;
        bridge.save().unwrap();
        assert_ne!(std::fs::metadata(&path).unwrap().ino(), first, "a changed record is written");
        let saved: Record = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
        assert_eq!(saved.transcript_offset, bridge.record.transcript_offset);
    }

    #[tokio::test]
    async fn idle_and_exited_panes_poll_less_often() {
        let temp = tempfile::tempdir().unwrap();
        let sink = std::sync::Arc::new(std::sync::Mutex::new(Vec::new()));
        let mut bridge = observe::tests::bridge(temp.path(), sink).await;
        bridge.record.ready = true;
        bridge.last_activity = Instant::now() - ACTIVE_GRACE;
        assert_eq!(bridge.tick_interval(), TICK_IDLE);
        bridge.last_activity = Instant::now();
        assert_eq!(bridge.tick_interval(), TICK_ACTIVE, "recent activity keeps the active cadence");
        bridge.last_activity = Instant::now() - ACTIVE_GRACE;
        bridge.queue.push_back(("next".into(), vec![], vec![], None, None));
        assert_eq!(bridge.tick_interval(), TICK_ACTIVE, "queued input is delivered promptly");
        bridge.queue.clear();
        bridge.running = true;
        assert_eq!(bridge.tick_interval(), TICK_ACTIVE);
        bridge.running = false;
        bridge.record.ready = false;
        assert_eq!(bridge.tick_interval(), TICK_ACTIVE, "startup and other not-ready states stay active");
        bridge.exited = true;
        assert_eq!(bridge.tick_interval(), TICK_EXITED);
    }

    #[tokio::test]
    async fn idle_ticks_reuse_a_live_pane_answer() {
        let temp = tempfile::tempdir().unwrap();
        let dir = temp.path();
        let sink = std::sync::Arc::new(std::sync::Mutex::new(Vec::new()));
        let mut bridge = observe::tests::bridge(dir, sink).await;
        let log = dir.join("tmux-calls");
        let bin = dir.join("tmux");
        std::fs::write(&bin, format!("#!/bin/sh\nprintf '%s\\n' \"$*\" >> '{}'\nprintf '0 {}\\n'\n",
            log.display(), std::process::id())).unwrap();
        std::fs::set_permissions(&bin, std::fs::Permissions::from_mode(0o700)).unwrap();
        bridge.pane.bin = bin;
        let calls = || std::fs::read_to_string(&log).unwrap_or_default().lines().count();
        let expected = format!("0 {}", std::process::id());
        assert_eq!(bridge.pane_state(false).await.unwrap().trim(), expected);
        assert_eq!(bridge.pane_state(false).await.unwrap().trim(), expected);
        assert_eq!(calls(), 1, "an idle tick trusts the live pane pid");
        bridge.pane_state(true).await.unwrap();
        assert_eq!(calls(), 2, "an active tick always asks tmux");
        bridge.idle.pane.as_mut().unwrap().0 = Instant::now() - PANE_IDLE_RECHECK;
        bridge.pane_state(false).await.unwrap();
        assert_eq!(calls(), 3, "idle answers are re-checked periodically");
        bridge.idle.pane.as_mut().unwrap().1 = u32::MAX - 1;
        bridge.pane_state(false).await.unwrap();
        assert_eq!(calls(), 4, "a vanished pid is re-checked at once");
    }
}
