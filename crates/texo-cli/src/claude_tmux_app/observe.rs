//! Ordinary messages come only from the pane's JSONL. Terminal reads guard input
//! and confirm state transitions; they never supply prose or subagent progress.
//! Questions and approvals belong to the JSON decision channel. Never pick
//! the newest session file: it can belong to another pane in the same directory.
use super::*;

pub(super) struct Observer {
    screen: String,
    stable_since: Instant,
    pub(super) tools: HashMap<String, String>,
    lookup: Instant,
    pub(super) discovery: session::Discovery,
    pub(super) transcript_readable: bool,
    pub(super) background: Option<bool>,
}

impl Default for Observer {
    fn default() -> Self {
        Self {
            screen: String::new(),
            stable_since: Instant::now(),
            tools: HashMap::new(),
            lookup: Instant::now() - Duration::from_secs(2),
            discovery: session::Discovery::default(),
            transcript_readable: false,
            background: None,
        }
    }
}

impl Observer {
    pub(super) fn reset_turn(&mut self) {
        self.stable_since = Instant::now();
    }

    #[cfg(test)]
    pub(super) fn fresh_screen(&self, captured: Instant) -> Option<&str> {
        (captured.elapsed() < Duration::from_secs(1)).then_some(self.screen.as_str())
    }
}

pub(super) fn transcript_path(cwd: &Path, session: &str) -> PathBuf {
    let project: String = cwd
        .to_string_lossy()
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() { c } else { '-' })
        .collect();
    crate::claude_costs::config_dir()
        .join("projects")
        .join(project)
        .join(format!("{session}.jsonl"))
}

fn content_text(content: &Value) -> String {
    if let Some(s) = content.as_str() {
        return s.into();
    }
    content
        .as_array()
        .into_iter()
        .flatten()
        .filter(|part| part["type"] == "text")
        .filter_map(|part| part["text"].as_str())
        .collect::<Vec<_>>()
        .join("\n")
}

/// Claude can hash long project directory names. Locate only our known UUID;
/// filenames and modification times of other conversations are irrelevant.
fn find_transcript(projects: &Path, session: &str) -> Option<PathBuf> {
    let mut matches = std::fs::read_dir(projects)
        .ok()?
        .flatten()
        .map(|entry| entry.path().join(format!("{session}.jsonl")))
        .filter(|path| path.is_file());
    let path = matches.next()?;
    matches.next().is_none().then_some(path)
}

impl Bridge {
    pub(super) async fn observed_turn(&mut self) -> Result<()> {
        if !self.running {
            self.running = true;
            self.record.turn_item = Some(format!("terminal-{}", uuid()));
            self.record.text_blocks.clear();
            self.record.tool_seen_in_turn = false;
            self.record.terminal_tasks.clear();
            self.observer.reset_turn();
            self.record.turn_error = None;
            self.emit(None, "turn_started", json!({"model": self.record.model}))
                .await?;
        }
        self.record.turn_observed = true;
        Ok(())
    }

    async fn publish_text(&mut self, value: String, complete: bool) -> Result<()> {
        if value.is_empty() {
            return Ok(());
        }
        let item = self
            .record
            .turn_item
            .get_or_insert_with(|| format!("terminal-{}", uuid()))
            .clone();
        let previous = self.messages.get(&item).cloned().unwrap_or_default();
        if previous == value {
            return Ok(());
        }
        if let Some(delta) = value.strip_prefix(&previous) {
            self.emit(None, "assistant_delta", json!({"item":item,"text":delta}))
                .await?;
        } else {
            // A corrected/replaced JSONL record replaces the prior full text.
            self.emit(None, "assistant_message", json!({"item":item,"text":value}))
                .await?;
        }
        if complete {
            self.emit(None, "assistant_message", json!({"item":item,"text":value}))
                .await?;
        }
        self.messages.insert(item, value);
        Ok(())
    }

    pub(super) async fn observe_record(&mut self, value: &Value) -> Result<()> {
        if self.record.fork_pending_prompt || value["sessionId"]
            .as_str()
            .is_some_and(|id| id != self.record.session_id)
            || value["isSidechain"] == true
            || value["parent_tool_use_id"].is_string()
        {
            return Ok(());
        }
        let id = text(value, "uuid");
        if id.is_empty() {
            return Ok(());
        }
        let source = format!("transcript:{id}");
        let message = &value["message"];
        let kind = text(value, "type");
        if kind == "system" && value["subtype"] == "informational"
            && value["content"].as_str().is_some_and(|content|
                content.starts_with("UserPromptSubmit operation blocked by hook:"))
        {
            let key = format!("{source}:submit-blocked");
            if !self.seen.contains(&key) {
                let detail = text(value, "content").split("\n\nOriginal prompt:")
                    .next().unwrap_or_default().chars().take(2000).collect::<String>();
                let live_foreground = self.running && self.record.turn_observed;
                self.emit(Some(key), if live_foreground { "notice" } else { "turn_failed" }, json!({
                    "message":"Claude's submission hook failed; message did not reach the model. Fix the hook before continuing.",
                    "detail":detail,
                })).await?;
                // A rejected steer is not evidence that the previously
                // accepted foreground stopped. Its own lifecycle still wins.
                if !live_foreground {
                    self.running = false;
                    self.cancelling = false;
                    self.record.turn_error = None;
                }
                self.record.submitted = None;
                self.record.pending_paste = None;
                // Preserve the receipt ledger's unknown result, but release
                // this process's serial gate for later explicit input.
                self.record.prompt_delivery = None;
                self.record.ready = false;
                self.record.screen_check = Some(lifecycle::Check::Settle);
                self.save()?;
            }
            return Ok(());
        }
        if kind == "user" {
            let prompt = content_text(&message["content"]);
            // Compaction summaries are synthetic user records, including ones
            // without isMeta. They must not start a turn or disturb a live reply.
            if value["isCompactSummary"] == true
                || (compaction::is_summary(&prompt)
                    && (message["content"].is_string()
                        || message["content"].as_array().is_some_and(|parts|
                            parts.iter().all(|part| part["type"] == "text")))
                    && self.record.submitted.as_deref() != Some(prompt.as_str()))
            {
                self.emit(Some(format!("{source}:compact")), "context_compacted", json!({}))
                    .await?;
                self.emit(Some(source), "notice", json!({"message":compaction::NOTICE}))
                    .await?;
                return Ok(());
            }
            // These deliveries can arrive while idle or during another turn,
            // including isMeta records. They must not change foreground state.
            let notifications = notification::parse(&prompt)
                .filter(|_| self.record.submitted.as_deref() != Some(prompt.as_str()));
            if !self.seen.contains(&source) && let Some(notifications) = &notifications {
                for (index, task) in notifications.iter().enumerate() {
                    self.background_notification(task.task_id, task.status).await?;
                    self.emit(
                        Some(format!("{source}:notification:{index}")),
                        "notice",
                        json!({"message":task.notice(),"task_id":task.task_id,
                            "status":task.status,"summary":task.summary}),
                    )
                    .await?;
                }
            }
            // Claude persists slash-command wrappers and local command output
            // as user records too. Picker/readback commands are UI operations,
            // not prompts or new model turns (nor another copy of old prose).
            if [
                "<command-name>",
                "<local-command-stdout>",
                "<local-command-stderr>",
                "<local-command-caveat>",
            ]
            .iter()
            .any(|tag| prompt.trim_start().starts_with(tag))
            {
                return Ok(());
            }
            if notifications.is_none() && interruption(&prompt) {
                self.record.screen_check = Some(lifecycle::Check::Settle);
                self.record.ready = false;
                if self.running {
                    self.emit(Some(source), "turn_cancelled", json!({})).await?;
                    self.running = false;
                    self.cancelling = false;
                    self.record.submitted = None;
                }
                return Ok(());
            }
            // The panel has already emitted its own submitted prompt. Tool
            // results are user records too and must never become new prompts.
            if notifications.is_none()
                && !prompt.is_empty()
                && self.record.submitted.is_none()
                && !self.seen.contains(&source)
                && value["isMeta"] != true
            {
                self.observed_turn().await?;
                self.emit(Some(source.clone()), "user_message", json!({"text":prompt}))
                    .await?;
            }
        }
        if kind == "assistant" && !self.seen.contains(&format!("{source}:usage")) {
            if let Some(input) = message["usage"]["input_tokens"].as_u64() {
                let used = ["cache_read_input_tokens", "cache_creation_input_tokens"]
                    .iter()
                    .fold(input, |total, key| {
                        total.saturating_add(message["usage"][key].as_u64().unwrap_or(0))
                    });
                let mut fields = json!({ "used_tokens": used });
                if let Some(output) = message["usage"]["output_tokens"].as_u64() {
                    fields["output_tokens"] = json!(output);
                }
                if let Some(window) = value["contextWindow"]
                    .as_u64()
                    .or_else(|| message["usage"]["context_window"].as_u64())
                {
                    fields["context_window"] = json!(window);
                }
                self.emit(Some(format!("{source}:usage")), "context_usage", fields)
                    .await?;
            }
        }
        if kind == "assistant" {
            if let Some(model) = message["model"].as_str().filter(|s| !s.starts_with('<')) {
                if self.record.model.as_deref() != Some(model) {
                    self.record.model = Some(model.into());
                    self.selection().await?;
                }
            }
            // Lifecycle hooks (or a real user JSONL record) start new turns.
            // A final record can flush after Stop/composer confirmation; it
            // must still update text without reopening a completed foreground.
            if !self.record.json_observation || self.running {
                self.observed_turn().await?;
            }
        }
        for (index, part) in message["content"]
            .as_array()
            .into_iter()
            .flatten()
            .enumerate()
        {
            let key = format!("{source}:{index}");
            match part["type"].as_str() {
                Some("text") if kind == "assistant" => {
                    let source = format!("{key}:text");
                    if self.seen.contains(&source) {
                        continue;
                    }
                    let text = text(part, "text");
                    if value["isApiErrorMessage"] == true {
                        self.record.turn_error = Some(text.clone());
                        self.record.screen_check = Some(lifecycle::Check::Settle);
                    }
                    if let Some(block) = self
                        .record
                        .text_blocks
                        .iter_mut()
                        .find(|(id, _)| *id == key)
                    {
                        block.1 = text;
                    } else {
                        self.record.text_blocks.push((key, text));
                    }
                    let full = self
                        .record
                        .text_blocks
                        .iter()
                        .map(|(_, s)| s.as_str())
                        .collect::<Vec<_>>()
                        .join("\n\n");
                    self.publish_text(full.clone(), false).await?;
                    self.emit(
                        Some(source),
                        "assistant_message",
                        json!({"item":self.record.turn_item,"text":full}),
                    )
                    .await?;
                }
                Some("thinking") if kind == "assistant" => {
                    self.emit(
                        Some(key.clone()),
                        "reasoning_message",
                        json!({"item":key,"text":part["thinking"]}),
                    )
                    .await?;
                }
                Some("tool_use") if kind == "assistant" => {
                    if self.seen.contains(&key) {
                        continue;
                    }
                    let call = text(part, "id");
                    let name = text(part, "name");
                    self.observer.tools.insert(call.clone(), name.clone());
                    self.record.tool_seen_in_turn = true;
                    // Text before and after a tool belongs to separate timeline items.
                    self.record.turn_item = None;
                    self.record.text_blocks.clear();
                    self.emit(
                        Some(key),
                        "tool_requested",
                        json!({"call_id":call,"name":name,"summary":summary(&name,&part["input"])}),
                    )
                    .await?;
                }
                Some("tool_result") => {
                    let call = text(part, "tool_use_id");
                    let output = content_text(&part["content"]);
                    self.emit(
                        Some(key),
                        "tool_completed",
                        json!({"call_id":call,
                        "name":self.observer.tools.get(&call),"success":part["is_error"] != true,
                        "output":crate::agent_panel::truncate(output)}),
                    )
                    .await?;
                }
                _ => {}
            }
        }
        Ok(())
    }

