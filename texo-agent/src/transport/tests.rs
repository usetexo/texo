use super::*;
use crate::{config::ProviderKind, protocol::Message, provider::Provider};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpListener,
};

fn defaults(host: &str) -> Timeouts {
    Timeouts::from_lookup(&reqwest::Url::parse(host).unwrap(), |_| None).unwrap()
}

#[test]
fn claude_defaults_and_overrides() {
    let go = defaults("https://opencode.ai/zen/go/v1");
    assert_eq!(go.api, Duration::from_secs(600));
    assert_eq!(go.headers(0), Duration::from_secs(60));
    assert_eq!(go.headers(65536), Duration::from_secs(60));
    assert_eq!(go.byte_idle, Duration::from_secs(300));
    assert_eq!(go.event_idle, Duration::from_secs(300));
    let direct = defaults("https://api.anthropic.com/v1");
    assert_eq!(direct.byte_idle, Duration::from_secs(180));
    assert_eq!(direct.headers(65536), Duration::from_secs(182));
    assert_eq!(direct.event_idle, Duration::from_secs(300));
    // An Anthropic-compatible gateway is not the direct API.
    assert_eq!(
        defaults("https://api.anthropic.com.example/v1").headers(0),
        Duration::from_secs(120)
    );
    let overrides = |name: &str| match name {
        "API_TIMEOUT_MS" => Some("6e5".into()),
        "CLAUDE_STREAM_IDLE_TIMEOUT_MS" => Some("90_000".into()),
        "CLAUDE_BYTE_STREAM_IDLE_TIMEOUT_MS" => Some("9000000".into()),
        "CLAUDE_STREAM_FIRST_BYTE_TIMEOUT_MS" => Some("1200000".into()),
        _ => None,
    };
    let custom = Timeouts::from_lookup(
        &reqwest::Url::parse("https://proxy.example/v1").unwrap(),
        overrides,
    )
    .unwrap();
    assert_eq!(custom.headers(0), Duration::from_secs(600));
    assert_eq!(custom.byte_idle, Duration::from_secs(1800));
    assert_eq!(custom.event_idle, Duration::from_secs(300));
    for bad in ["0", "-1", "NaN", "inf", "2147483648", "typo"] {
        assert!(
            Timeouts::from_lookup(
                &reqwest::Url::parse("http://localhost/v1").unwrap(),
                |name| (name == "API_TIMEOUT_MS").then(|| bad.into())
            )
            .is_err()
        );
    }
}

struct TestServer(tokio::task::JoinHandle<()>);

impl Drop for TestServer {
    fn drop(&mut self) {
        self.0.abort();
    }
}

async fn server(
    content_type: &str,
    header_delay: u64,
    chunks: Vec<(u64, String)>,
    hold_open: bool,
) -> (String, TestServer) {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}/v1", listener.local_addr().unwrap());
    let content_type = content_type.to_owned();
    let task = tokio::spawn(async move {
        // Keep fixtures isolated while allowing body and header retries.
        let mut clients = tokio::task::JoinSet::new();
        loop {
            let (mut socket, _) = listener.accept().await.unwrap();
            let content_type = content_type.clone();
            let chunks = chunks.clone();
            clients.spawn(async move {
            let mut request = Vec::new();
            let mut buffer = [0; 4096];
            loop {
                let n = socket.read(&mut buffer).await.unwrap();
                if n == 0 {
                    return;
                }
                request.extend_from_slice(&buffer[..n]);
                if let Some(end) = request.windows(4).position(|s| s == b"\r\n\r\n") {
                    let headers = String::from_utf8_lossy(&request[..end]).to_lowercase();
                    let length = headers
                        .lines()
                        .find_map(|line| line.strip_prefix("content-length: "))
                        .unwrap_or("0")
                        .parse::<usize>()
                        .unwrap();
                    if request.len() >= end + 4 + length {
                        break;
                    }
                }
            }
            tokio::time::sleep(Duration::from_millis(header_delay)).await;
            if socket.write_all(format!("HTTP/1.1 200 OK\r\nContent-Type: {content_type}\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n").as_bytes()).await.is_err() { return; }
            for (delay, chunk) in &chunks {
                tokio::time::sleep(Duration::from_millis(*delay)).await;
                if socket
                    .write_all(format!("{:x}\r\n{chunk}\r\n", chunk.len()).as_bytes())
                    .await
                    .is_err()
                {
                    break;
                }
            }
            if hold_open {
                std::future::pending::<()>().await;
            }
            let _ = socket.write_all(b"0\r\n\r\n").await;
            });
        }
    });
    (url, TestServer(task))
}

