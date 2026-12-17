//! Opt-in resource discovery and sticky placement. No task text/model inference
//! is needed for routing; explicit provider policy precedes sticky placement.
use anyhow::{Context, Result, bail, ensure};
use clap::{Args, Subcommand};
use texo_proto::{
    broker::{Request, Response},
    remote::RemoteStatus,
};
use texo_storage::{Store, get, put, rows};
use futures_util::{StreamExt, stream};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    collections::BTreeMap,
    path::{Path, PathBuf},
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

pub(crate) mod observations;
mod policy;
mod providers;
mod quota;
pub(crate) use policy::*;

pub(crate) const MAX_AGE: u64 = 60;
/// Versioned kind of `agent-resources.sqlite3`. The `ctx-` prefix is what builds
/// before the Texo rename wrote; accept it once so an upgraded install keeps its
/// quota history instead of failing every native probe with "wrong local database kind".
pub(crate) const RESOURCES_KIND: &str = "texo-agent-resources-v1";
pub(crate) const RESOURCES_LEGACY_KINDS: &[&str] = &["ctx-agent-resources-v1"];
pub(crate) fn resources_store(root: &Path) -> Result<Store> {
    Store::open_migrating(
        &root.join("agent-resources.sqlite3"),
        RESOURCES_KIND,
        RESOURCES_LEGACY_KINDS,
    )
}
pub(crate) fn now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}
pub(crate) fn digest(bytes: &[u8]) -> String {
    format!("{:x}", Sha256::digest(bytes))
}
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Window {
    pub id: String,
    pub remaining: f64,
    pub resets_at: u64,
    #[serde(default)]
    pub duration_minutes: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
}
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Quota {
    pub account: String,
    pub windows: Vec<Window>,
}
/// Only a non-secret account digest and complete current quota windows leave
/// the provider adapter. API-key billing or unknown identity is not spare quota.
pub(crate) fn quota_from_codex(account: &Value, limits: &Value, time: u64) -> Result<Quota> {
    let identity = &account["account"];
    ensure!(identity["type"] == "chatgpt", "Codex subscription identity is unverified");
    let identity = identity["email"]
        .as_str()
        .filter(|s| !s.trim().is_empty())
        .context("Codex account identifier is unknown")?
        .trim()
        .to_ascii_lowercase();
    let account = digest(format!("codex-account:{identity}").as_bytes());
    let mut buckets = BTreeMap::new();
    if let Some(all) = limits["rateLimitsByLimitId"].as_object() {
        for (id, bucket) in all {
            buckets.insert(id.clone(), bucket);
        }
    }
    if let Some(bucket) = limits.get("rateLimits").filter(|v| v.is_object()) {
        buckets
            .entry(bucket["limitId"].as_str().unwrap_or("codex").to_owned())
            .or_insert(bucket);
    }
    let main = buckets.get("codex").context("Codex quota window is missing")?;
    // App-server allows a single quota window (secondary can be null).
    // Require actual capacity without inventing a second window or ignoring a denial.
    ensure!(
        limits
            .get("ordinaryUsageAllowed")
            .is_none_or(|v| v.is_null() || v == true),
        "Codex server has not allowed normal usage"
    );
    ensure!(
        main["primary"].is_object() || main["secondary"].is_object(),
        "Valid Codex quota window is unknown"
    );
    let mut windows = Vec::new();
    for (id, bucket) in buckets {
        ensure!(
            bucket["rateLimitReachedType"].is_null(),
            "Codex server quota is limited"
        );
        for kind in ["primary", "secondary"] {
            let window = &bucket[kind];
            if window.is_null() {
                continue;
            }
            let used = window["usedPercent"]
                .as_f64()
                .filter(|v| v.is_finite() && (0.0..=100.0).contains(v))
                .context("Invalid quota usage ratio")?;
            let resets_at = window["resetsAt"]
                .as_u64()
                .filter(|t| *t > time)
                .context("Quota window expired or reset time is unknown")?;
            windows.push(Window {
                id: format!("{id}/{kind}"),
                remaining: 100.0 - used,
                resets_at,
                duration_minutes: window["windowDurationMins"].as_u64(),
                label: None,
            });
        }
    }
    Ok(Quota { account, windows })
}
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Probe {
    pub machine: String,
    pub cwd: PathBuf,
    pub agent: String,
    pub checked_at: u64,
    pub installed: bool,
    pub version: Option<String>,
    pub quota: Option<Quota>,
    pub resource_scope: Option<String>,
    #[serde(default,skip_serializing_if="Option::is_none")]
    pub pool_evidence: Option<PoolEvidence>,
    pub active: usize,
    #[serde(default)]
    pub supervision: bool,
    pub load_per_cpu: Option<f64>,
    #[serde(default)]
    pub memory_available_percent: Option<f64>,
    #[serde(default)]
    pub model: Option<String>,
    pub probe_ms: u64,
    pub reason: Option<String>,
}
impl Probe {
    fn unavailable(machine: String, cwd: PathBuf, reason: &str) -> Self {
        Self {
            machine,
            cwd,
            agent: "codex".into(),
            checked_at: now(),
            installed: false,
            version: None,
            quota: None,
            resource_scope: None,
            pool_evidence: None,
            active: 0,
            supervision: false,
            load_per_cpu: None,
            memory_available_percent: None,
            model: None,
            probe_ms: 0,
            reason: Some(reason.into()),
        }
    }
    fn remaining(&self, time: u64) -> Option<f64> {
        if !self.installed
            || self.resource_scope.as_ref().is_none_or(|s| s.is_empty())
            || self.reason.is_some()
        {
            return None;
        }
        self.quota_remaining(time)
    }
    fn quota_remaining(&self, time: u64) -> Option<f64> {
        if self.checked_at > time + 5 || time.saturating_sub(self.checked_at) > MAX_AGE {
            return None;
        }
        let quota = self.quota.as_ref()?;
        if quota.account.is_empty() {
            return None;
        }
        if quota.windows.is_empty()
            || quota.windows.iter().any(|w| {
                w.resets_at <= time
                    || !w.remaining.is_finite()
                    || !(0.0..=100.0).contains(&w.remaining)
            })
        {
            return None;
        }
        quota.windows.iter().map(|w| w.remaining).reduce(f64::min)
    }
}
#[derive(Args)]
pub struct Refresh {
    /// Task directory that must already exist on candidate machines; use --route-cwd for machine-specific paths
    #[arg(long)]
    pub cwd: PathBuf,
    #[arg(long = "route-cwd")]
    pub cwds: Vec<String>,
    #[arg(long)]
    pub model: Option<String>,
    /// Provider to inspect ("all" refreshes codex, claude, antigravity, grok); repeat refresh for other providers
    #[arg(long, default_value = "codex")]
    pub agent: String,
    /// Skip idle, backoff, or circuit-open probes and preserve last recorded observations
    #[arg(long, default_value_t = false)]
    pub smart: bool,
}
#[derive(Subcommand)]
pub enum ResourceAction {
    /// Show registered capability snapshots; expired records are not schedulable resources
    List,
    /// Publish a sanitized, short-lived local ACP/API quota report (never credentials)
    Report {
        #[arg(long)]
        file: PathBuf,
    },
    /// Refresh capabilities and quotas of configured machines read-only; does not create tasks
    Refresh(Refresh),
    /// Resource maintenance loop for this Core; filters periodically only after explicit startup; does not change existing schedules
    Watch {
        #[command(flatten)]
        refresh: Refresh,
        #[arg(long, default_value_t=300, value_parser=clap::value_parser!(u64).range(60..=3600))]
        seconds: u64,
    },
    /// Query the original routing record; check here and the original machine receipt when creation outcome is unknown
    Route {
        request_id: String,
    },
    /// Internal local read-only probe for authenticated remote entry points
    #[command(hide = true)]
    Probe {
        #[arg(long)]
        cwd: PathBuf,
        #[arg(long)]
        model: Option<String>,
        #[arg(long, default_value = "codex")]
        agent: String,
    },
}
fn default_agent() -> String {
    "codex".into()
}
fn database() -> Result<Store> {
    resources_store(&texo_proto::paths::root())
}
fn mapping(values: &[String]) -> Result<BTreeMap<String, PathBuf>> {
    let mut result = BTreeMap::new();
    for value in values {
        let (machine, path) = value
            .split_once('=')
            .context("--route-cwd requires MACHINE=/absolute/path")?;
        ensure!(
            machine == "local" || texo_proto::validate_remote_name(machine).is_ok(),
            "Invalid routing machine name"
        );
        let path = PathBuf::from(path);
        ensure!(
            path.is_absolute() && result.insert(machine.into(), path).is_none(),
            "Routing directory must be absolute and specified only once per machine"
        );
    }
    Ok(result)
}
fn usable_directory(path: &Path) -> bool {
    use std::os::unix::ffi::OsStrExt;
    let Ok(path_c) = std::ffi::CString::new(path.as_os_str().as_bytes()) else {
        return false;
    };
    path.is_absolute()
        && path.is_dir()
        && unsafe { libc::access(path_c.as_ptr(), libc::W_OK | libc::X_OK) == 0 }
}
struct LocalHostState {
    reason: Option<String>,
    supervision: bool,
    resource_scope: Option<String>,
    active: usize,
}

