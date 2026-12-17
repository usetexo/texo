//! Model effort capabilities and protocol-specific request fields.
//! Defaults omit the parameter; unsupported levels never silently map to another level.
//!
//! Claude Code's `MAX_THINKING_TOKENS` is a token budget applied before the first
//! response, and Claude Code sends the number itself: `{type:"enabled",budgetTokens:N}`.
//! A model that publishes a token-budget surface is handled the same way here — the
//! number goes on the wire unchanged. Every model texo-agent talks to today publishes
//! effort levels instead (what Claude Code's own catalog calls `thinking.type=effort`),
//! so a budget there has to be expressed by rank rather than by a timeout; that ladder
//! is texo-agent's own adaptation, not a vendor-published number.
use crate::{config::ProviderKind, provider::Provider};
use anyhow::{Context, Result, bail};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::sync::atomic::{AtomicBool, Ordering};

/// Thinking budget each level stands for. This is texo-agent's own conversion
/// ladder, not a vendor-published number: it only has to rank levels against a
/// budget. Claude Code floors its budget at 1024 tokens and its documented top
/// is the 32k budget texo-agent already used as the top level.
///
/// Only effort-only surfaces go through this ranking; a model that declares a
/// token budget (see `Budget`) receives the number itself.
const LADDER: [(&str, u64); 7] = [
    ("none", 0),
    ("minimal", 1024),
    ("low", 4096),
    ("medium", 8192),
    ("high", 16384),
    ("xhigh", 24576),
    ("max", 32768),
];

/// Claude Code never sets a positive budget below this floor.
const BUDGET_FLOOR: u64 = 1024;

/// A thinking surface that takes a literal token budget — the shape Claude Code
/// sends as `{type:"enabled",budgetTokens:N}`. `/models` declares it as
/// `{"thinking":{"type":"budget","min_tokens":1024,"max_tokens":32768}}`; the
/// `"budget_tokens"` spelling is accepted as a synonym. Without such a
/// declaration a model is treated as effort-only and nothing is guessed.
#[derive(Clone, Debug, Deserialize, Serialize, PartialEq)]
pub struct Budget {
    /// The API rejects a budget below this (`budget_tokens >= 1024`).
    pub min: u64,
    /// The model's own ceiling, when it publishes one.
    pub max: Option<u64>,
}

impl Budget {
    fn from_metadata(value: &Value) -> Option<Self> {
        let declared = value["thinking"]["type"].as_str()?;
        if !matches!(declared, "budget" | "budget_tokens") {
            return None;
        }
        Some(Self {
            min: value["thinking"]["min_tokens"]
                .as_u64()
                .unwrap_or(BUDGET_FLOOR),
            max: value["thinking"]["max_tokens"].as_u64(),
        })
    }

    /// The literal budget for a request: the configured number, kept inside the
    /// API floor and the model's ceiling. `None` when the ceiling cannot hold the
    /// floor, which leaves the effort ladder in charge of that request.
    fn request(&self, tokens: u64, max_output_tokens: Option<u32>) -> Option<u64> {
        if tokens == 0 {
            return None;
        }
        let ceiling = self
            .max
            .into_iter()
            .chain(max_output_tokens.map(|value| u64::from(value).saturating_sub(1)))
            .min();
        match ceiling {
            Some(ceiling) if ceiling < self.min => None,
            Some(ceiling) => Some(tokens.clamp(self.min, ceiling)),
            None => Some(tokens.max(self.min)),
        }
    }
}

pub fn budget_tokens(level: &str) -> Option<u64> {
    LADDER
        .iter()
        .find(|(name, _)| *name == level)
        .map(|(_, tokens)| *tokens)
}

/// Claude Code caps the budget at one token below the request's max output
/// tokens and never below 1024; `0` stays the explicit "thinking off" value.
pub fn effective_budget(tokens: u64, max_output_tokens: Option<u32>) -> u64 {
    if tokens == 0 {
        return 0;
    }
    let ceiling = max_output_tokens
        .map(|value| u64::from(value).saturating_sub(1))
        .unwrap_or(u64::MAX);
    tokens.min(ceiling).max(BUDGET_FLOOR)
}

