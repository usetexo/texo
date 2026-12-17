//! Authenticated ctx stdio inside the virtual network. Each server contributes
//! fresh randomness, so replaying a captured client handshake cannot replay RPCs.
use crate::relay_crypto::{EPOCH_LEN, MAX_RECORD, Session};
use anyhow::{Context, Result, bail};
use std::sync::atomic::{AtomicBool, Ordering};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, DuplexStream};
const MAGIC: &[u8; 8] = b"CTXNET1\0";
const DATA: u8 = 1;
const PING: u8 = 2;
const PONG: u8 = 3;
const DATA_ZSTD: u8 = 4;
const BLOCK_SIZE: usize = 32 * 1024;
const COMPRESS_MIN: usize = 1024;
// These are encrypted heartbeats, sent only after mutual authentication. A
// legacy peer echoes OFFER unchanged; only an explicit, different ACK enables
// compression. Ordinary data never waits for capability negotiation.
const ZSTD_OFFER: &[u8; 8] = b"CTXZS001";
const ZSTD_ACK: &[u8; 8] = b"CTXZA001";

pub(crate) fn encode_data(
    body: &[u8],
    enabled: bool,
    compressor: &mut Option<zstd::bulk::Compressor<'static>>,
) -> Result<Vec<u8>> {
    if enabled && body.len() >= COMPRESS_MIN {
        if compressor.is_none() {
            *compressor = Some(zstd::bulk::Compressor::new(1)?);
        }
        // Independent frames: reuse the allocation, never a previous block's
        // dictionary/history. Include the length prefix in the savings check.
        let compressed = compressor.as_mut().unwrap().compress(body)?;
        if compressed.len() + 4 <= body.len() - body.len() / 10 {
            let mut record = Vec::with_capacity(5 + compressed.len());
            record.push(DATA_ZSTD);
            record.extend_from_slice(&(body.len() as u32).to_be_bytes());
            record.extend_from_slice(&compressed);
            return Ok(record);
        }
    }
    let mut record = Vec::with_capacity(1 + body.len());
    record.push(DATA);
    record.extend_from_slice(body);
    Ok(record)
}

