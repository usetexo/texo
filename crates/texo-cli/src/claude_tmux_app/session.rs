//! Bind only the live pane's Claude-generated UUID, never a newest-project file.
use super::*;

#[derive(Default)]
pub(super) struct Discovery {
    poll: Option<Instant>,
    process: Option<(u32, String)>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct PidRecord {
    pid: u32,
    session_id: String,
    cwd: PathBuf,
    proc_start: String,
    kind: String,
}

fn valid_uuid(id: &str) -> bool {
    id.len() == 36
        && id.bytes().enumerate().all(|(i, b)| {
            if [8, 13, 18, 23].contains(&i) {
                b == b'-'
            } else {
                b.is_ascii_hexdigit()
            }
        })
}

fn parse_record(raw: &[u8], pid: u32, started: &str, cwd: &Path) -> Option<String> {
    let record: PidRecord = serde_json::from_slice(raw).ok()?;
    (record.pid == pid
        && !started.is_empty()
        && record.proc_start == started
        && record.kind == "interactive"
        && record.cwd.canonicalize().ok()? == cwd.canonicalize().ok()?
        && valid_uuid(&record.session_id))
    .then_some(record.session_id)
}

#[cfg(any(target_os = "linux", test))]
fn linux_process_start(stat: &str, pid: u32) -> Option<String> {
    let (record_pid, rest) = stat.split_once(" (")?;
    if record_pid.parse::<u32>().ok()? != pid {
        return None;
    }
    // comm may contain spaces, newlines and parentheses. Fields after its last
    // closing parenthesis start at field 3; starttime is field 22.
    let (_, fields) = rest.rsplit_once(')')?;
    let start = fields.split_whitespace().nth(19)?;
    (start.parse::<u64>().ok()? > 0).then(|| start.to_owned())
}

async fn process_start(pid: u32) -> Option<String> {
    #[cfg(target_os = "linux")]
    {
        // Claude's Linux procStart is the kernel clock-tick identity, not ps's
        // formatted wall-clock time. Keep the exact match to reject PID reuse.
        let stat = tokio::fs::read_to_string(format!("/proc/{pid}/stat"))
            .await
            .ok()?;
        linux_process_start(&stat, pid)
    }
    #[cfg(not(target_os = "linux"))]
    {
        let mut ps = Command::new("ps");
        ps.args(["-o", "lstart=", "-p", &pid.to_string()])
            .env("LC_ALL", "C")
            .env("TZ", "UTC")
            .kill_on_drop(true);
        let out = tokio::time::timeout(Duration::from_secs(1), ps.output())
            .await
            .ok()?
            .ok()?;
        if !out.status.success() {
            return None;
        }
        let started = String::from_utf8(out.stdout).ok()?.trim().to_owned();
        (!started.is_empty()).then_some(started)
    }
}

impl Discovery {
    /// `pane` is this tick's `#{pane_dead} #{pane_pid}` answer; one tmux query
    /// serves both exit detection and discovery.
    async fn read(&mut self, pane: Option<&str>, cwd: &Path) -> Option<String> {
        if self
            .poll
            .is_some_and(|p| p.elapsed() < Duration::from_millis(250))
        {
            return None;
        }
        self.poll = Some(Instant::now());
        let ("0", pid) = pane?.trim().split_once(' ')? else {
            return None;
        };
        let pid: u32 = pid.parse().ok().filter(|pid| *pid > 0)?;
        if self
            .process
            .as_ref()
            .is_none_or(|(current, _)| *current != pid)
        {
            let started = process_start(pid).await?;
            self.process = Some((pid, started));
        }
        let path = crate::claude_costs::config_dir()
            .join("sessions")
            .join(format!("{pid}.json"));
        let file = tokio::fs::File::open(path).await.ok()?;
        let mut raw = Vec::new();
        file.take(256 * 1024 + 1).read_to_end(&mut raw).await.ok()?;
        if raw.len() > 256 * 1024 {
            return None;
        }
        parse_record(&raw, pid, &self.process.as_ref()?.1, cwd)
    }
}

impl Bridge {
    pub(super) async fn report_agent_handle(&mut self) {
        if !self.idle.report_agent {
            return;
        }
        let session_id = self.record.session_id.clone();
        if !valid_uuid(&session_id) || self.idle.announced_agent.as_deref() == Some(session_id.as_str()) {
            return;
        }
        self.idle.announced_agent = Some(session_id.clone());
        let session = texo_proto::SessionId::from_raw(self.id.clone());
        let agent = texo_proto::model::AgentSession {
            tool: texo_proto::AgentTool::Claude,
            id: session_id,
            cwd: self.cwd.clone(),
        };
        crate::signal::deliver(&[texo_proto::broker::Request::SetSessionAgent { session, agent: Some(agent) }]).await;
    }

    pub(super) async fn refresh_session(&mut self, pane: Option<&str>) -> Result<()> {
        if let Some(id) = self.observer.discovery.read(pane, &self.cwd).await {
            self.bind_session(id)?;
            self.report_agent_handle().await;
        }
        Ok(())
    }