    pub(super) async fn observe_screen(&mut self) -> Result<()> {
        if !self.pending.is_empty() {
            self.record.ready = false;
            return Ok(());
        }
        let compatibility_background = !self.running && self.record.background_work.is_none()
            && self.observer.background == Some(true);
        let input_waiting = self.queue.front().is_some_and(|(text, _, _, _, _)|
            !self.running || !text.trim_start().starts_with('/'))
            || self.record.pending_paste.is_some()
            || (!self.running && self.record.selection.is_some())
            || self.record.selection_check.is_some();
        if self.record.json_observation && self.record.screen_check.is_none()
            && !input_waiting && !compatibility_background
        {
            return Ok(());
        }
        // New processes never poll during ordinary generation or idle time.
        // Legacy panes need state observation; unrecognized/setup screens and
        // old background registries are read less often than active transitions.
        let interval = if !self.record.json_observation {
            Duration::from_secs(1)
        } else if compatibility_background && self.record.screen_check.is_none() && !input_waiting {
            Duration::from_secs(3)
        } else if matches!(terminal::state(&self.observer.screen), terminal::State::Unknown | terminal::State::Interaction) {
            Duration::from_secs(1)
        } else {
            Duration::from_millis(250)
        };
        if self.screen_poll.elapsed() < interval {
            return Ok(());
        }
        self.screen_poll = Instant::now();
        let screen = self.pane.screen().await;
        self.screen_poll = Instant::now();
        let screen = screen.trim_end();
        if screen.is_empty() {
            return Ok(());
        }
        if screen != self.observer.screen {
            self.observer.screen = screen.into();
            self.observer.stable_since = Instant::now();
            // Reading a user-opened quota page does not create an interaction.
            if let Some(snapshot) = usage::screen_snapshot(screen) {
                match usage::publish(&snapshot).await {
                    Ok(_) => self.usage.refresh(),
                    Err(error) => tracing::debug!(%error, "Cannot share the plan quota shown by Claude"),
                }
            }
        }
        let state = terminal::state(screen);
        match state {
            terminal::State::Interaction => {
                self.record.ready = false;
                // Native terminal dialogs have no question/approval authority.
                // Pending JSON hooks remain unchanged while the TUI redraws.
            }
            terminal::State::Busy => {
                self.clear_screen_request().await?;
                self.record.ready = true;
                self.observed_turn().await?;
                if self.record.json_observation && matches!(self.record.screen_check, Some(lifecycle::Check::Submission | lifecycle::Check::Startup)) {
                    self.record.screen_check = None;
                }
            }
            terminal::State::Idle => {
                self.clear_screen_request().await?;
                // Require a stable live composer *and* affirmative evidence
                // that the submitted turn ran. A stale composer before the TUI
                // accepts a paste cannot complete a turn or send the next one.
                if self.observer.stable_since.elapsed() >= Duration::from_millis(600) {
                    self.record.ready = true;
                    let slash = self
                        .record
                        .submitted
                        .as_deref()
                        .is_some_and(|s| s.starts_with('/'));
                    if self.running
                        && self.record.clear_from.is_none()
                        && (!self.record.json_observation || self.record.screen_check.is_some())
                        && (self.record.turn_observed || slash)
                    {
                        // Catch the final JSONL flush before finishing the turn.
                        self.transcript().await?;
                        let complete = self
                            .record
                            .text_blocks
                            .iter()
                            .map(|(_, text)| text.as_str())
                            .collect::<Vec<_>>()
                            .join("\n\n");
                        if !complete.is_empty() {
                            self.publish_text(complete, true).await?;
                        }
                        if !self.observer.transcript_readable {
                            self.emit(None, "notice", json!({"message":"Claude session log is temporarily unreadable; message text has not been read. View it in Claude TUI."})).await?;
                        }
                        if let Some(error) = self.record.turn_error.take() {
                            self.emit(None, "turn_failed", json!({"message":error}))
                                .await?;
                        }
                        if self.cancelling {
                            self.emit(None, "turn_cancelled", json!({})).await?;
                        } else {
                            let background = self.record.background_work.as_ref()
                                .map(lifecycle::Background::active).or_else(|| terminal::background_work(screen));
                            let fields = if background == Some(true) {
                                self.observer.background = Some(true);
                                json!({"background":true})
                            } else { json!({}) };
                            self.emit(None, "turn_completed", fields).await?;
                        }
                        self.running = false;
                        self.cancelling = false;
                        // Without a native receipt the old request stays unknown
                        // in EventLog. It must not block a later explicit task.
                        self.record.pending_paste = None;
                        self.record.prompt_delivery = None;
                        self.record.submitted = None;
                        self.record.submit_retry = 0;
                    } else if self.running
                        && self.record.screen_check == Some(lifecycle::Check::Submission)
                        && !self.record.turn_observed
                        && self.observer.stable_since.elapsed() >= Duration::from_secs(4)
                    {
                        // Idle, no turn ever ran, and nothing arrived: the paste
                        // or the Enter was lost. Do not keep reporting "running".
                        self.submit_lost().await?;
                    }
                    if !self.running { self.record.screen_check = None; }
                    // Reconnects and task completion can happen with no new
                    // model turn. Publish live evidence independently, without
                    // reopening a turn or blocking the next user prompt.
                    if !self.running && self.record.background_work.is_none()
                        && let Some(background) = terminal::background_work(screen) {
                        if background && self.observer.background != Some(true) {
                            self.emit(None, "background_started", json!({})).await?;
                        } else if !background && self.observer.background == Some(true) {
                            self.emit(None, "background_cleared", json!({})).await?;
                        }
                        self.observer.background = Some(background);
                    }
                }
            }
            terminal::State::Unknown => {
                self.record.ready = false;
                // Unknown/login UI stays in Claude TUI; never fabricate a panel
                // question or approval from screen text or elapsed silence.
            }
        }
        self.save()
    }

    pub(super) fn locate_transcript(&mut self) {
        if self.record.session_id.is_empty()
            || self.record.clear_from.is_some()
            || self.observer.lookup.elapsed() < Duration::from_secs(1)
            || self
                .record
                .transcript
                .as_ref()
                .is_some_and(|path| path.is_file())
        {
            return;
        }
        self.observer.lookup = Instant::now();
        if let Some(path) = find_transcript(
            &crate::claude_costs::config_dir().join("projects"),
            &self.record.session_id,
        ) {
            self.record.transcript = Some(path);
        }
    }
}

#[cfg(test)]
pub(super) mod tests {
    use super::*;
    use std::sync::{Arc, Mutex};

