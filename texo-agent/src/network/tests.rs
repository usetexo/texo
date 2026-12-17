use super::*;
use crate::{config::ProviderKind, protocol::Message};
use serde_json::Value;
use std::sync::{
    Arc, Mutex,
    atomic::{AtomicBool, AtomicUsize, Ordering},
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpListener,
};

#[derive(Default)]
struct State {
    online: AtomicBool,
    probes: AtomicUsize,
    requests: Mutex<Vec<Value>>,
}

async fn fixture(kind: ProviderKind) -> (Provider, Arc<State>, tokio::task::JoinHandle<()>) {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}/v1", listener.local_addr().unwrap());
    let state = Arc::new(State::default());
    let captured = state.clone();
    let server = tokio::spawn(async move {
        let mut clients = tokio::task::JoinSet::new();
        loop {
            let (mut socket, _) = listener.accept().await.unwrap();
            let state = captured.clone();
            clients.spawn(async move {
                let mut raw = vec![];
                let mut buffer = [0; 4096];
                let (end, headers, length) = loop {
                    let n = socket.read(&mut buffer).await.unwrap();
                    if n == 0 { return; }
                    raw.extend_from_slice(&buffer[..n]);
                    if let Some(end) = raw.windows(4).position(|v| v == b"\r\n\r\n") {
                        let headers = String::from_utf8_lossy(&raw[..end]).to_lowercase();
                        let length = headers.lines().find_map(|v| v.strip_prefix("content-length: "))
                            .unwrap_or("0").parse::<usize>().unwrap();
                        if raw.len() >= end + 4 + length { break (end + 4, headers, length); }
                    }
                };
                if headers.starts_with("head /v1 ") {
                    assert_eq!(length, 0);
                    assert!(!headers.contains("authorization") && !headers.contains("x-api-key"));
                    state.probes.fetch_add(1, Ordering::SeqCst);
                    if state.online.load(Ordering::SeqCst) {
                        socket.write_all(b"HTTP/1.1 405 Method Not Allowed\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").await.unwrap();
                    }
                    return;
                }
                let first = {
                    let mut requests = state.requests.lock().unwrap();
                    requests.push(serde_json::from_slice(&raw[end..end+length]).unwrap());
                    requests.len() == 1
                };
                if first {
                    let event = match kind {
                        ProviderKind::Openai => json!({"choices":[{"index":0,"delta":{"reasoning_content":"draft"}}]}),
                        ProviderKind::Anthropic => json!({"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":"draft"}}),
                        _ => json!({"type":"response.reasoning_summary_text.delta","delta":"draft"}),
                    };
                    let body = format!("data: {event}\n\n");
                    socket.write_all(format!("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len()+1024).as_bytes()).await.unwrap();
                } else {
                    let body = match kind {
                        ProviderKind::Openai => json!({"choices":[{"message":{"content":"recovered"},"finish_reason":"stop"}]}),
                        ProviderKind::Anthropic => json!({"content":[{"type":"text","text":"recovered"}],"stop_reason":"end_turn"}),
                        _ => json!({"status":"completed","output":[{"type":"message","status":"completed","content":[{"type":"output_text","text":"recovered"}]}]}),
                    }.to_string();
                    socket.write_all(format!("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len()).as_bytes()).await.unwrap();
                }
            });
        }
    });
    let mut provider = Provider::new("fixture-secret".into(), url, "fixture".into()).unwrap();
    provider.kind = kind;
    provider.network_recovery = Recovery {
        probe_timeout: Duration::from_millis(100),
        initial_delay: Duration::from_millis(10),
        max_delay: Duration::from_millis(20),
    };
    (provider, state, server)
}

async fn several_offline_probes(state: &State) {
    tokio::time::timeout(Duration::from_secs(2), async {
        while state.probes.load(Ordering::SeqCst) < 4 {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    })
    .await
    .unwrap();
    assert_eq!(
        state.requests.lock().unwrap().len(),
        1,
        "offline polling must not resend inference requests"
    );
}

#[tokio::test]
async fn all_protocols_wait_without_spending_attempts_then_resume_the_same_request() {
    for kind in [
        ProviderKind::Openai,
        ProviderKind::Anthropic,
        ProviderKind::OpenaiResponses,
    ] {
        let (provider, state, server) = fixture(kind).await;
        let events = Arc::new(Mutex::new(vec![]));
        let captured = events.clone();
        let generation = tokio::spawn(crate::progress::observe(
            move |kind, fields| {
                captured.lock().unwrap().push((kind.to_string(), fields));
                Ok(())
            },
            async move {
                provider
                    .respond(&[Message::text("user", "keep this request")], &[], |_| {
                        Ok(())
                    })
                    .await
            },
        ));
        several_offline_probes(&state).await;
        state.online.store(true, Ordering::SeqCst);
        let result = tokio::time::timeout(Duration::from_secs(2), generation)
            .await
            .unwrap()
            .unwrap()
            .unwrap();
        assert_eq!(result.message.text, "recovered");
        let requests = state.requests.lock().unwrap();
        assert_eq!(requests.len(), 2);
        assert_eq!(requests[0], requests[1]);
        let events = events.lock().unwrap();
        assert!(
            events
                .iter()
                .any(|(kind, v)| kind == "model_activity" && v["phase"] == "waiting_network")
        );
        assert!(
            events
                .iter()
                .any(|(kind, v)| kind == "model_activity" && v["phase"] == "retrying")
        );
        server.abort();
    }
}

#[tokio::test]
async fn cancelled_wait_does_not_restart_when_network_returns() {
    let (provider, state, server) = fixture(ProviderKind::Openai).await;
    let generation = tokio::spawn(async move { provider.respond(&[], &[], |_| Ok(())).await });
    several_offline_probes(&state).await;
    generation.abort();
    assert!(generation.await.err().unwrap().is_cancelled());
    state.online.store(true, Ordering::SeqCst);
    let probes = state.probes.load(Ordering::SeqCst);
    tokio::time::sleep(Duration::from_millis(100)).await;
    assert_eq!(state.requests.lock().unwrap().len(), 1);
    assert_eq!(state.probes.load(Ordering::SeqCst), probes);
    server.abort();
}