async fn local_host_state(agent: &str) -> LocalHostState {
    let mut state = LocalHostState {
        reason: None,
        supervision: false,
        resource_scope: None,
        active: 0,
    };
    // This query never starts a broker merely to fabricate an idle machine.
    let Some(mut client) = crate::client::Client::connect_existing().await else {
        state.reason = Some("Execution host Core is not connected".into());
        return state;
    };
    match client.request(Request::Hello).await {
        Ok(Response::Hello { features, .. }) => {
            state.supervision = features.iter().any(|f| f == "session_supervision");
            if !features.iter().any(|f| f == "creation_intent") {
                state.reason = Some("Execution host does not support reliable creation".into());
            }
        }
        _ => state.reason = Some("Execution host capabilities are unknown".into()),
    }
    match client.request(Request::CreationScope).await {
        Ok(Response::CreationScope { scope }) if !scope.is_empty() => {
            state.resource_scope = Some(scope);
        }
        _ => state.reason = Some("Execution host creation identity is unknown".into()),
    }
    match client
        .request(Request::ListSessions {
            include_archived: false,
        })
        .await
    {
        Ok(Response::Sessions { sessions }) => {
            state.active = sessions
                .iter()
                .filter(|s| {
                    !s.archived
                        && !matches!(s.state, texo_proto::SessionState::Exited { .. })
                        && (s.agent.as_ref().is_some_and(|a| {
                            serde_json::to_value(&a.tool)
                                .ok()
                                .and_then(|v| v.as_str().map(str::to_owned))
                                .as_deref()
                                == Some(agent)
                        }) || matches!(
                            &s.kind,
                            texo_proto::SessionKind::AgentStream { command, .. }
                                if command.iter().any(|v| v == &format!("{agent}-app") || v == agent)
                        ))
                })
                .count();
        }
        _ => state.reason = Some("Execution host session load is unknown".into()),
    }
    state
}

#[cfg(any(texo_internal, test))]
fn apply_host_exclusion(probe: &mut Probe, host: &str) {
    if texo_proto::control_plane::execution_host_excluded(host) {
        probe.reason = Some(texo_proto::control_plane::HOST_EXCLUDED.into());
    }
}

async fn local_probe_agent(cwd: PathBuf, model: Option<String>, agent: String) -> Probe {
    let mut probe = tokio::time::timeout(
        Duration::from_secs(40),
        local_probe_inner(cwd.clone(), model.clone(), agent.clone()),
    )
    .await
    .unwrap_or_else(|_| Probe::unavailable("local".into(), cwd, "Local resource probe timed out"));
    probe.agent = agent;
    probe.model = model;
    #[cfg(texo_internal)]
    {
        let mut host = [0u8; 256];
        if unsafe { libc::gethostname(host.as_mut_ptr().cast(), host.len()) } == 0 {
            let end = host.iter().position(|&b| b == 0).unwrap_or(host.len());
            let host = String::from_utf8_lossy(&host[..end]);
            apply_host_exclusion(&mut probe, &host);
        }
    }
    probe
}

async fn local_probe_agent_with_mode(
    cwd: PathBuf,
    model: Option<String>,
    agent: String,
    smart: bool,
) -> (Probe, bool) {
    if smart
        && texo_proto::paths::root()
            .join("agent-resources.sqlite3")
            .is_file()
        && let Ok(db) = database()
    {
        let decision =
            observations::smart_probe_decision(db.connection(), "local", &agent, now(), false);
        if let observations::SmartProbeDecision::Skip(_) = decision
            && let Some(cached) =
                observations::cached_probe_for(db.connection(), "local", &agent, &cwd, model.as_deref())
        {
            return (cached, false);
        } else if let observations::SmartProbeDecision::Skip(skip_reason) = decision {
            let mut skipped = Probe::unavailable("local".into(), cwd, skip_reason);
            skipped.agent = agent;
            skipped.model = model;
            return (skipped, false);
        }
    }
    (local_probe_agent(cwd, model, agent).await, true)
}

async fn local_probe_inner(cwd: PathBuf, model: Option<String>, agent: String) -> Probe {
    let mut probe = Probe::unavailable("local".into(), cwd.clone(), "Installation status is unverified");
    probe.agent = agent.clone();
    probe.model = model.clone();
    let started = Instant::now();
    if !usable_directory(&cwd) {
        probe.reason = Some("Task directory does not exist or is not writable".into());
        return probe;
    }
    let host = local_host_state(&agent).await;
    probe.supervision = host.supervision;
    probe.resource_scope = host.resource_scope.clone();
    probe.active = host.active;
    let scope_id = host.resource_scope.as_deref().unwrap_or("local");

    let mut used_report = false;
    if agent == "codex" {
        if let Ok((binary, environment, version)) =
            crate::agent_tools::routing_program(crate::agent_tools::Tool::Codex).await
        {
            probe.installed = true;
            probe.version = version;
            match crate::codex_app::routing_probe(&cwd, &binary, &environment, model.as_deref())
                .await
            {
                Ok(quota) => {
                    probe.quota = Some(quota);
                    probe.reason = None;
                }
                Err(_) => probe.reason = Some("Login, model or current quota could not be verified".into()),
            }
        } else {
            probe.reason = Some("Codex is not installed or not executable".into());
        }
    } else if supported_agent(&agent) {
        let mut tool_binary = None;
        let mut tool_env = Vec::new();
        let installed = if agent == "texo-agent" {
            std::env::current_exe()
                .ok()
                .and_then(|p| p.parent().map(|p| p.join("texo-agent")))
                .is_some_and(|p| p.is_file())
                || std::env::var_os("PATH").is_some_and(|paths| {
                    std::env::split_paths(&paths).any(|p| {
                        let p = p.join("texo-agent");
                        p.is_file()
                            && std::ffi::CString::new(p.as_os_str().as_encoded_bytes())
                                .is_ok_and(|p| unsafe { libc::access(p.as_ptr(), libc::X_OK) == 0 })
                    })
                })
        } else if let Some(tool) = crate::agent_tools::Tool::parse(&agent) {
            match crate::agent_tools::routing_program(tool).await {
                Ok((path, env, version)) => {
                    tool_binary = Some(path);
                    tool_env = env;
                    probe.version = version;
                    true
                }
                Err(_) => false,
            }
        } else {
            false
        };
        probe.installed = installed;
        probe.reason = Some(
            if installed {
                "No current quota report matches this provider and model"
            } else {
                "Agent is not installed or not executable"
            }
            .into(),
        );
        if installed {
            if agent == "claude"
                && let Some(binary) = tool_binary.as_deref()
                && crate::claude_tmux_app::usage::subscription_auth(&cwd)
            {
                match crate::claude_tmux_app::usage::routing_quota(binary, &cwd).await {
                    Ok((quota, checked, reason)) => {
                        probe.quota = Some(quota);
                        probe.checked_at = checked;
                        probe.reason = reason;
                    }
                    Err(error) => {
                        probe.checked_at = 0;
                        probe.reason = Some(format!("{error:#}"));
                    }
                }
            } else if let Ok(report) = read_report(&agent, model.as_deref()) {
                used_report = true;
                probe.pool_evidence = report.pool_evidence;
                probe.quota = Some(report.quota);
                // Keep the source time: a refresh must never rejuvenate old quota.
                probe.checked_at = report.checked_at;
                probe.reason = None;
            } else if agent == "antigravity"
                && let Some(binary) = tool_binary.as_deref()
            {
                match providers::probe_antigravity(
                    binary,
                    &tool_env,
                    scope_id,
                    model.as_deref(),
                    now(),
                )
                .await
                {
                    Ok(quota) => {
                        probe.quota = Some(quota);
                        probe.checked_at = now();
                        probe.reason = None;
                    }
                    Err(error) => {
                        probe.checked_at = 0;
                        probe.reason = Some(format!("{error:#}"));
                    }
                }
            } else if agent == "grok"
                && let Some(binary) = tool_binary.as_deref()
            {
                match providers::probe_grok(binary, &tool_env, &cwd, scope_id, now()).await {
                    Ok(quota) => {
                        probe.quota = Some(quota);
                        probe.checked_at = now();
                        probe.reason = None;
                    }
                    Err(error) => {
                        probe.checked_at = 0;
                        probe.reason = Some(format!("{error:#}"));
                    }
                }
            }
        }
    } else {
        probe.reason = Some("Unsupported Agent".into());
    }
    if used_report
        && let Some(scope) = &host.resource_scope
        && read_report(&agent, model.as_deref()).is_ok_and(|r| r.resource_scope != *scope)
    {
        probe.reason = Some("Quota report does not belong to the current Core".into());
    }
    if let Some(host_reason) = host.reason {
        let keep_diagnostic = probe.reason.as_deref().is_some_and(|reason| {
            reason.starts_with("claude_quota_") || (probe.installed && probe.quota.is_none())
        });
        if keep_diagnostic && probe.reason.as_deref() != Some(host_reason.as_str()) {
            let current = probe.reason.take().unwrap_or_default();
            probe.reason = Some(format!("{current}；{host_reason}"));
        } else if !keep_diagnostic {
            probe.reason = Some(host_reason);
        }
    }
    let mut load = [0.0f64; 1];
    if unsafe { libc::getloadavg(load.as_mut_ptr(), 1) } == 1 {
        let cpus = std::thread::available_parallelism()
            .map(|n| n.get())
            .unwrap_or(1);
        probe.load_per_cpu = Some(load[0] / cpus as f64);
    }
    probe.memory_available_percent = memory_available_percent().await;
    if agent == "codex" {
        probe.checked_at = now();
    }
    probe.probe_ms = started.elapsed().as_millis() as u64;
    probe
}
async fn remote_probe(
    remote: RemoteStatus,
    cwd: PathBuf,
    model: Option<String>,
    agent: String,
    smart: bool,
) -> Probe {
    let name = remote.spec.name.clone();
    let mut probe = tokio::time::timeout(
        Duration::from_secs(50),
        remote_probe_inner(remote, cwd.clone(), model.clone(), agent.clone(), smart),
    )
    .await
    .unwrap_or_else(|_| Probe::unavailable(name, cwd, "Remote resource probe timed out"));
    probe.agent = agent;
    probe.model = model;
    probe
}
async fn remote_probe_inner(
    remote: RemoteStatus,
    cwd: PathBuf,
    model: Option<String>,
    agent: String,
    smart: bool,
) -> Probe {
    let name = remote.spec.name.clone();
    if !remote.state.is_up() {
        return Probe::unavailable(name, cwd, "Machine is not connected");
    }
    let started = Instant::now();
    let result: Result<Probe> = async {
        if let Some(host) = remote.spec.host.strip_prefix("relay:") {
            let (status, body) = crate::relay_client::post_once(
                host,
                "/agent-resources/probe",
                &serde_json::to_string(&json!({"cwd":cwd,"model":model,"agent":agent,"smart":smart}))?,
            )
            .await?;
            ensure!(status == 200 && body.len() <= 65536, "Invalid resource probe response");
            serde_json::from_slice(&body).context("Invalid resource probe response")
        } else {
            bail!("Manual SSH remotes have been removed; only account connections are supported")
        }
    }
    .await;
    match result {
        Ok(mut probe)
            if probe.agent == agent
                && probe.cwd == cwd
                && (probe.model == model || (agent == "codex" && probe.model.is_none())) =>
        {
            probe.machine = name;
            probe.probe_ms = started.elapsed().as_millis() as u64;
            probe
        }
        _ => Probe::unavailable(name, cwd, "Remote capabilities, path or quota response is unverified"),
    }
}

