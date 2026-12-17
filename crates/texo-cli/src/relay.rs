//!
//!
//!
//!
//!
//! ```text
//! ```
//!
//!
//!

use std::collections::HashMap;
use std::path::PathBuf;
use std::time::Duration;

use anyhow::{Context, Result, bail};
use futures_util::{SinkExt, StreamExt};
use serde::{Deserialize, Serialize};
use tokio::sync::mpsc;
use tokio::io::{AsyncRead, AsyncWrite};
use tokio::time::{Instant, timeout};
use tokio_tungstenite::tungstenite::client::IntoClientRequest;
use tokio_tungstenite::tungstenite::Message;

const T_OPEN: u8 = 0x01;
const T_DATA: u8 = 0x02;
const T_CLOSE: u8 = 0x03;

///
const READ_CHUNK: usize = 32 * 1024;

const BACKOFF_MIN: Duration = Duration::from_secs(2);
const BACKOFF_MAX: Duration = Duration::from_secs(60);

const PING_EVERY: Duration = Duration::from_secs(20);
const IDLE_TIMEOUT: Duration = Duration::from_secs(60);
const WRITE_TIMEOUT: Duration = Duration::from_secs(10);
const CHANNEL_TIMEOUT: Duration = Duration::from_secs(5);

#[derive(Serialize, Deserialize, Clone)]
pub struct Config {
    pub server: String,
    pub name: String,
    ///
    pub token: String,
    ///
    pub key: String,
}

pub fn config_path() -> PathBuf {
    texo_proto::paths::root().join("relay.json")
}

pub fn load() -> Result<Config> {
    let path = config_path();
    let bytes = std::fs::read(&path).with_context(|| {
        format!(
            "Cannot read {}. First obtain a relay token on a device signed in to your sync account, \
             then save {{\"server\":…,\"name\":…,\"token\":…}} here",
            path.display()
        )
    })?;
    let config: Config = serde_json::from_slice(&bytes).context("Cannot decrypt relay.json")?;
    validate(&config)?;
    Ok(config)
}

///
fn validate(c: &Config) -> Result<()> {
    let url = reqwest::Url::parse(&c.server).context("Relay address is not a valid URL")?;
    let local = matches!(url.host_str(), Some("127.0.0.1" | "localhost" | "::1"));
    if !(url.scheme() == "https" || (url.scheme() == "http" && local)) {
        bail!("Relay URL must use HTTPS (http://127.0.0.1 is allowed for local debugging)");
    }
    if !url.username().is_empty() || url.password().is_some() || url.query().is_some() {
        bail!("Relay URL must not contain credentials or query parameters");
    }
    if c.name.is_empty() || c.token.is_empty() {
        bail!("name and token in relay.json must not be empty");
    }
    if channel_key(c)?.len() != 32 {
        bail!("key in relay.json must be 32 bytes encoded as base64");
    }
    Ok(())
}

fn channel_key(c: &Config) -> Result<Vec<u8>> {
    use base64::Engine as _;
    base64::engine::general_purpose::STANDARD
        .decode(c.key.trim())
        .map_err(|_| anyhow::anyhow!("key in relay.json is not valid base64"))
}

///
pub async fn run(config: Config) -> Result<()> {
    let sessions = std::sync::Arc::new(crate::multipath::HostSessions::default());
    run_with_sessions(config, sessions).await
}

/// Unified account uplink: shares one `HostSessions` registry across the relay
/// uplink (Relay + WebRTC P2P) and the virtual-network TCP 48771 gateway so
/// multipath clients can seamlessly upgrade/fallback between all three carriers.
pub async fn run_unified(config: Config) -> Result<()> {
    validate(&config)?;
    let sessions = std::sync::Arc::new(crate::multipath::HostSessions::shared());
    let _network = crate::p2p::AbortTask(tokio::spawn({
        let sessions = sessions.clone();
        async move {
            crate::network::supervise_with_sessions(sessions).await;
            Ok(())
        }
    }));
    run_with_sessions(config, sessions).await
}