pub(crate) fn decode_compressed(
    body: &[u8],
    decompressor: &mut Option<zstd::bulk::Decompressor<'static>>,
) -> Result<Vec<u8>> {
    if body.len() < 5 || body.len() > BLOCK_SIZE {
        bail!("Invalid virtual network compressed record length");
    }
    let expected = u32::from_be_bytes(body[..4].try_into().unwrap()) as usize;
    if !(COMPRESS_MIN..=BLOCK_SIZE).contains(&expected) || body.len() >= expected {
        bail!("Virtual network decompressed length out of range");
    }
    let frame = &body[4..];
    // Accept exactly one frame, without trailing bytes or concatenated frames.
    let size = zstd::zstd_safe::find_frame_compressed_size(frame)
        .map_err(|_| anyhow::anyhow!("Invalid virtual network compressed frame"))?;
    if size != frame.len() {
        bail!("Virtual network compressed frame contains trailing data");
    }
    if decompressor.is_none() {
        let mut decoder = zstd::bulk::Decompressor::new()?;
        decoder.window_log_max(15)?;
        *decompressor = Some(decoder);
    }
    // The peer's length is checked before allocation and is also the decoder's
    // hard output cap, including frames with a false/absent content-size field.
    let plain = decompressor.as_mut().unwrap().decompress(frame, expected)?;
    if plain.len() != expected {
        bail!("Virtual network decompressed length mismatch");
    }
    Ok(plain)
}
fn session(key: &[u8; 32], client: &[u8; 16], server: &[u8; 16], initiator: bool) -> Session {
    let mut info = client.to_vec();
    info.extend(server);
    let mut derived = zeroize::Zeroizing::new([0u8; 32]);
    hkdf::Hkdf::<sha2::Sha256>::new(Some(b"texo-network-stdio/v1"), key)
        .expand(&info, &mut *derived)
        .expect("HKDF length");
    Session::new(&derived, client, initiator)
}
pub async fn handshake<S: AsyncRead + AsyncWrite + Unpin>(
    socket: &mut S,
    key: &[u8; 32],
    initiator: bool,
) -> Result<Session> {
    let mut client = [0; EPOCH_LEN];
    let mut server = [0; EPOCH_LEN];
    let mut magic = [0; 8];
    if initiator {
        client = rand::random();
        let mut hello = [0; 8 + EPOCH_LEN];
        hello[..8].copy_from_slice(MAGIC);
        hello[8..].copy_from_slice(&client);
        socket.write_all(&hello).await?;
        socket.flush().await?;
        socket.read_exact(&mut magic).await?;
        socket.read_exact(&mut server).await?;
    } else {
        socket.read_exact(&mut magic).await?;
        socket.read_exact(&mut client).await?;
        if &magic != MAGIC {
            bail!("Unsupported virtual network protocol version");
        }
        server = rand::random();
        let mut hello = [0; 8 + EPOCH_LEN];
        hello[..8].copy_from_slice(MAGIC);
        hello[8..].copy_from_slice(&server);
        socket.write_all(&hello).await?;
        socket.flush().await?;
    }
    if &magic != MAGIC {
        bail!("Unsupported virtual network protocol version");
    }
    let mut session = session(key, &client, &server, initiator);
    let client_proof = b"texo-network/auth/client/v1";
    let server_proof = b"texo-network/auth/server/v1";
    if initiator {
        socket.write_all(&session.seal(client_proof)?).await?;
        verify_proof(socket, &mut session, server_proof).await?;
    } else {
        verify_proof(socket, &mut session, client_proof).await?;
        socket.write_all(&session.seal(server_proof)?).await?;
    }
    socket.flush().await?;
    Ok(session)
}
async fn verify_proof<S: AsyncRead + Unpin>(
    socket: &mut S,
    session: &mut Session,
    expected: &[u8],
) -> Result<()> {
    let len = socket.read_u32().await? as usize;
    if !(16..=256).contains(&len) {
        bail!("Invalid virtual network authentication frame");
    }
    let mut record = (len as u32).to_be_bytes().to_vec();
    record.resize(len + 4, 0);
    socket.read_exact(&mut record[4..]).await?;
    let (proof, used) = session.open(&record)?.context("Incomplete virtual network authentication")?;
    if used != record.len() || proof != expected {
        bail!("Virtual network application authentication failed");
    }
    Ok(())
}
pub fn bridge<S>(socket: S, session: Session) -> (DuplexStream, tokio::task::JoinHandle<Result<()>>)
where
    S: AsyncRead + AsyncWrite + Unpin + Send + 'static,
{
    let (stream, wire) = tokio::io::duplex(256 * 1024);
    let task = tokio::spawn(async move {
        let (mut seal, mut open) = session.split();
        let (mut net_read, mut net_write) = tokio::io::split(socket);
        let (mut app_read, mut app_write) = tokio::io::split(wire);
        let (pongs, mut pong) = tokio::sync::mpsc::channel::<Vec<u8>>(8);
        let (seen, last_seen) = tokio::sync::watch::channel(tokio::time::Instant::now());
        let peer_zstd = AtomicBool::new(false);
        let incoming = async {
            let mut offered_zstd = false;
            let mut decompressor = None;
            let mut pending = Vec::new();
            let mut bytes = vec![0; BLOCK_SIZE];
            loop {
                let n = net_read.read(&mut bytes).await?;
                if n == 0 {
                    bail!("Virtual network connection closed");
                }
                if pending.len() + n > MAX_RECORD + 20 {
                    bail!("Virtual network record exceeds the limit");
                }
                pending.extend_from_slice(&bytes[..n]);
                while let Some((plain, used)) = open.open(&pending)? {
                    pending.drain(..used);
                    seen.send_replace(tokio::time::Instant::now());
                    let decoded;
                    let data = match plain.split_first() {
                        Some((&DATA, body)) => Some(body),
                        Some((&DATA_ZSTD, body)) if offered_zstd => {
                            decoded = decode_compressed(body, &mut decompressor)?;
                            Some(decoded.as_slice())
                        }
                        Some((&PING, nonce)) if nonce.len() == 8 => {
                            let reply = if nonce == ZSTD_OFFER {
                                offered_zstd = true;
                                ZSTD_ACK.as_slice()
                            } else {
                                nonce
                            };
                            pongs
                                .send(reply.to_vec())
                                .await
                                .context("Virtual network heartbeat closed")?;
                            None
                        }
                        Some((&PONG, nonce)) if nonce.len() == 8 => {
                            if nonce == ZSTD_ACK && !peer_zstd.swap(true, Ordering::Relaxed) {
                                tracing::debug!("Virtual network on-demand compression negotiated");
                            }
                            None
                        }
                        _ => bail!("Invalid virtual network record type"),
                    };
                    if let Some(body) = data {
                        tokio::time::timeout(
                            std::time::Duration::from_secs(10),
                            app_write.write_all(body),
                        )
                        .await
                        .context("Virtual network client reader fell behind")??;
                    }
                }
            }
            #[allow(unreachable_code)]
            Ok::<(), anyhow::Error>(())
        };
        let outgoing = async {
            let mut offer = vec![PING];
            offer.extend_from_slice(ZSTD_OFFER);
            tokio::time::timeout(
                std::time::Duration::from_secs(10),
                net_write.write_all(&seal.seal(&offer)?),
            )
            .await
            .context("Virtual network capability send timed out")??;
            let mut compressor = None;
            let mut bytes = vec![0; BLOCK_SIZE];
            let mut ping = tokio::time::interval(std::time::Duration::from_secs(5));
            loop {
                let plain = tokio::select! {
                    read=app_read.read(&mut bytes)=>{let n=read?;if n==0{return Ok::<(),anyhow::Error>(());}encode_data(&bytes[..n],peer_zstd.load(Ordering::Relaxed),&mut compressor)?},
                    Some(nonce)=pong.recv()=>{let mut p=vec![PONG];p.extend(nonce);p},
                    _=ping.tick()=>{if last_seen.borrow().elapsed()>std::time::Duration::from_secs(20){bail!("Virtual network peer did not respond");}let mut p=vec![PING];p.extend(rand::random::<u64>().to_be_bytes());p},
                };
                tokio::time::timeout(
                    std::time::Duration::from_secs(10),
                    net_write.write_all(&seal.seal(&plain)?),
                )
                .await
                .context("Virtual network write timed out")??;
            }
        };
        tokio::select! {result=incoming=>result,result=outgoing=>result}
    });
    (stream, task)
}
#[cfg(test)]
mod tests {
    use super::*;
    use std::{
        pin::Pin,
        sync::{Arc, atomic::AtomicUsize},
        task::{Context as TaskContext, Poll},
    };

