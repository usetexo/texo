//! Settings UI bridge. Credentials travel through stdin, never argv or returned metadata.
use crate::{
    config::{Config, ProviderKind},
    provider::Provider,
};
use anyhow::{Context, Result, bail};
use serde::Deserialize;
use serde_json::{Value, json};
use std::time::Duration;

#[derive(clap::Subcommand)]
pub enum Command {
    Show,
    Models,
    Save,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Draft {
    pub account: Option<crate::config::GoAccount>,
    pub provider: ProviderKind,
    pub base_url: String,
    #[serde(default)]
    pub model: String,
    #[serde(default)]
    pub api_key: String,
    pub reasoning_effort: Option<String>,
    pub permission_review: Option<crate::config::PermissionReview>,
    pub global_permission_review: Option<crate::config::PermissionReview>,
}

pub fn default_url(kind: ProviderKind) -> &'static str {
    match kind {
        ProviderKind::QianfanTokenPlan => "https://qianfan.baidubce.com/v2/tokenplan/personal",
        ProviderKind::KimiCode => "https://api.kimi.com/coding/v1",
        ProviderKind::OpencodeGo => "https://opencode.ai/zen/go/v1",
        ProviderKind::OpencodeZen => "https://opencode.ai/zen/v1",
        ProviderKind::Anthropic => "https://api.anthropic.com/v1",
        _ => "https://api.openai.com/v1",
    }
}

fn stored_key(config: &Config) -> Option<String> {
    config.credentials().0.filter(|key| !key.trim().is_empty())
}

pub fn metadata(config: &Config) -> Value {
    let base = config.base_url.as_deref().unwrap_or(default_url(config.provider));
    let remembered = crate::config::remembered_model_for(config, base);
    let mut accounts = config.provider_profiles.iter().filter_map(|p| p.account.as_ref())
        .filter(|a| config.account.as_ref().is_none_or(|active| active.profile_id != a.profile_id)).collect::<Vec<_>>();
    accounts.extend(config.account.as_ref());
    json!({"accounts":accounts,"account":config.account,"provider":config.provider,
        "base_url":config.base_url.as_deref().unwrap_or(default_url(config.provider)),
        "model":remembered.map(|m| m.model.as_str()).or(config.model.as_deref()).unwrap_or(""),
        "has_key":stored_key(config).is_some() || config.credentials().1.is_some(),
        "config_path":config.source_path,"permission_review":config.permission_review,
        "global_permission_review":config.global_permission_review,"default_permission_review":review_default(config),
        "reasoning_effort":remembered.map(|m| &m.reasoning_effort).unwrap_or(&config.reasoning_effort),"max_output_tokens":config.max_output_tokens,"providers":provider_metadata(config)})
}

/// Public metadata only: never expose keys, helper commands, or private profiles.
pub fn provider_metadata(config: &Config) -> Vec<Value> {
    let mut entries = vec![];
    let mut routes = std::collections::HashSet::new();
    let mut add = |kind: ProviderKind, base: &str| {
        if !routes.insert((kind, base.trim_end_matches('/').to_owned())) { return; }
        if let Some(scoped) = config.for_endpoint(kind, base) {
            let model = crate::config::remembered_model_for(&scoped, base)
                .map(|m| m.model.as_str()).or(scoped.model.as_deref()).unwrap_or("");
            if !model.is_empty() {
                entries.push(json!({"provider":kind,"base_url":base,"model":model,
                    "has_key":stored_key(&scoped).is_some() || scoped.credentials().1.is_some(),
                    "permission_review":scoped.permission_review}));
            }
        }
    };
    add(config.provider, config.base_url.as_deref().unwrap_or(default_url(config.provider)));
    for profile in &config.provider_profiles {
        let base = profile.base_url.as_deref().unwrap_or(default_url(profile.provider));
        if profile.provider != config.provider || base != config.base_url.as_deref().unwrap_or(default_url(config.provider)) {
            add(profile.provider, base);
        }
    }
    drop(add);
    for kind in [ProviderKind::OpencodeGo, ProviderKind::OpencodeZen] {
        if !entries.iter().any(|entry| entry["provider"] == json!(kind))
            && let Some(scoped) = channel_config(config, kind, None) {
            entries.push(json!({"provider":kind,"base_url":scoped.base_url.as_deref().unwrap_or(default_url(kind)),
                "model":scoped.model,"has_key":stored_key(&scoped).is_some() || scoped.credentials().1.is_some(),
                "permission_review":scoped.permission_review}));
        }
    }
    entries
}