    fn bind_session(&mut self, id: String) -> Result<()> {
        if self.record.clear_from.as_deref() == Some(&id) {
            return Ok(());
        }
        if self.record.session_id != id {
            self.record.session_id = id;
            self.record.clear_from = None;
            self.record.transcript =
                Some(observe::transcript_path(&self.cwd, &self.record.session_id));
            self.record.transcript_offset = 0;
            self.record.fork_skip_partial = false;
            self.observer.transcript_readable = false;
            self.record.text_blocks.clear();
            self.record.turn_item = None;
            self.record.turn_observed = false;
            self.record.tool_seen_in_turn = false;
            self.record.terminal_tasks.clear();
            self.observer.reset_turn();
            self.record.turn_error = None;
            self.save()?;
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn linux_start_ticks_handle_comm_delimiters_and_reject_invalid_records() {
        let fields = format!("S {} 43725360 999", vec!["0"; 18].join(" "));
        let stat = format!("123 (claude (worker)\nname)) {fields}");
        assert_eq!(linux_process_start(&stat, 123), Some("43725360".into()));
        assert!(linux_process_start(&stat, 456).is_none());
        for bad in ["", "123 claude", "123 (claude) S 0", "0", "-1", "bad"] {
            let record = if ["0", "-1", "bad"].contains(&bad) {
                format!("123 (claude) S {} {bad}", vec!["0"; 18].join(" "))
            } else {
                bad.to_owned()
            };
            assert!(linux_process_start(&record, 123).is_none(), "{record}");
        }
    }

    #[cfg(target_os = "linux")]
    #[tokio::test]
    async fn linux_pid_record_uses_live_kernel_start_ticks() {
        let pid = std::process::id();
        let started = process_start(pid).await.unwrap();
        assert!(started.parse::<u64>().unwrap() > 0);
        let cwd = std::env::current_dir().unwrap();
        let id = uuid();
        let mut record = json!({"pid":pid,"sessionId":id,"cwd":cwd,
            "procStart":started,"kind":"interactive"});
        assert_eq!(
            parse_record(&serde_json::to_vec(&record).unwrap(), pid, &started, &cwd),
            Some(id)
        );
        record["procStart"] = json!((started.parse::<u64>().unwrap() + 1).to_string());
        assert!(parse_record(&serde_json::to_vec(&record).unwrap(), pid, &started, &cwd).is_none());
    }

    #[test]
    fn pid_records_require_the_live_process_directory_and_a_uuid() {
        let dir = tempfile::tempdir().unwrap();
        let other = tempfile::tempdir().unwrap();
        let id = uuid();
        let record = json!({"pid":123,"sessionId":id,"cwd":dir.path(),
            "procStart":"Thu Oct 22 16:52:47 2026","kind":"interactive"});
        let parse = |v: &Value| {
            parse_record(
                &serde_json::to_vec(v).unwrap(),
                123,
                "Thu Oct 22 16:52:47 2026",
                dir.path(),
            )
        };
        assert_eq!(parse(&record), Some(id));
        for (key, wrong) in [
            ("pid", json!(456)),
            ("sessionId", json!("../../other")),
            ("cwd", json!(other.path())),
            ("procStart", json!("previous process")),
            ("kind", json!("daemon-worker")),
        ] {
            let mut value = record.clone();
            value[key] = wrong;
            assert!(parse(&value).is_none(), "accepted bad {key}");
            value.as_object_mut().unwrap().remove(key);
            assert!(parse(&value).is_none(), "accepted absent {key}");
        }
        assert!(parse_record(b"{", 123, "start", dir.path()).is_none());
    }

    #[tokio::test]
    async fn bare_binding_and_clear_wait_for_the_new_uuid_without_replaying_old_logs() {
        let dir = tempfile::tempdir().unwrap();
        let sink = std::sync::Arc::new(std::sync::Mutex::new(Vec::new()));
        let mut bridge = observe::tests::bridge(dir.path(), sink).await;
        let first = uuid();
        bridge.bind_session(first.clone()).unwrap();
        assert_eq!(bridge.record.session_id, first);
        assert!(
            bridge
                .record
                .transcript
                .as_ref()
                .unwrap()
                .ends_with(format!("{first}.jsonl"))
        );
        bridge.record.clear_from = Some(first.clone());
        bridge.record.transcript = None;
        bridge.record.transcript_offset = 37;
        bridge.save().unwrap();
        // A bridge reconnect during /clear must preserve the stale-ID barrier.
        bridge.record =
            serde_json::from_slice(&std::fs::read(dir.path().join(RECORD)).unwrap()).unwrap();
        bridge.bind_session(first.clone()).unwrap();
        bridge.locate_transcript();
        assert!(bridge.record.transcript.is_none());
        bridge
            .record
            .text_blocks
            .push(("old".into(), "old response".into()));
        bridge.record.turn_error = Some("previous session failure".into());
        let next = uuid();
        bridge.bind_session(next.clone()).unwrap();
        assert_eq!(bridge.record.session_id, next);
        assert!(bridge.record.clear_from.is_none());
        assert_eq!(bridge.record.transcript_offset, 0);
        assert!(bridge.record.text_blocks.is_empty());
        assert!(bridge.record.turn_error.is_none());
        let saved: Record =
            serde_json::from_slice(&std::fs::read(dir.path().join(RECORD)).unwrap()).unwrap();
        assert_eq!(saved.session_id, next);
    }
}
