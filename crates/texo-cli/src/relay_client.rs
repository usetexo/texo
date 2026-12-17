//! Desktop relay transport. The encrypted stream carries the same stdio frames as SSH.

use std::collections::HashMap;
use std::time::Duration;

use anyhow::{Context, Result, bail};
use base64::Engine as _;
use futures_util::{SinkExt, StreamExt};
use serde::Deserialize;
use tokio::io::{AsyncReadExt, AsyncWrite, AsyncWriteExt, DuplexStream};
use tokio_tungstenite::tungstenite::{Error as WebSocketError, Message, client::IntoClientRequest};

use crate::relay_crypto::{EPOCH_LEN, MAX_RECORD, Session};

#[derive(Clone, Deserialize)]
pub struct Access {
    pub server: String,
    pub token: String,
    pub keys: HashMap<String, String>,
}

struct Connection {
    stream: DuplexStream,
    task: tokio::task::JoinHandle<Result<()>>,
    transport: &'static str,
    _peer: Option<crate::p2p::Peer>,
}

impl Drop for Connection {
    fn drop(&mut self) {
        self.task.abort();
    }
}

async fn connect(access: Access, name: &str) -> Result<Connection> {
    let key = access_key(&access, name)?;
    connect_keyed(access, name, key).await
}

fn access_key(access: &Access, name: &str) -> Result<[u8; 32]> {
    texo_proto::validate_remote_name(name).map_err(anyhow::Error::msg)?;
    base64::engine::general_purpose::STANDARD
        .decode(
            access
                .keys
                .get(name)
                .context("Relay authorization has not synced to this machine; sync your account first")?,
        )?
        .try_into()
        .map_err(|_| anyhow::anyhow!("Invalid relay channel key length"))
}

async fn connect_keyed(access: Access, name: &str, key: [u8; 32]) -> Result<Connection> {
    let mut url = reqwest::Url::parse(&access.server)?;
    let local = matches!(url.host_str(), Some("127.0.0.1" | "localhost" | "::1"));
    if !(url.scheme() == "https" || local && url.scheme() == "http")
        || !url.username().is_empty()
        || url.password().is_some()
        || url.query().is_some()
    {
        bail!("Relay URL must use HTTPS and contain no credentials");
    }
    url.set_path(&format!(
        "{}/v1/relay/connect",
        url.path().trim_end_matches('/')
    ));
    url.query_pairs_mut().append_pair("name", name);
    let scheme = if url.scheme() == "https" { "wss" } else { "ws" };
    url.set_scheme(scheme)
        .map_err(|_| anyhow::anyhow!("Invalid relay URL"))?;
    let mut request = url.as_str().into_client_request()?;
    request
        .headers_mut()
        .insert("Authorization", format!("Bearer {}", access.token).parse()?);
    let mut socket = tokio::time::timeout(Duration::from_secs(20), connect_with_retry(request))
        .await
        .context("Timed out connecting to relay")?
        .map_err(|e| match &e {
            tokio_tungstenite::tungstenite::Error::Http(response) => {
                match response.status().as_u16() {
                    401 => AuthExpired.into(),
                    404 => {
                        anyhow::anyhow!(
                            "{name} is not connected to the relay; open texo on that machine and sign in to the sync account"
                        )
                    }
                    _ => anyhow::anyhow!("Relay connection failed: HTTP {}", response.status()),
                }
            }
            _ => anyhow::anyhow!("Relay connection failed: {e}"),
        })?;
    let epoch: [u8; EPOCH_LEN] = rand::random();
    socket.send(Message::Binary(epoch.to_vec())).await?;
    let (mut seal, mut open) = Session::new(&key, &epoch, true).split();
    let (stream, wire) = tokio::io::duplex(256 * 1024);
    let (mut read, mut write) = tokio::io::split(wire);
    let task = tokio::spawn(async move {
        let (mut sink, mut source) = socket.split();
        let (pongs, mut pong) = tokio::sync::mpsc::channel(8);
        let (seen, last_seen) = tokio::sync::watch::channel(tokio::time::Instant::now());
        // Poll both directions independently: backpressure on a large output must
        // not prevent keyboard input (or the peer's reads) from making progress.
        let incoming = async {
            let mut pending = Vec::new();
            loop {
                let message = source.next().await.context("Relay connection closed")??;
                seen.send_replace(tokio::time::Instant::now());
                match message {
                    Message::Binary(data) => {
                        if pending.len() + data.len() > MAX_RECORD + 20 {
                            bail!("Relay record exceeds the limit");
                        }
                        pending.extend_from_slice(&data);
                        while let Some((plain, used)) = open.open(&pending)? {
                            pending.drain(..used);
                            tokio::time::timeout(Duration::from_secs(10), write.write_all(&plain))
                                .await
                                .context("Relay client reader fell behind")??;
                        }
                    }
                    Message::Ping(data) => {
                        tokio::time::timeout(Duration::from_secs(10), pongs.send(data))
                            .await
                            .context("Relay heartbeat queue timed out")??;
                    }
                    Message::Pong(_) => {}
                    Message::Close(_) => bail!("Remote relay connection closed"),
                    _ => bail!("Relay returned a non-binary message"),
                }
            }
        };
        let outgoing = async {
            let mut bytes = vec![0; 32 * 1024];
            let mut ping = tokio::time::interval(Duration::from_secs(20));
            ping.tick().await;
            loop {
                let message = tokio::select! {
                    read = read.read(&mut bytes) => {
                        let n = read?;
                        if n == 0 { return Ok::<(), anyhow::Error>(()); }
                        Message::Binary(seal.seal(&bytes[..n])?)
                    }
                    Some(data) = pong.recv() => Message::Pong(data),
                    _ = ping.tick() => {
                        if last_seen.borrow().elapsed() > Duration::from_secs(60) { bail!("Relay connection timed out"); }
                        Message::Ping(Vec::new())
                    }
                };
                tokio::time::timeout(Duration::from_secs(10), sink.send(message))
                    .await
                    .context("Relay write timed out")??;
            }
        };
        tokio::select! {
            result = incoming => result,
            result = outgoing => result,
        }
    });
    Ok(Connection {
        stream,
        task,
        transport: "relay",
        _peer: None,
    })
}

/// Retry only the WebSocket handshake, before sending the encryption epoch or
/// any remote request. An interrupted installation must never be replayed.
async fn connect_with_retry(
    request: tokio_tungstenite::tungstenite::handshake::client::Request,
) -> std::result::Result<
    tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>,
    WebSocketError,
> {
    for attempt in 0..3 {
        match tokio_tungstenite::connect_async(request.clone()).await {
            Ok((socket, _)) => return Ok(socket),
            Err(error) if attempt < 2 && retryable_handshake_error(&error) => {
                eprintln!("Relay handshake temporarily failed; retrying ({}/3)", attempt + 2);
                tokio::time::sleep(Duration::from_millis(if attempt == 0 { 250 } else { 750 }))
                    .await;
            }
            Err(error) => return Err(error),
        }
    }
    unreachable!("the final handshake attempt always returns")
}

fn retryable_handshake_error(error: &WebSocketError) -> bool {
    use std::io::ErrorKind;
    use tokio_tungstenite::tungstenite::error::ProtocolError;
    match error {
        WebSocketError::Io(error) => matches!(
            error.kind(),
            ErrorKind::UnexpectedEof
                | ErrorKind::ConnectionReset
                | ErrorKind::ConnectionAborted
                | ErrorKind::BrokenPipe
                | ErrorKind::TimedOut
                | ErrorKind::Interrupted
        ),
        WebSocketError::Protocol(
            ProtocolError::HandshakeIncomplete | ProtocolError::ResetWithoutClosingHandshake,
        ) => true,
        WebSocketError::Http(response) => matches!(response.status().as_u16(), 502 | 503 | 504),
        _ => false,
    }
}

async fn signal(
    stream: &mut DuplexStream,
    path: &str,
    body: Option<String>,
) -> Result<(u16, Vec<u8>)> {
    signal_with_attempt(stream, path, body, None).await
}

async fn signal_with_attempt(
    stream: &mut DuplexStream,
    path: &str,
    body: Option<String>,
    attempt: Option<usize>,
) -> Result<(u16, Vec<u8>)> {
    let mut request = serde_json::json!({
        "op": if body.is_some() { "post" } else { "get" }, "path":path, "body":body
    });
    if let Some(attempt) = attempt {
        request["stun_attempt"] = attempt.into();
    }
    exchange(stream, request).await
}

async fn exchange(stream: &mut DuplexStream, request: serde_json::Value) -> Result<(u16, Vec<u8>)> {
    use texo_proto::stdio::*;
    let request = serde_json::to_vec(&request)?;
    stream.write_all(&encode(u32::MAX, T_REQ, &request)).await?;
    let (id, tag, bytes) = read_frame(stream).await?;
    if id != u32::MAX
        || tag != T_RES
        || bytes.len() < 2
        || bytes.len() > crate::p2p::SIGNAL_LIMIT + 2
    {
        bail!("Invalid P2P negotiation response");
    }
    Ok((
        u16::from_be_bytes(bytes[..2].try_into()?),
        bytes[2..].to_vec(),
    ))
}

impl Connection {
    fn carrier(mut self) -> crate::multipath::Carrier {
        let (unused, _) = tokio::io::duplex(1);
        let stream = std::mem::replace(&mut self.stream, unused);
        crate::multipath::Carrier::new(stream, self)
    }
}

#[derive(Debug)]
struct AuthExpired;
impl std::fmt::Display for AuthExpired {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("Sync account expired; sign in again")
    }
}
impl std::error::Error for AuthExpired {}

#[derive(Debug)]
struct SessionGone;
impl std::fmt::Display for SessionGone {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("Remote logical session expired or Core restarted; reconnect")
    }
}
impl std::error::Error for SessionGone {}

async fn multipath_capabilities(connection: &mut Connection) -> Result<bool> {
    let (status, body) = signal(&mut connection.stream, "/p2p/capabilities", None).await?;
    Ok(status == 200 && serde_json::from_slice::<serde_json::Value>(&body)?["multipath"] == 1)
}
async fn session_signal(
    connection: &mut Connection,
    path: &str,
    secret: Option<&str>,
) -> Result<serde_json::Value> {
    let (status, body) = exchange(
        &mut connection.stream,
        serde_json::json!({"op":"post", "path":path, "session":secret}),
    )
    .await?;
    if status == 410 {
        return Err(SessionGone.into());
    }
    if status != 200 {
        bail!("Continuous connection negotiation rejected: {status}");
    }
    Ok(serde_json::from_slice(&body)?)
}