impl Draft {
    pub async fn provider(&self, config: &Config, discovery: bool) -> Result<Provider> {
        let mut updated = config.clone();
        if let Some(settings) = &self.global_permission_review {
            settings.validate_global()?;
            updated.global_permission_review = (settings != &crate::config::PermissionReview::default()).then(|| settings.clone());
        }
        let config = &updated;
        if !discovery && let Some(settings) = &self.global_permission_review {
            validate_review_default(config, settings).await?;
        }
        let base = self.base_url.trim().trim_end_matches('/');
        let scoped = if let Some(account) = &self.account {
            account.validate(self.provider)?;
            let scoped = config.for_account(&account.profile_id);
            if scoped.as_ref().is_some_and(|c| c.base_url.as_deref().unwrap_or(default_url(c.provider)).trim_end_matches('/') != base) {
                bail!("该套餐标识已用于其他通道");
            }
            scoped
        } else { config.for_endpoint(self.provider, base).or_else(|| {
            crate::opencode::official(self.provider, base).then(|| config.opencode_channel(self.provider)).flatten()
        }) };
        let saved_config = config;
        let empty = Config::default();
        let config = scoped.as_ref().unwrap_or(&empty);
        let previous = config
            .base_url
            .as_deref()
            .unwrap_or(default_url(config.provider))
            .trim_end_matches('/');
        let replace = !self.api_key.trim().is_empty();
        let public_catalog = discovery && self.provider.is_opencode();
        let keep = !replace && base == previous && !public_catalog;
        let helper = keep.then(|| config.credentials().1).flatten();
        let key = if public_catalog {
            "public-catalog".into()
        } else if replace {
            self.api_key.trim().to_owned()
        } else if let Some(command) = &helper {
            crate::sandbox::credential(command)
                .await
                .context("凭据命令执行失败")?
        } else if keep {
            stored_key(config).unwrap_or_default()
        } else {
            String::new()
        };
        let key = if key.is_empty() && self.provider == ProviderKind::OpencodeZen { "public".into() } else { key };
        if key.is_empty() {
            bail!("请填写 API key；更换接口地址时不能沿用原地址的凭据。");
        }
        let mut provider = Provider::new(
            key,
            base.into(),
            if discovery {
                "catalog".into()
            } else {
                self.model.trim().into()
            },
        )?;
        provider.kind = self.provider;
        provider.key_command = helper;
        provider.bearer_auth = scoped.as_ref().map_or(config.bearer_auth, |scoped| scoped.bearer_auth);
        provider.configure_account(config);
        if self.account.is_some() { provider.account = self.account.clone(); }
        provider.max_output_tokens = config.max_output_tokens.map(std::num::NonZeroU32::get);
        provider.model_protocols = config.model_protocols.clone();
        crate::go_catalog::hydrate(&mut provider);
        if config.provider == self.provider && base == previous {
            provider.effort_catalog = config.model_efforts.clone();
            provider.context_overrides = config.model_contexts.clone();
        }
        if !discovery {
            if provider.kind.is_opencode() && provider.effective_kind().is_err()
                && let Ok(catalog) = crate::go_catalog::refresh(&provider, true, None).await {
                catalog.apply(&mut provider);
            }
            let effort = self.reasoning_effort.as_deref().or_else(|| {
                (config.model.as_deref() == Some(self.model.trim())
                    && config.provider == self.provider
                    && base == previous)
                    .then_some(config.reasoning_effort.as_deref())
                    .flatten()
            });
            provider.set_effort(effort)?;
            provider.validate_output_limit()?;
            configure_reviewer(&mut provider,
                self.permission_review
                    .clone()
                    .unwrap_or_else(|| config.permission_review.clone()),
                saved_config,
            ).await?;
        }
        Ok(provider)
    }
}

