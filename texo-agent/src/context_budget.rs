//! Context capacity belongs to an endpoint/model, not to the transcript's JSON size.
use crate::{config::ProviderKind, protocol::Message, provider::Provider};
use anyhow::{Result, bail};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct Limits {
    pub context_window: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_output_tokens: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_input_tokens: Option<u64>,
}

impl Limits {
    pub fn validate(&self) -> Result<()> {
        if !(1024..=100_000_000).contains(&self.context_window)
            || [self.max_output_tokens, self.max_input_tokens]
                .into_iter()
                .flatten()
                .any(|n| n == 0 || n > self.context_window)
        {
            bail!("Invalid model context limits");
        }
        Ok(())
    }

    pub fn from_metadata(value: &Value) -> Option<Self> {
        let limits = Self {
            context_window: value["context_window"]
                .as_u64()
                .or_else(|| value["context_length"].as_u64())
                .or_else(|| value["max_model_len"].as_u64())
                .or_else(|| value["limit"]["context"].as_u64())?,
            max_output_tokens: value["max_output_tokens"]
                .as_u64()
                .or_else(|| value["limit"]["output"].as_u64()),
            max_input_tokens: value["max_input_tokens"]
                .as_u64()
                .or_else(|| value["limit"]["input"].as_u64()),
        };
        limits.validate().ok()?;
        Some(limits)
    }
}

impl Provider {
    pub fn context_limits_for(&self, model: &str) -> Option<Limits> {
        let wire_model = if self.is_go() {
            model.strip_prefix("opencode-go/").unwrap_or(model)
        } else {
            model
        };
        self.context_overrides
            .get(model)
            .or_else(|| self.context_overrides.get(wire_model))
            .or_else(|| self.context_catalog.get(model))
            .or_else(|| self.context_catalog.get(wire_model))
            .cloned()
            .filter(|limits| limits.validate().is_ok())
            .or_else(|| known_limits(self, wire_model))
    }

    pub fn context_limits(&self) -> Option<Limits> {
        self.context_limits_for(&self.model)
    }
}

fn known_limits(provider: &Provider, model: &str) -> Option<Limits> {
    if let Some(limits) = crate::qianfan::limits(provider, model) {
        return Some(limits);
    }
    let url = reqwest::Url::parse(&provider.base_url).ok()?;
    // OpenCode's own models.dev Go catalog (2026-10-14), with deepseek-flash
    // using the V4.1 entry. Restrict defaults to the actual channel URL: a proxy
    // or local deployment with the same model name can have a smaller window.
    if url.host_str() == Some("opencode.ai") && matches!(url.path().trim_end_matches('/'), "/zen/go/v1" | "/inference/go/v1") {
        let models: BTreeMap<String, Limits> =
            serde_json::from_str(include_str!("context_models.json")).ok()?;
        return models.get(model).cloned();
    }
    if url.host_str() == Some("api.deepseek.com")
        && matches!(
            model,
            "deepseek-flash"
                | "deepseek-v4.1-flash"
                | "deepseek-v4-flash"
                | "deepseek-v4-flash-vision-exp"
                | "deepseek-v4-pro"
                | "deepseek-v4-pro-0813"
        )
    {
        // https://api-docs.deepseek.com/api/list-models/ (2026-10-14).
        return Some(Limits {
            context_window: 1_048_576,
            max_output_tokens: Some(393_216),
            max_input_tokens: None,
        });
    }
    None
}

/// Anthropic input excludes cache reads/writes. Chat/Responses input already includes them.
pub fn used_tokens(provider: &Provider, usage: &Value) -> Option<u64> {
    let mut input = usage["input_tokens"].as_u64()?;
    if provider.request_is_anthropic().ok()? {
        input = input
            .saturating_add(usage["cached_input_tokens"].as_u64().unwrap_or(0))
            .saturating_add(usage["cache_creation_input_tokens"].as_u64().unwrap_or(0));
    }
    Some(input.saturating_add(usage["output_tokens"].as_u64()?))
}

fn fingerprint(messages: &[Message]) -> Result<String> {
    Ok(format!(
        "{:x}",
        Sha256::digest(serde_json::to_vec(messages)?)
    ))
}