/// The deepest level that stays within `budget`. A budget below every ranked
/// level uses the lowest one, since an effort level cannot express less thinking
/// than that; a level this table cannot rank is never guessed at.
pub fn level_within(levels: &[String], budget: u64) -> Option<String> {
    let ranked = || {
        levels
            .iter()
            .filter_map(|level| budget_tokens(level).map(|tokens| (level, tokens)))
    };
    if budget == 0 {
        return ranked()
            .min_by_key(|(_, tokens)| *tokens)
            .map(|(level, _)| level.clone());
    }
    ranked()
        .filter(|(_, tokens)| *tokens > 0 && *tokens <= budget)
        .max_by_key(|(_, tokens)| *tokens)
        .or_else(|| {
            ranked()
                .filter(|(_, tokens)| *tokens > 0)
                .min_by_key(|(_, tokens)| *tokens)
        })
        .map(|(level, _)| level.clone())
}

/// Reads Claude Code's `MAX_THINKING_TOKENS`, accepting the scientific notation
/// and digit separators Claude Code accepts.
pub fn max_thinking_tokens_from_env() -> Result<Option<u64>> {
    max_thinking_tokens(|name| std::env::var(name).ok())
}

fn max_thinking_tokens(get: impl Fn(&str) -> Option<String>) -> Result<Option<u64>> {
    let Some(raw) = get("MAX_THINKING_TOKENS").filter(|value| !value.trim().is_empty()) else {
        return Ok(None);
    };
    let value = raw
        .trim()
        .replace('_', "")
        .parse::<f64>()
        .with_context(|| "Invalid MAX_THINKING_TOKENS: expected a token count")?;
    if !value.is_finite() || !(0.0..=f64::from(u32::MAX)).contains(&value) {
        bail!(
            "Invalid MAX_THINKING_TOKENS: expected 0..={} tokens",
            u32::MAX
        );
    }
    Ok(Some(value as u64))
}

/// Report the first budget decision of this process; later turns stay quiet.
fn notice_budget(message: String) {
    static NOTIFIED: AtomicBool = AtomicBool::new(false);
    if NOTIFIED.swap(true, Ordering::Relaxed) {
        return;
    }
    let _ = crate::progress::event(
        "reasoning_budget_adjusted",
        &serde_json::json!({"detail":message}),
    );
}

#[derive(Clone, Default, Deserialize, Serialize)]
pub struct Profile {
    pub levels: Vec<String>,
    pub default: Option<String>,
    /// Present only when the model's thinking surface takes a literal budget.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub budget: Option<Budget>,
}

fn known(model: &str) -> Profile {
    // Official contracts: BigModel GLM-5.3; DeepSeek thinking_mode;
    // OpenAI GPT-5.6/GPT-6 model pages. Do not infer support from "Flash" alone.
    let model = model.to_ascii_lowercase();
    let (levels, default): (&[&str], _) = match model.as_str() {
        "glm-5.3" | "glm-5.3-flash" | "glm-5.3-flashx" => (&["low", "high", "max"], Some("max")),
        "deepseek-flash"
        | "deepseek-v4-flash"
        | "deepseek-v4-flash-vision-exp"
        | "deepseek-v4.1-flash"
        | "deepseek-v4-pro"
        | "deepseek-v4-pro-0813" => (&["none", "low", "high", "max"], Some("high")),
        "gpt-5.6-sol" | "gpt-5.6" | "gpt-5.6-terra" | "gpt-5.6-luna" | "gpt-6-sol"
        | "gpt-6-luna" => (&["none", "low", "medium", "high", "xhigh", "max"], None),
        "gpt-6-astra" | "gpt-6.1-sol" => (&["low", "medium", "high", "xhigh", "max"], None),
        _ => (&[], None),
    };
    Profile {
        levels: levels.iter().map(|v| (*v).into()).collect(),
        default: default.map(str::to_owned),
        // None of these providers documents a token-budget field; Claude Code's
        // own catalog describes every current model as effort-based too.
        budget: None,
    }
}