/// Resolve a wire selector against saved credentials before constructing a replacement.
pub fn select_profile(saved: &Config, kind: ProviderKind, base: &str, selector: &str) -> Result<Config> {
    anyhow::ensure!(kind == ProviderKind::OpencodeGo, "账号选择仅适用于 Go 通道");
    let mut machine = saved.clone();
    machine.archive_active();
    let mut scoped = machine.for_endpoint(kind, base).context("找不到所选 Go 通道")?;
    scoped.pinned = false;
    if !selector.is_empty() {
        let id = machine.provider_profiles.iter().filter_map(|p| p.account.as_ref())
            .find(|a| Provider::profile_alias(&a.profile_id) == selector)
            .map(|a| a.profile_id.as_str()).unwrap_or(selector);
        scoped.pin(id)?;
    }
    anyhow::ensure!(scoped.provider == kind && scoped.base_url.as_deref().unwrap_or(default_url(kind)).trim_end_matches('/') == base.trim_end_matches('/'), "账号不属于所选通道");
    Ok(scoped)
}

pub async fn saved_provider(config: &Config) -> Result<Provider> {
    let remembered = crate::config::remembered_model_for(config, config.base_url.as_deref().unwrap_or(default_url(config.provider)));
    let mut scoped = config.clone();
    if let Some(remembered) = remembered {
        scoped.model_efforts.insert(remembered.model.clone(), remembered.effort_profile.clone());
    }
    Draft {
        account: config.account.clone(),
        provider: config.provider,
        base_url: config
            .base_url
            .clone()
            .unwrap_or_else(|| default_url(config.provider).into()),
        model: remembered.map(|m| m.model.clone()).or_else(|| config.model.clone()).unwrap_or_default(),
        api_key: String::new(),
        permission_review: None,
        global_permission_review: None,
        reasoning_effort: remembered.map(|m| m.reasoning_effort.clone()).unwrap_or_else(|| config.reasoning_effort.clone()),
    }
    .provider(&scoped, false)
    .await
}

pub async fn run(command: &Command, config: &Config) -> Result<()> {
    let result: Result<Value> = async {
        if matches!(command, Command::Show) {
            return Ok(json!({"configuration":metadata(config)}));
        }
        let mut stdin = tokio::io::BufReader::new(tokio::io::stdin());
        let line = tokio::time::timeout(
            Duration::from_secs(10),
            crate::mcp::line(&mut stdin, 64 * 1024),
        )
        .await
        .context("读取配置超时")??
        .context("请通过 stdin 传入 JSON 配置")?;
        // Do not print serde errors, which can include the submitted value.
        let draft: Draft =
            serde_json::from_str(&line).map_err(|_| anyhow::anyhow!("配置 JSON 格式不正确"))?;
        let provider = draft
            .provider(config, matches!(command, Command::Models))
            .await?;
        if matches!(command, Command::Models) {
            let result = tokio::time::timeout(Duration::from_secs(20), discover_channels(&provider, config, true))
                .await
                .context("获取模型列表超时，请重试")??;
            let mut result = result;
            if let Some(items) = result["panel_models"].as_array() {
                result["models"] = json!(items.iter().filter_map(|item| item["id"].as_str()).collect::<Vec<_>>());
            }
            return Ok(result);
        }
        provider.effective_kind()?;
        let path = config.source_path.as_ref().context("无法定位配置文件")?;
        crate::config::save_model_with_review_default(path, &provider, !draft.api_key.trim().is_empty(), draft.global_permission_review.as_ref(), draft.account.is_some())?;
        let saved = crate::config::load(Some(path.clone()))?;
        Ok(json!({"configuration":metadata(&saved)}))
    }
    .await;
    match result {
        Ok(mut value) => {
            value["ok"] = true.into();
            println!("{value}");
        }
        Err(error) => println!("{}", json!({"ok":false,"error":error.to_string()})),
    }
    Ok(())
}

