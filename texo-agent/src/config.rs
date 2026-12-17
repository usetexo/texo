use anyhow::{Context, Result, bail};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::{
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
};

#[derive(Clone, Default, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct Config {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub account: Option<GoAccount>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub default_profile_fixed: bool,
    #[serde(skip)]
    pub pinned: bool,
    #[serde(skip)]
    pub source_path: Option<PathBuf>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub provider_profiles: Vec<ProviderProfile>,
    pub base_url: Option<String>,
    pub model: Option<String>,
    /// Models picked across sessions with usage counts; the last selection is
    /// the default model for a new session on the same endpoint.
    #[serde(default)]
    pub recent_models: Vec<RecentModel>,
    /// Permission modes picked by the user across sessions with usage counts;
    /// the most frequently used selection becomes the default for new sessions.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub recent_permission_modes: Vec<RecentPermissionMode>,
    pub reasoning_effort: Option<String>,
    /// Explicit generation ceiling on this endpoint; None keeps provider defaults.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub max_output_tokens: Option<std::num::NonZeroU32>,
    pub api_key: Option<String>,
    pub api_key_command: Option<String>,
    #[serde(default)]
    pub bearer_auth: bool,
    #[serde(default)]
    pub provider: ProviderKind,
    #[serde(default)]
    pub models: Vec<String>,
    #[serde(default)]
    pub model_protocols: BTreeMap<String, ProviderKind>,
    /// Verified public effort capabilities cached with the model configuration.
    #[serde(default)]
    pub model_efforts: BTreeMap<String, crate::reasoning::Profile>,
    /// Explicit limits for models on the configured endpoint; these override discovery.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub model_contexts: BTreeMap<String, crate::context_budget::Limits>,
    #[serde(default)]
    pub skill_dirs: Vec<PathBuf>,
    /// Discover shared Codex/Claude/Agents skills; native and explicit directories always remain.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub skill_compatibility: Option<bool>,
    #[serde(default)]
    pub mcp_servers: BTreeMap<String, McpConfig>,
    #[serde(default)]
    pub hooks: BTreeMap<String, Vec<Hook>>,
    /// Optional legacy byte ceiling. Unset uses discovered/model token capacity.
    pub context_bytes: Option<usize>,
    /// Optional per-invocation ceiling for read-only delegate tool-use turns. None is unlimited.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub subagent_max_turns: Option<std::num::NonZeroUsize>,
    /// Project-scoped Markdown memory; enabled unless explicitly disabled.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub auto_memory: Option<bool>,
    /// Source ceiling also inherited by workers; prompt policy may only restrict it.
    #[serde(default, skip_serializing_if = "crate::source_policy::Policy::is_unrestricted")]
    pub source_policy: crate::source_policy::Policy,
    /// Explicit project bindings for read-only Claude Code / Codex local memories.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub memory_sources: Vec<crate::memory::external::Source>,
    /// Auto-discover this checkout's Claude Code memory and scoped Codex memories.
    /// Explicit bindings still take precedence; discovery never copies or mutates sources.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub memory_sources_auto: Option<bool>,
    /// Idle, source-preserving project memory organization.
    #[serde(default)]
    pub memory_maintenance: crate::memory::maintenance::Settings,
    /// Evidence-linked check notes; available by default, false explicitly disables.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub verification_checks: Option<bool>,
    /// Advertise core tools plus model-controlled discovery; false retains the full catalog.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub deferred_tools: Option<bool>,
    /// Explicit completion gates; ordinary notes never enable a gate themselves.
    #[serde(default)]
    pub completion_checks: CompletionChecks,
    #[serde(default)]
    pub compaction: crate::compaction::Settings,
    /// Per-call search result ceiling; omitted means five. May be raised to ten.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub web_search_max_results: Option<usize>,
    /// How long `request_user_input` waits before the question closes itself and the model is told
    /// to proceed on its own judgment. Omitted waits indefinitely, as an unanswered question used
    /// to.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub question_timeout_seconds: Option<u64>,
    #[serde(default)]
    pub sandbox: Sandbox,
    #[serde(default)]
    pub lsp_servers: BTreeMap<String, LspConfig>,
    #[serde(default)]
    pub plugins: Vec<PathBuf>,
    #[serde(default)]
    pub auto_approve: AutoApprove,
    #[serde(default)]
    pub permission_review: PermissionReview,
    /// Machine-wide default; endpoint snapshots contain only explicit overrides.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub global_permission_review: Option<PermissionReview>,
}

#[derive(Clone, Default, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct CompletionChecks {
    #[serde(default)]
    pub acceptance: bool,
    #[serde(default)]
    pub delivery_review: bool,
}

/// Account metadata in the private configuration. A missing account is the legacy endpoint slot.
#[derive(Clone, Deserialize, Serialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct GoAccount {
    pub profile_id: String,
    #[serde(default)]
    pub label: String,
    #[serde(default)]
    pub priority: u32,
    #[serde(default = "enabled")]
    pub enabled: bool,
    #[serde(default)]
    pub pool: Option<String>,
}
fn enabled() -> bool { true }

