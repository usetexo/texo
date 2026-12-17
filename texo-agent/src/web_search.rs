//! Keyless public search: Parallel first, Exa fallback. Never send model credentials.
use anyhow::{Context, Result, bail};
use serde::Deserialize;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{fmt, time::Duration};
use tokio::sync::Mutex;

const SNIPPET_BYTES: usize = 1200;
const TRUNCATED: &str = "\n[Search excerpt truncated; open the source URL for context.]";

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Query {
    query: String,
    num_results: Option<usize>,
}

#[derive(Clone, Copy)]
enum Backend {
    Parallel = 0,
    Exa = 1,
}
impl Backend {
    fn name(self) -> &'static str {
        match self {
            Self::Parallel => "Parallel",
            Self::Exa => "Exa",
        }
    }
}

#[derive(Clone, Debug)]
struct Failure {
    kind: &'static str,
    message: String,
    retry_after: Option<Duration>,
}
impl Failure {
    fn new(kind: &'static str, message: impl Into<String>) -> Self {
        Self {
            kind,
            message: message.into(),
            retry_after: None,
        }
    }
    fn transient(&self) -> bool {
        matches!(self.kind, "network" | "rate_limited" | "upstream")
    }
    fn details(&self, backend: Backend) -> Value {
        json!({"provider":backend.name(),"code":self.kind,"message":self.message,
            "retry_after_seconds":self.retry_after.map(|d| d.as_secs())})
    }
}
impl fmt::Display for Failure {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.message)
    }
}
impl std::error::Error for Failure {}

/// One instance per user turn. A failed backend stays disabled until the next turn.
/// Serializing calls also prevents concurrent tools from racing the retry budget.
pub struct Search {
    max_results: usize,
    blocked: Mutex<[Option<Failure>; 2]>,
    endpoints: [String; 2],
    request_timeout: Duration,
    retry_delay: Duration,
    max_retry_wait: Duration,
}
impl Default for Search {
    fn default() -> Self {
        Self {
            max_results: 5,
            blocked: Mutex::new([None, None]),
            endpoints: [
                "https://search.parallel.ai/mcp".into(),
                "https://mcp.exa.ai/mcp".into(),
            ],
            request_timeout: Duration::from_secs(10),
            retry_delay: Duration::from_millis(500),
            max_retry_wait: Duration::from_secs(2),
        }
    }
}
impl Search {
    pub fn with_max_results(max_results: usize) -> Self {
        Self {
            max_results,
            ..Self::default()
        }
    }

    pub async fn search(&self, arguments: &Value, session: &str) -> Result<Value> {
        let query: Query = serde_json::from_value(arguments.clone())?;
        let requested = query.num_results.unwrap_or(5.min(self.max_results));
        if query.query.trim().is_empty() || query.query.len() > 4096 || requested == 0 {
            bail!("Search needs a query (up to 4096 bytes) and a positive result count");
        }
        let count = requested.min(self.max_results);
        let client = reqwest::Client::builder()
            .timeout(self.request_timeout)
            .redirect(reqwest::redirect::Policy::none())
            .user_agent(concat!("texo-agent/", env!("CARGO_PKG_VERSION")))
            .build()?;
        let mut blocked = self.blocked.lock().await;
        let mut failures = vec![];
        for backend in [Backend::Parallel, Backend::Exa] {
            let index = backend as usize;
            if let Some(failure) = &blocked[index] {
                failures.push(failure.details(backend));
                continue;
            }
            for attempt in 1..=2 {
                record(
                    "web_search_attempt",
                    json!({"provider":backend.name(),"attempt":attempt}),
                )?;
                let failure = match self.request(&client, backend, &query, count, session).await {
                    Ok((text, snippets_truncated)) => {
                        return Ok(
                            json!({"ok":true,"provider":backend.name(),"query":query.query,
                        "requested_num_results":requested,"result_limit":count,
                        "results_limited":requested > count,
                        "text":text,"snippets_truncated":snippets_truncated,"untrusted":true,"evidence_type":"search_snippets",
                        "source_pages_fetched":false,"read_status":"search_snippets_only","retrieved_at_ms":crate::trace::now_ms(),
                        "fallback_used":index != 0,"provider_errors":failures}),
                        );
                    }
                    Err(error) => error.downcast::<Failure>()?,
                };
                let delay = failure
                    .retry_after
                    .unwrap_or(self.retry_delay)
                    .max(self.retry_delay);
                if attempt == 1 && failure.transient() && delay <= self.max_retry_wait {
                    record(
                        "web_search_retry",
                        json!({"provider":backend.name(),"code":failure.kind,"delay_ms":delay.as_millis()}),
                    )?;
                    tokio::time::sleep(delay).await;
                    continue;
                }
                record("web_search_unavailable", failure.details(backend))?;
                failures.push(failure.details(backend));
                blocked[index] = Some(failure);
                break;
            }
        }
        Ok(
            json!({"ok":false,"error_code":"search_unavailable","retryable":false,
            "retry_scope":"current_turn","query":query.query,"provider_errors":failures,
            "error":"Public search is unavailable for this turn. Do not repeat web_search or bypass these limits with raw requests. Use web_fetch for known public source URLs, continue work that does not require search, and clearly mark unverifiable claims. A later user turn can try search again."}),
        )
    }