/// Read the provider's catalog, not paid inference. No response bodies or headers in errors.
/// OpenAI: /api/reference/resources/models/methods/list; Claude: /docs/en/api/models/list.
async fn fetch_models(provider: &Provider) -> Result<Vec<Value>> {
    let mut models = vec![];
    let mut cursor = None::<String>;
    for _ in 0..20 {
        let mut request = provider
            .client
            .get(format!("{}/models", provider.base_url))
            .timeout(Duration::from_secs(10));
        if !provider.is_opencode() {
            let key = provider.credential().await.context("凭据命令执行失败")?;
            request = if provider.kind == ProviderKind::Anthropic && !provider.bearer_auth {
                request
                    .header("x-api-key", key)
                    .header("anthropic-version", "2023-06-01")
            } else {
                request.bearer_auth(key)
            };
            if provider.kind == ProviderKind::Anthropic {
                request = request.header("anthropic-version", "2023-06-01");
            }
        }
        if let Some(after) = &cursor {
            request = request.query(&[("after_id", after)]);
        }
        let mut response = request
            .send()
            .await
            .map_err(|_| anyhow::anyhow!("无法连接模型列表接口，请检查地址或网络"))?;
        if !response.status().is_success() {
            bail!(
                "获取模型列表失败（HTTP {}），请检查 API key、接口地址或服务权限。",
                response.status().as_u16()
            );
        }
        let mut bytes = vec![];
        while let Some(chunk) = response.chunk().await.context("读取模型列表失败")? {
            bytes.extend(chunk);
            if bytes.len() > 1024 * 1024 {
                bail!("模型列表超过 1 MiB");
            }
        }
        let value: Value =
            serde_json::from_slice(&bytes).map_err(|_| anyhow::anyhow!("模型列表不是有效 JSON"))?;
        let data = value["data"].as_array().context("模型列表缺少 data 数组")?;
        models.extend(data.iter().cloned());
        if models.len() > 10_000 { bail!("模型数量超过限制"); }
        if value["has_more"] != true { return Ok(models); }
        let next = value["last_id"]
            .as_str()
            .filter(|s| !s.is_empty())
            .context("模型列表分页缺少 last_id")?;
        if cursor.as_deref() == Some(next) {
            bail!("模型列表分页未前进");
        }
        cursor = Some(next.into());
    }
    bail!("模型列表分页超过限制")
}


pub async fn discover(provider: &Provider, force_registry: bool) -> Result<Value> {
    // Token Plan documents model IDs rather than a plan-scoped /models API.
    // Do not query the general pay-as-you-go catalog with a subscription key.
    if provider.kind == ProviderKind::QianfanTokenPlan {
        let contexts = crate::qianfan::MODELS.iter().filter_map(|model| {
            provider.context_limits_for(model).map(|limits| ((*model).to_owned(), limits))
        }).collect::<std::collections::BTreeMap<_, _>>();
        return Ok(json!({"models":crate::qianfan::MODELS,
            "efforts":{},"contexts":contexts,"protocols":{},"public_catalog":true,
            "message":"千帆 Token Plan 官方支持列表（2026-10-15）；qianfan-code-latest 跟随千帆控制台选择。可手动填写新增模型 ID。"}));
    }
    let inventory = fetch_models(provider).await;
    let mut current = provider.clone();
    let mut message = String::new();
    if provider.is_opencode() {
        if let Ok(catalog) = crate::go_catalog::refresh(provider, force_registry, inventory.as_ref().ok().map(Vec::as_slice)).await {
            catalog.apply(&mut current);
        } else {
            message = "公共模型参数暂不可用，使用已有缓存和内置参数。".into();
        }
    }
    let items = match inventory {
        Ok(items) => items,
        Err(_error) if provider.is_opencode() && !current.catalog.is_empty() => {
            message = "模型列表暂不可用，使用上次缓存列表。".into();
            current.catalog.iter().map(|id| json!({"id":id})).collect()
        }
        Err(error) => return Err(error),
    };
    let mut models = std::collections::BTreeSet::new();
    let mut efforts = std::collections::BTreeMap::new();
    let mut contexts = current.context_catalog.clone();
    let mut images = current.image_catalog.clone();
    let mut skipped = 0;
    for item in items {
        let Some(id) = item["id"].as_str().filter(|id| !id.trim().is_empty() && id.len() <= 256 && !id.chars().any(char::is_control)) else { continue; };
        if current.kind.is_opencode() && current.effective_kind_for(id).is_err() {
            skipped += 1;
        }
        models.insert(id.to_owned());
        if let Some(support) = crate::image_support::from_metadata(&item) { images.insert(id.to_owned(), support); }
        if let Some(profile) = crate::reasoning::Profile::from_metadata(&item) { efforts.insert(id.to_owned(), profile); }
        // Capacity returned by the actual inference endpoint overrides public registry data.
        if let Some(limits) = crate::context_budget::Limits::from_metadata(&item) { contexts.insert(id.to_owned(), limits); }
    }
    Ok(json!({"models":models,"efforts":efforts,"contexts":contexts,"images":images,"protocols":current.protocol_catalog,
        "skipped":skipped,"public_catalog":provider.is_opencode(),"message":message}))
}

