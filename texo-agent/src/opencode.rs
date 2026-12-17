//! OpenCode Go uses three wire protocols, with one subscription and session identity.
use crate::{config::ProviderKind, provider::Provider};
use anyhow::{Result, bail};

pub fn official(kind: ProviderKind, base: &str) -> bool {
    match kind {
        ProviderKind::OpencodeGo => matches!(base.trim_end_matches('/'), "https://opencode.ai/zen/go/v1" | "https://opencode.ai/inference/go/v1"),
        ProviderKind::OpencodeZen => matches!(base.trim_end_matches('/'), "https://opencode.ai/zen/v1" | "https://opencode.ai/inference/v1"),
        _ => false,
    }
}

#[cfg(test)]
mod channel_tests {
    use super::*;
    use crate::config::{Config, ProviderProfile};

    #[test]
    fn official_peer_inherits_key_and_helper_but_custom_gateway_does_not() {
        let go = Config { provider: ProviderKind::OpencodeGo, model: Some("kimi-k2.6".into()),
            api_key: Some("shared-secret".into()), ..Default::default() };
        let zen = go.opencode_channel(ProviderKind::OpencodeZen).unwrap();
        assert_eq!(zen.credentials().0.as_deref(), Some("shared-secret"));
        let mut custom = zen.clone(); custom.base_url = Some("https://gateway.example/v1".into());
        assert_eq!(custom.credentials(), (None, None));
        let helper = Config { api_key: None, api_key_command: Some("helper-command".into()), ..go };
        assert_eq!(helper.opencode_channel(ProviderKind::OpencodeZen).unwrap().credentials().1.as_deref(), Some("helper-command"));
    }

    #[test]
    fn channel_credentials_remain_explicit_when_both_keys_are_configured() {
        let config = Config { provider: ProviderKind::OpencodeGo, model: Some("kimi-k2.6".into()), api_key: Some("go-key".into()),
            provider_profiles: vec![ProviderProfile { provider: ProviderKind::OpencodeZen,
                base_url: Some(crate::settings::default_url(ProviderKind::OpencodeZen).into()), api_key: Some("zen-key".into()), ..Default::default() }], ..Default::default() };
        assert_eq!(config.credentials().0.as_deref(), Some("go-key"));
        assert_eq!(config.opencode_channel(ProviderKind::OpencodeZen).unwrap().credentials().0.as_deref(), Some("zen-key"));
    }

    #[test]
    fn zen_protocols_do_not_borrow_go_minimax_protocol_or_guess_jev() {
        let mut provider = Provider::new("key".into(), crate::settings::default_url(ProviderKind::OpencodeZen).into(), "big-pickle".into()).unwrap();
        provider.kind = ProviderKind::OpencodeZen;
        assert_eq!(provider.effective_kind_for("big-pickle").unwrap(), ProviderKind::Openai);
        assert_eq!(provider.effective_kind_for("minimax-m3").unwrap(), ProviderKind::Openai);
        assert_eq!(provider.effective_kind_for("opencode/gpt-6-luna").unwrap(), ProviderKind::OpenaiResponses);
        assert_eq!(provider.effective_kind_for("qwen3.8-flash").unwrap(), ProviderKind::Anthropic);
        assert!(provider.effective_kind_for("jev-1.13-free").is_err());
        assert!(provider.effective_kind_for("gemini-4-argon").is_err());
    }
}

pub fn channel_id(kind: ProviderKind) -> &'static str {
    if kind == ProviderKind::OpencodeZen { "opencode" } else { "opencode-go" }
}
pub fn channel_name(kind: ProviderKind) -> &'static str {
    if kind == ProviderKind::OpencodeZen { "OpenCode Zen" } else { "OpenCode Go" }
}
pub fn selection(model: &str) -> Option<(ProviderKind, &str)> {
    if let Some(id) = model.strip_prefix("opencode-go/") { Some((ProviderKind::OpencodeGo, id)) }
    else { model.strip_prefix("opencode/").map(|id| (ProviderKind::OpencodeZen, id)) }
}

const CHAT: &[&str] = &[
    "glm-5.3-flash",
    "glm-5.3",
    "glm-5.2",
    "glm-5.1",
    "glm-5",
    "kimi-k3",
    "kimi-k2.7-code",
    "kimi-k2.6",
    "kimi-k2.5",
    "longcat-2.0",
    "longcat-2.5-preview-free",
    "step-5-preview-free",
    "step-5-preview",
    "cat-jam-free",
    "deepseek-v4.1-flash",
    "deepseek-v4-pro",
    "deepseek-v4-flash",
    "deepseek-v4-flash-vision-exp",
    "deepseek-flash",
    "mimo-v2.6-flash",
    "mimo-v2.6-pro",
    "mimo-v2.5",
    "mimo-v2.5-pro",
    "mimo-v2-pro",
    "mimo-v2-omni",
    "hy4-preview",
    "hy3",
    "hy3-preview",
    "space-bunny",
];
const MESSAGES: &[&str] = &[
    "minimax-m3",
    "minimax-m2.7",
    "minimax-m2.5",
    "claude-haiku-5-5",
    "qwen3.8-max",
    "qwen3.8-flash",
    "qwen3.7-max",
    "qwen3.7-plus",
    "qwen3.6-plus",
    "qwen3.5-plus",
];
const RESPONSES: &[&str] = &[
    "grok-4.7",
    "grok-4.6",
    "grok-4.5",
    "gpt-6-luna",
    "gpt-5.6-luna",
    "muse-spark-1.3-contributor",
    "muse-spark-1.2-contributor",
];