async fn run_with_sessions(
    config: Config,
    sessions: std::sync::Arc<crate::multipath::HostSessions>,
) -> Result<()> {
    validate(&config)?;
    println!("Connecting {} to {} (build {})", config.name, config.server, texo_proto::BUILD_SHA);
    let mut backoff = BACKOFF_MIN;
    loop {
        let started = std::time::Instant::now();
        match connect_once(&config, sessions.clone()).await {
            Ok(()) => eprintln!("Relay connection closed; preparing to reconnect"),
            Err(e) => eprintln!("Relay connection lost: {e:#}"),
        }
        if started.elapsed() > Duration::from_secs(60) {
            backoff = BACKOFF_MIN;
        }
        eprintln!("Reconnecting to relay in {} seconds", backoff.as_secs());
        tokio::time::sleep(backoff).await;
        backoff = (backoff * 2).min(BACKOFF_MAX);
    }
}

async fn connect_once(config: &Config, sessions: std::sync::Arc<crate::multipath::HostSessions>) -> Result<()> {
    let mut url = reqwest::Url::parse(&config.server)?;
    let path = format!("{}/v1/relay/host", url.path().trim_end_matches('/'));
    url.set_path(&path);
    url.set_query(Some(&format!("name={}", config.name)));
    let scheme = if url.scheme() == "https" { "wss" } else { "ws" };
    url.set_scheme(scheme)
        .map_err(|_| anyhow::anyhow!("Cannot convert relay URL to WebSocket URL"))?;

    let mut request = url.as_str().into_client_request()?;
    request.headers_mut().insert(
        "Authorization",
        format!("Bearer {}", config.token).parse()?,
    );
    let (socket, _) = tokio::time::timeout(
        Duration::from_secs(20),
        tokio_tungstenite::connect_async(request),
    )
    .await
    .context("Timed out connecting to relay")??;

    eprintln!("{} connected to relay (build {})", config.name, texo_proto::BUILD_SHA);
    pump_with_stun(socket, channel_key(config)?, crate::p2p::stun_servers(&config.server), sessions).await
}

#[cfg(test)]
async fn pump<S>(socket: tokio_tungstenite::WebSocketStream<S>, key: Vec<u8>) -> Result<()>
where S: AsyncRead + AsyncWrite + Unpin {
    pump_with_stun(socket, key, Vec::new(), std::sync::Arc::new(crate::multipath::HostSessions::default())).await
}

async fn pump_with_stun<S>(socket: tokio_tungstenite::WebSocketStream<S>, key: Vec<u8>, stun: Vec<String>, sessions: std::sync::Arc<crate::multipath::HostSessions>) -> Result<()>
where S: AsyncRead + AsyncWrite + Unpin {
    let (mut sink, mut source) = socket.split();
    let (out, mut outbox) = mpsc::channel::<Vec<u8>>(256);
    let mut channels: HashMap<u32, mpsc::Sender<Vec<u8>>> = HashMap::new();
    let mut tasks = tokio::task::JoinSet::new();
    let mut last_received = Instant::now();
    let mut ping = tokio::time::interval_at(Instant::now() + PING_EVERY, PING_EVERY);
    ping.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);

    loop {
        if last_received.elapsed() >= IDLE_TIMEOUT {
            bail!("Relay has not responded for {} seconds; reconnecting", IDLE_TIMEOUT.as_secs());
        }
        tokio::select! {
            _ = tokio::time::sleep_until(last_received + IDLE_TIMEOUT) => {
                bail!("Relay has not responded for {} seconds; reconnecting", IDLE_TIMEOUT.as_secs());
            }
            _ = ping.tick() => {
                send_frame(&mut sink, Message::Ping(Vec::new())).await?;
            }
            Some(finished) = tasks.join_next(), if !tasks.is_empty() => {
                if let Ok(chan) = finished { channels.remove(&chan); }
            }
            Some(bytes) = outbox.recv() => {
                send_frame(&mut sink, Message::Binary(bytes.into())).await?;
            }
            incoming = source.next() => {
                let Some(message) = incoming else { return Ok(()) };
                last_received = Instant::now();
                match message? {
                    Message::Binary(bytes) => {
                        if bytes.len() < 5 { continue; }
                        let chan = u32::from_be_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]);
                        let tag = bytes[4];
                        let payload = &bytes[5..];
                        match tag {
                            T_OPEN => {
                                let (to_ssh, from_relay) = mpsc::channel::<Vec<u8>>(64);
                                channels.insert(chan, to_ssh);
                                let out = out.clone();
                                let key = key.clone();
                                let stun = stun.clone();
                                let sessions = sessions.clone();
                                tasks.spawn(async move {
                                    if let Err(e) = one_channel(chan, &key, from_relay, &out, stun, sessions).await {
                                        tracing::debug!("Channel {chan} closed: {e:#}");
                                    }
                                    let _ = out.send(frame(chan, T_CLOSE, &[])).await;
                                    chan
                                });
                            }
                            T_DATA => {
                                if let Some(tx) = channels.get(&chan) {
                                    if !deliver(tx, payload.to_vec()).await {
                                        channels.remove(&chan);
                                        send_frame(&mut sink, Message::Binary(frame(chan, T_CLOSE, &[]))).await?;
                                    }
                                }
                            }
                            T_CLOSE => { channels.remove(&chan); }
                            _ => {}
                        }
                    }
                    Message::Ping(p) => send_frame(&mut sink, Message::Pong(p)).await?,
                    Message::Pong(_) => {}
                    Message::Close(_) => return Ok(()),
                    _ => {}
                }
            }
        }
    }
}

