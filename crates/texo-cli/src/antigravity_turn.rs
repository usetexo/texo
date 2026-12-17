//! Antigravity (`agy acp`) returns `end_turn` while background tasks keep running, and
//! keeps `Run ask_question` in `in_progress` when pausing for user input. It also stops
//! forwarding `session/update` notifications across autonomous post-task wake-ups.
//! Track real background liveness from this session's local `transcript.jsonl` (never the
//! SQLite DB), with short ACP open-tool fallback when no transcript exists on disk.

use serde_json::Value;
use std::collections::{HashMap, HashSet, VecDeque};
use std::path::PathBuf;
use std::time::{Duration, Instant};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncSeekExt};

const ACP_FALLBACK_GRACE: Duration = Duration::from_millis(900);

pub(crate) struct AntigravityBackground {
    session: String,
    brain_root: Option<PathBuf>,
    path: Option<PathBuf>,
    offset: u64,
    transcript_seen: bool,
    pending_tasks: HashMap<String, Option<String>>,
    pending_subagents: HashSet<String>,
    daemon_tasks: HashSet<String>,
    pending_schedule_conditions: VecDeque<Option<String>>,
    pending_daemon_steps: HashSet<u64>,
    pending_daemon_commands: Vec<String>,
    pending_daemon_schedules: usize,
    recent_steps: Vec<Value>,
    loop_active: bool,
    waiting_for_user: bool,
    awaiting_end_turn: bool,
    turn_saw_transcript_growth: bool,
    turn_error_seen: bool,
    suppress_idle_background: bool,
    last_growth: Instant,
    questions: Vec<Value>,
    question_step: Option<u64>,
    acp_grace_until: Option<Instant>,
    pub announced: bool,
}

impl AntigravityBackground {
    /// Resolve the local Antigravity `transcript.jsonl` for `session` under
    /// `TEXO_ANTIGRAVITY_BRAIN_ROOT` (if set) or `$HOME/.gemini/antigravity-cli/brain`.
    pub fn from_env(session: &str) -> Self {
        let root = std::env::var_os("TEXO_ANTIGRAVITY_BRAIN_ROOT")
            .filter(|v| !v.is_empty())
            .map(PathBuf::from)
            .or_else(|| {
                std::env::var_os("HOME")
                    .filter(|v| !v.is_empty())
                    .map(|v| PathBuf::from(v).join(".gemini/antigravity-cli/brain"))
            });
        Self::with_root_opt(root, session)
    }

    pub(crate) fn with_root_opt(root: Option<PathBuf>, session: &str) -> Self {
        let path = root.as_ref().and_then(|dir| {
            valid_session_id(session)
                .then(|| dir.join(session).join(".system_generated/logs/transcript.jsonl"))
        });
        Self {
            session: session.to_owned(),
            brain_root: root,
            path,
            offset: 0,
            transcript_seen: false,
            pending_tasks: HashMap::new(),
            pending_subagents: HashSet::new(),
            daemon_tasks: HashSet::new(),
            pending_schedule_conditions: VecDeque::new(),
            pending_daemon_steps: HashSet::new(),
            pending_daemon_commands: Vec::new(),
            pending_daemon_schedules: 0,
            recent_steps: Vec::new(),
            loop_active: false,
            waiting_for_user: false,
            awaiting_end_turn: false,
            turn_saw_transcript_growth: false,
            turn_error_seen: false,
            suppress_idle_background: false,
            last_growth: Instant::now(),
            questions: Vec::new(),
            question_step: None,
            acp_grace_until: None,
            announced: false,
        }
    }

    pub fn brain_root(&self) -> Option<&std::path::Path> {
        self.brain_root.as_deref()
    }

    pub fn drain_steps(&mut self) -> Vec<Value> {
        std::mem::take(&mut self.recent_steps)
    }

    /// Reconstruct prior subagent records from the existing `transcript.jsonl` on reconnect.
    pub async fn replay_subagent_history(&self, tasks: &mut crate::agent_tasks::Tasks) {
        let Some(path) = &self.path else { return };
        let Ok(file) = tokio::fs::File::open(path).await else { return };
        let mut lines = tokio::io::BufReader::new(file).lines();
        while let Ok(Some(line)) = lines.next_line().await {
            let trimmed = line.trim();
            if trimmed.is_empty() {
                continue;
            }
            if !trimmed.contains("invoke_subagent")
                && !trimmed.contains("Created the following subagent:")
                && !trimmed.contains("send_message")
                && !trimmed.contains("manage_subagents")
                && !trimmed.contains("sender=")
            {
                continue;
            }
            if let Ok(step) = serde_json::from_str::<Value>(trimmed) {
                tasks.antigravity_transcript_step(&step);
            }
        }
    }

    #[cfg(test)]
    pub fn with_root(root: PathBuf, session: &str) -> Self {
        Self::with_root_opt(Some(root), session)
    }

    /// Skip historical entries already on disk when attaching to a newly spawned `agy acp`
    /// process so orphaned tasks from an earlier terminated process do not look active.
    pub async fn baseline(&mut self) {
        self.reset_stream_state();
        self.announced = false;
        self.acp_grace_until = None;
        let Some(path) = &self.path else { return };
        if let Ok(meta) = tokio::fs::metadata(path).await
            && meta.is_file()
        {
            self.transcript_seen = true;
            self.offset = meta.len();
        }
    }

    /// Clear previous background announcement state when a new foreground turn begins.
    pub fn on_turn_started(&mut self) {
        self.announced = false;
        self.acp_grace_until = None;
        self.waiting_for_user = false;
        self.awaiting_end_turn = false;
        self.turn_saw_transcript_growth = false;
        self.turn_error_seen = false;
        self.suppress_idle_background = false;
        self.last_growth = Instant::now();
        self.questions.clear();
        self.question_step = None;
    }

    pub async fn on_cancelled(&mut self) {
        self.baseline().await;
        self.suppress_idle_background = true;
    }

    pub fn transcript_seen(&self) -> bool {
        self.transcript_seen
    }

    pub fn is_waiting_for_user(&self) -> bool {
        self.waiting_for_user
    }

    pub fn saw_error_message(&self) -> bool {
        self.turn_error_seen
    }

    pub fn questions(&self) -> &[Value] { if self.waiting_for_user { &self.questions } else { &[] } }