    struct MeasuredSocket {
        socket: tokio::net::TcpStream,
        sent: Arc<AtomicUsize>,
    }
    impl AsyncRead for MeasuredSocket {
        fn poll_read(
            mut self: Pin<&mut Self>,
            cx: &mut TaskContext<'_>,
            buf: &mut tokio::io::ReadBuf<'_>,
        ) -> Poll<std::io::Result<()>> {
            Pin::new(&mut self.socket).poll_read(cx, buf)
        }
    }
    impl AsyncWrite for MeasuredSocket {
        fn poll_write(
            mut self: Pin<&mut Self>,
            cx: &mut TaskContext<'_>,
            bytes: &[u8],
        ) -> Poll<std::io::Result<usize>> {
            let result = Pin::new(&mut self.socket).poll_write(cx, bytes);
            if let Poll::Ready(Ok(n)) = &result {
                self.sent.fetch_add(*n, Ordering::Relaxed);
            }
            result
        }
        fn poll_flush(
            mut self: Pin<&mut Self>,
            cx: &mut TaskContext<'_>,
        ) -> Poll<std::io::Result<()>> {
            Pin::new(&mut self.socket).poll_flush(cx)
        }
        fn poll_shutdown(
            mut self: Pin<&mut Self>,
            cx: &mut TaskContext<'_>,
        ) -> Poll<std::io::Result<()>> {
            Pin::new(&mut self.socket).poll_shutdown(cx)
        }
    }

