use super::*;

#[test]
#[ignore = "optional saved Parallel corpus; no network or model calls"]
fn corpus_snippet_compaction() {
    let dir = std::env::var("TEXO_WEB_CORPUS").expect("set TEXO_WEB_CORPUS to artifacts directory");
    let trace = std::fs::read_to_string(
        std::path::Path::new(&dir)
            .parent()
            .unwrap()
            .join("trace.jsonl"),
    )
    .unwrap();
    let (mut count, mut before, mut after) = (0, 0, 0);
    for line in trace.lines() {
        let record: Value = serde_json::from_str(line).unwrap();
        if record["kind"] != "web_search_response" || record["data"]["provider"] != "Parallel" {
            continue;
        }
        let path = std::path::Path::new(record["data"]["artifact"].as_str().unwrap());
        let raw =
            std::fs::read_to_string(std::path::Path::new(&dir).join(path.file_name().unwrap()))
                .unwrap();
        let Ok(parsed) = parse(&raw) else {
            continue;
        };
        let value: Value = serde_json::from_str(&parsed).unwrap();
        let Some(results) = value["results"].as_array() else {
            continue;
        };
        let old = results
            .iter()
            .take(10)
            .map(|r| {
                format!(
                    "Title: {}\nURL: {}\nPublished: {}\nExcerpts:\n{}",
                    r["title"].as_str().unwrap_or("Untitled"),
                    r["url"].as_str().unwrap(),
                    r["publish_date"].as_str().unwrap_or("N/A"),
                    r["excerpts"]
                        .as_array()
                        .unwrap()
                        .iter()
                        .filter_map(Value::as_str)
                        .collect::<Vec<_>>()
                        .join("\n")
                )
            })
            .collect::<Vec<_>>()
            .join("\n\n");
        let (new, _) = parallel_results(&parsed, 10).unwrap();
        for result in results.iter().take(10) {
            assert!(new.contains(result["url"].as_str().unwrap()));
        }
        before += crate::tools::clip(&old).len();
        after += new.len();
        count += 1;
    }
    println!(
        "Parallel corpus at 10 results/query: {count} responses, {before} -> {after} text bytes; all selected URLs retained"
    );
    assert!(count > 0 && after < before);
}

#[test]
fn parallel_excerpt_headings_cannot_drop_later_sources() {
    let value = json!({"results":[
        {"url":"https://example.org/1","title":"First","excerpts":["Context\nTitle: quoted heading\nStill the first snippet"]},
        {"url":"https://example.org/2","title":"Second","excerpts":["Second snippet"]}
    ]});
    let (text, _) = parallel_results(&value.to_string(), 2).unwrap();
    assert!(text.contains("Title: quoted heading"));
    assert!(text.contains("URL: https://example.org/2"));
}

#[test]
fn exa_quoted_title_is_not_a_result_boundary() {
    let raw = "Title: First\nURL: https://example.org/1\nText: Evidence\nTitle: quoted heading\nOther evidence\n\nTitle: Second\nURL: https://example.org/2\nText: Later evidence";
    let (text, clipped) = compact_results(raw, 2);
    assert!(!clipped);
    assert!(text.contains("Title: quoted heading"));
    assert!(text.contains("URL: https://example.org/2"));
}

#[test]
fn bounded_snippets_keep_later_source_urls_and_dates() {
    let results: Vec<_> = (1..=10).map(|n| json!({"url":format!("https://example.org/{n}"),"title":format!("Story {n}"),"publish_date":"2026-10-11","excerpts":["证据条件。".repeat(1000)]})).collect();
    let (text, truncated) = parallel_results(&json!({"results":results}).to_string(), 10).unwrap();
    assert!(truncated);
    assert!(text.len() < 15_000);
    for n in 1..=10 {
        assert!(text.contains(&format!("URL: https://example.org/{n}\n")));
    }
    assert_eq!(text.matches("Published: 2026-10-11").count(), 10);
    assert_eq!(text.matches(TRUNCATED).count(), 10);
}