    /// Autonomous wake-ups may never produce another ACP tool notification.
    /// Use the provider's session and step identity for that transcript-only call.
    pub fn question_request(&self) -> Option<Value> {
        if self.questions().is_empty() { return None; }
        let step = self.question_step?;
        let call = format!("antigravity-{}-step-{step}", self.session);
        Some(serde_json::json!({"source":"antigravity","request_id":call,
            "call_id":call,"name":"ask_question","transcript_step":step,"questions":self.questions()}))
    }

    /// Whether Antigravity still has running background tasks, an active autonomous
    /// continuation loop, or an unconfirmed ACP background tool within grace.
    pub fn is_live(&self) -> bool {
        if self.waiting_for_user {
            return false;
        }
        self.has_live_transcript()
            || self
                .acp_grace_until
                .is_some_and(|until| Instant::now() < until)
    }

    pub fn should_announce_idle_background(&self) -> bool {
        !self.suppress_idle_background && self.is_live()
    }

    pub fn drop_finished_subagents(&mut self, finished: &[String]) {
        for id in finished {
            self.pending_subagents.remove(id);
        }
    }

    fn has_pending_work(&self) -> bool {
        !self.pending_tasks.is_empty() || !self.pending_subagents.is_empty()
    }

    fn clear_pending_planner_hints(&mut self) {
        self.pending_schedule_conditions.clear();
        self.pending_daemon_steps.clear();
        self.pending_daemon_commands.clear();
        self.pending_daemon_schedules = 0;
    }

    fn has_live_transcript(&self) -> bool {
        if self.waiting_for_user {
            return false;
        }
        if self.has_pending_work() {
            return true;
        }
        // A pending command/permission can be silent for an arbitrary duration.
        // Elapsed time is not evidence that the provider finished the work.
        self.loop_active
    }

    /// Evaluate whether the completed turn transitions into background activity.
    pub async fn finish_turn(&mut self, event_kind: &str, open_tools: &[String]) -> bool {
        self.refresh().await;
        if event_kind != "turn_completed" {
            self.loop_active = false;
            self.waiting_for_user = false;
            self.awaiting_end_turn = false;
            self.clear_pending_planner_hints();
            self.questions.clear();
            self.question_step = None;
            if event_kind == "turn_cancelled" {
                self.pending_tasks.clear();
                self.pending_subagents.clear();
            }
            self.suppress_idle_background = true;
            self.announced = false;
            self.acp_grace_until = None;
            return false;
        }
        if self.waiting_for_user {
            self.loop_active = false;
            self.announced = false;
            self.acp_grace_until = None;
            return false;
        }
        if self.has_pending_work() {
            self.announced = true;
            self.acp_grace_until = None;
            self.suppress_idle_background = false;
            return true;
        }
        let was_loop_active = self.loop_active;
        self.loop_active = false;
        if open_tools.iter().any(|name| is_user_input_tool(name)) {
            self.announced = false;
            self.acp_grace_until = None;
            return false;
        }
        if open_tools.iter().any(|name| is_background_tool(name))
            && (!self.transcript_seen || !self.turn_saw_transcript_growth || was_loop_active)
        {
            self.announced = true;
            self.acp_grace_until = Some(Instant::now() + ACP_FALLBACK_GRACE);
            self.suppress_idle_background = false;
            return true;
        }
        self.announced = false;
        self.acp_grace_until = None;
        false
    }

    pub fn round_finished_unreturned(&self, quiet: Duration) -> bool {
        self.transcript_seen
            && self.awaiting_end_turn
            && !self.has_live_transcript()
            && self.last_growth.elapsed() >= quiet
    }

    /// Incrementally consume newly appended complete JSONL records from `transcript.jsonl`.
    pub async fn refresh(&mut self) {
        let Some(path) = self.path.clone() else {
            return;
        };
        let Ok(meta) = tokio::fs::metadata(&path).await else {
            return;
        };
        if meta.len() == self.offset {
            return;
        }
        let Ok(mut file) = tokio::fs::File::open(&path).await else {
            return;
        };
        let Ok(meta) = file.metadata().await else {
            return;
        };
        let len = meta.len();
        if len == self.offset {
            return;
        }
        if len < self.offset {
            self.reset_stream_state();
        }
        self.transcript_seen = true;
        if file.seek(std::io::SeekFrom::Start(self.offset)).await.is_err() {
            return;
        }
        let mut bytes = Vec::new();
        if file
            .take(len - self.offset)
            .read_to_end(&mut bytes)
            .await
            .is_err()
        {
            return;
        }
        let Some(last_nl) = bytes.iter().rposition(|b| *b == b'\n') else {
            return;
        };
        let consumed = &bytes[..=last_nl];
        self.offset += consumed.len() as u64;
        self.turn_saw_transcript_growth = true;
        self.last_growth = Instant::now();
        self.acp_grace_until = None;
        let text = String::from_utf8_lossy(consumed);
        for line in text.lines() {
            let trimmed = line.trim();
            if trimmed.is_empty() {
                continue;
            }
            if let Ok(step) = serde_json::from_str::<Value>(trimmed) {
                self.apply_step(&step);
                if self.recent_steps.len() < 256 {
                    self.recent_steps.push(step);
                }
            }
        }
    }

    fn reset_stream_state(&mut self) {
        self.offset = 0;
        self.pending_tasks.clear();
        self.pending_subagents.clear();
        self.daemon_tasks.clear();
        self.clear_pending_planner_hints();
        self.loop_active = false;
        self.waiting_for_user = false;
        self.awaiting_end_turn = false;
        self.turn_saw_transcript_growth = false;
        self.turn_error_seen = false;
        self.suppress_idle_background = false;
        self.last_growth = Instant::now();
        self.questions.clear();
        self.question_step = None;
    }

    fn apply_step(&mut self, step: &Value) {
        let step_type = step["type"].as_str().unwrap_or("");
        let status = step["status"].as_str().unwrap_or("");
        let content = step["content"].as_str().unwrap_or("");
        self.awaiting_end_turn = false;

        match step_type {
            "USER_INPUT" => {
                self.loop_active = true;
                self.waiting_for_user = false;
                self.clear_pending_planner_hints();
            }
            "CHECKPOINT" => {
                self.loop_active = true;
                self.waiting_for_user = false;
            }
            "SYSTEM_MESSAGE" => {
                self.loop_active = true;
                self.suppress_idle_background = false;
                // A concurrent task waking the planner does not answer a question.
                if let Some(sender) = extract_token_after(content, "sender=") {
                    self.pending_tasks.remove(sender);
                    self.pending_subagents.remove(sender);
                    self.daemon_tasks.remove(sender);
                    self.pending_tasks.retain(|_, cond| {
                        !cond
                            .as_deref()
                            .is_some_and(|c| c == "any" || c == sender)
                    });
                }
            }
            "ERROR_MESSAGE" => {
                self.loop_active = false;
                self.waiting_for_user = false;
                self.turn_error_seen = true;
                self.clear_pending_planner_hints();
            }
            "PLANNER_RESPONSE" => self.apply_planner_response(step),
            "GENERIC" => self.apply_generic(step["step_index"].as_u64(), status, content),
            _ => {}
        }
    }

