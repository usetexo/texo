//! Model transport deadlines follow Claude Code's documented phase separation:
//! https://code.claude.com/docs/en/network-config#streaming-idle-watchdogs
//! The API deadline stops at response headers for SSE; live streams use idle timers.
use anyhow::{Context, Result, bail};
use serde_json::{Value, json};
use std::time::Duration;
use tokio::time::{Instant, timeout_at};

#[derive(Clone, Debug)]
pub(crate) struct Timeouts {
    pub api: Duration,
    pub byte_idle: Duration,
    pub event_idle: Duration,
    pub first_byte: Option<Duration>,
    bounded_upload_allowance: bool,
}

impl Timeouts {
    pub fn from_env(url: &reqwest::Url) -> Result<Self> {
        Self::from_lookup(url, |name| std::env::var(name).ok())
    }

    fn from_lookup(url: &reqwest::Url, get: impl Fn(&str) -> Option<String>) -> Result<Self> {
        let millis = |name: &str| -> Result<Option<Duration>> {
            get(name)
                .filter(|s| !s.trim().is_empty())
                .map(|value| {
                    let value =
                        value
                            .trim()
                            .replace('_', "")
                            .parse::<f64>()
                            .with_context(|| {
                                format!("Invalid {name}: expected positive milliseconds")
                            })?;
                    if !value.is_finite() || !(1.0..=i32::MAX as f64).contains(&value) {
                        bail!("Invalid {name}: expected 1..={} milliseconds", i32::MAX);
                    }
                    Ok(Duration::from_millis(value as u64))
                })
                .transpose()
        };
        let direct = url.scheme() == "https" && url.host_str() == Some("api.anthropic.com");
        let go = url.scheme() == "https" && url.host_str() == Some("opencode.ai")
            && matches!(url.path().trim_end_matches('/'), "/zen/go/v1" | "/inference/go/v1");
        let stream = millis("CLAUDE_STREAM_IDLE_TIMEOUT_MS")?
            .map(|value| value.max(Duration::from_secs(300)));
        let byte_idle = millis("CLAUDE_BYTE_STREAM_IDLE_TIMEOUT_MS")?
            .map(|value| value.clamp(Duration::from_secs(10), Duration::from_secs(1800)))
            .or_else(|| stream.map(|value| value.min(Duration::from_secs(1800))))
            .unwrap_or(Duration::from_secs(if direct { 180 } else { 300 }));
        Ok(Self {
            api: millis("API_TIMEOUT_MS")?.unwrap_or(Duration::from_secs(600)),
            bounded_upload_allowance: go,
            byte_idle,
            event_idle: stream.unwrap_or(Duration::from_secs(300)),
            // A silent gateway should reconnect before appearing stuck for ten minutes.
            // The existing single first-byte retry still gets the full API window.
            first_byte: millis("CLAUDE_STREAM_FIRST_BYTE_TIMEOUT_MS")?.or(Some(if direct {
                byte_idle
            } else {
                Duration::from_secs(if go { 60 } else { 120 })
            })),
        })
    }

    fn upload_allowance(&self, request_bytes: usize) -> Duration {
        Duration::from_secs(if self.bounded_upload_allowance {
            ((request_bytes / 131072) as u64).min(30)
        } else { (request_bytes / 32768) as u64 })
    }
    pub fn headers(&self, request_bytes: usize) -> Duration {
        self.first_byte
            .map(|limit| limit.saturating_add(self.upload_allowance(request_bytes)))
            .unwrap_or(self.api)
            .min(self.api)
    }

    pub fn metadata(&self, request_bytes: usize) -> Value {
        json!({"api_timeout_ms": self.api.as_millis(),
            "request_bytes": request_bytes,
            "upload_allowance_ms": self.upload_allowance(request_bytes).as_millis(),
            "headers_timeout_ms": self.headers(request_bytes).as_millis(),
            "stream_byte_idle_timeout_ms": self.byte_idle.as_millis(),
            "stream_event_idle_timeout_ms": self.event_idle.as_millis(),
            "stream_total_timeout_ms": null})
    }
}