impl Profile {
    /// /models can declare capabilities for models unknown to this version.
    pub fn from_metadata(value: &Value) -> Option<Self> {
        let budget = Budget::from_metadata(value);
        let Some(raw) = value["effort"]["supported_levels"].as_array() else {
            // A budget-only surface lists no levels at all; keep its declaration.
            return budget.map(|budget| Self {
                budget: Some(budget),
                ..Self::default()
            });
        };
        let mut levels = Vec::new();
        for level in raw.iter().filter_map(Value::as_str) {
            if matches!(
                level,
                "none" | "minimal" | "low" | "medium" | "high" | "xhigh" | "max"
            ) && !levels.iter().any(|v| v == level)
            {
                levels.push(level.to_owned());
            }
        }
        let default = value["effort"]["default_level"]
            .as_str()
            .filter(|v| levels.iter().any(|level| level == v))
            .map(str::to_owned);
        Some(Self {
            levels,
            default,
            budget,
        })
    }
}

impl Provider {
    pub fn effort_profile(&self) -> Profile {
        self.effort_profile_for(&self.model)
    }
    pub fn effort_profile_for(&self, model: &str) -> Profile {
        let Ok(kind) = self.effective_kind_for(model) else {
            return Profile::default();
        };
        let wire_model = if self.is_go() {
            model.strip_prefix("opencode-go/").unwrap_or(model)
        } else {
            model
        };
        // Only DeepSeek's Messages effort contract is verified here. A model that
        // declares a token-budget surface is the exception: the budget is the
        // Anthropic protocol's own field, not one of these effort levels.
        let declared = self
            .effort_catalog
            .get(wire_model)
            .or_else(|| self.effort_catalog.get(model));
        // A gateway's thinking contract can differ from the model vendor's.
        // Token Plan has no verified effort-level contract; preserve its defaults
        // unless this endpoint explicitly declares capabilities in configuration.
        if self.kind == ProviderKind::QianfanTokenPlan && declared.is_none() {
            return Profile::default();
        }
        if kind == ProviderKind::Anthropic
            && !wire_model.to_ascii_lowercase().starts_with("deepseek-")
        {
            let budget_surface = declared.is_some_and(|profile| profile.budget.is_some());
            if !budget_surface {
                return Profile::default();
            }
        }
        // Kimi Code's own Responses contract; do not borrow capabilities for
        // similarly named models on another provider or gateway.
        // https://www.kimi.com/code/docs/en/kimi-code/models.html
        let fallback = if self.kind == ProviderKind::KimiCode {
            let default = match wire_model {
                "k3.1-pro" | "k3.1-pro-highspeed" | "k3" | "k3-256k" => Some("high"),
                "kimi-for-coding" => Some("max"),
                _ => None,
            };
            Profile {
                levels: default
                    .map(|_| vec!["low".into(), "high".into(), "max".into()])
                    .unwrap_or_default(),
                default: default.map(str::to_owned),
                budget: None,
            }
        } else {
            known(wire_model)
        };
        if let Some(reported) = declared {
            let mut profile = reported.clone();
            if !fallback.levels.is_empty() {
                profile
                    .levels
                    .retain(|level| fallback.levels.contains(level));
                // DeepSeek's /models lists thinking levels separately from the off switch.
                if fallback.levels.iter().any(|v| v == "none")
                    && !profile.levels.is_empty()
                    && !profile.levels.iter().any(|v| v == "none")
                {
                    profile.levels.insert(0, "none".into());
                }
            }
            profile.default = profile
                .default
                .filter(|value| profile.levels.contains(value));
            return profile;
        }
        fallback
    }