    pub(in crate::claude_tmux_app) async fn bridge(dir: &Path, sink: Arc<Mutex<Vec<String>>>) -> Bridge {
        Bridge {
            id: "observer-test".into(),
            cwd: dir.into(),
            trust_config: dir.join("claude-config.json"),
            dir: dir.into(),
            record: Record::default(),
            fork: None,
            pane: Pane {
                legacy: Default::default(),
                bin: dir.join("tmux"),
                socket: dir.join("socket"),
                config: dir.join("conf"),
            },
            log: EventLog::open(dir, Sink::Buffer(sink)).await.unwrap(),
            seen: HashSet::new(),
            messages: HashMap::new(),
            tools: HashMap::new(),
            pending: BTreeMap::new(),
            shown: None,
            screen_request: None,
            screen_poll: Instant::now() - Duration::from_secs(2),
            gate_poll: Instant::now(),
            running: false,
            cancelling: false,
            queue: VecDeque::new(),
            last_activity: Instant::now(),
            exited: false,
            observer: Observer::default(),
            usage: usage::Monitor::default(),
            idle: IdleCost::default(),
        }
    }

    fn events(sink: &Arc<Mutex<Vec<String>>>) -> Vec<Value> {
        sink.lock()
            .unwrap()
            .iter()
            .map(|line| serde_json::from_str(line).unwrap())
            .collect()
    }

    #[tokio::test]
    async fn native_submit_hook_failure_stops_the_turn_once_without_replaying_input() {
        let dir = tempfile::tempdir().unwrap();
        let sink = Arc::new(Mutex::new(Vec::new()));
        let mut b = bridge(dir.path(), sink.clone()).await;
        b.running = true;
        b.record.submitted = Some("original prompt".into());
        b.record.prompt_delivery = Some(json!({"request_id":"original"}));
        let failure = json!({"uuid":"blocked-submit", "type":"system", "subtype":"informational",
            "content":"UserPromptSubmit operation blocked by hook:\nwrong executable\n\nOriginal prompt: \nprivate prompt"});
        let mut sidechain = failure.clone();
        sidechain["isSidechain"] = json!(true);
        b.observe_record(&sidechain).await.unwrap();
        assert!(b.running);
        b.observe_record(&failure).await.unwrap();
        b.observe_record(&failure).await.unwrap();
        assert!(!b.running);
        assert!(b.queue.is_empty());
        assert!(b.record.submitted.is_none());
        assert!(b.record.prompt_delivery.is_none());
        let emitted = events(&sink);
        assert_eq!(emitted.iter().filter(|e| e["type"] == "turn_failed").count(), 1);
        assert!(!emitted.iter().any(|e| e["type"] == "turn_completed" || e["type"] == "user_message"));
        let error = emitted.iter().find(|e| e["type"] == "turn_failed").unwrap();
        assert!(error["detail"].as_str().unwrap().contains("wrong executable"));
        assert!(!error["detail"].as_str().unwrap().contains("private prompt"));
    }

    #[tokio::test]
    async fn rejected_steer_does_not_finish_the_accepted_foreground() {
        let dir = tempfile::tempdir().unwrap();
        let sink = Arc::new(Mutex::new(Vec::new()));
        let mut b = bridge(dir.path(), sink.clone()).await;
        b.running = true;
        b.record.turn_observed = true;
        b.record.submitted = Some("new steer".into());
        b.observe_record(&json!({"uuid":"blocked-steer", "type":"system", "subtype":"informational",
            "content":"UserPromptSubmit operation blocked by hook:\nfailed steer"})).await.unwrap();
        assert!(b.running && b.record.turn_observed);
        assert!(b.queue.is_empty());
        let emitted = events(&sink);
        assert_eq!(emitted.iter().filter(|e| e["type"] == "notice").count(), 1);
        assert!(!emitted.iter().any(|e| matches!(e["type"].as_str(), Some("turn_failed" | "turn_completed"))));
    }

    #[tokio::test]
    async fn stall_regression_fork_history_keeps_the_first_live_reply() {
        let dir = tempfile::tempdir().unwrap();
        let sink = Arc::new(Mutex::new(Vec::new()));
        let mut b = bridge(dir.path(), sink.clone()).await;
        let path = dir.path().join("fork.jsonl");
        let session = uuid();
        let mut history = String::new();
        for i in 0..300 {
            history.push_str(&format!("{}\n", json!({"type":"user","uuid":format!("old-{i}"),
                "sessionId":session,"message":{"content":"same prompt"}})));
        }
        history.push_str(&format!("{}\n", json!({"type":"assistant","uuid":"synthetic",
            "sessionId":session,"message":{"model":"<synthetic>","content":[{"type":"text","text":"No response requested."}]}})));
        std::fs::write(&path, &history).unwrap();
        // Unknown fields are ignored by the old implementation, which then
        // mistakes the inherited user records for a live foreground turn.
        b.record = serde_json::from_value(json!({"session_id":session,"generation":"fixture","transcript":path,
            "terminal":true,"json_observation":true,"fork_pending_prompt":true})).unwrap();
        for _ in 0..3 { b.transcript().await.unwrap(); }
        assert!(!b.running, "inherited records must never start a turn");
        assert!(events(&sink).is_empty(), "the panel already has the copied history");
        b.save().unwrap();
        b.record = serde_json::from_slice(&std::fs::read(b.dir.join(RECORD)).unwrap()).unwrap();
        let live = format!("{}\n{}\n",
            json!({"type":"user","uuid":"own-user","sessionId":session,"message":{"content":"same prompt"}}),
            json!({"type":"assistant","uuid":"own-reply","sessionId":session,
                "message":{"content":[{"type":"text","text":"first live reply"}]}}));
        std::fs::write(&path, format!("{history}{live}")).unwrap();
        b.record.prompt_delivery = Some(json!({"request_id":"own-request","text":"same prompt",
            "submitted_prompt":"same prompt","images":[],"files":[]}));
        let hook = json!({"hook_event_name":"UserPromptSubmit","transcript_path":path,
            "prompt":"same prompt","texo_transcript_offset":history.len()});
        b.observe_lifecycle("own-hook", &hook).await.unwrap();
        b.observe_lifecycle("own-hook", &hook).await.unwrap();
        b.transcript().await.unwrap();
        let output = events(&sink);
        assert_eq!(output.iter().filter(|e| e["type"] == "turn_started").count(), 1);
        assert_eq!(output.iter().filter(|e| e["type"] == "user_message" && e["request_id"] == "own-request").count(), 1);
        assert!(output.iter().any(|e| e["type"] == "assistant_message" && e["text"] == "first live reply"));
        assert!(!output.iter().any(|e| e["text"] == "No response requested."));
    }

    #[tokio::test]
    async fn reconnect_checks_the_live_idle_pane_without_sending_input() {
        let dir = tempfile::tempdir().unwrap();
        let sink = Arc::new(Mutex::new(Vec::new()));
        let mut b = bridge(dir.path(), sink.clone()).await;
        std::fs::write(&b.pane.bin, "#!/bin/sh\necho \"$*\" >> \"$0.calls\"\ncase \"$5\" in\ndisplay-message) printf '0\\n' ;;\ncapture-pane) printf '────────────────────\\n❯ \\n────────────────────\\n? for shortcuts\\n' ;;\nesac\n").unwrap();
        std::fs::set_permissions(&b.pane.bin, std::fs::Permissions::from_mode(0o700)).unwrap();
        b.running = true;
        b.record.terminal = true;
        b.record.json_observation = true;
        b.record.turn_observed = true;
        b.start().await.unwrap();
        assert_eq!(b.record.screen_check, Some(lifecycle::Check::Startup));
        b.observe_screen().await.unwrap();
        b.observer.stable_since = Instant::now() - Duration::from_secs(1);
        b.screen_poll = Instant::now() - Duration::from_secs(1);
        b.observe_screen().await.unwrap();
        assert!(!b.running);
        assert_eq!(events(&sink).iter().filter(|e| e["type"] == "turn_completed").count(), 1);
        let calls = std::fs::read_to_string(b.pane.bin.with_extension("calls")).unwrap();
        assert!(!calls.contains("send-keys") && !calls.contains("load-buffer") && !calls.contains("kill"));
    }

    #[tokio::test]
    async fn inherited_runtime_requests_do_not_block_a_reconnected_fork() {
        let dir = tempfile::tempdir().unwrap();
        let sink = Arc::new(Mutex::new(Vec::new()));
        let mut b = bridge(dir.path(), sink).await;
        b.fork = Some(Fork { source: "parent".into(), agent_session: None, record: None });
        let parent = [
            json!({"type":"session_started","session_id":"parent"}),
            json!({"type":"turn_started"}),
            json!({"type":"assistant_message","item":"history","text":"old response","tmux_source":"old-source"}),
            json!({"type":"background_started"}),
            json!({"type":"user_input_required","request_id":"terminal-parent"}),
            json!({"type":"session_started","session_id":b.id}),
        ].iter().map(Value::to_string).collect::<Vec<_>>().join("\n");
        b.restore_events(&parent);
        assert!(!b.running && b.screen_request.is_none() && b.observer.background.is_none());
        assert_eq!(b.messages["history"], "old response");
        assert!(b.seen.contains("old-source"));
        b.restore_events(&format!("{parent}\n{}\n{}", json!({"type":"turn_started"}),
            json!({"type":"user_input_required","request_id":"terminal-own"})));
        assert!(b.running);
        assert_eq!(b.screen_request.as_deref(), Some("terminal-own"), "own requests remain authoritative");
    }