pub fn channel_config(config: &Config, kind: ProviderKind, base: Option<&str>) -> Option<Config> {
    if let Some(base) = base {
        if let Some(scoped) = config.for_endpoint(kind, base) { return Some(scoped); }
    } else {
        let base = if config.provider == kind { config.base_url.as_deref().unwrap_or(default_url(kind)) }
            else { config.provider_profiles.iter().find(|p| p.provider == kind)
                .and_then(|p| p.base_url.as_deref()).unwrap_or(default_url(kind)) };
        if let Some(scoped) = config.for_endpoint(kind, base) { return Some(scoped); }
    }
    config.opencode_channel(kind).filter(|c| base.is_none_or(|b| c.base_url.as_deref() == Some(b)))
}

/// Resolve a channel without applying its reviewer (reviewers cannot recursively select reviewers).
pub(crate) async fn raw_channel(config: &Config, kind: ProviderKind, base: Option<&str>, model: &str) -> Result<Provider> {
    let scoped = channel_config(config, kind, base).context("请先保存 Auto 审核所选的渠道和凭据。")?;
    let (key, helper) = scoped.credentials();
    let key = if let Some(command) = &helper { crate::sandbox::credential(command).await? }
        else { key.unwrap_or_default() };
    let key = if key.is_empty() && kind == ProviderKind::OpencodeZen { "public".into() } else { key };
    let mut provider = Provider::new(key, scoped.base_url.clone().unwrap_or_else(|| default_url(kind).into()), model.into())?;
    provider.kind = kind;
    provider.key_command = helper;
    provider.bearer_auth = scoped.bearer_auth;
    provider.configure_account(&scoped);
    provider.model_protocols = scoped.model_protocols;
    provider.effort_catalog = scoped.model_efforts;
    provider.context_overrides = scoped.model_contexts;
    crate::go_catalog::hydrate(&mut provider);
    Ok(provider)
}

/// Prefer the saved official Go subscription across task providers. Do not borrow
/// a task key or opt an unconfigured machine into a new inference service.
pub fn review_default(config: &Config) -> Option<crate::config::PermissionReview> {
    if let Some(settings) = &config.global_permission_review
        && settings != &crate::config::PermissionReview::default() {
        return Some(settings.clone());
    }
    let kind = ProviderKind::OpencodeGo;
    let active_base = config.base_url.as_deref().unwrap_or(default_url(config.provider));
    let base = if config.provider == kind && crate::opencode::official(kind, active_base) {
        active_base
    } else {
        config.provider_profiles.iter().find_map(|profile| {
            let base = profile.base_url.as_deref().unwrap_or(default_url(profile.provider));
            (profile.provider == kind && crate::opencode::official(kind, base)).then_some(base)
        })?
    };
    // A Zen-only account may have no Go subscription. Only an actually saved
    // Go endpoint opts into this default, not a synthetic peer menu entry.
    let go = config.for_endpoint(kind, base)?;
    let (key, helper) = go.credentials();
    if helper.is_none() && key.as_ref().is_none_or(|key| key.trim().is_empty()) { return None; }
    Some(crate::config::PermissionReview {
        provider: Some(kind), base_url: Some(base.into()), model: Some("deepseek-v4.1-flash".into()),
        ..Default::default()
    })
}

pub async fn validate_review_default(config: &Config, settings: &crate::config::PermissionReview) -> Result<()> {
    settings.validate_global()?;
    if let (Some(kind), Some(base), Some(model)) = (settings.provider, settings.base_url.as_deref(), settings.model.as_deref()) {
        raw_channel(config, kind, Some(base), model).await?.effective_kind()?;
    }
    Ok(())
}