async fn network_connection(
    access: &Access,
    name: &str,
) -> Result<Option<Connection>> {
    let Some((stream, task)) = crate::network::connect(name, access).await? else {
        return Ok(None);
    };
    Ok(Some(Connection {
        stream,
        task,
        transport: "network",
        _peer: None,
    }))
}

const ACCOUNT_NETWORK_HEDGE_DELAY: Duration = Duration::from_millis(1000);
const ACCOUNT_NETWORK_DIAL_TIMEOUT: Duration = Duration::from_secs(8);
const ACCOUNT_RELAY_DIAL_TIMEOUT: Duration = Duration::from_secs(40);
const NETWORK_SETTLE_DELAY: Duration = Duration::from_secs(5);
const NETWORK_UPGRADE_BACKOFF_MIN: Duration = Duration::from_secs(2);
const NETWORK_UPGRADE_BACKOFF_MAX: Duration = Duration::from_secs(30);

/// Account tunnel dialing mirrors Android `ServerConnections.kt::preferAccountNetwork`:
/// the virtual network is attempted first and the relay is hedged after 1 s (or
/// immediately if the virtual network is absent / explicitly refused). When the
/// host advertises `shared_sessions: 1`, both initial winners hand off to the
/// same unified multipath manager that upgrades to `Network`, rescues via
/// `Relay` on demand, and retires idle `Relay`/`Direct` once `Network` settles.
async fn resilient(access: Access, name: &str, relay_only: bool) -> Result<Connection> {
    let allow_direct = !relay_only && std::env::var_os("TEXO_RELAY_ONLY").is_none();
    let network_access = access.clone();
    let network_name = name.to_owned();
    let relay_access = access;
    let relay_name = name.to_owned();
    prefer_account_network(
        allow_direct,
        ACCOUNT_NETWORK_HEDGE_DELAY,
        ACCOUNT_NETWORK_DIAL_TIMEOUT,
        ACCOUNT_RELAY_DIAL_TIMEOUT,
        move || resilient_network(network_access, network_name),
        move || resilient_relay(relay_access, relay_name, allow_direct),
    )
    .await
}

async fn resilient_network(access: Access, name: String) -> Result<Option<Connection>> {
    let Some(connection) = network_connection(&access, &name).await? else {
        return Ok(None);
    };
    network_session_with_access(connection, access, name)
        .await
        .map(Some)
}

async fn resilient_relay(access: Access, name: String, allow_direct: bool) -> Result<Connection> {
    let mut relay = connect(access.clone(), &name).await?;
    let supported =
        tokio::time::timeout(Duration::from_secs(8), multipath_capabilities(&mut relay)).await;
    match supported {
        Ok(Ok(true)) => {}
        // A complete legacy response leaves this authenticated stream usable.
        Ok(Ok(false)) => return Ok(relay),
        // A failed probe can have consumed only part of a frame. Never hand
        // those leftover signaling bytes to the application reader.
        _ => {
            drop(relay);
            return connect(access, &name).await;
        }
    }
    let response = tokio::time::timeout(
        Duration::from_secs(8),
        session_signal(&mut relay, "/transport/open", None),
    )
    .await??;
    let secret = response["session"]
        .as_str()
        .filter(|s| s.len() == 43)
        .context("Invalid logical connection credentials")?
        .to_owned();
    let shared = response["shared_sessions"] == 1;
    let (stream, control, status, actor) =
        crate::multipath::start(Some((crate::multipath::Kind::Relay, relay.carrier())), true);
    let mut actor = crate::p2p::AbortTask(actor);
    let task = tokio::spawn(async move {
        tokio::select! {
            result = &mut actor.0 => result.context("Continuous connection task exited")?,
            result = maintain_paths(
                access,
                name,
                secret,
                control,
                status,
                allow_direct && shared,
                true,
                allow_direct,
            ) => result,
        }
    });
    Ok(Connection {
        stream,
        task,
        transport: "multipath",
        _peer: None,
    })
}

async fn await_optional<F: std::future::Future + Unpin>(slot: &mut Option<F>) -> F::Output {
    match slot.as_mut() {
        Some(fut) => fut.await,
        None => std::future::pending().await,
    }
}

async fn prefer_account_network<FN, FutN, FR, FutR>(
    allow_network: bool,
    relay_delay: Duration,
    network_timeout: Duration,
    relay_timeout: Duration,
    network: FN,
    relay: FR,
) -> Result<Connection>
where
    FN: FnOnce() -> FutN,
    FutN: std::future::Future<Output = Result<Option<Connection>>>,
    FR: FnOnce() -> FutR,
    FutR: std::future::Future<Output = Result<Connection>>,
{
    if !allow_network {
        return tokio::time::timeout(relay_timeout, relay())
            .await
            .context("Timed out establishing relay connection")?;
    }
    let mut network_fut = Some(Box::pin(tokio::time::timeout(network_timeout, network())));
    let mut relay_factory = Some(relay);
    let mut relay_fut = None;
    let mut network_error: Option<anyhow::Error> = None;
    let mut relay_error: Option<anyhow::Error> = None;
    let hedge_sleep = tokio::time::sleep(relay_delay);
    tokio::pin!(hedge_sleep);
    let mut hedge_armed = !relay_delay.is_zero();

    if relay_delay.is_zero() {
        let start = relay_factory.take().expect("relay factory available");
        relay_fut = Some(Box::pin(tokio::time::timeout(relay_timeout, start())));
    }

    loop {
        if relay_fut.is_none() && relay_factory.is_some() && network_fut.is_none() {
            let start = relay_factory.take().expect("relay factory available");
            relay_fut = Some(Box::pin(tokio::time::timeout(relay_timeout, start())));
            hedge_armed = false;
        }
        if network_fut.is_none() && relay_fut.is_none() {
            return Err(relay_error
                .or(network_error)
                .unwrap_or_else(|| anyhow::anyhow!("Account connection temporarily unavailable")));
        }
        tokio::select! {
            biased;
            result = await_optional(&mut network_fut), if network_fut.is_some() => {
                network_fut = None;
                match result {
                    Ok(Ok(Some(connection))) => return Ok(connection),
                    Ok(Ok(None)) => {}
                    Ok(Err(error)) => {
                        tracing::debug!("Virtual network primary tunnel temporarily unavailable: {error:#}");
                        network_error = Some(error);
                    }
                    Err(_) => {
                        tracing::debug!("Timed out establishing virtual network primary tunnel");
                        network_error = Some(anyhow::anyhow!("Timed out establishing virtual network connection"));
                    }
                }
                hedge_armed = false;
            }
            result = await_optional(&mut relay_fut), if relay_fut.is_some() => {
                relay_fut = None;
                match result {
                    Ok(Ok(connection)) => return Ok(connection),
                    Ok(Err(error)) => {
                        relay_error = Some(error);
                    }
                    Err(_) => {
                        relay_error = Some(anyhow::anyhow!("Timed out establishing relay connection"));
                    }
                }
            }
            _ = &mut hedge_sleep, if hedge_armed && relay_fut.is_none() && relay_factory.is_some() => {
                hedge_armed = false;
                let start = relay_factory.take().expect("relay factory available");
                relay_fut = Some(Box::pin(tokio::time::timeout(relay_timeout, start())));
            }
        }
    }
}

/// Long-lived virtual-network streams retain their logical endpoint through a
/// TCP replacement. Legacy gateways answer 404 and continue on this same socket.
/// When the host advertises `shared_sessions: 1`, the session uses the unified
/// multipath manager so relay can rescue a virtual-network outage and hand back
/// seamlessly once Tailscale recovers.
async fn network_session_with_access(
    mut connection: Connection,
    access: Access,
    name: String,
) -> Result<Connection> {
    let (status, body) = tokio::time::timeout(
        Duration::from_secs(5),
        exchange(
            &mut connection.stream,
            serde_json::json!({"op":"post","path":"/transport/open"}),
        ),
    )
    .await??;
    if matches!(status, 404 | 405) {
        return Ok(connection);
    }
    if status != 200 {
        bail!("Virtual network continuous connection rejected: HTTP {status}");
    }
    let response: serde_json::Value = serde_json::from_slice(&body)?;
    let secret = response["session"]
        .as_str()
        .filter(|s| s.len() == 43)
        .context("Invalid virtual network session credentials")?
        .to_owned();
    if response["version"] != 1 {
        bail!("Unsupported virtual network continuous connection version");
    }
    let shared = response["shared_sessions"] == 1;
    let (stream, control, status, actor) = crate::multipath::start(
        Some((crate::multipath::Kind::Network, connection.carrier())),
        true,
    );
    let mut actor = crate::p2p::AbortTask(actor);
    let task = tokio::spawn(async move {
        tokio::select! {
            result = &mut actor.0 => result.context("Virtual network logical connection exited")?,
            result = maintain_paths(
                access,
                name,
                secret,
                control,
                status,
                true,
                shared,
                shared,
            ) => result,
        }
    });
    Ok(Connection {
        stream,
        task,
        transport: "network",
        _peer: None,
    })
}

#[cfg(test)]
async fn network_session<F, Fut>(mut connection: Connection, reconnect: F) -> Result<Connection>
where
    F: Fn(String) -> Fut + Send + 'static,
    Fut: std::future::Future<Output = Result<crate::multipath::Carrier>> + Send + 'static,
{
    let (status, body) = tokio::time::timeout(
        Duration::from_secs(5),
        exchange(
            &mut connection.stream,
            serde_json::json!({"op":"post","path":"/transport/open"}),
        ),
    )
    .await??;
    if matches!(status, 404 | 405) {
        return Ok(connection);
    }
    if status != 200 {
        bail!("Virtual network continuous connection rejected: HTTP {status}");
    }
    let response: serde_json::Value = serde_json::from_slice(&body)?;
    let secret = response["session"]
        .as_str()
        .filter(|s| s.len() == 43)
        .context("Invalid virtual network session credentials")?
        .to_owned();
    if response["version"] != 1 {
        bail!("Unsupported virtual network continuous connection version");
    }
    let (stream, control, status, actor) = crate::multipath::start(
        Some((crate::multipath::Kind::Network, connection.carrier())),
        true,
    );
    let mut actor = crate::p2p::AbortTask(actor);
    let task = tokio::spawn(async move {
        tokio::select! {
            result = &mut actor.0 => result.context("Virtual network logical connection exited")?,
            result = maintain_network(control, status, move || reconnect(secret.clone())) => result,
        }
    });
    Ok(Connection {
        stream,
        task,
        transport: "network",
        _peer: None,
    })
}

