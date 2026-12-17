use crate::{
    config::ProviderKind,
    protocol::{Call, Message},
};
use anyhow::{Context, Result, bail};
use serde_json::{Value, json};
use std::{collections::BTreeMap, time::Duration};

mod go_pool;

tokio::task_local! { static REQUEST_ATTEMPT: usize; static REQUEST_GROUP: String; }

// SSE repeats an envelope for every token. The zdnyvs sample used ~4 MiB on
// the wire for only ~154k reasoning characters. Keep a finite wire budget,
// shared with Responses, independently of each protocol's JSON body limit.
pub(crate) const MAX_STREAM_BYTES: usize = 16 * 1024 * 1024;

#[derive(Debug)]
pub(crate) struct RequestFailure {
    message: String,
    rotate: bool,
    retryable: bool,
    headers_timeout: bool,
    network: bool,
    status: Option<u16>,
    context_overflow: bool,
    image_unsupported: bool,
}
impl std::fmt::Display for RequestFailure {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.message)
    }
}
impl std::error::Error for RequestFailure {}
impl RequestFailure {
    /// Whether the transport itself considers this failure transient. A stage
    /// retry must not spend attempts on authentication, quota or protocol errors.
    pub(crate) fn is_retryable(&self) -> bool {
        self.retryable
    }
    /// A throttled endpoint explicitly asks the caller to come back later, which
    /// is worth another draw inside the stage's own window; a dead endpoint is not.
    pub(crate) fn is_throttled(&self) -> bool {
        self.status == Some(429)
    }
    pub(crate) fn is_context_overflow(&self) -> bool {
        self.context_overflow
    }
}

/// HTTP 429 also covers exhausted credits and hard usage limits. These require
/// an account/configuration change, not another generation or review attempt.
/// Inspect structured fields only: diagnostic prose must not classify a quota.
fn terminal_quota(error: &Value) -> bool {
    ["code", "type"].iter().any(|key| matches!(error[*key].as_str(),
        Some("insufficient_quota" | "credit_balance_exhausted"
            | "organization_spend_limit_exceeded" | "project_spend_limit_exceeded"
            | "organization_usage_limit_exceeded")))
}

fn retryable_http(status: u16, body: &[u8]) -> bool {
    matches!(status, 429 | 500 | 502 | 503 | 504 | 529)
        && !serde_json::from_slice::<Value>(body).ok()
            .is_some_and(|value| terminal_quota(value.get("error").unwrap_or(&value)))
}

fn context_overflow_message(message: &str) -> bool {
    let message = message.to_ascii_lowercase();
    [
        "context_length_exceeded", "maximum context length", "context window exceeded",
        "prompt is too long", "input is too long", "input too long",
    ].iter().any(|needle| message.contains(needle))
}

fn context_overflow_response(status: u16, body: &[u8]) -> bool {
    status == 413 || status == 400 && serde_json::from_slice::<Value>(body).ok().is_some_and(|v| {
        let error = v.get("error").unwrap_or(&v);
        error.as_str().is_some_and(context_overflow_message)
            || ["code", "type", "message"].iter().any(|key| {
                error[*key].as_str().is_some_and(context_overflow_message)
            })
    })
}