pub async fn configure_reviewer(provider: &mut Provider, mut settings: crate::config::PermissionReview, config: &Config) -> Result<()> {
    let original = settings.clone();
    if settings.model.is_none() && settings.provider.is_none()
        && let Some(default) = review_default(config) {
        if settings == crate::config::PermissionReview::default() {
            settings = default;
        } else {
            // Tuning a supplier's stage budgets must not silently switch its
            // reviewer back to the task model. Inherit the route independently.
            settings.model = default.model;
            settings.provider = default.provider;
            settings.base_url = default.base_url;
        }
    }
    provider.review_provider = None;
    if let (Some(kind), Some(base)) = (settings.provider, settings.base_url.as_deref()) {
        let model = settings.model.as_deref().map(str::trim).filter(|m| !m.is_empty())
            .context("跨渠道 Auto 审核必须指定模型。")?;
        let mut reviewer = if provider.account.is_some() && kind == provider.kind && base.trim_end_matches('/') == provider.base_url {
            let mut reviewer = provider.clone();
            reviewer.model = model.into();
            reviewer
        } else { raw_channel(config, kind, Some(base), model).await? };
        if let Some(channel) = provider.panel_channels.iter().find(|c| {
            c["provider"] == json!(kind) && c["base_url"].as_str() == Some(reviewer.base_url.as_str())
        }) {
            apply_catalog(&mut reviewer, &channel["catalog"])?;
        }
        reviewer.effective_kind()?;
        provider.review_provider = Some(Box::new(reviewer));
    } else if provider.kind.is_opencode()
        && let Some((kind, model)) = settings.model.as_deref().and_then(crate::opencode::selection) {
        let mut reviewer = if kind == provider.kind {
            let mut current = provider.clone(); current.model = model.into(); current
        } else { raw_channel(config, kind, None, model).await? };
        if kind != provider.kind && crate::opencode::official(provider.kind, &provider.base_url)
            && crate::opencode::official(kind, &reviewer.base_url)
            && channel_config(config, kind, None).is_some_and(|c| c.api_key.is_none() && c.api_key_command.is_none()) {
            reviewer.key = provider.key.clone();
            reviewer.key_command = provider.key_command.clone();
        }
        if let Some(channel) = provider.panel_channels.iter().find(|c| c["provider"] == json!(kind) && c["base_url"] == reviewer.base_url) {
            apply_catalog(&mut reviewer, &channel["catalog"])?;
        }
        reviewer.effective_kind()?;
        provider.review_provider = Some(Box::new(reviewer));
    }
    provider.configure_reviewer(settings)?;
    provider.review_override = Some(original);
    Ok(())
}

pub fn apply_catalog(provider: &mut Provider, value: &Value) -> Result<()> {
    provider.catalog = serde_json::from_value(value["models"].clone())?;
    provider.image_catalog.extend(serde_json::from_value::<std::collections::BTreeMap<String, bool>>(value.get("images").cloned().unwrap_or_else(|| json!({})))?);
    provider.protocol_catalog.extend(serde_json::from_value::<std::collections::BTreeMap<String, Option<ProviderKind>>>(value["protocols"].clone())?);
    provider.effort_catalog.extend(serde_json::from_value::<std::collections::BTreeMap<String, crate::reasoning::Profile>>(value["efforts"].clone())?);
    provider.context_catalog.extend(serde_json::from_value::<std::collections::BTreeMap<String, crate::context_budget::Limits>>(value["contexts"].clone())?);
    Ok(())
}

pub async fn select_channel(config: &Config, current: &Provider, kind: ProviderKind, base: &str, model: &str) -> Result<Provider> {
    let scoped = channel_config(config, kind, Some(base)).context("所选模型的配置已不存在，请刷新模型列表。")?;
    let mut selected = raw_channel(config, kind, Some(base), model).await?;
    selected.panel_models = current.panel_models.clone();
    selected.panel_channels = current.panel_channels.clone();
    if let Some(channel) = selected.panel_channels.clone().iter().find(|c| c["provider"] == json!(kind) && c["base_url"] == base) {
        apply_catalog(&mut selected, &channel["catalog"])?;
    }
    selected.trace = current.trace.clone();
    selected.session_id = current.session_id.clone();
    selected.image_rejections = current.image_rejections.clone();
    if let Some(trace) = &selected.trace { trace.secret(&selected.key); }
    configure_reviewer(&mut selected, scoped.permission_review.clone(), &scoped).await?;
    selected.effective_kind()?;
    Ok(selected)
}