async fn resume_network(
    mut connection: Connection,
    secret: String,
) -> Result<crate::multipath::Carrier> {
    let response = session_signal(&mut connection, "/transport/resume", Some(&secret)).await?;
    if response["session"] != secret || response["version"] != 1 {
        bail!("Virtual network session credentials do not match");
    }
    Ok(connection.carrier())
}

#[cfg(test)]
async fn maintain_network<F, Fut>(
    control: crate::multipath::Control,
    mut status: tokio::sync::watch::Receiver<crate::multipath::Status>,
    reconnect: F,
) -> Result<()>
where
    F: Fn() -> Fut,
    Fut: std::future::Future<Output = Result<crate::multipath::Carrier>> + Send + 'static,
{
    let mut jobs = tokio::task::JoinSet::new();
    let mut next = tokio::time::Instant::now();
    let mut backoff = Duration::from_millis(250);
    let mut tick = tokio::time::interval(Duration::from_millis(250));
    tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    loop {
        let network = status.borrow_and_update().network;
        if !network && jobs.is_empty() && tokio::time::Instant::now() >= next {
            let future = reconnect();
            jobs.spawn(async move {
                tokio::time::timeout(Duration::from_secs(8), future)
                    .await
                    .context("Timed out restoring virtual network")?
            });
        }
        tokio::select! {
            _ = tick.tick() => {},
            changed = status.changed() => if changed.is_err() { return Ok(()); },
            result = jobs.join_next(), if !jobs.is_empty() => {
                match result.context("Recovery task missing")?.context("Recovery task exited")? {
                    Ok(carrier) => {
                        control.attach(crate::multipath::Kind::Network, carrier).await?;
                        backoff = Duration::from_millis(250);
                        next = tokio::time::Instant::now() + backoff;
                    },
                    Err(error) if error.is::<SessionGone>() || error.is::<AuthExpired>() => {
                        return Err(error);
                    },
                    Err(error) => {
                        tracing::debug!("Restoring virtual network: {error:#}");
                        next = tokio::time::Instant::now() + backoff;
                        backoff = (backoff * 2).min(Duration::from_secs(2));
                    },
                }
            }
        }
    }
}

async fn resume_network_carrier(
    access: Access,
    name: String,
    secret: String,
) -> Result<Option<crate::multipath::Carrier>> {
    let Some(connection) = network_connection(&access, &name).await? else {
        return Ok(None);
    };
    resume_network(connection, secret).await.map(Some)
}

async fn resume_carrier(
    access: Access,
    name: String,
    secret: String,
) -> Result<crate::multipath::Carrier> {
    let mut relay = connect(access, &name).await?;
    if !multipath_capabilities(&mut relay).await? {
        return Err(SessionGone.into());
    }
    let response = session_signal(&mut relay, "/transport/resume", Some(&secret)).await?;
    if response["session"] != secret {
        bail!("Logical connection credentials do not match");
    }
    Ok(relay.carrier())
}
async fn direct_carrier(
    access: Access,
    name: String,
    secret: String,
    attempt: usize,
) -> Result<crate::multipath::Carrier> {
    let mut signaling = connect(access.clone(), &name).await?;
    if !multipath_capabilities(&mut signaling).await? {
        return Err(SessionGone.into());
    }
    let mut peer =
        crate::p2p::Peer::new_for_attempt(crate::p2p::stun_servers(&access.server), attempt)
            .await?;
    let (offer, dc) = peer.offer().await?;
    let (status, answer) = exchange(&mut signaling.stream, serde_json::json!({
        "op":"post", "path":"/p2p/offer", "body":serde_json::to_string(&offer)?, "session":secret, "stun_attempt":attempt
    })).await?;
    if status == 410 {
        return Err(SessionGone.into());
    }
    if status != 200 {
        bail!("P2P negotiation rejected: {status}");
    }
    peer.answer(serde_json::from_slice(&answer)?).await?;
    let (stream, bridge) = peer.stream(dc).await?;
    // Signaling can close after authenticating DTLS without killing direct IO.
    Ok(crate::multipath::Carrier::new(
        stream,
        (peer, crate::p2p::AbortTask(bridge), signaling),
    ))
}

#[allow(clippy::too_many_arguments)]
async fn maintain_paths(
    access: Access,
    name: String,
    secret: String,
    control: crate::multipath::Control,
    status: tokio::sync::watch::Receiver<crate::multipath::Status>,
    allow_network: bool,
    allow_relay: bool,
    allow_direct: bool,
) -> Result<()> {
    let cooldown = cooldown_path(&name);
    let net_access = access.clone();
    let net_name = name.clone();
    let net_secret = secret.clone();
    let relay_access = access.clone();
    let relay_name = name.clone();
    let relay_secret = secret.clone();
    maintain_unified_paths(
        control,
        status,
        allow_network,
        allow_relay,
        allow_direct,
        cooldown,
        NETWORK_SETTLE_DELAY,
        move || {
            let (access, name, secret) = (net_access.clone(), net_name.clone(), net_secret.clone());
            async move {
                tokio::time::timeout(
                    Duration::from_secs(8),
                    resume_network_carrier(access, name, secret),
                )
                .await
                .context("Timed out restoring virtual network")?
            }
        },
        move || {
            let (access, name, secret) =
                (relay_access.clone(), relay_name.clone(), relay_secret.clone());
            async move {
                tokio::time::timeout(
                    Duration::from_secs(20),
                    resume_carrier(access, name, secret),
                )
                .await
                .context("Timed out restoring relay")?
            }
        },
        move |attempt| {
            let (access, name, secret) = (access.clone(), name.clone(), secret.clone());
            async move {
                tokio::time::timeout(
                    crate::p2p::NEGOTIATE_TIMEOUT,
                    direct_carrier(access, name, secret, attempt),
                )
                .await
                .context("Background direct connection negotiation timed out")?
            }
        },
    )
    .await
}

#[allow(clippy::too_many_arguments)]
async fn maintain_unified_paths<FN, FutN, FR, FutR, FD, FutD>(
    control: crate::multipath::Control,
    mut status: tokio::sync::watch::Receiver<crate::multipath::Status>,
    allow_network: bool,
    allow_relay: bool,
    allow_direct: bool,
    cooldown: std::path::PathBuf,
    network_settle: Duration,
    dial_network: FN,
    dial_relay: FR,
    dial_direct: FD,
) -> Result<()>
where
    FN: Fn() -> FutN,
    FutN: std::future::Future<Output = Result<Option<crate::multipath::Carrier>>> + Send + 'static,
    FR: Fn() -> FutR,
    FutR: std::future::Future<Output = Result<crate::multipath::Carrier>> + Send + 'static,
    FD: Fn(usize) -> FutD,
    FutD: std::future::Future<Output = Result<crate::multipath::Carrier>> + Send + 'static,
{
    use crate::multipath::Kind;
    let mut jobs = tokio::task::JoinSet::new();
    let (mut network_job, mut relay_job, mut direct_job) = (false, false, false);
    let now = tokio::time::Instant::now();
    let (mut network_next, mut relay_next, mut direct_next) = (now, now, now);
    let mut network_emergency_backoff = Duration::from_millis(250);
    let mut network_upgrade_backoff = NETWORK_UPGRADE_BACKOFF_MIN;
    let mut relay_backoff = 1u64;
    let mut direct_cooldown_secs = DIRECT_COOLDOWN_BASE_SECS;
    let mut direct_active_since: Option<tokio::time::Instant> = None;
    let mut network_active_since: Option<tokio::time::Instant> = None;
    let mut had_active = false;
    let mut direct_failures = 0u64;
    let mut network_failures = 0u64;
    let mut attempt = 0usize;
    let mut tick = tokio::time::interval(Duration::from_millis(250));
    tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    loop {
        let state = *status.borrow_and_update();
        let now = tokio::time::Instant::now();
        if state.active.is_some() {
            had_active = true;
        } else if had_active {
            // Transitioned to disconnected: wake both recovery paths immediately.
            had_active = false;
            network_emergency_backoff = Duration::from_millis(250);
            relay_backoff = 1;
            network_next = now;
            relay_next = now;
        }
        if state.active == Some(Kind::Network) {
            let since = network_active_since.get_or_insert(now);
            if since.elapsed() >= Duration::from_secs(60) {
                network_upgrade_backoff = NETWORK_UPGRADE_BACKOFF_MIN;
            }
            // Once the virtual network has stayed active and stable, retire
            // idle relay/direct carriers so steady-state Tailscale holds zero
            // relay sockets or WebRTC connections.
            if since.elapsed() >= network_settle {
                if state.relay {
                    control.retire(Kind::Relay).await;
                }
                if state.direct {
                    control.retire(Kind::Direct).await;
                }
            }
        } else {
            network_active_since = None;
        }
        if state.active == Some(Kind::Direct) {
            let since = direct_active_since.get_or_insert(now);
            if since.elapsed() >= Duration::from_secs(300) {
                direct_cooldown_secs = DIRECT_COOLDOWN_BASE_SECS;
            }
        } else {
            direct_active_since = None;
        }
        if state.direct_failures != direct_failures {
            direct_failures = state.direct_failures;
            cool_down_for(&cooldown, direct_cooldown_secs);
            direct_next = now + Duration::from_secs(direct_cooldown_secs);
            direct_cooldown_secs = (direct_cooldown_secs * 2).min(DIRECT_COOLDOWN_MAX_SECS);
        }
        if state.network_failures != network_failures {
            network_failures = state.network_failures;
            if state.active.is_some() {
                network_next = now + network_upgrade_backoff;
                network_upgrade_backoff =
                    (network_upgrade_backoff * 2).min(NETWORK_UPGRADE_BACKOFF_MAX);
            } else {
                network_next = now;
                relay_next = now;
            }
        }
        if allow_network && !state.network && !network_job && now >= network_next {
            network_job = true;
            let fut = dial_network();
            jobs.spawn(async move { (Kind::Network, fut.await) });
        }
        // Only open/maintain relay when the virtual network is not attached.
        if allow_relay && !state.network && !state.relay && !relay_job && now >= relay_next {
            relay_job = true;
            let fut = dial_relay();
            jobs.spawn(async move { (Kind::Relay, fut.await.map(Some)) });
        }
        // Only attempt WebRTC P2P when virtual network is not attached and not
        // currently being probed (so a fast virtual-network upgrade skips ICE).
        if allow_direct
            && !state.network
            && !network_job
            && state.relay
            && !state.direct
            && !direct_job
            && !cooling_down(&cooldown)
            && now >= direct_next
        {
            direct_job = true;
            let current = attempt % 3;
            attempt += 1;
            let fut = dial_direct(current);
            jobs.spawn(async move { (Kind::Direct, fut.await.map(Some)) });
        }
        tokio::select! {
            _ = tick.tick() => {},
            changed = status.changed() => if changed.is_err() { return Ok(()); },
            result = jobs.join_next(), if !jobs.is_empty() => {
                let (kind, result) = result.context("Path task missing")?.context("Path task exited")?;
                match kind {
                    Kind::Network => network_job = false,
                    Kind::Relay => relay_job = false,
                    Kind::Direct => direct_job = false,
                }
                let now = tokio::time::Instant::now();
                let disconnected = status.borrow().active.is_none();
                match result {
                    Ok(Some(carrier)) => {
                        control.attach(kind, carrier).await?;
                        match kind {
                            Kind::Network => {
                                network_emergency_backoff = Duration::from_millis(250);
                                network_next = now + Duration::from_millis(250);
                            }
                            Kind::Relay => {
                                relay_backoff = 1;
                                relay_next = now + Duration::from_secs(1);
                            }
                            Kind::Direct => {
                                direct_next = now + Duration::from_secs(1);
                            }
                        }
                    }
                    Ok(None) => {
                        // Virtual network currently unavailable / peer offline locally.
                        network_next = now + if disconnected {
                            Duration::from_millis(500)
                        } else {
                            NETWORK_UPGRADE_BACKOFF_MIN
                        };
                    }
                    Err(error) if error.is::<SessionGone>() || error.is::<AuthExpired>() => {
                        control.fail(error.to_string()).await;
                        return Err(error);
                    }
                    Err(error) => {
                        match kind {
                            Kind::Network => {
                                tracing::debug!("Background virtual network path temporarily unavailable: {error:#}");
                                if disconnected {
                                    network_next = now + network_emergency_backoff;
                                    network_emergency_backoff =
                                        (network_emergency_backoff * 2).min(Duration::from_secs(2));
                                } else {
                                    network_next = now + network_upgrade_backoff;
                                    network_upgrade_backoff = (network_upgrade_backoff * 2)
                                        .min(NETWORK_UPGRADE_BACKOFF_MAX);
                                }
                            }
                            Kind::Relay => {
                                eprintln!("Background {:?} path temporarily unavailable: {error:#}", kind);
                                relay_next = now + Duration::from_secs(relay_backoff);
                                relay_backoff = (relay_backoff * 2).min(10);
                            }
                            Kind::Direct => {
                                eprintln!("Background {:?} path temporarily unavailable: {error:#}", kind);
                                cool_down_for(&cooldown, direct_cooldown_secs);
                                direct_next = now + Duration::from_secs(direct_cooldown_secs);
                                direct_cooldown_secs =
                                    (direct_cooldown_secs * 2).min(DIRECT_COOLDOWN_MAX_SECS);
                            }
                        }
                    }
                }
            }
        }
    }
}