/// Local estimates cover new results/system text until the next API measurement.
/// This is deliberately conservative, not a model tokenizer. Binary attachments are
/// not base64 text tokens; budget a bounded allowance until their usage is measured.
fn estimate(provider: &Provider, messages: &[Message], definitions: &[Value]) -> Result<u64> {
    let projection = provider.model_history(messages);
    let messages = projection.as_ref();
    let bytes = crate::compaction::context_size(messages)? + serde_json::to_vec(definitions)?.len();
    let attachments = messages
        .iter()
        .map(|m| m.images.len() + m.documents.len())
        .sum::<usize>();
    Ok((bytes as u64).saturating_add(attachments as u64 * 32_768))
}

/// A measured prefix is valid only on the same endpoint/model and unchanged history.
/// Persist it so resume does not fall back to an estimate of a large existing transcript.
#[derive(Clone, Debug, Deserialize, Serialize)]
pub struct Observation {
    model: String,
    base_url: String,
    provider: ProviderKind,
    history_len: usize,
    history_digest: String,
    used_tokens: u64,
    overhead_tokens: u64,
    #[serde(default)]
    image_support: Option<bool>,
    #[serde(default)]
    tool_image_limit: Option<usize>,
    #[serde(default)]
    browser_receipt_version: u8,
}

impl Observation {
    pub fn record(
        provider: &Provider,
        usage: Option<&Value>,
        history: &[Message],
        overhead_tokens: u64,
    ) -> Result<Option<Self>> {
        let Some(tokens) = usage.and_then(|u| used_tokens(provider, u)) else {
            return Ok(None);
        };
        Ok(Some(Self {
            model: provider.model.clone(),
            base_url: provider.base_url.clone(),
            provider: provider.kind,
            history_len: history.len(),
            history_digest: fingerprint(history)?,
            used_tokens: tokens,
            overhead_tokens,
            image_support: provider.image_support(),
            tool_image_limit: Some(provider.tool_image_history_limit()),
            browser_receipt_version: 1,
        }))
    }

    pub(crate) fn matches(&self, provider: &Provider, history: &[Message]) -> Result<bool> {
        Ok(self.model == provider.model
            && self.base_url == provider.base_url
            && self.provider == provider.kind
            && self.image_support == provider.image_support()
            && self.tool_image_limit.unwrap_or(4) == provider.tool_image_history_limit()
            && self.browser_receipt_version == 1
            && self.history_len <= history.len()
            && self.history_digest == fingerprint(&history[..self.history_len])?)
    }

    /// Called only after a verified matching prefix underwent runtime pruning.
    /// Do not subtract guessed token counts for removed text/images. Charge the
    /// replacement stubs; additions beyond the measured prefix are counted by
    /// Request::new as usual. Arbitrary edits must still invalidate the prefix.
    pub(crate) fn after_prune(&mut self, provider: &Provider, history: &[Message], replacements: &[usize]) -> Result<()> {
        for &i in replacements.iter().filter(|&&i| i < self.history_len) {
            self.used_tokens = self.used_tokens.saturating_add(
                estimate(provider, &history[i..i + 1], &[])?.saturating_sub(estimate(provider, &[], &[])?));
        }
        self.history_digest = fingerprint(&history[..self.history_len])?;
        Ok(())
    }
}

pub struct Request {
    pub used_tokens: u64,
    pub measured: bool,
    pub overhead_tokens: u64,
    bytes: usize,
    history_bytes: usize,
}

impl Request {
    pub fn new(
        provider: &Provider,
        messages: &[Message],
        definitions: &[Value],
        history: &[Message],
        observation: Option<&Observation>,
    ) -> Result<Self> {
        let estimated = estimate(provider, messages, definitions)?;
        let overhead_tokens = estimated.saturating_sub(estimate(provider, history, &[])?);
        let mut used_tokens = estimated;
        let mut measured = false;
        if let Some(observation) = observation
            && observation.matches(provider, history)?
        {
            used_tokens = observation
                .used_tokens
                .saturating_add(
                    estimate(provider, &history[observation.history_len..], &[])?
                        .saturating_sub(estimate(provider, &[], &[])?),
                )
                .saturating_add(overhead_tokens.saturating_sub(observation.overhead_tokens));
            measured = true;
        }
        Ok(Self {
            used_tokens,
            measured,
            overhead_tokens,
            bytes: crate::compaction::context_size(messages)?,
            history_bytes: crate::compaction::context_size(history)?,
        })
    }
}

pub struct Budget {
    pub limits: Option<Limits>,
    pub trigger_tokens: Option<u64>,
    pub input_limit: Option<u64>,
    byte_limit: Option<usize>,
}