async fn respond_bounded(
    provider: &Provider,
    messages: &[Message],
    delta: impl FnMut(&str) -> Result<()>,
) -> Result<crate::provider::Response> {
    tokio::time::timeout(
        Duration::from_secs(10),
        provider.respond(messages, &[], delta),
    )
    .await
    .expect("provider.respond timed out in transport test")
}

fn provider(url: String) -> Provider {
    let mut p = Provider::new("fixture-key".into(), url, "fixture-model".into()).unwrap();
    p.timeouts = Timeouts {
        api: Duration::from_millis(150),
        byte_idle: Duration::from_millis(400),
        event_idle: Duration::from_millis(400),
        first_byte: None,
        bounded_upload_allowance: false,
    };
    p
}

fn event(value: Value) -> String {
    format!("data: {value}\n\n")
}

#[tokio::test]
async fn all_protocols_keep_active_streams_past_api_deadline_and_finish_without_eof() {
    for kind in [
        ProviderKind::Openai,
        ProviderKind::OpenaiResponses,
        ProviderKind::Anthropic,
    ] {
        let progress = match kind {
            ProviderKind::Openai => {
                json!({"choices":[{"index":0,"delta":{"reasoning_content":"thinking"}}]})
            }
            ProviderKind::OpenaiResponses => {
                json!({"type":"response.reasoning_summary_text.delta","delta":"thinking"})
            }
            _ => json!({"type":"ping"}),
        };
        // The response lasts > 4x the API deadline, with no answer text until the end.
        let mut chunks = vec![(60, event(progress)); 12];
        let finish = match kind {
            ProviderKind::Openai => format!("{}data: [DONE]\n\n", event(json!({"choices":[{"index":0,"delta":{"content":"done"},"finish_reason":"stop"}]}))),
            ProviderKind::OpenaiResponses => event(json!({"type":"response.completed","response":{"status":"completed","output":[{"type":"message","status":"completed","content":[{"type":"output_text","text":"done"}]}]}})),
            _ => [json!({"type":"content_block_start","index":0,"content_block":{"type":"text","text":"done"}}), json!({"type":"content_block_stop","index":0}), json!({"type":"message_delta","delta":{"stop_reason":"end_turn"}}), json!({"type":"message_stop"})].into_iter().map(event).collect(),
        };
        chunks.push((0, finish));
        let (url, _task) = server("text/event-stream", 0, chunks, true).await;
        let mut p = provider(url);
        p.kind = kind;
        let result = tokio::time::timeout(
            Duration::from_secs(4),
            p.respond(&[Message::text("user", "hello")], &[], |_| Ok(())),
        )
        .await
        .unwrap();
        assert_eq!(result.unwrap().message.text, "done", "{kind:?}");
    }
}

