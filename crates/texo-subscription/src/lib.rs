//! Subscription automation confirmation policy, fixed in code without remote account checks.
use anyhow::{Result, bail};

pub const REASON: &str = "subscription_automation_risk_confirmation_required";
pub const MESSAGE: &str = "自动任务等待用户确认订阅账号风险。请在 Texo 设置中确认后继续。";
pub const AUTOMATION_ACCEPTED_IN_CODE: bool = true;

/// The Kimi Code subscription endpoint also accepts generic client protocols.
pub fn kimi_code_endpoint(base: Option<&str>) -> bool {
    base.and_then(|value| reqwest::Url::parse(value).ok())
        .is_some_and(|url| {
            url.host_str() == Some("api.kimi.com")
                && (url.path() == "/coding" || url.path().starts_with("/coding/"))
        })
}

pub fn configured_provider<'a>(provider: Option<&'a str>, base: Option<&str>) -> Option<&'a str> {
    if kimi_code_endpoint(base) {
        Some("kimi-code")
    } else {
        provider
    }
}

pub fn applies(agent: &str, provider: Option<&str>) -> bool {
    matches!(
        agent,
        "antigravity" | "agy" | "antigravity-app" | "kimi" | "kimi-app" | "kimi-tui"
    ) || provider == Some("kimi-code")
}

pub async fn require(_root: &std::path::Path, agent: &str, provider: Option<&str>) -> Result<()> {
    if !applies(agent, provider) || AUTOMATION_ACCEPTED_IN_CODE {
        return Ok(());
    }
    bail!(MESSAGE);
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::Path;

    #[test]
    fn subscription_endpoint_is_independent_of_the_model_name_or_api_protocol() {
        assert_eq!(
            configured_provider(Some("anthropic"), Some("https://api.kimi.com/coding/v1")),
            Some("kimi-code")
        );
        assert_eq!(
            configured_provider(Some("openai"), Some("https://api.moonshot.ai/v1")),
            Some("openai")
        );
        assert!(!kimi_code_endpoint(Some(
            "https://api.kimi.com.example/coding/v1"
        )));
    }

    #[tokio::test]
    async fn subscription_decision_is_fixed_in_code_without_remote_requests() {
        let dir = tempfile::tempdir().unwrap();
        let missing = Path::new("/nonexistent-texo-root");
        for (agent, provider) in [
            ("codex", None),
            ("antigravity", None),
            ("agy", None),
            ("antigravity-app", None),
            ("kimi", None),
            ("kimi-app", None),
            ("kimi-tui", None),
            ("texo-agent", Some("kimi-code")),
        ] {
            require(dir.path(), agent, provider).await.unwrap();
            require(missing, agent, provider).await.unwrap();
        }
    }
}
