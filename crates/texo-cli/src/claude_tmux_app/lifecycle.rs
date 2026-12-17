//! Passive JSON evidence narrows terminal reads to transitions and input guards.
//! Stop hooks can be blocked by another user hook, so they request a composer
//! check rather than declaring the foreground turn complete on their own.
use super::*;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub(super) enum Check {
    Startup,
    Submission,
    Settle,
    LocalCommand,
}

pub(super) const EVENTS: &[&str] = &[
    "SessionStart",
    "UserPromptSubmit",
    "Stop",
    "StopFailure",
    "SessionEnd",
    "Notification",
    "SubagentStop",
];

/// Capture before the synchronous hook returns, not when the bridge eventually
/// drains its queue: by then the first real assistant reply may already exist.
/// A partial final record belongs to that prefix too; retain its byte boundary
/// and discard only its eventual remainder, preserving the first live reply.
fn transcript_boundary(path: &Path) -> std::io::Result<(u64, bool)> {
    use std::io::{Read, Seek, SeekFrom};
    let mut file = std::fs::File::open(path)?;
    let end = file.metadata()?.len();
    if end == 0 { return Ok((0, false)); }
    file.seek(SeekFrom::Start(end - 1))?;
    let mut last = [0];
    file.read_exact(&mut last)?;
    Ok((end, last[0] != b'\n'))
}