const DIRECT_COOLDOWN_BASE_SECS: u64 = 120;
const DIRECT_COOLDOWN_MAX_SECS: u64 = 1800;

fn cooldown_path(name: &str) -> std::path::PathBuf {
    texo_proto::paths::root().join(format!("p2p-fallback-{name}.json"))
}
fn now_seconds() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}
fn cooling_down(path: &std::path::Path) -> bool {
    let now = now_seconds();
    std::fs::read(path)
        .ok()
        .and_then(|b| serde_json::from_slice::<u64>(&b).ok())
        .is_some_and(|until| until > now && until <= now + DIRECT_COOLDOWN_MAX_SECS)
}
fn cool_down(path: &std::path::Path) {
    cool_down_for(path, DIRECT_COOLDOWN_BASE_SECS);
}
fn cool_down_for(path: &std::path::Path, seconds: u64) {
    use std::io::Write;
    use std::os::unix::fs::OpenOptionsExt;
    let duration = seconds.clamp(1, DIRECT_COOLDOWN_MAX_SECS);
    let temporary = path.with_extension(format!("{}.tmp", rand::random::<u64>()));
    if let Ok(mut file) = std::fs::OpenOptions::new()
        .create_new(true)
        .write(true)
        .mode(0o600)
        .open(&temporary)
    {
        if write!(file, "{}", now_seconds() + duration).is_ok() {
            let _ = std::fs::rename(&temporary, path);
        }
        let _ = std::fs::remove_file(temporary);
    }
}

/// A closed data channel is a lost established connection, including a clean
/// remote close. Cancellation by the local owner drops this future instead.
/// Record cooldown before reporting the failure so the broker's next connection
/// uses the relay rather than immediately retrying the same broken UDP path.
async fn supervise_p2p(
    mut bridge: crate::p2p::AbortTask,
    signaling: &mut tokio::task::JoinHandle<Result<()>>,
    cooldown: &std::path::Path,
) -> Result<()> {
    let result = tokio::select! {
        result = &mut bridge.0 => result,
        _ = signaling => (&mut bridge.0).await,
    };
    cool_down(cooldown);
    result.context("P2P forwarding task exited")??;
    bail!("P2P direct connection closed; reconnecting will use the encrypted relay")
}

async fn preferred(access: Access, name: &str, relay_only: bool) -> Result<Connection> {
    preferred_with_cooldown(access, name, relay_only, cooldown_path(name)).await
}

async fn preferred_with_cooldown(
    access: Access,
    name: &str,
    relay_only: bool,
    cooldown: std::path::PathBuf,
) -> Result<Connection> {
    if !relay_only && std::env::var_os("TEXO_RELAY_ONLY").is_none() {
        match network_connection(&access, name).await {
            Ok(Some(connection)) => return Ok(connection),
            Ok(None) => {}
            Err(error) => eprintln!("Virtual network not connected yet: {error:#}"),
        }
    }
    let mut relay = connect(access.clone(), name).await?;
    if relay_only || std::env::var_os("TEXO_RELAY_ONLY").is_some() || cooling_down(&cooldown) {
        return Ok(relay);
    }
    let started = std::time::Instant::now();
    let upgrade = async {
        let (status, bytes) = signal(&mut relay.stream, "/p2p/capabilities", None)
            .await
            .context("P2P capability detection failed")?;
        if status == 404 {
            return Ok(None);
        } // Old host: same relay, no reconnection.
        let capability: serde_json::Value = serde_json::from_slice(&bytes)?;
        if status != 200 || capability["version"] != 1 {
            bail!("Unsupported P2P protocol version");
        }
        let mut peer = crate::p2p::Peer::new_for_attempt(
            crate::p2p::stun_servers(&access.server),
            0,
        )
        .await?;
        let (offer, dc) = peer
            .offer()
            .await
            .context("Failed to collect local P2P candidates")?;
        let (status, answer) = signal_with_attempt(
            &mut relay.stream,
            "/p2p/offer",
            Some(serde_json::to_string(&offer)?),
            Some(0),
        )
        .await
        .context("Failed to exchange remote P2P candidates")?;
        if status != 200 {
            bail!("P2P negotiation rejected");
        }
        peer.answer(serde_json::from_slice(&answer)?)
            .await
            .context("Failed to apply remote P2P description")?;
        let (stream, task) = peer.stream(dc).await?;
        Ok::<_, anyhow::Error>(Some((peer, stream, task)))
    };
    match tokio::time::timeout(crate::p2p::NEGOTIATE_TIMEOUT, upgrade).await {
        Ok(Ok(Some((peer, stream, bridge)))) => {
            eprintln!("P2P direct connection established");
            let bridge = crate::p2p::AbortTask(bridge);
            let task = tokio::spawn(async move {
                // Signaling authenticated the SDP/DTLS fingerprint. A transient
                // WebSocket outage must not tear down the established direct peer.
                supervise_p2p(bridge, &mut relay.task, &cooldown).await
            });
            Ok(Connection {
                stream,
                task,
                transport: "p2p",
                _peer: Some(peer),
            })
        }
        Ok(Ok(None)) => Ok(relay),
        failure => {
            match failure {
                Ok(Err(error)) => eprintln!(
                    "P2P negotiation failed ({:.1} seconds): {error:#}",
                    started.elapsed().as_secs_f64()
                ),
                Err(_) => eprintln!(
                    "P2P negotiation exceeded {} seconds",
                    crate::p2p::NEGOTIATE_TIMEOUT.as_secs()
                ),
                _ => unreachable!(),
            }
            cool_down(&cooldown);
            eprintln!("P2P unavailable; using encrypted relay");
            // No application bytes have been sent. Start a clean relay so a late
            // answer cannot be interpreted as an application response.
            drop(relay);
            connect(access, name).await
        }
    }
}

fn stdio_input(
    reader: impl std::io::Read + Send + 'static,
) -> Result<tokio::sync::mpsc::Receiver<std::io::Result<Vec<u8>>>> {
    let (tx, rx) = tokio::sync::mpsc::channel(4);
    std::thread::Builder::new()
        .name("texo-stdio-input".into())
        .spawn(move || {
            let mut reader = reader;
            let mut bytes = vec![0; 16 * 1024];
            loop {
                match reader.read(&mut bytes) {
                    Ok(0) => break,
                    Ok(n) => {
                        if tx.blocking_send(Ok(bytes[..n].to_vec())).is_err() {
                            break;
                        }
                    }
                    Err(error) if error.kind() == std::io::ErrorKind::Interrupted => continue,
                    Err(error) => {
                        let _ = tx.blocking_send(Err(error));
                        break;
                    }
                }
            }
        })
        .context("Cannot read client input")?;
    Ok(rx)
}

