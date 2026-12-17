use super::*;

pub(crate) fn supported_agent(agent: &str) -> bool {
    matches!(
        agent,
        "codex"
            | "claude"
            | "texo-agent"
            | "antigravity"
            | "opencode"
            | "deepseek"
            | "minimax"
            | "kimi"
            | "grok"
    )
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct PoolEvidence {
    pub account_digest: String,
    pub entitlement_digest: String,
    pub source: String,
}
impl PoolEvidence {
    pub fn valid(&self, account: &str) -> bool {
        self.account_digest == account
            && self.entitlement_digest.len() == 64
            && self
                .entitlement_digest
                .bytes()
                .all(|c| c.is_ascii_hexdigit() && !c.is_ascii_uppercase())
            && self.entitlement_digest != account
            && !self.source.trim().is_empty()
    }
}
/// Machine-local provider collector contract. Contains no credentials or task text.
/// A billing budget is reported as an actual window, never invented as 5h/week.
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct QuotaReport {
    pub agent: String,
    pub model: Option<String>,
    pub checked_at: u64,
    pub resource_scope: String,
    pub quota: Quota,
    #[serde(default)]
    pub pool_evidence: Option<PoolEvidence>,
}
fn report_key(agent: &str, model: Option<&str>) -> String {
    digest(format!("{agent}:{model:?}").as_bytes())
}
pub(super) fn validate_report(report: &QuotaReport, time: u64) -> Result<()> {
    ensure!(
        supported_agent(&report.agent) && report.agent != "codex",
        "Codex uses native read-only probing"
    );
    ensure!(
        !report.resource_scope.is_empty(),
        "Quota report must pin the local Core identity"
    );
    ensure!(
        report.quota.account.len() == 64
            && report.quota.account.bytes().all(|b| b.is_ascii_hexdigit()),
        "Account only accepts a SHA-256 digest"
    );
    ensure!(
        report.checked_at <= time + 5 && time.saturating_sub(report.checked_at) <= MAX_AGE,
        "Quota report expired"
    );
    ensure!(
        !report.quota.windows.is_empty()
            && report.quota.windows.iter().all(|w| w.resets_at > time
                && w.remaining.is_finite()
                && (0.0..=100.0).contains(&w.remaining)),
        "Quota window is missing or invalid"
    );
    ensure!(
        report
            .pool_evidence
            .as_ref()
            .is_none_or(|e| e.valid(&report.quota.account)),
        "invalid entitlement evidence"
    );
    Ok(())
}
pub(crate) async fn publish_report(bytes: &[u8]) -> Result<()> {
    ensure!(bytes.len() <= 65536, "Quota report is too large");
    let mut report: QuotaReport = serde_json::from_slice(bytes)?;
    report.quota.account.make_ascii_lowercase();
    validate_report(&report, now())?;
    let mut client = crate::broker(None).await?;
    let Response::CreationScope { scope } = client.request(Request::CreationScope).await? else {
        bail!("Local identity is unknown")
    };
    ensure!(
        scope == report.resource_scope,
        "Only local reports are accepted; quota identities from other machines cannot be imported"
    );
    // Collectors supply a canonical provider/account digest, shared across adapters.
    // Never namespace by CLI agent: OpenCode and texo-agent may use one provider account.
    let key = report_key(&report.agent, report.model.as_deref());
    database()?.transaction(|tx| put(tx, "quota_reports", &key, &serde_json::to_vec(&report)?, 0))
}
pub(crate) fn read_report(agent: &str, model: Option<&str>) -> Result<QuotaReport> {
    let db = database()?;
    let bytes = get(db.connection(), "quota_reports", &report_key(agent, model))?
        .context("Quota report is missing")?;
    let report: QuotaReport = serde_json::from_slice(&bytes)?;
    validate_report(&report, now())?;
    Ok(report)
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Tier {
    pub agent: String,
    #[serde(default)]
    pub model: Option<String>,
    #[serde(default = "default_minimum")]
    pub min_remaining_percent: f64,
    #[serde(default)]
    pub max_load_per_cpu: Option<f64>,
    #[serde(default)]
    pub min_memory_available_percent: Option<f64>,
}
fn default_minimum() -> f64 {
    20.0
}
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Policy {
    pub providers: Vec<Tier>,
}
impl Policy {
    pub fn read(path: &Path) -> Result<Self> {
        let bytes = std::fs::read(path)?;
        ensure!(bytes.len() <= 65536, "Routing policy is too large");
        let policy: Self = serde_json::from_slice(&bytes)?;
        policy.validate()?;
        Ok(policy)
    }
    pub fn validate(&self) -> Result<()> {
        ensure!(
            !self.providers.is_empty() && self.providers.len() <= 32,
            "Routing policy requires 1–32 ordered candidates"
        );
        let mut seen = std::collections::BTreeSet::new();
        for tier in &self.providers {
            ensure!(
                seen.insert((tier.agent.clone(), tier.model.clone())),
                "Duplicate Agent/model in policy"
            );
            ensure!(supported_agent(&tier.agent), "Unsupported policy Agent");
            ensure!(
                tier.min_remaining_percent.is_finite()
                    && (1.0..=100.0).contains(&tier.min_remaining_percent),
                "Invalid quota gate"
            );
            ensure!(
                tier.max_load_per_cpu
                    .is_none_or(|v| v.is_finite() && v > 0.0)
                    && tier
                        .min_memory_available_percent
                        .is_none_or(|v| v.is_finite() && (0.0..=100.0).contains(&v)),
                "Invalid pressure gate"
            );
            ensure!(
                tier.model
                    .as_ref()
                    .is_none_or(|m| !m.trim().is_empty() && m.len() <= 128),
                "Invalid model"
            );
        }
        Ok(())
    }
    pub fn eligible(&self, probes: &[Probe], time: u64) -> Vec<Probe> {
        let mut candidates = Vec::new();
        for tier in &self.providers {
            // Aggregate account minima before applying host gates: a busy host's
            // valid quota report still constrains another host sharing its account.
            candidates.extend(
                ranked(probes, tier.min_remaining_percent, time)
                    .into_iter()
                    .filter(|p| {
                        p.agent == tier.agent
                            && p.model == tier.model
                            && tier.max_load_per_cpu.is_none_or(|limit| {
                                p.load_per_cpu.is_some_and(|v| v.is_finite() && v <= limit)
                            })
                            && tier.min_memory_available_percent.is_none_or(|limit| {
                                p.memory_available_percent
                                    .is_some_and(|v| v.is_finite() && v >= limit)
                            })
                    }),
            );
        }
        candidates
    }
}
pub(crate) fn reserve_policy(
    id: &str,
    fingerprint: &str,
    probes: &[Probe],
    policy: &Policy,
) -> Result<Route> {
    let time = now();
    let mut db = database()?;
    record_control_stops(&mut db,probes,time)?;
    for tier in &policy.providers {
        let matching=probes.iter().filter(|p|p.agent==tier.agent && p.model==tier.model).cloned().collect::<Vec<_>>();
        let observed=db.transaction(|tx| quota::record_minimum(tx,&matching,time,tier.min_remaining_percent))?;
        let _=quota::sync_observations(&texo_proto::paths::root(),&observed,time);
    }
    reserve_ordered(
        &mut db,
        id,
        fingerprint,
        policy.eligible(probes, time),
        time,
        Some(policy),
    )
}

pub(crate) async fn memory_available_percent() -> Option<f64> {
    #[cfg(target_os = "macos")]
    {
        let out = tokio::time::timeout(
            Duration::from_secs(2),
            tokio::process::Command::new("/usr/bin/memory_pressure")
                .arg("-Q")
                .kill_on_drop(true)
                .output(),
        )
        .await
        .ok()?
        .ok()?;
        if !out.status.success() {
            return None;
        }
        let text = String::from_utf8(out.stdout).ok()?;
        let value = text
            .lines()
            .find_map(|line| line.strip_prefix("System-wide memory free percentage: "))?
            .trim()
            .trim_end_matches('%')
            .parse::<f64>()
            .ok()?;
        (0.0..=100.0).contains(&value).then_some(value)
    }
    #[cfg(target_os = "linux")]
    {
        let text = std::fs::read_to_string("/proc/meminfo").ok()?;
        let field = |key: &str| {
            text.lines().find_map(|line| {
                line.strip_prefix(key)?
                    .split_whitespace()
                    .next()?
                    .parse::<f64>()
                    .ok()
            })
        };
        let value = 100.0 * field("MemAvailable:")? / field("MemTotal:")?;
        (0.0..=100.0).contains(&value).then_some(value)
    }
    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    {
        None
    }
}