    /// Fake tmux that records argv and serves `capture-pane` from a file, so a
    /// test can watch exactly which keys the bridge sends.
    fn shim(b: &Bridge) -> std::path::PathBuf {
        let calls = b.pane.bin.with_extension("calls");
        let screen = b.dir.join("screen");
        // Drain load-buffer stdin even when the pane drops the paste, or the writer can hit EPIPE.
        std::fs::write(
            &b.pane.bin,
            format!(
                "#!/bin/sh\necho \"$*\" >> '{}'\nif [ \"$5\" = load-buffer ]; then exec cat >/dev/null; fi\ncase \"$*\" in *capture-pane*) cat '{}' ;; esac\ncase \"$*\" in *display-message*) printf '\n2,2\n' ;; esac\n",
                calls.display(),
                screen.display()
            ),
        )
        .unwrap();
        std::fs::set_permissions(&b.pane.bin, std::fs::Permissions::from_mode(0o700)).unwrap();
        screen
    }

    fn calls(b: &Bridge) -> String {
        std::fs::read_to_string(b.pane.bin.with_extension("calls")).unwrap_or_default()
    }

    fn queue_one(b: &mut Bridge, text: &str) {
        b.record.terminal = true;
        b.record.ready = true;
        b.record.session_id = "session".into();
        b.queue.push_back((text.into(), vec![], vec![], None, None));
        b.gate_poll = Instant::now() - Duration::from_secs(2);
    }

    #[tokio::test]
    async fn an_open_dialog_blocks_the_paste_instead_of_eating_it() {
        let temp = tempfile::tempdir().unwrap();
        let sink = Arc::new(Mutex::new(Vec::new()));
        let mut b = bridge(temp.path(), sink.clone()).await;
        // The /auto-mode-setup confirmation: pasting here and pressing Enter
        // confirms the dialog and silently drops the user's message.
        std::fs::write(
            shim(&b),
            "Do you want to proceed?\n│ 1. Yes │\n  2. No\nEnter to confirm · Esc to cancel",
        )
        .unwrap();
        queue_one(&mut b, "可以，开始写全文");
        b.send_queued().await.unwrap();
        let calls = calls(&b);
        assert!(!calls.contains("paste-buffer"), "never paste into a dialog: {calls}");
        assert!(!calls.contains("send-keys"), "never submit into a dialog: {calls}");
        assert!(!events(&sink).iter().any(|e| e["type"] == "user_message"));
        assert_eq!(b.queue.len(), 1, "the message stays queued");
    }

    #[tokio::test]
    async fn a_swallowed_paste_hands_the_message_back() {
        let temp = tempfile::tempdir().unwrap();
        let sink = Arc::new(Mutex::new(Vec::new()));
        let mut b = bridge(temp.path(), sink.clone()).await;
        // Idle composer that never accepts the paste: the text never shows up.
        std::fs::write(
            shim(&b),
            "⏺ 提纲已经写好\n────────────────\n❯ \n────────────────\n  ⏵⏵ auto mode on (shift+tab to cycle)",
        )
        .unwrap();
        queue_one(&mut b, "可以，开始写全文");
        b.send_queued().await.unwrap();
        let calls = calls(&b);
        assert!(calls.contains("paste-buffer"), "the paste was attempted: {calls}");
        assert!(!calls.contains("send-keys"), "no Enter without the text: {calls}");
        assert!(!events(&sink).iter().any(|e| e["type"] == "user_message"));
        assert!(events(&sink).iter().any(|e| e["type"] == "notice"));
        assert!(b.queue.is_empty(), "an attempted paste must not re-enter the paste queue");
        assert!(b.record.pending_paste.is_some(), "prepared text waits for live confirmation");
        assert!(!b.running);
    }

    #[tokio::test]
    async fn delayed_paste_is_never_pasted_again_and_keeps_its_receipt() {
        for (text, files) in [
            ("都不太理想", vec![]),
            ("Review this\nthen reply", vec![AttachmentInput {
                name: "notes.txt".into(), mime: "text/plain".into(), base64: "aGk=".into(),
            }]),
        ] {
            let temp = tempfile::tempdir().unwrap();
            let sink = Arc::new(Mutex::new(Vec::new()));
            let mut b = bridge(temp.path(), sink.clone()).await;
            let screen = shim(&b);
            std::fs::write(&screen, "⏺ Ready\n────────────────\n❯ \n────────────────\n? for shortcuts").unwrap();
            queue_one(&mut b, text);
            b.queue.front_mut().unwrap().2 = files;
            b.queue.front_mut().unwrap().3 = Some("delayed-input".into());
            b.send_queued().await.unwrap();
            let prepared = b.record.prompt_delivery.clone().unwrap();
            assert_eq!(calls(&b).matches("paste-buffer").count(), 1);
            // Even another empty frame cannot prove that the TUI dropped the
            // first paste. It may still be waiting in the terminal input queue.
            b.gate_poll = Instant::now() - Duration::from_secs(2);
            b.send_queued().await.unwrap();
            assert_eq!(calls(&b).matches("paste-buffer").count(), 1, "an unknown paste is query-only");

            // The original paste appears later, after a bridge reconnect.
            b.record = serde_json::from_slice(&std::fs::read(b.dir.join(RECORD)).unwrap()).unwrap();
            // A later model choice must wait behind the original paste rather
            // than deadlocking it or injecting a slash command into its draft.
            b.record.selection = Some(PendingSelection { model: Some("next-model".into()), ..Default::default() });
            let prompt = prepared["submitted_prompt"].as_str().unwrap();
            std::fs::write(&screen, format!("⏺ Ready\n────────────────\n❯ {prompt}\n────────────────\n? for shortcuts")).unwrap();
            b.gate_poll = Instant::now() - Duration::from_secs(2);
            b.send_queued().await.unwrap();
            assert_eq!(calls(&b).matches("paste-buffer").count(), 1);
            assert_eq!(calls(&b).matches("send-keys -t claude Enter").count(), 1);
            assert!(b.record.selection.is_some());
            assert_eq!(b.record.prompt_delivery.as_ref().unwrap()["files"], prepared["files"], "attachment identities survive waiting");
            assert!(!events(&sink).iter().any(|e| e["type"] == "user_message"));
            let hook = json!({"hook_event_name":"UserPromptSubmit","prompt":prompt});
            b.observe_lifecycle("delayed-submit", &hook).await.unwrap();
            b.observe_lifecycle("delayed-submit", &hook).await.unwrap();
            let receipts: Vec<_> = events(&sink).into_iter().filter(|e| e["type"] == "user_message").collect();
            assert_eq!(receipts.len(), 1);
            assert_eq!(receipts[0]["request_id"], "delayed-input");
            assert_eq!(receipts[0]["text"], text);
            assert_eq!(receipts[0]["files"], prepared["files"]);
        }
    }

    #[tokio::test]
    async fn pending_paste_never_submits_edited_text_or_crosses_cancel_and_generation() {
        let temp = tempfile::tempdir().unwrap();
        let sink = Arc::new(Mutex::new(Vec::new()));
        let mut b = bridge(temp.path(), sink).await;
        let screen = shim(&b);
        b.record.ready = true;
        b.record.pending_paste = Some(PendingPaste {
            generation: b.record.generation.clone(), text: "review".into(), prompt: "review".into(),
            image_paths: vec![], images: vec![], files: vec![], request_id: Some("original".into()),
            origin: None, enter_attempted: false, pasted_at_ms: 0,
        });
        b.record.prompt_delivery = Some(json!({"request_id":"original","submitted_prompt":"review"}));
        for draft in ["reviewreview", "review with edits", ""] {
            std::fs::write(&screen, format!("⏺ Ready\n────────────────\n❯ {draft}\n────────────────\n? for shortcuts")).unwrap();
            b.resume_pending_paste().await.unwrap();
        }
        std::fs::write(&screen, "⏺ Ready\n────────────────\n❯ review\n────────────────\n? for shortcuts").unwrap();
        b.record.generation = "replacement-process".into();
        b.resume_pending_paste().await.unwrap();
        b.record.generation = b.record.pending_paste.as_ref().unwrap().generation.clone();
        b.input(Input::Cancel).await.unwrap();
        b.resume_pending_paste().await.unwrap();
        assert!(b.record.pending_paste.is_none());
        assert!(b.record.prompt_delivery.is_none(), "cancel releases the serial gate for later explicit input");
        b.record.submit_retry = 1;
        b.record.prompt_delivery = Some(json!({"request_id":"held-enter-retry"}));
        b.input(Input::Cancel).await.unwrap();
        assert_eq!(b.record.submit_retry, 0);
        assert!(b.record.prompt_delivery.is_none());
        assert!(!calls(&b).contains("paste-buffer"));
        assert!(!calls(&b).contains("send-keys"));
    }

    #[tokio::test]
    async fn failed_enter_reply_is_not_repeated_after_reloading_the_record() {
        let temp = tempfile::tempdir().unwrap();
        let sink = Arc::new(Mutex::new(Vec::new()));
        let mut b = bridge(temp.path(), sink).await;
        let screen = shim(&b);
        std::fs::write(&screen, "⏺ Ready\n────────────────\n❯ review\n────────────────\n? for shortcuts").unwrap();
        let script = std::fs::read_to_string(&b.pane.bin).unwrap();
        std::fs::write(&b.pane.bin, format!("{script}\ncase \"$*\" in *Enter*) exit 7 ;; esac\n")).unwrap();
        b.record.ready = true;
        b.record.pending_paste = Some(PendingPaste {
            generation: b.record.generation.clone(), text: "review".into(), prompt: "review".into(),
            image_paths: vec![], images: vec![], files: vec![], request_id: Some("original".into()),
            origin: None, enter_attempted: false, pasted_at_ms: 0,
        });
        assert!(b.resume_pending_paste().await.is_err());
        b.record = serde_json::from_slice(&std::fs::read(b.dir.join(RECORD)).unwrap()).unwrap();
        assert!(b.record.pending_paste.as_ref().unwrap().enter_attempted);
        b.resume_pending_paste().await.unwrap();
        assert_eq!(calls(&b).matches("send-keys -t claude Enter").count(), 1);
        assert!(!calls(&b).contains("paste-buffer"));
    }