/// Auto-review defaults on the OpenCode Go plan, in preference order. Used only when the
/// user has not chosen a review model; the first one with a known wire protocol wins.
const GO_REVIEW_DEFAULTS: &[&str] = &["deepseek-v4.1-flash", "claude-haiku-5-5"];

impl Provider {
    pub fn is_opencode(&self) -> bool { self.kind.is_opencode() || self.is_go() }
    pub fn panel_model_id(&self) -> String {
        self.panel_models.iter().find(|item| item["provider"] == serde_json::json!(self.kind)
            && item["base_url"] == self.base_url && item["model"] == self.model_id())
            .and_then(|item| item["id"].as_str()).map(str::to_owned).unwrap_or_else(|| {
                if self.panel_models.is_empty() { self.model.clone() }
                else { format!("{}/{}", channel_id(self.kind), self.model_id()) }
            })
    }
    /// Review model used when none is configured: on OpenCode Go, the first of
    /// `GO_REVIEW_DEFAULTS`; otherwise (or if none is known) the current task model.
    pub fn default_review_model(&self) -> String {
        if self.is_go() {
            self.first_known_model(GO_REVIEW_DEFAULTS)
        } else {
            self.model.clone()
        }
    }
    pub(crate) fn first_known_model(&self, candidates: &[&str]) -> String {
        candidates
            .iter()
            .find(|candidate| self.effective_kind_for(candidate).is_ok())
            .map_or_else(|| self.model.clone(), |candidate| (*candidate).to_owned())
    }
    pub fn is_go(&self) -> bool {
        self.kind == ProviderKind::OpencodeGo
            || reqwest::Url::parse(&self.base_url).is_ok_and(|u| {
                u.host_str() == Some("opencode.ai")
                    && matches!(u.path().trim_end_matches('/'), "/zen/go/v1" | "/inference/go/v1")
            })
    }
    /// Whether this request would go out on the Anthropic Messages wire protocol.
    pub fn request_is_anthropic(&self) -> anyhow::Result<bool> {
        Ok(self.effective_kind()? == ProviderKind::Anthropic)
    }
    pub fn model_id(&self) -> &str {
        if self.is_opencode() {
            self.model
                .strip_prefix(if self.kind == ProviderKind::OpencodeZen { "opencode/" } else { "opencode-go/" })
                .unwrap_or(&self.model)
        } else {
            &self.model
        }
    }
    pub fn effective_kind(&self) -> Result<ProviderKind> {
        self.effective_kind_for(&self.model)
    }
    pub fn effective_kind_for(&self, model: &str) -> Result<ProviderKind> {
        if self.kind == ProviderKind::QianfanTokenPlan { return Ok(ProviderKind::Openai); }
        if self.kind == ProviderKind::KimiCode { return Ok(ProviderKind::OpenaiResponses); }
        if !self.kind.is_opencode() {
            return Ok(self.kind);
        }
        let model = model.strip_prefix(if self.kind == ProviderKind::OpencodeZen { "opencode/" } else { "opencode-go/" }).unwrap_or(model);
        if let Some(kind) = self.model_protocols.get(model) {
            if kind.is_opencode() {
                bail!("model_protocols must name a wire protocol, not an OpenCode channel");
            }
            return Ok(*kind);
        }
        if let Some(kind) = self.protocol_catalog.get(model) {
            return kind.ok_or_else(|| anyhow::anyhow!("{} model protocol is not adapted for {model}; a new wire adapter is required", channel_name(self.kind)));
        }
        if self.kind == ProviderKind::OpencodeZen {
            if model.starts_with("gpt-") || model.starts_with("grok-") || model.starts_with("muse-spark-") {
                return Ok(ProviderKind::OpenaiResponses);
            }
            if model.starts_with("claude-") || model.starts_with("qwen") { return Ok(ProviderKind::Anthropic); }
            if model == "big-pickle" || model.ends_with("-free") && !model.starts_with("jev-")
                || model.starts_with("minimax-") || CHAT.contains(&model) {
                return Ok(ProviderKind::Openai);
            }
            bail!("OpenCode Zen model protocol is not adapted for {model}; the model remains listed but cannot be called by texo-agent yet");
        }
        if CHAT.contains(&model) {
            return Ok(ProviderKind::Openai);
        }
        if MESSAGES.contains(&model) {
            return Ok(ProviderKind::Anthropic);
        }
        if RESPONSES.contains(&model) {
            return Ok(ProviderKind::OpenaiResponses);
        }
        bail!(
            "Unknown OpenCode Go model protocol for {model}; set model_protocols to openai, anthropic or openai-responses using the provider documentation"
        )
    }
    pub fn request(&self, endpoint: &str) -> reqwest::RequestBuilder {
        let request = self.client.post(format!("{}/{endpoint}", self.base_url));
        if self.is_opencode() {
            request.header("x-opencode-session", &self.session_id)
        } else {
            request
        }
    }
}