impl GoAccount {
    fn legacy(base: Option<&str>) -> Self {
        use sha2::{Digest, Sha256};
        let base = base.unwrap_or(crate::settings::default_url(ProviderKind::OpencodeGo)).trim_end_matches('/');
        Self {
            profile_id: format!("legacy-{:x}", Sha256::digest(base.as_bytes())),
            label: String::new(), priority: 0, enabled: true, pool: None,
        }
    }

    fn inherits(account: Option<&Self>, base: Option<&str>) -> bool {
        account.is_none_or(|a| a.enabled && a.pool.is_none() && a.profile_id.starts_with("legacy-")
            && a.profile_id == Self::legacy(base).profile_id)
    }

    pub(crate) fn validate(&self, provider: ProviderKind) -> Result<()> {
        if provider != ProviderKind::OpencodeGo || self.profile_id.is_empty()
            || self.profile_id.len() > 80 || !self.profile_id.bytes().all(|c| c.is_ascii_alphanumeric() || b"_-.".contains(&c))
            || self.pool.as_ref().is_some_and(|name| name.trim().is_empty()) {
            bail!("Go 套餐标识或号池配置无效");
        }
        Ok(())
    }
}

/// Private endpoint snapshot. Never serialize this into session events or panel metadata.
#[derive(Clone, Default, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct ProviderProfile {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub account: Option<GoAccount>,
    pub base_url: Option<String>,
    pub model: Option<String>,
    pub reasoning_effort: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub max_output_tokens: Option<std::num::NonZeroU32>,
    pub api_key: Option<String>,
    pub api_key_command: Option<String>,
    #[serde(default)]
    pub bearer_auth: bool,
    #[serde(default)]
    pub provider: ProviderKind,
    #[serde(default)]
    pub models: Vec<String>,
    #[serde(default)]
    pub model_protocols: BTreeMap<String, ProviderKind>,
    /// Verified public effort capabilities cached with the model configuration.
    #[serde(default)]
    pub model_efforts: BTreeMap<String, crate::reasoning::Profile>,
    /// Explicit limits for models on the configured endpoint; these override discovery.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub model_contexts: BTreeMap<String, crate::context_budget::Limits>,
    #[serde(default)]
    pub permission_review: PermissionReview,
}

impl ProviderProfile {
    fn capture(config: &Config) -> Self {
        Self {
            account: config.account.clone(),
            provider: config.provider,
            base_url: config.base_url.clone(),
            model: config.model.clone(),
            reasoning_effort: config.reasoning_effort.clone(),
            max_output_tokens: config.max_output_tokens,
            api_key: config.api_key.clone(),
            api_key_command: config.api_key_command.clone(),
            bearer_auth: config.bearer_auth,
            models: config.models.clone(),
            model_protocols: config.model_protocols.clone(),
            model_efforts: config.model_efforts.clone(),
            model_contexts: config.model_contexts.clone(),
            permission_review: config.permission_review.clone(),
        }
    }
    fn apply(&self, config: &mut Config) {
        config.account = self.account.clone();
        config.provider = self.provider;
        config.base_url = self.base_url.clone();
        config.model = self.model.clone();
        config.reasoning_effort = self.reasoning_effort.clone();
        config.max_output_tokens = self.max_output_tokens;
        config.api_key = self.api_key.clone();
        config.api_key_command = self.api_key_command.clone();
        config.bearer_auth = self.bearer_auth;
        config.models = self.models.clone();
        config.model_protocols = self.model_protocols.clone();
        config.model_efforts = self.model_efforts.clone();
        config.model_contexts = self.model_contexts.clone();
        config.permission_review = self.permission_review.clone();
    }
}

impl Config {
    pub fn pin(&mut self, id: &str) -> Result<()> {
        let mut catalog = self.clone();
        catalog.archive_active();
        let mut selected = catalog.for_account(id).context("找不到指定的 Go 套餐")?;
        if selected.account.as_ref().is_none_or(|a| !a.enabled) { bail!("指定的 Go 套餐已停用"); }
        selected.pinned = true;
        *self = selected;
        Ok(())
    }

    pub fn refreshed(&self) -> Result<Self> {
        let Some(path) = &self.source_path else { return Ok(self.clone()); };
        let mut fresh = load(Some(path.clone()))?;
        if self.pinned && let Some(account) = &self.account { fresh.pin(&account.profile_id)?; }
        Ok(fresh)
    }

    pub fn legacy_credentials(&self) -> bool {
        GoAccount::inherits(self.account.as_ref(), self.base_url.as_deref())
    }

    pub fn for_account(&self, id: &str) -> Option<Self> {
        if self.account.as_ref().is_some_and(|a| a.profile_id == id) {
            return Some(self.clone());
        }
        let profile = self.provider_profiles.iter().find(|p| p.account.as_ref().is_some_and(|a| a.profile_id == id))?;
        let mut scoped = self.clone();
        profile.apply(&mut scoped);
        Some(scoped)
    }

