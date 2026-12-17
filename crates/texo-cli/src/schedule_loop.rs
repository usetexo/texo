//! Durable single-session loops over the existing reliable runtime wake protocol.
use super::*;
use texo_proto::agent_session::Action as Control;

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize, clap::ValueEnum)]
#[serde(rename_all = "snake_case")]
#[clap(rename_all = "snake_case")]
pub enum SessionMode {
    #[default]
    NewSession,
    ReuseLoop,
}
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize, clap::ValueEnum)]
#[serde(rename_all = "snake_case")]
#[clap(rename_all = "snake_case")]
pub enum LoopState {
    #[default]
    Watching,
    Running,
    NeedsAttention,
    QuotaPaused,
    Error,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(default)]
pub struct LoopConfig {
    pub session_mode: SessionMode,
    pub loop_session_id: Option<String>,
    pub loop_state: LoopState,
    pub loop_summary: String,
    pub max_consecutive_failures: u32,
    pub min_quota_remaining_percent: u8,
    pub turn_timeout_seconds: u64,
    pub max_active_children: u32,
    pub consecutive_failures: u32,
    pub observed_turn: u64,
    pub turn_started_at_ms: u64,
    /// Reserve the exact wake before contacting Core; unknown deliveries only reconcile.
    pub pending_wake: Option<PendingWake>,
}
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct PendingWake {
    pub request_id: String,
    pub text: String,
    pub after_sequence: u64,
}
impl Default for LoopConfig {
    fn default() -> Self {
        Self {
            session_mode: SessionMode::NewSession,
            loop_session_id: None,
            loop_state: LoopState::Watching,
            loop_summary: String::new(),
            max_consecutive_failures: 3,
            min_quota_remaining_percent: 0,
            turn_timeout_seconds: 1800,
            max_active_children: 4,
            consecutive_failures: 0,
            observed_turn: 0,
            turn_started_at_ms: 0,
            pending_wake: None,
        }
    }
}
#[derive(Default, clap::Args)]
pub struct LoopInput {
    #[arg(long, value_enum)]
    pub session_mode: Option<SessionMode>,
    #[arg(long)]
    pub max_consecutive_failures: Option<u32>,
    /// 0 disables the optional provider quota gate; >0 requires a fresh snapshot.
    #[arg(long)]
    pub min_quota_remaining_percent: Option<u8>,
    #[arg(long)]
    pub turn_timeout_seconds: Option<u64>,
    #[arg(long)]
    pub max_active_children: Option<u32>,
}
impl LoopInput {
    pub fn apply(self, config: &mut LoopConfig, template: bool) -> Result<()> {
        if let Some(mode) = self
            .session_mode
            .or(template.then_some(SessionMode::ReuseLoop))
        {
            config.session_mode = mode;
        }
        if let Some(v) = self.max_consecutive_failures {
            config.max_consecutive_failures = v;
        }
        if let Some(v) = self.min_quota_remaining_percent {
            config.min_quota_remaining_percent = v;
        }
        if let Some(v) = self.turn_timeout_seconds {
            config.turn_timeout_seconds = v;
        }
        if let Some(v) = self.max_active_children {
            config.max_active_children = v;
        }
        anyhow::ensure!(
            config.max_consecutive_failures > 0
                && config.turn_timeout_seconds > 0
                && config.turn_timeout_seconds <= u64::MAX / 1000
                && config.max_active_children > 0
                && config.min_quota_remaining_percent <= 100,
            "Loop limits must be positive integers and quota percentages must be 0–100"
        );
        anyhow::ensure!(
            config.loop_session_id.is_none() || config.session_mode == SessionMode::ReuseLoop,
            "The persistent session is fixed and cannot switch to new_session; create a new task"
        );
        Ok(())
    }
}
#[derive(Serialize)]
pub struct Template {
    pub id: &'static str,
    pub title: &'static str,
    pub prompt: &'static str,
    pub every: Option<&'static str>,
    pub daily: Option<&'static str>,
}
pub const TEMPLATES: &[Template] = &[
    Template {
        id: "release-self-heal",
        title: "Release & Self-Heal",
        every: Some("30m"),
        daily: None,
        prompt: "Inspect the current release, CI results and health checks in this working directory. Reproduce failures, make scoped reversible repairs and run relevant checks. Follow project release and approval rules. Report evidence and the next action; request human attention for actions outside the authorized scope.",
    },
    Template {
        id: "production-watchdog",
        title: "Production Watchdog",
        every: Some("5m"),
        daily: None,
        prompt: "Check the production health endpoints and logs configured in this working directory. Compare with the previous round and report changes with evidence. Follow the documented recovery runbook for already authorized reversible repairs. Request human attention for missing configuration or risky actions.",
    },
    Template {
        id: "pr-triage",
        title: "PR Triage",
        every: Some("30m"),
        daily: None,
        prompt: "Review open pull requests for this repository using its configured tools. Identify new failures, review blockers and actionable next steps since the previous round. Summarize evidence and suggested owners. Do not merge or send messages without existing authorization.",
    },
    Template {
        id: "daily-browser-briefing",
        title: "Daily Browser Briefing",
        every: None,
        daily: Some("09:00"),
        prompt: "Read the briefing sources configured in this working directory using the available browser or read tools. Summarize material changes since the previous briefing with source links and dates. Save a concise daily briefing locally. Request human attention when a source or login is missing.",
    },
];
pub fn template(id: &str) -> Result<&'static Template> {
    TEMPLATES
        .iter()
        .find(|t| t.id == id)
        .context("Unknown Loop template; run texo schedule templates")
}