    fn apply_planner_response(&mut self, step: &Value) {
        self.clear_pending_planner_hints();
        self.questions.clear();
        self.question_step = None;
        let Some(tool_calls) = step["tool_calls"].as_array() else {
            self.loop_active = false;
            self.waiting_for_user = false;
            self.awaiting_end_turn = !step["content"].as_str().unwrap_or("").trim().is_empty();
            return;
        };
        if tool_calls.is_empty() {
            self.loop_active = false;
            self.waiting_for_user = false;
            self.awaiting_end_turn = !step["content"].as_str().unwrap_or("").trim().is_empty();
            return;
        }
        let asks_user = tool_calls
            .iter()
            .any(|tc| tc["name"].as_str() == Some("ask_question"));
        if asks_user {
            self.loop_active = false;
            self.waiting_for_user = true;
            self.question_step = step["step_index"].as_u64();
            self.questions = tool_calls.iter()
                .filter(|tc| tc["name"] == "ask_question")
                .flat_map(|tc| normalize_questions(&tc["args"]["questions"]))
                .collect();
        } else {
            self.loop_active = true;
            self.waiting_for_user = false;
        }
        let planner_step = step["step_index"].as_u64();
        for (idx, tc) in tool_calls.iter().enumerate() {
            match tc["name"].as_str().unwrap_or("") {
                "run_command" if is_true_arg(&tc["args"]["IsDaemon"]) => {
                    if let Some(pidx) = planner_step {
                        self.pending_daemon_steps.insert(pidx + 1 + idx as u64);
                    }
                    if let Some(cmd) = unquote_arg(&tc["args"]["CommandLine"]).filter(|s| !s.is_empty()) {
                        self.pending_daemon_commands.push(cmd);
                    }
                }
                "schedule" => {
                    if is_true_arg(&tc["args"]["IsDaemon"]) {
                        if let Some(pidx) = planner_step {
                            self.pending_daemon_steps.insert(pidx + 1 + idx as u64);
                        }
                        self.pending_daemon_schedules += 1;
                    } else {
                        let cond = unquote_arg(&tc["args"]["TimerCondition"])
                            .filter(|c| !c.is_empty() && c != "never");
                        self.pending_schedule_conditions.push_back(cond);
                    }
                }
                "manage_subagents" => {
                    let action = unquote_arg(&tc["args"]["Action"]).unwrap_or_default();
                    if action == "kill_all" {
                        self.pending_subagents.clear();
                    } else if action == "kill" {
                        for cid in parse_string_list_arg(&tc["args"]["ConversationIds"]) {
                            self.pending_subagents.remove(&cid);
                        }
                    }
                }
                _ => {}
            }
        }
    }

    fn take_daemon_match(&mut self, step_index: Option<u64>, task_id: &str, content: &str) -> bool {
        let step_hit = step_index.is_some_and(|idx| self.pending_daemon_steps.remove(&idx))
            || extract_task_number(task_id).is_some_and(|idx| self.pending_daemon_steps.remove(&idx));
        if step_hit {
            if let Some(desc) = extract_task_description(content)
                && let Some(pos) = self
                    .pending_daemon_commands
                    .iter()
                    .position(|cmd| desc == cmd || desc.starts_with(cmd.as_str()) || cmd.starts_with(desc))
            {
                self.pending_daemon_commands.remove(pos);
            } else if self.pending_daemon_schedules > 0
                && (content.contains("Task Description: Cron:") || content.contains("Task Description: Timer:"))
            {
                self.pending_daemon_schedules -= 1;
            }
            return true;
        }
        if !self.pending_daemon_steps.is_empty() && step_index.is_some() {
            return false;
        }
        if let Some(desc) = extract_task_description(content)
            && let Some(pos) = self
                .pending_daemon_commands
                .iter()
                .position(|cmd| desc == cmd || desc.starts_with(cmd.as_str()) || cmd.starts_with(desc))
        {
            self.pending_daemon_commands.remove(pos);
            return true;
        }
        if self.pending_daemon_schedules > 0
            && (content.contains("Task Description: Cron:") || content.contains("Task Description: Timer:"))
        {
            self.pending_daemon_schedules -= 1;
            return true;
        }
        false
    }

    fn apply_generic(&mut self, step_index: Option<u64>, status: &str, content: &str) {
        // Tool results can arrive concurrently with ask_question. Only a new
        // provider input/planner response retires that question.
        let waiting_for_user = self.waiting_for_user;
        match status {
            "RUNNING" => {
                self.loop_active = true;
                self.waiting_for_user = false;
                if let Some(task_id) = extract_token_after(
                    content,
                    "Tool is running as a background task with task id:",
                ) {
                    if self.daemon_tasks.contains(task_id)
                        || self.take_daemon_match(step_index, task_id, content)
                    {
                        self.daemon_tasks.insert(task_id.to_string());
                    } else {
                        let cond = if content.contains("Task Description: Timer:") {
                            self.pending_schedule_conditions.pop_front().flatten()
                        } else {
                            None
                        };
                        self.pending_tasks.insert(task_id.to_string(), cond);
                        self.suppress_idle_background = false;
                    }
                }
            }
            "ERROR" => {
                // A failed tool still wakes the planner; ERROR_MESSAGE is the
                // terminal provider failure, not an individual tool result.
                self.loop_active = true;
                self.waiting_for_user = false;
            }
            "DONE" => {
                self.loop_active = true;
                self.waiting_for_user = false;
                if content.contains("Created the following subagent:")
                    && let Some(cid) =
                        crate::agent_tasks::extract_subagent_conversation_id(&Value::String(content.to_owned()))
                {
                    self.pending_subagents.insert(cid);
                    self.suppress_idle_background = false;
                } else {
                    self.reconcile_manage_subagents(content);
                }
                self.reconcile_manage_task(content);
            }
            _ => {}
        }
        if waiting_for_user { self.waiting_for_user = true; }
    }