/// Query both configured channels concurrently. Each /models result remains scoped to its route.
pub async fn discover_channels(provider: &Provider, config: &Config, force: bool) -> Result<Value> {
    if !provider.kind.is_opencode() { return discover(provider, force).await; }
    let mut jobs = tokio::task::JoinSet::new();
    let active = provider.clone();
    jobs.spawn(async move { let result = discover(&active, force).await; (active.kind, active.base_url, result) });
    let peer_kind = if provider.kind == ProviderKind::OpencodeGo { ProviderKind::OpencodeZen } else { ProviderKind::OpencodeGo };
    if let Some(scoped) = channel_config(config, peer_kind, None) {
        let mut peer = Provider::new("public-catalog".into(), scoped.base_url.clone().unwrap_or_else(|| default_url(peer_kind).into()), "catalog".into())?;
        peer.kind = peer_kind;
        peer.model_protocols = scoped.model_protocols;
        crate::go_catalog::hydrate(&mut peer);
        jobs.spawn(async move { let result = discover(&peer, force).await; (peer.kind, peer.base_url, result) });
    }
    let mut channels = vec![];
    let mut active = None;
    let mut errors = vec![];
    let mut notices = vec![];
    while let Some(result) = jobs.join_next().await {
        let (kind, base, result) = result?;
        match result {
            Ok(value) => {
                if let Some(message) = value["message"].as_str().filter(|s| !s.is_empty()) {
                    notices.push(format!("{}：{message}", crate::opencode::channel_name(kind)));
                }
                if kind == provider.kind && base == provider.base_url { active = Some(value.clone()); }
                channels.push(json!({"provider":kind,"base_url":base,"catalog":value}));
            }
            Err(error) => {
                errors.push(format!("{}：{error}", crate::opencode::channel_name(kind)));
                if let Some(previous) = provider.panel_channels.iter().find(|c| c["provider"] == json!(kind) && c["base_url"] == base) {
                    if kind == provider.kind && base == provider.base_url { active = Some(previous["catalog"].clone()); }
                    channels.push(previous.clone());
                }
            }
        }
    }
    if channels.is_empty() { bail!("{}", errors.join("；")); }
    channels.sort_by_key(|c| if c["provider"] == "opencode-go" { 0 } else { 1 });
    let single_active = channels.len() == 1 && active.is_some() && errors.is_empty();
    let mut value = active.unwrap_or_else(|| json!({"models":provider.catalog,"efforts":provider.effort_catalog,
        "contexts":provider.context_catalog,"images":provider.image_catalog,"protocols":provider.protocol_catalog,"skipped":0,"public_catalog":true}));
    if single_active { return Ok(value); }
    let mut items = vec![];
    for channel in &channels {
        let kind: ProviderKind = serde_json::from_value(channel["provider"].clone())?;
        let mut p = provider.clone(); p.kind = kind;
        p.base_url = channel["base_url"].as_str().unwrap_or_default().into();
        let scoped = channel_config(config, kind, Some(&p.base_url)).unwrap_or_default();
        p.model_protocols = scoped.model_protocols;
        p.effort_catalog = scoped.model_efforts;
        p.context_overrides = scoped.model_contexts;
        p.protocol_catalog.clear(); p.context_catalog.clear(); p.image_catalog.clear();
        apply_catalog(&mut p, &channel["catalog"])?;
        for model in &p.catalog {
            let supported = p.effective_kind_for(model).is_ok();
            let description = if !supported { "协议尚未适配" }
                else if kind == ProviderKind::OpencodeZen && (model.ends_with("-free") || model == "big-pickle") { "免费 · 可能受 OpenCode 客户端限制" }
                else if kind == ProviderKind::OpencodeZen { "Zen 按量计费" } else { "Go 通道" };
            let profile = p.effort_profile_for(model);
            let efforts = if profile.levels.is_empty() { vec![] }
                else { std::iter::once("default".to_owned()).chain(profile.levels).collect() };
            items.push(json!({"id":format!("{}/{model}",crate::opencode::channel_id(kind)),
                "name":format!("{}/{model}",crate::opencode::channel_name(kind)),"model":model,
                "provider":kind,"base_url":p.base_url,"description":description,"images":p.image_support_for(model),
                "is_default":kind == provider.kind && p.base_url == provider.base_url && model == provider.model_id(),
                "efforts":efforts,"default_effort":profile.default}));
        }
    }
    errors.extend(notices);
    if !errors.is_empty() { value["message"] = json!(errors.join("；")); }
    value["panel_models"] = json!(items);
    value["skipped"] = json!(channels.iter().filter_map(|c| c["catalog"]["skipped"].as_u64()).sum::<u64>());
    value["channels"] = json!(channels);
    Ok(value)
}

#[cfg(test)]
mod review_default_tests {
    use super::*;
    use crate::config::{PermissionReview, ProviderProfile};

    fn with_go() -> Config {
        Config {
            provider: ProviderKind::KimiCode, model: Some("k3.1-pro".into()),
            base_url: Some(default_url(ProviderKind::KimiCode).into()), api_key: Some("task-key".into()),
            provider_profiles: vec![ProviderProfile {
                provider: ProviderKind::OpencodeGo, model: Some("kimi-k3".into()),
                base_url: Some(default_url(ProviderKind::OpencodeGo).into()), api_key: Some("go-key".into()),
                ..Default::default()
            }], ..Default::default()
        }
    }

