
use std::collections::{HashMap, VecDeque};
use std::sync::Arc;

use anyhow::{Result, bail};
use texo_proto::stdio::*;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::net::{UnixListener, UnixStream};
use tokio::sync::{Notify, mpsc};
use tokio::task::JoinSet;

///
///
const PEER_BACKLOG: usize = 12 * 1024 * 1024;

///
struct Peer {
    tx: mpsc::Sender<(u8, Vec<u8>)>,
    backlog: VecDeque<(u8, Vec<u8>)>,
    backlog_bytes: usize,
    closing: bool,
    request: bool,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum ClientKind {
    Broker,
    Agent,
    Request,
}

impl Peer {
    fn new(tx: mpsc::Sender<(u8, Vec<u8>)>) -> Self {
        Self {
            tx,
            backlog: VecDeque::new(),
            backlog_bytes: 0,
            closing: false,
            request: false,
        }
    }

    fn push(&mut self, frame: (u8, Vec<u8>)) -> bool {
        // Freed queue slots belong to the oldest backlog frame. New arrivals
        // must not overtake it between drain notifications.
        if !self.backlog.is_empty() {
            self.backlog_bytes += frame.1.len();
            self.backlog.push_back(frame);
            return !self.tx.is_closed() && self.backlog_bytes <= PEER_BACKLOG;
        }
        match self.tx.try_send(frame) {
            Ok(()) => true,
            Err(mpsc::error::TrySendError::Full(frame)) => {
                self.backlog_bytes += frame.1.len();
                self.backlog.push_back(frame);
                self.backlog_bytes <= PEER_BACKLOG
            }
            Err(mpsc::error::TrySendError::Closed(_)) => false,
        }
    }
}

///
fn flush_backlog(peers: &mut HashMap<u32, Peer>) {
    peers.retain(|_, peer| {
        while let Some(frame) = peer.backlog.pop_front() {
            let bytes = frame.1.len();
            match peer.tx.try_send(frame) {
                Ok(()) => peer.backlog_bytes -= bytes,
                Err(mpsc::error::TrySendError::Full(frame)) => {
                    peer.backlog.push_front(frame);
                    break;
                }
                Err(mpsc::error::TrySendError::Closed(_)) => {
                    peer.backlog.clear();
                    peer.backlog_bytes = 0;
                    return false;
                }
            }
        }
        !(peer.closing && peer.backlog.is_empty())
    });
}

#[cfg(test)]
pub async fn run<R, W>(
    listener: UnixListener,
    agent_listener: Option<UnixListener>,
    input: R,
    output: W,
) -> Result<()>
where
    R: AsyncRead + Unpin,
    W: AsyncWrite + Unpin,
{
    run_with_requests(listener, agent_listener, None, input, output).await
}

pub async fn run_with_requests<R, W>(
    listener: UnixListener,
    agent_listener: Option<UnixListener>,
    requests: Option<(UnixListener, String)>,
    mut input: R,
    mut output: W,
) -> Result<()>
where
    R: AsyncRead + Unpin,
    W: AsyncWrite + Unpin,
{
    let (out, outgoing) = mpsc::channel::<Vec<u8>>(256);
    let writer =
        async move { Ok::<(), anyhow::Error>(texo_io::write_queued(&mut output, outgoing).await?) };
    tokio::pin!(writer);
    let mut peers = HashMap::<u32, Peer>::new();
    let drained = Arc::new(Notify::new());
    let mut tasks = JoinSet::new();
    let mut next_id = 0u32;
    let mut pending = Vec::new();
    let mut buf = vec![0; 64 * 1024];
    loop {
        flush_backlog(&mut peers);
        tokio::select! {
            _ = drained.notified() => {}
            result = &mut writer => {
                result?;
                bail!("SSH stdio write channel is closed");
            }
            accepted = async {
                tokio::select! {
                    result = listener.accept() => result.map(|(stream, _)| (stream, ClientKind::Broker)),
                    result = async {
                        match &agent_listener {
                            Some(listener) => listener.accept().await,
                            None => std::future::pending().await,
                        }
                    } => result.map(|(stream, _)| (stream, ClientKind::Agent)),
                    result = async {
                        match &requests {
                            Some((listener, _)) => listener.accept().await,
                            None => std::future::pending().await,
                        }
                    } => result.map(|(stream, _)| (stream, ClientKind::Request)),
                }
            } => {
                let (stream, kind) = accepted?;
                #[cfg(unix)]
                if let Err(e) = crate::verify_peer_uid(&stream) {
                    tracing::warn!("Rejected stdio tunnel peer: {e:#}");
                    drop(stream);
                    continue;
                }
                next_id = next_id.checked_add(1).ok_or_else(|| anyhow::anyhow!("stdio channel IDs exhausted"))?;
                let id = next_id;
                let (tx, rx) = mpsc::channel(64);
                let mut state = Peer::new(tx);
                state.request = kind == ClientKind::Request;
                peers.insert(id, state);
                let scope = requests.as_ref().map(|(_, scope)| scope.clone());
                let out = out.clone();
                let drained = drained.clone();
                tasks.spawn(async move {
                    if let Err(e) = peer(stream, id, kind, scope, &out, rx, &drained).await {
                        tracing::debug!("stdio client {id} disconnected: {e:#}");
                    }
                    let _ = out.send(encode(id, T_CLOSE, &[])).await;
                    id
                });
            }
            Some(joined) = tasks.join_next(), if !tasks.is_empty() => {
                if let Ok(id) = joined {
                    peers.remove(&id);
                }
            }
            read = input.read(&mut buf) => {
                let n = read?;
                if n == 0 {
                    bail!("SSH stdio connection is closed");
                }
                pending.extend_from_slice(&buf[..n]);
                while let Some((id, tag, payload, used)) = decode(&pending)? {
                    pending.drain(..used);
                    match tag {
                        T_RES => {
                            if let Some(peer) = peers.get_mut(&id) {
                                if !peer.request { bail!("Remote returned a response on a non-request channel"); }
                                peer.closing = true;
                                if !peer.push((tag, payload)) { peers.remove(&id); }
                            }
                        }
                        T_DATA_OUT => {
                            if let Some(peer) = peers.get_mut(&id) {
                                if !peer.push((tag, payload)) {
                                    tracing::warn!(
                                        "stdio client {id} is still behind after buffering {} MB; closing the connection",
                                        PEER_BACKLOG / (1024 * 1024)
                                    );
                                    peers.remove(&id);
                                }
                            }
                        }
                        T_END => {
                            if !payload.is_empty() {
                                tracing::debug!("Remote closed stdio channel {id}: {}", String::from_utf8_lossy(&payload));
                            }
                            // Agent checks/installations need the exit status,
                            // not just EOF, to avoid treating a failed job as success.
                            //
                            if let Some(peer) = peers.get_mut(&id) {
                                peer.closing = true;
                                if !peer.push((tag, payload)) {
                                    tracing::warn!("stdio client {id} buffer is full during shutdown; closing the connection");
                                    peers.remove(&id);
                                }
                            }
                        }
                        _ => bail!("SSH stdio returned an unexpected frame 0x{tag:02x}"),
                    }
                }
            }
        }
    }
}

async fn peer(
    stream: UnixStream,
    id: u32,
    kind: ClientKind,
    scope: Option<String>,
    out: &mpsc::Sender<Vec<u8>>,
    mut incoming: mpsc::Receiver<(u8, Vec<u8>)>,
    drained: &Notify,
) -> Result<()> {
    let (mut rd, mut wr) = stream.into_split();
    let client_id = if kind != ClientKind::Broker {
        let mut header = [0; 9];
        rd.read_exact(&mut header).await?;
        let client_id = u32::from_be_bytes(header[..4].try_into()?);
        let len = u32::from_be_bytes(header[5..].try_into()?) as usize;
        let expected = if kind == ClientKind::Agent {
            T_OPEN
        } else {
            T_REQ
        };
        if header[4] != expected || len > 64 * 1024 {
            bail!("Invalid initial frame on local multiplexed channel");
        }
        let mut payload = vec![0; len];
        rd.read_exact(&mut payload).await?;
        let open: serde_json::Value = serde_json::from_slice(&payload)?;
        if kind == ClientKind::Agent {
            if open["path"] != "/agent-tools" || open["args"][0] != "agent-tools" {
                bail!("Agent channels accept agent-tools commands only");
            }
            out.send(encode(id, T_OPEN, &payload)).await?;
        } else {
            if open["scope"].as_str() != scope.as_deref()
                || open["request"]["op"] != "get"
                || !open["request"]["path"]
                    .as_str()
                    .is_some_and(|p| reusable_query(p) && p.len() <= 32 * 1024)
            {
                bail!("Local request account or read-only scope does not match");
            }
            out.send(encode(id, T_REQ, &serde_json::to_vec(&open["request"])?))
                .await?;
        }
        client_id
    } else {
        out.send(encode(id, T_OPEN, br#"{"path":"/b/local"}"#))
            .await?;
        0
    };
    let upload = async {
        let mut buf = vec![0; 32 * 1024];
        loop {
            let n = rd.read(&mut buf).await?;
            if n == 0 {
                return Ok::<(), anyhow::Error>(());
            }
            if kind != ClientKind::Broker {
                bail!("Local single-operation channel does not accept additional input");
            }
            out.send(encode(id, T_DATA_IN, &buf[..n])).await?;
        }
    };
    let download = async {
        while let Some((tag, bytes)) = incoming.recv().await {
            drained.notify_one();
            if kind == ClientKind::Request {
                if tag != T_RES || bytes.len() < 2 {
                    bail!("Invalid response to remote read-only request");
                }
                wr.write_all(&encode(client_id, tag, &bytes)).await?;
                return Ok::<(), anyhow::Error>(());
            } else if kind == ClientKind::Agent {
                wr.write_all(&encode(client_id, tag, &bytes)).await?;
            } else if tag == T_DATA_OUT {
                wr.write_all(&bytes).await?;
            }
            if tag == T_END {
                break;
            }
        }
        Ok::<(), anyhow::Error>(())
    };
    tokio::select! {
        r = upload => r,
        r = download => r,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;

    #[tokio::test]
    async fn metadata_requests_share_the_transport_and_keep_client_ids_isolated() {
        tokio::time::timeout(Duration::from_secs(3), async {
            let root = tempfile::tempdir().unwrap();
            let path = root.path().join("b.sock");
            let rpc_path = root.path().join("b.rpc");
            let listener = UnixListener::bind(&path).unwrap();
            let requests = UnixListener::bind(&rpc_path).unwrap();
            let (wire, mut server) = tokio::io::duplex(128 * 1024);
            let (rd, wr) = tokio::io::split(wire);
            let task = tokio::spawn(run_with_requests(listener, None, Some((requests, "scope".into())), rd, wr));
            let mut broker = UnixStream::connect(&path).await.unwrap();
            let (broker_id, tag, _) = frame(&mut server).await;
            assert_eq!(tag, T_OPEN);
            let mut clients = Vec::new(); let mut ids = Vec::new();
            for name in ["first", "second"] {
                let mut client = UnixStream::connect(&rpc_path).await.unwrap();
                let body = serde_json::to_vec(&serde_json::json!({"scope":"scope","request":{"op":"get","path":format!("/fsread?path={name}")}})).unwrap();
                client.write_all(&encode(7, T_REQ, &body)).await.unwrap();
                let (id, tag, payload) = frame(&mut server).await;
                assert_eq!(tag, T_REQ); assert_ne!(id, broker_id);
                let body: serde_json::Value = serde_json::from_slice(&payload).unwrap();
                assert_eq!(body["op"], "get"); assert!(body.get("scope").is_none());
                ids.push(id); clients.push(client);
            }
            assert_ne!(ids[0], ids[1]);
            for i in [1usize, 0] {
                server.write_all(&encode(ids[i], T_RES, &[0, 200, i as u8])).await.unwrap();
            }
            for (i, client) in clients.iter_mut().enumerate() {
                assert_eq!(frame(client).await, (7, T_RES, vec![0, 200, i as u8]));
            }
            broker.write_all(b"still-alive").await.unwrap();
            loop {
                let (id, tag, bytes) = frame(&mut server).await;
                if id==broker_id && tag==T_DATA_IN { assert_eq!(bytes,b"still-alive"); break; }
                assert_eq!(tag,T_CLOSE);
            }
            server.write_all(&encode(broker_id,T_DATA_OUT,b"ok")).await.unwrap();
            let mut ok=[0;2]; broker.read_exact(&mut ok).await.unwrap(); assert_eq!(&ok,b"ok");
            drop(server); assert!(task.await.unwrap().is_err());
        }).await.unwrap();
    }

    #[tokio::test]
    async fn changed_accounts_commands_and_bulk_requests_never_reach_the_shared_wire() {
        tokio::time::timeout(Duration::from_secs(3), async {
            let root=tempfile::tempdir().unwrap();
            let path=root.path().join("b.sock"); let rpc_path=root.path().join("b.rpc");
            let listener=UnixListener::bind(&path).unwrap(); let requests=UnixListener::bind(&rpc_path).unwrap();
            let (wire,mut server)=tokio::io::duplex(4096); let (rd,wr)=tokio::io::split(wire);
            let task=tokio::spawn(run_with_requests(listener,None,Some((requests,"current".into())),rd,wr));
            for body in [
                serde_json::json!({"scope":"previous","request":{"op":"get","path":"/remote-info"}}),
                serde_json::json!({"scope":"current","request":{"op":"post","path":"/remote-info"}}),
                serde_json::json!({"scope":"current","request":{"op":"get","path":"/fsbytes?path=x"}}),
            ] {
                let mut client=UnixStream::connect(&rpc_path).await.unwrap();
                client.write_all(&encode(1,T_REQ,&serde_json::to_vec(&body).unwrap())).await.unwrap();
                let mut byte=[0]; assert_eq!(client.read(&mut byte).await.unwrap(),0);
                assert_eq!(frame(&mut server).await.1,T_CLOSE,"no rejected request is forwarded");
            }
            drop(server); assert!(task.await.unwrap().is_err());
        }).await.unwrap();
    }

    #[tokio::test]
    async fn new_frames_never_overtake_a_backlog_when_a_queue_slot_opens() {
        let (tx, mut rx) = mpsc::channel(1);
        let mut peer = Peer::new(tx);
        assert!(peer.push((T_DATA_OUT, vec![1])));
        assert!(peer.push((T_DATA_OUT, vec![2])));
        assert_eq!(rx.recv().await.unwrap().1, vec![1]);
        assert!(peer.push((T_DATA_OUT, vec![3])));
        let mut peers = HashMap::from([(1, peer)]);
        flush_backlog(&mut peers);
        assert_eq!(rx.recv().await.unwrap().1, vec![2]);
        flush_backlog(&mut peers);
        assert_eq!(rx.recv().await.unwrap().1, vec![3]);
        assert_eq!(peers[&1].backlog_bytes, 0);
    }

    async fn frame<R: AsyncRead + Unpin>(rd: &mut R) -> (u32, u8, Vec<u8>) {
        let mut header = [0; 9];
        rd.read_exact(&mut header).await.unwrap();
        let len = u32::from_be_bytes(header[5..9].try_into().unwrap()) as usize;
        let mut bytes = header.to_vec();
        bytes.resize(9 + len, 0);
        rd.read_exact(&mut bytes[9..]).await.unwrap();
        let (id, tag, payload, _) = decode(&bytes).unwrap().unwrap();
        (id, tag, payload)
    }

    async fn try_frame<R: AsyncRead + Unpin>(rd: &mut R) -> Option<(u32, u8, Vec<u8>)> {
        let mut header = [0; 9];
        if rd.read_exact(&mut header).await.is_err() {
            return None;
        }
        let len = u32::from_be_bytes(header[5..9].try_into().unwrap()) as usize;
        let mut bytes = header.to_vec();
        bytes.resize(9 + len, 0);
        rd.read_exact(&mut bytes[9..]).await.ok()?;
        let (id, tag, payload, _) = decode(&bytes).unwrap().unwrap();
        Some((id, tag, payload))
    }

    async fn collect(
        rx: &mut mpsc::Receiver<(u32, u8)>,
        seen: &mut Vec<(u32, u8)>,
        want: Option<(u32, u8)>,
        within: Duration,
    ) -> bool {
        let deadline = tokio::time::Instant::now() + within;
        loop {
            while let Ok(e) = rx.try_recv() {
                seen.push(e);
            }
            if want.is_some_and(|want| seen.contains(&want)) {
                return true;
            }
            let left = deadline.saturating_duration_since(tokio::time::Instant::now());
            if left.is_zero() {
                return false;
            }
            if let Ok(Some(e)) = tokio::time::timeout(left, rx.recv()).await {
                seen.push(e);
            } else {
                return false;
            }
        }
    }

    ///
    #[tokio::test]
    async fn slow_client_keeps_its_connection_and_gets_every_byte_in_order() {
        const FRAME: usize = 32 * 1024;
        const COUNT: usize = 128; // 4 MB, twice the size of the queue
        tokio::time::timeout(Duration::from_secs(30), async {
            let root = tempfile::tempdir().unwrap();
            let path = root.path().join("r.sock");
            let listener = UnixListener::bind(&path).unwrap();
            let (wire, mut server) = tokio::io::duplex(64 * 1024);
            let (rd, wr) = tokio::io::split(wire);
            let task = tokio::spawn(run(listener, None, rd, wr));
            let mut client = UnixStream::connect(&path).await.unwrap();
            assert_eq!(frame(&mut server).await.1, T_OPEN);

            let mut body = vec![b'x'; FRAME];
            for i in 0..COUNT {
                body[..8].copy_from_slice(format!("{i:08}").as_bytes());
                server
                    .write_all(&encode(1, T_DATA_OUT, &body))
                    .await
                    .unwrap();
            }
            server.write_all(&encode(1, T_END, &[])).await.unwrap();

            let mut got = Vec::new();
            let mut buf = vec![0; FRAME];
            loop {
                let n = client.read(&mut buf).await.unwrap();
                if n == 0 {
                    break;
                }
                got.extend_from_slice(&buf[..n]);
                tokio::time::sleep(Duration::from_millis(2)).await;
            }
            assert_eq!(
                got.len(),
                FRAME * COUNT,
                "连接被提前关掉了，拿到的是截断的响应"
            );
            for i in 0..COUNT {
                let block = &got[i * FRAME..(i + 1) * FRAME];
                assert_eq!(
                    &block[..8],
                    format!("{i:08}").as_bytes(),
                    "第 {i} 帧的位置上不是第 {i} 帧"
                );
            }
            assert_eq!(frame(&mut server).await.1, T_CLOSE);
            drop(server);
            assert!(task.await.unwrap().is_err());
        })
        .await
        .unwrap();
    }

    #[tokio::test]
    async fn a_client_that_never_reads_is_abandoned_without_stalling_the_others() {
        const FRAME: usize = 32 * 1024;
        const FED: usize = 768;
        tokio::time::timeout(Duration::from_secs(60), async {
            let root = tempfile::tempdir().unwrap();
            let path = root.path().join("r.sock");
            let listener = UnixListener::bind(&path).unwrap();
            let (wire, server) = tokio::io::duplex(64 * 1024);
            let (rd, wr) = tokio::io::split(wire);
            let task = tokio::spawn(run(listener, None, rd, wr));
            let (mut srd, mut swr) = tokio::io::split(server);

            let mut stuck = UnixStream::connect(&path).await.unwrap();
            let (stuck_id, tag, _) = frame(&mut srd).await;
            assert_eq!(tag, T_OPEN);
            let (events_tx, mut events) = mpsc::channel::<(u32, u8)>(256);
            let reader = tokio::spawn(async move {
                while let Some((id, tag, _)) = try_frame(&mut srd).await {
                    if events_tx.send((id, tag)).await.is_err() {
                        break;
                    }
                }
            });
            let mut seen = Vec::new();

            let mut live = UnixStream::connect(&path).await.unwrap();
            let live_id = loop {
                collect(&mut events, &mut seen, None, Duration::from_millis(100)).await;
                if let Some((id, _)) = seen
                    .iter()
                    .copied()
                    .find(|(id, tag)| *tag == T_OPEN && *id != stuck_id)
                {
                    break id;
                }
            };

            let body = vec![b'y'; FRAME];
            let mut got = [0; 4];
            for fed in 1..=FED {
                swr.write_all(&encode(stuck_id, T_DATA_OUT, &body))
                    .await
                    .unwrap();
                if fed % 16 == 0 {
                    swr.write_all(&encode(live_id, T_DATA_OUT, b"ping"))
                        .await
                        .unwrap();
                    tokio::time::timeout(Duration::from_secs(2), live.read_exact(&mut got))
                        .await
                        .expect("喂一个不读的客户端时，别人的帧被堵住了")
                        .unwrap();
                    assert_eq!(&got, b"ping");
                }
            }
            let mut relayed = 0usize;
            let mut buf = vec![0; 64 * 1024];
            loop {
                let n = tokio::time::timeout(Duration::from_secs(10), stuck.read(&mut buf))
                    .await
                    .expect("不读的那个被放弃之后还挂在这儿，连接没关")
                    .unwrap();
                if n == 0 {
                    break;
                }
                relayed += n;
            }
            assert!(
                relayed < FED * FRAME,
                "全给转发了，说明没放弃：{relayed} 字节"
            );
            assert!(
                relayed <= PEER_BACKLOG + 64 * FRAME + 4 * 1024 * 1024,
                "垫得太多，内存不受控：{relayed} 字节"
            );

            swr.write_all(&encode(live_id, T_DATA_OUT, b"still"))
                .await
                .unwrap();
            let mut tail = [0; 5];
            tokio::time::timeout(Duration::from_secs(2), live.read_exact(&mut tail))
                .await
                .expect("被关掉的是别人，正常客户端不该受影响")
                .unwrap();
            assert_eq!(&tail, b"still");
            drop(swr);
            reader.abort();
            assert!(task.await.unwrap().is_err());
        })
        .await
        .unwrap();
    }

    #[tokio::test]
    async fn agent_channels_reuse_transport_and_preserve_exit_status_and_binary_broker_bytes() {
        tokio::time::timeout(Duration::from_secs(5), async {
            let root = tempfile::tempdir().unwrap();
            let path = root.path().join("r.sock");
            let agent_path = root.path().join("r.agt");
            let listener = UnixListener::bind(&path).unwrap();
            let agents = UnixListener::bind(&agent_path).unwrap();
            let (wire, mut server) = tokio::io::duplex(4096);
            let (rd, wr) = tokio::io::split(wire);
            let task = tokio::spawn(run(listener, Some(agents), rd, wr));
            let mut broker = UnixStream::connect(&path).await.unwrap();
            let (broker_id, tag, _) = frame(&mut server).await;
            assert_eq!(tag, T_OPEN);
            let open = br#"{"path":"/agent-tools","args":["agent-tools","--json","--offline"]}"#;
            let mut a = UnixStream::connect(&agent_path).await.unwrap();
            a.write_all(&encode(1, T_OPEN, open)).await.unwrap();
            let (aid, tag, body) = frame(&mut server).await;
            assert_eq!((tag, body.as_slice()), (T_OPEN, open.as_slice()));
            let mut b = UnixStream::connect(&agent_path).await.unwrap();
            b.write_all(&encode(1, T_OPEN, open)).await.unwrap();
            let (bid, tag, _) = frame(&mut server).await;
            assert_eq!(tag, T_OPEN);
            assert_ne!(aid, bid);
            assert_ne!(aid, broker_id);
            server
                .write_all(&encode(aid, T_DATA_OUT, b"download progress\n"))
                .await
                .unwrap();
            server
                .write_all(&encode(bid, T_DATA_OUT, b"{\"tools\":[]}\n"))
                .await
                .unwrap();
            server
                .write_all(&encode(aid, T_END, b"installer exited 7"))
                .await
                .unwrap();
            server.write_all(&encode(bid, T_END, &[])).await.unwrap();
            assert_eq!(
                frame(&mut a).await,
                (1, T_DATA_OUT, b"download progress\n".to_vec())
            );
            assert_eq!(
                frame(&mut a).await,
                (1, T_END, b"installer exited 7".to_vec())
            );
            assert_eq!(
                frame(&mut b).await,
                (1, T_DATA_OUT, b"{\"tools\":[]}\n".to_vec())
            );
            assert_eq!(frame(&mut b).await, (1, T_END, vec![]));
            server
                .write_all(&encode(broker_id, T_DATA_OUT, b"\0\xffbroker\n"))
                .await
                .unwrap();
            let mut bytes = [0; 9];
            broker.read_exact(&mut bytes).await.unwrap();
            assert_eq!(&bytes, b"\0\xffbroker\n");
            drop(server);
            assert!(task.await.unwrap().is_err());
        })
        .await
        .unwrap();
    }

    #[tokio::test]
    async fn agent_listener_rejects_other_endpoints_and_oversized_open_without_forwarding() {
        tokio::time::timeout(Duration::from_secs(5), async {
            let root = tempfile::tempdir().unwrap();
            let path = root.path().join("r.sock");
            let agent_path = root.path().join("r.agt");
            let listener = UnixListener::bind(&path).unwrap();
            let agents = UnixListener::bind(&agent_path).unwrap();
            let (wire, mut server) = tokio::io::duplex(4096);
            let (rd, wr) = tokio::io::split(wire);
            let task = tokio::spawn(run(listener, Some(agents), rd, wr));
            let mut a = UnixStream::connect(&agent_path).await.unwrap();
            a.write_all(&encode(
                1,
                T_OPEN,
                br#"{"path":"/b/local","args":["agent-tools"]}"#,
            ))
            .await
            .unwrap();
            assert_eq!(frame(&mut server).await.1, T_CLOSE);
            assert_eq!(a.read(&mut [0]).await.unwrap(), 0);
            let mut b = UnixStream::connect(&agent_path).await.unwrap();
            let mut header = encode(1, T_OPEN, &[]);
            header[5..].copy_from_slice(&(65537u32).to_be_bytes());
            b.write_all(&header).await.unwrap();
            assert_eq!(frame(&mut server).await.1, T_CLOSE);
            assert_eq!(b.read(&mut [0]).await.unwrap(), 0);
            drop(server);
            assert!(task.await.unwrap().is_err());
        })
        .await
        .unwrap();
    }

    #[tokio::test]
    async fn concurrent_clients_keep_binary_bytes_separate_and_eof_closes_everyone() {
        tokio::time::timeout(Duration::from_secs(5), async {
            let path = std::env::temp_dir().join(format!("texo-mux-{}.sock", std::process::id()));
            let _ = std::fs::remove_file(&path);
            let listener = UnixListener::bind(&path).unwrap();
            let (ssh, mut server) = tokio::io::duplex(64);
            let (rd, wr) = tokio::io::split(ssh);
            let task = tokio::spawn(run(listener, None, rd, wr));
            let mut a = UnixStream::connect(&path).await.unwrap();
            let (aid, tag, _) = frame(&mut server).await;
            assert_eq!(tag, T_OPEN);
            let mut b = UnixStream::connect(&path).await.unwrap();
            let (bid, tag, _) = frame(&mut server).await;
            assert_eq!(tag, T_OPEN);
            assert_ne!(aid, bid);
            a.write_all(b"{\"req\":\"hello\"}\n").await.unwrap();
            b.write_all(b"\0\xff\x80binary\n").await.unwrap();
            let mut received = HashMap::new();
            for _ in 0..2 {
                let (id, tag, bytes) = frame(&mut server).await;
                assert_eq!(tag, T_DATA_IN);
                received.insert(id, bytes);
            }
            assert_eq!(received[&aid], b"{\"req\":\"hello\"}\n");
            assert_eq!(received[&bid], b"\0\xff\x80binary\n");
            for byte in encode(bid, T_DATA_OUT, b"\xff\0B") {
                server.write_all(&[byte]).await.unwrap();
            }
            server
                .write_all(&encode(aid, T_DATA_OUT, b"A\n"))
                .await
                .unwrap();
            let mut got = [0; 3];
            b.read_exact(&mut got).await.unwrap();
            assert_eq!(&got, b"\xff\0B");
            a.read_exact(&mut got[..2]).await.unwrap();
            assert_eq!(&got[..2], b"A\n");
            drop(a);
            let (id, tag, _) = frame(&mut server).await;
            assert_eq!((id, tag), (aid, T_CLOSE));
            server
                .write_all(&encode(bid, T_DATA_OUT, b"ok"))
                .await
                .unwrap();
            b.read_exact(&mut got[..2]).await.unwrap();
            assert_eq!(&got[..2], b"ok");
            drop(server);
            assert!(task.await.unwrap().is_err());
            assert_eq!(b.read(&mut got).await.unwrap(), 0);
            let _ = std::fs::remove_file(path);
        })
        .await
        .unwrap();
    }
}