    /// Only the official Go and Zen endpoints may inherit one another's credentials.
    /// An explicitly configured key/helper always wins; custom gateways stay isolated.
    pub fn credentials(&self) -> (Option<String>, Option<String>) {
        if self.api_key_command.is_some() || self.api_key.as_ref().is_some_and(|k| !k.trim().is_empty()) {
            return (self.api_key.clone(), self.api_key_command.clone());
        }
        let base = self.base_url.as_deref().unwrap_or(crate::settings::default_url(self.provider));
        if self.legacy_credentials() && crate::opencode::official(self.provider, base) {
            for profile in &self.provider_profiles {
                let base = profile.base_url.as_deref().unwrap_or(crate::settings::default_url(profile.provider));
                if GoAccount::inherits(profile.account.as_ref(), Some(base)) && crate::opencode::official(profile.provider, base)
                    && (profile.api_key_command.is_some() || profile.api_key.as_ref().is_some_and(|k| !k.trim().is_empty())) {
                    return (profile.api_key.clone(), profile.api_key_command.clone());
                }
            }
        }
        (None, None)
    }

    /// The peer channel shares official credentials but keeps its own models and reviewer.
    pub fn opencode_channel(&self, kind: ProviderKind) -> Option<Self> {
        if !kind.is_opencode() { return None; }
        let mut config = self.clone();
        config.archive_active();
        let base = crate::settings::default_url(kind);
        if let Some(saved) = config.for_endpoint(kind, base) { return Some(saved); }
        if !config.provider_profiles.iter().any(|p| crate::opencode::official(p.provider,
            p.base_url.as_deref().unwrap_or(crate::settings::default_url(p.provider)))) { return None; }
        ProviderProfile { provider: kind, base_url: Some(base.into()),
            model: Some(if kind == ProviderKind::OpencodeGo { "kimi-k2.6" } else { "big-pickle" }.into()),
            ..Default::default() }.apply(&mut config);
        Some(config)
    }

    pub fn for_endpoint(&self, kind: ProviderKind, base: &str) -> Option<Self> {
        let base = base.trim().trim_end_matches('/');
        if self.provider == kind && self.base_url.as_deref().unwrap_or(crate::settings::default_url(kind)).trim_end_matches('/') == base {
            return Some(self.clone());
        }
        let profile = self.provider_profiles.iter().find(|p| p.account.as_ref().is_none_or(|a| a.enabled) && p.provider == kind && p.base_url.as_deref().unwrap_or(crate::settings::default_url(kind)).trim_end_matches('/') == base)?;
        let mut scoped = self.clone();
        profile.apply(&mut scoped);
        Some(scoped)
    }

    pub(crate) fn archive_active(&mut self) {
        if self.model.as_deref().is_none_or(|m| m.is_empty()) { return; }
        let mut profile = ProviderProfile::capture(self);
        if self.provider == ProviderKind::OpencodeGo && profile.account.is_none() {
            profile.account = Some(GoAccount::legacy(self.base_url.as_deref()));
            self.account = profile.account.clone();
        }
        let base = self.base_url.as_deref().unwrap_or(crate::settings::default_url(self.provider))
            .trim_end_matches('/').to_owned();
        profile.base_url = Some(base.clone());
        self.provider_profiles.retain(|p| p.account.as_ref().map(|a| &a.profile_id) != profile.account.as_ref().map(|a| &a.profile_id) || p.provider != profile.provider || p.base_url.as_deref()
            .unwrap_or(crate::settings::default_url(p.provider)).trim_end_matches('/') != base);
        self.provider_profiles.push(profile);
    }
}

#[derive(Clone, Default, Deserialize, Serialize)]
#[serde(default, deny_unknown_fields)]
pub struct AutoApprove {
    /// Exact commands explicitly trusted by the user. No prefix or glob matching.
    pub commands: Vec<String>,
}

#[derive(Clone, Debug, PartialEq, Deserialize, Serialize)]
#[serde(default, deny_unknown_fields)]
pub struct PermissionReview {
    /// Same provider and credentials; independent of the conversation's model picker.
    pub model: Option<String>,
    /// Optional explicit channel. Provider and URL must be set together and name
    /// an already saved channel so its own protocol and credentials are used.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub provider: Option<ProviderKind>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub base_url: Option<String>,
    pub filter_tokens: u32,
    /// None selects the lowest supported filter effort; "default" omits the parameter.
    pub filter_effort: Option<String>,
    pub review_effort: Option<String>,
    pub review_tokens: u32,
    pub timeout_seconds: u64,
    /// Omitted by default: provider/model defaults differ. Unsupported values fail to manual.
    pub temperature: Option<f64>,
}
impl Default for PermissionReview {
    fn default() -> Self {
        Self {
            model: None,
            provider: None,
            base_url: None,
            filter_tokens: 2048,
            filter_effort: None,
            review_effort: None,
            review_tokens: 8192,
            timeout_seconds: 120,
            temperature: None,
        }
    }
}
impl PermissionReview {
    pub fn validate_global(&self) -> Result<()> {
        self.validate()?;
        if self != &Self::default()
            && (self.model.is_none() || self.provider.is_none() || self.base_url.is_none())
        {
            bail!("全局 Auto 审核必须指定已保存的渠道和模型。");
        }
        Ok(())
    }