/// The body handoff is observable; TCP connect/TLS and actual wire upload
/// completion are not separately exposed by reqwest. Name this boundary honestly.
#[derive(Clone)]
pub(crate) struct RequestProgress {
    started: Instant,
    handed_off: std::sync::Arc<std::sync::Mutex<Option<std::time::Duration>>>,
}
impl RequestProgress {
    pub fn new() -> Self { Self { started: Instant::now(), handed_off: Default::default() } }
    pub fn body(&self, bytes: Vec<u8>) -> reqwest::Body {
        reqwest::Body::wrap(RequestBody { bytes: Some(bytes.into()), progress: self.clone() })
    }
    pub fn metadata(&self) -> Value {
        let handoff = *self.handed_off.lock().unwrap();
        json!({"body_handoff_ms":handoff.map(|d|d.as_millis()),
            "elapsed_ms":self.started.elapsed().as_millis(),
            "after_body_handoff_ms":handoff.map(|d|self.started.elapsed().saturating_sub(d).as_millis()),
            "boundary":"body handed to HTTP transport; not proof of upload completion or server processing"})
    }
}
struct RequestBody { bytes: Option<bytes::Bytes>, progress: RequestProgress }
impl http_body::Body for RequestBody {
    type Data = bytes::Bytes;
    type Error = std::convert::Infallible;
    fn poll_frame(mut self: std::pin::Pin<&mut Self>, _: &mut std::task::Context<'_>) -> std::task::Poll<Option<Result<http_body::Frame<Self::Data>, Self::Error>>> {
        let bytes = self.bytes.take();
        if bytes.is_some() { *self.progress.handed_off.lock().unwrap() = Some(self.progress.started.elapsed()); }
        std::task::Poll::Ready(bytes.map(|b| Ok(http_body::Frame::data(b))))
    }
    fn is_end_stream(&self) -> bool { self.bytes.is_none() }
    fn size_hint(&self) -> http_body::SizeHint {
        http_body::SizeHint::with_exact(self.bytes.as_ref().map_or(0, |b| b.len() as u64))
    }
}

/// Shared by Chat Completions, Responses and Anthropic, including JSON fallbacks.
pub(crate) struct ModelResponse {
    response: reqwest::Response,
    timeouts: Timeouts,
    started: Instant,
    last_byte: Instant,
    last_event: Instant,
    streaming: bool,
}

impl ModelResponse {
    pub fn new(response: reqwest::Response, timeouts: Timeouts, started: Instant) -> Self {
        let streaming = response.status().is_success()
            && response
                .headers()
                .get(reqwest::header::CONTENT_TYPE)
                .and_then(|v| v.to_str().ok())
                .is_some_and(|v| v.contains("text/event-stream"));
        Self {
            response,
            timeouts,
            started,
            last_byte: Instant::now(),
            last_event: Instant::now(),
            streaming,
        }
    }

    pub fn headers(&self) -> &reqwest::header::HeaderMap {
        self.response.headers()
    }

    /// A parsed reasoning delta, tool delta or ping is progress too, even without text.
    pub fn event_received(&mut self) {
        self.last_event = Instant::now();
    }

    pub async fn chunk(&mut self) -> Result<Option<bytes::Bytes>> {
        let (deadline, phase, limit) = if self.streaming {
            let byte_deadline = self.last_byte + self.timeouts.byte_idle;
            let event_deadline = self.last_event + self.timeouts.event_idle;
            if byte_deadline <= event_deadline {
                (byte_deadline, "stream byte idle", self.timeouts.byte_idle)
            } else {
                (
                    event_deadline,
                    "stream event idle",
                    self.timeouts.event_idle,
                )
            }
        } else {
            (
                self.started + self.timeouts.api,
                "non-streaming response",
                self.timeouts.api,
            )
        };
        let chunk = timeout_at(deadline, self.response.chunk())
            .await
            .map_err(|_| {
                crate::provider::timeout_error(
                    format!(
                        "Model {phase} timeout after {} ms (request elapsed {} ms)",
                        limit.as_millis(),
                        self.started.elapsed().as_millis()
                    ),
                    false,
                )
            })?
            .map_err(crate::provider::stream_transport)?;
        if chunk.as_ref().is_some_and(|bytes| !bytes.is_empty()) {
            self.last_byte = Instant::now();
        }
        Ok(chunk)
    }
}

#[cfg(test)]
mod tests;