#[test]
fn exa_compaction_preserves_metadata_and_marks_unknown_formats() {
    let raw = format!(
        "Title: First\r\nPublished Date: 2026-10-11\r\nURL: https://example.org/first\r\nText: {}\r\n\r\nTitle: Second\r\nURL: https://example.org/second\r\nText: Short",
        "long ".repeat(2000)
    );
    let (text, truncated) = compact_results(&raw, 2);
    assert!(truncated);
    assert!(text.contains("URL: https://example.org/second"));
    assert!(text.contains("Published: 2026-10-11"));
    assert!(text.len() < 1600);
    let (text, truncated) = compact_results(&"未识别格式".repeat(10000), 2);
    assert!(truncated && text.len() <= 2 * SNIPPET_BYTES + TRUNCATED.len());
}

#[tokio::test]
async fn default_search_returns_five_short_results() {
    let results: Vec<_> = (1..=8).map(|n| json!({"url":format!("https://example.org/{n}"),"title":format!("Story {n}"),"excerpts":["evidence ".repeat(1000)]})).collect();
    let server = Server::new(
        vec![Reply::http(
            200,
            envelope(json!({"results":results}).to_string()),
        )],
        vec![],
    )
    .await;
    let result = server
        .search()
        .search(&json!({"query":"today"}), "session")
        .await
        .unwrap();
    assert_eq!(result["ok"], true);
    assert_eq!(result["snippets_truncated"], true);
    assert_eq!(result["text"].as_str().unwrap().matches("URL: ").count(), 5);
    assert_eq!(result["read_status"], "search_snippets_only");
    assert_eq!(result["result_limit"], 5);
    assert_eq!(result["results_limited"], false);
}

#[tokio::test]
async fn explicit_large_counts_are_clipped_for_both_backends() {
    for fallback in [false, true] {
        let results: Vec<_> = (1..=10).map(|n| json!({"url":format!("https://example.org/{n}"),"title":format!("Story {n}"),"excerpts":["Evidence"]})).collect();
        let exa_text = (1..=10)
            .map(|n| format!("Title: Story {n}\nURL: https://example.org/{n}\nText: Evidence"))
            .collect::<Vec<_>>()
            .join("\n\n");
        let server = Server::new(
            vec![if fallback {
                Reply::http(402, "quota")
            } else {
                Reply::http(200, envelope(json!({"results":results}).to_string()))
            }],
            vec![Reply::http(200, envelope(exa_text))],
        )
        .await;
        let result = server
            .search()
            .search(&json!({"query":"today","num_results":100}), "session")
            .await
            .unwrap();
        assert_eq!(result["ok"], true);
        assert_eq!(result["requested_num_results"], 100);
        assert_eq!(result["result_limit"], 5);
        assert_eq!(result["results_limited"], true);
        assert_eq!(result["text"].as_str().unwrap().matches("URL: ").count(), 5);
        let requests = server.requests.lock().unwrap();
        assert_eq!(requests.len(), if fallback { 2 } else { 1 });
        if fallback {
            assert_eq!(requests[1].body["params"]["arguments"]["numResults"], 5);
            assert_eq!(
                requests[1].body["params"]["arguments"]["contextMaxCharacters"],
                5 * SNIPPET_BYTES
            );
        }
    }
}