pub async fn run(name: &str, info: bool, relay_only: bool, probe: bool) -> Result<()> {
    let access = load_access()?;
    let mut connection = if probe {
        match network_connection(&access, name).await {
            Ok(Some(connection)) => connection,
            _ => preferred(access, name, true).await?,
        }
    } else if info {
        preferred(access, name, relay_only).await?
    } else {
        resilient(access, name, relay_only).await?
    };
    if info {
        let reply = tokio::select! {
            result = tokio::time::timeout(Duration::from_secs(20), remote_info(&mut connection.stream)) => result.context("Remote relay handshake timed out")??,
            result = &mut connection.task => { result.context("Relay forwarding task exited")??; bail!("Relay closed before handshake"); }
        };
        let mut reply = serde_json::to_value(reply)?;
        reply["transport"] = connection.transport.into();
        println!("{}", serde_json::to_string(&reply)?);
        return Ok(());
    }
    // Tokio stdin uses an uncancellable blocking-pool read. With the broker's
    // input pipe still open, runtime shutdown would wait forever after a network
    // failure, keeping stdout open and hiding the disconnect from the broker.
    forward_stdio(
        &mut connection,
        stdio_input(std::io::stdin())?,
        tokio::io::stdout(),
    )
    .await
}

async fn forward_stdio(
    connection: &mut Connection,
    mut input: tokio::sync::mpsc::Receiver<std::io::Result<Vec<u8>>>,
    mut output: impl AsyncWrite + Unpin,
) -> Result<()> {
    let (mut read, mut write) = tokio::io::split(&mut connection.stream);
    let upload = async {
        while let Some(bytes) = input.recv().await {
            write.write_all(&bytes?).await?;
        }
        Ok::<(), anyhow::Error>(())
    };
    tokio::select! {
        result = upload => result,
        result = tokio::io::copy(&mut read, &mut output) => {
            result.context("Failed to write client output")?;
            output.flush().await?;
            // The stream can reach EOF just before its supervisor publishes the
            // actual failure and cooldown. Await that result, with a bound, rather
            // than racing EOF against it and exiting successfully.
            tokio::time::timeout(Duration::from_secs(1), &mut connection.task)
                .await.context("Remote channel closed while transport task is still running")?
                .context("Remote transport task exited")??;
            bail!("Remote {} channel closed", connection.transport)
        }
        result = &mut connection.task => {
            result.context("Remote transport task exited")??;
            bail!("Remote {} channel closed", connection.transport)
        }
    }
}

pub(crate) fn load_access() -> Result<Access> {
    Ok(load_access_scoped()?.0)
}

fn load_access_scoped() -> Result<(Access, String)> {
    let path = texo_proto::paths::root().join("relay-client.json");
    let bytes = std::fs::read(path).context("Not signed in to relay; sign in to your sync account in texo and sync")?;
    let expected = std::env::var("TEXO_RELAY_ACCESS_SCOPE").ok();
    parse_access(&bytes, expected.as_deref())
}

fn parse_access(bytes: &[u8], expected: Option<&str>) -> Result<(Access, String)> {
    let scope = texo_proto::stdio::access_scope(bytes);
    if expected.is_some_and(|expected| expected != scope) {
        bail!("Account authorization changed; reconnect to the remote");
    }
    Ok((
        serde_json::from_slice(bytes).context("Invalid relay authorization file")?,
        scope,
    ))
}

pub async fn request(name: &str, path: &str) -> Result<(u16, Vec<u8>)> {
    use texo_proto::stdio::*;
    let (access, scope) = load_access_scoped()?;
    access_key(&access, name)?;
    if reusable_query(path) && std::env::var_os("TEXO_RELAY_ONLY").is_none() {
        if let Some(path_to_socket) = metadata_socket(name) {
            match tokio::time::timeout(
                Duration::from_secs(3),
                request_via_tunnel(&path_to_socket, &scope, path),
            )
            .await
            {
                Ok(Ok(Some(response))) => return Ok(response),
                Ok(Ok(None)) => {}
                _ => tracing::debug!("Reused read-only request temporarily unavailable; opening a separate channel"),
            }
        }
    }
    let mut connection = metadata_connection(access, name).await?;
    let request = serde_json::to_vec(&serde_json::json!({"op":"get", "path":path}))?;
    connection
        .stream
        .write_all(&encode(1, T_REQ, &request))
        .await?;
    let (id, tag, body) =
        tokio::time::timeout(Duration::from_secs(20), read_frame(&mut connection.stream)).await??;
    if id != 1 || tag != T_RES || body.len() < 2 {
        bail!("Invalid remote response");
    }
    Ok((
        u16::from_be_bytes(body[..2].try_into()?),
        body[2..].to_vec(),
    ))
}

/// One authenticated request on an independent channel. Mutations never use the
/// read-only tunnel fallback and are never retried after an uncertain response.
pub async fn post_once(name: &str, path: &str, body: &str) -> Result<(u16, Vec<u8>)> {
    let (access, _) = load_access_scoped()?;
    access_key(&access, name)?;
    let mut connection = metadata_connection(access, name).await?;
    tokio::time::timeout(Duration::from_secs(30), post_on_stream(&mut connection.stream, path, body)).await?
}
async fn post_on_stream<S: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin>(stream: &mut S, path: &str, body: &str) -> Result<(u16, Vec<u8>)> {
    use texo_proto::stdio::*;
    let request = serde_json::to_vec(&serde_json::json!({"op":"post","path":path,"body":body}))?;
    stream.write_all(&encode(1, T_REQ, &request)).await?;
    let (id, tag, body) = read_frame(stream).await?;
    anyhow::ensure!(id == 1 && tag == T_RES && body.len() >= 2, "Invalid remote response; operation outcome unknown. Check the original page; do not replay");
    Ok((u16::from_be_bytes(body[..2].try_into()?), body[2..].to_vec()))
}

pub async fn info(name: &str) -> Result<texo_proto::remote::RemoteInfo> {
    let (status, body) = request(name, "/remote-info").await?;
    if status != 200 {
        bail!("Remote machine info request failed: HTTP {status}");
    }
    serde_json::from_slice(&body).context("Invalid remote machine info")
}

fn metadata_socket(name: &str) -> Option<std::path::PathBuf> {
    let bytes = std::fs::read(texo_proto::paths::remotes_file()).ok()?;
    let file: texo_proto::RemoteFile = serde_json::from_slice(&bytes).ok()?;
    file.remotes
        .into_iter()
        .find(|spec| {
            spec.host.strip_prefix("relay:") == Some(name)
                && texo_proto::validate_remote_name(&spec.name).is_ok()
        })
        .map(|spec| texo_proto::paths::remote_request_socket(&spec.name))
}

async fn request_via_tunnel(
    socket: &std::path::Path,
    scope: &str,
    path: &str,
) -> Result<Option<(u16, Vec<u8>)>> {
    use texo_proto::stdio::*;
    let mut stream = match tokio::net::UnixStream::connect(socket).await {
        Ok(stream) => stream,
        Err(e)
            if matches!(
                e.kind(),
                std::io::ErrorKind::NotFound | std::io::ErrorKind::ConnectionRefused
            ) =>
        {
            return Ok(None);
        }
        Err(e) => return Err(e.into()),
    };
    let request =
        serde_json::to_vec(&serde_json::json!({"scope":scope,"request":{"op":"get","path":path}}))?;
    if request.len() > 64 * 1024 {
        bail!("Local multiplexed request exceeds the limit");
    }
    stream.write_all(&encode(1, T_REQ, &request)).await?;
    let (id, tag, body) = read_frame(&mut stream).await?;
    if id != 1 || tag != T_RES || body.len() < 2 {
        bail!("Invalid local multiplexed response");
    }
    Ok(Some((
        u16::from_be_bytes(body[..2].try_into()?),
        body[2..].to_vec(),
    )))
}

async fn metadata_connection(access: Access, name: &str) -> Result<Connection> {
    if std::env::var_os("TEXO_RELAY_ONLY").is_none() {
        match network_connection(&access, name).await {
            Ok(Some(connection)) => return Ok(connection),
            Ok(None) => {}
            Err(error) => tracing::debug!("Virtual network metadata channel temporarily unavailable: {error:#}"),
        }
    }
    connect(access, name).await
}

pub async fn agent_tools(name: &str, args: &[String]) -> Result<()> {
    let mut connection = resilient(load_access()?, name, false).await?;
    tokio::select! {
        result = agent_tools_on(&mut connection.stream, args) => result,
        result = &mut connection.task => { result.context("Relay forwarding task exited")??; bail!("Remote Agent command channel closed"); }
    }
}

/// Reuse the broker's authenticated P2P/relay stream. A missing listener means
/// an older broker; once OPEN is sent, never retry or replay a remote command.
pub async fn agent_tools_via_tunnel(remote: &str, args: &[String]) -> Result<bool> {
    let mut stream = match tokio::net::UnixStream::connect(texo_proto::paths::remote_agent_socket(
        remote,
    ))
    .await
    {
        Ok(stream) => stream,
        Err(error)
            if matches!(
                error.kind(),
                std::io::ErrorKind::NotFound | std::io::ErrorKind::ConnectionRefused
            ) =>
        {
            return Ok(false);
        }
        Err(error) => return Err(error).context("Failed to connect to the established remote Agent channel"),
    };
    agent_tools_on(&mut stream, args).await?;
    Ok(true)
}

async fn agent_tools_on<S>(stream: &mut S, args: &[String]) -> Result<()>
where
    S: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin,
{
    use texo_proto::stdio::*;
    let request = serde_json::to_vec(&serde_json::json!({"path":"/agent-tools", "args":args}))?;
    stream.write_all(&encode(1, T_OPEN, &request)).await?;
    let mut output = tokio::io::stdout();
    let receive = async {
        loop {
            let (id, tag, body) = read_frame(stream).await?;
            if id != 1 {
                bail!("Invalid remote Agent command channel");
            }
            match tag {
                T_DATA_OUT => {
                    output.write_all(&body).await?;
                    output.flush().await?;
                }
                T_END if body.is_empty() => return Ok::<(), anyhow::Error>(()),
                T_END => bail!("Remote Agent command failed: {}", String::from_utf8_lossy(&body)),
                _ => bail!("Remote Agent command returned an invalid message"),
            }
        }
    };
    receive.await
}