async fn send_frame<S>(sink: &mut S, message: Message) -> Result<()>
where S: futures_util::Sink<Message, Error = tokio_tungstenite::tungstenite::Error> + Unpin {
    timeout(WRITE_TIMEOUT, sink.send(message)).await.context("Relay write timed out")??;
    Ok(())
}

async fn deliver(tx: &mpsc::Sender<Vec<u8>>, bytes: Vec<u8>) -> bool {
    matches!(timeout(CHANNEL_TIMEOUT, tx.send(bytes)).await, Ok(Ok(())))
}

///
///
async fn one_channel(
    chan: u32,
    key: &[u8],
    mut from_relay: mpsc::Receiver<Vec<u8>>,
    out: &mpsc::Sender<Vec<u8>>,
    stun: Vec<String>,
    sessions: std::sync::Arc<crate::multipath::HostSessions>,
) -> Result<()> {
    use crate::relay_crypto::{EPOCH_LEN, Session};

    let mut acc: Vec<u8> = Vec::new();
    while acc.len() < EPOCH_LEN {
        let Some(bytes) = from_relay.recv().await else {
            bail!("Client disconnected before completing handshake");
        };
        acc.extend_from_slice(&bytes);
    }
    let mut channel_key = [0u8; 32];
    channel_key.copy_from_slice(&key[..32]);
    let (mut sealer, mut opener) = Session::new(&channel_key, &acc[..EPOCH_LEN], false).split();
    acc.drain(..EPOCH_LEN);

    //
    let (mut to_serve, serve_in) = tokio::io::duplex(64 * 1024);
    let (mut from_serve, serve_out) = tokio::io::duplex(64 * 1024);

    tokio::spawn(async move {
        let _ = crate::p2p::serve_relay_with_sessions(serve_in, serve_out, stun, Some(sessions)).await;
    });

    let to_client = async {
        let mut buf = vec![0u8; READ_CHUNK];
        loop {
            let n = tokio::io::AsyncReadExt::read(&mut from_serve, &mut buf).await?;
            if n == 0 {
                return Ok::<(), anyhow::Error>(());
            }
            out.send(frame(chan, T_DATA, &sealer.seal(&buf[..n])?))
                .await
                .map_err(|_| anyhow::anyhow!("Relay connection lost"))?;
        }
    };

    let to_serve_task = async {
        loop {
            while let Some((plain, used)) = opener.open(&acc)? {
                acc.drain(..used);
                tokio::io::AsyncWriteExt::write_all(&mut to_serve, &plain).await?;
                tokio::io::AsyncWriteExt::flush(&mut to_serve).await?;
            }
            let Some(bytes) = from_relay.recv().await else {
                return Ok::<(), anyhow::Error>(());
            };
            acc.extend_from_slice(&bytes);
        }
    };

    tokio::select! {
        r = to_client => r,
        r = to_serve_task => r,
    }
}

fn frame(chan: u32, tag: u8, payload: &[u8]) -> Vec<u8> {
    let mut v = Vec::with_capacity(5 + payload.len());
    v.extend_from_slice(&chan.to_be_bytes());
    v.push(tag);
    v.extend_from_slice(payload);
    v
}

#[cfg(test)]
mod tests {
    use super::*;
    use base64::Engine as _;

    async fn sockets(capacity: usize) -> (
        tokio_tungstenite::WebSocketStream<tokio::io::DuplexStream>,
        tokio_tungstenite::WebSocketStream<tokio::io::DuplexStream>,
    ) {
        use tokio_tungstenite::{WebSocketStream, tungstenite::protocol::Role};
        let (client, server) = tokio::io::duplex(capacity);
        (
            WebSocketStream::from_raw_socket(client, Role::Client, None).await,
            WebSocketStream::from_raw_socket(server, Role::Server, None).await,
        )
    }