fn resource_key(probe: &Probe) -> String {
    // Preserve the original Codex/default-model slot on existing pools.
    // Other providers/models get distinct capability records.
    if probe.agent == "codex" && probe.model.is_none() {
        digest(format!("{}:{}", probe.machine, probe.cwd.display()).as_bytes())
    } else {
        digest(
            format!(
                "{}:{}:{}:{:?}",
                probe.agent,
                probe.machine,
                probe.cwd.display(),
                probe.model
            )
            .as_bytes(),
        )
    }
}

pub(crate) async fn refresh_agent(
    cwd: &Path,
    cwds: &[String],
    model: Option<String>,
    agent: &str,
) -> Result<Vec<Probe>> {
    refresh_agents(cwd, cwds, model, agent, false).await
}

pub(crate) async fn refresh_agents(
    cwd: &Path,
    cwds: &[String],
    model: Option<String>,
    agent: &str,
    smart: bool,
) -> Result<Vec<Probe>> {
    let targets: Vec<String> = if agent == "all" {
        ensure!(
            model.is_none(),
            "--model cannot be combined with --agent all"
        );
        ["codex", "claude", "antigravity", "grok"]
            .into_iter()
            .map(str::to_owned)
            .collect()
    } else {
        ensure!(supported_agent(agent), "Unsupported Agent");
        vec![agent.to_owned()]
    };
    ensure!(cwd.is_absolute(), "--cwd must be an absolute task directory");
    let paths = mapping(cwds)?;
    let remotes = tokio::time::timeout(Duration::from_secs(10), async {
        let mut client = crate::client::Client::connect().await?;
        let Response::Remotes { remotes } = client.request(Request::ListRemotes).await? else {
            bail!("Resource machine list is unverified")
        };
        Ok::<_, anyhow::Error>(remotes)
    })
    .await
    .context("Resource machine list read timed out; nothing was created")??;
    let mut jobs = Vec::new();
    let local = paths
        .get("local")
        .cloned()
        .unwrap_or_else(|| cwd.to_owned());
    let active_remotes: Vec<_> = remotes
        .into_iter()
        .filter(|r| !r.is_self && r.spec.auto)
        .collect();
    for target in &targets {
        let local_cwd = local.clone();
        let local_model = model.clone();
        let local_agent = target.clone();
        jobs.push(futures_util::future::Either::Left(async move {
            local_probe_agent_with_mode(local_cwd, local_model, local_agent, smart).await
        }));
        for remote in &active_remotes {
            let path = paths
                .get(&remote.spec.name)
                .cloned()
                .unwrap_or_else(|| cwd.to_owned());
            let r = remote.clone();
            let r_model = model.clone();
            let r_agent = target.clone();
            jobs.push(futures_util::future::Either::Right(async move {
                (remote_probe(r, path, r_model, r_agent, smart).await, true)
            }));
        }
    }
    let mut results: Vec<(Probe, bool)> = stream::iter(jobs).buffer_unordered(4).collect().await;
    results.sort_by(|(a, _), (b, _)| a.machine.cmp(&b.machine).then(a.agent.cmp(&b.agent)));
    let time = now();
    let mut db = database()?;
    db.transaction(|tx| {
        for (probe, probed) in &results {
            if !*probed {
                continue;
            }
            let key = resource_key(probe);
            put(tx, "resources", &key, &serde_json::to_vec(probe)?, 0)?;
            observations::record_probe_observation(tx, probe, "native_probe", time)?;
            if probe.machine == "local" {
                observations::record_probe_outcome(
                    tx,
                    &probe.machine,
                    &probe.agent,
                    probe.installed,
                    probe.quota.is_some(),
                    probe.reason.as_deref(),
                    time,
                )?;
            }
        }
        Ok(())
    })?;
    let probes: Vec<Probe> = results.into_iter().map(|(p, _)| p).collect();
    record_control_stops(&mut db, &probes, time)?;
    Ok(probes)
}
/// Every report for one subscription constrains every machine using that account.
fn record_control_stops(db: &mut Store, probes: &[Probe], time: u64) -> Result<()> {
    let observed=db.transaction(|tx| quota::record_stops(tx,probes,time))?;
    // Sync failure must not undo the durable local stop or local admission result.
    let _=quota::sync_observations(&texo_proto::paths::root(),&observed,time);
    Ok(())
}
fn ranked(probes: &[Probe], minimum: f64, time: u64) -> Vec<Probe> {
    let mut quota = BTreeMap::<String, f64>::new();
    for p in probes {
        if let (Some(q), Some(r)) = (&p.quota, p.quota_remaining(time)) {
            quota
                .entry(quota::pool(p).unwrap_or(&q.account).to_owned())
                .and_modify(|v| *v = v.min(r))
                .or_insert(r);
        }
    }
    let mut candidates: Vec<_> = probes
        .iter()
        .filter(|p| {
            quota::quota_reason(p,probes,p.agent=="claude",MAX_AGE,time,60,70).is_none()
                && p.remaining(time).is_some()
                && p.quota
                    .as_ref()
                    .and_then(|q| quota.get(quota::pool(p).unwrap_or(&q.account)))
                    .is_some_and(|r| *r >= minimum)
        })
        .cloned()
        .collect();
    candidates.sort_by(|a, b| {
        a.active
            .cmp(&b.active)
            .then_with(|| {
                a.load_per_cpu
                    .unwrap_or(f64::INFINITY)
                    .total_cmp(&b.load_per_cpu.unwrap_or(f64::INFINITY))
            })
            .then(a.probe_ms.cmp(&b.probe_ms))
            .then_with(|| {
                let remaining = |p: &Probe| {
                    p.quota
                        .as_ref()
                        .and_then(|q| quota.get(quota::pool(p).unwrap_or(&q.account)))
                        .copied()
                        .unwrap_or(0.0)
                };
                remaining(b).total_cmp(&remaining(a))
            })
            .then((a.machine == "local").cmp(&(b.machine == "local")))
            .then(a.machine.cmp(&b.machine))
    });
    candidates
}
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Route {
    pub request_id: String,
    pub fingerprint: String,
    pub machine: String,
    pub cwd: PathBuf,
    pub account: String,
    pub resource_scope: String,
    pub status: String,
    pub session: Option<String>,
    pub selected_at: u64,
    #[serde(default = "default_agent")]
    pub agent: String,
    #[serde(default)]
    pub model: Option<String>,
    #[serde(default)]
    pub policy_tier: Option<usize>,
}
pub(crate) fn lookup(request_id: &str, fingerprint: &str) -> Result<Option<Route>> {
    let db = database()?;
    let value = get(db.connection(), "routes", request_id)?
        .map(|b| serde_json::from_slice::<Route>(&b))
        .transpose()?;
    if let Some(value) = &value {
        ensure!(
            value.fingerprint == fingerprint,
            "Routing parameters changed for the same request ID; session was not created again"
        );
    }
    Ok(value)
}
pub(crate) fn reserve(
    request_id: &str,
    fingerprint: &str,
    probes: &[Probe],
    minimum: f64,
) -> Result<Route> {
    let mut db = database()?;
    reserve_in(&mut db, request_id, fingerprint, probes, minimum, now())
}
fn reserve_in(
    db: &mut Store,
    id: &str,
    fingerprint: &str,
    probes: &[Probe],
    minimum: f64,
    time: u64,
) -> Result<Route> {
    record_control_stops(db,probes,time)?;
    let observed=db.transaction(|tx| quota::record_minimum(tx,probes,time,minimum))?;
    let _=quota::sync_observations(&texo_proto::paths::root(),&observed,time);
    reserve_ordered(
        db,
        id,
        fingerprint,
        ranked(probes, minimum, time),
        time,
        None,
    )
}
fn reserve_ordered(
    db: &mut Store,
    id: &str,
    fingerprint: &str,
    candidates: Vec<Probe>,
    time: u64,
    policy: Option<&Policy>,
) -> Result<Route> {
    let stops=quota::active_stops(&texo_proto::paths::root(),db.connection(),time)?;
    let candidates=candidates.into_iter().filter(|p| quota::held(&stops,p,time,60,70).is_none()).collect::<Vec<_>>();
    db.transaction(|tx| {
        if let Some(bytes)=get(tx,"routes",id)? {
            let route:Route=serde_json::from_slice(&bytes)?;
            ensure!(route.fingerprint==fingerprint,"Routing parameters changed for the same request ID");
            return Ok(route);
        }
        let pending:Vec<Route>=rows(tx,"routes")?.into_iter().map(|(_,b)|serde_json::from_slice(&b)).collect::<std::result::Result<_,_>>()?;
        let choice=candidates.into_iter().find(|p|!pending.iter().any(|r|r.status=="selected" && p.quota.as_ref().is_some_and(|q|q.account==r.account)))
            .context("No Agent resource meets installation, current quota, directory and account occupancy requirements; no session was created. Run texo session resources list for details")?;
        let tier = policy.and_then(|p| p.providers.iter().position(|t| t.agent == choice.agent && t.model == choice.model));
        let route=Route{agent:choice.agent,model:choice.model,policy_tier:tier,request_id:id.into(),fingerprint:fingerprint.into(),machine:choice.machine,cwd:choice.cwd,
            account:choice.quota.context("Account evidence is missing")?.account,resource_scope:choice.resource_scope.context("Execution host identity is missing")?,status:"selected".into(),session:None,selected_at:time};
        put(tx,"routes",id,&serde_json::to_vec(&route)?,0)?;
        Ok(route)
    })
}
pub(crate) fn created(mut route: Route, session: String) -> Result<Route> {
    route.session = Some(session);
    route.status = "created".into();
    let mut db = database()?;
    db.transaction(|tx| {
        put(
            tx,
            "routes",
            &route.request_id,
            &serde_json::to_vec(&route)?,
            0,
        )
    })?;
    Ok(route)
}
/// Replays must resolve the original host before any creation. When that host
/// confirms no receipt, recheck the original account/quota; never use old headroom
/// to start a previously unaccepted task or follow a repointed machine alias.
pub(crate) async fn verify_route(
    route: &Route,
    retry: bool,
    model: Option<String>,
    minimum: f64,
    require_supervision: bool,
    tier: Option<&Tier>,
) -> Result<()> {
    let at = (route.machine != "local").then_some(route.machine.as_str());
    let mut client = crate::broker(at).await?;
    let Response::CreationScope { scope } = client.request(Request::CreationScope).await? else {
        bail!("Original execution host identity is unverified")
    };
    ensure!(
        scope == route.resource_scope,
        "Execution machine identity changed; original route was not recreated"
    );
    if !retry {
        return Ok(());
    }
    let Response::Creation { receipt, .. } = client
        .request(Request::GetCreation {
            request_id: route.request_id.clone(),
            resource: Some(scope),
        })
        .await?
    else {
        bail!("Original creation receipt is unverified; cannot replay")
    };
    if let Some(receipt) = receipt {
        ensure!(
            receipt.intent.request_id == route.request_id
                && receipt.intent.resource.as_deref() == Some(&route.resource_scope)
                && route
                    .session
                    .as_deref()
                    .is_none_or(|id| id == receipt.session.as_str()),
            "Creation receipt does not belong to the original route"
        );
        return Ok(());
    }
    ensure!(
        route.status != "created",
        "Previously confirmed creation receipt is missing; cannot start a replacement session"
    );
    let probe = if route.machine == "local" {
        local_probe_agent(route.cwd.clone(), model, route.agent.clone()).await
    } else {
        let mut caller = crate::broker(None).await?;
        let Response::Remotes { remotes } = caller.request(Request::ListRemotes).await? else {
            bail!("Original remote list is unverified")
        };
        let remote = remotes
            .into_iter()
            .find(|r| r.spec.name == route.machine && !r.is_self)
            .context("Original machine is not in the resource list")?;
        remote_probe(remote, route.cwd.clone(), model, route.agent.clone(), false).await
    };
    let mut db=database()?;
    record_control_stops(&mut db,std::slice::from_ref(&probe),now())?;
    let stops=quota::active_stops(&texo_proto::paths::root(),db.connection(),now())?;
    ensure!(quota::held(&stops,&probe,now(),60,70).is_none(),"Quota stop threshold reached across machines");
    ensure!(
        probe.resource_scope.as_deref() == Some(&route.resource_scope)
            && probe
                .quota
                .as_ref()
                .is_some_and(|q| q.account == route.account)
            && probe.remaining(now()).is_some_and(|r| r >= minimum)
            && (!require_supervision || probe.supervision),
        "Original request was not received, but the original machine's current quota, account or capabilities no longer meet requirements; no session was created or moved to another machine"
    );
    if let Some(tier) = tier {
        ensure!(
            tier.max_load_per_cpu.is_none_or(|limit| probe
                .load_per_cpu
                .is_some_and(|v| v.is_finite() && v <= limit))
                && tier.min_memory_available_percent.is_none_or(|limit| probe
                    .memory_available_percent
                    .is_some_and(|v| v.is_finite() && v >= limit)),
            "Original machine pressure does not meet policy; original request retained without creating on another machine"
        );
    }
    Ok(())
}
pub(crate) async fn probe_body(body: &[u8]) -> (u16, Vec<u8>) {
    let result: Result<Probe> = async {
        ensure!(body.len() <= 8192, "Resource probe request is too large");
        let value: Value = serde_json::from_slice(body)?;
        let cwd = PathBuf::from(value["cwd"].as_str().context("Absolute directory is missing")?);
        ensure!(cwd.is_absolute(), "Task directory must be absolute");
        let agent = value["agent"].as_str().unwrap_or("codex");
        ensure!(supported_agent(agent), "Unsupported Agent");
        let smart = value["smart"].as_bool().unwrap_or(false);
        let (probe, _) = local_probe_agent_with_mode(
            cwd,
            value["model"].as_str().map(str::to_owned),
            agent.into(),
            smart,
        )
        .await;
        Ok(probe)
    }
    .await;
    match result {
        Ok(value) => (200, serde_json::to_vec(&value).unwrap_or_default()),
        Err(_) => (400, b"{\"error\":\"invalid_resource_probe\"}".to_vec()),
    }
}
/// Add presentation fields to the CLI response only. Persisted probe evidence, route
/// fingerprints and the unchanged machine strings continue to address the original host.
fn present_resources(mut reply: Value, at: Option<&str>) -> Value {
    let labels = texo_proto::remote::RemoteLabels::load();
    let selected = crate::machine_names::MachineName::with_labels(at, &labels);
    let label = |machine: &str| {
        if machine == "local" { selected.display_name.clone() } else { labels.label(machine).to_owned() }
    };
    fn annotate(value: &mut Value, label: &impl Fn(&str) -> String) {
        match value {
            Value::Array(rows) => rows.iter_mut().for_each(|row| annotate(row, label)),
            Value::Object(fields) => {
                for child in fields.values_mut() {
                    annotate(child, label);
                }
                if let Some(name) = fields.get("machine").and_then(Value::as_str) {
                    fields.insert("display_name".into(), json!(label(name)));
                }
                if let Some(machines) = fields.get("machines").and_then(Value::as_array) {
                    let names: BTreeMap<_, _> = machines.iter().filter_map(Value::as_str)
                        .map(|name| (name, label(name))).collect();
                    fields.insert("machine_display_names".into(), json!(names));
                }
            }
            _ => {}
        }
    }
    annotate(&mut reply, &label);
    reply
}