#[derive(Debug)]
struct Deferred(&'static str, String);
impl std::fmt::Display for Deferred {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.1)
    }
}
impl std::error::Error for Deferred {}
pub fn result_status(error: &anyhow::Error) -> &'static str {
    error.downcast_ref::<Deferred>().map_or("error", |e| e.0)
}
pub(super) fn skip(status: &'static str, summary: &str) -> anyhow::Error {
    Deferred(status, summary.into()).into()
}
fn edit(root: &Path, id: &str, update: impl FnOnce(&mut Task)) -> Result<()> {
    edit_store(root, |store| {
        if let Some(task) = store.tasks.iter_mut().find(|t| t.id == id) {
            update(task);
        }
        Ok(())
    })
}
pub fn set_state(
    root: &Path,
    id: &str,
    state: Option<LoopState>,
    summary: Option<String>,
) -> Result<Task> {
    anyhow::ensure!(
        summary.as_ref().is_none_or(|s| s.chars().count() <= 240),
        "Summary must not exceed 240 characters"
    );
    edit_store(root, |store| {
        let task = store
            .tasks
            .iter_mut()
            .find(|t| t.id == id)
            .context("Loop not found")?;
        anyhow::ensure!(
            task.loop_config.session_mode == SessionMode::ReuseLoop,
            "This task is not a Loop"
        );
        if let Some(state) = state {
            task.loop_config.loop_state = state;
        }
        if let Some(summary) = summary {
            task.loop_config.loop_summary = summary;
        }
        Ok(task.clone())
    })
}
async fn rpc(client: &mut crate::client::Client, session: &str, control: Control) -> Result<Value> {
    match client
        .request(Request::AgentSession {
            session: texo_proto::SessionId::from_raw(session),
            control,
        })
        .await?
    {
        Response::AgentSession { result } => Ok(result),
        Response::Error { message } => bail!("{message}"),
        _ => bail!("Invalid Loop control response"),
    }
}
fn failed(task: &mut Task, summary: &str) {
    let c = &mut task.loop_config;
    c.consecutive_failures = c.consecutive_failures.saturating_add(1);
    c.loop_summary = summary.chars().take(240).collect();
    if c.consecutive_failures >= c.max_consecutive_failures {
        c.loop_state = LoopState::Error;
        task.enabled = false;
    } else if !matches!(c.loop_state, LoopState::NeedsAttention | LoopState::Error) {
        c.loop_state = LoopState::Watching;
    }
}
fn check_quota(config: &LoopConfig, observation: &Value) -> Option<&'static str> {
    texo_proto::schedule::schedule::quota_stop(config.min_quota_remaining_percent,observation,now_ms()/1000)
}
fn observe(task: &mut Task, value: &Value) {
    if value["session_archived"] == true || value["session_exited"] == true {
        task.loop_config.loop_state = LoopState::NeedsAttention;
        task.loop_config.loop_summary = "The persistent session is archived or exited; check the original session".into();
        return;
    }
    let sequence = value["sequence"].as_u64().unwrap_or(0);
    let c = &mut task.loop_config;
    // Explicit attention/error states remain latched until acknowledged by the user/CLI.
    if matches!(c.loop_state, LoopState::NeedsAttention | LoopState::Error) {
        return;
    }
    let pending = value["pending"].as_array().is_some_and(|p| !p.is_empty());
    if value["status"] == "waiting" || pending {
        c.loop_state = LoopState::NeedsAttention;
        c.loop_summary = "Approval or additional information required".into();
        return;
    }
    if value["finished"] != true && value["accepted"] == true {
        if c.turn_started_at_ms > 0
            && now_ms().saturating_sub(c.turn_started_at_ms)
                >= c.turn_timeout_seconds.saturating_mul(1000)
        {
            c.loop_state = LoopState::Error;
            c.loop_summary = "This iteration timed out and automatic wakeups stopped; check the original session".into();
            task.enabled = false;
        } else {
            c.loop_state = LoopState::Running;
            c.loop_summary = "Iteration in progress".into();
        }
        return;
    }
    if value["finished"] == true && sequence > c.observed_turn {
        c.observed_turn = sequence;
        if matches!(value["status"].as_str(), Some("failed" | "interrupted")) {
            failed(task, "Iteration failed; waiting for the next retry");
        } else if value["status"] == "completed" {
            c.consecutive_failures = 0;
            c.loop_state = LoopState::Watching;
            c.loop_summary = "Iteration completed; waiting for the next check".into();
        } else {
            c.loop_state = LoopState::NeedsAttention;
            c.loop_summary = "Iteration was cancelled or has not fully ended; check the session".into();
        }
    }
    if !matches!(
        task.loop_config.loop_state,
        LoopState::Error | LoopState::NeedsAttention
    ) {
        if let Some(reason) = check_quota(&task.loop_config, value) {
            task.loop_config.loop_state = LoopState::QuotaPaused;
            task.loop_config.loop_summary = reason.into();
        } else if task.loop_config.loop_state == LoopState::QuotaPaused {
            task.loop_config.loop_state = LoopState::Watching;
            task.loop_config.loop_summary = "Quota restored".into();
        }
    }
}
async fn refresh_one(root: &Path, task: &Task) -> Result<()> {
    let Some(session) = &task.loop_config.loop_session_id else {
        return Ok(());
    };
    let mut client = crate::client::Client::connect().await?;
    if let Some(pending) = &task.loop_config.pending_wake {
        let result = rpc(
            &mut client,
            session,
            Control::Read {
                request_id: Some(pending.request_id.clone()),
            },
        )
        .await?;
        if result["accepted"] == true {
            edit(root, &task.id, |stored| {
                stored.loop_config.pending_wake = None;
                observe(stored, &result);
            })?;
        }
    }
    let value = rpc(&mut client, session, Control::Observe).await?;
    edit(root, &task.id, |stored| observe(stored, &value))
}
pub async fn refresh(root: &Path) -> Result<()> {
    for task in list(root)?.into_iter().filter(|t| {
        t.loop_config.session_mode == SessionMode::ReuseLoop
            && t.loop_config.loop_session_id.is_some()
    }) {
        if let Err(error) = refresh_one(root, &task).await {
            // A transient Core outage is not an agent turn failure.
            edit(root, &task.id, |t| {
                if !matches!(
                    t.loop_config.loop_state,
                    LoopState::NeedsAttention | LoopState::Error
                ) {
                    t.loop_config.loop_summary =
                        format!("Status is temporarily unavailable: {error}").chars().take(240).collect();
                }
            })?;
        }
    }
    Ok(())
}
pub async fn execute(root: &Path, task: &Task, occurrence: Option<u64>) -> Result<String> {
    if task.loop_config.session_mode == SessionMode::NewSession {
        return start_session(root, task, occurrence).await;
    }
    let config = &task.loop_config;
    if matches!(
        config.loop_state,
        LoopState::Error | LoopState::NeedsAttention
    ) {
        return Err(skip("paused", &config.loop_summary));
    }
    let Some(session) = &config.loop_session_id else {
        if config.min_quota_remaining_percent > 0 {
            set_state(
                root,
                &task.id,
                Some(LoopState::QuotaPaused),
                Some("Initial quota is unknown; check the account quota first, or explicitly set the quota threshold to 0 for the first run".into()),
            )?;
            return Err(skip("quota_paused", "Initial quota is unknown; model was not started"));
        }
        // Stable creation identity survives a crash between Core creation and ledger commit.
        let result = start_session(root, task, Some(0)).await;
        match &result {
            Ok(id) => edit(root, &task.id, |t| {
                t.loop_config.loop_session_id = Some(id.clone());
                if !matches!(
                    t.loop_config.loop_state,
                    LoopState::NeedsAttention | LoopState::Error
                ) {
                    t.loop_config.loop_state = LoopState::Running;
                    t.loop_config.loop_summary = "First iteration in progress".into();
                }
                t.loop_config.turn_started_at_ms = now_ms();
            })?,
            Err(error) if result_status(error) == texo_subscription::REASON => {}
            Err(error) => edit(root, &task.id, |t| failed(t, &format!("Failed to start: {error}")))?,
        }
        return result;
    };
    let mut client = crate::client::Client::connect().await?;
    // Reconcile a reserved wake before considering a different occurrence or edited prompt.
    if let Some(pending) = &config.pending_wake {
        let receipt = rpc(
            &mut client,
            session,
            Control::Read {
                request_id: Some(pending.request_id.clone()),
            },
        )
        .await?;
        if receipt["accepted"] == true {
            edit(root, &task.id, |t| {
                t.loop_config.pending_wake = None;
                observe(t, &receipt);
            })?;
            return Err(skip("reconciled", "Previous delivery receipt verified; skipping duplicate wakeup this iteration"));
        }
        if receipt["status"] != "deferred" && receipt["status"] != "not_received" {
            set_state(
                root,
                &task.id,
                Some(LoopState::NeedsAttention),
                Some("Wakeup receipt is unknown and the original request is preserved; check the original session".into()),
            )?;
            return Err(skip("unknown", "Wakeup outcome is unknown; task was not redelivered"));
        }
        // Not received after reservation can mean a crash before send. Use the same identity.
    }
    let value = rpc(&mut client, session, Control::Observe).await?;
    if let Some(reason) = check_quota(config, &value) {
        set_state(
            root,
            &task.id,
            Some(LoopState::QuotaPaused),
            Some(reason.into()),
        )?;
        return Err(skip("quota_paused", reason));
    }
    if value["finished"] != true || value["pending"].as_array().is_some_and(|p| !p.is_empty()) {
        edit(root, &task.id, |t| observe(t, &value))?;
        return Err(skip("skipped_busy", "Session is busy or awaiting approval; skipping this iteration"));
    }
    let wake = config.pending_wake.clone().unwrap_or_else(|| PendingWake {
        request_id: texo_proto::creation::Intent::new(None,None).request_id,
        text: format!("[texo Loop: {}]\nContinue the next authorized round. Follow the original scope and existing permissions.\n{}", task.title, task.prompt),
        after_sequence: value["journal_sequence"].as_u64().unwrap_or(0),
    });
    edit(root, &task.id, |t| {
        t.loop_config.pending_wake = Some(wake.clone());
        t.loop_config.turn_started_at_ms = now_ms();
    })?;
    let result = rpc(
        &mut client,
        session,
        Control::Wake {
            request_id: wake.request_id,
            text: wake.text,
            after_sequence: wake.after_sequence,
        },
    )
    .await;
    match result {
        Ok(result) if result["accepted"] == true => {
            edit(root, &task.id, |t| {
                t.loop_config.pending_wake = None;
                if !matches!(
                    t.loop_config.loop_state,
                    LoopState::NeedsAttention | LoopState::Error
                ) {
                    t.loop_config.loop_state = LoopState::Running;
                    t.loop_config.loop_summary = "Persistent session awakened".into();
                }
            })?;
            Ok(session.clone())
        }
        Ok(result) if result["status"] == "deferred" => {
            edit(root, &task.id, |t| t.loop_config.pending_wake = None)?;
            if result["reason"] == texo_subscription::REASON {
                Err(skip(texo_subscription::REASON, result["message"].as_str().unwrap_or(texo_subscription::MESSAGE)))
            } else {
                Err(skip("skipped_busy", "Session state changed; no interruption was attempted"))
            }
        }
        result => {
            let summary = if result.as_ref().is_ok_and(|r| r["status"] == "unsupported") {
                "This executor does not support safe wakeups; use an updated panel"
            } else {
                "Wakeup outcome is unknown; preserving the original request for verification"
            };
            set_state(
                root,
                &task.id,
                Some(LoopState::NeedsAttention),
                Some(summary.into()),
            )?;
            Err(skip("unknown", summary))
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn task() -> Task {
        serde_json::from_value(json!({"id":"loop01","title":"loop","prompt":"inspect","cwd":"/tmp","permission":"read-only","spec":{"kind":"every","seconds":60},"created_at_ms":0,"next_run_at_ms":1,"session_mode":"reuse_loop"})).unwrap()
    }
    #[test]
    fn legacy_defaults_and_loop_roundtrip_preserve_identity() {
        let mut t = task();
        t.loop_config.loop_session_id = Some("abc234".into());
        t.loop_config.pending_wake = Some(PendingWake {
            request_id: "wake-once".into(),
            text: "original".into(),
            after_sequence: 8,
        });
        let dir = tempfile::tempdir().unwrap();
        add(dir.path(), t).unwrap();
        let saved = list(dir.path()).unwrap().remove(0);
        assert_eq!(saved.loop_config.loop_session_id.as_deref(), Some("abc234"));
        assert_eq!(saved.loop_config.pending_wake.unwrap().text, "original");
        let mut raw = serde_json::to_value(task()).unwrap();
        raw.as_object_mut().unwrap().remove("session_mode");
        assert_eq!(
            serde_json::from_value::<Task>(raw)
                .unwrap()
                .loop_config
                .session_mode,
            SessionMode::NewSession
        );
    }
    #[test]
    fn failures_count_once_per_turn_and_circuit_breaker_latches() {
        let mut t = task();
        t.loop_config.max_consecutive_failures = 2;
        let result = |sequence| json!({"accepted":true,"finished":true,"status":"failed","sequence":sequence});
        observe(&mut t, &result(1));
        observe(&mut t, &result(1));
        assert_eq!(t.loop_config.consecutive_failures, 1);
        assert!(t.enabled);
        observe(&mut t, &result(2));
        assert_eq!(t.loop_config.loop_state, LoopState::Error);
        assert!(!t.enabled);
        observe(
            &mut t,
            &json!({"finished":true,"status":"completed","sequence":3}),
        );
        assert_eq!(t.loop_config.loop_state, LoopState::Error);
    }
    #[test]
    fn success_resets_failures_and_approval_latches_attention() {
        let mut t = task();
        t.loop_config.consecutive_failures = 2;
        observe(
            &mut t,
            &json!({"accepted":true,"finished":true,"status":"completed","sequence":3}),
        );
        assert_eq!(t.loop_config.consecutive_failures, 0);
        assert_eq!(t.loop_config.loop_state, LoopState::Watching);
        observe(
            &mut t,
            &json!({"accepted":true,"finished":false,"status":"waiting","sequence":4,"pending":[{}]}),
        );
        assert_eq!(t.loop_config.loop_state, LoopState::NeedsAttention);
    }
    #[test]
    fn timeout_pauses_without_cancelling_the_original_turn() {
        let mut t = task();
        t.loop_config.turn_timeout_seconds = 1;
        t.loop_config.turn_started_at_ms = now_ms() - 2000;
        observe(
            &mut t,
            &json!({"accepted":true,"finished":false,"status":"running","sequence":1}),
        );
        assert_eq!(t.loop_config.loop_state, LoopState::Error);
        assert!(!t.enabled);
    }
    #[test]
    fn quota_unknown_stale_redline_and_recovery() {
        let mut t = task();
        t.loop_config.min_quota_remaining_percent = 20;
        assert!(check_quota(&t.loop_config, &json!({})).is_some());
        let observation = |used, checked| json!({"finished":true,"quota":{"checked_at":checked,"windows":[{"utilization":used,"resets_at":now_ms()/1000+3600}]}});
        assert!(check_quota(&t.loop_config, &observation(0.85, now_ms() / 1000)).is_some());
        assert!(check_quota(&t.loop_config, &observation(0.1, now_ms() / 1000 - 301)).is_some());
        observe(&mut t, &observation(0.85, now_ms() / 1000));
        assert_eq!(t.loop_config.loop_state, LoopState::QuotaPaused);
        observe(&mut t, &observation(0.1, now_ms() / 1000));
        assert_eq!(t.loop_config.loop_state, LoopState::Watching);
    }
    #[test]
    fn quota_accepts_native_codex_timestamps_and_provider_rfc3339_resets() {
        let mut t = task();
        t.loop_config.min_quota_remaining_percent = 20;
        let value = json!({"quota":{"timestamp_ms":now_ms(),"windows":[{"utilization":0.2,"resets_at":"2099-01-01T00:00:00Z"}]}});
        assert!(check_quota(&t.loop_config, &value).is_none());
    }
    #[test]
    fn four_templates_are_editable_and_validate_as_loops() {
        assert_eq!(TEMPLATES.len(), 4);
        let dir = tempfile::tempdir().unwrap();
        for template in TEMPLATES {
            let input = TaskInput {
                title: Some("custom".into()),
                prompt: Some("custom prompt".into()),
                template: Some(template.id.into()),
                loop_input: LoopInput::default(),
                cwd: Some(dir.path().into()),
                every: None,
                daily: None,
                once: None,
                permission: "read-only".into(),
                agent: None,
                agent_args: vec![],
                workspace: None,
                no_workspace: true,
            };
            let task = configured_task(dir.path(), input, None, false).unwrap();
            assert_eq!(task.title, "custom");
            assert_eq!(task.prompt, "custom prompt");
            assert_eq!(task.loop_config.session_mode, SessionMode::ReuseLoop);
        }
    }
    #[tokio::test]
    async fn threshold_blocks_unknown_first_round_without_starting_a_model() {
        let dir = tempfile::tempdir().unwrap();
        let mut t = task();
        t.loop_config.min_quota_remaining_percent = 20;
        add(dir.path(), t.clone()).unwrap();
        assert_eq!(
            result_status(&execute(dir.path(), &t, None).await.unwrap_err()),
            "quota_paused"
        );
        assert_eq!(
            list(dir.path()).unwrap()[0].loop_config.loop_state,
            LoopState::QuotaPaused
        );
    }
    #[test]
    fn dead_execution_lock_is_recovered_immediately() {
        let dir = tempfile::tempdir().unwrap();
        std::fs::create_dir_all(dir.path().join("run")).unwrap();
        std::fs::write(lock_path(dir.path()), "2147483647").unwrap();
        assert!(lock(dir.path()).is_some());
    }
}