#[tokio::test]
async fn active_tool_arguments_finish_by_default_but_respect_an_explicit_generation_limit() {
    let arguments =
        json!({"path":"game.html","content":"distinct source line\n".repeat(4096)}).to_string();
    let mut chunks = vec![(
        0,
        event(
            json!({"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_large","function":{"name":"write_file","arguments":""}}]}}]}),
        ),
    )];
    for part in arguments.as_bytes().chunks(4096) {
        chunks.push((30, event(json!({"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":std::str::from_utf8(part).unwrap()}}]}}]}))));
    }
    chunks.push((
        0,
        format!(
            "{}data: [DONE]\n\n",
            event(json!({"choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}]}))
        ),
    ));
    for limited in [false, true] {
        let (url, _task) = server("text/event-stream", 0, chunks.clone(), true).await;
        let mut p = provider(url);
        if limited {
            p.generation_budget = Some(Duration::from_millis(250));
        } else {
            assert_eq!(p.generation_budget, None);
        }
        let result = respond_bounded(&p, &[], |_| Ok(())).await;
        if limited {
            assert!(
                result
                    .err()
                    .unwrap()
                    .to_string()
                    .contains("cumulative generation deadline")
            );
        } else {
            let calls = result.unwrap().message.calls;
            assert_eq!(calls.len(), 1);
            assert_eq!(calls[0].name, "write_file");
            assert_eq!(
                calls[0].arguments,
                serde_json::from_str::<Value>(&arguments).unwrap()
            );
        }
    }
}

#[tokio::test]
async fn silent_stream_fails_with_byte_idle_diagnostic() {
    let (url, _task) = server("text/event-stream", 0, vec![], true).await;
    let mut p = provider(url);
    p.timeouts.byte_idle = Duration::from_millis(40);
    let result = respond_bounded(&p, &[], |_| Ok(())).await;
    let error = result.err().unwrap().to_string();
    assert!(
        error.contains("stream byte idle timeout after 40 ms"),
        "{error}"
    );
}

#[tokio::test]
async fn idle_timeout_after_visible_text_never_replays_output() {
    let partial = event(json!({"choices":[{"index":0,"delta":{"content":"partial"}}]}));
    let (url, _task) = server("text/event-stream", 0, vec![(0, partial)], true).await;
    let mut p = provider(url);
    p.timeouts.byte_idle = Duration::from_millis(40);
    let mut shown = String::new();
    let result = respond_bounded(&p, &[], |text| {
        shown.push_str(text);
        Ok(())
    })
    .await;
    assert!(
        result
            .err()
            .unwrap()
            .to_string()
            .contains("stream byte idle")
    );
    assert_eq!(shown, "partial");
}

#[tokio::test]
async fn heartbeats_reset_byte_timer_but_do_not_hide_missing_events() {
    let (url, _task) = server(
        "text/event-stream",
        0,
        vec![(20, ": ping\n\n".into()); 30],
        true,
    )
    .await;
    let mut p = provider(url);
    p.timeouts.byte_idle = Duration::from_millis(100);
    p.timeouts.event_idle = Duration::from_millis(250);
    let result = respond_bounded(&p, &[], |_| Ok(())).await;
    let error = result.err().unwrap().to_string();
    assert!(
        error.contains("stream event idle timeout after 250 ms"),
        "{error}"
    );
}

#[tokio::test]
async fn stalled_partial_tool_call_never_becomes_executable() {
    let partial = event(
        json!({"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_1","function":{"name":"write_file","arguments":"{\"path\":"}}]}}]}),
    );
    let (url, _task) = server("text/event-stream", 0, vec![(0, partial)], true).await;
    let mut p = provider(url);
    p.timeouts.byte_idle = Duration::from_millis(40);
    let result = respond_bounded(&p, &[], |_| Ok(())).await;
    assert!(
        result
            .err()
            .unwrap()
            .to_string()
            .contains("stream byte idle")
    );
}

#[tokio::test]
async fn json_fallback_keeps_total_request_deadline() {
    let (url, _task) = server("application/json", 0, vec![(300, "{}".into())], false).await;
    let p = provider(url);
    let result = respond_bounded(&p, &[], |_| Ok(())).await;
    assert!(
        result
            .err()
            .unwrap()
            .to_string()
            .contains("non-streaming response timeout after 150 ms")
    );
}

#[tokio::test]
async fn header_timeout_still_retries_and_reports_phase() {
    let (url, _task) = server("text/event-stream", 80, vec![], false).await;
    let mut p = provider(url);
    p.timeouts.api = Duration::from_millis(30);
    let result = respond_bounded(&p, &[], |_| Ok(())).await;
    assert!(
        result
            .err()
            .unwrap()
            .to_string()
            .contains("response headers timeout after 30 ms")
    );
}

#[tokio::test]
async fn first_byte_retry_uses_full_api_window() {
    let finish = format!(
        "{}data: [DONE]\n\n",
        event(json!({"choices":[{"index":0,"delta":{"content":"done"},"finish_reason":"stop"}]}))
    );
    let (url, _task) = server("text/event-stream", 80, vec![(0, finish)], false).await;
    let mut p = provider(url);
    p.timeouts.first_byte = Some(Duration::from_millis(30));
    let result = respond_bounded(&p, &[], |_| Ok(())).await;
    assert_eq!(result.unwrap().message.text, "done");
}

#[test]
fn go_header_deadline_is_channel_specific_and_upload_allowance_is_bounded() {
    let go = reqwest::Url::parse("https://opencode.ai/zen/go/v1").unwrap();
    let defaults = Timeouts::from_lookup(&go, |_| None).unwrap();
    assert_eq!(defaults.headers(5*1024*1024), Duration::from_secs(90));
    assert_eq!(defaults.headers(100*1024*1024), Duration::from_secs(90));
    let custom = reqwest::Url::parse("https://proxy.example/v1").unwrap();
    assert_eq!(Timeouts::from_lookup(&custom, |_| None).unwrap().headers(0), Duration::from_secs(120));
    let explicit = Timeouts::from_lookup(&go, |name| (name == "CLAUDE_STREAM_FIRST_BYTE_TIMEOUT_MS").then(|| "240000".into())).unwrap();
    assert_eq!(explicit.headers(0), Duration::from_secs(240));
}
