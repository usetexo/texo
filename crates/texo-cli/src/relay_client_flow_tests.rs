use super::*;
use texo_proto::stdio::*;
use std::sync::{
    Arc, Mutex,
    atomic::{AtomicUsize, Ordering},
};

const KEY: [u8; 32] = [87; 32];
struct Gateway {
    address: std::net::SocketAddr,
    disconnect: tokio::sync::watch::Sender<u64>,
    sessions: Arc<Mutex<Arc<crate::multipath::HostSessions>>>,
    accepted: Arc<AtomicUsize>,
    _task: crate::p2p::AbortTask,
}

async fn gateway(sessions: Arc<crate::multipath::HostSessions>, legacy: bool) -> Gateway {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let sessions = Arc::new(Mutex::new(sessions));
    let registry = sessions.clone();
    let accepted = Arc::new(AtomicUsize::new(0));
    let count = accepted.clone();
    let (disconnect, closed) = tokio::sync::watch::channel(0);
    let task = tokio::spawn(async move {
        let mut tasks = tokio::task::JoinSet::new();
        loop {
            tokio::select! {
                connection = listener.accept() => {
                    let (mut socket, _) = connection?;
                    count.fetch_add(1, Ordering::Relaxed);
                    if *closed.borrow() % 2 == 1 { drop(socket); continue; }
                    let sessions = registry.lock().unwrap().clone();
                    let mut closed = closed.clone(); closed.borrow_and_update();
                    tasks.spawn(async move {
                        let serve = async move {
                            if legacy {
                                socket.set_nodelay(true)?;
                                let session = crate::network_stream::handshake(&mut socket, &KEY, false).await?;
                                let (stream, task) = crate::network_stream::bridge(socket, session);
                                let mut bridge = crate::p2p::AbortTask(task);
                                let (read, write) = tokio::io::split(stream);
                                crate::p2p::serve_network(read, write, None).await?;
                                (&mut bridge.0).await??;
                                Ok::<(), anyhow::Error>(())
                            } else {
                                crate::network::serve_connection(socket, KEY, None, sessions).await
                            }
                        };
                        tokio::select! { result = serve => result, _ = closed.changed() => Ok(()) }
                    });
                },
                _ = tasks.join_next(), if !tasks.is_empty() => {},
            }
        }
        #[allow(unreachable_code)]
        Ok(())
    });
    Gateway {
        address,
        disconnect,
        sessions,
        accepted,
        _task: crate::p2p::AbortTask(task),
    }
}

async fn tcp_connection(address: std::net::SocketAddr) -> Result<Connection> {
    let mut socket = tokio::net::TcpStream::connect(address).await?;
    socket.set_nodelay(true)?;
    let session = crate::network_stream::handshake(&mut socket, &KEY, true).await?;
    let (stream, task) = crate::network_stream::bridge(socket, session);
    Ok(Connection {
        stream,
        task,
        transport: "network",
        _peer: None,
    })
}

async fn connect_resumable(
    initial: std::net::SocketAddr,
    replacement: std::net::SocketAddr,
) -> Connection {
    network_session(tcp_connection(initial).await.unwrap(), move |secret| async move {
        resume_network(tcp_connection(replacement).await?, secret).await
    }).await.unwrap()
}

async fn missing_query(connection: &mut Connection, id: u32) {
    tokio::time::timeout(Duration::from_secs(10), async {
        connection
            .stream
            .write_all(&encode(
                id,
                T_REQ,
                br#"{"op":"get","path":"/missing-flow-test"}"#,
            ))
            .await
            .unwrap();
        let (reply, tag, body) = read_frame(&mut connection.stream).await.unwrap();
        assert_eq!((reply, tag), (id, T_RES));
        assert_eq!(&body[..2], &404u16.to_be_bytes());
    })
    .await
    .unwrap();
}