#[tokio::test]
async fn configured_ceiling_and_smaller_explicit_requests_are_respected() {
    for (maximum, requested, expected) in [
        (10, Some(8), 8),
        (10, None, 5),
        (2, None, 2),
        (5, Some(1), 1),
    ] {
        let results: Vec<_> = (1..=10)
            .map(|n| json!({"url":format!("https://example.org/{n}"),"excerpts":["Evidence"]}))
            .collect();
        let server = Server::new(
            vec![Reply::http(
                200,
                envelope(json!({"results":results}).to_string()),
            )],
            vec![],
        )
        .await;
        let search = Search {
            endpoints: server.endpoints.clone(),
            ..Search::with_max_results(maximum)
        };
        let mut args = json!({"query":"today"});
        if let Some(requested) = requested {
            args["num_results"] = json!(requested);
        }
        let result = search.search(&args, "session").await.unwrap();
        assert_eq!(
            result["text"].as_str().unwrap().matches("URL: ").count(),
            expected
        );
        assert_eq!(result["result_limit"], expected);
    }
}
use std::{
    collections::VecDeque,
    sync::{Arc, Mutex as SyncMutex},
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpListener,
    task::JoinHandle,
};

struct Reply {
    status: u16,
    headers: String,
    body: String,
    truncated: bool,
    delay: Duration,
}
impl Reply {
    fn http(status: u16, body: impl Into<String>) -> Self {
        Self {
            status,
            headers: String::new(),
            body: body.into(),
            truncated: false,
            delay: Duration::ZERO,
        }
    }
    fn after(mut self, value: &str) -> Self {
        self.headers = format!("Retry-After: {value}\r\n");
        self
    }
}
#[derive(Clone)]
struct Request {
    path: String,
    headers: String,
    body: Value,
}
struct Server {
    endpoints: [String; 2],
    requests: Arc<SyncMutex<Vec<Request>>>,
    task: JoinHandle<()>,
}
impl Drop for Server {
    fn drop(&mut self) {
        self.task.abort();
    }
}
impl Server {
    async fn new(parallel: Vec<Reply>, exa: Vec<Reply>) -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let endpoints = [
            format!("http://{address}/parallel"),
            format!("http://{address}/exa"),
        ];
        let requests = Arc::new(SyncMutex::new(vec![]));
        let received = requests.clone();
        let task = tokio::spawn(async move {
            let mut replies = [VecDeque::from(parallel), VecDeque::from(exa)];
            loop {
                let (mut socket, _) = listener.accept().await.unwrap();
                let mut data = vec![];
                let header_end = loop {
                    let mut bytes = [0; 4096];
                    let n = socket.read(&mut bytes).await.unwrap();
                    assert_ne!(n, 0);
                    data.extend_from_slice(&bytes[..n]);
                    if let Some(i) = data.windows(4).position(|w| w == b"\r\n\r\n") {
                        break i + 4;
                    }
                };
                let headers = String::from_utf8(data[..header_end].to_vec()).unwrap();
                let len: usize = headers
                    .lines()
                    .find_map(|line| {
                        let (name, value) = line.split_once(':')?;
                        name.eq_ignore_ascii_case("content-length")
                            .then(|| value.trim().parse().unwrap())
                    })
                    .unwrap();
                let initial_body = data.len() - header_end;
                data.resize(header_end + len, 0);
                if initial_body < len {
                    socket
                        .read_exact(&mut data[header_end + initial_body..])
                        .await
                        .unwrap();
                }
                let path = headers.split_whitespace().nth(1).unwrap().to_string();
                let index = usize::from(path == "/exa");
                received.lock().unwrap().push(Request {
                    path,
                    headers,
                    body: serde_json::from_slice(&data[header_end..]).unwrap(),
                });
                let reply = replies[index]
                    .pop_front()
                    .unwrap_or_else(|| Reply::http(500, "unexpected extra request"));
                tokio::spawn(async move {
                    tokio::time::sleep(reply.delay).await;
                    let length = reply.body.len() + usize::from(reply.truncated) * 10;
                    let response = format!(
                        "HTTP/1.1 {} Test\r\nContent-Type: application/json\r\n{}Content-Length: {length}\r\nConnection: close\r\n\r\n{}",
                        reply.status, reply.headers, reply.body
                    );
                    let _ = socket.write_all(response.as_bytes()).await;
                });
            }
        });
        Self {
            endpoints,
            requests,
            task,
        }
    }
    fn search(&self) -> Search {
        Search {
            endpoints: self.endpoints.clone(),
            retry_delay: Duration::from_millis(2),
            ..Search::default()
        }
    }
    fn paths(&self) -> Vec<String> {
        self.requests
            .lock()
            .unwrap()
            .iter()
            .map(|r| r.path.clone())
            .collect()
    }
}
fn envelope(text: impl Into<String>) -> String {
    json!({"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":text.into()}]}})
        .to_string()
}
fn parallel() -> String {
    envelope(json!({"results":[
        {"url":"https://example.org/one","title":"One","publish_date":null,"excerpts":["First excerpt"]},
        {"url":"https://example.org/two","title":"Two","publish_date":"2026-10-10","excerpts":["Second excerpt"]}
    ]}).to_string())
}
fn exa() -> Reply {
    Reply::http(
        200,
        envelope("Title: Source\nURL: https://example.org/exa\nPublished: N/A\nText"),
    )
}
fn query() -> Value {
    json!({"query":"Rust official docs","num_results":1})
}