    pub fn validate(&self) -> Result<()> {
        if self
            .model
            .as_ref()
            .is_some_and(|m| m.trim().is_empty() || m.len() > 256)
            || self.provider.is_some() != self.base_url.is_some()
            || self.base_url.as_ref().is_some_and(|url| {
                url.trim().is_empty()
                    || url.len() > 2048
                    || reqwest::Url::parse(url).ok().is_none_or(|u| {
                        !matches!(u.scheme(), "http" | "https")
                            || u.host_str().is_none()
                            || !u.username().is_empty()
                            || u.password().is_some()
                            || u.query().is_some()
                            || u.fragment().is_some()
                    })
            })
            || [&self.filter_effort, &self.review_effort].into_iter().flatten().any(|v|
                !matches!(v.as_str(), "default" | "none" | "minimal" | "low" | "medium" | "high" | "xhigh" | "max"))
            || !(1..=8192).contains(&self.filter_tokens)
            || !(64..=32768).contains(&self.review_tokens)
            || !(1..=120).contains(&self.timeout_seconds)
            || self
                .temperature
                .is_some_and(|t| !t.is_finite() || !(0.0..=1.0).contains(&t))
        {
            bail!("Invalid permission_review model or request limits");
        }
        Ok(())
    }
}

#[derive(Clone, Default, Deserialize, Serialize)]
#[serde(default, deny_unknown_fields)]
pub struct Sandbox {
    pub enabled: bool,
    pub network: bool,
    pub read_paths: Vec<PathBuf>,
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct RecentPermissionMode {
    pub mode: crate::protocol::Mode,
    #[serde(default)]
    pub uses: u64,
    #[serde(default)]
    pub last_used: u64,
}

/// One remembered model pick, scoped to the provider and endpoint it was made on.
/// `uses` counts menu selections and saved configurations; the most recent entry
/// on the session's endpoint becomes the default model for new sessions.
#[derive(Clone, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct RecentModel {
    pub provider: ProviderKind,
    pub base_url: String,
    pub model: String,
    #[serde(default)]
    pub reasoning_effort: Option<String>,
    #[serde(default)]
    pub effort_profile: crate::reasoning::Profile,
    #[serde(default)]
    pub uses: u64,
    #[serde(default)]
    pub last_used: u64,
}

const RECENT_MODELS_LIMIT: usize = 8;

fn record_recent(config: &mut Config, provider: &crate::provider::Provider) {
    let base = provider.base_url.trim_end_matches('/');
    // Keep rapid consecutive picks ordered even within one clock tick.
    let stamp = now().max(
        config.recent_models.iter().map(|e| e.last_used).max().unwrap_or(0).saturating_add(1),
    );
    match config.recent_models.iter().position(|e| {
        e.provider == provider.kind
            && e.base_url.trim_end_matches('/') == base
            && e.model == provider.model
    }) {
        Some(index) => {
            let existing = &mut config.recent_models[index];
            existing.uses += 1;
            existing.last_used = stamp;
            existing.reasoning_effort = provider.reasoning_effort.clone();
            existing.effort_profile = provider.effort_profile();
        }
        None => config.recent_models.push(RecentModel {
            provider: provider.kind,
            base_url: base.to_owned(),
            model: provider.model.clone(),
            reasoning_effort: provider.reasoning_effort.clone(),
            effort_profile: provider.effort_profile(),
            uses: 1,
            last_used: stamp,
        }),
    }
    config
        .recent_models
        .sort_by(|a, b| b.last_used.cmp(&a.last_used).then(b.uses.cmp(&a.uses)));
    // A busy supplier must not evict another supplier's last selected model.
    let mut count = 0;
    config.recent_models.retain(|entry| {
        if entry.provider != provider.kind || entry.base_url.trim_end_matches('/') != base {
            return true;
        }
        count += 1;
        count <= RECENT_MODELS_LIMIT
    });
}

/// The remembered model that should serve as the default for a new session on
/// `base_url`, if any was picked on this provider and endpoint before.
pub fn remembered_model_for<'a>(config: &'a Config, base_url: &'a str) -> Option<&'a RecentModel> {
    if config.pinned { return None; }
    let base_url = base_url.trim_end_matches('/');
    config
        .recent_models
        .iter()
        .filter(|e| {
            e.provider == config.provider
                && e.base_url.trim_end_matches('/') == base_url
                && !e.model.trim().is_empty()
        })
        .max_by_key(|e| (e.last_used, e.uses))
}

fn now() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as u64
}

/// Count one explicit model selection for cross-session recall.
pub fn remember(path: &Path, provider: &crate::provider::Provider) -> Result<()> {
    update_config(path, |config| { record_recent(config, provider); Ok(()) })
}

