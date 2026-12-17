//! Host signaling & session glue over the shared `texo_transport::p2p` WebRTC DataChannel peer.
use anyhow::{Context, Result, bail};
#[cfg(test)]
use std::time::Duration;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
#[cfg(test)]
use tokio::io::DuplexStream;
use webrtc::peer_connection::RTCSessionDescription;

pub use texo_transport::p2p::{AbortTask, NEGOTIATE_TIMEOUT, Peer, SIGNAL_LIMIT, stun_servers};

async fn first_frame<R: AsyncRead + Unpin>(input: &mut R) -> Result<Vec<u8>> {
    let mut header = [0; 9];
    input.read_exact(&mut header).await?;
    let len = u32::from_be_bytes(header[5..9].try_into()?) as usize;
    if len > texo_proto::stdio::MAX_PAYLOAD {
        bail!("P2P negotiation frame exceeds the limit");
    }
    let mut bytes = header.to_vec();
    bytes.resize(9 + len, 0);
    input.read_exact(&mut bytes[9..]).await?;
    Ok(bytes)
}

fn signal(bytes: &[u8], path: &str) -> Option<(u32, serde_json::Value)> {
    use texo_proto::stdio::*;
    let (id, tag, body, _) = decode(bytes).ok()??;
    if tag != T_REQ || body.len() > SIGNAL_LIMIT {
        return None;
    }
    let req: serde_json::Value = serde_json::from_slice(&body).ok()?;
    if req["path"] != path {
        return None;
    }
    let expected = if path == "/p2p/capabilities" {
        "get"
    } else {
        "post"
    };
    (req["op"] == expected).then_some((id, req))
}
async fn reply<W: AsyncWrite + Unpin>(
    out: &mut W,
    id: u32,
    status: u16,
    body: &[u8],
) -> Result<()> {
    let mut bytes = status.to_be_bytes().to_vec();
    bytes.extend_from_slice(body);
    out.write_all(&texo_proto::stdio::encode(
        id,
        texo_proto::stdio::T_RES,
        &bytes,
    ))
    .await?;
    out.flush().await?;
    Ok(())
}

/// Only the authenticated encrypted relay calls this. The normal stdio endpoint
/// and SSH path remain unchanged. Authentication binds the SDP fingerprint to
/// this peer. Once established, signaling loss is independent of direct liveness.
/// Dropping the peer or stopping the authenticated host process still closes it.
#[cfg(test)]
pub async fn serve_relay<R, W>(input: R, output: W, stun: Vec<String>) -> Result<()>
where
    R: AsyncRead + Unpin + Send + 'static,
    W: AsyncWrite + Unpin + Send + 'static,
{
    serve_relay_with_sessions(input, output, stun, None).await
}

pub async fn serve_relay_with_sessions<R, W>(
    input: R,
    output: W,
    stun: Vec<String>,
    sessions: Option<std::sync::Arc<crate::multipath::HostSessions>>,
) -> Result<()>
where
    R: AsyncRead + Unpin + Send + 'static,
    W: AsyncWrite + Unpin + Send + 'static,
{
    serve_relay_internal(input, output, stun, sessions, None).await
}

#[cfg(test)]
pub async fn serve_network<R, W>(input: R, output: W, bind: Option<std::net::IpAddr>) -> Result<()>
where
    R: AsyncRead + Unpin + Send + 'static,
    W: AsyncWrite + Unpin + Send + 'static,
{
    serve_relay_internal(input, output, vec![], None, bind).await
}

pub async fn serve_network_with_sessions<R, W>(
    mut input: R,
    output: W,
    bind: Option<std::net::IpAddr>,
    sessions: std::sync::Arc<crate::multipath::HostSessions>,
) -> Result<()>
where
    R: AsyncRead + Unpin + Send + 'static,
    W: AsyncWrite + Unpin + Send + 'static,
{
    let first = first_frame(&mut input).await?;
    if let Some((id, req)) =
        signal(&first, "/transport/open").or_else(|| signal(&first, "/transport/resume"))
    {
        return transport_session(
            input,
            output,
            id,
            req,
            sessions,
            crate::multipath::Kind::Network,
        )
        .await;
    }
    serve_relay_internal(
        std::io::Cursor::new(first).chain(input),
        output,
        vec![],
        None,
        bind,
    )
    .await
}