impl Budget {
    pub fn new(provider: &Provider, config: &crate::config::Config) -> Self {
        let limits = provider.context_limits();
        let input_limit = limits.as_ref().map(|l| {
            let default_output = if provider.request_is_anthropic().unwrap_or(false) {
                8192
            } else if provider.reasoning_effort.as_deref() == Some("max") {
                131_072
            } else {
                65_536
            };
            let output = provider
                .max_output_tokens
                .map(u64::from)
                .unwrap_or(default_output.min(l.context_window / 5))
                .min(l.max_output_tokens.unwrap_or(l.context_window));
            l.context_window
                .saturating_sub(output)
                .min(l.max_input_tokens.unwrap_or(l.context_window))
        });
        let trigger_tokens = limits
            .as_ref()
            .zip(input_limit)
            .map(|(l, input)| (l.context_window * 4 / 5).min(input));
        let byte_limit = config
            .context_bytes
            .map(|n| n.clamp(16 * 1024, 8 * 1024 * 1024))
            .or_else(|| limits.is_none().then_some(512 * 1024));
        Self {
            limits,
            trigger_tokens,
            input_limit,
            byte_limit,
        }
    }

    /// Batch history edits only under pressure, before the summary threshold.
    /// Keep spare room for a measured request after pruning: the conservative
    /// observation cannot subtract unknown token savings before that response.
    pub fn should_prune(&self, request: &Request) -> bool {
        self.trigger_tokens
            .is_some_and(|n| request.used_tokens >= n * 3 / 4)
            || self.byte_limit.is_some_and(|n| request.history_bytes > n * 3 / 4)
    }

    pub fn should_compact(&self, request: &Request) -> bool {
        self.trigger_tokens
            .is_some_and(|n| request.used_tokens >= n)
            || self.byte_limit.is_some_and(|n| request.history_bytes > n)
    }