fn record_recent_permission_mode(config: &mut Config, mode: crate::protocol::Mode) {
    let stamp = now().max(
        config
            .recent_permission_modes
            .iter()
            .map(|e| e.last_used)
            .max()
            .unwrap_or(0)
            .saturating_add(1),
    );
    match config.recent_permission_modes.iter().position(|e| e.mode == mode) {
        Some(index) => {
            let existing = &mut config.recent_permission_modes[index];
            existing.uses += 1;
            existing.last_used = stamp;
        }
        None => config.recent_permission_modes.push(RecentPermissionMode {
            mode,
            uses: 1,
            last_used: stamp,
        }),
    }
    config
        .recent_permission_modes
        .sort_by(|a, b| b.uses.cmp(&a.uses).then(b.last_used.cmp(&a.last_used)));
}

/// The remembered permission mode that should serve as the default for a brand-new session.
/// Most frequently used wins, with the most recent pick breaking ties.
pub fn remembered_permission_mode(config: &Config) -> Option<crate::protocol::Mode> {
    config
        .recent_permission_modes
        .iter()
        .max_by_key(|e| (e.uses, e.last_used))
        .map(|e| e.mode)
}

/// Count one explicit permission mode selection for cross-session recall.
pub fn remember_permission_mode(path: &Path, mode: crate::protocol::Mode) -> Result<()> {
    update_config(path, |config| { record_recent_permission_mode(config, mode); Ok(()) })
}

/// Rewrite the configuration through one helper: no symlinks, a single exclusive
/// lock file, a fresh concurrent read, then the guarded workspace save.
fn update_config(path: &Path, apply: impl FnOnce(&mut Config) -> Result<()>) -> Result<()> {
    use std::os::unix::fs::OpenOptionsExt;
    let parent = path.parent().context("Missing configuration directory")?;
    if !parent.exists() {
        crate::workspace::private_dir(parent)?;
    }
    if std::fs::symlink_metadata(path).is_ok_and(|m| m.file_type().is_symlink()) {
        bail!("Configuration file must not be a symlink");
    }
    let lock = std::fs::OpenOptions::new()
        .create(true)
        .truncate(false)
        .read(true)
        .write(true)
        .mode(0o600)
        .open(path.with_extension("json.lock"))?;
    lock.try_lock()
        .context("Configuration is being saved elsewhere; retry")?;
    let mut config = read(path, false)?;
    apply(&mut config)?;
    crate::workspace::save(path, &config)
}

/// Update only model fields, preserving extensions and concurrent changes to unrelated settings.
pub fn save_model(
    path: &Path,
    provider: &crate::provider::Provider,
    replace_key: bool,
) -> Result<()> {
    save_model_with_review_default(path, provider, replace_key, None, false)
}

pub fn save_model_with_review_default(
    path: &Path,
    provider: &crate::provider::Provider,
    replace_key: bool,
    global_review: Option<&PermissionReview>,
    edit_account: bool,
) -> Result<()> {
    save_configuration(path, provider, replace_key, global_review, edit_account, None)
}

pub fn save_configuration(path: &Path, provider: &crate::provider::Provider, replace_key: bool,
    global_review: Option<&PermissionReview>, edit_account: bool, fixed: Option<bool>) -> Result<()> {
    provider.permission_review.validate()?;
    provider.validate_output_limit()?;
    if let Some(settings) = global_review { settings.validate_global()?; }
    update_config(path, |config| {
        if let Some(settings) = global_review {
            config.global_permission_review = (settings != &PermissionReview::default()).then(|| settings.clone());
        }
        if let Some(fixed) = fixed { config.default_profile_fixed = fixed; }
        else if config.provider != provider.kind { config.default_profile_fixed = false; }
        let target = if let Some(account) = &provider.account {
            account.validate(provider.kind)?;
            let target = config.for_account(&account.profile_id);
            if target.as_ref().is_some_and(|c| c.base_url.as_deref().unwrap_or(crate::settings::default_url(c.provider)).trim_end_matches('/') != provider.base_url) {
                bail!("该套餐标识已用于其他通道");
            }
            target
        } else {
            config.for_endpoint(provider.kind, &provider.base_url)
        };
        let has_saved_endpoint = target.is_some();
        config.archive_active();
        if let Some(target) = target {
            ProviderProfile::capture(&target).apply(config);
        } else if config.model.is_some() {
            config.api_key = None;
            config.api_key_command = None;
            config.models.clear();
            config.model_protocols.clear();
        }
        // Model-only clients do not edit generation budgets. Preserve the
        // freshly read endpoint value, including a concurrent config edit.
        if !has_saved_endpoint { config.max_output_tokens = None; }
        if config.provider != provider.kind
            || config
                .base_url
                .as_deref()
                .unwrap_or(crate::settings::default_url(config.provider))
                .trim_end_matches('/')
                != provider.base_url
        {
            config.model_efforts.clear();
            config.model_contexts.clear();
        }
        if edit_account || !has_saved_endpoint {
            config.account = provider.account.clone();
        }
        config.provider = provider.kind;
        config.base_url = Some(provider.base_url.clone());
        config.model = Some(provider.model.clone());
        config.reasoning_effort = provider.reasoning_effort.clone();
        // Cache the reported capabilities so a later launch keeps them offline.
        // A model can declare only a token-budget surface and no levels at all.
        let profile = provider.effort_profile();
        if !profile.levels.is_empty() || profile.budget.is_some() {
            config.model_efforts.insert(provider.model.clone(), profile);
        }
        config.bearer_auth = provider.bearer_auth;
        config.permission_review = provider.review_settings();
        // Blank-key switches keep the freshly read endpoint credential, including
        // concurrent rotations. A new endpoint or explicit replacement stores its own key/helper.
        let inherited = config.legacy_credentials() && !replace_key && crate::opencode::official(provider.kind, &provider.base_url)
            && config.api_key.is_none() && config.api_key_command.is_none()
            && config.credentials() != (None, None);
        if replace_key || !has_saved_endpoint && !inherited {
            config.api_key_command = provider.key_command.clone();
            config.api_key = (provider.key_command.is_none()
                && !(provider.kind == ProviderKind::OpencodeZen && provider.key == "public"))
                .then(|| provider.key.clone());
        }
        config.archive_active();
        record_recent(config, provider);
        Ok(())
    })
}