    pub fn set_effort(&mut self, effort: Option<&str>) -> Result<()> {
        let effort = effort.filter(|v| *v != "default");
        if let Some(effort) = effort
            && !self.effort_profile().levels.iter().any(|v| v == effort)
        {
            bail!(
                "模型 {} 不支持思考强度 {}；请选择默认或模型支持的档位。",
                self.model,
                effort
            );
        }
        self.reasoning_effort = effort.map(str::to_owned);
        Ok(())
    }

    /// Known thinking Chat Completions models whose protocol requires reasoning
    /// on every historical assistant message. Do not extend this contract to an
    /// arbitrary provider or an older/unknown model based on its name alone.
    /// Contract: https://api-docs.deepseek.com/guides/thinking_mode/#tool-calls
    pub(crate) fn requires_chat_reasoning_replay(&self) -> bool {
        self.model_id().starts_with("deepseek-")
            && !known(self.model_id()).levels.is_empty()
            && self.thinking_budget != Some(0)
            && self.effective_effort().as_deref() != Some("none")
    }

    /// The level a request actually carries: the session's selection, lowered to
    /// the `MAX_THINKING_TOKENS` budget when that budget is smaller. Without the
    /// budget this is the selection itself, so the wire stays unchanged.
    pub fn effective_effort(&self) -> Option<String> {
        let selected = self.reasoning_effort.clone();
        let Some(tokens) = self.thinking_budget else {
            return selected;
        };
        let profile = self.effort_profile();
        let budget = effective_budget(tokens, self.max_output_tokens);
        let Some(bounded) = level_within(&profile.levels, budget) else {
            return selected;
        };
        // `0` is an explicit request to turn thinking off; Claude Code honors it
        // whether or not the model publishes a default level.
        if tokens == 0 {
            notice_budget(match bounded.as_str() {
                "none" => format!("MAX_THINKING_TOKENS=0：{} 本次关闭思考。", self.model),
                _ => format!(
                    "MAX_THINKING_TOKENS=0：{} 无法关闭思考，本次改用最低档位 {bounded}。",
                    self.model
                ),
            });
            return Some(bounded);
        }
        // What the request would otherwise use. An unranked or unknown level is
        // never remapped onto another one.
        let current = selected.clone().or_else(|| profile.default.clone());
        match current.as_deref().and_then(budget_tokens) {
            Some(ranked) if ranked <= budget_tokens(&bounded).unwrap_or(u64::MAX) => selected,
            Some(_) => {
                notice_budget(format!(
                    "MAX_THINKING_TOKENS={tokens} 上限生效：{} 只有档位面，按 texo-agent 的换算改用 {bounded}（原档位 {}）。",
                    self.model,
                    current.as_deref().unwrap_or("default")
                ));
                Some(bounded)
            }
            None if selected.is_some() => selected,
            None => {
                notice_budget(format!(
                    "MAX_THINKING_TOKENS={tokens} 未生效：{} 没有声明默认思考档位；在会话里选定档位后该上限才会生效。",
                    self.model
                ));
                selected
            }
        }
    }

    /// The literal budget Claude Code would put on the wire for this request, or
    /// `None` when the model's surface is effort-only (`thinking.type=effort`),
    /// when the budget is `0`, or when the model's ceiling cannot hold the floor.
    pub fn thinking_budget_request(&self) -> Option<u64> {
        let tokens = self.thinking_budget?;
        self.effort_profile()
            .budget?
            .request(tokens, self.max_output_tokens)
    }