    #[tokio::test]
    async fn real_tcp_mixed_content_preserves_bytes_and_reduces_encrypted_wire_size() {
        tokio::time::timeout(std::time::Duration::from_secs(5), async {
            let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
            let (client, server) = tokio::join!(tokio::net::TcpStream::connect(listener.local_addr().unwrap()), listener.accept());
            let sent = Arc::new(AtomicUsize::new(0));
            let mut a = MeasuredSocket { socket: client.unwrap(), sent: sent.clone() };
            let mut b = MeasuredSocket { socket: server.unwrap().0, sent: sent.clone() };
            a.socket.set_nodelay(true).unwrap();
            b.socket.set_nodelay(true).unwrap();
            let (left, right) = tokio::join!(handshake(&mut a, &[37; 32], true), handshake(&mut b, &[37; 32], false));
            let (a, at) = bridge(a, left.unwrap());
            let (b, bt) = bridge(b, right.unwrap());
            let (_at, _bt) = (crate::p2p::AbortTask(at), crate::p2p::AbortTask(bt));
            let (mut ar, mut aw) = tokio::io::split(a);
            let (mut br, mut bw) = tokio::io::split(b);
            // A first flight intentionally remains raw while negotiation runs.
            // Complete a normal small request/response before measuring a warm
            // connection, rather than depending on a local TCP scheduling delay.
            aw.write_all(b"ready").await.unwrap();
            let mut ready = [0; 5];
            br.read_exact(&mut ready).await.unwrap();
            bw.write_all(&ready).await.unwrap();
            ar.read_exact(&mut ready).await.unwrap();
            let mut payload = include_bytes!("relay_client.rs").repeat(3);
            payload.extend((0..2 * BLOCK_SIZE).map(|_| rand::random::<u8>()));
            let reply: Vec<u8> = payload.iter().rev().copied().collect();
            let mut got = vec![0; payload.len()];
            let mut got_reply = vec![0; reply.len()];
            tokio::try_join!(
                aw.write_all(&payload), bw.write_all(&reply),
                ar.read_exact(&mut got_reply), br.read_exact(&mut got)
            ).unwrap();
            assert_eq!(got, payload);
            assert_eq!(got_reply, reply);
            let wire = sent.load(Ordering::Relaxed);
            let plain = payload.len() + reply.len();
            assert!(wire < plain * 3 / 4, "compression was not used on the real stream: {wire}/{plain}");
            eprintln!("real TCP mixed fixture: {plain} application bytes -> {wire} authenticated wire bytes (includes handshake/heartbeats)");
        }).await.unwrap();
    }

    fn text_block() -> Vec<u8> {
        let line = b"{\"event\":\"agent.output\",\"session\":\"sample-session\",\"text\":\"build completed, waiting for next request\"}\n";
        line.iter().copied().cycle().take(BLOCK_SIZE).collect()
    }