#[derive(Clone, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct LspConfig {
    pub command: String,
    #[serde(default)]
    pub args: Vec<String>,
    pub languages: Vec<String>,
}

#[derive(Clone, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct OAuthConfig {
    pub client_id: Option<String>,
    pub client_secret: Option<String>,
    #[serde(default)]
    pub scopes: Vec<String>,
    pub authorization_server: Option<String>,
}

#[derive(Clone, Copy, Debug, Default, Deserialize, Serialize, PartialEq, Eq, Hash, clap::ValueEnum)]
#[serde(rename_all = "kebab-case")]
pub enum ProviderKind {
    #[default]
    Openai,
    Anthropic,
    OpenaiResponses,
    OpencodeGo,
    OpencodeZen,
    QianfanTokenPlan,
    KimiCode,
}

impl ProviderKind {
    pub fn is_opencode(self) -> bool { matches!(self, Self::OpencodeGo | Self::OpencodeZen) }
}

#[derive(Clone, Default, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct McpConfig {
    #[serde(default)]
    pub command: String,
    pub url: Option<String>,
    pub bearer_token: Option<String>,
    pub oauth: Option<OAuthConfig>,
    #[serde(default)]
    pub headers: BTreeMap<String, String>,
    #[serde(default)]
    pub args: Vec<String>,
    #[serde(default)]
    pub env: BTreeMap<String, String>,
}

#[derive(Clone, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct Hook {
    #[serde(default = "hook_kind", rename = "type")]
    pub kind: String,
    #[serde(default)]
    pub command: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub prompt: Option<String>,
    #[serde(default = "hook_timeout")]
    pub timeout_seconds: u64,
}
fn hook_kind() -> String {
    "command".into()
}
fn hook_timeout() -> u64 {
    10
}
pub fn load(explicit: Option<PathBuf>) -> Result<Config> {
    let is_explicit = explicit.is_some();
    let path = explicit.or_else(|| {
        std::env::var_os("HOME")
            .map(|home| PathBuf::from(home).join(".config/texo-agent/config.json"))
    });
    match path {
        Some(path) => {
            let mut config = read(&path, is_explicit)?;
            config.source_path = Some(std::path::absolute(path)?);
            Ok(config)
        }
        None => Ok(Config::default()),
    }
}