pub async fn run(at: Option<&str>, action: Option<ResourceAction>, json: bool) -> Result<()> {
    let human_table = action.is_none() && !json;
    let action = action.unwrap_or(ResourceAction::List);
    ensure!(
        at.is_none(),
        "Resource pool is managed by the initiating Core; refresh collects remote status"
    );
    match action {
        ResourceAction::List => {
            let db = database()?;
            let labels = texo_proto::remote::RemoteLabels::load();
            let selected = crate::machine_names::MachineName::with_labels(at, &labels);
            let mut values = Vec::new();
            let snapshots = rows(db.connection(), "resources")?;
            if human_table {
                if snapshots.is_empty() {
                    println!("No resource snapshots have been registered");
                    return Ok(());
                }
                println!("Machine name\tMachine ID\tAgent\tStatus\tDirectory");
            }
            let time = now();
            for (_, bytes) in snapshots {
                let probe: Probe = serde_json::from_slice(&bytes)?;
                let fresh = probe.remaining(time).is_some();
                let name = if probe.machine == "local" {
                    &selected.display_name
                } else {
                    labels.label(&probe.machine)
                };
                if human_table {
                    let status = probe.reason.as_deref().unwrap_or(if fresh { "quota valid" } else { "quota unverified" });
                    println!("{name}\t{}\t{}\t{status}\t{}", probe.machine, probe.agent, probe.cwd.display());
                } else {
                    let mut value = serde_json::to_value(&probe)?;
                    value["display_name"] = json!(name);
                    values.push(json!({"fresh":fresh,"resource":value}));
                }
            }
            if !human_table {
                println!("{}", json!({"version":1,"resources":values}));
            }
        }
        ResourceAction::Refresh(args) => println!(
            "{}",
            present_resources(json!({"version":1,"resources":refresh_agents(&args.cwd,&args.cwds,args.model,&args.agent,args.smart).await?}), at)
        ),
        ResourceAction::Watch {
            refresh: args,
            seconds,
        } => loop {
            let values =
                refresh_agents(&args.cwd, &args.cwds, args.model.clone(), &args.agent, args.smart).await?;
            println!(
                "{}",
                present_resources(json!({"version":1,"checked_at":now(),"resources":values}), at)
            );
            tokio::time::sleep(Duration::from_secs(seconds)).await;
        },
        ResourceAction::Route { request_id } => {
            let db = database()?;
            let route = get(db.connection(), "routes", &request_id)?
                .map(|b| serde_json::from_slice::<Value>(&b))
                .transpose()?;
            println!("{}", present_resources(json!({"version":1,"route":route}), at));
        }
        ResourceAction::Report { file } => {
            publish_report(&std::fs::read(file)?).await?;
            println!("{}", json!({"version":1,"reported":true}));
        }
        ResourceAction::Probe { cwd, model, agent } => {
            println!(
                "{}",
                serde_json::to_string(&local_probe_agent(cwd, model, agent).await)?
            )
        }
    }
    Ok(())
}