fn is_permission_denied(error: &(dyn std::error::Error + 'static)) -> bool {
    let mut current = Some(error);
    while let Some(err) = current {
        if let Some(io) = err.downcast_ref::<std::io::Error>()
            && io.kind() == std::io::ErrorKind::PermissionDenied
        {
            return true;
        }
        current = err.source();
    }
    false
}

fn send_transport(error: reqwest::Error) -> anyhow::Error {
    // Local OS/sandbox permission denials (e.g. EPERM/EACCES on connect) are
    // policy failures rather than transient outages; retrying or polling in
    // network recovery will never succeed.
    let permission_denied = is_permission_denied(&error);
    let network = !permission_denied && (error.is_connect() || error.is_timeout());
    // send() can fail on an established connection (EOF/reset/protocol error),
    // which reqwest classifies as Request rather than Connect. Give these send
    // failures the existing finite retry budget. Only connect/timeouts enter
    // network recovery; an unknown request error must not wait indefinitely.
    // Builder errors and HTTP status errors are not send transport failures.
    let retryable = !permission_denied && (network || error.is_request() || error.is_body());
    let detail = format!("{:#}", anyhow::Error::new(error.without_url()));
    RequestFailure {
        message: format!(
            "Model request failed: {}",
            detail.chars().take(1000).collect::<String>()
        ),
        retryable,
        headers_timeout: false,
        network,
        rotate: false,
        status: None,
        context_overflow: false,
        image_unsupported: false,
    }
    .into()
}

/// Only explicit transient errors are retryable; unknown/auth/quota/validation errors fail closed.
pub(crate) fn stream_error(protocol: &str, error: &Value) -> anyhow::Error {
    let code = error["code"]
        .as_str()
        .or_else(|| error["type"].as_str())
        .unwrap_or("unknown");
    let retryable = !terminal_quota(error) && matches!(
        code,
        "server_error"
            | "internal_server_error"
            | "overloaded_error"
            | "rate_limit_error"
            | "rate_limit_exceeded"
    );
    let detail = error["message"]
        .as_str()
        .unwrap_or("No upstream error message");
    let limited = go_pool::limited(error);
    // Upstream messages and unrecognized codes can echo the API key.
    RequestFailure {
        message: format!("{protocol} stream error ({})", if limited {
            "rate limit or quota exhausted"
        } else if retryable { "temporary upstream failure" } else { "request rejected" }),
        retryable,
        headers_timeout: false,
        network: false,
        rotate: limited,
        status: None,
        context_overflow: context_overflow_message(code) || context_overflow_message(detail),
        image_unsupported: false,
    }
    .into()
}

pub(crate) fn stream_transport(error: reqwest::Error) -> anyhow::Error {
    // Called only for Response::chunk(), before SSE/JSON parsing. reqwest 0.12
    // wraps HTTP body framing errors (including a premature EOF) as Decode,
    // not Body. Do not apply this classification to response.json() errors.
    let retryable = !is_permission_denied(&error)
        && (error.is_timeout() || error.is_body() || error.is_connect() || error.is_decode());
    let detail = format!("{:#}", anyhow::Error::new(error.without_url()));
    RequestFailure {
        message: format!(
            "Model stream was interrupted: {}",
            detail.chars().take(1000).collect::<String>()
        ),
        retryable,
        headers_timeout: false,
        network: retryable,
        rotate: false,
        status: None,
        context_overflow: false,
        image_unsupported: false,
    }
    .into()
}

pub(crate) fn timeout_error(message: String, headers_timeout: bool) -> anyhow::Error {
    RequestFailure {
        message,
        retryable: true,
        headers_timeout,
        network: true,
        rotate: false,
        status: None,
        context_overflow: false,
        image_unsupported: false,
    }
    .into()
}

#[derive(Debug)]
pub(crate) struct HostInterrupted;
impl std::fmt::Display for HostInterrupted {
    fn fmt(&self,f:&mut std::fmt::Formatter<'_>)->std::fmt::Result { f.write_str("Execution host suspended/resumed during model request; partial tools were not executed") }
}
impl std::error::Error for HostInterrupted {}

#[derive(Clone)]
pub struct Provider {
    pub account: Option<crate::config::GoAccount>,
    pool: Option<std::sync::Arc<go_pool::Pool>>,
    pub(crate) client: reqwest::Client,
    client_epoch: std::sync::Arc<std::sync::Mutex<(u64,reqwest::Client)>>,
    pub(crate) internal_output: bool,
    pub(crate) timeouts: crate::transport::Timeouts,
    pub(crate) generation_budget: Option<Duration>,
    pub(crate) network_recovery: crate::network::Recovery,
    pub(crate) key: String,
    pub base_url: String,
    pub model: String,
    pub kind: ProviderKind,
    pub key_command: Option<String>,
    pub bearer_auth: bool,
    pub session_id: String,
    pub model_protocols: BTreeMap<String, ProviderKind>,
    pub protocol_catalog: BTreeMap<String, Option<ProviderKind>>,
    pub image_catalog: BTreeMap<String, bool>,
    pub image_rejections: std::sync::Arc<std::sync::Mutex<Vec<crate::image_support::Rejection>>>,
    pub catalog: Vec<String>,
    pub catalog_loading: bool,
    pub catalog_message: String,
    /// Public menu metadata for configured OpenCode channels; never credentials.
    pub panel_models: Vec<Value>,
    pub panel_channels: Vec<Value>,
    pub review_provider: Option<Box<Provider>>,
    pub trace: Option<crate::trace::Trace>,
    pub permission_review: crate::config::PermissionReview,
    pub review_automatic: bool,
    /// Original endpoint override, kept separate from its resolved global default.
    pub review_override: Option<crate::config::PermissionReview>,
    pub max_output_tokens: Option<u32>,
    pub temperature: Option<f64>,
    pub reasoning_effort: Option<String>,
    /// Claude Code's `MAX_THINKING_TOKENS`, read once at startup.
    pub thinking_budget: Option<u64>,
    pub effort_catalog: BTreeMap<String, crate::reasoning::Profile>,
    pub context_catalog: BTreeMap<String, crate::context_budget::Limits>,
    pub context_overrides: BTreeMap<String, crate::context_budget::Limits>,
    pub selection_override: bool,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn chat_usage_retains_reported_reasoning_without_inventing_unknown_counters() {
        let reported = usage(&json!({"prompt_tokens":29,"completion_tokens":71,
            "completion_tokens_details":{"reasoning_tokens":71}})).unwrap();
        assert_eq!(reported["reasoning_tokens"],71);
        assert_eq!(reported["output_tokens"],71);
        assert!(reported["cached_input_tokens"].is_null());
        assert!(usage(&json!({"completion_tokens":71})).unwrap()["reasoning_tokens"].is_null());
        assert!(usage(&Value::Null).is_none());
    }

    #[test]
    fn rejected_responses_keep_known_usage_through_error_context() {
        let usage = json!({"input_tokens":37,"output_tokens":13,"cached_input_tokens":5});
        for error in [anyhow::Error::new(OutputLimit { usage:Some(usage.clone()) }),
            anyhow::Error::new(InvalidToolArguments { usage:Some(usage.clone()), location:None })] {
            let error = error.context("auxiliary request failed");
            assert_eq!(failed_usage(&error), Some(&usage));
        }
        assert!(failed_usage(&OutputLimit { usage:None }.into()).is_none());
        assert!(failed_usage(&anyhow::anyhow!("transport interrupted without usage")).is_none());
    }

    #[test]
    fn explicit_quota_is_terminal_but_throttling_and_overload_still_retry() {
        for code in ["insufficient_quota", "credit_balance_exhausted",
            "organization_spend_limit_exceeded", "project_spend_limit_exceeded",
            "organization_usage_limit_exceeded"] {
            for field in ["code", "type"] {
                let mut error = json!({});
                error[field] = code.into();
                assert!(!retryable_http(429, &serde_json::to_vec(&json!({"error":error})).unwrap()));
                assert!(!stream_error("chat", &error).downcast_ref::<RequestFailure>().unwrap().is_retryable());
            }
        }
        for (status, body) in [(429, br#"{"error":{"code":"rate_limit_exceeded"}}"#.as_slice()),
            (429, br#"{"error":{"type":"server_error","message":"overloaded"}}"#),
            (429, b"unknown"), (503, br#"{"error":{"code":"server_is_overloaded"}}"#)] {
            assert!(retryable_http(status, body));
        }
        assert!(!retryable_http(401, b"unknown"));
        assert!(!retryable_http(400, b"unknown"));
        // Mentioning quota in arbitrary prose is not a billing verdict.
        assert!(retryable_http(429, br#"{"error":{"message":"quota or rate limit"}}"#));
    }

    #[test]
    fn context_overflow_does_not_misclassify_auth_quota_or_schema_errors() {
        let body = br#"{"error":{"code":"context_length_exceeded","message":"Maximum context length exceeded"}}"#;
        assert!(context_overflow_response(400, body));
        assert!(context_overflow_response(413, b"request too large"));
        assert!(!context_overflow_response(401, body));
        assert!(!context_overflow_response(429, body));
        assert!(!context_overflow_response(400, br#"{"error":{"message":"Invalid tool schema"}}"#));
        let failure = stream_error("Responses", &json!({"code":"context_length_exceeded"}));
        assert!(failure.downcast_ref::<RequestFailure>().unwrap().is_context_overflow());
    }

    #[test]
    fn sse_handles_utf8_and_crlf_split_at_every_byte() {
        let mut parser = Sse::default();
        let mut events = vec![];
        for byte in ": heartbeat\r\ndata: {\"text\":\"你好\"}\r\n\r\ndata: [DONE]\n\n".as_bytes()
        {
            events.extend(parser.feed(&[*byte]).unwrap());
        }
        assert_eq!(events, vec!["{\"text\":\"你好\"}", "[DONE]"]);
    }

    fn review_provider(kind: ProviderKind, base: &str, model: &str) -> Provider {
        let mut provider = Provider::new("test-key".into(), base.into(), model.into()).unwrap();
        provider.kind = kind;
        provider
    }

    #[test]
    fn go_plan_review_default_prefers_deepseek_then_haiku_then_current() {
        let go = "https://opencode.ai/zen/go/v1";
        let current = review_provider(ProviderKind::OpencodeGo, go, "glm-5.3");
        assert_eq!(current.default_review_model(), "deepseek-v4.1-flash");
        assert_eq!(
            current.first_known_model(&["no-such-model", "claude-haiku-5-5"]),
            "claude-haiku-5-5"
        );
        assert_eq!(current.first_known_model(&["no-such-model"]), "glm-5.3");
        // Explicit configuration is respected: configure_reviewer only fills in when unset.
        let mut configured = review_provider(ProviderKind::OpencodeGo, go, "glm-5.3");
        configured
            .configure_reviewer(crate::config::PermissionReview {
                model: Some("kimi-k2.6".into()),
                ..Default::default()
            })
            .unwrap();
        assert_eq!(
            configured.permission_review.model.as_deref(),
            Some("kimi-k2.6")
        );
        let mut defaulted = review_provider(ProviderKind::OpencodeGo, go, "glm-5.3");
        defaulted
            .configure_reviewer(crate::config::PermissionReview::default())
            .unwrap();
        assert_eq!(
            defaulted.permission_review.model.as_deref(),
            Some("deepseek-v4.1-flash")
        );
    }

    #[test]
    fn non_go_review_default_stays_on_current_model() {
        let provider = review_provider(ProviderKind::Openai, "https://api.example.com/v1", "gpt-x");
        assert_eq!(provider.default_review_model(), "gpt-x");
    }

    #[tokio::test]
    async fn invalid_request_builder_is_not_retried_and_omits_url() {
        let error = reqwest::Client::new()
            .post("http://127.0.0.1:1/private?token=secret")
            .header("x-test", "invalid\nheader")
            .send()
            .await
            .unwrap_err();
        assert!(error.is_builder());
        let error = send_transport(error);
        let failure = error.downcast_ref::<RequestFailure>().unwrap();
        assert!(!failure.retryable && !failure.network);
        assert!(!failure.message.contains("127.0.0.1"));
        assert!(!failure.message.contains("secret"));
    }

    #[test]
    fn permission_denied_is_detected_through_error_chains() {
        #[derive(Debug)]
        struct Wrapped(anyhow::Error);
        impl std::fmt::Display for Wrapped {
            fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                write!(f, "connect failed")
            }
        }
        impl std::error::Error for Wrapped {
            fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
                Some(self.0.as_ref())
            }
        }
        let denied = Wrapped(anyhow::Error::new(std::io::Error::from(
            std::io::ErrorKind::PermissionDenied,
        )));
        assert!(is_permission_denied(&denied));
        let refused = Wrapped(anyhow::Error::new(std::io::Error::from(
            std::io::ErrorKind::ConnectionRefused,
        )));
        assert!(!is_permission_denied(&refused));
    }
}
impl Provider {
    pub fn new(key: String, base_url: String, model: String) -> Result<Self> {
        if key.trim().is_empty() || model.trim().is_empty() {
            bail!("API key and model must be configured");
        }
        let url = reqwest::Url::parse(&base_url)?;
        if !matches!(url.scheme(), "https" | "http")
            || url.host_str().is_none()
            || !url.username().is_empty()
            || url.password().is_some()
            || url.query().is_some()
            || url.fragment().is_some()
        {
            bail!("Invalid API base URL");
        }
        let client = reqwest::Client::builder()
            .user_agent(concat!("texo-agent/", env!("CARGO_PKG_VERSION")))
            // A client-wide deadline also kills an actively streaming body. Apply
            // phase-specific deadlines in send() and ModelResponse instead.
            .connect_timeout(std::time::Duration::from_secs(30))
            .redirect(reqwest::redirect::Policy::none())
            .build()?;
        Ok(Self {
            client_epoch: std::sync::Arc::new(std::sync::Mutex::new((
                crate::host_power::epoch(),
                client.clone(),
            ))),
            account: None,
            pool: None,
            internal_output: false,
            client,
            timeouts: crate::transport::Timeouts::from_env(&url)?,
            generation_budget: crate::generation::budget()?,
            network_recovery: crate::network::Recovery::default(),
            key,
            base_url: base_url.trim_end_matches('/').into(),
            permission_review: crate::config::PermissionReview {
                model: Some(model.clone()),
                ..Default::default()
            },
            review_automatic: false,
            review_override: None,
            max_output_tokens: None,
            temperature: None,
            reasoning_effort: None,
            thinking_budget: crate::reasoning::max_thinking_tokens_from_env()?,
            effort_catalog: BTreeMap::new(),
            context_catalog: BTreeMap::new(),
            context_overrides: BTreeMap::new(),
            selection_override: false,
            model,
            kind: ProviderKind::Openai,
            key_command: None,
            bearer_auth: false,
            session_id: crate::protocol::id("session"),
            model_protocols: BTreeMap::new(),
            protocol_catalog: BTreeMap::new(),
            image_catalog: BTreeMap::new(),
            image_rejections: Default::default(),
            catalog: vec![],
            catalog_loading: false,
            catalog_message: String::new(),
            panel_models: vec![],
            panel_channels: vec![],
            review_provider: None,
            trace: None,
        })
    }
    pub fn configure_reviewer(
        &mut self,
        mut settings: crate::config::PermissionReview,
    ) -> Result<()> {
        settings.validate()?;
        self.review_override = None;
        self.review_automatic = settings.model.is_none();
        if settings.model.is_none() {
            settings.model = Some(self.default_review_model());
        }
        if let Some(reviewer) = &self.review_provider { reviewer.effective_kind()?; }
        else {
            let mut reviewer = self.clone();
            reviewer.model = settings.model.clone().unwrap();
            reviewer.effective_kind()?;
        }
        self.permission_review = settings;
        Ok(())
    }
    pub fn review_settings(&self) -> crate::config::PermissionReview {
        if let Some(settings) = &self.review_override { return settings.clone(); }
        let mut settings = self.permission_review.clone();
        if self.review_automatic { settings.model = None; }
        settings
    }
    pub fn apply_request_options(&self, body: &mut Value, token_field: &str) {
        if let Some(tokens) = self.max_output_tokens {
            body[token_field] = tokens.into();
        }
        if let Some(temperature) = self.temperature {
            body["temperature"] = temperature.into();
        }
    }
    pub fn validate_output_limit(&self) -> Result<()> {
        if let Some(tokens) = self.max_output_tokens {
            if tokens == 0 || self.context_limits().is_some_and(|limits|
                u64::from(tokens) > limits.max_output_tokens.unwrap_or(limits.context_window)) {
                bail!("Configured max_output_tokens exceeds the model's declared output capacity or is zero");
            }
        }
        Ok(())
    }
    pub async fn credential(&self) -> Result<String> {
        if self.account.as_ref().is_some_and(|a| !a.enabled) { bail!("所选 Go 套餐已停用"); }
        match &self.key_command {
            Some(command) => crate::sandbox::credential(command).await,
            None => Ok(self.key.clone()),
        }
    }
    pub async fn respond(
        &self,
        messages: &[Message],
        definitions: &[Value],
        delta: impl FnMut(&str) -> Result<()>,
    ) -> Result<Response> {
        self.respond_with_retries(messages, definitions, delta, true).await
    }
    /// Background maintenance owns a durable retry budget across processes.
    /// Keep client/host refresh and generation guards, but expose every attempt
    /// to that scheduler instead of silently resending within one stage.
    pub(crate) async fn respond_unretried(
        &self,
        messages: &[Message],
        definitions: &[Value],
        delta: impl FnMut(&str) -> Result<()>,
    ) -> Result<Response> {
        self.respond_with_retries(messages, definitions, delta, false).await
    }
    async fn respond_with_retries(
        &self,
        messages: &[Message],
        definitions: &[Value],
        mut delta: impl FnMut(&str) -> Result<()>,
        retries: bool,
    ) -> Result<Response> {
        // Auxiliary model calls (e.g. naming, permission reviews and background
        // maintenance) are authored by Texo. The primary interactive turn is separate.
        let interactive_compaction = crate::trace::PURPOSE.try_with(|purpose| *purpose == "compaction").unwrap_or(false);
        if crate::jobs::is_worker() || (self.internal_output && !interactive_compaction) {
            crate::require_automated_subscription(self.kind, Some(&self.base_url)).await?;
        }
        // Also validate after a live model selection or catalog refresh. An
        // unsupported explicit ceiling is not silently clamped or retried.
        self.validate_output_limit()?;
        let group = crate::protocol::id("generation");
        let mut first_byte_retried = false;
        let mut attempt = 0;
        let mut transient_failures = 0;
        let mut spent = Duration::ZERO;
        let mut recovered_repetition = false;
        let mut recovery_effort: Option<String> = None;
        let mut image_recovered = false;
        let has_images = messages.iter().any(|m| !m.images.is_empty());
        let mut host=crate::host_power::subscribe();
        loop {
            while host.borrow().sleeping {
                crate::progress::phase("sleeping")?;
                host.changed().await.context("Host power monitor closed")?;
            }
            if let Some(limit) = self.generation_budget.filter(|limit| spent >= *limit) {
                if let Some(trace) = &self.trace {
                    trace.record("model_generation_budget_exhausted", json!({"generation_id":group,"elapsed_ms":spent.as_millis(),"budget_ms":limit.as_millis()}))?;
                }
                bail!(
                    "Model cumulative generation deadline exceeded ({} ms across attempts); progress saved, no partial tools executed",
                    limit.as_millis()
                );
            }
            crate::progress::attempt(attempt + 1)?;
            let mut visible = false;
            let mut attempt_provider = self.clone();
            {
                let mut cached=self.client_epoch.lock().unwrap();
                let epoch=host.borrow().epoch;
                if cached.0!=epoch {
                    cached.1 = reqwest::Client::builder()
                        .user_agent(concat!("texo-agent/", env!("CARGO_PKG_VERSION")))
                        .connect_timeout(std::time::Duration::from_secs(30))
                        .redirect(reqwest::redirect::Policy::none()).build()?;
                    cached.0=epoch;
                }
                attempt_provider.client=cached.1.clone();
            }
            if let Some(effort) = &recovery_effort {
                attempt_provider.reasoning_effort = Some(effort.clone());
            }
            if first_byte_retried {
                attempt_provider.timeouts.first_byte = None;
            }
            let started = std::time::Instant::now();
            let request = REQUEST_GROUP.scope(
                group.clone(),
                REQUEST_ATTEMPT.scope(
                    attempt,
                    crate::generation::watch(attempt_provider.respond_once(
                        messages,
                        definitions,
                        |text| {
                            visible |= !text.is_empty();
                            if !text.is_empty() {
                                crate::progress::phase("responding")?;
                            }
                            delta(text)
                        },
                    )),
                ),
            );
            let response = tokio::select! {
                biased;
                _=host.changed()=>Err(anyhow::Error::new(HostInterrupted)),
                response=async { if let Some(budget) = self.generation_budget {
                match tokio::time::timeout(budget.saturating_sub(spent), request).await {
                    Ok(result) => result,
                    Err(_) => {
                        if let Some(trace) = &self.trace {
                            trace.record("model_generation_budget_exhausted", json!({"generation_id":group,"elapsed_ms":(spent+started.elapsed()).as_millis(),"budget_ms":budget.as_millis()}))?;
                        }
                        Err(anyhow::anyhow!(
                            "Model cumulative generation deadline exceeded ({} ms across attempts); progress saved, no partial tools executed",
                            budget.as_millis()
                        ))
                    }
                }
            } else {
                request.await
            }}=>response,
            };
            spent += started.elapsed();
            if !retries { return response; }
            if response.as_ref().is_err_and(|e|e.is::<HostInterrupted>()) {
                if visible && !self.internal_output { return response; }
                // Only a model request is retried. The runtime has not executed
                // any proposed tools from an incomplete response.
                if let Some(trace)=&self.trace { trace.record("model_host_reconnect",json!({"generation_id":group,"attempt":attempt+1,"partial_tools_executed":false}))?; }
                crate::progress::event("notice",&json!({"reason":"model_host_reconnect","message":"宿主重连 · 恢复模型请求"}))?;
                attempt+=1; crate::progress::retry(attempt+1,0)?;
                continue;
            }
            match response {
                Ok(response) => return Ok(response),
                Err(error) => {
                    if !visible && !image_recovered && has_images && self.image_support() != Some(false)
                        && error.downcast_ref::<RequestFailure>().is_some_and(|e| e.image_unsupported)
                    {
                        image_recovered = true;
                        let rejection = self.reject_image_input();
                        crate::progress::image_rejected(&rejection)?;
                        if let Some(trace) = &self.trace {
                            trace.record("model_image_recovery", json!({"generation_id":group,"attempt":attempt+1,"next_attempt":attempt+2,"route":rejection,"images_preserved":true}))?;
                        }
                        crate::progress::retry(attempt + 2, 0)?;
                        attempt += 1;
                        continue;
                    }
                    let degenerate = error.is::<crate::generation::DegenerateOutput>();
                    let retryable = if degenerate {
                        !recovered_repetition
                    } else {
                        error
                            .downcast_ref::<RequestFailure>()
                            .is_some_and(|e| e.retryable)
                    };
                    let headers_timeout = error
                        .downcast_ref::<RequestFailure>()
                        .is_some_and(|e| e.headers_timeout);
                    let network = error
                        .downcast_ref::<RequestFailure>()
                        .is_some_and(|e| e.network);
                    // Do not spend model attempts while the endpoint cannot be
                    // reached. This gate runs only for transport failures, never
                    // authentication, quota, protocol, tool or permission errors.
                    let wait_network = retryable
                        && !visible
                        && network
                        && !self.network_recovery.reachable(self).await;
                    let retry = retryable
                        && self.generation_budget.is_none_or(|limit| spent < limit)
                        && !visible
                        && (wait_network
                            || (transient_failures < 2
                                && !(headers_timeout && first_byte_retried)));
                    if let Some(trace) = &self.trace {
                        trace.record("model_generation_error", json!({"generation_id":group,"attempt":attempt+1,"message":error.to_string(),"retryable":retryable,"visible_output":visible,"will_retry":retry,"waiting_network":wait_network,"usage":failed_usage(&error)}))?;
                    }
                    if !retry {
                        return Err(error);
                    }
                    if degenerate {
                        recovered_repetition = true;
                        // Respect an explicit user effort/budget. Only adjust the
                        // provider default for this single recovery request.
                        if self.reasoning_effort.is_none() && self.thinking_budget.is_none() {
                            let profile = self.effort_profile();
                            if let Some(rank) = profile
                                .default
                                .as_deref()
                                .and_then(crate::reasoning::budget_tokens)
                            {
                                recovery_effort = profile
                                    .levels
                                    .iter()
                                    .filter_map(|level| {
                                        crate::reasoning::budget_tokens(level)
                                            .filter(|n| *n < rank)
                                            .map(|n| (n, level.clone()))
                                    })
                                    .max_by_key(|(n, _)| *n)
                                    .map(|(_, level)| level);
                            }
                        }
                        if let Some(trace) = &self.trace {
                            trace.record("model_repetition_recovery", json!({"attempt":attempt+1,"elapsed_ms":spent.as_millis(),"recovery_effort":recovery_effort}))?;
                        }
                    }
                    if headers_timeout && self.timeouts.first_byte.is_some() {
                        // A first-byte timeout gets at most one resend with the full API window.
                        first_byte_retried = true;
                    }
                    let delay = if wait_network {
                        self.network_recovery
                            .wait(self, &group, attempt + 1)
                            .await?;
                        transient_failures = 0;
                        0
                    } else {
                        let delay = 500 << transient_failures;
                        transient_failures += 1;
                        delay
                    };
                    let delay = self
                        .generation_budget
                        .map(|limit| {
                            limit.saturating_sub(spent).as_millis().min(delay as u128) as u64
                        })
                        .unwrap_or(delay);
                    if let Some(trace) = &self.trace {
                        trace.record("model_retry", json!({"generation_id":group,"attempt":attempt+1,"next_attempt":attempt+2,"delay_ms":delay,"reason":error.to_string()}))?;
                    }
                    crate::progress::retry(attempt + 2, delay)?;
                    let backoff = std::time::Instant::now();
                    tokio::time::sleep(Duration::from_millis(delay)).await;
                    spent += backoff.elapsed();
                    attempt += 1;
                }
            }
        }
    }
    async fn respond_account(
        &self,
        messages: &[Message],
        definitions: &[Value],
        mut delta: impl FnMut(&str) -> Result<()>,
    ) -> Result<Response> {
        let image_history = self.model_history(messages);
        let messages = image_history.as_ref();
        if self.effective_kind()? == ProviderKind::OpenaiResponses {
            return crate::responses::respond(self, messages, definitions, delta).await;
        }
        if self.effective_kind()? == ProviderKind::Anthropic {
            return crate::anthropic::respond(self, messages, definitions, delta).await;
        }
        // DeepSeek's thinking Chat Completions contract requires the field on
        // every assistant message when tools are enabled, even for an empty
        // reasoning response. Preserve stored reasoning; never invent content.
        // Other Chat Completions providers retain their existing wire shape.
        let require_reasoning = !definitions.is_empty() && self.requires_chat_reasoning_replay();
        let messages = messages.iter().map(|message| {
            let mut value = json!({"role":message.role,"content":message.text});
            if !message.images.is_empty() || !message.documents.is_empty() {
                let mut content = vec![json!({"type":"text","text":message.text})];
                content.extend(message.images.iter().map(|a| json!({"type":"image_url","image_url":{"url":format!("data:{};base64,{}",a.mime,a.base64)}})));
                content.extend(message.documents.iter().map(|a| json!({"type":"file","file":{"filename":a.name,"file_data":format!("data:{};base64,{}",a.mime,a.base64)}})));
                value["content"] = content.into();
            }
            if let Some(reasoning) = &message.reasoning_content { value["reasoning_content"] = reasoning.clone().into(); }
            else if require_reasoning && message.role == "assistant" { value["reasoning_content"] = "".into(); }
            if let Some(id) = &message.call_id { value["tool_call_id"] = id.as_str().into(); }
            if !message.calls.is_empty() {
                value["tool_calls"] = message.calls.iter().map(|call| json!({"id":call.id,"type":"function","function":{"name":call.name,"arguments":call.arguments.to_string()}})).collect();
            }
            value
        }).collect::<Vec<_>>();
        let mut body = json!({"model":self.model_id(),"messages":messages,"stream":true,"stream_options":{"include_usage":true}});
        if !definitions.is_empty() {
            body["tools"] = definitions.into();
        }
        self.apply_request_options(&mut body, "max_tokens");
        self.apply_thinking(&mut body, ProviderKind::Openai);
        let (mut response, mut exchange) = self.send("chat/completions", &body, false).await?;
        let is_sse = response
            .headers()
            .get(reqwest::header::CONTENT_TYPE)
            .and_then(|v| v.to_str().ok())
            .is_some_and(|v| v.contains("text/event-stream"));
        let mut parser = Completion::default();
        if !is_sse {
            let mut raw = Vec::new();
            while let Some(bytes) = response.chunk().await? {
                if let Some(log) = &mut exchange {
                    log.chunk(&bytes)?;
                }
                raw.extend_from_slice(&bytes);
                if raw.len() > 4 * 1024 * 1024 {
                    bail!("Model response too large");
                }
            }
            let value: Value = serde_json::from_slice(&raw)?;
            if value["error"].is_object() { return Err(stream_error("Chat Completions", &value["error"])); }
            if let Some(log) = &exchange { log.usage(&value)?; }
            parser.usage = usage(&value["usage"]);
            let choice = value["choices"]
                .get(0)
                .context("Missing completion choice")?;
            let message = &choice["message"];
            parser.reasoning = message["reasoning_content"].as_str().unwrap_or("").into();
            parser.reasoning_seen = message["reasoning_content"].is_string();
            crate::progress::reasoning("chat", &parser.reasoning)?;
            parser.text = message["content"].as_str().unwrap_or("").into();
            if !parser.text.is_empty() {
                delta(&parser.text)?;
            }
            parser.finish = choice["finish_reason"].as_str().map(str::to_owned);
            if let Some(calls) = message["tool_calls"].as_array() {
                for (index, call) in calls.iter().enumerate() {
                    parser.calls.insert(index as u64, call.clone());
                }
            }
        } else {
            let mut sse = Sse::default();
            let mut total = 0;
            let mut done = false;
            while let Some(bytes) = response.chunk().await? {
                if let Some(log) = &mut exchange {
                    log.chunk(&bytes)?;
                }
                total += bytes.len();
                if total > MAX_STREAM_BYTES {
                    bail!("Model stream exceeds 16 MiB wire limit");
                }
                for data in sse.feed(&bytes)? {
                    if data == "[DONE]" {
                        done = true;
                        break;
                    }
                    let value = serde_json::from_str(&data)?;
                    if let Some(log) = &exchange { log.usage(&value)?; }
                    parser.chunk(value, &mut delta)?;
                    response.event_received();
                }
                if done {
                    break;
                }
            }
            if !done {
                // HTTP can end cleanly while the model's SSE response is incomplete.
                // Retry within the shared budget, discarding this parser's draft
                // tools. respond() still prevents replay after visible text. A
                // clean EOF does not imply an outage requiring network polling.
                return Err(RequestFailure {
                    message: "Model stream ended before [DONE]; no tools were executed".into(),
                    retryable: true,
                    headers_timeout: false,
                    network: false,
                    rotate: false,
                    status: None,
                    context_overflow: false,
                    image_unsupported: false,
                }
                .into());
            }
        }
        let result = parser.finish()?;
        if let Some(log) = &mut exchange {
            log.finish("completed")?;
        }
        Ok(result)
    }
}

pub struct Response {
    pub message: Message,
    pub usage: Option<Value>,
}

/// A provider-confirmed output limit, never a usable partial response. The
/// foreground loop may ask for a smaller step; auxiliary requests still fail.
#[derive(Debug)]
pub struct OutputLimit {
    pub usage: Option<Value>,
}
impl std::fmt::Display for OutputLimit {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("Model output limit reached; incomplete response discarded, no tools executed")
    }
}
impl std::error::Error for OutputLimit {}

/// A complete provider response proposed unusable tool input. Nothing from the
/// batch may execute; a foreground recovery must request fresh arguments rather
/// than repairing, concatenating or replaying this payload.
#[derive(Debug)]
pub struct InvalidToolArguments {
    pub usage: Option<Value>,
    location: Option<(usize, usize)>,
}
impl std::fmt::Display for InvalidToolArguments {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("Invalid tool arguments; response batch discarded, no tools executed")?;
        if let Some((line, column)) = self.location {
            write!(f, " (JSON line {line}, column {column})")?;
        } else {
            f.write_str(" (expected a JSON object)")?;
        }
        Ok(())
    }
}
impl std::error::Error for InvalidToolArguments {}

/// Provider-reported consumption survives rejection of an unusable response.
/// Unknown consumption remains unknown; never infer tokens from partial text.
pub fn failed_usage(error: &anyhow::Error) -> Option<&Value> {
    if let Some(limit) = error.downcast_ref::<OutputLimit>() {
        limit.usage.as_ref()
    } else {
        error.downcast_ref::<InvalidToolArguments>().and_then(|invalid| invalid.usage.as_ref())
    }
}

pub(crate) fn tool_arguments(raw: &str, usage: Option<Value>) -> Result<Value> {
    let value = serde_json::from_str(raw).map_err(|error| InvalidToolArguments {
        usage: usage.clone(),
        location: Some((error.line(), error.column())),
    })?;
    tool_argument_object(value, usage)
}
pub(crate) fn tool_argument_object(value: Value, usage: Option<Value>) -> Result<Value> {
    if !value.is_object() {
        return Err(InvalidToolArguments { usage, location: None }.into());
    }
    Ok(value)
}
fn usage(value: &Value) -> Option<Value> {
    if !value.is_object() {
        return None;
    }
    Some(
        json!({"input_tokens":value["prompt_tokens"],"output_tokens":value["completion_tokens"],"cached_input_tokens":value["prompt_tokens_details"]["cached_tokens"],"reasoning_tokens":value["completion_tokens_details"]["reasoning_tokens"]}),
    )
}

#[derive(Default)]
struct Completion {
    text: String,
    reasoning: String,
    reasoning_seen: bool,
    calls: BTreeMap<u64, Value>,
    finish: Option<String>,
    usage: Option<Value>,
}
impl Completion {
    fn chunk(&mut self, chunk: Value, delta: &mut impl FnMut(&str) -> Result<()>) -> Result<()> {
        if let Some(usage) = usage(&chunk["usage"]) {
            self.usage = Some(usage);
        }
        if chunk.get("error").is_some() {
            return Err(stream_error("Chat Completions", &chunk["error"]));
        }
        let Some(choice) = chunk["choices"]
            .as_array()
            .and_then(|choices| choices.iter().find(|c| c["index"] == 0))
        else {
            return Ok(());
        };
        if let Some(text) = choice["delta"]["reasoning_content"].as_str() {
            self.reasoning_seen = true;
            self.reasoning.push_str(text);
            crate::progress::reasoning("chat", text)?;
        }
        if let Some(text) = choice["delta"]["content"].as_str() {
            self.text.push_str(text);
            delta(text)?;
        }
        if let Some(calls) = choice["delta"]["tool_calls"].as_array() {
            if !calls.is_empty() {
                crate::progress::phase("tool_arguments")?;
            }
            for call in calls {
                let index = call["index"].as_u64().context("Missing tool call index")?;
                if index > 127 {
                    bail!("Too many tool calls");
                }
                let current = self
                    .calls
                    .entry(index)
                    .or_insert_with(|| json!({"id":"","function":{"name":"","arguments":""}}));
                for path in ["/id", "/function/name", "/function/arguments"] {
                    if let Some(part) = call.pointer(path).and_then(Value::as_str) {
                        let slot = current.pointer_mut(path).unwrap();
                        *slot = format!("{}{part}", slot.as_str().unwrap_or("")).into();
                    }
                }
            }
        }
        if let Some(reason) = choice["finish_reason"].as_str() {
            self.finish = Some(reason.into());
        }
        Ok(())
    }
    fn finish(self) -> Result<Response> {
        if self.finish.as_deref() == Some("length") {
            return Err(OutputLimit { usage: self.usage }.into());
        }
        let expected = if self.calls.is_empty() {
            "stop"
        } else {
            "tool_calls"
        };
        if self.finish.as_deref() != Some(expected) {
            bail!(
                "Incomplete model response (finish_reason={:?}); no tools were executed",
                self.finish
            );
        }
        let mut calls = vec![];
        let mut ids = std::collections::HashSet::new();
        for raw in self.calls.into_values() {
            let id = raw["id"]
                .as_str()
                .filter(|s| !s.is_empty())
                .context("Empty tool call id")?
                .to_owned();
            if !ids.insert(id.clone()) {
                bail!("Duplicate tool call id");
            }
            calls.push(Call {
                id,
                name: raw["function"]["name"]
                    .as_str()
                    .context("Missing function name")?
                    .into(),
                arguments: tool_arguments(
                    raw["function"]["arguments"]
                        .as_str()
                        .context("Missing tool arguments")?,
                    self.usage.clone(),
                )?,
            });
        }
        Ok(Response {
            usage: self.usage,
            message: Message {
                role: "assistant".into(),
                text: self.text,
                calls,
                call_id: None,
                images: vec![],
                documents: vec![],
                response_items: vec![],
                response_scope: None,
                anthropic_blocks: vec![],
                reasoning_content: self.reasoning_seen.then_some(self.reasoning),
                context_summary: false,
                runtime_context: None,
                cache_breakpoint: false,
            },
        })
    }
}

#[derive(Default)]
pub struct Sse {
    buffer: Vec<u8>,
    data: Vec<String>,
    started: bool,
    skip_lf: bool,
}
impl Sse {
    pub fn feed(&mut self, bytes: &[u8]) -> Result<Vec<String>> {
        let mut events = vec![];
        // SSE permits LF, CRLF and CR. A CR completes a line immediately;
        // remember it across HTTP chunks so a following LF is consumed once.
        for &byte in bytes {
            if self.skip_lf {
                self.skip_lf = false;
                if byte == b'\n' { continue; }
            }
            if byte != b'\r' && byte != b'\n' {
                self.buffer.push(byte);
                if self.buffer.len() > 1024 * 1024 { bail!("SSE line too large"); }
                continue;
            }
            self.skip_lf = byte == b'\r';
            let line = std::str::from_utf8(&self.buffer)?;
            // Only the stream's first code point may be a framing BOM.
            let line = if self.started { line } else { line.strip_prefix('\u{feff}').unwrap_or(line) };
            self.started = true;
            if line.is_empty() {
                if !self.data.is_empty() {
                    events.push(std::mem::take(&mut self.data).join("\n"));
                }
            } else {
                let (field, value) = line.split_once(':').unwrap_or((line, ""));
                if field == "data" {
                    self.data.push(value.strip_prefix(' ').unwrap_or(value).into());
                }
            }
            self.buffer.clear();
        }
        // Pending data is never flushed at EOF: an event needs a blank line.
        Ok(events)
    }
}

#[cfg(test)]
#[path = "provider/sse_contract_tests.rs"]
mod sse_contract_tests;

impl Provider {
    pub async fn send(
        &self,
        endpoint: &str,
        body: &Value,
        anthropic: bool,
    ) -> Result<(
        crate::transport::ModelResponse,
        Option<crate::trace::Exchange>,
    )> {
        let attempt = REQUEST_ATTEMPT.try_with(|v| *v).unwrap_or(0);
        let key = self.credential().await?;
        // Credential redaction still protects normal events and functional output
        // when the public build has no diagnostic recorder attached to the provider.
        if self.trace.is_none() && let Some(trace) = crate::trace::context() { trace.secret(&key); }
        let mut log = self
            .trace
            .as_ref()
            .filter(|t| t.enabled())
            .map(|t| {
                t.exchange(
                    &format!("{}/{endpoint}", self.base_url),
                    body,
                    &key,
                    attempt,
                )
            })
            .transpose()?;
        if let (Some(trace), Some(log)) = (&self.trace, &log) {
            trace.record("model_request_attempt", json!({"request_id":log.id(),"generation_id":REQUEST_GROUP.try_with(Clone::clone).ok(),"attempt":attempt+1}))?;
        }
        let request = self.request(endpoint);
        let request = if anthropic && !self.bearer_auth {
            request.header("x-api-key", &key)
        } else {
            request.bearer_auth(&key)
        };
        let request = if anthropic {
            request.header("anthropic-version", "2023-06-01")
        } else {
            request
        };
        let request_body = serde_json::to_vec(body)?;
        let request_bytes = request_body.len();
        let headers_timeout = self.timeouts.headers(request_bytes);
        if let Some(log) = &log {
            log.timeouts(self.timeouts.metadata(request_bytes))?;
        }
        let started = tokio::time::Instant::now();
        let progress = crate::transport::RequestProgress::new();
        let sent = tokio::time::timeout(headers_timeout,
            request.header(reqwest::header::CONTENT_TYPE, "application/json").body(progress.body(request_body)).send()).await;
        if let Some(log) = &log { log.request_progress(progress.metadata())?; }
        let response = match sent {
            Ok(Ok(response)) => response,
            Err(_) => {
                if let Some(log) = &mut log {
                    log.finish("headers_timeout")?;
                }
                return Err(timeout_error(
                    format!(
                        "Model response headers timeout after {} ms",
                        headers_timeout.as_millis()
                    ),
                    true,
                ));
            }
            Ok(Err(error)) => {
                if let Some(log) = &mut log {
                    log.finish("transport_error")?;
                }
                return Err(send_transport(error));
            }
        };
        if let Some(log) = &log {
            log.response(&response)?;
        }
        let status = response.status();
        let mut response =
            crate::transport::ModelResponse::new(response, self.timeouts.clone(), started);
        if status.is_success() {
            return Ok((response, log));
        }
        let mut bytes = 0;
        let mut error_body = Vec::new();
        // Keep the HTTP status even if reading its diagnostic body fails.
        while let Ok(Some(chunk)) = response.chunk().await {
            if let Some(log) = &mut log {
                log.chunk(&chunk)?;
            }
            bytes += chunk.len();
            if error_body.len() + chunk.len() <= 16 * 1024 {
                error_body.extend_from_slice(&chunk);
            }
            if bytes > 1024 * 1024 {
                break;
            }
        }
        if let Some(log) = &mut log {
            log.finish("http_error")?;
        }
        // Do not echo arbitrary upstream text (which may contain credentials or
        // request content). Surface this actionable, recognized capability error.
        let image_unsupported = crate::image_support::unsupported_response(status.as_u16(), &error_body);
        let free_tier = serde_json::from_slice::<Value>(&error_body).ok()
            .is_some_and(|v| v["error"]["type"] == "FreeTierError");
        let diagnostic_hint = if log.is_some() { "; redacted response is in session diagnostics" } else { "" };
        let message = if self.is_opencode() && status.as_u16() == 403 && free_tier {
            "OpenCode Zen returned HTTP 403: this free model is restricted to OpenCode clients. Use the existing OpenCode session entry or select another model; texo-agent did not change the model or billing channel.".into()
        } else if image_unsupported {
            format!(
                "Model endpoint returned HTTP {status}: the selected model does not support image input (image_url). Choose an image-capable model before resuming; repeating the same history will fail{diagnostic_hint}"
            )
        } else if self.is_go() && status.as_u16() == 429 {
            "OpenCode Go returned HTTP 429: rate limit or subscription quota reached; no Zen fallback was used".into()
        } else {
            format!(
                "Model endpoint returned HTTP {status}{diagnostic_hint}"
            )
        };
        Err(RequestFailure {
            message,
            retryable: retryable_http(status.as_u16(), &error_body),
            headers_timeout: false,
            network: false,
            rotate: go_pool::limited_http(status.as_u16(), &error_body),
            status: Some(status.as_u16()),
            context_overflow: context_overflow_response(status.as_u16(), &error_body),
            image_unsupported,
        }
        .into())
    }
}