fn read(path: &Path, explicit: bool) -> Result<Config> {
    let raw = match std::fs::read(path) {
        Ok(raw) => raw,
        Err(error) if !explicit && error.kind() == std::io::ErrorKind::NotFound => {
            return Ok(Config::default());
        }
        Err(error) => {
            return Err(error)
                .with_context(|| format!("Cannot read configuration {}", path.display()));
        }
    };
    let mut config: Config = serde_json::from_slice(&raw).map_err(|error|
        anyhow::anyhow!("Invalid agent configuration (line {}, column {})", error.line(), error.column()))?;
    if config.provider == ProviderKind::OpencodeGo && config.account.is_none() {
        config.account = Some(GoAccount::legacy(config.base_url.as_deref()));
    }
    for p in &mut config.provider_profiles {
        if p.provider == ProviderKind::OpencodeGo && p.account.is_none() {
            p.account = Some(GoAccount::legacy(p.base_url.as_deref()));
        }
    }
    if (config.api_key.is_some()
        || config.provider_profiles.iter().any(|p| p.api_key.is_some() || p.api_key_command.is_some())
        || config.mcp_servers.values().any(|s| {
            !s.env.is_empty()
                || !s.headers.is_empty()
                || s.bearer_token.is_some()
                || s.oauth.as_ref().is_some_and(|o| o.client_secret.is_some())
        }))
        && std::fs::metadata(path)?.permissions().mode() & 0o077 != 0
    {
        bail!(
            "Configuration containing an API key must be private: chmod 600 {}",
            path.display()
        );
    }
    let mut ids = std::collections::HashSet::new();
    if let Some(a) = &config.account { a.validate(config.provider)?; }
    for profile in &config.provider_profiles {
        if let Some(a) = &profile.account {
            a.validate(profile.provider)?;
            if !ids.insert(&a.profile_id) || config.account.as_ref().is_some_and(|active|
                active.profile_id == a.profile_id && config.base_url.as_deref().unwrap_or(crate::settings::default_url(config.provider)).trim_end_matches('/') != profile.base_url.as_deref().unwrap_or(crate::settings::default_url(profile.provider)).trim_end_matches('/')) {
                bail!("Go 套餐标识重复");
            }
        }
        profile.permission_review.validate()?;
        for limits in profile.model_contexts.values() { limits.validate()?; }
    }
    config.pinned = config.default_profile_fixed && config.provider == ProviderKind::OpencodeGo;
    config.permission_review.validate()?;
    if let Some(settings) = &config.global_permission_review { settings.validate_global()?; }
    config.compaction.validate()?;
    for limits in config.model_contexts.values() {
        limits.validate()?;
    }
    if config
        .web_search_max_results
        .is_some_and(|n| !(1..=10).contains(&n))
    {
        bail!("web_search_max_results must be between 1 and 10");
    }
    if config
        .question_timeout_seconds
        .is_some_and(|n| !(5..=3600).contains(&n))
    {
        bail!("question_timeout_seconds must be between 5 and 3600");
    }
    Ok(config)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::provider::Provider;

    fn provider(model: &str, base_url: &str) -> Provider {
        Provider::new("fixture-key".into(), base_url.into(), model.into()).unwrap()
    }
    fn temp_config() -> (tempfile::TempDir, PathBuf) {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("config.json");
        std::fs::write(&path, "{}").unwrap();
        (dir, path)
    }

    #[test]
    fn model_save_preserves_fresh_output_budget_and_isolates_endpoints() {
        let (_dir, path) = temp_config();
        let old = provider("old", "http://127.0.0.1:1/v1");
        save_model(&path, &old, true).unwrap();
        let mut edited = load(Some(path.clone())).unwrap();
        edited.max_output_tokens = std::num::NonZeroU32::new(65536);
        std::fs::write(&path, serde_json::to_vec(&edited).unwrap()).unwrap();
        // The runtime predates that file edit; saving its model cannot erase it.
        save_model(&path, &old, false).unwrap();
        assert_eq!(load(Some(path.clone())).unwrap().max_output_tokens.unwrap().get(), 65536);
        let other = provider("other", "http://127.0.0.1:2/v1");
        save_model(&path, &other, true).unwrap();
        assert!(load(Some(path.clone())).unwrap().max_output_tokens.is_none());
        save_model(&path, &old, false).unwrap();
        assert_eq!(load(Some(path)).unwrap().max_output_tokens.unwrap().get(), 65536);
    }

    #[test]
    fn remember_counts_by_endpoint_and_keeps_newest_order() {
        let openai = provider("model-a", "http://127.0.0.1:1/v1");
        let anth = provider("model-b", "https://api.anthropic.com/v1");
        let mut config = Config::default();
        record_recent(&mut config, &openai);
        record_recent(&mut config, &openai);
        record_recent(&mut config, &anth);
        record_recent(&mut config, &openai);
        assert_eq!(config.recent_models.len(), 2);
        assert_eq!(config.recent_models[0].model, "model-a");
        assert_eq!(config.recent_models[0].uses, 3);
        assert_eq!(config.recent_models[1].model, "model-b");
        assert_eq!(
            remembered_model_for(&config, "http://127.0.0.1:1/v1")
                .unwrap()
                .model,
            "model-a"
        );
        // The same model id on another endpoint is not shared; a trailing slash on
        // the session base URL still matches the stored canonical endpoint.
        assert_eq!(
            remembered_model_for(&config, "https://api.anthropic.com/v1")
                .unwrap()
                .model,
            "model-b"
        );
        assert!(remembered_model_for(&config, "https://other.example/v1").is_none());
    }

    #[test]
    fn last_selection_wins_and_keeps_usage_counts() {
        let first = provider("model-a", "http://127.0.0.1:1/v1");
        let second = provider("model-b", "http://127.0.0.1:1/v1");
        let mut config = Config::default();
        record_recent(&mut config, &first);
        std::thread::sleep(std::time::Duration::from_millis(5));
        record_recent(&mut config, &second);
        assert_eq!(config.recent_models[0].model, "model-b");
        assert_eq!(
            remembered_model_for(&config, "http://127.0.0.1:1/v1")
                .unwrap()
                .model,
            "model-b"
        );
        // A newer pick wins even when the previous model has many more uses.
        config.recent_models.iter_mut().find(|e| e.model == "model-b").unwrap().uses = 50;
        record_recent(&mut config, &first);
        assert_eq!(
            remembered_model_for(&config, "http://127.0.0.1:1/v1")
                .unwrap()
                .model,
            "model-a"
        );
    }

    #[test]
    fn remembering_survives_a_load_round_trip_and_leaves_the_saved_default_alone() {
        let (dir, path) = temp_config();
        remember(&path, &provider("picked-model", "http://127.0.0.1:1/v1")).unwrap();
        let config = load(Some(path.clone())).unwrap();
        assert!(config.model.is_none());
        assert_eq!(
            remembered_model_for(&config, "http://127.0.0.1:1/v1")
                .unwrap()
                .model,
            "picked-model"
        );
        assert!(dir.path().exists());
    }

    #[test]
    fn remembered_entries_are_capped() {
        let mut config = Config::default();
        let usage = provider("often-used", "http://127.0.0.1:1/v1");
        record_recent(&mut config, &usage);
        record_recent(&mut config, &usage);
        record_recent(&mut config, &usage);
        for index in 0..RECENT_MODELS_LIMIT + 2 {
            let model = format!("model-{index}");
            record_recent(
                &mut config,
                &Provider::new("fixture-key".into(), "http://127.0.0.1:1/v1".into(), model)
                    .unwrap(),
            );
            // Distinct stamps keep the equal-`uses` ordering deterministic.
            std::thread::sleep(std::time::Duration::from_millis(2));
        }
        assert_eq!(config.recent_models.len(), RECENT_MODELS_LIMIT);
        assert_eq!(config.recent_models[0].model, format!("model-{}", RECENT_MODELS_LIMIT + 1));
        assert!(!config.recent_models.iter().any(|e| e.model == "often-used"));
        // The two oldest picks fall off regardless of their selection counts.
        assert!(
            config
                .recent_models
                .iter()
                .all(|e| e.model != "model-0" && e.model != "model-1")
        );
    }

    #[test]
    fn context_overrides_survive_same_endpoint_save_and_do_not_follow_a_new_endpoint() {
        let (_dir, path) = temp_config();
        let mut config = Config::default();
        config.model_contexts.insert("my-model".into(), crate::context_budget::Limits {
            context_window: 128_000, max_output_tokens: Some(8192), max_input_tokens: None,
        });
        std::fs::write(&path, serde_json::to_vec(&config).unwrap()).unwrap();
        save_model(&path, &provider("my-model", "https://api.openai.com/v1"), false).unwrap();
        assert_eq!(load(Some(path.clone())).unwrap().model_contexts["my-model"].context_window, 128_000);
        save_model(&path, &provider("my-model", "https://proxy.example/v1"), false).unwrap();
        assert!(load(Some(path)).unwrap().model_contexts.is_empty());
    }

    #[test]
    fn saved_model_configurations_count_toward_memory() {
        let (dir, path) = temp_config();
        save_model(
            &path,
            &provider("saved-model", "http://127.0.0.1:1/v1"),
            false,
        )
        .unwrap();
        let config = load(Some(path.clone())).unwrap();
        assert_eq!(config.model.as_deref(), Some("saved-model"));
        assert_eq!(
            remembered_model_for(&config, "http://127.0.0.1:1/v1")
                .unwrap()
                .model,
            "saved-model"
        );
        assert!(path.with_extension("json.lock").exists());
        assert!(dir.path().exists());
    }

    #[test]
    fn search_ceiling_is_validated_when_loading_configuration() {
        let file = tempfile::NamedTempFile::new().unwrap();
        for n in [0, 11, 100] {
            std::fs::write(file.path(), format!("{{\"web_search_max_results\":{n}}}")).unwrap();
            assert!(read(file.path(), true).is_err());
        }
        for n in [1, 5, 10] {
            std::fs::write(file.path(), format!("{{\"web_search_max_results\":{n}}}")).unwrap();
            assert_eq!(
                read(file.path(), true).unwrap().web_search_max_results,
                Some(n)
            );
        }
    }

    #[test]
    fn permission_mode_memory_prefers_most_used_and_breaks_ties_by_recency() {
        use crate::protocol::Mode;
        let (_dir, path) = temp_config();
        remember_permission_mode(&path, Mode::Plan).unwrap();
        remember_permission_mode(&path, Mode::AcceptEdits).unwrap();
        // Equal uses (1 each): more recent wins -> AcceptEdits
        let cfg = load(Some(path.clone())).unwrap();
        assert_eq!(remembered_permission_mode(&cfg), Some(Mode::AcceptEdits));

        // Plan selected a second time: highest frequency wins -> Plan
        remember_permission_mode(&path, Mode::Plan).unwrap();
        // ReadOnly selected once afterwards: Plan still leads with 2 uses vs 1
        remember_permission_mode(&path, Mode::ReadOnly).unwrap();
        let cfg = load(Some(path)).unwrap();
        assert_eq!(remembered_permission_mode(&cfg), Some(Mode::Plan));
    }
}

#[cfg(test)]
#[path = "go_profile_tests.rs"]
mod go_profile_regressions;