pub(super) fn stamp_submit_boundary(value: &mut Value) {
    if value["hook_event_name"] == "UserPromptSubmit" && text(value, "agent_id").is_empty()
        && let Some(path) = value["transcript_path"].as_str()
        && let Ok((offset, partial)) = transcript_boundary(Path::new(path))
    {
        value["texo_transcript_offset"] = json!(offset);
        value["texo_transcript_partial"] = json!(partial);
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub(super) struct Background {
    tasks: HashSet<String>,
    crons: HashSet<String>,
}

impl Background {
    fn from_hook(value: &Value) -> Option<Self> {
        fn ids(value: &Value) -> Option<HashSet<String>> {
            value
                .as_array()?
                .iter()
                .map(|task| {
                    task["id"]
                        .as_str()
                        .filter(|s| !s.is_empty())
                        .map(str::to_owned)
                })
                .collect()
        }
        Some(Self {
            tasks: ids(&value["background_tasks"])?,
            crons: ids(&value["session_crons"])?,
        })
    }

    pub(super) fn active(&self) -> bool {
        !self.tasks.is_empty() || !self.crons.is_empty()
    }
}

impl Bridge {
    pub(super) async fn observe_lifecycle(&mut self, _id: &str, value: &Value) -> Result<()> {
        let event = text(value, "hook_event_name");
        if !EVENTS.contains(&event.as_str()) {
            return Ok(());
        }
        let subagent = !text(value, "agent_id").is_empty();
        if subagent && event != "SubagentStop" {
            return Ok(());
        }
        if !subagent {
            if let Some(path) = value["transcript_path"].as_str().filter(|s| !s.is_empty()) {
                self.record.transcript = Some(path.into());
            }
            if let Some(model) = value["model"].as_str() {
                self.record.model = Some(model.into());
            }
        }
        match event.as_str() {
            "SessionStart" => {
                self.home_trust_ready().await?;
                self.record.ready = false;
                self.record.screen_check = Some(Check::Startup);
                self.selection().await?;
            }
            "UserPromptSubmit" => {
                let first_fork_prompt = self.record.fork_pending_prompt;
                if first_fork_prompt {
                    let offset = value["texo_transcript_offset"].as_u64().filter(|offset|
                        self.record.transcript.as_ref().and_then(|path| std::fs::metadata(path).ok())
                            .is_some_and(|metadata| *offset <= metadata.len()));
                    let Some(offset) = offset else {
                        self.emit(None, "protocol_error", json!({"message":
                            "Forked session reply has not synchronized; check this turn's result in the Claude terminal."})).await?;
                        return self.save();
                    };
                    self.record.transcript_offset = offset;
                    self.record.fork_skip_partial = value["texo_transcript_partial"] == true;
                    self.record.fork_pending_prompt = false;
                }
                // Confirm only the original submitted payload. Other chat text
                // still comes from JSONL; retain submitted to deduplicate it.
                self.confirm_team_delivery(_id,&text(value,"prompt")).await?;
                let prompt = text(value, "prompt");
                let delivered = self.confirm_prompt_delivery(format!("{_id}:user"), &prompt).await?;
                if first_fork_prompt {
                    // Native TUI input has no panel delivery ID. Its user record
                    // may be inside the hook's prefix; publish the real receipt.
                    if !delivered && self.record.submitted.is_none() {
                        self.emit(Some(format!("{_id}:user")), "user_message", json!({"text":prompt})).await?;
                    }
                    self.record.submitted = Some(prompt);
                }
                self.observed_turn().await?;
                self.record.ready = true;
                self.record.screen_check = Some(Check::Submission);
            }
            "Stop" | "StopFailure" => {
                self.record.turn_observed |= self.running;
                self.record.screen_check = Some(Check::Settle);
                if event == "StopFailure" {
                    let error = ["error_details", "error", "last_assistant_message"]
                        .iter()
                        .map(|key| text(value, key))
                        .find(|s| !s.is_empty())
                        .unwrap_or_else(|| "Claude Code turn failed".into());
                    self.record.turn_error = Some(error);
                }
                self.update_background(value).await?;
            }
            "SubagentStop" => {
                // These arrays describe the parent session. Never finish its
                // foreground turn or copy the subagent's last message into chat.
                self.update_background(value).await?;
            }
            "Notification" if value["notification_type"] == "idle_prompt" => {
                self.record.screen_check = Some(Check::Settle);
            }
            "SessionEnd" => {
                self.record.ready = false;
                self.record.screen_check = None;
            }
            _ => {}
        }
        self.save()
    }

    async fn update_background(&mut self, value: &Value) -> Result<()> {
        let Some(snapshot) = Background::from_hook(value) else {
            return Ok(());
        };
        self.record.background_work = Some(snapshot);
        self.publish_background().await
    }

    pub(super) async fn background_notification(
        &mut self,
        task_id: &str,
        status: &str,
    ) -> Result<()> {
        if matches!(
            status,
            "completed" | "failed" | "killed" | "stopped" | "cancelled"
        ) && let Some(background) = &mut self.record.background_work
            && background.tasks.remove(task_id)
        {
            self.publish_background().await?;
        }
        Ok(())
    }

    async fn publish_background(&mut self) -> Result<()> {
        let Some(active) = self.record.background_work.as_ref().map(Background::active) else {
            return Ok(());
        };
        if active && self.observer.background != Some(true) {
            self.emit(None, "background_started", json!({})).await?;
        } else if !active && self.observer.background == Some(true) {
            self.emit(None, "background_cleared", json!({})).await?;
        }
        self.observer.background = Some(active);
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::{Arc, Mutex};

    fn events(sink: &Arc<Mutex<Vec<String>>>) -> Vec<Value> {
        sink.lock()
            .unwrap()
            .iter()
            .map(|s| serde_json::from_str(s).unwrap())
            .collect()
    }

    #[test]
    fn submit_boundary_marks_partial_history_and_excludes_later_generation() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("transcript.jsonl");
        let prefix = "{\"type\":\"user\"}\n";
        std::fs::write(&path, format!("{prefix}{}", "x".repeat(9000))).unwrap();
        let mut hook = json!({"hook_event_name":"UserPromptSubmit","transcript_path":path});
        stamp_submit_boundary(&mut hook);
        assert_eq!(hook["texo_transcript_offset"], prefix.len() + 9000);
        assert_eq!(hook["texo_transcript_partial"], true);
        std::fs::write(&path, format!("{prefix}{{\"type\":\"assistant\"}}\n")).unwrap();
        assert_eq!(hook["texo_transcript_offset"], prefix.len() + 9000, "a delayed bridge keeps the original boundary");
        for content in ["", "partial", "complete\n"] {
            std::fs::write(&path, content).unwrap();
            assert_eq!(transcript_boundary(&path).unwrap(), (content.len() as u64, !content.is_empty() && !content.ends_with('\n')));
        }
        let mut subagent = json!({"hook_event_name":"UserPromptSubmit","agent_id":"child","transcript_path":path});
        stamp_submit_boundary(&mut subagent);
        assert!(subagent.get("texo_transcript_offset").is_none());
    }

    #[tokio::test]
    async fn fork_native_input_requires_a_boundary_and_does_not_republish_its_user_record() {
        let dir = tempfile::tempdir().unwrap();
        let sink = Arc::new(Mutex::new(Vec::new()));
        let mut b = observe::tests::bridge(dir.path(), sink.clone()).await;
        let path = dir.path().join("transcript.jsonl");
        let user = json!({"type":"user","uuid":"native-user","message":{"content":"from TUI"}});
        let history = format!("{user}\n{{\"type\":\"user\",\"uuid\":\"old-tail\",\"message\":{{\"content\":\"继承\"}}}}\n");
        let split = history.find("继承").unwrap() + 1;
        std::fs::write(&path, &history.as_bytes()[..split]).unwrap();
        b.record.fork_pending_prompt = true;
        b.record.json_observation = true;
        let mut hook = json!({"hook_event_name":"UserPromptSubmit","transcript_path":path,"prompt":"from TUI"});
        b.observe_lifecycle("native-submit", &hook).await.unwrap();
        assert!(b.record.fork_pending_prompt && !b.running);
        assert!(!events(&sink).iter().any(|e| e["type"] == "user_message"));
        stamp_submit_boundary(&mut hook);
        let reply = json!({"type":"assistant","uuid":"live-reply","message":{"content":[{"type":"text","text":"live reply"}]}});
        std::fs::write(&path, format!("{history}{reply}\n")).unwrap();
        b.observe_lifecycle("native-submit", &hook).await.unwrap();
        b.save().unwrap();
        b.record = serde_json::from_slice(&std::fs::read(b.dir.join(RECORD)).unwrap()).unwrap();
        b.transcript().await.unwrap();
        assert!(!b.record.fork_pending_prompt && b.running);
        assert_eq!(events(&sink).iter().filter(|e| e["type"] == "user_message" && e["text"] == "from TUI").count(), 1);
        assert!(!events(&sink).iter().any(|e| e["text"] == "继承"));
        assert!(events(&sink).iter().any(|e| e["type"] == "assistant_message" && e["text"] == "live reply"));
    }

    #[tokio::test]
    async fn ordinary_generation_and_idle_do_not_read_the_terminal() {
        let dir = tempfile::tempdir().unwrap();
        let sink = Arc::new(Mutex::new(Vec::new()));
        let mut bridge = observe::tests::bridge(dir.path(), sink.clone()).await;
        bridge.record.json_observation = true;
        // Any terminal read would return this error instead of a normal frame.
        std::fs::write(
            &bridge.pane.bin,
            "#!/bin/sh\necho read >> \"$0.calls\"\nexit 1\n",
        )
        .unwrap();
        std::fs::set_permissions(&bridge.pane.bin, std::fs::Permissions::from_mode(0o700)).unwrap();
        bridge.observe_screen().await.unwrap();
        bridge
            .observe_lifecycle(
                "submit",
                &json!({"hook_event_name":"UserPromptSubmit","prompt":"fixture"}),
            )
            .await
            .unwrap();
        bridge.record.screen_check = None; // Submission was acknowledged by the live busy composer.
        bridge.observe_screen().await.unwrap();
        assert!(bridge.running);
        assert!(!bridge.pane.bin.with_extension("calls").exists());
        assert!(!events(&sink).iter().any(|e| e["type"] == "user_message"));
        bridge.queue.push_back(("next".into(), vec![], vec![], None, None));
        bridge.observe_screen().await.unwrap();
        assert!(
            bridge.pane.bin.with_extension("calls").exists(),
            "new input must guard the live composer"
        );
    }

    #[tokio::test]
    async fn stop_requests_confirmation_and_cannot_finish_a_continuing_user_hook() {
        let dir = tempfile::tempdir().unwrap();
        let sink = Arc::new(Mutex::new(Vec::new()));
        let mut b = observe::tests::bridge(dir.path(), sink.clone()).await;
        b.record.json_observation = true;
        b.observe_lifecycle("submit", &json!({"hook_event_name":"UserPromptSubmit"}))
            .await
            .unwrap();
        b.observe_lifecycle(
            "stop",
            &json!({"hook_event_name":"Stop","background_tasks":[],"session_crons":[]}),
        )
        .await
        .unwrap();
        assert!(b.running && b.record.screen_check.is_some());
        std::fs::write(&b.pane.bin, "#!/bin/sh\nprintf '✻ Thinking… (esc to interrupt)\\n────────────────────\\n❯ \\n────────────────────\\n'\n").unwrap();
        std::fs::set_permissions(&b.pane.bin, std::fs::Permissions::from_mode(0o700)).unwrap();
        b.observe_screen().await.unwrap();
        assert!(b.running, "another Stop hook may continue the turn");
        assert!(!events(&sink).iter().any(|e| e["type"] == "turn_completed"));
        let saved: Record =
            serde_json::from_slice(&std::fs::read(b.dir.join(RECORD)).unwrap()).unwrap();
        assert!(saved.json_observation && saved.screen_check.is_some());
    }

    #[tokio::test]
    async fn background_json_survives_reconnect_and_notifications_preserve_crons() {
        let dir = tempfile::tempdir().unwrap();
        let sink = Arc::new(Mutex::new(Vec::new()));
        let mut b = observe::tests::bridge(dir.path(), sink.clone()).await;
        b.running = true;
        b.observe_lifecycle("stop", &json!({"hook_event_name":"Stop","background_tasks":[{"id":"task-1"}],"session_crons":[{"id":"cron-1"}]})).await.unwrap();
        b.record = serde_json::from_slice(&std::fs::read(b.dir.join(RECORD)).unwrap()).unwrap();
        b.background_notification("unrelated", "completed")
            .await
            .unwrap();
        b.background_notification("task-1", "running")
            .await
            .unwrap();
        b.background_notification("task-1", "completed")
            .await
            .unwrap();
        assert!(b.record.background_work.as_ref().unwrap().active());
        assert!(b.running);
        b.observe_lifecycle("subagent", &json!({"hook_event_name":"SubagentStop","agent_id":"child","background_tasks":[],"session_crons":[],"last_assistant_message":"must not leak"})).await.unwrap();
        assert!(b.running);
        assert_eq!(
            events(&sink)
                .iter()
                .filter(|e| e["type"] == "background_cleared")
                .count(),
            1
        );
        assert!(
            !events(&sink)
                .iter()
                .any(|e| e["type"] == "assistant_message" || e["type"] == "turn_completed")
        );
        b.observe_lifecycle(
            "partial",
            &json!({"hook_event_name":"Stop","background_tasks":[]}),
        )
        .await
        .unwrap();
        assert!(!b.record.background_work.as_ref().unwrap().active());
    }

    #[tokio::test]
    async fn other_sessions_and_subagent_turns_cannot_finish_the_foreground() {
        let dir = tempfile::tempdir().unwrap();
        let mut b = observe::tests::bridge(dir.path(), Arc::new(Mutex::new(Vec::new()))).await;
        b.record.json_observation = true;
        b.record.json_interactions = true;
        b.record.session_id = uuid();
        b.running = true;
        private_dir(&b.run_dir().join("queue")).unwrap();
        write_json(
            &b.run_dir().join("queue/1.json"),
            &json!({"hook_event_name":"Stop","session_id":"another"}),
        )
        .unwrap();
        write_json(
            &b.run_dir().join("queue/2.json"),
            &json!({"hook_event_name":"Stop","session_id":b.record.session_id,"agent_id":"child"}),
        )
        .unwrap();
        b.drain_hooks().await.unwrap();
        assert!(b.running && b.record.screen_check.is_none());
    }

    #[tokio::test]
    async fn late_jsonl_flush_updates_the_finished_reply_without_reopening_the_turn() {
        let dir = tempfile::tempdir().unwrap();
        let sink = Arc::new(Mutex::new(Vec::new()));
        let mut b = observe::tests::bridge(dir.path(), sink.clone()).await;
        b.record.json_observation = true;
        b.record.turn_item = Some("finished-item".into());
        b.observe_record(&json!({"type":"assistant","uuid":"late","message":{"content":[{"type":"text","text":"Final JSONL text"}]}})).await.unwrap();
        assert!(!b.running);
        assert!(
            events(&sink)
                .iter()
                .any(|e| e["type"] == "assistant_message" && e["item"] == "finished-item")
        );
        assert!(!events(&sink).iter().any(|e| e["type"] == "turn_started"));
        b.observe_lifecycle(
            "failure",
            &json!({"hook_event_name":"StopFailure","error_details":"retained error"}),
        )
        .await
        .unwrap();
        let saved: Record =
            serde_json::from_slice(&std::fs::read(b.dir.join(RECORD)).unwrap()).unwrap();
        assert_eq!(saved.turn_error.as_deref(), Some("retained error"));
    }
}

#[cfg(test)]
mod team_mail_tests {
    use super::*;
    #[tokio::test]
    async fn actual_json_hook_route_records_team_receipt_before_the_turn() {
        let dir=tempfile::tempdir().unwrap();let sink=std::sync::Arc::new(std::sync::Mutex::new(Vec::new()));
        let mut bridge=observe::tests::bridge(dir.path(),sink.clone()).await;
        bridge.record.json_observation=true;bridge.record.json_interactions=true;bridge.record.session_id="native-fixture".into();
        bridge.record.team_delivery=Some(json!({"request_id":"team-one","text":"member message"}));bridge.record.submitted=Some("member message".into());
        let queue=bridge.run_dir().join("queue");std::fs::create_dir_all(&queue).unwrap();std::fs::create_dir_all(bridge.run_dir().join("pending")).unwrap();
        write_json(&queue.join("team-hook.json"),&json!({"hook_event_name":"UserPromptSubmit","session_id":"native-fixture","prompt":"member message"})).unwrap();
        bridge.drain_hooks().await.unwrap();
        let events=sink.lock().unwrap().iter().map(|line|serde_json::from_str::<Value>(line).unwrap()).collect::<Vec<_>>();
        assert_eq!(events.iter().filter(|e|e["type"]=="agent_message").count(),1);
        assert!(!events.iter().any(|e|e["type"]=="user_message"));assert!(bridge.record.team_delivery.is_none());
        let anchor=events.iter().position(|e|e["type"]=="agent_message").unwrap();let turn=events.iter().position(|e|e["type"]=="turn_started").unwrap();assert!(anchor<turn);
    }
}