    #[test]
    fn compression_is_lossless_independent_and_used_only_when_worthwhile() {
        let mut encoder = None;
        let mut decoder = None;
        let text = text_block();
        assert_eq!(encode_data(&text, false, &mut encoder).unwrap()[0], DATA);
        assert!(encoder.is_none(), "old peers never allocate a compressor");
        assert_eq!(encode_data(b"key", true, &mut encoder).unwrap(), b"\x01key");
        assert!(
            encoder.is_none(),
            "small messages never allocate a compressor"
        );
        let first = encode_data(&text, true, &mut encoder).unwrap();
        assert_eq!(first[0], DATA_ZSTD);
        assert_eq!(decode_compressed(&first[1..], &mut decoder).unwrap(), text);
        let random: Vec<u8> = (0..BLOCK_SIZE).map(|_| rand::random()).collect();
        let raw = encode_data(&random, true, &mut encoder).unwrap();
        assert_eq!(raw[0], DATA);
        assert_eq!(&raw[1..], random);
        let second = encode_data(&text, true, &mut encoder).unwrap();
        assert_eq!(first, second, "earlier blocks do not become a dictionary");
        assert_eq!(decode_compressed(&second[1..], &mut None).unwrap(), text);
        eprintln!(
            "zstd fixture: {} plaintext bytes -> {} record bytes",
            text.len(),
            first.len()
        );
    }

    #[test]
    fn corrupt_oversized_and_ambiguous_compressed_frames_are_rejected() {
        let record = encode_data(&text_block(), true, &mut None).unwrap();
        let valid = &record[1..];
        for expected in [0, COMPRESS_MIN - 1, BLOCK_SIZE + 1, u32::MAX as usize] {
            let mut bad = valid.to_vec();
            bad[..4].copy_from_slice(&(expected as u32).to_be_bytes());
            assert!(decode_compressed(&bad, &mut None).is_err());
        }
        for bad in [&[][..], &valid[..4], &valid[..valid.len() - 1]] {
            assert!(decode_compressed(bad, &mut None).is_err());
        }
        let mut wrong_length = valid.to_vec();
        wrong_length[..4].copy_from_slice(&((BLOCK_SIZE - 1) as u32).to_be_bytes());
        assert!(decode_compressed(&wrong_length, &mut None).is_err());
        let mut trailing = valid.to_vec();
        trailing.push(0);
        assert!(decode_compressed(&trailing, &mut None).is_err());
        let mut concatenated = valid.to_vec();
        concatenated.extend_from_slice(&valid[4..]);
        assert!(decode_compressed(&concatenated, &mut None).is_err());
        let mut oversized = (BLOCK_SIZE as u32).to_be_bytes().to_vec();
        oversized.extend(zstd::bulk::compress(&vec![b'x'; 1024 * 1024], 1).unwrap());
        assert!(
            decode_compressed(&oversized, &mut None).is_err(),
            "expansion is capped even when the declared length lies"
        );
        let mut malformed = valid.to_vec();
        malformed[4] ^= 0xff;
        assert!(decode_compressed(&malformed, &mut None).is_err());
    }

    async fn read_record<S: AsyncRead + Unpin>(
        socket: &mut S,
        opener: &mut crate::relay_crypto::Opener,
    ) -> Vec<u8> {
        let len = socket.read_u32().await.unwrap() as usize;
        assert!(len <= MAX_RECORD + 16);
        let mut record = (len as u32).to_be_bytes().to_vec();
        record.resize(len + 4, 0);
        socket.read_exact(&mut record[4..]).await.unwrap();
        let (plain, used) = opener.open(&record).unwrap().unwrap();
        assert_eq!(used, record.len());
        plain
    }

    async fn read_data<S: AsyncRead + Unpin>(
        socket: &mut S,
        opener: &mut crate::relay_crypto::Opener,
    ) -> Vec<u8> {
        loop {
            let plain = read_record(socket, opener).await;
            if !matches!(plain[0], PING | PONG) {
                return plain;
            }
        }
    }