    /// Write the thinking field for this request. The Anthropic protocol is the
    /// one that carries a literal budget, in the same place Claude Code puts
    /// `{type:"enabled",budgetTokens:N}`; a model that declares that surface gets
    /// the number itself and no effort field (the budget is the stronger
    /// statement). Everything else falls back to the level conversion.
    pub fn apply_thinking(&self, body: &mut Value, kind: ProviderKind) {
        if kind == ProviderKind::Openai
            && self.thinking_budget == Some(0)
            && crate::qianfan::can_disable_thinking(self)
        {
            body["thinking"] = json!({"type":"disabled"});
            return;
        }
        if kind == ProviderKind::Anthropic
            && let Some(tokens) = self.thinking_budget
        {
            if tokens == 0 {
                notice_budget(format!(
                    "MAX_THINKING_TOKENS=0：{} 本次关闭思考。",
                    self.model
                ));
                body["thinking"] = json!({"type":"disabled"});
                return;
            }
            if let Some(budget) = self.thinking_budget_request() {
                notice_budget(format!(
                    "MAX_THINKING_TOKENS={tokens}：{} 声明了 token 预算面，原样下发 thinking.budget_tokens={budget}。",
                    self.model
                ));
                body["thinking"] = json!({"type":"enabled","budget_tokens":budget});
                return;
            }
        }
        let Some(effort) = self.effective_effort() else {
            return;
        };
        match kind {
            ProviderKind::OpenaiResponses => body["reasoning"] = json!({"effort":effort}),
            ProviderKind::Anthropic => {
                if effort == "none" {
                    body["thinking"] = json!({"type":"disabled"});
                } else {
                    body["output_config"] = json!({"effort":effort});
                }
            }
            _ => body["reasoning_effort"] = effort.into(),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn kimi_code_uses_native_responses_and_only_its_documented_effort_levels() {
        let mut p = provider("kimi-for-coding", ProviderKind::KimiCode);
        assert_eq!(p.effective_kind().unwrap(), ProviderKind::OpenaiResponses);
        assert_eq!(p.effort_profile().default.as_deref(), Some("max"));
        for model in ["k3.1-pro", "k3.1-pro-highspeed", "k3", "k3-256k"] {
            p.model = model.into();
            assert_eq!(p.effort_profile().default.as_deref(), Some("high"));
            assert_eq!(p.effort_profile().levels, ["low", "high", "max"]);
            assert!(p.set_effort(Some("none")).is_err());
            p.set_effort(Some("high")).unwrap();
            let mut body = json!({});
            p.apply_thinking(&mut body, p.effective_kind().unwrap());
            assert_eq!(body, json!({"reasoning":{"effort":"high"}}));
        }
        for model in ["kimi-for-coding-highspeed", "future-model"] {
            p.model = model.into();
            assert!(p.effort_profile().levels.is_empty());
        }
        p.kind = ProviderKind::OpenaiResponses;
        p.model = "kimi-for-coding".into();
        assert!(p.effort_profile().levels.is_empty());
        assert_eq!(
            crate::settings::default_url(ProviderKind::KimiCode),
            "https://api.kimi.com/coding/v1"
        );
    }

    fn provider(model: &str, kind: ProviderKind) -> Provider {
        let mut p = Provider::new(
            "fixture".into(),
            "http://127.0.0.1:1/v1".into(),
            model.into(),
        )
        .unwrap();
        p.kind = kind;
        // The ambient process environment must not decide these expectations.
        p.thinking_budget = None;
        p
    }
    #[test]
    fn qianfan_uses_chat_without_guessing_vendor_effort_support() {
        let p = provider("glm-5.3", ProviderKind::QianfanTokenPlan);
        assert_eq!(p.effective_kind().unwrap(), ProviderKind::Openai);
        assert!(p.effort_profile().levels.is_empty());
        assert!(!p.is_go());
        assert_eq!(p.model_id(), "glm-5.3");
    }

    #[test]
    fn contracts_and_protocol_fields() {
        let mut glm = provider("glm-5.3-flash", ProviderKind::Openai);
        assert!(glm.set_effort(Some("none")).is_err());
        glm.set_effort(Some("low")).unwrap();
        let mut body = json!({});
        glm.apply_thinking(&mut body, ProviderKind::Openai);
        assert_eq!(body, json!({"reasoning_effort":"low"}));
        glm.set_effort(Some("default")).unwrap();
        let mut body = json!({});
        glm.apply_thinking(&mut body, ProviderKind::Openai);
        assert_eq!(body, json!({}));
        let mut ds = provider("deepseek-flash", ProviderKind::OpenaiResponses);
        ds.set_effort(Some("max")).unwrap();
        ds.apply_thinking(&mut body, ProviderKind::OpenaiResponses);
        assert_eq!(body, json!({"reasoning":{"effort":"max"}}));
        ds.kind = ProviderKind::Anthropic;
        ds.set_effort(Some("none")).unwrap();
        let mut body = json!({});
        ds.apply_thinking(&mut body, ProviderKind::Anthropic);
        assert_eq!(body, json!({"thinking":{"type":"disabled"}}));
        assert!(
            provider("gpt-6-astra", ProviderKind::OpenaiResponses)
                .set_effort(Some("none"))
                .is_err()
        );
        assert!(
            provider("unknown", ProviderKind::Openai)
                .set_effort(Some("high"))
                .is_err()
        );
    }
    #[test]
    fn catalog_capabilities_are_filtered_and_model_specific() {
        let mut p = provider("glm-5.3-flash", ProviderKind::Openai);
        p.effort_catalog.insert(p.model.clone(), Profile::from_metadata(&json!({"effort":{"supported_levels":["none","low","high","high","bogus"],"default_level":"high"}})).unwrap());
        assert_eq!(p.effort_profile().levels, ["low", "high"]);
        assert!(p.set_effort(Some("max")).is_err());
        p.model = "future-model".into();
        p.effort_catalog.insert(
            p.model.clone(),
            Profile::from_metadata(&json!({"effort":{"supported_levels":["low","high"]}})).unwrap(),
        );
        p.set_effort(Some("high")).unwrap();
        p.kind = ProviderKind::Anthropic;
        assert!(p.set_effort(Some("high")).is_err());
    }
    #[test]
    fn budget_selects_the_deepest_level_within_the_limit() {
        let levels = |names: &[&str]| names.iter().map(|v| (*v).to_string()).collect::<Vec<_>>();
        let deepseek = levels(&["none", "low", "high", "max"]);
        assert_eq!(level_within(&deepseek, 0).unwrap(), "none");
        assert_eq!(level_within(&deepseek, 2_000).unwrap(), "low");
        assert_eq!(level_within(&deepseek, 8_000).unwrap(), "low");
        assert_eq!(level_within(&deepseek, 16_384).unwrap(), "high");
        assert_eq!(level_within(&deepseek, 100_000).unwrap(), "max");
        let glm = levels(&["low", "high", "max"]);
        // No off switch: the budget bottoms out at the lowest level.
        assert_eq!(level_within(&glm, 0).unwrap(), "low");
        assert_eq!(level_within(&glm, 8_000).unwrap(), "low");
        assert_eq!(level_within(&glm, 20_000).unwrap(), "high");
        assert!(level_within(&levels(&[]), 8_000).is_none());
        assert!(level_within(&levels(&["future"]), 8_000).is_none());
        assert_eq!(effective_budget(0, Some(100)), 0);
        assert_eq!(effective_budget(500, None), 1_024);
        assert_eq!(effective_budget(8_000, Some(4_096)), 4_095);
    }
    #[test]
    fn budget_env_parsing_matches_claude_code_spellings() {
        let read = |value: Option<&str>| {
            max_thinking_tokens(|name| {
                assert_eq!(name, "MAX_THINKING_TOKENS");
                value.map(str::to_owned)
            })
        };
        assert_eq!(read(None).unwrap(), None);
        assert_eq!(read(Some(" ")).unwrap(), None);
        assert_eq!(read(Some("0")).unwrap(), Some(0));
        assert_eq!(read(Some("64_000")).unwrap(), Some(64_000));
        assert_eq!(read(Some("2e3")).unwrap(), Some(2_000));
        assert!(read(Some("-1")).is_err());
        assert!(read(Some("bogus")).is_err());
        assert!(read(Some("1e30")).is_err());
    }
    #[test]
    fn budget_caps_selection_and_keeps_levels_within_it() {
        let mut deepseek = provider("deepseek-flash", ProviderKind::Openai);
        assert_eq!(deepseek.effective_effort(), None);
        deepseek.thinking_budget = Some(2_000);
        // The model's documented default (high) is lowered before the request.
        assert_eq!(deepseek.effective_effort().unwrap(), "low");
        deepseek.set_effort(Some("max")).unwrap();
        assert_eq!(deepseek.effective_effort().unwrap(), "low");
        deepseek.set_effort(Some("none")).unwrap();
        assert_eq!(deepseek.effective_effort().unwrap(), "none");
        deepseek.thinking_budget = Some(0);
        assert_eq!(deepseek.effective_effort().unwrap(), "none");
        let mut glm = provider("glm-5.3-flash", ProviderKind::Openai);
        glm.thinking_budget = Some(0);
        // No off switch is never mapped onto another level silently: lowest wins.
        assert_eq!(glm.effective_effort().unwrap(), "low");
        let mut unknown = provider("unknown", ProviderKind::Openai);
        unknown.thinking_budget = Some(0);
        assert_eq!(unknown.effective_effort(), None);
    }
    #[test]
    fn declared_budget_surface_gets_the_number_unchanged() {
        let mut declared = provider("legacy-budget", ProviderKind::Anthropic);
        declared.effort_catalog.insert(
            declared.model.clone(),
            Profile::from_metadata(&json!({
                "thinking": {"type": "budget", "min_tokens": 1024, "max_tokens": 16384}
            }))
            .unwrap(),
        );
        // Without the environment variable the request is untouched.
        assert_eq!(declared.thinking_budget_request(), None);
        declared.thinking_budget = Some(8_000);
        // The number itself — no level, no ranking.
        assert_eq!(declared.thinking_budget_request(), Some(8_000));
        let mut body = json!({});
        declared.apply_thinking(&mut body, ProviderKind::Anthropic);
        assert_eq!(
            body,
            json!({"thinking":{"type":"enabled","budget_tokens":8000}})
        );
        // The API floor raises a smaller number; the model ceiling caps a larger one.
        declared.thinking_budget = Some(64);
        assert_eq!(declared.thinking_budget_request(), Some(1_024));
        declared.thinking_budget = Some(100_000);
        assert_eq!(declared.thinking_budget_request(), Some(16_384));
        // The request's own max_tokens caps it further.
        declared.max_output_tokens = Some(4_096);
        assert_eq!(declared.thinking_budget_request(), Some(4_095));
        declared.thinking_budget = Some(0);
        let mut body = json!({});
        declared.apply_thinking(&mut body, ProviderKind::Anthropic);
        assert_eq!(body, json!({"thinking":{"type":"disabled"}}));
        // A ceiling below the floor cannot carry a budget; the ladder decides that
        // request instead of sending a number the API would reject.
        let mut conflicted = provider("tight-budget", ProviderKind::Anthropic);
        conflicted.effort_catalog.insert(
            conflicted.model.clone(),
            Profile::from_metadata(&json!({
                "thinking": {"type": "budget", "max_tokens": 512},
                "effort": {"supported_levels": ["low", "high"], "default_level": "high"}
            }))
            .unwrap(),
        );
        conflicted.thinking_budget = Some(8_000);
        assert_eq!(conflicted.thinking_budget_request(), None);
        assert_eq!(conflicted.effective_effort().unwrap(), "low");
        // Effort-only models keep the conversion, on every protocol.
        let mut deepseek = provider("deepseek-flash", ProviderKind::Anthropic);
        deepseek.thinking_budget = Some(8_000);
        assert_eq!(deepseek.thinking_budget_request(), None);
        let mut body = json!({});
        deepseek.apply_thinking(&mut body, ProviderKind::Anthropic);
        assert_eq!(body, json!({"output_config":{"effort":"low"}}));
    }
}