fn dummy_connection(transport: &'static str, dropped: Option<Arc<std::sync::atomic::AtomicBool>>) -> Connection {
    struct DropFlag(Option<Arc<std::sync::atomic::AtomicBool>>);
    impl Drop for DropFlag {
        fn drop(&mut self) {
            if let Some(flag) = &self.0 {
                flag.store(true, Ordering::SeqCst);
            }
        }
    }
    let (stream, _wire) = tokio::io::duplex(1024);
    let task = tokio::spawn(async move {
        let _flag = DropFlag(dropped);
        std::future::pending::<Result<()>>().await
    });
    Connection {
        stream,
        task,
        transport,
        _peer: None,
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn fast_virtual_network_wins_without_dialing_relay_and_recovers_session() {
    let sessions = Arc::new(crate::multipath::HostSessions::default());
    let server = gateway(sessions.clone(), false).await;
    let relay_dials = Arc::new(AtomicUsize::new(0));
    let relay_dials_clone = relay_dials.clone();
    let mut connection = prefer_account_network(
        true,
        ACCOUNT_NETWORK_HEDGE_DELAY,
        ACCOUNT_NETWORK_DIAL_TIMEOUT,
        ACCOUNT_RELAY_DIAL_TIMEOUT,
        move || async move { Ok(Some(connect_resumable(server.address, server.address).await)) },
        move || async move {
            relay_dials_clone.fetch_add(1, Ordering::SeqCst);
            bail!("relay should not be dialed when virtual network is fast")
        },
    )
    .await
    .unwrap();
    assert_eq!(connection.transport, "network");
    assert_eq!(relay_dials.load(Ordering::SeqCst), 0);
    missing_query(&mut connection, 901).await;
    server.disconnect.send_replace(1);
    tokio::time::sleep(Duration::from_millis(100)).await;
    server.disconnect.send_replace(2);
    missing_query(&mut connection, 902).await;
    assert_eq!(sessions.statuses().len(), 1);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn relay_outage_retains_slower_resumable_private_session() {
    let sessions = Arc::new(crate::multipath::HostSessions::default());
    let server = gateway(sessions.clone(), false).await;
    let relay_dials = Arc::new(AtomicUsize::new(0));
    let relay_dials_clone = relay_dials.clone();
    let mut connection = prefer_account_network(
        true,
        Duration::from_millis(20),
        ACCOUNT_NETWORK_DIAL_TIMEOUT,
        ACCOUNT_RELAY_DIAL_TIMEOUT,
        move || async move {
            tokio::time::sleep(Duration::from_millis(80)).await;
            Ok(Some(connect_resumable(server.address, server.address).await))
        },
        move || async move {
            relay_dials_clone.fetch_add(1, Ordering::SeqCst);
            bail!("relay unavailable")
        },
    )
    .await
    .unwrap();
    assert_eq!(connection.transport, "network");
    assert_eq!(relay_dials.load(Ordering::SeqCst), 1);
    missing_query(&mut connection, 903).await;
    server.disconnect.send_replace(1);
    tokio::time::sleep(Duration::from_millis(100)).await;
    server.disconnect.send_replace(2);
    missing_query(&mut connection, 904).await;
    assert_eq!(sessions.statuses().len(), 1);
}

#[tokio::test(start_paused = true)]
async fn slow_virtual_network_hedges_to_relay_and_cancels_slow_path() {
    use std::sync::atomic::AtomicBool;
    struct Dropped(Arc<AtomicBool>);
    impl Drop for Dropped {
        fn drop(&mut self) {
            self.0.store(true, Ordering::SeqCst);
        }
    }
    let network_dropped = Arc::new(AtomicBool::new(false));
    let network_dropped_clone = network_dropped.clone();
    let start = tokio::time::Instant::now();
    let winner = prefer_account_network(
        true,
        ACCOUNT_NETWORK_HEDGE_DELAY,
        ACCOUNT_NETWORK_DIAL_TIMEOUT,
        ACCOUNT_RELAY_DIAL_TIMEOUT,
        move || async move {
            let _guard = Dropped(network_dropped_clone);
            std::future::pending::<Result<Option<Connection>>>().await
        },
        || async move {
            tokio::time::sleep(Duration::from_millis(40)).await;
            Ok(dummy_connection("multipath", None))
        },
    )
    .await
    .unwrap();
    assert_eq!(winner.transport, "multipath");
    assert_eq!(start.elapsed(), Duration::from_millis(1040));
    assert!(
        network_dropped.load(Ordering::SeqCst),
        "slow virtual network dial must be cancelled once relay wins"
    );
}

#[tokio::test(start_paused = true)]
async fn absent_or_failed_virtual_network_opens_relay_immediately() {
    for network_result in [Ok(None), Err(anyhow::anyhow!("connection refused"))] {
        let start = tokio::time::Instant::now();
        let winner = prefer_account_network(
            true,
            ACCOUNT_NETWORK_HEDGE_DELAY,
            ACCOUNT_NETWORK_DIAL_TIMEOUT,
            ACCOUNT_RELAY_DIAL_TIMEOUT,
            move || async move { network_result },
            || async move { Ok(dummy_connection("multipath", None)) },
        )
        .await
        .unwrap();
        assert_eq!(winner.transport, "multipath");
        assert_eq!(start.elapsed(), Duration::ZERO);
    }
}

#[tokio::test]
async fn forced_relay_never_polls_private_network() {
    let result = prefer_account_network(
        false,
        ACCOUNT_NETWORK_HEDGE_DELAY,
        ACCOUNT_NETWORK_DIAL_TIMEOUT,
        ACCOUNT_RELAY_DIAL_TIMEOUT,
        || async move {
            panic!("forced relay must not dial the private network");
        },
        || async move { bail!("relay unavailable") },
    )
    .await;
    assert_eq!(result.err().unwrap().to_string(), "relay unavailable");
}

#[tokio::test(start_paused = true)]
async fn both_failures_preserve_the_relay_error() {
    for network_result in [
        Ok(None),
        Err(anyhow::anyhow!("private network unavailable")),
    ] {
        let result = prefer_account_network(
            true,
            ACCOUNT_NETWORK_HEDGE_DELAY,
            ACCOUNT_NETWORK_DIAL_TIMEOUT,
            ACCOUNT_RELAY_DIAL_TIMEOUT,
            move || async move { network_result },
            || async move { bail!("relay unavailable") },
        )
        .await;
        assert_eq!(result.err().unwrap().to_string(), "relay unavailable");
    }
}

#[tokio::test(start_paused = true)]
async fn simultaneous_readiness_prefers_virtual_network_and_drops_relay() {
    use std::sync::atomic::AtomicBool;
    let relay_dropped = Arc::new(AtomicBool::new(false));
    let relay_dropped_clone = relay_dropped.clone();
    let winner = prefer_account_network(
        true,
        Duration::ZERO,
        ACCOUNT_NETWORK_DIAL_TIMEOUT,
        ACCOUNT_RELAY_DIAL_TIMEOUT,
        || async move {
            tokio::time::sleep(Duration::from_millis(50)).await;
            Ok(Some(dummy_connection("network", None)))
        },
        move || async move {
            let connection = dummy_connection("multipath", Some(relay_dropped_clone));
            tokio::time::sleep(Duration::from_millis(50)).await;
            Ok(connection)
        },
    )
    .await
    .unwrap();
    assert_eq!(winner.transport, "network");
    tokio::task::yield_now().await;
    assert!(
        relay_dropped.load(Ordering::SeqCst),
        "losing relay candidate must be dropped"
    );
}

#[tokio::test(start_paused = true)]
async fn stalled_virtual_network_times_out_and_preserves_relay_error() {
    let start = tokio::time::Instant::now();
    let error = prefer_account_network(
        true,
        ACCOUNT_NETWORK_HEDGE_DELAY,
        ACCOUNT_NETWORK_DIAL_TIMEOUT,
        ACCOUNT_RELAY_DIAL_TIMEOUT,
        || async move { std::future::pending::<Result<Option<Connection>>>().await },
        || async move { bail!("relay unavailable") },
    )
    .await
    .err()
    .unwrap();
    assert_eq!(error.to_string(), "relay unavailable");
    assert_eq!(start.elapsed(), ACCOUNT_NETWORK_DIAL_TIMEOUT);
}

#[tokio::test(start_paused = true)]
async fn cancellation_drops_both_in_flight_dials() {
    use std::sync::atomic::AtomicBool;
    struct Dropped(Arc<AtomicBool>);
    impl Drop for Dropped {
        fn drop(&mut self) {
            self.0.store(true, Ordering::SeqCst);
        }
    }
    let network_dropped = Arc::new(AtomicBool::new(false));
    let relay_dropped = Arc::new(AtomicBool::new(false));
    let n = network_dropped.clone();
    let r = relay_dropped.clone();
    let task = tokio::spawn(async move {
        prefer_account_network(
            true,
            ACCOUNT_NETWORK_HEDGE_DELAY,
            ACCOUNT_NETWORK_DIAL_TIMEOUT,
            ACCOUNT_RELAY_DIAL_TIMEOUT,
            move || async move {
                let _guard = Dropped(n);
                std::future::pending::<Result<Option<Connection>>>().await
            },
            move || async move {
                let _guard = Dropped(r);
                std::future::pending::<Result<Connection>>().await
            },
        )
        .await
    });
    tokio::time::sleep(Duration::from_millis(1100)).await;
    task.abort();
    let _ = task.await;
    assert!(network_dropped.load(Ordering::SeqCst));
    assert!(relay_dropped.load(Ordering::SeqCst));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn unified_host_upgrades_relay_to_network_retires_relay_and_rescues_network_outage() {
    use crate::multipath::{HostSessions, Kind};
    tokio::time::timeout(Duration::from_secs(25), async {
        let sessions = Arc::new(HostSessions::shared());
        let net_server = gateway(sessions.clone(), false).await;
        let (relay_access, relay_disconnect, _relay_gateway) =
            super::tests::multipath_gateway_with_key(sessions.clone(), false, KEY).await;
        let relay_name = "mac-test".to_string();

        // 1. Open logical session on Relay (simulating slow/unavailable Tailscale at startup).
        let mut initial_relay = connect(relay_access.clone(), &relay_name).await.unwrap();
        assert!(multipath_capabilities(&mut initial_relay).await.unwrap());
        let open = session_signal(&mut initial_relay, "/transport/open", None)
            .await
            .unwrap();
        assert_eq!(open["shared_sessions"], 1);
        let secret = open["session"].as_str().unwrap().to_owned();

        let (stream, control, status, actor) =
            crate::multipath::start(Some((Kind::Relay, initial_relay.carrier())), true);
        let mut actor = crate::p2p::AbortTask(actor);
        let net_available = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let net_flag = net_available.clone();
        let net_addr = net_server.address;
        let net_secret = secret.clone();
        let relay_secret = secret.clone();
        let relay_access_bg = relay_access.clone();
        let relay_name_bg = relay_name.clone();
        let dir = tempfile::tempdir().unwrap();
        let cooldown = dir.path().join("cooldown.json");
        let manager_status = status.clone();
        let task = tokio::spawn(async move {
            tokio::select! {
                result = &mut actor.0 => result.context("logical connection exited")?,
                result = maintain_unified_paths(
                    control,
                    manager_status,
                    true,
                    true,
                    false,
                    cooldown,
                    Duration::from_millis(200),
                    move || {
                        let available = net_flag.load(Ordering::SeqCst);
                        let secret = net_secret.clone();
                        async move {
                            if !available {
                                return Ok(None);
                            }
                            let conn = tcp_connection(net_addr).await?;
                            resume_network(conn, secret).await.map(Some)
                        }
                    },
                    move || {
                        let access = relay_access_bg.clone();
                        let name = relay_name_bg.clone();
                        let secret = relay_secret.clone();
                        async move { resume_carrier(access, name, secret).await }
                    },
                    |_| async move { bail!("direct disabled in this test") },
                ) => result,
            }
        });
        let mut connection = Connection {
            stream,
            task,
            transport: "multipath",
            _peer: None,
        };

        // Works immediately on Relay.
        missing_query(&mut connection, 1001).await;
        assert_eq!(status.borrow().active, Some(Kind::Relay));
        assert_eq!(sessions.statuses().len(), 1);

        // 2. Virtual network becomes available: background manager attaches Kind::Network,
        // seamlessly switches active -> Network, and retires idle Relay after settle.
        net_available.store(true, Ordering::SeqCst);
        tokio::time::timeout(Duration::from_secs(8), async {
            loop {
                let s = *status.borrow();
                if s.active == Some(Kind::Network) && !s.relay {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(25)).await;
            }
        })
        .await
        .expect("must upgrade to Network and retire idle Relay");
        missing_query(&mut connection, 1002).await;
        assert_eq!(sessions.statuses().len(), 1);

        // 3. Virtual network fails while Relay is retired: manager rescues the exact same
        // logical session on-demand via Relay!
        net_available.store(false, Ordering::SeqCst);
        net_server.disconnect.send_replace(1);
        tokio::time::timeout(Duration::from_secs(8), async {
            loop {
                let s = *status.borrow();
                if s.active == Some(Kind::Relay) && !s.network {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(25)).await;
            }
        })
        .await
        .expect("must rescue outage on-demand via Relay");
        missing_query(&mut connection, 1003).await;
        assert_eq!(sessions.statuses().len(), 1);

        // 4. Virtual network comes back again: upgrades back to Network and retires Relay again!
        net_server.disconnect.send_replace(2);
        net_available.store(true, Ordering::SeqCst);
        tokio::time::timeout(Duration::from_secs(8), async {
            loop {
                let s = *status.borrow();
                if s.active == Some(Kind::Network) && !s.relay {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(25)).await;
            }
        })
        .await
        .expect("must upgrade back to Network and retire Relay again");
        missing_query(&mut connection, 1004).await;
        assert_eq!(sessions.statuses().len(), 1);
        drop(relay_disconnect);
    })
    .await
    .unwrap();
}

#[tokio::test]
async fn split_host_sessions_do_not_advertise_shared_sessions() {
    let sessions = Arc::new(crate::multipath::HostSessions::default());
    let server = gateway(sessions, false).await;
    let mut conn = tcp_connection(server.address).await.unwrap();
    let (status, body) = exchange(
        &mut conn.stream,
        serde_json::json!({"op":"post","path":"/transport/open"}),
    )
    .await
    .unwrap();
    assert_eq!(status, 200);
    let response: serde_json::Value = serde_json::from_slice(&body).unwrap();
    assert!(response.get("shared_sessions").is_none());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn silent_tcp_carrier_recovers_without_waiting_for_the_old_record_timeout() {
    use std::sync::atomic::AtomicBool;
    tokio::time::timeout(Duration::from_secs(12), async {
        let sessions = Arc::new(crate::multipath::HostSessions::default());
        let server = gateway(sessions.clone(), false).await;
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let proxy = listener.local_addr().unwrap();
        let blackhole = Arc::new(AtomicBool::new(false));
        let stopped = blackhole.clone();
        let target = server.address;
        let proxy_task = tokio::spawn(async move {
            let (client, _) = listener.accept().await?;
            let upstream = tokio::net::TcpStream::connect(target).await?;
            client.set_nodelay(true)?;
            upstream.set_nodelay(true)?;
            let (mut cr, mut cw) = client.into_split();
            let (mut ur, mut uw) = upstream.into_split();
            let stopped2 = stopped.clone();
            let upload = async move {
                let mut bytes = vec![0; 32 * 1024];
                loop {
                    let n = cr.read(&mut bytes).await?;
                    if n == 0 {
                        return Ok::<(), anyhow::Error>(());
                    }
                    if !stopped.load(Ordering::Relaxed) {
                        uw.write_all(&bytes[..n]).await?;
                    }
                }
            };
            let download = async move {
                let mut bytes = vec![0; 32 * 1024];
                loop {
                    let n = ur.read(&mut bytes).await?;
                    if n == 0 {
                        return Ok::<(), anyhow::Error>(());
                    }
                    if !stopped2.load(Ordering::Relaxed) {
                        cw.write_all(&bytes[..n]).await?;
                    }
                }
            };
            tokio::select! { result=upload=>result, result=download=>result }
        });
        let _proxy = crate::p2p::AbortTask(proxy_task);
        let mut connection = connect_resumable(proxy, target).await;
        missing_query(&mut connection, 30).await;
        blackhole.store(true, Ordering::Relaxed);
        let started = std::time::Instant::now();
        missing_query(&mut connection, 31).await;
        let elapsed = started.elapsed();
        assert!(
            elapsed < Duration::from_secs(9),
            "silent carrier recovery took {elapsed:?}"
        );
        assert!(server.accepted.load(Ordering::Relaxed) >= 2);
        assert_eq!(sessions.statuses().len(), 1);
        eprintln!(
            "native silent TCP recovery: {:.3}s, same logical session",
            elapsed.as_secs_f64()
        );
    })
    .await
    .unwrap();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn encrypted_tcp_replacement_preserves_a_large_transfer_and_executes_input_once() {
    tokio::time::timeout(Duration::from_secs(15), async {
        let root = tempfile::tempdir().unwrap();
        let listener = tokio::net::UnixListener::bind(root.path().join("broker.sock")).unwrap();
        let sessions = Arc::new(crate::multipath::HostSessions::at(root.path().to_owned()));
        let first = gateway(sessions.clone(), false).await;
        let second = gateway(sessions.clone(), false).await;
        let payload: Vec<u8> = (0..8 * 1024 * 1024).map(|i| (i % 251) as u8).collect();
        let expected = payload.clone();
        let commands = Arc::new(AtomicUsize::new(0)); let called = commands.clone();
        let broker = tokio::spawn(async move {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut command=[0;9]; socket.read_exact(&mut command).await.unwrap();
            assert_eq!(&command,b"get-file\n"); called.fetch_add(1,Ordering::Relaxed);
            socket.write_all(&payload).await.unwrap();
        });
        let mut connection = connect_resumable(first.address, second.address).await;
        connection.stream.write_all(&encode(42,T_OPEN,br#"{"path":"/b/local"}"#)).await.unwrap();
        connection.stream.write_all(&encode(42,T_DATA_IN,b"get-file\n")).await.unwrap();
        let start=std::time::Instant::now(); let mut got=Vec::new(); let mut cut=false;
        while got.len()<expected.len() {
            let (id,tag,body)=read_frame(&mut connection.stream).await.unwrap();
            assert_eq!((id,tag),(42,T_DATA_OUT)); got.extend(body);
            if !cut && got.len()>=1024*1024 { first.disconnect.send_replace(1); cut=true; }
        }
        assert_eq!(got,expected); assert_eq!(commands.load(Ordering::Relaxed),1);
        let (id,tag,body)=read_frame(&mut connection.stream).await.unwrap();
        assert_eq!((id,tag),(42,T_END)); assert!(body.is_empty());
        missing_query(&mut connection,43).await;
        assert_eq!(sessions.statuses().len(),1);
        assert!(second.accepted.load(Ordering::Relaxed)>=1,"must resume on the other listener");
        broker.await.unwrap();
        eprintln!("native TCP sustained transfer: {} bytes verified across forced carrier replacement in {:.3}s; one broker command",got.len(),start.elapsed().as_secs_f64());
    }).await.unwrap();
}

#[tokio::test]
async fn legacy_network_gateway_reuses_the_same_authenticated_tcp_connection() {
    let sessions = Arc::new(crate::multipath::HostSessions::default());
    let server = gateway(sessions.clone(), true).await;
    let mut connection = connect_resumable(server.address, server.address).await;
    missing_query(&mut connection, 10).await;
    assert_eq!(server.accepted.load(Ordering::Relaxed), 1);
    assert!(sessions.statuses().is_empty());
}

#[tokio::test]
async fn restarted_network_host_rejects_resume_without_opening_or_replaying_a_session() {
    let previous = Arc::new(crate::multipath::HostSessions::default());
    let server = gateway(previous.clone(), false).await;
    let mut connection = connect_resumable(server.address, server.address).await;
    missing_query(&mut connection, 20).await;
    let restarted = Arc::new(crate::multipath::HostSessions::default());
    *server.sessions.lock().unwrap() = restarted.clone();
    server.disconnect.send_replace(2);
    let result = tokio::time::timeout(Duration::from_secs(6), &mut connection.task)
        .await
        .unwrap()
        .unwrap();
    assert!(result.unwrap_err().is::<SessionGone>());
    assert!(
        restarted.statuses().is_empty(),
        "resume must not create a new execution target"
    );
}

#[test]
fn immutable_access_scope_rejects_login_and_token_changes() {
    let first = br#"{"server":"https://one.invalid","token":"old","keys":{}}"#;
    let rotated = br#"{"server":"https://one.invalid","token":"new","keys":{}}"#;
    let scope = texo_proto::stdio::access_scope(first);
    assert!(parse_access(first, Some(&scope)).is_ok());
    assert!(parse_access(rotated, Some(&scope)).is_err());
    assert!(parse_access(rotated, None).is_ok());
    assert!(texo_proto::stdio::reusable_query("/fsread?path=receipt"));
    assert!(!texo_proto::stdio::reusable_query("/fsbytes?path=bulk"));
    assert!(!texo_proto::stdio::reusable_query("/core-update/install"));
}

#[tokio::test]
async fn local_metadata_client_preserves_response_validation_and_old_broker_fallback() {
    let root = tempfile::tempdir().unwrap();
    let path = root.path().join("remote.rpc");
    assert!(
        request_via_tunnel(&path, "scope", "/remote-info")
            .await
            .unwrap()
            .is_none()
    );
    for bad in [false, true] {
        let listener = tokio::net::UnixListener::bind(&path).unwrap();
        let server = tokio::spawn(async move {
            let (mut socket, _) = listener.accept().await.unwrap();
            let (id, tag, body) = read_frame(&mut socket).await.unwrap();
            assert_eq!((id, tag), (1, T_REQ));
            let req: serde_json::Value = serde_json::from_slice(&body).unwrap();
            assert_eq!(req["scope"], "scope");
            assert_eq!(req["request"]["op"], "get");
            socket
                .write_all(&encode(if bad { 2 } else { 1 }, T_RES, &[0, 200, b'x']))
                .await
                .unwrap();
        });
        let response = request_via_tunnel(&path, "scope", "/remote-info").await;
        if bad {
            assert!(response.is_err());
        } else {
            assert_eq!(response.unwrap(), Some((200, vec![b'x'])));
        }
        server.await.unwrap();
        std::fs::remove_file(&path).unwrap();
    }
}
