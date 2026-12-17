//! Token Plan metadata comes from Baidu, not from another gateway's model names.
use crate::{config::ProviderKind, context_budget::Limits, provider::Provider};

pub const MODELS: &[&str] = &[
    "qianfan-code-latest", "deepseek-v4.1-flash", "deepseek-v4-pro",
    "deepseek-v4-pro-0813", "deepseek-v4-flash-0731", "glm-5.3",
    "glm-5.3-flash", "glm-5.2", "glm-5.1",
];

// Official model list and Token Plan model IDs, checked 2026-10-15:
// https://cloud.baidu.com/doc/qianfan/s/rmh4stp0j
// https://cloud.baidu.com/doc/qianfan/s/Dmrabu8b6
// Use decimal 1M conservatively. Explicit configuration/catalog limits win.
pub fn limits(provider: &Provider, model: &str) -> Option<Limits> {
    let url = reqwest::Url::parse(&provider.base_url).ok()?;
    if provider.kind != ProviderKind::QianfanTokenPlan
        || url.scheme() != "https"
        || url.host_str() != Some("qianfan.baidubce.com")
        || url.path().trim_end_matches('/') != "/v2/tokenplan/personal"
    {
        return None;
    }
    let (context_window, output) = match model {
        "deepseek-v4.1-flash" | "deepseek-v4-pro" | "deepseek-v4-pro-0813"
        | "deepseek-v4-flash-0731" => (1_000_000, 393_216),
        "glm-5.3" | "glm-5.3-flash" | "glm-5.2" => (1_000_000, 131_072),
        "glm-5.1" => (198_000, 131_072),
        // This alias follows the console selection; its capacity is unknown.
        _ => return None,
    };
    Some(Limits {
        context_window,
        max_output_tokens: Some(output),
        max_input_tokens: Some(context_window),
    })
}

// Qianfan's Chat contract uses thinking.type, not reasoning_effort="none".
// https://cloud.baidu.com/doc/qianfan-docs/s/Wm95lyynv
// GLM-5.3 cannot disable thinking. Do not infer the console alias's model.
pub fn can_disable_thinking(provider: &Provider) -> bool {
    provider.kind == ProviderKind::QianfanTokenPlan
        && matches!(provider.model.as_str(),
            "deepseek-v4.1-flash" | "deepseek-v4-pro" | "deepseek-v4-pro-0813"
            | "deepseek-v4-flash-0731" | "glm-5.2" | "glm-5.1")
}