#[cfg(texo_internal)]
#[derive(Clone, Debug, Deserialize)]
pub(crate) struct DispatchCandidateInput {
    pub machine: String,
    pub cwd: PathBuf,
}

#[cfg(texo_internal)]
#[derive(Clone, Debug, Deserialize)]
pub(crate) struct DispatchSelectInput {
    pub candidates: Vec<DispatchCandidateInput>,
    #[serde(default)]
    pub agent: Option<String>,
    #[serde(default)]
    pub model: Option<String>,
    #[serde(default)]
    pub policy: Option<Policy>,
    #[serde(default)]
    pub min_remaining_percent: Option<u8>,
    #[serde(default = "default_dispatch_agent")]
    pub default_agent: String,
}

#[cfg(texo_internal)]
fn default_dispatch_agent() -> String {
    "antigravity".into()
}

#[cfg(texo_internal)]
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub(crate) struct DispatchSelection {
    pub machine: String,
    pub agent: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    pub cwd: PathBuf,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub resource_scope: Option<String>,
}

#[cfg(texo_internal)]
#[derive(Clone, Debug, Serialize, Deserialize)]
pub(crate) struct DispatchSelectOutput {
    pub selected: Option<DispatchSelection>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub retry_after_secs: Option<u64>,
    #[serde(default)]
    pub probes: Vec<Probe>,
}

#[cfg(texo_internal)]
fn select_from_probes(
    input: &DispatchSelectInput,
    probes: &[Probe],
    stops: &[quota::Stop],
    time: u64,
) -> DispatchSelectOutput {
    let minimum = f64::from(input.min_remaining_percent.unwrap_or(20).clamp(1, 100));
    let ordered = if let Some(policy) = &input.policy {
        policy
            .eligible(probes, time)
            .into_iter()
            .filter(|p| {
                input.agent.as_ref().is_none_or(|a| p.agent == *a)
                    && input.model.as_ref().is_none_or(|m| p.model.as_ref() == Some(m))
            })
            .collect::<Vec<_>>()
    } else {
        let target_agent = input.agent.as_deref().unwrap_or(&input.default_agent);
        ranked(probes, minimum, time)
            .into_iter()
            .filter(|p| {
                p.agent == target_agent
                    && input.model.as_ref().is_none_or(|m| p.model.as_ref() == Some(m))
            })
            .collect::<Vec<_>>()
    };

    let winner = ordered.into_iter().find(|p| {
        quota::held(stops, p, time, 60, 70).is_none()
            && p.remaining(time).is_some()
            && p.resource_scope.as_ref().is_some_and(|s| !s.is_empty())
    });

    if let Some(choice) = winner {
        return DispatchSelectOutput {
            selected: Some(DispatchSelection {
                machine: choice.machine,
                agent: choice.agent,
                model: choice.model,
                cwd: choice.cwd,
                resource_scope: choice.resource_scope,
            }),
            reason: None,
            retry_after_secs: None,
            probes: probes.to_vec(),
        };
    }

    let mut reason: Option<String> = None;
    let mut retry_after: Option<u64> = None;
    for p in probes {
        if let Some((held_reason, reset_at)) = quota::held(stops, p, time, 60, 70) {
            reason.get_or_insert_with(|| held_reason.to_owned());
            if reset_at > time {
                let wait = reset_at - time;
                retry_after = Some(retry_after.map_or(wait, |cur| cur.min(wait)));
            }
        } else if let Some(qr) =
            quota::quota_reason(p, probes, p.agent == "claude", MAX_AGE, time, 60, 70)
            && matches!(qr, "quota_hard_stop" | "quota_paused" | "quota_blocked")
        {
            reason.get_or_insert_with(|| qr.to_owned());
            if let Some(min_reset) = p
                .quota
                .as_ref()
                .and_then(|q| q.windows.iter().map(|w| w.resets_at).filter(|t| *t > time).min())
            {
                let wait = min_reset - time;
                retry_after = Some(retry_after.map_or(wait, |cur| cur.min(wait)));
            }
        }
    }

    DispatchSelectOutput {
        selected: None,
        reason: Some(reason.unwrap_or_else(|| "no_eligible_host".into())),
        retry_after_secs: retry_after,
        probes: probes.to_vec(),
    }
}