    #[tokio::test]
    async fn capability_ack_enables_both_directions_without_delaying_earlier_data() {
        tokio::time::timeout(std::time::Duration::from_secs(3), async {
            let (mut a, mut b) = tokio::io::duplex(128 * 1024);
            let (left, right) = tokio::join!(
                handshake(&mut a, &[19; 32], true),
                handshake(&mut b, &[19; 32], false)
            );
            let (mut app, task) = bridge(a, left.unwrap());
            let _task = crate::p2p::AbortTask(task);
            let (mut seal, mut open) = right.unwrap().split();
            let offer = read_record(&mut b, &mut open).await;
            assert_eq!(&offer, &[&[PING][..], ZSTD_OFFER].concat());
            // A silent/old peer must not delay even a compressible large block.
            let text = text_block();
            app.write_all(&text).await.unwrap();
            let before_ack = read_data(&mut b, &mut open).await;
            assert_eq!(before_ack[0], DATA);
            assert_eq!(&before_ack[1..], text);
            let mut control = vec![PING];
            control.extend_from_slice(ZSTD_OFFER);
            b.write_all(&seal.seal(&control).unwrap()).await.unwrap();
            control[0] = PONG;
            control[1..].copy_from_slice(ZSTD_ACK);
            b.write_all(&seal.seal(&control).unwrap()).await.unwrap();
            let compressed = encode_data(&text, true, &mut None).unwrap();
            b.write_all(&seal.seal(&compressed).unwrap()).await.unwrap();
            let mut incoming = vec![0; text.len()];
            app.read_exact(&mut incoming).await.unwrap();
            assert_eq!(incoming, text);
            app.write_all(&text).await.unwrap();
            let after_ack = read_data(&mut b, &mut open).await;
            assert_eq!(after_ack[0], DATA_ZSTD);
            assert_eq!(decode_compressed(&after_ack[1..], &mut None).unwrap(), text);
        })
        .await
        .unwrap();
    }

    // This fixture implements the original DATA/PING/PONG behavior independently
    // of the new bridge: in particular a legacy PING reply is an exact echo.
    async fn legacy_echo<S: AsyncRead + AsyncWrite + Unpin>(
        mut socket: S,
        session: Session,
        total: usize,
    ) {
        let (mut seal, mut open) = session.split();
        let mut received = 0;
        while received < total {
            let mut plain = read_record(&mut socket, &mut open).await;
            match plain[0] {
                DATA => received += plain.len() - 1,
                PING => plain[0] = PONG,
                PONG => continue,
                other => panic!("legacy peer received unsupported record {other}"),
            }
            socket.write_all(&seal.seal(&plain).unwrap()).await.unwrap();
        }
    }

    #[tokio::test]
    async fn legacy_clients_and_servers_echoing_capabilities_stay_uncompressed() {
        for initiator in [true, false] {
            tokio::time::timeout(std::time::Duration::from_secs(3), async {
                let (mut a, mut b) = tokio::io::duplex(128 * 1024);
                let (left, right) = tokio::join!(
                    handshake(&mut a, &[23; 32], initiator),
                    handshake(&mut b, &[23; 32], !initiator)
                );
                let (mut app, task) = bridge(a, left.unwrap());
                let _task = crate::p2p::AbortTask(task);
                let text = text_block().repeat(4);
                let peer = tokio::spawn(legacy_echo(b, right.unwrap(), text.len() + 5));
                // Complete a small round trip first, so the legacy capability
                // echo is definitely consumed before the subsequent large data.
                app.write_all(b"ready").await.unwrap();
                let mut ready = [0; 5];
                app.read_exact(&mut ready).await.unwrap();
                assert_eq!(&ready, b"ready");
                let (mut reader, mut writer) = tokio::io::split(app);
                let mut received = vec![0; text.len()];
                tokio::try_join!(writer.write_all(&text), reader.read_exact(&mut received))
                    .unwrap();
                assert_eq!(received, text);
                peer.await.unwrap();
            })
            .await
            .unwrap();
        }
    }