    pub fn exceeds(&self, request: &Request) -> bool {
        self.input_limit.is_some_and(|n| request.used_tokens > n)
            || self
                .byte_limit
                .is_some_and(|n| request.bytes > n + 256 * 1024)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn go(model: &str) -> Provider {
        let mut provider = Provider::new(
            "fixture".into(),
            "https://opencode.ai/zen/go/v1".into(),
            model.into(),
        )
        .unwrap();
        provider.kind = ProviderKind::OpencodeGo;
        provider
    }

    fn measured(provider: &Provider, history: &[Message], tokens: u64) -> Request {
        let usage = json!({"input_tokens":tokens,"output_tokens":0});
        let observation = Observation::record(provider, Some(&usage), history, 0)
            .unwrap()
            .unwrap();
        // Resume preserves the API measurement instead of re-estimating the prefix.
        let observation: Observation =
            serde_json::from_value(serde_json::to_value(observation).unwrap()).unwrap();
        Request::new(provider, history, &[], history, Some(&observation)).unwrap()
    }

    #[test]
    fn pruning_waits_for_pressure_and_leaves_room_before_compaction() {
        let provider = go("deepseek-v4.1-flash");
        let history = vec![Message::text("user", "large existing history ".repeat(50_000))];
        let budget = Budget::new(&provider, &Default::default());
        // A large byte representation alone must not break a measured warm prefix.
        assert!(!budget.should_prune(&measured(&provider, &history, 300_000)));
        let near = measured(&provider, &history, 650_000);
        assert!(budget.should_prune(&near));
        assert!(!budget.should_compact(&near));
        let full = measured(&provider, &history, 850_000);
        assert!(budget.should_prune(&full));
        assert!(budget.should_compact(&full));
        assert!(Budget::new(&provider, &crate::config::Config {
            context_bytes: Some(512 * 1024), ..Default::default()
        }).should_prune(&measured(&provider, &history, 300_000)));
    }

    #[test]
    fn qianfan_session_3kh5ta_uses_tokens_instead_of_512_kib() {
        let mut provider = Provider::new("fixture".into(),
            "https://qianfan.baidubce.com/v2/tokenplan/personal".into(),
            "deepseek-v4.1-flash".into()).unwrap();
        provider.kind = ProviderKind::QianfanTokenPlan;
        let history = vec![Message::text("user", "x".repeat(526_082))];
        let budget = Budget::new(&provider, &Default::default());
        assert_eq!(budget.trigger_tokens, Some(800_000));
        assert!(!budget.should_compact(&measured(&provider, &history, 194_888)));
        assert!(budget.should_compact(&measured(&provider, &history, 800_000)));
        provider.context_overrides.insert(provider.model.clone(), Limits {
            context_window:128_000, max_output_tokens:Some(8192), max_input_tokens:None,
        });
        assert_eq!(Budget::new(&provider, &Default::default()).trigger_tokens, Some(102_400));
        provider.context_overrides.clear();
        provider.model = "qianfan-code-latest".into();
        assert!(provider.context_limits().is_none());
        provider.model = "deepseek-v4.1-flash".into();
        provider.base_url = "https://proxy.example/v2/tokenplan/personal".into();
        assert!(provider.context_limits().is_none());
    }

    #[test]
    fn deepseek_175k_session_does_not_compact_at_512_kib() {
        let provider = go("deepseek-v4.1-flash");
        let history = vec![Message::text("user", "x".repeat(525_894))];
        let request = measured(&provider, &history, 174_901);
        let budget = Budget::new(&provider, &Default::default());
        assert!(request.history_bytes > 512 * 1024);
        assert!(request.measured);
        assert_eq!(request.used_tokens, 174_901);
        assert_eq!(budget.trigger_tokens, Some(800_000));
        assert!(!budget.should_compact(&request));
        assert!(!budget.exceeds(&request));
        assert!(budget.should_compact(&measured(&provider, &history, 800_000)));
    }

    #[test]
    fn model_and_channel_limits_override_name_based_assumptions() {
        let mut provider = go("deepseek-v4.1-flash");
        let limits = Limits {
            context_window: 64_000,
            max_output_tokens: Some(8000),
            max_input_tokens: None,
        };
        provider
            .context_catalog
            .insert(provider.model.clone(), limits.clone());
        let history = vec![Message::text("user", "small transcript")];
        assert!(
            Budget::new(&provider, &Default::default())
                .should_compact(&measured(&provider, &history, 55_000))
        );
        provider.context_overrides.insert(
            provider.model.clone(),
            Limits {
                context_window: 128_000,
                ..limits
            },
        );
        assert_eq!(provider.context_limits().unwrap().context_window, 128_000);
        let proxy = Provider::new(
            "fixture".into(),
            "https://proxy.example/v1".into(),
            provider.model.clone(),
        )
        .unwrap();
        assert!(proxy.context_limits().is_none());
        provider.base_url = "https://proxy.example/v1".into();
        provider.context_catalog.clear();
        provider.context_overrides.clear();
        assert!(provider.context_limits().is_none());
    }

    #[test]
    fn output_and_input_limits_reduce_available_prompt_capacity() {
        let mut provider = go("deepseek-v4.1-flash");
        provider.max_output_tokens = Some(384_000);
        assert_eq!(
            Budget::new(&provider, &Default::default()).trigger_tokens,
            Some(616_000)
        );
        // Space Bunny has a smaller advertised input cap than its total window.
        let provider = go("space-bunny");
        let budget = Budget::new(&provider, &Default::default());
        assert_eq!(budget.trigger_tokens, Some(524_288));
        assert_eq!(budget.input_limit, Some(524_288));
    }

    #[test]
    fn new_results_and_system_tool_overhead_are_not_hidden_by_cached_usage() {
        let provider = go("deepseek-v4.1-flash");
        let mut history = vec![Message::text("user", "original")];
        let observation = Observation::record(
            &provider,
            Some(&json!({"input_tokens":790_000,"output_tokens":0})),
            &history,
            0,
        )
        .unwrap()
        .unwrap();
        history.push(Message::text("tool", "x".repeat(12_000)));
        let mut messages = vec![Message::text("system", "instructions")];
        messages.extend(history.clone());
        let definitions = vec![json!({"description":"x".repeat(10_000)})];
        let request = Request::new(
            &provider,
            &messages,
            &definitions,
            &history,
            Some(&observation),
        )
        .unwrap();
        assert!(request.measured);
        assert!(request.used_tokens > 810_000);
        assert!(Budget::new(&provider, &Default::default()).should_compact(&request));
    }

    #[test]
    fn increasing_image_history_invalidates_old_capacity_measurement() {
        let mut provider=Provider::new("test".into(),"https://api.kimi.com/coding/v1".into(),"k3.1-pro".into()).unwrap();
        provider.kind=ProviderKind::KimiCode;
        let history=[Message::text("user","original")];
        let measured=Observation::record(&provider,Some(&json!({"input_tokens":1000,"output_tokens":0})),&history,0).unwrap().unwrap();
        assert!(measured.matches(&provider,&history).unwrap());
        let mut old_transport=serde_json::to_value(&measured).unwrap();
        old_transport.as_object_mut().unwrap().remove("browser_receipt_version");
        let old_transport:Observation=serde_json::from_value(old_transport).unwrap();
        assert!(!old_transport.matches(&provider,&history).unwrap());
        provider.context_overrides.insert("k3.1-pro".into(),Limits{context_window:1_048_576,max_output_tokens:None,max_input_tokens:None});
        assert!(!measured.matches(&provider,&history).unwrap());
        let mut legacy=serde_json::to_value(&measured).unwrap();legacy.as_object_mut().unwrap().remove("tool_image_limit");
        let legacy:Observation=serde_json::from_value(legacy).unwrap();
        assert!(!legacy.matches(&provider,&history).unwrap());
    }

    #[test]
    fn switching_models_endpoints_or_rewriting_history_discards_the_measurement() {
        let mut provider = go("deepseek-v4.1-flash");
        let history = vec![Message::text("user", "original")];
        let observation = Observation::record(
            &provider,
            Some(&json!({"input_tokens":790_000,"output_tokens":0})),
            &history,
            0,
        )
        .unwrap()
        .unwrap();
        provider.model = "kimi-k2.6".into();
        assert!(
            !Request::new(&provider, &history, &[], &history, Some(&observation))
                .unwrap()
                .measured
        );
        provider.model = observation.model.clone();
        provider.base_url = "https://proxy.example/v1".into();
        assert!(
            !Request::new(&provider, &history, &[], &history, Some(&observation))
                .unwrap()
                .measured
        );
        provider.base_url = observation.base_url.clone();
        let rewritten = vec![Message::text("user", "rewound history")];
        assert!(
            !Request::new(&provider, &rewritten, &[], &rewritten, Some(&observation))
                .unwrap()
                .measured
        );
        assert!(
            !Request::new(&provider, &[], &[], &[], Some(&observation))
                .unwrap()
                .measured
        );
    }

    #[test]
    fn cache_usage_is_counted_once_for_each_wire_protocol() {
        let mut provider = go("deepseek-v4.1-flash");
        let usage = json!({"input_tokens":100_000,"output_tokens":1000,"cached_input_tokens":80_000,"cache_creation_input_tokens":5000});
        assert_eq!(used_tokens(&provider, &usage), Some(101_000));
        provider.kind = ProviderKind::Anthropic;
        assert_eq!(used_tokens(&provider, &usage), Some(186_000));
    }

    #[test]
    fn explicit_byte_limit_and_unknown_models_keep_legacy_behavior() {
        let provider = go("deepseek-v4.1-flash");
        let history = vec![Message::text("user", "x".repeat(525_894))];
        let request = measured(&provider, &history, 174_901);
        let config = crate::config::Config {
            context_bytes: Some(512 * 1024),
            ..Default::default()
        };
        assert!(Budget::new(&provider, &config).should_compact(&request));
        let unknown = Provider::new(
            "fixture".into(),
            "https://local.example/v1".into(),
            "unknown".into(),
        )
        .unwrap();
        let budget = Budget::new(&unknown, &Default::default());
        assert!(budget.should_compact(&request));
        assert!(budget.limits.is_none());
    }

    #[test]
    fn advertised_metadata_is_validated_and_supports_common_catalog_shapes() {
        assert_eq!(
            Limits::from_metadata(&json!({"context_window":1_048_576,"max_output_tokens":393_216}))
                .unwrap()
                .context_window,
            1_048_576
        );
        assert_eq!(
            Limits::from_metadata(
                &json!({"limit":{"context":200_000,"input":180_000,"output":8000}})
            )
            .unwrap()
            .max_input_tokens,
            Some(180_000)
        );
        for invalid in [
            json!({"context_window":0}),
            json!({"context_window":"1000000"}),
            json!({"context_window":1024,"max_output_tokens":2000}),
        ] {
            assert!(Limits::from_metadata(&invalid).is_none());
        }
        let defaults: BTreeMap<String, Limits> =
            serde_json::from_str(include_str!("context_models.json")).unwrap();
        for limits in defaults.values() {
            limits.validate().unwrap();
        }
    }
}