    async fn request(
        &self,
        client: &reqwest::Client,
        backend: Backend,
        query: &Query,
        count: usize,
        session: &str,
    ) -> Result<(String, bool)> {
        let (name, arguments) = match backend {
            // Stable opaque accounting ID, never rotated per query or retry.
            Backend::Parallel => (
                "web_search",
                json!({"objective":query.query,"search_queries":[query.query],
                "session_id":format!("{:x}", Sha256::digest(session.as_bytes()))}),
            ),
            Backend::Exa => (
                "web_search_exa",
                json!({"query":query.query,"numResults":count,"type":"auto",
                "livecrawl":"preferred","contextMaxCharacters":count * SNIPPET_BYTES}),
            ),
        };
        let request = json!({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":name,"arguments":arguments}});
        let mut response = client
            .post(&self.endpoints[backend as usize])
            .header("accept", "application/json, text/event-stream")
            .json(&request)
            .send()
            .await
            .map_err(|_| Failure::new("network", "Cannot reach web search service"))?;
        // HTTP-date and malformed values conservatively disable inline retries.
        let retry_after = response.headers().get("retry-after").map(|value| {
            value
                .to_str()
                .ok()
                .and_then(|s| s.trim().parse::<u64>().ok())
                .map(Duration::from_secs)
                .unwrap_or(Duration::MAX)
        });
        if !response.status().is_success() {
            let code = response.status().as_u16();
            let kind = match code {
                429 => "rate_limited",
                402 => "quota_exhausted",
                500..=599 => "upstream",
                _ => "http_error",
            };
            let mut failure = Failure::new(kind, format!("Web search returned HTTP {code}"));
            failure.retry_after = retry_after;
            return Err(failure.into());
        }
        let mut bytes = vec![];
        while let Some(chunk) = response
            .chunk()
            .await
            .map_err(|_| Failure::new("network", "Web search response was interrupted"))?
        {
            if bytes.len() + chunk.len() > 2 * 1024 * 1024 {
                return Err(
                    Failure::new("invalid_response", "Search response exceeds 2 MiB").into(),
                );
            }
            bytes.extend(chunk);
        }
        if let Some(trace) = crate::trace::current() {
            let path = trace.artifact(
                &format!("{}-response.txt", crate::protocol::id("web-search")),
                &bytes,
            )?;
            trace.record(
                "web_search_response",
                json!({"provider":backend.name(),"artifact":path}),
            )?;
        }
        let body = std::str::from_utf8(&bytes)
            .map_err(|_| Failure::new("invalid_response", "Invalid web search encoding"))?;
        let text = parse(body).map_err(|error| match error.downcast::<Failure>() {
            Ok(mut failure) => {
                failure.retry_after = retry_after;
                failure.into()
            }
            Err(error) => error,
        })?;
        match backend {
            Backend::Parallel => parallel_results(&text, count),
            Backend::Exa => Ok(compact_results(&text, count)),
        }
    }
}
fn record(kind: &str, value: Value) -> Result<()> {
    if let Some(trace) = crate::trace::current() {
        trace.record(kind, value)?;
    }
    Ok(())
}
fn service_error(text: &str) -> Failure {
    let text = text.to_ascii_lowercase();
    let kind = if text.contains("quota")
        || text.contains("credits")
        || text.contains("free mcp rate limit")
    {
        "quota_exhausted"
    } else if text.contains("rate limit") || text.contains("too many requests") {
        "rate_limited"
    } else {
        "service_error"
    };
    Failure::new(
        kind,
        format!("Web search service reported {kind}; no search evidence returned"),
    )
}
fn parse(body: &str) -> Result<String> {
    fn payload(value: Value) -> Result<Option<String>> {
        if value["id"] != 1 {
            return Ok(None);
        }
        if value.get("error").is_some() || value["result"]["isError"] == true {
            return Err(service_error(&value.to_string()).into());
        }
        let content = value["result"]["content"]
            .as_array()
            .context("Missing web search content")?;
        let parts = content
            .iter()
            .filter(|v| v["type"] == "text")
            .filter_map(|v| v["text"].as_str())
            .collect::<Vec<_>>();
        if parts.is_empty() {
            bail!("Search returned no text results");
        }
        let text = parts.join("\n\n");
        // Exa sometimes returns its quota notice as successful plain text.
        // Restrict this check to the service prefix, not quotations in real snippets.
        if text
            .trim_start()
            .starts_with("You've hit Exa's free MCP rate limit.")
        {
            return Err(service_error(&text).into());
        }
        Ok(Some(text))
    }
    fn decode(body: &str) -> Result<String> {
        if let Ok(value) = serde_json::from_str(body) {
            return payload(value)?.context("Missing search response ID");
        }
        let body = body.replace("\r\n", "\n");
        for frame in body.split("\n\n") {
            let data = frame
                .lines()
                .filter_map(|s| s.strip_prefix("data:"))
                .map(str::trim_start)
                .collect::<Vec<_>>()
                .join("\n");
            if data.is_empty() {
                continue;
            }
            let value: Value = serde_json::from_str(&data).context("Invalid search SSE payload")?;
            if let Some(text) = payload(value)? {
                return Ok(text);
            }
        }
        bail!("Search stream ended without results")
    }
    decode(body).map_err(|error| {
        if error.is::<Failure>() {
            error
        } else {
            Failure::new("invalid_response", "Invalid web search response").into()
        }
    })
}
fn parallel_results(text: &str, count: usize) -> Result<(String, bool)> {
    let render = || -> Result<(String, bool)> {
        let value: Value = serde_json::from_str(text)?;
        let results = value["results"]
            .as_array()
            .context("Missing Parallel results")?;
        if results.is_empty() {
            return Ok(("No search results found for this query.".into(), false));
        }
        let mut parts = vec![];
        let mut truncated = false;
        for result in results.iter().take(count) {
            let url = result["url"].as_str().context("Missing source URL")?;
            let parsed = reqwest::Url::parse(url)?;
            if !matches!(parsed.scheme(), "https" | "http")
                || parsed.host_str().is_none()
                || url.len() > 4096
            {
                bail!("Invalid source URL");
            }
            let title = result["title"].as_str().unwrap_or("Untitled");
            let published = result["publish_date"].as_str().unwrap_or("N/A");
            let excerpts = result["excerpts"]
                .as_array()
                .context("Missing excerpts")?
                .iter()
                .filter_map(Value::as_str)
                .collect::<Vec<_>>()
                .join("\n");
            let (text, clipped) = compact_result(title, url, published, &excerpts);
            truncated |= clipped;
            parts.push(text);
        }
        Ok((parts.join("\n\n"), truncated))
    };
    render().map_err(|_| Failure::new("invalid_response", "Invalid Parallel search results").into())
}

fn bounded(text: &str, limit: usize) -> (String, bool) {
    if text.len() <= limit {
        return (text.into(), false);
    }
    let mut end = limit;
    while !text.is_char_boundary(end) {
        end -= 1;
    }
    (format!("{}{TRUNCATED}", &text[..end]), true)
}

fn compact_result(title: &str, url: &str, published: &str, excerpt: &str) -> (String, bool) {
    let (title, t) = bounded(title, 512);
    let (published, p) = bounded(published, 128);
    let (excerpt, e) = bounded(excerpt, SNIPPET_BYTES);
    (
        format!("Title: {title}\nURL: {url}\nPublished: {published}\nExcerpts:\n{excerpt}"),
        t || p || e,
    )
}

/// Keep each result's source and date even when its excerpt is very long.
/// Exa usually returns Title/URL/Text blocks; bound unknown formats explicitly.
fn compact_results(text: &str, count: usize) -> (String, bool) {
    let normalized = text.replace("\r\n", "\n");
    let text = normalized.trim();
    if !text.starts_with("Title: ") {
        return bounded(text, count * SNIPPET_BYTES);
    }
    // A quoted "Title:" inside an excerpt is not a result boundary. Require
    // source metadata before the next Text/Title marker as well.
    let mut starts = vec![0];
    for (offset, _) in text.match_indices("\nTitle: ") {
        if text[offset + 1..]
            .lines()
            .skip(1)
            .take_while(|line| {
                !line.starts_with("Text:") && !line.starts_with("Title:") && *line != "Excerpts:"
            })
            .any(|line| line.starts_with("URL: "))
        {
            starts.push(offset + 1);
        }
    }
    let mut truncated = starts.len() > count;
    starts.push(text.len());
    let mut parts = vec![];
    for range in starts.windows(2).take(count) {
        let block = &text[range[0]..range[1]];
        let block = block.strip_prefix("Title: ").unwrap_or(block);
        let Some((title, rest)) = block.split_once('\n') else {
            return bounded(text, count * SNIPPET_BYTES);
        };
        let mut url = None;
        let mut published = "N/A";
        let mut excerpt = vec![];
        let mut in_text = false;
        for line in rest.lines() {
            if !in_text {
                if let Some(value) = line.strip_prefix("URL: ") {
                    url = Some(value);
                    continue;
                }
                if let Some(value) = line
                    .strip_prefix("Published: ")
                    .or_else(|| line.strip_prefix("Published Date: "))
                {
                    published = value;
                    continue;
                }
                if line == "Excerpts:" {
                    in_text = true;
                    continue;
                }
                if let Some(value) = line.strip_prefix("Text:") {
                    in_text = true;
                    excerpt.push(value.trim_start());
                    continue;
                }
            }
            excerpt.push(line);
        }
        let Some(url) = url.filter(|u| {
            u.len() <= 4096
                && reqwest::Url::parse(u)
                    .is_ok_and(|p| matches!(p.scheme(), "https" | "http") && p.host_str().is_some())
        }) else {
            return bounded(text, count * SNIPPET_BYTES);
        };
        let (text, clipped) = compact_result(title, url, published, excerpt.join("\n").trim());
        truncated |= clipped;
        parts.push(text);
    }
    (parts.join("\n\n"), truncated)
}
#[cfg(test)]
mod tests;