#[cfg(texo_internal)]
pub(crate) async fn dispatch_select_stdin() -> Result<()> {
    use std::io::Read;
    let mut raw = Vec::new();
    std::io::stdin()
        .take(256 * 1024 + 1)
        .read_to_end(&mut raw)
        .context("Failed to read dispatch-select input")?;
    ensure!(raw.len() <= 256 * 1024, "dispatch-select input too large");
    let input: DispatchSelectInput = serde_json::from_slice(&raw)?;
    ensure!(!input.candidates.is_empty(), "No dispatch candidates");
    for cand in &input.candidates {
        ensure!(
            cand.machine == "local" || texo_proto::validate_remote_name(&cand.machine).is_ok(),
            "Invalid candidate machine"
        );
        ensure!(cand.cwd.is_absolute(), "Candidate directory must be absolute");
    }

    let mut targets: Vec<(String, Option<String>)> = Vec::new();
    if let Some(policy) = &input.policy {
        policy.validate()?;
        for tier in &policy.providers {
            if input.agent.as_ref().is_some_and(|a| tier.agent != *a) {
                continue;
            }
            if input.model.as_ref().is_some_and(|m| tier.model.as_ref() != Some(m)) {
                continue;
            }
            let key = (tier.agent.clone(), tier.model.clone());
            if !targets.contains(&key) {
                targets.push(key);
            }
        }
    }
    if targets.is_empty() {
        let agent = input.agent.clone().unwrap_or_else(|| input.default_agent.clone());
        ensure!(supported_agent(&agent), "Unsupported Agent");
        targets.push((agent, input.model.clone()));
    }

    let need_remotes = input.candidates.iter().any(|c| c.machine != "local");
    let remotes = if need_remotes {
        if let Some(mut client) = crate::client::Client::connect_existing().await {
            match client.request(Request::ListRemotes).await {
                Ok(Response::Remotes { remotes }) => remotes,
                _ => Vec::new(),
            }
        } else {
            Vec::new()
        }
    } else {
        Vec::new()
    };

    let mut jobs = Vec::new();
    let mut unavailable = Vec::new();
    for cand in &input.candidates {
        for (agent, model) in &targets {
            if cand.machine == "local" {
                jobs.push(futures_util::future::Either::Left(local_probe_agent(
                    cand.cwd.clone(),
                    model.clone(),
                    agent.clone(),
                )));
            } else if let Some(remote) = remotes
                .iter()
                .find(|r| r.spec.name == cand.machine && !r.is_self)
                .cloned()
            {
                jobs.push(futures_util::future::Either::Right(remote_probe(
                    remote,
                    cand.cwd.clone(),
                    model.clone(),
                    agent.clone(),
                    false,
                )));
            } else {
                let mut miss = Probe::unavailable(
                    cand.machine.clone(),
                    cand.cwd.clone(),
                    "Machine is not connected",
                );
                miss.agent = agent.clone();
                miss.model = model.clone();
                unavailable.push(miss);
            }
        }
    }

    let mut probes: Vec<_> = stream::iter(jobs).buffer_unordered(4).collect().await;
    probes.extend(unavailable);
    probes.sort_by(|a, b| a.machine.cmp(&b.machine).then(a.agent.cmp(&b.agent)));
    let time = now();
    let mut db = database()?;
    record_control_stops(&mut db, &probes, time)?;
    let stops = quota::active_stops(&texo_proto::paths::root(), db.connection(), time)?;
    let result = select_from_probes(&input, &probes, &stops, time);
    println!("{}", serde_json::to_string(&result)?);
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    const TIME: u64 = 1_800_000_000;
    fn probe(machine: &str, account: &str, remaining: f64) -> Probe {
        Probe {
            machine: machine.into(),
            cwd: "/tasks/one".into(),
            agent: "codex".into(),
            checked_at: TIME,
            installed: true,
            version: Some("fixture".into()),
            quota: Some(Quota {
                account: account.into(),
                windows: vec![
                    Window {
                        id: "codex/primary".into(),
                        remaining,
                        resets_at: TIME + 3600,
                        duration_minutes: Some(300),
                        label: None,
                    },
                    Window {
                        id: "codex/secondary".into(),
                        remaining: 80.0,
                        resets_at: TIME + 604800,
                        duration_minutes: Some(10080),
                        label: None,
                    },
                ],
            }),
            resource_scope: Some(format!("scope-{machine}")),
            pool_evidence: None,
            active: 0,
            supervision: true,
            memory_available_percent: Some(75.0),
            model: None,
            load_per_cpu: Some(0.2),
            probe_ms: 50,
            reason: None,
        }
    }
    fn quota(used: f64) -> Value {
        json!({"rateLimits":{"limitId":"codex","primary":{"usedPercent":used,"resetsAt":TIME+3600},"secondary":{"usedPercent":40,"resetsAt":TIME+604800}}})
    }
    #[test]
    fn account_and_quota_are_verified_and_redacted() {
        let a = quota_from_codex(
            &json!({"account":{"type":"chatgpt","email":"Work@Example.test"}}),
            &quota(25.0),
            TIME,
        )
        .unwrap();
        let b=quota_from_codex(&json!({"account":{"type":"chatgpt","email":"work@example.test","id":"another-version-id"}}),&quota(25.0),TIME).unwrap();
        assert_eq!(a.account, b.account);
        assert_eq!(a.windows[0].remaining, 75.0);
        assert!(!serde_json::to_string(&a).unwrap().contains("example.test"));
        assert!(
            quota_from_codex(&json!({"account":{"type":"apiKey"}}), &quota(0.0), TIME).is_err()
        );
        assert!(
            quota_from_codex(&json!({"account":{"type":"chatgpt"}}), &quota(0.0), TIME).is_err()
        );
    }
    #[test]
    fn single_window_subscription_preserves_reported_capacity() {
        let account = json!({"account":{"type":"chatgpt","email":"work@example.test"}});
        let mut limits = quota(37.0);
        limits["rateLimits"]["primary"]["resetsAt"] = json!(TIME + 604800);
        limits["rateLimits"]["secondary"] = Value::Null;
        let parsed = quota_from_codex(&account, &limits, TIME).unwrap();
        assert_eq!(parsed.windows.len(), 1);
        assert_eq!(parsed.windows[0].remaining, 63.0);
        assert_eq!(parsed.windows[0].resets_at, TIME + 604800);
        limits["rateLimits"]["secondary"] = limits["rateLimits"]["primary"].take();
        let parsed = quota_from_codex(&account, &limits, TIME).unwrap();
        assert_eq!(parsed.windows.len(), 1);
        assert_eq!(parsed.windows[0].id, "codex/secondary");
        limits["rateLimitsByLimitId"] = json!({"codex": limits["rateLimits"].clone()});
        assert_eq!(
            quota_from_codex(&account, &limits, TIME)
                .unwrap()
                .windows
                .len(),
            1
        );
    }
    #[test]
    fn explicit_server_usage_denial_is_not_capacity() {
        let account = json!({"account":{"type":"chatgpt","email":"work@example.test"}});
        let mut limits = quota(0.0);
        limits["ordinaryUsageAllowed"] = json!(false);
        assert!(quota_from_codex(&account, &limits, TIME).is_err());
        limits["ordinaryUsageAllowed"] = json!(true);
        limits["rateLimits"]["rateLimitReachedType"] = json!("rateLimit");
        assert!(quota_from_codex(&account, &limits, TIME).is_err());
    }
    #[test]
    fn missing_expired_or_impossible_quota_is_not_capacity() {
        let account = json!({"account":{"type":"chatgpt","email":"work@example.test"}});
        let mut expired = quota(0.0);
        expired["rateLimits"]["primary"]["resetsAt"] = json!(TIME - 1);
        let mut incomplete = quota(0.0);
        incomplete["rateLimits"]["primary"] = Value::Null;
        incomplete["rateLimits"]["secondary"] = Value::Null;
        for limits in [expired, incomplete, quota(-1.0), quota(101.0), json!({})] {
            assert!(quota_from_codex(&account, &limits, TIME).is_err());
        }
    }
    #[test]
    fn unknown_stale_and_uninstalled_hosts_are_excluded() {
        let mut stale = probe("stale", "a", 90.0);
        stale.checked_at = TIME - 61;
        let mut missing = probe("missing", "b", 90.0);
        missing.installed = false;
        let mut unknown = probe("unknown", "c", 90.0);
        unknown.quota = None;
        let mut unavailable = probe("offline", "d", 90.0);
        unavailable.reason = Some("offline".into());
        assert_eq!(
            ranked(
                &[
                    stale,
                    missing,
                    unknown,
                    unavailable,
                    probe("ready", "e", 50.0)
                ],
                20.0,
                TIME
            )
            .iter()
            .map(|p| p.machine.as_str())
            .collect::<Vec<_>>(),
            vec!["ready"]
        );
    }
    #[test]
    fn one_account_headroom_cannot_be_multiplied_by_machines() {
        let values = [
            probe("a", "shared", 10.0),
            probe("b", "shared", 90.0),
            probe("c", "other", 40.0),
        ];
        let candidates = ranked(&values, 20.0, TIME);
        assert_eq!(candidates.len(), 1);
        assert_eq!(candidates[0].machine, "c");
        let mut unavailable = values[0].clone();
        unavailable.reason = Some("supervision unavailable".into());
        assert_eq!(
            ranked(
                &[unavailable, values[1].clone(), values[2].clone()],
                20.0,
                TIME
            )[0]
            .machine,
            "c"
        );
    }
    #[test]
    fn ranking_prefers_less_work_then_lower_load_then_latency() {
        let mut busy = probe("busy", "a", 80.0);
        busy.active = 3;
        let mut hot = probe("hot", "b", 80.0);
        hot.load_per_cpu = Some(2.0);
        let mut slow = probe("slow", "c", 80.0);
        slow.probe_ms = 5000;
        let ready = probe("ready", "d", 30.0);
        assert_eq!(
            ranked(&[busy, hot, slow, ready], 20.0, TIME)[0].machine,
            "ready"
        );
    }
    #[test]
    fn route_is_durable_and_never_reselected_on_retry() {
        let root = tempfile::tempdir().unwrap();
        let path = root.path().join("router.sqlite3");
        let mut db = Store::open(&path, "test-router").unwrap();
        let selected = reserve_in(
            &mut db,
            "request-a",
            "same",
            &[probe("host-a", "shared", 80.0)],
            20.0,
            TIME,
        )
        .unwrap();
        drop(db);
        let mut db = Store::open(&path, "test-router").unwrap();
        let retry = reserve_in(
            &mut db,
            "request-a",
            "same",
            &[probe("host-b", "other", 90.0)],
            20.0,
            TIME + 1000,
        )
        .unwrap();
        assert_eq!(selected.machine, retry.machine);
        assert_eq!(retry.status, "selected");
        assert!(reserve_in(&mut db, "request-a", "changed", &[], 20.0, TIME).is_err());
    }
    #[test]
    fn pending_creation_reserves_shared_account_atomically() {
        let root = tempfile::tempdir().unwrap();
        let path = root.path().join("router.sqlite3");
        let mut first = Store::open(&path, "test-router").unwrap();
        let values = [
            probe("host-a", "shared", 80.0),
            probe("host-b", "shared", 80.0),
        ];
        reserve_in(&mut first, "one", "a", &values, 20.0, TIME).unwrap();
        let mut second = Store::open(&path, "test-router").unwrap();
        assert!(reserve_in(&mut second, "two", "b", &values, 20.0, TIME).is_err());
        assert_eq!(rows(second.connection(), "routes").unwrap().len(), 1);
    }
    #[test]
    fn cwd_mapping_is_explicit_and_cannot_inject_a_command() {
        let map = mapping(&["worker=/tasks/path with spaces;$(touch nope)".into()]).unwrap();
        assert_eq!(
            map["worker"],
            PathBuf::from("/tasks/path with spaces;$(touch nope)")
        );
        assert!(mapping(&["worker=relative".into()]).is_err());
        assert!(mapping(&["worker=/a".into(), "worker=/b".into()]).is_err());
        assert!(mapping(&["../bad=/a".into()]).is_err());
    }
    #[tokio::test]
    async fn invalid_remote_probe_never_launches_an_agent() {
        for body in [
            vec![0; 8193],
            br#"{"cwd":"relative"}"#.to_vec(),
            br#"{}"#.to_vec(),
        ] {
            assert_eq!(probe_body(&body).await.0, 400);
        }
    }
    #[test]
    fn cli_is_opt_in_and_preserves_manual_spawn() {
        use crate::management::SessionAction;
        use crate::{Cli, Command};
        use clap::Parser;
        let args = [
            "texo",
            "session",
            "spawn",
            "--agent",
            "codex",
            "--parent",
            "main",
            "--title",
            "test",
            "--cwd",
            "/tasks/one",
        ];
        assert!(Cli::try_parse_from(args).is_ok());
        let mut branded = args;
        branded[4] = "texo-agent";
        assert!(Cli::try_parse_from(branded).is_ok());
        branded[4] = "ctx-agent";
        assert!(Cli::try_parse_from(branded).is_err());
        let mut automatic = args.to_vec();
        automatic.push("--auto-router");
        assert!(matches!(
            Cli::try_parse_from(automatic).unwrap().command,
            Command::Session {
                action: SessionAction::Spawn(_)
            }
        ));
        let mut invalid = args.to_vec();
        invalid.extend(["--route-cwd", "worker=/tasks/one"]);
        assert!(Cli::try_parse_from(invalid).is_err());
        for args in [
            vec!["texo", "session", "resources", "list"],
            vec!["texo", "session", "resources", "route", "request-a"],
            vec![
                "texo",
                "session",
                "resources",
                "watch",
                "--cwd",
                "/tasks/one",
                "--seconds",
                "300",
            ],
        ] {
            assert!(Cli::try_parse_from(args).is_ok());
        }
    }
    #[tokio::test]
    async fn codex_probe_reads_identity_and_limits_without_model_turns() {
        use std::os::unix::fs::PermissionsExt;
        let root = tempfile::tempdir().unwrap();
        let binary = root.path().join("mock-codex");
        let audit = root.path().join("audit");
        let script = format!(
            r#"#!/usr/bin/env python3
import sys,json
for line in sys.stdin:
 r=json.loads(line);m=r.get('method')
 with open({audit:?},'a') as f:f.write(m+'\n')
 if m=='initialized':continue
 if m=='initialize':v={{}}
 elif m=='account/read':v={{'account':{{'type':'chatgpt','email':'fixture@example.test'}}}}
 elif m=='account/rateLimits/read':v={{'rateLimits':{{'primary':{{'usedPercent':25,'resetsAt':4000000000}},'secondary':{{'usedPercent':30,'resetsAt':4000000000}}}}}}
 else:raise RuntimeError('Unexpected provider call: '+m)
 print(json.dumps({{'id':r['id'],'result':v}}),flush=True)
"#,
            audit = audit.display().to_string()
        );
        std::fs::write(&binary, script).unwrap();
        std::fs::set_permissions(&binary, std::fs::Permissions::from_mode(0o700)).unwrap();
        let quota = crate::codex_app::routing_probe(root.path(), &binary, &[], None)
            .await
            .unwrap();
        assert_eq!(quota.windows.len(), 2);
        let calls = std::fs::read_to_string(audit).unwrap();
        assert_eq!(
            calls.lines().collect::<Vec<_>>(),
            vec![
                "initialize",
                "initialized",
                "account/read",
                "account/rateLimits/read"
            ]
        );
        assert!(
            !serde_json::to_string(&quota)
                .unwrap()
                .contains("fixture@example.test")
        );
    }
    #[test]
    fn declarative_priority_gates_and_fallback() {
        let policy: Policy = serde_json::from_value(json!({"providers":[
            {"agent":"antigravity","model":"fast","min_remaining_percent":40,"max_load_per_cpu":0.8,"min_memory_available_percent":25},
            {"agent":"texo-agent","model":"deepseek-v4.1-flash","min_remaining_percent":20},
            {"agent":"codex"}]})).unwrap();
        policy.validate().unwrap();
        let mut preferred = probe("worker", "ag-account", 80.0);
        preferred.agent = "antigravity".into();
        preferred.model = Some("fast".into());
        preferred.active = 9;
        let mut api = probe("local", "api-account", 75.0);
        api.agent = "texo-agent".into();
        api.model = Some("deepseek-v4.1-flash".into());
        let codex = probe("local", "codex-account", 80.0);
        let mut probes = vec![codex, api, preferred];
        assert_eq!(policy.eligible(&probes, TIME)[0].agent, "antigravity");
        probes[2].load_per_cpu = Some(1.2);
        assert_eq!(policy.eligible(&probes, TIME)[0].agent, "texo-agent");
        probes[2].load_per_cpu = None;
        probes[1].checked_at = TIME - 61;
        assert_eq!(policy.eligible(&probes, TIME)[0].agent, "codex");
        probes[2].load_per_cpu = Some(0.1);
        probes[2].memory_available_percent = None;
        assert_eq!(policy.eligible(&probes, TIME)[0].agent, "codex");
        probes[2].memory_available_percent = Some(50.0);
        assert_eq!(policy.eligible(&probes, TIME)[0].agent, "antigravity");
        let mut shared = probes[2].clone();
        shared.model = Some("other-model".into());
        shared.quota.as_mut().unwrap().windows[0].remaining = 5.0;
        probes.push(shared);
        assert_eq!(
            policy.eligible(&probes, TIME)[0].agent,
            "codex",
            "account minima cross model/host boundaries"
        );
    }
    #[test]
    fn declarative_policy_rejects_invalid_and_duplicate_providers() {
        for raw in [
            json!({"providers":[]}),
            json!({"providers":[{"agent":"unknown"}]}),
            json!({"providers":[{"agent":"codex","min_remaining_percent":0}]}),
            json!({"providers":[{"agent":"codex","max_load_per_cpu":-1}]}),
            json!({"providers":[{"agent":"codex"},{"agent":"codex"}]}),
        ] {
            let policy: Policy = serde_json::from_value(raw).unwrap();
            assert!(policy.validate().is_err());
        }
    }
    #[test]
    fn normalized_provider_reports_fail_closed_and_reject_secrets() {
        let raw = json!({"agent":"texo-agent","model":"deepseek-v4.1-flash","checked_at":TIME,
            "resource_scope":"scope","quota":{"account":"a".repeat(64),"windows":[{"id":"budget","remaining":75,"resets_at":TIME+300}]}});
        let mut report: QuotaReport = serde_json::from_value(raw.clone()).unwrap();
        policy::validate_report(&report, TIME).unwrap();
        report.checked_at = TIME - 61;
        assert!(policy::validate_report(&report, TIME).is_err());
        report.checked_at = TIME;
        report.quota.windows[0].resets_at = TIME;
        assert!(policy::validate_report(&report, TIME).is_err());
        let mut secret = raw;
        secret["api_key"] = json!("must-not-be-stored");
        assert!(serde_json::from_value::<QuotaReport>(secret).is_err());
    }
    #[test]
    fn multi_provider_reservation_stays_pinned_after_policy_fallback() {
        let temp = tempfile::tempdir().unwrap();
        let mut db = Store::open(
            &temp.path().join("resources.sqlite3"),
            "texo-agent-resources-v1",
        )
        .unwrap();
        let mut acp = probe("worker", "shared", 80.0);
        acp.agent = "opencode".into();
        let codex = probe("local", "different", 80.0);
        let first = reserve_ordered(
            &mut db,
            "a",
            "fingerprint",
            vec![acp.clone(), codex.clone()],
            TIME,
            None,
        )
        .unwrap();
        assert_eq!(first.agent, "opencode");
        let second =
            reserve_ordered(&mut db, "b", "other", vec![acp, codex.clone()], TIME, None).unwrap();
        assert_eq!(
            second.agent, "codex",
            "pending account occupancy falls through before creation"
        );
        let retry =
            reserve_ordered(&mut db, "a", "fingerprint", vec![codex], TIME + 99, None).unwrap();
        assert_eq!(retry.agent, first.agent);
        assert_eq!(retry.machine, first.machine);
        assert!(reserve_ordered(&mut db, "a", "changed", vec![], TIME + 99, None).is_err());
    }

    #[cfg(texo_internal)]
    #[test]
    fn dispatch_select_enforces_claude_stop_line_and_policy_fallback() {
        let mut claude = probe("local", "claude-acc", 35.0);
        claude.agent = "claude".into();
        claude.quota = Some(Quota {
            account: "claude-acc".into(),
            windows: vec![
                Window {
                    id: "five_hour".into(),
                    remaining: 35.0,
                    resets_at: TIME + 900,
                    duration_minutes: Some(300),
                    label: None,
                },
                Window {
                    id: "seven_day".into(),
                    remaining: 80.0,
                    resets_at: TIME + 604800,
                    duration_minutes: Some(10080),
                    label: None,
                },
            ],
        });
        let mut antigravity = probe("worker", "ag-acc", 80.0);
        antigravity.agent = "antigravity".into();
        let policy: Policy = serde_json::from_value(json!({
            "providers": [
                { "agent": "claude", "min_remaining_percent": 20 },
                { "agent": "antigravity", "min_remaining_percent": 20 }
            ]
        }))
        .unwrap();
        let input = DispatchSelectInput {
            candidates: vec![
                DispatchCandidateInput {
                    machine: "local".into(),
                    cwd: "/tasks/one".into(),
                },
                DispatchCandidateInput {
                    machine: "worker".into(),
                    cwd: "/tasks/one".into(),
                },
            ],
            agent: None,
            model: None,
            policy: Some(policy),
            min_remaining_percent: None,
            default_agent: "antigravity".into(),
        };
        let out = select_from_probes(&input, &[claude.clone(), antigravity], &[], TIME);
        let sel = out.selected.expect("should fall back from paused Claude");
        assert_eq!(sel.agent, "antigravity");
        assert_eq!(sel.machine, "worker");

        let claude_only = DispatchSelectInput {
            candidates: vec![DispatchCandidateInput {
                machine: "local".into(),
                cwd: "/tasks/one".into(),
            }],
            agent: Some("claude".into()),
            model: None,
            policy: None,
            min_remaining_percent: Some(20),
            default_agent: "claude".into(),
        };
        let blocked = select_from_probes(&claude_only, &[claude], &[], TIME);
        assert!(blocked.selected.is_none());
        assert_eq!(blocked.reason.as_deref(), Some("quota_paused"));
        assert_eq!(blocked.retry_after_secs, Some(900));
    }

    #[cfg(texo_internal)]
    #[test]
    fn internal_edition_excludes_reserved_execution_hosts_from_routing() {
        for base in ["build-host", "build-host-alt"] {
            let upper = base.to_ascii_uppercase();
            for host in [
                base.to_string(),
                format!("{upper}.local"),
                format!("{upper}.LOCAL.local"),
            ] {
                let mut p = probe("local", "acc", 80.0);
                apply_host_exclusion(&mut p, &host);
                assert_eq!(
                    p.reason.as_deref(),
                    Some(texo_proto::control_plane::HOST_EXCLUDED),
                    "{host}"
                );
                assert!(p.remaining(TIME).is_none(), "{host}");
                assert!(ranked(&[p], 20.0, TIME).is_empty(), "{host}");
            }
        }
        let mut allowed = probe("local", "acc", 80.0);
        apply_host_exclusion(&mut allowed, "worker-host");
        assert!(allowed.reason.is_none());
        assert_eq!(allowed.remaining(TIME), Some(80.0));
        assert_eq!(ranked(&[allowed], 20.0, TIME).len(), 1);
    }

    #[cfg(not(texo_internal))]
    #[test]
    fn external_edition_does_not_exclude_reserved_hostnames_from_routing() {
        for base in ["build-host", "build-host-alt"] {
            let upper = base.to_ascii_uppercase();
            for host in [
                base.to_string(),
                format!("{upper}.local"),
                format!("{upper}.LOCAL.local"),
            ] {
                let mut p = probe("local", "acc", 80.0);
                apply_host_exclusion(&mut p, &host);
                assert!(p.reason.is_none(), "{host}");
                assert_eq!(p.remaining(TIME), Some(80.0), "{host}");
                assert_eq!(ranked(&[p], 20.0, TIME).len(), 1, "{host}");
            }
        }
        let mut allowed = probe("local", "acc", 80.0);
        apply_host_exclusion(&mut allowed, "worker-host");
        assert!(allowed.reason.is_none());
        assert_eq!(allowed.remaining(TIME), Some(80.0));
        assert_eq!(ranked(&[allowed], 20.0, TIME).len(), 1);
    }
}