async fn transport_session<R, W>(
    input: R,
    mut output: W,
    id: u32,
    req: serde_json::Value,
    sessions: std::sync::Arc<crate::multipath::HostSessions>,
    kind: crate::multipath::Kind,
) -> Result<()>
where
    R: AsyncRead + Unpin + Send + 'static,
    W: AsyncWrite + Unpin + Send + 'static,
{
    let secret = if req["path"] == "/transport/open" {
        sessions.create()?
    } else {
        req["session"].as_str().unwrap_or_default().to_owned()
    };
    let Some(control) = sessions.get(&secret) else {
        reply(&mut output, id, 410, b"session expired").await?;
        return Ok(());
    };
    let mut payload = serde_json::json!({"version":1,"session":secret});
    if sessions.is_shared() {
        payload["shared_sessions"] = 1.into();
    }
    reply(&mut output, id, 200, &serde_json::to_vec(&payload)?).await?;
    control
        .attach(kind, crate::multipath::Carrier::from_io(input, output))
        .await
}
async fn serve_relay_internal<R, W>(
    mut input: R,
    mut output: W,
    stun: Vec<String>,
    sessions: Option<std::sync::Arc<crate::multipath::HostSessions>>,
    bind: Option<std::net::IpAddr>,
) -> Result<()>
where
    R: AsyncRead + Unpin + Send + 'static,
    W: AsyncWrite + Unpin + Send + 'static,
{
    let first = first_frame(&mut input).await?;
    let Some((id, _)) = signal(&first, "/p2p/capabilities") else {
        return crate::serve_stdio::serve(std::io::Cursor::new(first).chain(input), output).await;
    };
    let capabilities: &[u8] = match sessions.as_deref() {
        Some(s) if s.is_shared() => br#"{"version":1,"multipath":1,"shared_sessions":1}"#,
        Some(_) => br#"{"version":1,"multipath":1}"#,
        None => br#"{"version":1}"#,
    };
    reply(&mut output, id, 200, capabilities).await?;
    let first = first_frame(&mut input).await?;
    if let Some((id, req)) =
        signal(&first, "/transport/open").or_else(|| signal(&first, "/transport/resume"))
    {
        return transport_session(
            input,
            output,
            id,
            req,
            sessions.context("Remote does not support continuous connections")?,
            crate::multipath::Kind::Relay,
        )
        .await;
    }
    let Some((id, req)) = signal(&first, "/p2p/offer") else {
        return crate::serve_stdio::serve(std::io::Cursor::new(first).chain(input), output).await;
    };
    // Session capabilities never leave the authenticated encrypted signaling
    // channel. Unknown / expired sessions must not start a new stdio endpoint.
    let session = if let Some(secret) = req.get("session") {
        let control = secret
            .as_str()
            .and_then(|secret| sessions.as_ref()?.get(secret));
        if control.is_none() {
            reply(&mut output, id, 410, b"session expired or unsupported").await?;
            return Ok(());
        }
        control
    } else {
        None
    };
    let attempt = req
        .get("stun_attempt")
        .map(|value| {
            value
                .as_u64()
                .filter(|n| *n < 3)
                .context("Invalid P2P STUN attempt number")
        })
        .transpose()?
        .unwrap_or(0) as usize;
    let mut peer = if let Some(ip) = bind {
        Peer::bound(
            vec![],
            vec![std::net::SocketAddr::new(ip, 0).to_string()],
            false,
        )
        .await?
    } else {
        Peer::new_for_attempt(stun, attempt).await?
    };
    let offer: RTCSessionDescription =
        serde_json::from_str(req["body"].as_str().context("P2P offer missing")?)?;
    let answer = peer.accept(offer).await?;
    reply(&mut output, id, 200, &serde_json::to_vec(&answer)?).await?;
    if let Some(control) = session {
        let (stream, bridge) = peer.accept_stream().await?;
        return control
            .attach(
                crate::multipath::Kind::Direct,
                crate::multipath::Carrier::new(stream, (peer, AbortTask(bridge))),
            )
            .await;
    }
    let task = tokio::spawn(async move {
        let (stream, bridge) = peer.accept_stream().await?;
        let _bridge = AbortTask(bridge);
        let (read, write) = tokio::io::split(stream);
        let result = crate::serve_stdio::serve(read, write).await;
        drop(peer);
        result
    });
    // The task owns Peer; on cancellation its Drop closes the actual UDP driver.
    let mut host = AbortTask(task);
    tokio::select! {
        result = &mut host.0 => { result.context("P2P service exited")??; Ok(()) },
        next = first_frame(&mut input) => {
            if let Ok(next) = next {
                if let Some((id, _)) = signal(&next, "/p2p/cancel") {
                    drop(host);
                    reply(&mut output, id, 200, b"{}").await?;
                    return crate::serve_stdio::serve(input, output).await;
                }
                bail!("Unexpected data on P2P control channel");
            }
            // Authentication was bound to the DTLS fingerprint before establishment.
            // Keep this peer alive until its direct stream closes, even without signaling.
            (&mut host.0).await.context("P2P service exited")??;
            Ok(())
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test]
    async fn authenticated_signaling_rejects_invalid_stun_attempts() {
        use texo_proto::stdio::*;
        for attempt in [
            serde_json::json!(-1),
            serde_json::json!(3),
            serde_json::json!("0"),
            serde_json::Value::Null,
        ] {
            let (mut client, host) = tokio::io::duplex(4096);
            let (read, write) = tokio::io::split(host);
            let server = tokio::spawn(serve_relay(read, write, vec![]));
            client
                .write_all(&encode(
                    1,
                    T_REQ,
                    br#"{"op":"get","path":"/p2p/capabilities"}"#,
                ))
                .await
                .unwrap();
            first_frame(&mut client).await.unwrap();
            let request = serde_json::json!({"op":"post","path":"/p2p/offer","body":"{}","stun_attempt":attempt});
            client
                .write_all(&encode(2, T_REQ, &serde_json::to_vec(&request).unwrap()))
                .await
                .unwrap();
            let error = tokio::time::timeout(Duration::from_secs(1), server)
                .await
                .unwrap()
                .unwrap()
                .unwrap_err();
            assert!(error.to_string().contains("attempt number"), "{error:#}");
        }
    }
    #[tokio::test]
    async fn authenticated_peer_survives_signaling_eof_and_closes_with_direct_peer() {
        use texo_proto::stdio::*;
        let mut client = Peer::new(vec![]).await.unwrap();
        let (mut signaling, host_signal) = tokio::io::duplex(256 * 1024);
        let (read, write) = tokio::io::split(host_signal);
        let server = tokio::spawn(serve_relay(read, write, vec![]));
        let request = |path: &str, body: Option<String>| {
            encode(1,T_REQ,&serde_json::to_vec(&serde_json::json!({"op":if body.is_some(){"post"}else{"get"},"path":path,"body":body})).unwrap())
        };
        signaling
            .write_all(&request("/p2p/capabilities", None))
            .await
            .unwrap();
        first_frame(&mut signaling).await.unwrap();
        let (offer, dc) = client.offer().await.unwrap();
        signaling
            .write_all(&request(
                "/p2p/offer",
                Some(serde_json::to_string(&offer).unwrap()),
            ))
            .await
            .unwrap();
        let reply = first_frame(&mut signaling).await.unwrap();
        let (_, _, payload, _) = decode(&reply).unwrap().unwrap();
        client
            .answer(serde_json::from_slice(&payload[2..]).unwrap())
            .await
            .unwrap();
        let (mut stream, bridge) = client.stream(dc).await.unwrap();
        let _bridge = AbortTask(bridge);
        drop(signaling);
        stream
            .write_all(&encode(2, T_REQ, br#"{"op":"get","path":"/ping"}"#))
            .await
            .unwrap();
        let reply = tokio::time::timeout(Duration::from_secs(2), first_frame(&mut stream))
            .await
            .unwrap()
            .unwrap();
        let (_, tag, payload, _) = decode(&reply).unwrap().unwrap();
        assert_eq!(tag, T_RES);
        assert_eq!(&payload[..2], &200u16.to_be_bytes());
        assert!(!server.is_finished());
        drop(stream);
        client.close().await.unwrap();
        tokio::time::timeout(Duration::from_secs(3), server)
            .await
            .unwrap()
            .unwrap()
            .unwrap();
    }
    async fn pair() -> (Peer, Peer, DuplexStream, DuplexStream, AbortTask, AbortTask) {
        let mut client = Peer::bound(vec![], vec!["127.0.0.1:0".into()], true)
            .await
            .unwrap();
        let mut host = Peer::bound(vec![], vec!["127.0.0.1:0".into()], true)
            .await
            .unwrap();
        let (offer, dc) = client.offer().await.unwrap();
        let answer = host.accept(offer).await.unwrap();
        client.answer(answer).await.unwrap();
        let (c, h) = tokio::join!(client.stream(dc), host.accept_stream());
        let (c, ct) = c.unwrap();
        let (h, ht) = h.unwrap();
        (client, host, c, h, AbortTask(ct), AbortTask(ht))
    }
    #[tokio::test]
    async fn reliable_ordered_data_is_lossless_in_both_directions() {
        tokio::time::timeout(Duration::from_secs(15), async {
            let (_client, _host, c, h, _ct, _ht) = pair().await;
            let (mut cr, mut cw) = tokio::io::split(c);
            let (mut hr, mut hw) = tokio::io::split(h);
            let large: Vec<u8> = (0..2_000_000).map(|i| (i % 251) as u8).collect();
            let send = cw.write_all(&large);
            let read = async {
                let mut bytes = vec![0; large.len()];
                hr.read_exact(&mut bytes).await.unwrap();
                assert_eq!(bytes, large);
            };
            let reverse = async {
                for i in 0u16..512 {
                    hw.write_all(&i.to_be_bytes()).await.unwrap();
                    let mut b = [0; 2];
                    cr.read_exact(&mut b).await.unwrap();
                    assert_eq!(u16::from_be_bytes(b), i);
                }
            };
            let (result, _, _) = tokio::join!(send, read, reverse);
            result.unwrap();
        })
        .await
        .unwrap();
    }
    #[tokio::test]
    async fn a_slow_answer_does_not_close_the_host_before_ice_can_connect() {
        let mut client = Peer::bound(vec![], vec!["127.0.0.1:0".into()], true)
            .await
            .unwrap();
        let mut host = Peer::bound(vec![], vec!["127.0.0.1:0".into()], true)
            .await
            .unwrap();
        let (offer, dc) = client.offer().await.unwrap();
        let answer = host.accept(offer).await.unwrap();
        // Signaling can take longer than the old three-second host deadline.
        let delayed_client = async {
            tokio::time::sleep(Duration::from_secs(4)).await;
            client.answer(answer).await.unwrap();
            client.stream(dc).await
        };
        let (c, h) = tokio::join!(delayed_client, host.accept_stream());
        let (mut c, ct) = c.unwrap();
        let (mut h, ht) = h.unwrap();
        let (_ct, _ht) = (AbortTask(ct), AbortTask(ht));
        c.write_all(b"after-slow-answer").await.unwrap();
        let mut bytes = [0; 17];
        tokio::time::timeout(Duration::from_secs(2), h.read_exact(&mut bytes))
            .await
            .unwrap()
            .unwrap();
        assert_eq!(&bytes, b"after-slow-answer");
    }
    #[tokio::test]
    async fn closing_a_peer_ends_the_stream_and_releases_the_bridge() {
        let (client, host, mut c, _h, mut ct, _ht) = pair().await;
        host.close().await.unwrap();
        let mut bytes = [0; 10];
        assert_eq!(
            tokio::time::timeout(Duration::from_secs(4), c.read(&mut bytes))
                .await
                .unwrap()
                .unwrap(),
            0
        );
        let _ = tokio::time::timeout(Duration::from_secs(4), &mut ct.0)
            .await
            .unwrap();
        drop(client);
    }
    #[tokio::test]
    async fn untrusted_fingerprint_cannot_open_the_data_channel() {
        let mut client = Peer::bound(vec![], vec!["127.0.0.1:0".into()], true)
            .await
            .unwrap();
        let mut host = Peer::bound(vec![], vec!["127.0.0.1:0".into()], true)
            .await
            .unwrap();
        let (offer, dc) = client.offer().await.unwrap();
        let mut answer = host.accept(offer).await.unwrap();
        answer.sdp = answer
            .sdp
            .lines()
            .map(|line| {
                if line.starts_with("a=fingerprint:") {
                    format!("a=fingerprint:sha-256 {}", ["00"; 32].join(":"))
                } else {
                    line.to_string()
                }
            })
            .collect::<Vec<_>>()
            .join("\r\n")
            + "\r\n";
        client.answer(answer).await.unwrap();
        assert!(client.stream(dc).await.is_err());
    }
    #[tokio::test]
    async fn old_clients_use_the_original_stdio_endpoint_without_negotiating() {
        let (mut client, server) = tokio::io::duplex(64 * 1024);
        let (read, write) = tokio::io::split(server);
        let task = AbortTask(tokio::spawn(serve_relay(read, write, vec![])));
        client
            .write_all(&texo_proto::stdio::encode(
                9,
                texo_proto::stdio::T_REQ,
                br#"{"op":"get","path":"/missing-p2p-test"}"#,
            ))
            .await
            .unwrap();
        let reply = first_frame(&mut client).await.unwrap();
        let (id, tag, body, _) = texo_proto::stdio::decode(&reply).unwrap().unwrap();
        assert_eq!((id, tag), (9, texo_proto::stdio::T_RES));
        assert_eq!(u16::from_be_bytes(body[..2].try_into().unwrap()), 404);
        drop(task);
    }
    #[test]
    fn signaling_is_not_an_unbounded_or_generic_request_tunnel() {
        let encode = |op, path, body| {
            texo_proto::stdio::encode(
                1,
                texo_proto::stdio::T_REQ,
                &serde_json::to_vec(&serde_json::json!({"op":op,"path":path,"body":body})).unwrap(),
            )
        };
        assert!(signal(&encode("get", "/p2p/capabilities", ""), "/p2p/capabilities").is_some());
        assert!(
            signal(
                &encode("post", "/p2p/capabilities", ""),
                "/p2p/capabilities"
            )
            .is_none()
        );
        assert!(
            signal(
                &encode("post", "/p2p/offer", &"x".repeat(SIGNAL_LIMIT)),
                "/p2p/offer"
            )
            .is_none()
        );
    }
}