    #[tokio::test]
    async fn kimi_inherits_go_without_persisting_resolved_route_as_override() {
        let config = with_go();
        let mut provider = raw_channel(&config, config.provider, config.base_url.as_deref(), "k3.1-pro").await.unwrap();
        configure_reviewer(&mut provider, PermissionReview::default(), &config).await.unwrap();
        assert_eq!(provider.model, "k3.1-pro");
        assert_eq!(provider.key, "task-key");
        let reviewer = provider.review_provider.as_ref().unwrap();
        assert_eq!(reviewer.kind, ProviderKind::OpencodeGo);
        assert_eq!(reviewer.model, "deepseek-v4.1-flash");
        assert_eq!(reviewer.key, "go-key");
        assert_eq!(provider.review_settings(), PermissionReview::default());
        let file = tempfile::NamedTempFile::new().unwrap();
        std::fs::write(file.path(), serde_json::to_vec(&config).unwrap()).unwrap();
        save_private(file.path());
        crate::config::save_model(file.path(), &provider, false).unwrap();
        let saved = crate::config::load(Some(file.path().into())).unwrap();
        assert_eq!(saved.permission_review, PermissionReview::default());
        let go = saved.for_endpoint(ProviderKind::OpencodeGo, default_url(ProviderKind::OpencodeGo)).unwrap();
        assert_eq!(review_default(&go).unwrap().model.as_deref(), Some("deepseek-v4.1-flash"));
    }

    fn save_private(path: &std::path::Path) {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600)).unwrap();
    }

    #[tokio::test]
    async fn explicit_endpoint_override_wins_over_global_and_keeps_parameters() {
        let mut config = with_go();
        config.global_permission_review = review_default(&config);
        let settings = PermissionReview { model: Some("k3.1-pro".into()), filter_tokens: 4096, ..Default::default() };
        let mut provider = raw_channel(&config, config.provider, config.base_url.as_deref(), "k3.1-pro").await.unwrap();
        configure_reviewer(&mut provider, settings.clone(), &config).await.unwrap();
        assert!(provider.review_provider.is_none());
        assert_eq!(provider.permission_review, settings);
        assert_eq!(provider.review_settings(), settings);
    }

    #[test]
    fn no_go_or_custom_go_gateway_never_borrows_task_credentials() {
        let mut config = with_go();
        config.provider_profiles.clear();
        assert!(review_default(&config).is_none());
        config.provider_profiles.push(ProviderProfile {
            provider: ProviderKind::OpencodeZen, model: Some("big-pickle".into()),
            api_key: Some("zen-only-key".into()), ..Default::default()
        });
        assert!(review_default(&config).is_none());
        config.provider_profiles.clear();
        config.provider_profiles.push(ProviderProfile {
            provider: ProviderKind::OpencodeGo, model: Some("kimi-k3".into()),
            base_url: Some("https://custom.example/v1".into()), api_key: Some("custom-key".into()),
            ..Default::default()
        });
        assert!(review_default(&config).is_none());
        config.provider_profiles[0].base_url = Some(default_url(ProviderKind::OpencodeGo).into());
        config.provider_profiles[0].api_key = None;
        assert!(review_default(&config).is_none());
        config.provider_profiles[0].api_key_command = Some("helper".into());
        assert!(review_default(&config).is_some());
        config.provider_profiles[0].base_url = Some("https://opencode.ai/inference/go/v1".into());
        assert_eq!(review_default(&config).unwrap().base_url.as_deref(), Some("https://opencode.ai/inference/go/v1"));
    }

    #[tokio::test]
    async fn parameter_only_override_inherits_global_route_without_freezing_it() {
        let config = with_go();
        let settings = PermissionReview { filter_tokens: 4096, timeout_seconds: 30, ..Default::default() };
        let mut provider = raw_channel(&config, config.provider, config.base_url.as_deref(), "k3.1-pro").await.unwrap();
        configure_reviewer(&mut provider, settings.clone(), &config).await.unwrap();
        assert_eq!(provider.review_provider.as_ref().unwrap().model, "deepseek-v4.1-flash");
        assert_eq!(provider.permission_review.filter_tokens, 4096);
        assert_eq!(provider.permission_review.timeout_seconds, 30);
        assert_eq!(provider.review_settings(), settings);
    }
}