#[test]
fn json_sse_and_service_errors() {
    let body = envelope("A https://example.org");
    assert!(parse(&body).unwrap().contains("https://"));
    let sse = format!(
        "data: {{\"method\":\"notifications/progress\"}}\r\n\r\nevent: message\r\ndata: {body}\r\n\r\n"
    );
    assert_eq!(parse(&body).unwrap(), parse(&sse).unwrap());
    for value in [
        json!({"id":1,"error":{"message":"Too many requests"}}),
        json!({"id":1,"result":{"isError":true,"content":[{"type":"text","text":"Rate limit reached"}]}}),
    ] {
        assert_eq!(
            parse(&value.to_string())
                .unwrap_err()
                .downcast::<Failure>()
                .unwrap()
                .kind,
            "rate_limited"
        );
    }
    for body in [
        "not-json",
        "data: {\"id\":2}\n\n",
        r#"{"id":1,"result":{"content":[]}}"#,
    ] {
        assert_eq!(
            parse(body).unwrap_err().downcast::<Failure>().unwrap().kind,
            "invalid_response"
        );
    }
}
#[test]
fn unflagged_exa_quota_is_not_search_evidence() {
    let notice = "You've hit Exa's free MCP rate limit. Create your own key.";
    for body in [envelope(notice), format!("data: {}\n\n", envelope(notice))] {
        assert_eq!(
            parse(&body)
                .unwrap_err()
                .downcast::<Failure>()
                .unwrap()
                .kind,
            "quota_exhausted"
        );
    }
    assert!(
        parse(&envelope(format!(
            "Title: An article\nURL: https://example.org\n{notice}"
        )))
        .is_ok()
    );
}
#[test]
fn parallel_empty_invalid_and_untrusted_urls() {
    assert!(
        parallel_results(r#"{"results":[]}"#, 2)
            .unwrap()
            .0
            .contains("No search results")
    );
    for value in [
        json!({"error":"quota exceeded"}),
        json!({"results":[{"url":"file:///secret","excerpts":[]}]}),
        json!({"results":[{"url":"https://example.org"}]}),
    ] {
        assert!(parallel_results(&value.to_string(), 2).is_err());
    }
}
#[tokio::test]
async fn invalid_queries_fail_before_network() {
    for value in [
        json!({"query":""}),
        json!({"query":"a","num_results":0}),
        json!({"query":"a","num_results":-1}),
        json!({"query":"a","num_results":1.5}),
        json!({"query":"a","key":"secret"}),
        json!({"query":"x".repeat(4097)}),
    ] {
        assert!(Search::default().search(&value, "session").await.is_err());
    }
}
#[tokio::test]
async fn primary_success_caps_results_and_sends_no_credentials() {
    let server = Server::new(
        vec![
            Reply::http(200, parallel()),
            Reply::http(200, format!("data: {}\n\n", parallel())),
        ],
        vec![],
    )
    .await;
    let search = server.search();
    for _ in 0..2 {
        let result = search
            .search(&query(), "private-session-directory")
            .await
            .unwrap();
        assert_eq!(result["provider"], "Parallel");
        assert_eq!(result["ok"], true);
        assert_eq!(result["fallback_used"], false);
        assert_eq!(result["source_pages_fetched"], false);
        assert_eq!(result["untrusted"], true);
        assert!(result["text"].as_str().unwrap().contains("Published: N/A"));
        assert!(!result["text"].as_str().unwrap().contains("/two"));
    }
    let requests = server.requests.lock().unwrap();
    assert_eq!(requests.len(), 2);
    for request in requests.iter() {
        let headers = request.headers.to_ascii_lowercase();
        assert!(!headers.contains("authorization:"));
        assert!(!headers.contains("api-key:"));
        assert!(headers.contains("user-agent: texo-agent/"));
        assert_eq!(request.body["params"]["name"], "web_search");
        let args = &request.body["params"]["arguments"];
        assert_eq!(args.as_object().unwrap().len(), 3);
        assert_eq!(args["search_queries"], json!(["Rust official docs"]));
        assert_eq!(args["session_id"].as_str().unwrap().len(), 64);
        assert!(
            !request
                .body
                .to_string()
                .contains("private-session-directory")
        );
    }
    assert_eq!(
        requests[0].body["params"]["arguments"]["session_id"],
        requests[1].body["params"]["arguments"]["session_id"]
    );
}
#[tokio::test]
async fn short_429_backs_off_and_recovers() {
    let server = Server::new(
        vec![
            Reply::http(429, "limited").after("0"),
            Reply::http(200, parallel()),
        ],
        vec![],
    )
    .await;
    let search = server.search();
    let start = std::time::Instant::now();
    let result = search.search(&query(), "session").await.unwrap();
    assert!(start.elapsed() >= search.retry_delay);
    assert_eq!(result["provider"], "Parallel");
    assert_eq!(server.paths(), ["/parallel", "/parallel"]);
}
#[tokio::test]
async fn long_retry_after_falls_back_and_skips_primary_until_next_turn() {
    for after in ["60", "Sat, 10 Oct 2026 23:59:59 GMT"] {
        let server = Server::new(
            vec![
                Reply::http(429, "limited").after(after),
                Reply::http(200, parallel()),
            ],
            vec![exa(), exa()],
        )
        .await;
        let search = server.search();
        for _ in 0..2 {
            let result = search.search(&query(), "session").await.unwrap();
            assert_eq!(result["provider"], "Exa");
            assert_eq!(result["fallback_used"], true);
            assert_eq!(result["provider_errors"][0]["code"], "rate_limited");
        }
        assert_eq!(server.paths(), ["/parallel", "/exa", "/exa"]);
        assert_eq!(
            server.search().search(&query(), "session").await.unwrap()["provider"],
            "Parallel"
        );
    }
}
#[tokio::test]
async fn mcp_rate_limit_honors_long_retry_after_on_http_success() {
    let body = json!({"id":1,"result":{"isError":true,"content":[{"type":"text","text":"Rate limit reached"}]}}).to_string();
    let server = Server::new(vec![Reply::http(200, body).after("60")], vec![exa()]).await;
    let result = server.search().search(&query(), "session").await.unwrap();
    assert_eq!(result["provider"], "Exa");
    assert_eq!(result["provider_errors"][0]["retry_after_seconds"], 60);
    assert_eq!(server.paths(), ["/parallel", "/exa"]);
}
#[tokio::test]
async fn exhausted_services_return_failure_and_never_repeat_in_turn() {
    let server = Server::new(
        vec![Reply::http(402, "quota")],
        vec![Reply::http(
            200,
            envelope("You've hit Exa's free MCP rate limit. Create a key."),
        )],
    )
    .await;
    let search = server.search();
    for value in [query(), json!({"query":"a different query"})] {
        let result = search.search(&value, "session").await.unwrap();
        assert_eq!(result["ok"], false);
        assert_eq!(result["error_code"], "search_unavailable");
        assert_eq!(result["retryable"], false);
        assert_eq!(result["provider_errors"].as_array().unwrap().len(), 2);
        assert!(result.get("text").is_none());
        assert!(!result.to_string().contains("Create a key"));
    }
    assert_eq!(server.paths(), ["/parallel", "/exa"]);
}
#[tokio::test]
async fn upstream_and_truncated_responses_retry_once_then_fallback() {
    for truncated in [false, true] {
        let reply = || {
            let mut r = Reply::http(if truncated { 200 } else { 503 }, "broken");
            r.truncated = truncated;
            r
        };
        let server = Server::new(vec![reply(), reply()], vec![exa()]).await;
        let result = server.search().search(&query(), "session").await.unwrap();
        assert_eq!(result["provider"], "Exa");
        assert_eq!(
            result["provider_errors"][0]["code"],
            if truncated { "network" } else { "upstream" }
        );
        assert_eq!(server.paths(), ["/parallel", "/parallel", "/exa"]);
    }
}
#[tokio::test]
async fn malformed_and_mcp_errors_fall_back_but_empty_results_do_not() {
    for body in ["malformed".into(), envelope("invalid Parallel JSON"), json!({"id":1,"result":{"isError":true,"content":[{"type":"text","text":"Quota exhausted"}]}}).to_string()] {
        let server = Server::new(vec![Reply::http(200, body)], vec![exa()]).await;
        assert_eq!(server.search().search(&query(), "session").await.unwrap()["provider"], "Exa");
        assert_eq!(server.paths(), ["/parallel", "/exa"]);
    }
    let server = Server::new(
        vec![Reply::http(200, envelope(r#"{"results":[]}"#))],
        vec![],
    )
    .await;
    assert_eq!(
        server.search().search(&query(), "session").await.unwrap()["provider"],
        "Parallel"
    );
    assert_eq!(server.paths(), ["/parallel"]);
}
#[tokio::test]
async fn request_timeout_is_bounded_and_falls_back() {
    let delayed = || {
        let mut r = Reply::http(200, parallel());
        r.delay = Duration::from_millis(200);
        r
    };
    let server = Server::new(vec![delayed(), delayed()], vec![exa()]).await;
    let search = Search {
        request_timeout: Duration::from_millis(30),
        ..server.search()
    };
    let result = tokio::time::timeout(Duration::from_secs(2), search.search(&query(), "session"))
        .await
        .unwrap()
        .unwrap();
    assert_eq!(result["provider"], "Exa");
    assert_eq!(server.paths(), ["/parallel", "/parallel", "/exa"]);
}
#[tokio::test]
async fn cancellation_drops_retry_without_background_requests() {
    let server = Server::new(vec![Reply::http(429, "limited")], vec![]).await;
    let search = Search {
        retry_delay: Duration::from_millis(100),
        ..server.search()
    };
    assert!(
        tokio::time::timeout(
            Duration::from_millis(40),
            search.search(&query(), "session")
        )
        .await
        .is_err()
    );
    tokio::time::sleep(Duration::from_millis(130)).await;
    assert_eq!(server.paths(), ["/parallel"]);
}
#[tokio::test]
#[ignore = "Opt-in public Parallel smoke, no credentials or model inference"]
async fn live_parallel_search() {
    let result = Search::default()
        .search(
            &json!({"query":"Rust std::fs::read_to_string 官方文档","num_results":2}),
            "texo-agent-live-search-smoke",
        )
        .await
        .unwrap();
    assert_eq!(result["ok"], true, "{result}");
    assert_eq!(result["provider"], "Parallel", "{result}");
    assert!(
        result["text"]
            .as_str()
            .unwrap()
            .contains("doc.rust-lang.org")
    );
    println!("{result}");
}