    #[tokio::test]
    async fn pending_paste_with_stale_ready_false_submits_and_drains_queue() {
        let temp = tempfile::tempdir().unwrap();
        let sink = Arc::new(Mutex::new(Vec::new()));
        let mut b = bridge(temp.path(), sink.clone()).await;
        let screen = shim(&b);
        std::fs::write(&screen, "⏺ Ready\n────────────────\n❯ 1/2\n────────────────\n? for shortcuts").unwrap();
        b.record.terminal = true;
        b.record.json_observation = true;
        b.record.ready = false;
        b.record.session_id = "session".into();
        b.record.pending_paste = Some(PendingPaste {
            generation: b.record.generation.clone(),
            text: "1/2".into(),
            prompt: "1/2".into(),
            image_paths: vec![],
            images: vec![],
            files: vec![],
            request_id: Some("req-1".into()),
            origin: None,
            enter_attempted: false,
            pasted_at_ms: 0,
        });
        b.record.prompt_delivery = Some(json!({
            "request_id": "req-1",
            "text": "1/2",
            "submitted_prompt": "1/2",
            "images": [],
            "files": []
        }));
        b.queue.push_back(("next prompt".into(), vec![], vec![], Some("req-2".into()), None));
        b.gate_poll = Instant::now() - Duration::from_secs(2);

        b.send_queued().await.unwrap();
        assert!(b.record.pending_paste.is_none(), "confirmed live composer must submit instead of deadlocking on ready=false");
        assert!(b.record.ready, "live idle composer confirmation restores ready");
        assert!(b.running);
        assert_eq!(calls(&b).matches("send-keys -t claude Enter").count(), 1);
        assert!(!calls(&b).contains("paste-buffer"), "never re-paste already pasted text");

        b.observe_lifecycle("submit-1", &json!({"hook_event_name":"UserPromptSubmit","prompt":"1/2"})).await.unwrap();
        assert!(b.record.prompt_delivery.is_none());
        assert_eq!(events(&sink).iter().filter(|e| e["type"] == "user_message" && e["request_id"] == "req-1").count(), 1);

        // Turn completes and composer is empty -> queued second prompt drains.
        std::fs::write(&screen, "⏺ Done\n────────────────\n❯ \n────────────────\n? for shortcuts").unwrap();
        b.observe_lifecycle("stop-1", &json!({"hook_event_name":"Stop","background_tasks":[],"session_crons":[]})).await.unwrap();
        b.observe_screen().await.unwrap();
        b.observer.stable_since = Instant::now() - Duration::from_secs(2);
        b.screen_poll = Instant::now() - Duration::from_secs(2);
        b.observe_screen().await.unwrap();
        assert!(!b.running);
        assert!(b.record.ready);

        b.gate_poll = Instant::now() - Duration::from_secs(2);
        b.send_queued().await.unwrap();
        assert!(b.queue.is_empty(), "follow-up message must drain after first paste settles");
        assert_eq!(calls(&b).matches("paste-buffer").count(), 1);
    }

    #[tokio::test]
    async fn pending_paste_timeout_abandons_without_repaste_or_reenter_and_unblocks_queue() {
        // Case 1: edited/unconfirmed paste times out cleanly without submitting
        // the edited draft, preserves request_id idempotency, and keeps protecting
        // the non-empty composer until it clears.
        let temp = tempfile::tempdir().unwrap();
        let sink = Arc::new(Mutex::new(Vec::new()));
        let mut b = bridge(temp.path(), sink.clone()).await;
        let screen = shim(&b);
        std::fs::write(&screen, "⏺ Ready\n────────────────\n❯ review edited by user\n────────────────\n? for shortcuts").unwrap();
        b.record.terminal = true;
        b.record.json_observation = true;
        b.record.ready = false;
        b.record.session_id = "session".into();
        let line = json!({"type":"prompt","text":"review","request_id":"req-edited"}).to_string();
        assert!(b.log.admit_input(&line).await.unwrap());
        b.record.pending_paste = Some(PendingPaste {
            generation: b.record.generation.clone(),
            text: "review".into(),
            prompt: "review".into(),
            image_paths: vec![],
            images: vec![],
            files: vec![],
            request_id: Some("req-edited".into()),
            origin: None,
            enter_attempted: false,
            pasted_at_ms: now_ms(),
        });
        b.record.prompt_delivery = Some(json!({
            "request_id": "req-edited",
            "text": "review",
            "submitted_prompt": "review",
            "images": [],
            "files": []
        }));
        b.queue.push_back(("next prompt".into(), vec![], vec![], Some("req-next".into()), None));

        // Before timeout: stays pending, never submits edited draft.
        b.resume_pending_paste().await.unwrap();
        assert!(b.record.pending_paste.is_some());
        assert!(!calls(&b).contains("send-keys"));
        assert!(!calls(&b).contains("paste-buffer"));

        // After timeout: abandons pending_paste and releases serial gate.
        b.record.pending_paste.as_mut().unwrap().pasted_at_ms =
            now_ms().saturating_sub(PENDING_PASTE_TIMEOUT.as_millis() as u64 + 100);
        b.resume_pending_paste().await.unwrap();
        assert!(b.record.pending_paste.is_none());
        assert!(b.record.prompt_delivery.is_none());
        assert_eq!(b.record.screen_check, Some(lifecycle::Check::Settle));
        assert!(!calls(&b).contains("send-keys"), "must never submit an edited draft");
        assert!(!calls(&b).contains("paste-buffer"), "must never re-paste");
        let emitted = events(&sink);
        assert!(emitted.iter().any(|e| e["type"] == "prompt_delivery"
            && e["request_id"] == "req-edited" && e["status"] == "unknown"));
        assert!(emitted.iter().any(|e| e["type"] == "turn_failed"));
        // Same request_id remains idempotent and cannot be replayed.
        assert!(!b.log.admit_input(&line).await.unwrap());

        // Composer still holds user's edited draft: next queued prompt must wait.
        b.record.ready = true;
        b.gate_poll = Instant::now() - Duration::from_secs(2);
        b.send_queued().await.unwrap();
        assert_eq!(b.queue.len(), 1, "must not overwrite user's edited draft");
        assert!(!calls(&b).contains("paste-buffer"));

        // Once composer is empty, next queued prompt drains.
        std::fs::write(&screen, "⏺ Ready\n────────────────\n❯ \n────────────────\n? for shortcuts").unwrap();
        b.gate_poll = Instant::now() - Duration::from_secs(2);
        b.send_queued().await.unwrap();
        assert!(b.queue.is_empty());
        assert_eq!(calls(&b).matches("paste-buffer").count(), 1);

        // Case 2: enter_attempted=true times out without sending another Enter.
        let temp2 = tempfile::tempdir().unwrap();
        let sink2 = Arc::new(Mutex::new(Vec::new()));
        let mut b2 = bridge(temp2.path(), sink2.clone()).await;
        let screen2 = shim(&b2);
        std::fs::write(&screen2, "⏺ Ready\n────────────────\n❯ review\n────────────────\n? for shortcuts").unwrap();
        b2.record.terminal = true;
        b2.record.ready = true;
        b2.record.session_id = "session".into();
        let line2 = json!({"type":"prompt","text":"review","request_id":"req-enter"}).to_string();
        assert!(b2.log.admit_input(&line2).await.unwrap());
        b2.record.pending_paste = Some(PendingPaste {
            generation: b2.record.generation.clone(),
            text: "review".into(),
            prompt: "review".into(),
            image_paths: vec![],
            images: vec![],
            files: vec![],
            request_id: Some("req-enter".into()),
            origin: None,
            enter_attempted: true,
            pasted_at_ms: now_ms().saturating_sub(PENDING_PASTE_TIMEOUT.as_millis() as u64 + 100),
        });
        b2.record.prompt_delivery = Some(json!({
            "request_id": "req-enter",
            "text": "review",
            "submitted_prompt": "review",
            "images": [],
            "files": []
        }));
        b2.resume_pending_paste().await.unwrap();
        assert!(b2.record.pending_paste.is_none());
        assert!(b2.record.prompt_delivery.is_none());
        assert!(!calls(&b2).contains("send-keys"), "must never repeat Enter after enter_attempted=true");
        assert!(!calls(&b2).contains("paste-buffer"));
        let emitted2 = events(&sink2);
        assert!(emitted2.iter().any(|e| e["type"] == "prompt_delivery"
            && e["request_id"] == "req-enter" && e["status"] == "unknown"));
        assert!(emitted2.iter().any(|e| e["type"] == "turn_failed"));

        // Case 3: submit_lost giving up also releases prompt_delivery and reports unknown.
        let temp3 = tempfile::tempdir().unwrap();
        let sink3 = Arc::new(Mutex::new(Vec::new()));
        let mut b3 = bridge(temp3.path(), sink3.clone()).await;
        let screen3 = shim(&b3);
        std::fs::write(&screen3, "⏺ Ready\n────────────────\n❯ \n────────────────\n? for shortcuts").unwrap();
        let line3 = json!({"type":"prompt","text":"lost","request_id":"req-lost"}).to_string();
        assert!(b3.log.admit_input(&line3).await.unwrap());
        b3.running = true;
        b3.record.ready = true;
        b3.record.submitted = Some("lost".into());
        b3.record.prompt_delivery = Some(json!({"request_id":"req-lost","submitted_prompt":"lost"}));
        b3.submit_lost().await.unwrap();
        assert!(b3.record.prompt_delivery.is_none(), "giving up must release the serial gate");
        assert!(events(&sink3).iter().any(|e| e["type"] == "prompt_delivery"
            && e["request_id"] == "req-lost" && e["status"] == "unknown"));
    }