    fn reconcile_manage_task(&mut self, content: &str) {
        if content
            .lines()
            .any(|line| line.trim() == "No background tasks are currently running.")
        {
            self.pending_tasks.clear();
            return;
        }
        for line in content.lines() {
            let trimmed = line.trim();
            if let Some(rest) = trimmed.strip_prefix("Task \"")
                && let Some(id) = rest.strip_suffix("\" cancelled.")
            {
                self.pending_tasks.remove(id);
                self.daemon_tasks.remove(id);
            }
        }
        let mut lines = content.lines().peekable();
        while let Some(line) = lines.next() {
            let trimmed = line.trim();
            if let Some(task_id) = trimmed.strip_prefix("Task: ") {
                if let Some(next_line) = lines.peek()
                    && let Some(status) = next_line.trim().strip_prefix("Status: ")
                    && status.trim() != "RUNNING"
                {
                    let id = task_id.trim();
                    self.pending_tasks.remove(id);
                    self.daemon_tasks.remove(id);
                }
            } else if trimmed.starts_with('[')
                && trimmed.contains("\"taskId\"")
                && let Ok(items) = serde_json::from_str::<Vec<Value>>(trimmed)
            {
                let mut active = Vec::new();
                for item in &items {
                    let Some(id) = item["taskId"].as_str() else { continue };
                    if item["isDaemon"].as_bool() == Some(true) {
                        self.daemon_tasks.insert(id.to_owned());
                    } else {
                        active.push(id);
                    }
                }
                self.pending_tasks
                    .retain(|id, _| active.contains(&id.as_str()));
            }
        }
    }

    fn reconcile_manage_subagents(&mut self, content: &str) {
        if !content.contains("conversationId") {
            return;
        }
        let Some(start) = content.find('[') else { return };
        let Some(end) = content.rfind(']') else { return };
        if end <= start {
            return;
        }
        let Ok(items) = serde_json::from_str::<Vec<Value>>(&content[start..=end]) else {
            return;
        };
        for item in items {
            let Some(cid) = item["conversationId"].as_str().map(str::trim).filter(|s| !s.is_empty()) else {
                continue;
            };
            let state = item["state"].as_str().unwrap_or("").trim().to_ascii_lowercase();
            if matches!(
                state.as_str(),
                "waiting" | "idle" | "completed" | "done" | "failed" | "error" | "killed" | "stopped"
            ) {
                self.pending_subagents.remove(cid);
            }
        }
    }
}

/// ACP versions omit rawInput for ask_question; the session-local transcript
/// retains its structured arguments. Both shapes use the same panel contract.
pub(crate) fn normalize_questions(value: &Value) -> Vec<Value> {
    if value.is_object() { return normalize_questions(&value["questions"]); }
    let parsed = if value.is_array() { Some(value.clone()) }
        else { unquote_arg(value).and_then(|s| serde_json::from_str::<Value>(&s).ok()) };
    if let Some(value) = parsed.as_ref().filter(|v| v.is_object()) { return normalize_questions(value); }
    parsed.as_ref().and_then(Value::as_array).into_iter().flatten().enumerate()
        .filter_map(|(index, q)| {
            let question = q["question"].as_str()?.trim();
            if question.is_empty() { return None; }
            let options: Vec<Value> = q["options"].as_array().into_iter().flatten()
                .filter_map(|o| {
                    let label = o.as_str().or_else(|| o["label"].as_str())?.trim();
                    (!label.is_empty()).then(|| serde_json::json!({"label":label,"description":o["description"].as_str().unwrap_or("")}))
                }).collect();
            Some(serde_json::json!({"id":format!("q{index}"),"header":q["header"].as_str().unwrap_or("Question"),
                "question":question,"options":options,"multi_select":q["is_multi_select"] == true || q["multi_select"] == true}))
        }).collect()
}

pub(crate) async fn restore_question(dir: &std::path::Path) -> Option<Value> {
    use tokio::io::AsyncBufReadExt;
    let mut lines = tokio::io::BufReader::new(tokio::fs::File::open(dir.join("events.jsonl")).await.ok()?).lines();
    let mut pending = None;
    while let Ok(Some(line)) = lines.next_line().await {
        let Ok(event) = serde_json::from_str::<Value>(&line) else { return None };
        match event["type"].as_str().unwrap_or("") {
            "user_input_required" if event["source"] == "antigravity" => pending = Some(event),
            "user_message" | "turn_started" | "turn_cancelled" | "turn_failed" => pending = None,
            "user_input_resolved" if pending.as_ref().is_some_and(|q: &Value| q["request_id"] == event["request_id"]) => pending = None,
            _ => {}
        }
    }
    if let Some(q) = &mut pending { q.as_object_mut()?.remove("seq"); q.as_object_mut()?.remove("timestamp_ms"); q.as_object_mut()?.remove("type"); }
    pending
}

pub(crate) fn answer_text(question: &Value, command: &Value) -> Option<String> {
    if command["cancel"] == true {
        return Some("用户跳过了上述问题，没有选择任何选项；不要替用户作出这个决定。".into());
    }
    let questions = question["questions"].as_array()?;
    let answers = command["answers"].as_object()?;
    let mut parts = Vec::new();
    for q in questions {
        let answer = answers.get(q["id"].as_str()?)?.as_str()?.trim();
        if answer.is_empty() { return None; }
        parts.push(if questions.len() == 1 { answer.to_owned() }
            else { format!("{}\n回答：{}", q["question"].as_str()?, answer) });
    }
    (!parts.is_empty()).then(|| parts.join("\n\n"))
}

fn valid_session_id(session: &str) -> bool {
    texo_proto::model::valid_agent_id(session) && !session.contains("..")
}

fn is_background_tool(name: &str) -> bool {
    matches!(
        name,
        "execute" | "run_command" | "Run schedule" | "schedule" | "Run invoke_subagent" | "invoke_subagent"
    )
}

pub(crate) fn is_user_input_tool(name: &str) -> bool {
    matches!(name, "Run ask_question" | "ask_question")
}

fn extract_token_after<'a>(text: &'a str, marker: &str) -> Option<&'a str> {
    let start = text.find(marker)? + marker.len();
    text[start..].split_whitespace().next()
}

fn unquote_arg(value: &Value) -> Option<String> {
    if let Some(b) = value.as_bool() {
        return Some(b.to_string());
    }
    let raw = value.as_str()?.trim();
    if raw.starts_with('"') && raw.ends_with('"') && raw.len() >= 2 {
        serde_json::from_str::<String>(raw)
            .ok()
            .or_else(|| Some(raw[1..raw.len() - 1].to_string()))
    } else {
        Some(raw.to_string())
    }
}