    #[tokio::test(start_paused = true)]
    async fn a_silent_but_open_connection_times_out_instead_of_staying_offline_forever() {
        let (client, _blackhole) = sockets(64 * 1024).await;
        let task = tokio::spawn(pump(client, vec![7; 32]));
        tokio::task::yield_now().await;
        tokio::time::advance(IDLE_TIMEOUT + Duration::from_secs(1)).await;
        let error = task.await.unwrap().unwrap_err().to_string();
        assert!(error.contains("not responded"), "{error}");
    }

    #[tokio::test(start_paused = true)]
    async fn heartbeats_keep_an_idle_but_healthy_connection_alive() {
        let (client, mut server) = sockets(64 * 1024).await;
        let task = tokio::spawn(pump(client, vec![7; 32]));
        tokio::task::yield_now().await;
        for _ in 0..10 {
            tokio::time::advance(PING_EVERY).await;
            assert!(matches!(server.next().await.unwrap().unwrap(), Message::Ping(_)));
            server.send(Message::Pong(Vec::new())).await.unwrap();
            tokio::task::yield_now().await;
            assert!(!task.is_finished());
        }
        server.close(None).await.unwrap();
        assert!(task.await.unwrap().is_ok());
    }

    #[tokio::test(start_paused = true)]
    async fn an_unwritable_connection_does_not_hide_the_disconnect() {
        let (client, _blackhole) = sockets(1).await;
        let task = tokio::spawn(pump(client, vec![7; 32]));
        tokio::task::yield_now().await;
        tokio::time::advance(PING_EVERY).await;
        tokio::task::yield_now().await;
        tokio::time::advance(WRITE_TIMEOUT + Duration::from_secs(1)).await;
        let error = task.await.unwrap().unwrap_err().to_string();
        assert!(error.contains("Relay write timed out"), "{error}");
    }

    #[tokio::test(start_paused = true)]
    async fn a_blocked_session_cannot_hold_the_uplink_forever() {
        let (tx, mut rx) = mpsc::channel(1);
        tx.send(vec![1]).await.unwrap();
        let blocked = tokio::spawn(async move { deliver(&tx, vec![2]).await });
        tokio::task::yield_now().await;
        tokio::time::advance(CHANNEL_TIMEOUT).await;
        assert!(!blocked.await.unwrap());
        assert_eq!(rx.recv().await, Some(vec![1]));
        assert_eq!(rx.recv().await, None);
        let (tx, mut rx) = mpsc::channel(1);
        assert!(deliver(&tx, vec![3]).await);
        assert_eq!(rx.recv().await, Some(vec![3]));
    }

    #[test]
    fn frames_match_the_relays_format() {
        let bytes = frame(258, T_DATA, b"hi");
        assert_eq!(&bytes[..4], &258u32.to_be_bytes());
        assert_eq!(bytes[4], T_DATA);
        assert_eq!(&bytes[5..], b"hi");
    }

    #[test]
    fn plain_http_is_only_allowed_on_loopback() {
        let make = |server: &str| Config {
            server: server.into(),
            name: "core".into(),
            token: "t".into(),
            key: base64::engine::general_purpose::STANDARD.encode([1u8; 32]),
        };
        assert!(validate(&make("https://sync.example.org/sync")).is_ok());
        assert!(validate(&make("http://127.0.0.1:8080")).is_ok());
        assert!(validate(&make("http://sync.example.org/sync")).is_err());
        assert!(validate(&make("https://u:p@host/sync")).is_err());
        assert!(validate(&make("https://host/sync?token=x")).is_err());
        assert!(validate(&make("不是个地址")).is_err());
    }

    #[test]
    fn an_empty_name_or_token_is_refused_before_we_dial() {
        let mut c = Config {
            server: "https://h/sync".into(),
            name: String::new(),
            token: "t".into(),
            key: base64::engine::general_purpose::STANDARD.encode([1u8; 32]),
        };
        assert!(validate(&c).is_err());
        c.name = "core".into();
        c.token = String::new();
        assert!(validate(&c).is_err());
    }

    ///
    #[test]
    fn a_message_stays_under_the_relays_message_limit() {
        use crate::relay_crypto::EPOCH_LEN;
        assert!(READ_CHUNK + 16 + 4 + 5 < 1024 * 1024);
        assert!(EPOCH_LEN + 5 < 1024 * 1024);
    }
}