    #[tokio::test]
    async fn digit_prefixed_prompt_pastes_and_submits_end_to_end() {
        let temp = tempfile::tempdir().unwrap();
        let sink = Arc::new(Mutex::new(Vec::new()));
        let mut b = bridge(temp.path(), sink.clone()).await;
        let calls_path = b.pane.bin.with_extension("calls");
        let screen = b.dir.join("screen");
        let buf = b.dir.join("buf");
        std::fs::write(&screen, "⏺ Ready\n────────────────\n❯ \n────────────────\n? for shortcuts").unwrap();
        std::fs::write(
            &b.pane.bin,
            format!(
                "#!/bin/sh\necho \"$*\" >> '{}'\ncase \"$*\" in\n*load-buffer*) cat > '{}' ;;\n*paste-buffer*) printf '⏺ Ready\\n────────────────\\n❯ %s\\n────────────────\\n? for shortcuts' \"$(cat '{}')\" > '{}' ;;\n*capture-pane*) cat '{}' ;;\nesac\ncase \"$*\" in *display-message*) printf '\\n2,2\\n' ;; esac\n",
                calls_path.display(),
                buf.display(),
                buf.display(),
                screen.display(),
                screen.display()
            ),
        )
        .unwrap();
        std::fs::set_permissions(&b.pane.bin, std::fs::Permissions::from_mode(0o700)).unwrap();
        queue_one(&mut b, "1/2");
        b.queue.front_mut().unwrap().3 = Some("digit-req".into());
        b.send_queued().await.unwrap();
        assert!(b.record.pending_paste.is_none(), "digit-prefixed prompt must confirm and submit immediately");
        assert!(b.running);
        assert_eq!(calls(&b).matches("paste-buffer").count(), 1);
        assert_eq!(calls(&b).matches("send-keys -t claude Enter").count(), 1);
    }

    #[tokio::test]
    async fn an_idle_pane_with_no_turn_does_not_repeat_an_unknown_paste() {
        let temp = tempfile::tempdir().unwrap();
        let sink = Arc::new(Mutex::new(Vec::new()));
        let mut b = bridge(temp.path(), sink.clone()).await;
        std::fs::write(
            shim(&b),
            "⏺ 提纲已经写好\n────────────────\n❯ \n────────────────\n  ⏵⏵ auto mode on (shift+tab to cycle)",
        )
        .unwrap();
        b.record.json_observation = true;
        b.record.screen_check = Some(lifecycle::Check::Submission);
        b.record.submitted = Some("可以，开始写全文".into());
        b.running = true;
        // First read primes the observation so the next one compares equal.
        b.observe_screen().await.unwrap();
        b.observer.stable_since = Instant::now() - Duration::from_secs(5);
        b.screen_poll = Instant::now() - Duration::from_secs(2);
        b.observe_screen().await.unwrap();
        assert!(!b.running, "a lost submission must not stay running");
        assert_eq!(b.record.submitted, None);
        assert!(b.queue.is_empty(), "an empty frame does not authorize another paste");
        assert!(events(&sink).iter().any(|e| e["type"] == "turn_failed"));
    }

    #[tokio::test]
    async fn lost_enter_with_text_stuck_at_home_retries_without_repasting() {
        let temp = tempfile::tempdir().unwrap();
        let sink = Arc::new(Mutex::new(Vec::new()));
        let mut b = bridge(temp.path(), sink.clone()).await;
        std::fs::write(
            shim(&b),
            "⏺ 提纲已经写好\n────────────────\n❯ 可以，开始写全文\n────────────────\n  ⏵⏵ auto mode on (shift+tab to cycle)",
        )
        .unwrap();
        b.record.terminal = true;
        b.record.ready = true;
        b.record.session_id = "session".into();
        b.record.json_observation = true;
        b.record.screen_check = Some(lifecycle::Check::Submission);
        b.record.submitted = Some("可以，开始写全文".into());
        b.running = true;
        b.observe_screen().await.unwrap();
        b.observer.stable_since = Instant::now() - Duration::from_secs(5);
        b.screen_poll = Instant::now() - Duration::from_secs(2);
        b.observe_screen().await.unwrap();
        assert!(!b.running);
        assert_eq!(b.record.submit_retry, 1);
        assert_eq!(b.queue.len(), 1);

        let held = std::fs::read_to_string(b.dir.join("screen")).unwrap();
        std::fs::write(b.dir.join("screen"), held.replace("可以，开始写全文", "")).unwrap();
        b.gate_poll = Instant::now() - Duration::from_secs(2);
        b.send_queued().await.unwrap();
        assert_eq!(b.queue.len(), 1, "a disappearing draft cannot authorize repasting");
        assert!(!calls(&b).contains("paste-buffer"));
        assert!(!calls(&b).contains("send-keys"));
        std::fs::write(b.dir.join("screen"), held).unwrap();
        b.gate_poll = Instant::now() - Duration::from_secs(2);
        b.send_queued().await.unwrap();
        let calls = calls(&b);
        assert!(!calls.contains("paste-buffer"), "do not double-paste held text: {calls}");
        assert!(calls.contains("send-keys -t claude Right"), "nudge cursor off home: {calls}");
        assert!(calls.contains("send-keys -t claude Enter"), "re-submit held text: {calls}");
        assert!(b.running);
        assert!(b.queue.is_empty());
        assert!(!events(&sink).iter().any(|e| e["type"] == "user_message"));
    }

    #[tokio::test]
    async fn tool_activity_never_republishes_old_screen_text_as_a_new_reply() {
        let temp = tempfile::tempdir().unwrap();
        let sink = Arc::new(Mutex::new(Vec::new()));
        let mut b = bridge(temp.path(), sink.clone()).await;
        let screen = temp.path().join("screen");
        std::fs::write(
            &b.pane.bin,
            format!("#!/bin/sh\ncat '{}'\n", screen.display()),
        )
        .unwrap();
        std::fs::set_permissions(&b.pane.bin, std::fs::Permissions::from_mode(0o700)).unwrap();
        std::fs::write(
            &screen,
            "⏺ 现在处理状态。\n✻ Thinking… (esc to interrupt)\n",
        )
        .unwrap();
        b.running = true;
        b.observe_screen().await.unwrap();
        assert!(!events(&sink).iter().any(|v| v["type"] == "assistant_delta" || v["type"] == "assistant_message"));
        b.observe_record(&json!({"type":"assistant","uuid":"message","message":{"content":[
            {"type":"text","text":"现在处理状态。"}, {"type":"tool_use","id":"call","name":"Bash","input":{"command":"true"}}]}})).await.unwrap();
        assert!(b.record.tool_seen_in_turn);
        let persisted: Record =
            serde_json::from_value(serde_json::to_value(&b.record).unwrap()).unwrap();
        assert!(
            persisted.tool_seen_in_turn,
            "reconnect preserves the tool boundary"
        );
        let before = events(&sink).len();
        std::fs::write(&screen, "⏺ 现在处理状态。\n\nSelecting In Progress tab and screenshotting\n✻ Thinking… (esc to interrupt)\n").unwrap();
        b.screen_poll = Instant::now() - Duration::from_secs(2);
        b.observe_screen().await.unwrap();
        assert!(
            !events(&sink)[before..]
                .iter()
                .any(|v| v["type"] == "assistant_message" || v["type"] == "assistant_delta")
        );
        b.observe_record(
            &json!({"type":"assistant","uuid":"next","message":{"content":[
            {"type":"text","text":"状态已更新。"}]}}),
        )
        .await
        .unwrap();
        assert!(
            events(&sink)[before..]
                .iter()
                .any(|v| v["type"] == "assistant_message"
                    && v["text"] == "状态已更新。"
                    && v["tmux_source"].is_string())
        );
        b.running = false;
        b.observed_turn().await.unwrap();
        assert!(
            !b.record.tool_seen_in_turn,
            "a new turn resets the tool boundary"
        );
    }

    #[tokio::test]
    async fn screen_cannot_extend_committed_prose_before_the_tool_record_arrives() {
        let temp = tempfile::tempdir().unwrap();
        let sink = Arc::new(Mutex::new(Vec::new()));
        let mut b = bridge(temp.path(), sink.clone()).await;
        let screen = temp.path().join("screen");
        std::fs::write(&b.pane.bin, format!("#!/bin/sh\ncat '{}'\n", screen.display())).unwrap();
        std::fs::set_permissions(&b.pane.bin, std::fs::Permissions::from_mode(0o700)).unwrap();
        b.running = true;
        b.observe_record(&json!({"type":"assistant","uuid":"prose","message":{"content":[
            {"type":"text","text":"现在处理状态。"}]}})).await.unwrap();
        let before = events(&sink).len();
        std::fs::write(&screen, "⏺ 现在处理状态。\n\nphantom tool progress\n✻ Thinking… (esc to interrupt)\n").unwrap();
        b.observe_screen().await.unwrap();
        assert!(!events(&sink)[before..].iter().any(|v| v["type"] == "assistant_message" || v["type"] == "assistant_delta"));
    }