    #[tokio::test]
    async fn compressed_records_before_an_authenticated_offer_are_rejected() {
        let (mut a, mut b) = tokio::io::duplex(4096);
        let (left, right) = tokio::join!(
            handshake(&mut a, &[31; 32], true),
            handshake(&mut b, &[31; 32], false)
        );
        let (_app, task) = bridge(a, left.unwrap());
        let (mut seal, _) = right.unwrap().split();
        let compressed = encode_data(&text_block(), true, &mut None).unwrap();
        b.write_all(&seal.seal(&compressed).unwrap()).await.unwrap();
        let result = tokio::time::timeout(std::time::Duration::from_secs(1), task)
            .await
            .unwrap()
            .unwrap();
        assert!(result.unwrap_err().to_string().contains("record type"));
    }
    #[tokio::test]
    async fn authenticated_virtual_network_stream_is_duplex_and_rejects_wrong_account_keys() {
        for mismatch in [false, true] {
            let (mut a, mut b) = tokio::io::duplex(65536);
            let ka = [1; 32];
            let kb = if mismatch { [2; 32] } else { ka };
            let host = tokio::spawn(async move {
                let session = handshake(&mut b, &kb, false).await?;
                Ok::<_, anyhow::Error>((b, session))
            });
            let ca = handshake(&mut a, &ka, true).await;
            let cb = host.await.unwrap();
            if mismatch {
                assert!(ca.is_err() && cb.is_err());
                continue;
            }
            let (b, cb) = cb.unwrap();
            let (mut a, at) = bridge(a, ca.unwrap());
            let (mut b, bt) = bridge(b, cb);
            let (mut at, _bt) = (crate::p2p::AbortTask(at), crate::p2p::AbortTask(bt));
            a.write_all(b"input").await.unwrap();

            let mut got = [0; 5];
            b.read_exact(&mut got).await.unwrap();
            assert_eq!(&got, b"input");
            b.write_all(b"reply").await.unwrap();
            a.read_exact(&mut got).await.unwrap();
            assert_eq!(&got, b"reply");
            drop(b);
            let _ = tokio::time::timeout(std::time::Duration::from_secs(1), &mut at.0)
                .await
                .unwrap();
        }
    }
    #[test]
    fn captured_records_cannot_replay_under_a_fresh_server_challenge() {
        let key = [7; 32];
        let client = [1; 16];
        let (mut seal, _) = session(&key, &client, &[2; 16], true).split();
        let (_, mut open) = session(&key, &client, &[3; 16], false).split();
        assert!(open.open(&seal.seal(b"side effect").unwrap()).is_err());
    }
    #[tokio::test]
    async fn simultaneous_large_streams_survive_fragmentation_and_backpressure() {
        let (mut a, mut b) = tokio::io::duplex(1024);
        let key = [17; 32];
        let (left, right) = tokio::join!(
            handshake(&mut a, &key, true),
            handshake(&mut b, &key, false)
        );
        let (a, at) = bridge(a, left.unwrap());
        let (b, bt) = bridge(b, right.unwrap());
        let _at = crate::p2p::AbortTask(at);
        let _bt = crate::p2p::AbortTask(bt);
        let (mut ar, mut aw) = tokio::io::split(a);
        let (mut br, mut bw) = tokio::io::split(b);
        let left: Vec<u8> = (0..2 * 1024 * 1024).map(|i| (i % 251) as u8).collect();
        let right: Vec<u8> = left.iter().map(|b| 255 - b).collect();
        let mut got_left = vec![0; left.len()];
        let mut got_right = vec![0; right.len()];
        tokio::time::timeout(std::time::Duration::from_secs(5), async {
            tokio::try_join!(
                aw.write_all(&left),
                bw.write_all(&right),
                ar.read_exact(&mut got_right),
                br.read_exact(&mut got_left)
            )
        })
        .await
        .unwrap()
        .unwrap();
        assert_eq!(got_left, left);
        assert_eq!(got_right, right);
    }
}