fn is_true_arg(value: &Value) -> bool {
    unquote_arg(value).is_some_and(|s| s.eq_ignore_ascii_case("true"))
}

fn extract_task_number(task_id: &str) -> Option<u64> {
    task_id.rsplit_once("/task-")?.1.parse::<u64>().ok()
}

fn extract_task_description(content: &str) -> Option<&str> {
    let start = content.find("Task Description: ")? + "Task Description: ".len();
    let rest = &content[start..];
    let end = ["\nTask logs are available at:", "\nLog output:"]
        .iter()
        .filter_map(|marker| rest.find(marker))
        .min()
        .unwrap_or(rest.len());
    let desc = rest[..end].trim();
    (!desc.is_empty()).then_some(desc)
}

fn parse_string_list_arg(value: &Value) -> Vec<String> {
    if let Some(arr) = value.as_array() {
        return arr
            .iter()
            .filter_map(unquote_arg)
            .filter(|s| !s.is_empty())
            .collect();
    }
    if let Some(s) = unquote_arg(value)
        && s.starts_with('[')
        && let Ok(arr) = serde_json::from_str::<Vec<Value>>(&s)
    {
        return arr
            .iter()
            .filter_map(unquote_arg)
            .filter(|item| !item.is_empty())
            .collect();
    }
    Vec::new()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use std::io::Write;

    #[test]
    fn questions_preserve_options_multiselect_and_free_text_without_inventing_choices() {
        let source = json!([{"question":"选游戏？","options":["推荐 A",{"label":"B","description":"说明"}],"is_multi_select":true},
            {"question":"补充要求？","options":[]}]);
        for input in [source.clone(), json!(source.to_string()), json!({"questions":source.to_string()})] {
            let questions = normalize_questions(&input);
            assert_eq!(questions.len(), 2);
            assert_eq!(questions[0]["options"][1]["label"], "B");
            assert_eq!(questions[0]["multi_select"], true);
            assert_eq!(questions[1]["options"], json!([]));
            let q = json!({"questions":questions});
            let text = answer_text(&q, &json!({"answers":{"q0":"A, B","q1":"用中文"}})).unwrap();
            assert!(text.contains("A, B") && text.contains("用中文"));
            assert!(answer_text(&q, &json!({"answers":{"q0":"B"}})).is_none());
            assert!(answer_text(&q, &json!({"cancel":true})).unwrap().contains("没有选择任何选项"));
        }
        assert!(normalize_questions(&json!("not JSON")).is_empty());
    }

    #[tokio::test]
    async fn unanswered_question_restores_with_original_id_but_answered_one_does_not() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("events.jsonl");
        append_step(&path, json!({"type":"user_input_required","source":"antigravity","request_id":"original","questions":[{"id":"q0","question":"选哪项？"}]}));
        assert_eq!(restore_question(dir.path()).await.unwrap()["request_id"], "original");
        append_step(&path, json!({"type":"session_started"}));
        assert_eq!(restore_question(dir.path()).await.unwrap()["request_id"], "original");
        append_step(&path, json!({"type":"user_input_resolved","request_id":"original"}));
        assert!(restore_question(dir.path()).await.is_none());
    }

    fn transcript_path(root: &std::path::Path, session: &str) -> PathBuf {
        let dir = root.join(session).join(".system_generated/logs");
        std::fs::create_dir_all(&dir).unwrap();
        dir.join("transcript.jsonl")
    }

    fn append_step(path: &std::path::Path, step: Value) {
        let mut f = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(path)
            .unwrap();
        writeln!(f, "{}", serde_json::to_string(&step).unwrap()).unwrap();
    }

    #[tokio::test]
    async fn stays_live_across_task_wakeup_and_autonomous_followup_steps() {
        let dir = tempfile::tempdir().unwrap();
        let session = "sess-01";
        let path = transcript_path(dir.path(), session);
        append_step(&path, json!({"type":"USER_INPUT","status":"DONE"}));
        append_step(&path, json!({"type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[{"name":"run_command","args":{}}]}));
        append_step(&path, json!({"type":"GENERIC","status":"RUNNING","content":"Tool is running as a background task with task id: sess-01/task-2\nLog: x"}));
        append_step(&path, json!({"type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[]}));

        let mut bg = AntigravityBackground::with_root(dir.path().to_path_buf(), session);
        assert!(
            bg.finish_turn("turn_completed", &["execute".into()]).await,
            "pending GENERIC RUNNING task makes turn_completed report background=true"
        );
        assert!(bg.announced);
        assert!(bg.is_live());

        // Background task completes; autonomous wake-up runs intermediate tool before finishing.
        append_step(&path, json!({"type":"SYSTEM_MESSAGE","status":"DONE","content":"[Message] sender=sess-01/task-2 finished"}));
        bg.refresh().await;
        assert!(bg.is_live(), "must stay live immediately after SYSTEM_MESSAGE");

        append_step(&path, json!({"type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[{"name":"read_file"}]}));
        append_step(&path, json!({"type":"GENERIC","status":"DONE","content":"read ok"}));
        bg.refresh().await;
        assert!(bg.is_live(), "must stay live across intermediate foreground tool steps");

        append_step(&path, json!({"type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[]}));
        bg.refresh().await;
        assert!(!bg.is_live(), "clears only once final empty PLANNER_RESPONSE arrives");
    }

    #[tokio::test]
    async fn a_finished_round_counts_as_unreturned_only_while_it_stays_quiet() {
        let dir = tempfile::tempdir().unwrap();
        let session = "sess-stall";
        let path = transcript_path(dir.path(), session);
        append_step(&path, json!({"type":"USER_INPUT","status":"DONE"}));
        let mut bg = AntigravityBackground::with_root(dir.path().to_path_buf(), session);
        bg.baseline().await;
        assert!(!bg.round_finished_unreturned(Duration::ZERO), "还没写出收尾就不能算卡住");

        append_step(&path, json!({"type":"PLANNER_RESPONSE","status":"DONE","content":"done"}));
        bg.refresh().await;
        assert!(bg.round_finished_unreturned(Duration::ZERO));
        assert!(
            !bg.round_finished_unreturned(Duration::from_secs(3600)),
            "刚写完的还不算静"
        );

        append_step(&path, json!({"type":"PLANNER_RESPONSE","status":"DONE","content":"","tool_calls":[{"name":"run_command","args":{}}]}));
        bg.refresh().await;
        assert!(!bg.round_finished_unreturned(Duration::ZERO));

        append_step(&path, json!({"type":"PLANNER_RESPONSE","status":"DONE","content":"done","tool_calls":[]}));
        bg.refresh().await;
        assert!(bg.round_finished_unreturned(Duration::ZERO));
    }

    #[tokio::test]
    async fn ask_question_is_never_marked_background() {
        let dir = tempfile::tempdir().unwrap();
        let session = "sess-ask";
        let path = transcript_path(dir.path(), session);
        append_step(&path, json!({"type":"USER_INPUT","status":"DONE"}));
        append_step(&path, json!({"type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[{"name":"ask_question"}]}));

        let mut bg = AntigravityBackground::with_root(dir.path().to_path_buf(), session);
        assert!(
            !bg.finish_turn("turn_completed", &["Run ask_question".into()])
                .await
        );
        assert!(!bg.announced);
        assert!(!bg.is_live());
    }

    #[tokio::test]
    async fn autonomous_question_uses_provider_identity_and_is_retired_by_next_prompt() {
        let dir = tempfile::tempdir().unwrap();
        let path = transcript_path(dir.path(), "sess-wake");
        let ask = json!({"step_index":42,"type":"PLANNER_RESPONSE","status":"DONE",
            "tool_calls":[{"name":"ask_question","args":{"questions":[{"question":"Continue?","options":["yes","no"]}]}}]});
        append_step(&path, ask.clone());
        let mut bg = AntigravityBackground::with_root(dir.path().to_owned(), "sess-wake");
        bg.refresh().await;
        let question = bg.question_request().unwrap();
        assert_eq!(question["request_id"], "antigravity-sess-wake-step-42");
        assert!(!bg.is_live());
        bg.refresh().await;
        assert_eq!(bg.question_request(), Some(question.clone()));
        append_step(&path, json!({"type":"SYSTEM_MESSAGE","content":"sender=other-task finished"}));
        append_step(&path, json!({"type":"GENERIC","status":"DONE","content":"concurrent tool result"}));
        bg.refresh().await;
        assert_eq!(bg.question_request(), Some(question.clone()));
        bg.on_turn_started();
        assert!(bg.question_request().is_none());
        append_step(&path, json!({"step_index":43,"type":"USER_INPUT"}));
        let mut next = ask;
        next["step_index"] = json!(44);
        append_step(&path, next);
        bg.refresh().await;
        assert_ne!(bg.question_request().unwrap()["request_id"], question["request_id"]);
        append_step(&path, json!({"type":"PLANNER_RESPONSE","tool_calls":[]}));
        bg.refresh().await;
        assert!(bg.question_request().is_none());
    }

    #[tokio::test]
    async fn schedule_timer_condition_and_manage_task_reconcile_pending_tasks() {
        let dir = tempfile::tempdir().unwrap();
        let session = "sess-sched";
        let path = transcript_path(dir.path(), session);
        append_step(&path, json!({"type":"USER_INPUT","status":"DONE"}));
        append_step(&path, json!({
            "type":"PLANNER_RESPONSE","status":"DONE",
            "tool_calls":[
                {"name":"run_command","args":{}},
                {"name":"schedule","args":{"TimerCondition":"\"sess-sched/task-2\""}}
            ]
        }));
        append_step(&path, json!({"type":"GENERIC","status":"RUNNING","content":"Tool is running as a background task with task id: sess-sched/task-2\nCommand running"}));
        append_step(&path, json!({"type":"GENERIC","status":"RUNNING","content":"Tool is running as a background task with task id: sess-sched/task-3\nTask Description: Timer: 3m"}));
        append_step(&path, json!({"type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[]}));

        let mut bg = AntigravityBackground::with_root(dir.path().to_path_buf(), session);
        assert!(bg.finish_turn("turn_completed", &[]).await);
        assert_eq!(bg.pending_tasks.len(), 2);

        // When task-2 finishes, timer-3 watching task-2 clears automatically.
        append_step(&path, json!({"type":"SYSTEM_MESSAGE","status":"DONE","content":"sender=sess-sched/task-2 done"}));
        append_step(&path, json!({"type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[]}));
        bg.refresh().await;
        assert!(bg.pending_tasks.is_empty());
        assert!(!bg.is_live());

        // Test explicit manage_task kill and non-RUNNING status removal.
        append_step(&path, json!({"type":"GENERIC","status":"RUNNING","content":"Tool is running as a background task with task id: sess-sched/task-8"}));
        append_step(&path, json!({"type":"GENERIC","status":"RUNNING","content":"Tool is running as a background task with task id: sess-sched/task-9"}));
        bg.refresh().await;
        assert_eq!(bg.pending_tasks.len(), 2);
        append_step(&path, json!({"type":"GENERIC","status":"DONE","content":"Task \"sess-sched/task-8\" cancelled."}));
        append_step(&path, json!({"type":"GENERIC","status":"DONE","content":"Task: sess-sched/task-9\nStatus: DONE\nLog: x"}));
        append_step(&path, json!({"type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[]}));
        bg.refresh().await;
        assert!(!bg.is_live());
    }

    #[tokio::test]
    async fn baseline_ignores_orphaned_tasks_from_dead_prior_process() {
        let dir = tempfile::tempdir().unwrap();
        let session = "sess-old";
        let path = transcript_path(dir.path(), session);
        append_step(&path, json!({"type":"GENERIC","status":"RUNNING","content":"Tool is running as a background task with task id: sess-old/task-1"}));

        let mut bg = AntigravityBackground::with_root(dir.path().to_path_buf(), session);
        bg.baseline().await;
        assert!(!bg.finish_turn("turn_completed", &[]).await);
    }

    #[tokio::test]
    async fn a_pending_bypass_command_stays_live_until_a_provider_terminal_event() {
        let dir = tempfile::tempdir().unwrap();
        let session = "sess-bypass";
        let path = transcript_path(dir.path(), session);
        append_step(&path, json!({"type":"USER_INPUT","status":"DONE"}));
        append_step(&path, json!({
            "type":"PLANNER_RESPONSE","status":"DONE",
            "tool_calls":[{"name":"run_command","args":{"BypassSandbox":"true"}}]
        }));

        let mut bg = AntigravityBackground::with_root(dir.path().to_path_buf(), session);
        bg.refresh().await;
        assert!(bg.has_live_transcript());
        assert!(bg.is_live());
        append_step(&path, json!({"type":"GENERIC","status":"ERROR","content":"command failed"}));
        bg.refresh().await;
        assert!(bg.is_live(), "the planner still needs to handle a tool error");
        append_step(&path, json!({"type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[]}));
        bg.refresh().await;
        assert!(!bg.is_live());
    }

    #[tokio::test]
    async fn replayed_unclosed_ask_question_does_not_mask_running_background_command() {
        let dir = tempfile::tempdir().unwrap();
        let session = "sess-replay-ask";
        let path = transcript_path(dir.path(), session);
        append_step(&path, json!({"type":"USER_INPUT","status":"DONE"}));
        append_step(&path, json!({"type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[{"name":"run_command"}]}));
        append_step(&path, json!({"type":"GENERIC","status":"RUNNING","content":"Tool is running as a background task with task id: sess-replay-ask/task-7\nRunning"}));
        append_step(&path, json!({"type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[]}));

        let mut bg = AntigravityBackground::with_root(dir.path().to_path_buf(), session);
        assert!(
            bg.finish_turn(
                "turn_completed",
                &["Run ask_question".into(), "execute".into()]
            )
            .await,
            "an active background task in transcript.jsonl must stay live even if an answered earlier ask_question remained unclosed on ACP"
        );
        assert!(bg.announced);
        assert!(bg.is_live());
    }

    #[tokio::test]
    async fn running_background_task_prevents_stalled_round_cancel() {
        let dir = tempfile::tempdir().unwrap();
        let session = "sess-live-bg";
        let path = transcript_path(dir.path(), session);
        append_step(&path, json!({"type":"USER_INPUT","status":"DONE"}));
        append_step(&path, json!({"type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[{"name":"run_command"}]}));
        append_step(&path, json!({"type":"GENERIC","status":"RUNNING","content":"Tool is running as a background task with task id: sess-live-bg/task-1\nRunning"}));
        append_step(&path, json!({"type":"PLANNER_RESPONSE","status":"DONE","content":"Waiting for background task","tool_calls":[]}));

        let mut bg = AntigravityBackground::with_root(dir.path().to_path_buf(), session);
        bg.refresh().await;
        assert!(bg.has_live_transcript());
        assert!(
            !bg.round_finished_unreturned(Duration::ZERO),
            "agy acp 1.5.15+ keeps session/prompt open while background tasks run; never trigger session/cancel"
        );
    }

    #[tokio::test]
    async fn daemon_commands_and_crons_never_trigger_background_while_concurrent_non_daemon_does() {
        let dir = tempfile::tempdir().unwrap();
        let session = "sess-daemon";
        let path = transcript_path(dir.path(), session);

        // 1. Single IsDaemon=true command with step_index.
        append_step(&path, json!({"step_index":1,"type":"USER_INPUT","status":"DONE"}));
        append_step(&path, json!({
            "step_index":2,"type":"PLANNER_RESPONSE","status":"DONE",
            "tool_calls":[{"name":"run_command","args":{"CommandLine":"\"npm run preview -- --port 4321\"","IsDaemon":"true"}}]
        }));
        append_step(&path, json!({
            "step_index":3,"type":"GENERIC","status":"RUNNING",
            "content":format!("Tool is running as a background task with task id: {session}/task-3\nTask Description: npm run preview -- --port 4321\nTask logs are available at: file:///tmp/x.log")
        }));
        append_step(&path, json!({"step_index":4,"type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[]}));

        let mut bg = AntigravityBackground::with_root(dir.path().to_path_buf(), session);
        assert!(!bg.finish_turn("turn_completed", &[]).await);
        assert!(!bg.announced);
        assert!(!bg.is_live());
        assert!(bg.daemon_tasks.contains(&format!("{session}/task-3")));

        // 2. Mixed parallel daemon + non-daemon commands in one PLANNER_RESPONSE.
        bg.on_turn_started();
        append_step(&path, json!({"step_index":5,"type":"USER_INPUT","status":"DONE"}));
        append_step(&path, json!({
            "step_index":6,"type":"PLANNER_RESPONSE","status":"DONE",
            "tool_calls":[
                {"name":"run_command","args":{"CommandLine":"\"python preview_backend.py\"","IsDaemon":"true"}},
                {"name":"run_command","args":{"CommandLine":"\"./build.sh test\""}}
            ]
        }));
        append_step(&path, json!({
            "step_index":7,"type":"GENERIC","status":"RUNNING",
            "content":format!("Tool is running as a background task with task id: {session}/task-7\nTask Description: python preview_backend.py")
        }));
        append_step(&path, json!({
            "step_index":8,"type":"GENERIC","status":"RUNNING",
            "content":format!("Tool is running as a background task with task id: {session}/task-8\nTask Description: ./build.sh test")
        }));
        append_step(&path, json!({"step_index":9,"type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[]}));

        assert!(bg.finish_turn("turn_completed", &[]).await);
        assert!(bg.pending_tasks.contains_key(&format!("{session}/task-8")));
        assert!(!bg.pending_tasks.contains_key(&format!("{session}/task-7")));

        // Clearing task-8 leaves only daemons, so background clears.
        append_step(&path, json!({"step_index":10,"type":"SYSTEM_MESSAGE","status":"DONE","content":format!("sender={session}/task-8 done")}));
        append_step(&path, json!({"step_index":11,"type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[]}));
        bg.refresh().await;
        assert!(!bg.is_live());

        // 3. Fallback matching without step_index (CommandLine & schedule IsDaemon) + manage_task list isDaemon=true.
        bg.on_turn_started();
        append_step(&path, json!({
            "type":"PLANNER_RESPONSE","status":"DONE",
            "tool_calls":[
                {"name":"run_command","args":{"CommandLine":"\"mongod --port 29486\"","IsDaemon":true}},
                {"name":"schedule","args":{"CronExpression":"\"*/5 * * * *\"","IsDaemon":true,"Prompt":"\"poll\""}}
            ]
        }));
        append_step(&path, json!({
            "type":"GENERIC","status":"RUNNING",
            "content":format!("Tool is running as a background task with task id: {session}/task-90\nTask Description: mongod --port 29486\nLog output:")
        }));
        append_step(&path, json!({
            "type":"GENERIC","status":"RUNNING",
            "content":format!("Tool is running as a background task with task id: {session}/task-91\nTask Description: Cron: */5 * * * *")
        }));
        append_step(&path, json!({
            "type":"GENERIC","status":"DONE",
            "content":format!("You have 2 background task(s) currently running:\n[{{\"taskId\":\"{session}/task-90\",\"isDaemon\":true}},{{\"taskId\":\"{session}/task-91\",\"isDaemon\":true}}]")
        }));
        append_step(&path, json!({"type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[]}));

        assert!(!bg.finish_turn("turn_completed", &[]).await);
        assert!(!bg.is_live());
    }

    #[tokio::test]
    async fn turn_failed_and_cancelled_consume_transcript_and_suppress_idle_background() {
        let dir = tempfile::tempdir().unwrap();
        let session = "sess-failed";
        let path = transcript_path(dir.path(), session);
        append_step(&path, json!({"type":"USER_INPUT","status":"DONE"}));
        append_step(&path, json!({"type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[{"name":"read_file"}]}));
        append_step(&path, json!({"type":"GENERIC","status":"DONE","content":"ok"}));

        let mut bg = AntigravityBackground::with_root(dir.path().to_path_buf(), session);
        assert!(!bg.finish_turn("turn_failed", &[]).await);
        assert!(!bg.announced);
        assert!(!bg.is_live());
        assert!(!bg.should_announce_idle_background());

        // Even if a trailing USER_INPUT arrives without an active turn, do not re-arm idle background.
        append_step(&path, json!({"type":"USER_INPUT","status":"DONE"}));
        bg.refresh().await;
        assert!(!bg.should_announce_idle_background());

        // Same for turn_cancelled: also clears any pending_tasks from that cancelled turn.
        bg.on_turn_started();
        append_step(&path, json!({"type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[{"name":"run_command"}]}));
        append_step(&path, json!({"type":"GENERIC","status":"RUNNING","content":format!("Tool is running as a background task with task id: {session}/task-4")}));
        assert!(!bg.finish_turn("turn_cancelled", &["execute".into()]).await);
        assert!(!bg.is_live());
        assert!(!bg.should_announce_idle_background());
        assert!(bg.pending_tasks.is_empty());
    }

    #[tokio::test]
    async fn aborted_turn_completed_without_pending_tasks_clears_loop_active() {
        let dir = tempfile::tempdir().unwrap();
        let session = "sess-404";
        let path = transcript_path(dir.path(), session);
        append_step(&path, json!({"type":"USER_INPUT","status":"DONE"}));
        append_step(&path, json!({"type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[{"name":"edit_file"}]}));
        append_step(&path, json!({"type":"GENERIC","status":"DONE","content":"edited"}));

        let mut bg = AntigravityBackground::with_root(dir.path().to_path_buf(), session);
        assert!(!bg.finish_turn("turn_completed", &[]).await);
        assert!(!bg.announced);
        assert!(!bg.is_live());
        assert!(!bg.should_announce_idle_background());
    }

    #[tokio::test]
    async fn manage_subagents_reconciles_subagents_without_clobbering_from_manage_task() {
        let dir = tempfile::tempdir().unwrap();
        let session = "sess-sub";
        let path = transcript_path(dir.path(), session);
        let sub1 = "11111111-1111-1111-1111-111111111111";
        let sub2 = "22222222-2222-2222-2222-222222222222";
        let sub3 = "33333333-3333-3333-3333-333333333333";

        append_step(&path, json!({"type":"USER_INPUT","status":"DONE"}));
        append_step(&path, json!({"type":"GENERIC","status":"DONE","content":format!("Created the following subagent:\n{{\"conversationId\":\"{sub1}\"}}")}));
        append_step(&path, json!({"type":"GENERIC","status":"DONE","content":format!("Created the following subagent:\n{{\"conversationId\":\"{sub2}\"}}")}));
        append_step(&path, json!({"type":"GENERIC","status":"DONE","content":format!("Created the following subagent:\n{{\"conversationId\":\"{sub3}\"}}")}));
        // manage_task list reporting no shell background tasks must NOT clear pending_subagents.
        append_step(&path, json!({"type":"GENERIC","status":"DONE","content":"No background tasks are currently running."}));
        append_step(&path, json!({"type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[]}));

        let mut bg = AntigravityBackground::with_root(dir.path().to_path_buf(), session);
        assert!(bg.finish_turn("turn_completed", &[]).await);
        assert_eq!(bg.pending_subagents.len(), 3);

        // manage_subagents list removes completed/waiting/killed subagents.
        append_step(&path, json!({
            "type":"GENERIC","status":"DONE",
            "content":serde_json::to_string(&json!([
                {"conversationId": sub1, "state": "completed"},
                {"conversationId": sub2, "state": "working"},
                {"conversationId": sub3, "state": "working"}
            ])).unwrap()
        }));
        bg.refresh().await;
        assert!(!bg.pending_subagents.contains(sub1));
        assert!(bg.pending_subagents.contains(sub2));
        assert!(bg.pending_subagents.contains(sub3));

        // manage_subagents kill removes sub2.
        append_step(&path, json!({
            "type":"PLANNER_RESPONSE","status":"DONE",
            "tool_calls":[{"name":"manage_subagents","args":{"Action":"\"kill\"","ConversationIds":format!("[\"{sub2}\"]")}}]
        }));
        bg.refresh().await;
        assert!(!bg.pending_subagents.contains(sub2));
        assert!(bg.pending_subagents.contains(sub3));

        // manage_subagents kill_all clears remaining subagents.
        append_step(&path, json!({
            "type":"PLANNER_RESPONSE","status":"DONE",
            "tool_calls":[{"name":"manage_subagents","args":{"Action":"\"kill_all\""}}]
        }));
        append_step(&path, json!({"type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[]}));
        bg.refresh().await;
        assert!(bg.pending_subagents.is_empty());
        assert!(!bg.is_live());
    }

    #[tokio::test]
    async fn error_message_step_marks_turn_error_seen_until_next_turn() {
        let dir = tempfile::tempdir().unwrap();
        let session = "sess-err";
        let path = transcript_path(dir.path(), session);
        append_step(&path, json!({"type":"USER_INPUT","status":"DONE"}));
        append_step(&path, json!({"type":"ERROR_MESSAGE","status":"ERROR","content":"There was a network issue"}));

        let mut bg = AntigravityBackground::with_root(dir.path().to_path_buf(), session);
        bg.refresh().await;
        assert!(bg.saw_error_message());
        assert!(!bg.is_live());

        bg.on_turn_started();
        assert!(!bg.saw_error_message());
    }
}