    #[tokio::test]
    async fn missing_transcript_never_falls_back_to_screen_prose() {
        for available in [false, true] {
            let temp = tempfile::tempdir().unwrap();
            let sink = Arc::new(Mutex::new(Vec::new()));
            let mut b = bridge(temp.path(), sink.clone()).await;
            let screen =
                "⏺ final fallback\n────────────────────\n❯ \n────────────────────\n? for shortcuts";
            let path = temp.path().join("screen");
            std::fs::write(&path, screen).unwrap();
            std::fs::write(
                &b.pane.bin,
                format!("#!/bin/sh\ncat '{}'\n", path.display()),
            )
            .unwrap();
            std::fs::set_permissions(&b.pane.bin, std::fs::Permissions::from_mode(0o700)).unwrap();
            if available {
                let transcript = temp.path().join("transcript.jsonl");
                std::fs::write(&transcript, "").unwrap();
                b.record.transcript = Some(transcript);
            }
            b.running = true;
            b.record.turn_observed = true;
            b.record.tool_seen_in_turn = true;
            b.observer.screen = screen.into();
            b.observer.stable_since = Instant::now() - Duration::from_secs(2);
            b.observe_screen().await.unwrap();
            assert_eq!(
                events(&sink).iter().any(|v| v["text"] == "final fallback"),
                false
            );
            assert!(!b.running);
        }
    }

    #[tokio::test]
    async fn compaction_is_one_notice_without_changing_idle_or_foreground_state() {
        let summary = "This session is being continued from a previous conversation that ran out of context. The summary below covers the earlier portion of the conversation.\n\nSummary:\nEarlier task facts.";
        for (running, marked, meta, array) in [
            (false, true, false, false), (true, true, true, true),
            (false, false, false, true), (true, false, false, false),
        ] {
            let temp = tempfile::tempdir().unwrap();
            let sink = Arc::new(Mutex::new(Vec::new()));
            let mut b = bridge(temp.path(), sink.clone()).await;
            b.running = running;
            b.record.turn_item = Some("foreground".into());
            b.record.text_blocks = vec![("block".into(), "existing reply".into())];
            b.record.submitted = running.then(|| "actual user prompt".into());
            let content = if array { json!([{"type":"text","text":summary}]) } else { json!(summary) };
            let record = json!({"type":"user","uuid":"summary","isCompactSummary":marked,
                "isMeta":meta,"sessionId":b.record.session_id,"message":{"content":content}});
            b.observe_record(&record).await.unwrap();
            b.observe_record(&record).await.unwrap();
            let output = events(&sink);
            assert_eq!(output.len(), 2, "summary replay is idempotent");
            assert_eq!(output[0]["type"], "context_compacted");
            assert_eq!(output[1]["type"], "notice");
            assert_eq!(output[1]["message"], compaction::NOTICE);
            assert!(!output.iter().any(|e| e["type"] == "user_message" || e["type"] == "turn_started"));
            assert_eq!(b.running, running);
            assert_eq!(b.record.turn_item.as_deref(), Some("foreground"));
            assert_eq!(b.record.text_blocks[0].1, "existing reply");
            assert_eq!(b.record.submitted.as_deref(), running.then_some("actual user prompt"));
            assert!(!b.record.turn_observed);
        }
    }

    #[tokio::test]
    async fn marked_compaction_is_scoped_and_literal_submissions_stay_user_input() {
        let temp = tempfile::tempdir().unwrap();
        let sink = Arc::new(Mutex::new(Vec::new()));
        let mut b = bridge(temp.path(), sink.clone()).await;
        let record = json!({"type":"user","uuid":"summary","isCompactSummary":true,
            "message":{"content":"Provider summary with a different envelope"}});
        for extra in [json!({"sessionId":"another-pane"}), json!({"isSidechain":true}), json!({"parent_tool_use_id":"parent"})] {
            let mut other = record.clone();
            for (key, value) in extra.as_object().unwrap() { other[key] = value.clone(); }
            b.observe_record(&other).await.unwrap();
        }
        assert!(events(&sink).is_empty());
        b.observe_record(&record).await.unwrap();
        assert_eq!(events(&sink)[1]["message"], compaction::NOTICE);
        sink.lock().unwrap().clear();
        let prompt = "This session is being continued from a previous conversation that ran out of context. The summary below covers the earlier portion of the conversation.\nSummary:\nExample pasted by user.";
        b.record.submitted = Some(prompt.into());
        b.observe_record(&json!({"type":"user","uuid":"literal","message":{"content":prompt}})).await.unwrap();
        assert!(events(&sink).is_empty(), "the panel already emitted its submitted prompt");
        b.record.submitted = None;
        b.observe_record(&json!({"type":"user","uuid":"question","message":{"content":format!("Explain this:\n{prompt}")}})).await.unwrap();
        assert!(events(&sink).iter().any(|e| e["type"] == "user_message"));
        sink.lock().unwrap().clear();
        b.observe_record(&json!({"type":"user","uuid":"image","message":{"content":[
            {"type":"text","text":prompt}, {"type":"image","source":{}}
        ]}})).await.unwrap();
        assert!(events(&sink).iter().any(|e| e["type"] == "user_message"));
        assert!(!events(&sink).iter().any(|e| e["type"] == "context_compacted"));
    }

    #[tokio::test]
    async fn task_deliveries_are_not_prompts_or_foreground_turn_boundaries() {
        for (running, meta, array) in [(false, false, false), (true, false, true), (true, true, false)] {
            let temp = tempfile::tempdir().unwrap();
            let sink = Arc::new(Mutex::new(Vec::new()));
            let mut b = bridge(temp.path(), sink.clone()).await;
            b.running = running;
            b.record.turn_item = Some("foreground".into());
            b.record.text_blocks = vec![("block".into(), "existing reply".into())];
            b.record.submitted = running.then(|| "actual user prompt".into());
            let prompt = "<task-notification><task-id>task-1</task-id><status>completed</status><summary>Render finished</summary></task-notification>";
            let content = if array {
                json!([{"type":"text","text":prompt},
                    {"type":"tool_result","tool_use_id":"foreground-tool","content":"tool output"}])
            } else { json!(prompt) };
            let record = json!({"type":"user","uuid":"delivery","isMeta":meta,
                "sessionId":b.record.session_id,"message":{"content":content}});
            b.observe_record(&record).await.unwrap();
            b.observe_record(&record).await.unwrap();
            let output = events(&sink);
            assert_eq!(output.len(), if array { 2 } else { 1 }, "delivery replay is idempotent");
            assert_eq!(output[0]["type"], "notice");
            assert_eq!(output[0]["message"], "Background task completed: Render finished");
            assert_eq!(output[0]["task_id"], "task-1");
            if array {
                assert_eq!(output[1]["type"], "tool_completed");
                assert_eq!(output[1]["call_id"], "foreground-tool");
            }
            assert_eq!(b.running, running);
            assert_eq!(b.record.turn_item.as_deref(), Some("foreground"));
            assert_eq!(b.record.text_blocks[0].1, "existing reply");
            assert_eq!(b.record.submitted.as_deref(), running.then_some("actual user prompt"));
            assert!(!b.record.turn_observed);
        }
    }

    #[tokio::test]
    async fn notification_scope_and_literal_submissions_are_preserved() {
        let temp = tempfile::tempdir().unwrap();
        let sink = Arc::new(Mutex::new(Vec::new()));
        let mut b = bridge(temp.path(), sink.clone()).await;
        let prompt = "<task-notification><task-id>t</task-id><status>failed</status><summary>Failure</summary></task-notification>";
        let record = json!({"type":"user","uuid":"delivery","message":{"content":prompt}});
        for extra in [json!({"sessionId":"another-pane"}), json!({"isSidechain":true}), json!({"parent_tool_use_id":"parent"})] {
            let mut other = record.clone();
            for (key, value) in extra.as_object().unwrap() { other[key] = value.clone(); }
            b.observe_record(&other).await.unwrap();
        }
        b.record.submitted = Some(prompt.into());
        b.observe_record(&record).await.unwrap();
        assert!(events(&sink).is_empty());
        b.record.submitted = None;
        b.seen.insert("transcript:delivery".into());
        b.observe_record(&record).await.unwrap();
        assert!(events(&sink).is_empty(), "old raw deliveries are not appended again");
        b.observe_record(&json!({"type":"user","uuid":"real-user",
            "message":{"content":format!("Explain this record:\n{prompt}")}})).await.unwrap();
        assert!(events(&sink).iter().any(|e| e["type"] == "user_message"));
    }