async fn remote_info(stream: &mut DuplexStream) -> Result<texo_proto::remote::RemoteInfo> {
    use texo_proto::stdio::*;
    stream
        .write_all(&encode(1, T_REQ, br#"{"op":"get","path":"/remote-info"}"#))
        .await?;
    let (id, tag, body) = read_frame(stream).await?;
    if id != 1 || tag != T_RES || body.len() < 2 {
        bail!("Invalid relay handshake response");
    }
    let status = u16::from_be_bytes(body[..2].try_into()?);
    if status != 200 {
        bail!("Remote does not support Mac relay connections; update ctx on the target machine (HTTP {status})");
    }
    serde_json::from_slice(&body[2..]).context("Invalid remote relay machine info")
}

async fn read_frame<R: tokio::io::AsyncRead + Unpin>(stream: &mut R) -> Result<(u32, u8, Vec<u8>)> {
    use texo_proto::stdio::*;
    let mut header = [0; 9];
    stream.read_exact(&mut header).await?;
    let len = u32::from_be_bytes(header[5..9].try_into()?) as usize;
    if len > MAX_PAYLOAD {
        bail!("Relay handshake response exceeds the limit");
    }
    let mut frame = header.to_vec();
    frame.resize(9 + len, 0);
    stream.read_exact(&mut frame[9..]).await?;
    let (id, tag, body, _) = decode(&frame)?.context("Incomplete relay handshake response")?;
    Ok((id, tag, body))
}

#[cfg(test)]
#[path = "relay_client_flow_tests.rs"]
mod flow_tests;

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn legacy_machine_info_survives_the_relay_handshake() {
        use texo_proto::stdio::*;
        let (mut client, mut peer) = tokio::io::duplex(4096);
        let server = tokio::spawn(async move {
            let (id, tag, request) = read_frame(&mut peer).await.unwrap();
            assert_eq!((id, tag), (1, T_REQ));
            assert_eq!(serde_json::from_slice::<serde_json::Value>(&request).unwrap()["path"], "/remote-info");
            let mut response = 200u16.to_be_bytes().to_vec();
            response.extend_from_slice(br#"{"ctx_bin":"/srv/.ctx-core/bin/ctx","home":"/home/me","ctx_home":"/srv/.ctx-core","broker_socket":"/s","build":"d1b65ef5"}"#);
            peer.write_all(&encode(id, T_RES, &response)).await.unwrap();
        });
        let info = remote_info(&mut client).await.unwrap();
        server.await.unwrap();
        assert_eq!(info.texo_home, "/srv/.ctx-core");
        assert_eq!(info.texo_bin.as_deref(), Some("/srv/.ctx-core/bin/ctx"));
    }

    // Cooldown persists across connections. Tests must not share an endpoint
    // identity with another test process or a previous run on this machine.
    struct TestEndpoint(String);
    impl TestEndpoint {
        fn new() -> Self {
            Self(format!("{:016x}", rand::random::<u64>()))
        }
        fn access(&self, mut access: Access) -> Access {
            let key = access.keys.remove("mac-test").unwrap();
            access.keys.insert(self.0.clone(), key);
            access
        }
    }
    impl Drop for TestEndpoint {
        fn drop(&mut self) {
            let _ = std::fs::remove_file(cooldown_path(&self.0));
        }
    }

    #[test]
    fn stdio_error_can_shutdown_runtime_with_input_still_open() {
        struct Blocked(std::sync::mpsc::Receiver<()>);
        impl std::io::Read for Blocked {
            fn read(&mut self, _: &mut [u8]) -> std::io::Result<usize> {
                let _ = self.0.recv();
                Ok(0)
            }
        }
        let (release, gate) = std::sync::mpsc::channel();
        let (done, result) = std::sync::mpsc::channel();
        let worker = std::thread::spawn(move || {
            let runtime = tokio::runtime::Runtime::new().unwrap();
            runtime.block_on(async {
                let input = stdio_input(Blocked(gate)).unwrap();
                // The remote error drops input while the UI's pipe stays open.
                drop(input);
            });
            drop(runtime);
            done.send(()).unwrap();
        });
        let finished = result.recv_timeout(Duration::from_secs(2));
        drop(release);
        worker.join().unwrap();
        finished.unwrap();
    }

    // Actual encrypted WebSockets and DTLS data channels, with the same shared
    // host registry as production. Closing relay sockets must not kill direct IO.
    async fn multipath_gateway(
        sessions: std::sync::Arc<crate::multipath::HostSessions>,
        legacy: bool,
    ) -> (
        Access,
        tokio::sync::watch::Sender<u64>,
        crate::p2p::AbortTask,
    ) {
        multipath_gateway_with_key(sessions, legacy, [67; 32]).await
    }
    pub(super) async fn multipath_gateway_with_key(
        sessions: std::sync::Arc<crate::multipath::HostSessions>,
        legacy: bool,
        key: [u8; 32],
    ) -> (
        Access,
        tokio::sync::watch::Sender<u64>,
        crate::p2p::AbortTask,
    ) {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let access = access(listener.local_addr().unwrap(), key);
        let (disconnect, closed) = tokio::sync::watch::channel(0);
        let task = tokio::spawn(async move {
            let mut connections = tokio::task::JoinSet::new();
            loop {
                tokio::select! {
                    accepted = listener.accept() => {
                        let (tcp, _) = accepted?;
                        if *closed.borrow() % 2 == 1 { drop(tcp); continue; }
                        let sessions = sessions.clone();
                        let mut closed = closed.clone();
                        // Ignore disconnect pulses that predate this connection.
                        closed.borrow_and_update();
                        connections.spawn(async move {
                            let mut ws = tokio_tungstenite::accept_async(tcp).await?;
                            let epoch = ws.next().await.context("epoch missing")??.into_data();
                            let (mut seal, mut open) = Session::new(&key, &epoch, false).split();
                            let (stream, wire) = tokio::io::duplex(256 * 1024);
                            let (read, write) = tokio::io::split(stream);
                            // Production relay also lets the authenticated peer / session
                            // outlive signaling. IO ends when this socket disappears.
                            tokio::spawn(crate::p2p::serve_relay_with_sessions(read, write, vec![], (!legacy).then_some(sessions)));
                            let (mut read, mut write) = tokio::io::split(wire);
                            let (sink, mut source) = ws.split();
                            let sink = std::sync::Arc::new(tokio::sync::Mutex::new(sink));
                            let input = async {
                                let mut pending = Vec::new();
                                while let Some(message) = source.next().await {
                                    match message? {
                                        Message::Binary(bytes) => {
                                            pending.extend(bytes);
                                            while let Some((plain, used)) = open.open(&pending)? {
                                                pending.drain(..used);
                                                write.write_all(&plain).await?;
                                            }
                                        }
                                        Message::Ping(bytes) => sink.lock().await.send(Message::Pong(bytes)).await?,
                                        Message::Close(_) => break,
                                        _ => {},
                                    }
                                }
                                Ok::<(), anyhow::Error>(())
                            };
                            let output = async {
                                let mut bytes = [0; 32768];
                                loop {
                                    let n = read.read(&mut bytes).await?;
                                    if n == 0 { break; }
                                    sink.lock().await.send(Message::Binary(seal.seal(&bytes[..n])?)).await?;
                                }
                                Ok::<(), anyhow::Error>(())
                            };
                            tokio::select! { r = input => r, r = output => r, _ = closed.changed() => Ok(()) }
                        });
                    }
                    _ = connections.join_next(), if !connections.is_empty() => {},
                }
            }
            #[allow(unreachable_code)]
            Ok(())
        });
        (access, disconnect, crate::p2p::AbortTask(task))
    }
    async fn multipath_request(connection: &mut Connection, id: u32) {
        use texo_proto::stdio::*;
        tokio::time::timeout(Duration::from_secs(15), async {
            connection
                .stream
                .write_all(&encode(
                    id,
                    T_REQ,
                    br#"{"op":"get","path":"/multipath-test-missing"}"#,
                ))
                .await
                .unwrap();
            let (received_id, tag, body) = read_frame(&mut connection.stream).await.unwrap();
            assert_eq!((received_id, tag), (id, T_RES));
            assert_eq!(u16::from_be_bytes(body[..2].try_into().unwrap()), 404);
        })
        .await
        .unwrap_or_else(|_| panic!("request {id} timed out"));
    }
    async fn host_route(
        sessions: &crate::multipath::HostSessions,
        kind: crate::multipath::Kind,
        relay: bool,
    ) {
        tokio::time::timeout(Duration::from_secs(25), async {
            loop {
                let statuses = sessions.statuses();
                assert_eq!(
                    statuses.len(),
                    1,
                    "must reuse exactly one logical stdio endpoint"
                );
                if statuses[0].active == Some(kind) && statuses[0].relay == relay {
                    return;
                }
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
        })
        .await
        .unwrap();
    }
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn resilient_encrypted_relay_upgrades_recovers_and_resumes_one_stdio_session() {
        use crate::multipath::{HostSessions, Kind};
        tokio::time::timeout(Duration::from_secs(75), async {
            let sessions = std::sync::Arc::new(HostSessions::default());
            let (access, disconnect, _gateway) = multipath_gateway(sessions.clone(), false).await;
            let endpoint = TestEndpoint::new();
            let mut connection = resilient(endpoint.access(access), &endpoint.0, false).await.unwrap();
            assert_eq!(connection.transport, "multipath");
            // No ICE / STUN wait before the first application response.
            multipath_request(&mut connection, 10).await;
            assert_eq!(sessions.statuses()[0].active, Some(Kind::Relay));
            host_route(&sessions, Kind::Direct, true).await;
            multipath_request(&mut connection, 11).await;
            disconnect.send_replace(1);
            // Keep using the direct path while the warm relay reconnects.
            multipath_request(&mut connection, 12).await;
            host_route(&sessions, Kind::Direct, false).await;
            multipath_request(&mut connection, 120).await;
            disconnect.send_replace(2);
            host_route(&sessions, Kind::Direct, true).await;
            sessions.cut(Kind::Direct).await;
            host_route(&sessions, Kind::Relay, true).await;
            multipath_request(&mut connection, 13).await;
            // Lose every carrier, resume against the same process-scoped secret.
            disconnect.send_replace(3);
            tokio::time::sleep(Duration::from_millis(150)).await;
            let recover = disconnect.clone();
            let restore = tokio::spawn(async move {
                tokio::time::sleep(Duration::from_millis(200)).await;
                recover.send_replace(4);
            });
            multipath_request(&mut connection, 14).await;
            restore.await.unwrap();
            assert_eq!(sessions.statuses().len(), 1);
        })
        .await
        .unwrap();
    }
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn resilient_negotiates_with_old_hosts_without_sending_new_protocol_bytes() {
        let sessions = std::sync::Arc::new(crate::multipath::HostSessions::default());
        let (access, _disconnect, _gateway) = multipath_gateway(sessions.clone(), true).await;
        let endpoint = TestEndpoint::new();
        let mut connection = resilient(endpoint.access(access), &endpoint.0, false).await.unwrap();
        assert_ne!(connection.transport, "multipath");
        multipath_request(&mut connection, 42).await;
        assert!(sessions.statuses().is_empty());
    }
    #[tokio::test]
    async fn expired_session_returns_gone_without_creating_another_stdio_endpoint() {
        let sessions = std::sync::Arc::new(crate::multipath::HostSessions::default());
        let secret = sessions.create().unwrap();
        let restarted = std::sync::Arc::new(crate::multipath::HostSessions::default());
        let (mut client, server) = tokio::io::duplex(65536);
        let (read, write) = tokio::io::split(server);
        let _server = crate::p2p::AbortTask(tokio::spawn(crate::p2p::serve_relay_with_sessions(
            read,
            write,
            vec![],
            Some(restarted.clone()),
        )));
        let (status, _) = signal(&mut client, "/p2p/capabilities", None)
            .await
            .unwrap();
        assert_eq!(status, 200);
        let (status, _) = exchange(
            &mut client,
            serde_json::json!({"op":"post","path":"/transport/resume","session":secret}),
        )
        .await
        .unwrap();
        assert_eq!(status, 410);
        assert!(restarted.statuses().is_empty());
    }

    #[tokio::test]
    async fn stdio_input_preserves_bytes_and_reports_reader_errors() {
        let bytes = vec![b'x'; 40 * 1024];
        let mut input = stdio_input(std::io::Cursor::new(bytes.clone())).unwrap();
        let mut received = Vec::new();
        while let Some(chunk) = input.recv().await {
            received.extend(chunk.unwrap());
        }
        assert_eq!(received, bytes);
        struct Broken;
        impl std::io::Read for Broken {
            fn read(&mut self, _: &mut [u8]) -> std::io::Result<usize> {
                Err(std::io::Error::new(
                    std::io::ErrorKind::BrokenPipe,
                    "fixture",
                ))
            }
        }
        let mut input = stdio_input(Broken).unwrap();
        assert_eq!(
            input.recv().await.unwrap().unwrap_err().kind(),
            std::io::ErrorKind::BrokenPipe
        );
        assert!(input.recv().await.is_none());
    }

    #[tokio::test]
    async fn remote_eof_preserves_failure_while_client_input_stays_open() {
        let (stream, wire) = tokio::io::duplex(1024);
        let task = tokio::spawn(async move {
            drop(wire);
            // Make the output EOF visible before the supervisor's error.
            tokio::task::yield_now().await;
            bail!("fixture network lost")
        });
        let mut connection = Connection {
            stream,
            task,
            transport: "relay",
            _peer: None,
        };
        let (_keep_input_open, input) = tokio::sync::mpsc::channel(1);
        let error = tokio::time::timeout(
            Duration::from_secs(2),
            forward_stdio(&mut connection, input, tokio::io::sink()),
        )
        .await
        .unwrap()
        .unwrap_err();
        assert!(format!("{error:#}").contains("fixture network lost"));
    }

    #[tokio::test]
    async fn local_input_eof_ends_stdio_without_waiting_for_remote() {
        let (stream, _keep_remote_open) = tokio::io::duplex(1024);
        let task = tokio::spawn(std::future::pending::<Result<()>>());
        let mut connection = Connection {
            stream,
            task,
            transport: "relay",
            _peer: None,
        };
        let (tx, input) = tokio::sync::mpsc::channel(1);
        drop(tx);
        tokio::time::timeout(
            Duration::from_secs(1),
            forward_stdio(&mut connection, input, tokio::io::sink()),
        )
        .await
        .unwrap()
        .unwrap();
    }

    #[tokio::test]
    async fn established_p2p_close_always_records_relay_cooldown() {
        for failed in [false, true] {
            let directory = tempfile::tempdir().unwrap();
            let cooldown = directory.path().join("cooldown.json");
            let bridge = crate::p2p::AbortTask(tokio::spawn(async move {
                if failed {
                    bail!("fixture UDP lost");
                }
                Ok(())
            }));
            let mut signaling = tokio::spawn(std::future::pending::<Result<()>>());
            let error = supervise_p2p(bridge, &mut signaling, &cooldown)
                .await
                .unwrap_err();
            assert!(cooling_down(&cooldown));
            assert!(format!("{error:#}").contains(if failed {
                "fixture UDP lost"
            } else {
                "P2P direct connection closed"
            }));
            signaling.abort();
        }
    }

    #[test]
    fn extended_p2p_cooldown_is_bounded_and_honored() {
        let directory = tempfile::tempdir().unwrap();
        let cooldown = directory.path().join("cooldown.json");
        cool_down_for(&cooldown, 480);
        assert!(cooling_down(&cooldown));
        cool_down_for(&cooldown, DIRECT_COOLDOWN_MAX_SECS * 10);
        assert!(cooling_down(&cooldown));
        let until: u64 = serde_json::from_slice(&std::fs::read(&cooldown).unwrap()).unwrap();
        assert!(until <= now_seconds() + DIRECT_COOLDOWN_MAX_SECS);
    }

    #[tokio::test]
    async fn signaling_loss_does_not_end_or_cool_down_live_p2p() {
        let directory = tempfile::tempdir().unwrap();
        let cooldown = directory.path().join("cooldown.json");
        let (close, wait) = tokio::sync::oneshot::channel();
        let bridge = crate::p2p::AbortTask(tokio::spawn(async move {
            wait.await?;
            Ok(())
        }));
        let mut signaling = tokio::spawn(async { bail!("fixture signaling lost") });
        let supervised = supervise_p2p(bridge, &mut signaling, &cooldown);
        tokio::pin!(supervised);
        assert!(
            tokio::time::timeout(Duration::from_millis(50), &mut supervised)
                .await
                .is_err()
        );
        assert!(!cooling_down(&cooldown));
        close.send(()).unwrap();
        assert!(supervised.await.is_err());
        assert!(cooling_down(&cooldown));
    }
    use std::sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    };
    use tokio::net::TcpListener;

    fn access(address: std::net::SocketAddr, key: [u8; 32]) -> Access {
        Access {
            server: format!("http://{address}"),
            token: "test-token".into(),
            keys: HashMap::from([(
                "mac-test".into(),
                base64::engine::general_purpose::STANDARD.encode(key),
            )]),
        }
    }

    #[tokio::test]
    async fn handshake_eof_and_gateway_failure_retry_before_sending_application_bytes() {
        tokio::time::timeout(Duration::from_secs(5), async {
            let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let address = listener.local_addr().unwrap();
            let key = [23; 32];
            let server = tokio::spawn(async move {
                // The first TLS/TCP peer disappears, the second gateway is busy.
                let (tcp, _) = listener.accept().await.unwrap();
                drop(tcp);
                let (mut tcp, _) = listener.accept().await.unwrap();
                let mut request = [0; 4096];
                tcp.read(&mut request).await.unwrap();
                tcp.write_all(b"HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\n\r\n")
                    .await
                    .unwrap();
                drop(tcp);
                let (tcp, _) = listener.accept().await.unwrap();
                let mut ws = tokio_tungstenite::accept_async(tcp).await.unwrap();
                let epoch = ws.next().await.unwrap().unwrap().into_data();
                assert_eq!(epoch.len(), EPOCH_LEN);
                let mut crypto = Session::new(&key, &epoch, false);
                let bytes = ws.next().await.unwrap().unwrap().into_data();
                let (plain, _) = crypto.open(&bytes).unwrap().unwrap();
                let (id, tag, request, _) = texo_proto::stdio::decode(&plain).unwrap().unwrap();
                assert_eq!(tag, texo_proto::stdio::T_REQ);
                let request: serde_json::Value = serde_json::from_slice(&request).unwrap();
                assert_eq!(request["path"], "/application-once");
                let mut body = 200u16.to_be_bytes().to_vec();
                body.extend_from_slice(b"ok");
                let reply = texo_proto::stdio::encode(id, texo_proto::stdio::T_RES, &body);
                ws.send(Message::Binary(crypto.seal(&reply).unwrap()))
                    .await
                    .unwrap();
                // Closing the caller must not reconnect or replay the request.
                assert!(ws.next().await.is_none_or(|message| message.is_err()));
            });
            let mut connection = connect(access(address, key), "mac-test").await.unwrap();
            assert_eq!(
                signal(&mut connection.stream, "/application-once", None)
                    .await
                    .unwrap(),
                (200, b"ok".to_vec())
            );
            drop(connection);
            server.await.unwrap();
        })
        .await
        .unwrap();
    }

    #[tokio::test]
    async fn handshake_authorization_failure_is_not_retried() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let attempts = Arc::new(AtomicUsize::new(0));
        let count = attempts.clone();
        let server = tokio::spawn(async move {
            loop {
                let (mut tcp, _) = listener.accept().await.unwrap();
                count.fetch_add(1, Ordering::SeqCst);
                let mut request = [0; 4096];
                tcp.read(&mut request).await.unwrap();
                tcp.write_all(b"HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\n\r\n")
                    .await
                    .unwrap();
            }
        });
        let error = connect(access(address, [24; 32]), "mac-test")
            .await
            .err()
            .unwrap();
        assert!(error.to_string().contains("Sync account expired"));
        assert_eq!(attempts.load(Ordering::SeqCst), 1);
        server.abort();
    }

    #[tokio::test]
    async fn handshake_retries_stop_after_three_failed_attempts() {
        tokio::time::timeout(Duration::from_secs(5), async {
            let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let address = listener.local_addr().unwrap();
            let attempts = Arc::new(AtomicUsize::new(0));
            let count = attempts.clone();
            let server = tokio::spawn(async move {
                loop {
                    let (tcp, _) = listener.accept().await.unwrap();
                    count.fetch_add(1, Ordering::SeqCst);
                    drop(tcp);
                }
            });
            assert!(
                connect(access(address, [25; 32]), "mac-test")
                    .await
                    .is_err()
            );
            assert_eq!(attempts.load(Ordering::SeqCst), 3);
            server.abort();
        })
        .await
        .unwrap();
    }

    #[test]
    fn handshake_invalid_credentials_and_protocol_errors_are_not_retryable() {
        use tokio_tungstenite::tungstenite::error::ProtocolError;
        // rustls reports a missing TLS close_notify as an UnexpectedEof IO error.
        assert!(retryable_handshake_error(&WebSocketError::Io(
            std::io::ErrorKind::UnexpectedEof.into()
        )));
        for kind in [
            std::io::ErrorKind::InvalidData,
            std::io::ErrorKind::PermissionDenied,
        ] {
            assert!(!retryable_handshake_error(&WebSocketError::Io(kind.into())));
        }
        assert!(!retryable_handshake_error(&WebSocketError::Protocol(
            ProtocolError::InvalidOpcode(15)
        )));
        for status in [400, 401, 403, 404, 429] {
            let response = tokio_tungstenite::tungstenite::http::Response::builder()
                .status(status)
                .body(None)
                .unwrap();
            assert!(!retryable_handshake_error(&WebSocketError::Http(response)));
        }
    }

    #[tokio::test]
    async fn encrypted_bytes_round_trip_over_a_real_websocket() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let key = [7; 32];
        let server = tokio::spawn(async move {
            let (tcp, _) = listener.accept().await.unwrap();
            let mut ws = tokio_tungstenite::accept_hdr_async(
                tcp,
                |req: &tokio_tungstenite::tungstenite::handshake::server::Request, response| {
                    assert_eq!(req.uri().path(), "/sync/v1/relay/connect");
                    assert_eq!(req.uri().query(), Some("name=mac-test"));
                    assert_eq!(req.headers()["Authorization"], "Bearer test-token");
                    Ok(response)
                },
            )
            .await
            .unwrap();
            let epoch = ws.next().await.unwrap().unwrap().into_data();
            assert_eq!(epoch.len(), EPOCH_LEN);
            let mut crypto = Session::new(&key, &epoch, false);
            let sealed = ws.next().await.unwrap().unwrap().into_data();
            assert!(!sealed.windows(5).any(|bytes| bytes == b"hello"));
            assert_eq!(crypto.open(&sealed).unwrap().unwrap().0, b"hello\0world");
            ws.send(Message::Binary(crypto.seal(b"reply\0bytes").unwrap()))
                .await
                .unwrap();
            // Keep the socket alive until the client consumes the reply.
            let _ = ws.next().await;
        });
        let access = Access {
            server: format!("http://{address}/sync"),
            token: "test-token".into(),
            keys: HashMap::from([(
                "mac-test".into(),
                base64::engine::general_purpose::STANDARD.encode(key),
            )]),
        };
        let mut client = connect(access, "mac-test").await.unwrap();
        client.stream.write_all(b"hello\0world").await.unwrap();
        let mut reply = [0; 11];
        tokio::time::timeout(Duration::from_secs(3), client.stream.read_exact(&mut reply))
            .await
            .unwrap()
            .unwrap();
        assert_eq!(&reply, b"reply\0bytes");
        drop(client);
        server.abort();
    }

    #[tokio::test]
    async fn output_backpressure_does_not_block_input() {
        tokio::time::timeout(Duration::from_secs(5), async {
            let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let address = listener.local_addr().unwrap();
            let key = [9; 32];
            let server = tokio::spawn(async move {
                let (tcp, _) = listener.accept().await.unwrap();
                let mut ws = tokio_tungstenite::accept_async(tcp).await.unwrap();
                let epoch = ws.next().await.unwrap().unwrap().into_data();
                let (mut seal, mut open) = Session::new(&key, &epoch, false).split();
                let (mut sink, mut source) = ws.split();
                sink.send(Message::Binary(seal.seal(&vec![42; 512 * 1024]).unwrap()))
                    .await
                    .unwrap();
                let mut received = 0;
                while received < 512 * 1024 {
                    let bytes = source.next().await.unwrap().unwrap().into_data();
                    let (plain, _) = open.open(&bytes).unwrap().unwrap();
                    assert!(plain.iter().all(|b| *b == 17));
                    received += plain.len();
                }
                let _ = source.next().await;
            });
            let access = Access {
                server: format!("http://{address}"),
                token: "test".into(),
                keys: HashMap::from([(
                    "mac-test".into(),
                    base64::engine::general_purpose::STANDARD.encode(key),
                )]),
            };
            let mut connection = connect(access, "mac-test").await.unwrap();
            // Intentionally do not read output until all input has been sent.
            connection
                .stream
                .write_all(&vec![17; 512 * 1024])
                .await
                .unwrap();
            let mut output = vec![0; 512 * 1024];
            connection.stream.read_exact(&mut output).await.unwrap();
            assert!(output.iter().all(|b| *b == 42));
            drop(connection);
            server.await.unwrap();
        })
        .await
        .unwrap();
    }

    #[tokio::test]
    async fn failed_ice_uses_a_clean_relay_and_cooldown_skips_repeated_timeouts() {
        use texo_proto::stdio::*;
        let directory = tempfile::tempdir().unwrap();
        let cooldown = directory.path().join("cooldown.json");
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let key = [31; 32];
        let server = tokio::spawn(async move {
            for connection in 0..3 {
                let (tcp, _) = listener.accept().await.unwrap();
                let mut ws = tokio_tungstenite::accept_async(tcp).await.unwrap();
                let epoch = ws.next().await.unwrap().unwrap().into_data();
                let mut crypto = Session::new(&key, &epoch, false);
                loop {
                    let Some(Ok(message)) = ws.next().await else {
                        break;
                    };
                    if let Message::Ping(bytes) = message {
                        ws.send(Message::Pong(bytes)).await.unwrap();
                        continue;
                    }
                    let Message::Binary(bytes) = message else {
                        break;
                    };
                    let plain = crypto.open(&bytes).unwrap().unwrap().0;
                    let (id, tag, body, _) = decode(&plain).unwrap().unwrap();
                    assert_eq!(tag, T_REQ);
                    let req: serde_json::Value = serde_json::from_slice(&body).unwrap();
                    let (status, body) = match req["path"].as_str().unwrap() {
                        "/p2p/capabilities" => {
                            assert_eq!(connection, 0);
                            (200, br#"{"version":1}"#.to_vec())
                        }
                        "/p2p/offer" => {
                            assert_eq!(connection, 0);
                            let mut offer: serde_json::Value =
                                serde_json::from_str(req["body"].as_str().unwrap()).unwrap();
                            let sdp = offer["sdp"]
                                .as_str()
                                .unwrap()
                                .lines()
                                .filter(|line| !line.starts_with("a=candidate:"))
                                .map(|line| line.replace("a=setup:actpass", "a=setup:active"))
                                .collect::<Vec<_>>()
                                .join("\r\n")
                                + "\r\n";
                            offer["sdp"] = sdp.into();
                            offer["type"] = "answer".into();
                            (200, serde_json::to_vec(&offer).unwrap())
                        }
                        "/application-once" => {
                            assert_ne!(connection, 0);
                            (200, b"ok".to_vec())
                        }
                        path => panic!("unexpected {path}"),
                    };
                    let mut reply = (status as u16).to_be_bytes().to_vec();
                    reply.extend(body);
                    ws.send(Message::Binary(
                        crypto.seal(&encode(id, T_RES, &reply)).unwrap(),
                    ))
                    .await
                    .unwrap();
                }
            }
        });
        let access = Access {
            server: format!("http://{address}"),
            token: "test".into(),
            keys: HashMap::from([(
                "mac-test".into(),
                base64::engine::general_purpose::STANDARD.encode(key),
            )]),
        };
        let started = std::time::Instant::now();
        let mut client =
            preferred_with_cooldown(access.clone(), "mac-test", false, cooldown.clone())
                .await
                .unwrap();
        assert_eq!(client.transport, "relay");
        assert!(started.elapsed() < crate::p2p::NEGOTIATE_TIMEOUT + Duration::from_secs(2));
        assert!(cooling_down(&cooldown));
        let (status, body) = signal(&mut client.stream, "/application-once", None)
            .await
            .unwrap();
        assert_eq!((status, body), (200, b"ok".to_vec()));
        drop(client);
        let mut client = tokio::time::timeout(
            Duration::from_secs(1),
            preferred_with_cooldown(access, "mac-test", false, cooldown),
        )
        .await
        .unwrap()
        .unwrap();
        assert_eq!(client.transport, "relay");
        assert_eq!(
            signal(&mut client.stream, "/application-once", None)
                .await
                .unwrap()
                .0,
            200
        );
        drop(client);
        server.await.unwrap();
    }
}

#[cfg(test)] mod browser_post_tests {
    use super::*;
    use texo_proto::stdio::*;
    #[tokio::test]
    async fn browser_post_is_single_framed_request_and_validates_reply_identity() {
        for bad_identity in [false, true] {
            let (mut client, mut server) = tokio::io::duplex(65536);
            let peer = tokio::spawn(async move {
                let (id, tag, bytes) = read_frame(&mut server).await.unwrap();
                let request: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
                assert_eq!((id, tag), (1, T_REQ));
                assert_eq!(request["op"], "post");
                assert_eq!(request["path"], "/browser/command");
                assert_eq!(request["body"], "original-request-id");
                server.write_all(&encode(if bad_identity { 2 } else { 1 }, T_RES, &[0,200,b'o',b'k'])).await.unwrap();
                let mut byte = [0];
                assert_eq!(server.read(&mut byte).await.unwrap(), 0, "no automatic replay after result");
            });
            let result = post_on_stream(&mut client, "/browser/command", "original-request-id").await;
            if bad_identity { assert!(result.is_err()); } else { assert_eq!(result.unwrap(), (200, b"ok".to_vec())); }
            drop(client);
            peer.await.unwrap();
        }
    }
}