    #[tokio::test]
    async fn usage_is_observed_once_from_this_panes_transcript_without_terminal_input() {
        let temp = tempfile::tempdir().unwrap();
        let sink = Arc::new(Mutex::new(Vec::new()));
        let mut b = bridge(temp.path(), sink.clone()).await;
        let record = json!({"type":"assistant","uuid":"usage-record","sessionId":b.record.session_id,
            "message":{"model":"claude-opus-5-5","usage":{"input_tokens":100,"cache_read_input_tokens":2000,"cache_creation_input_tokens":300},"content":[]}});
        b.observe_record(&record).await.unwrap();
        b.observe_record(&record).await.unwrap();
        let output = events(&sink);
        let usage: Vec<_> = output
            .iter()
            .filter(|e| e["type"] == "context_usage")
            .collect();
        assert_eq!(usage.len(), 1);
        assert_eq!(usage[0]["used_tokens"], 2400);
        assert!(usage[0].get("context_window").is_none());
        assert!(
            !b.pane.bin.exists(),
            "no terminal command or Claude process is needed"
        );
    }
    #[tokio::test]
    async fn local_picker_commands_do_not_become_prompts_or_model_turns() {
        let temp = tempfile::tempdir().unwrap();
        let sink = Arc::new(Mutex::new(Vec::new()));
        let mut b = bridge(temp.path(), sink.clone()).await;
        for (index, text) in [
            "<command-name>/model</command-name>\n<command-message>model</command-message>",
            "<local-command-stdout>Set model to Sonnet</local-command-stdout>",
            "<local-command-stderr>Switch refused</local-command-stderr>",
        ]
        .iter()
        .enumerate()
        {
            b.observe_record(&json!({"type":"user","uuid":format!("local-{index}"),
                "message":{"content":text}}))
                .await
                .unwrap();
        }
        assert!(!b.running);
        assert!(events(&sink).is_empty());
        b.observe_record(&json!({"type":"user","uuid":"real-prompt",
            "message":{"content":"Explain the <command-name> tag"}}))
            .await
            .unwrap();
        assert!(b.running);
        assert!(events(&sink).iter().any(|e| e["type"] == "user_message"));
    }

    #[tokio::test]
    async fn complete_records_replace_previews_and_preserve_tool_identity() {
        let temp = tempfile::tempdir().unwrap();
        let sink = Arc::new(Mutex::new(Vec::new()));
        let mut b = bridge(temp.path(), sink.clone()).await;
        b.running = true;
        b.record.turn_item = Some("turn".into());
        b.publish_text("wrapped preview".into(), false)
            .await
            .unwrap();
        let record = json!({"type":"assistant","uuid":"message","sessionId":b.record.session_id,
            "message":{"content":[{"type":"text","text":"complete unwrapped text"},
                {"type":"tool_use","id":"tool-1","name":"Bash","input":{"command":"false"}}]}});
        b.observe_record(&record).await.unwrap();
        b.observe_record(&record).await.unwrap();
        b.observe_record(&json!({"type":"user","uuid":"result","message":{"content":[
            {"type":"tool_result","tool_use_id":"tool-1","is_error":true,"content":"failed"}]}}))
            .await
            .unwrap();
        assert_eq!(b.messages["turn"], "complete unwrapped text");
        let output = events(&sink);
        assert_eq!(
            output
                .iter()
                .filter(|v| v["type"] == "tool_requested")
                .count(),
            1
        );
        let tool = output
            .iter()
            .find(|v| v["type"] == "tool_completed")
            .unwrap();
        assert_eq!(tool["name"], "Bash");
        assert_eq!(tool["success"], false);
        let count = output.len();
        for extra in [
            json!({"sessionId":"another-pane"}),
            json!({"isSidechain":true}),
            json!({"parent_tool_use_id":"parent"}),
        ] {
            let mut v = record.clone();
            for (k, value) in extra.as_object().unwrap() {
                v[k] = value.clone();
            }
            b.observe_record(&v).await.unwrap();
        }
        assert_eq!(
            events(&sink).len(),
            count,
            "other conversations and subagents must not leak"
        );
    }

    #[tokio::test]
    async fn partial_jsonl_writes_are_retried_without_duplicating_the_prompt() {
        let temp = tempfile::tempdir().unwrap();
        let sink = Arc::new(Mutex::new(Vec::new()));
        let mut b = bridge(temp.path(), sink.clone()).await;
        let path = temp.path().join("transcript.jsonl");
        b.record.transcript = Some(path.clone());
        b.record.submitted = Some("literal prompt".into());
        let line = json!({"type":"user","uuid":"prompt","sessionId":b.record.session_id,"message":{"content":"literal prompt"}}).to_string();
        std::fs::write(&path, &line).unwrap();
        b.transcript().await.unwrap();
        assert_eq!(b.record.transcript_offset, 0);
        std::fs::write(&path, format!("{line}\n")).unwrap();
        b.transcript().await.unwrap();
        assert_eq!(b.record.transcript_offset, line.len() as u64 + 1);
        b.transcript().await.unwrap();
        assert!(events(&sink).is_empty());
    }

    #[tokio::test]
    async fn stale_idle_composer_cannot_complete_an_unobserved_turn() {
        let temp = tempfile::tempdir().unwrap();
        let sink = Arc::new(Mutex::new(Vec::new()));
        let mut b = bridge(temp.path(), sink.clone()).await;
        std::fs::write(
            &b.pane.bin,
            "#!/bin/sh\nprintf '────────────────────\\n❯ \\n────────────────────\\n'\n",
        )
        .unwrap();
        std::fs::set_permissions(&b.pane.bin, std::fs::Permissions::from_mode(0o700)).unwrap();
        b.running = true;
        b.record.submitted = Some("prompt waiting for the TUI".into());
        b.observe_screen().await.unwrap();
        b.screen_poll = Instant::now() - Duration::from_secs(2);
        b.observer.stable_since = Instant::now() - Duration::from_secs(2);
        b.observe_screen().await.unwrap();
        assert!(b.running);
        assert!(!events(&sink).iter().any(|e| e["type"] == "turn_completed"));
        b.record.turn_observed = true;
        b.screen_poll = Instant::now() - Duration::from_secs(2);
        b.observe_screen().await.unwrap();
        assert!(!b.running);
        assert_eq!(
            events(&sink)
                .iter()
                .filter(|e| e["type"] == "turn_completed")
                .count(),
            1
        );
    }

    #[tokio::test]
    async fn background_work_survives_turn_end_and_reconnect_without_reopening_a_turn() {
        let temp = tempfile::tempdir().unwrap();
        let sink = Arc::new(Mutex::new(Vec::new()));
        let mut b = bridge(temp.path(), sink.clone()).await;
        let screen_path = temp.path().join("screen");
        std::fs::write(&b.pane.bin, format!("#!/bin/sh\ncat '{}'\n", screen_path.display())).unwrap();
        std::fs::set_permissions(&b.pane.bin, std::fs::Permissions::from_mode(0o700)).unwrap();
        let screen = "⏺ Still rendering.\n────────────────────\n❯ \n────────────────────\n⏵⏵ auto mode on · 1 shell · ↓ to manage";
        std::fs::write(&screen_path, screen).unwrap();
        b.running = true;
        b.record.turn_observed = true;
        b.record.tool_seen_in_turn = true;
        b.observer.screen = screen.into();
        b.observer.stable_since = Instant::now() - Duration::from_secs(2);
        b.screen_poll = Instant::now() - Duration::from_secs(2);
        b.observe_screen().await.unwrap();
        assert!(!b.running, "the foreground turn must finish so input is usable");
        assert!(events(&sink).iter().any(|e| e["type"] == "turn_completed" && e["background"] == true));

        b.observer.background = None; // A new bridge must recheck the live pane.
        b.screen_poll = Instant::now() - Duration::from_secs(2);
        b.observe_screen().await.unwrap();
        assert!(events(&sink).iter().any(|e| e["type"] == "background_started"));
        let count = events(&sink).len();
        b.screen_poll = Instant::now() - Duration::from_secs(2);
        b.observe_screen().await.unwrap();
        assert_eq!(events(&sink).len(), count, "unchanged polling does not emit events");

        // A task completing during a foreground reply must not mark it done.
        b.running = true;
        let busy = "✻ Thinking… (esc to interrupt)\n────────────────────\n❯ \n────────────────────\n? for shortcuts";
        std::fs::write(&screen_path, busy).unwrap();
        b.screen_poll = Instant::now() - Duration::from_secs(2);
        b.observe_screen().await.unwrap();
        assert!(b.running);
        assert!(!events(&sink).iter().any(|e| e["type"] == "background_cleared"));

        let done = screen.replace(" · 1 shell · ↓ to manage", "");
        std::fs::write(&screen_path, &done).unwrap();
        b.observer.screen = done;
        b.observer.stable_since = Instant::now() - Duration::from_secs(2);
        b.screen_poll = Instant::now() - Duration::from_secs(2);
        b.observe_screen().await.unwrap();
        assert!(!b.running);
        assert_eq!(events(&sink).iter().filter(|e| e["type"] == "background_cleared").count(), 1);
        assert_eq!(events(&sink).iter().filter(|e| e["type"] == "turn_started").count(), 0);
    }

    #[test]
    fn old_records_do_not_claim_lifecycle_hooks_their_process_never_loaded() {
        assert!(Record::default().terminal);
        let old: Record =
            serde_json::from_value(json!({"session_id":"old","generation":"old"})).unwrap();
        assert!(!old.terminal);
        assert!(!old.json_observation);
    }

    #[test]
    fn hashed_project_lookup_never_chooses_a_newer_or_ambiguous_session() {
        let temp = tempfile::tempdir().unwrap();
        for name in ["hashed-project", "other-project"] {
            std::fs::create_dir(temp.path().join(name)).unwrap();
        }
        let own = temp.path().join("hashed-project/own.jsonl");
        std::fs::write(&own, "").unwrap();
        std::fs::write(temp.path().join("other-project/newest.jsonl"), "").unwrap();
        assert_eq!(find_transcript(temp.path(), "own"), Some(own));
        assert_eq!(find_transcript(temp.path(), "missing"), None);
        std::fs::write(temp.path().join("other-project/own.jsonl"), "").unwrap();
        assert_eq!(find_transcript(temp.path(), "own"), None);
    }
}
