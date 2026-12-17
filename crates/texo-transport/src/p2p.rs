//! Reliable ordered WebRTC DataChannel byte stream (`texo-stdio-v1`).
//! Shared by `texo-cli` (Mac/Linux) and Android JNI.
use anyhow::{Context, Result, bail};
use bytes::BytesMut;
use std::{sync::Arc, time::Duration};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt, DuplexStream},
    sync::{mpsc, watch},
};
use webrtc::{
    data_channel::{DataChannel, DataChannelEvent},
    peer_connection::{
        PeerConnection, PeerConnectionBuilder, PeerConnectionEventHandler, RTCConfigurationBuilder,
        RTCIceConnectionState, RTCIceGatheringState, RTCIceServer, RTCPeerConnectionState,
        RTCSdpType, RTCSessionDescription, SettingEngineBuilder,
    },
};

pub const SIGNAL_LIMIT: usize = 64 * 1024;
pub const NEGOTIATE_TIMEOUT: Duration = Duration::from_secs(25);
const GATHER_TIMEOUT: Duration = Duration::from_secs(2);
const OPEN_TIMEOUT: Duration = Duration::from_secs(15);
const CHUNK: usize = 16 * 1024;
const LABEL: &str = "texo-stdio-v1";

struct Events {
    gathered: watch::Sender<bool>,
    dead: watch::Sender<bool>,
    incoming: mpsc::Sender<Arc<dyn DataChannel>>,
}

#[async_trait::async_trait]
impl PeerConnectionEventHandler for Events {
    async fn on_ice_connection_state_change(&self, state: RTCIceConnectionState) {
        trace(&format!("ice={state:?}"));
    }
    async fn on_ice_gathering_state_change(&self, state: RTCIceGatheringState) {
        trace(&format!("gathering={state:?}"));
        if state == RTCIceGatheringState::Complete {
            self.gathered.send_replace(true);
        }
    }
    async fn on_connection_state_change(&self, state: RTCPeerConnectionState) {
        trace(&format!("connection={state:?}"));
        if matches!(
            state,
            RTCPeerConnectionState::Failed | RTCPeerConnectionState::Closed
        ) {
            self.dead.send_replace(true);
        }
    }
    async fn on_data_channel(&self, dc: Arc<dyn DataChannel>) {
        if self.incoming.try_send(dc.clone()).is_err() {
            let _ = dc.close().await;
        }
    }
}

fn trace(message: &str) {
    if std::env::var_os("TEXO_P2P_TRACE").is_some() {
        eprintln!("p2p negotiation {message}");
    }
}

fn trace_candidates(side: &str, sdp: &str) {
    let candidates: Vec<_> = sdp
        .lines()
        .filter(|line| line.starts_with("a=candidate:"))
        .collect();
    trace(&format!(
        "{side} candidates={} host={} srflx={} relay={}",
        candidates.len(),
        candidates
            .iter()
            .filter(|line| line.contains(" typ host"))
            .count(),
        candidates
            .iter()
            .filter(|line| line.contains(" typ srflx"))
            .count(),
        candidates
            .iter()
            .filter(|line| line.contains(" typ relay"))
            .count()
    ));
}

pub struct AbortTask(pub tokio::task::JoinHandle<Result<()>>);
impl Drop for AbortTask {
    fn drop(&mut self) {
        self.0.abort();
    }
}

pub struct Peer {
    pc: Arc<dyn PeerConnection>,
    gathered: watch::Receiver<bool>,
    dead: watch::Receiver<bool>,
    incoming: mpsc::Receiver<Arc<dyn DataChannel>>,
}

impl Drop for Peer {
    fn drop(&mut self) {
        let pc = self.pc.clone();
        if let Ok(runtime) = tokio::runtime::Handle::try_current() {
            runtime.spawn(async move {
                let _ = pc.close().await;
            });
        }
    }
}

impl Peer {
    pub async fn close(&self) -> Result<()> {
        self.pc.close().await?;
        Ok(())
    }

    pub async fn new(stun: Vec<String>) -> Result<Self> {
        Self::new_for_attempt(stun, 0).await
    }

    pub async fn new_for_attempt(stun: Vec<String>, attempt: usize) -> Result<Self> {
        let selected: Vec<String> = stun
            .get(attempt % stun.len().max(1))
            .cloned()
            .into_iter()
            .collect();
        match Self::bound(
            selected.clone(),
            vec!["0.0.0.0:0".into(), "[::]:0".into()],
            false,
        )
        .await
        {
            Ok(peer) => Ok(peer),
            Err(_) => Self::bound(selected, vec!["0.0.0.0:0".into()], false).await,
        }
    }

    pub async fn bound(stun: Vec<String>, bind: Vec<String>, loopback: bool) -> Result<Self> {
        let (gathered, gathered_rx) = watch::channel(false);
        let (dead, dead_rx) = watch::channel(false);
        let (incoming, incoming_rx) = mpsc::channel(1);
        let config = RTCConfigurationBuilder::new()
            .with_ice_servers(if stun.is_empty() {
                vec![]
            } else {
                vec![RTCIceServer {
                    urls: stun,
                    ..Default::default()
                }]
            })
            .build();
        let settings = SettingEngineBuilder::new()
            .with_include_loopback_candidate(loopback)
            .with_ice_timeouts(
                Some(Duration::from_secs(10)),
                Some(Duration::from_secs(30)),
                Some(Duration::from_secs(2)),
            )
            .build();
        let pc = PeerConnectionBuilder::new()
            .with_configuration(config)
            .with_setting_engine(settings)
            .with_data_channel_send_buffer_limit(256 * 1024)
            .with_handler(Arc::new(Events {
                gathered,
                dead,
                incoming,
            }))
            .with_udp_addrs(bind)
            .build()
            .await?;
        Ok(Self {
            pc: Arc::new(pc),
            gathered: gathered_rx,
            dead: dead_rx,
            incoming: incoming_rx,
        })
    }

    async fn local(&mut self) -> Result<RTCSessionDescription> {
        let started = std::time::Instant::now();
        let complete = tokio::time::timeout(GATHER_TIMEOUT, self.gathered.wait_for(|done| *done))
            .await
            .is_ok();
        trace(&format!(
            "gather_ms={} complete={complete}",
            started.elapsed().as_millis()
        ));
        let description = self
            .pc
            .local_description()
            .await
            .context("P2P 本机描述缺失")?;
        trace_candidates("local", &description.sdp);
        Ok(description)
    }

    pub async fn offer(&mut self) -> Result<(RTCSessionDescription, Arc<dyn DataChannel>)> {
        let dc = self.pc.create_data_channel(LABEL, None).await?;
        let offer = self.pc.create_offer(None).await?;
        self.pc.set_local_description(offer).await?;
        Ok((self.local().await?, dc))
    }

    pub async fn accept(&mut self, offer: RTCSessionDescription) -> Result<RTCSessionDescription> {
        if offer.sdp_type != RTCSdpType::Offer || offer.sdp.len() > SIGNAL_LIMIT {
            bail!("P2P offer 不合法");
        }
        self.pc.set_remote_description(offer).await?;
        let answer = self.pc.create_answer(None).await?;
        self.pc.set_local_description(answer).await?;
        self.local().await
    }

    pub async fn answer(&self, answer: RTCSessionDescription) -> Result<()> {
        if answer.sdp_type != RTCSdpType::Answer || answer.sdp.len() > SIGNAL_LIMIT {
            bail!("P2P answer 不合法");
        }
        trace_candidates("remote", &answer.sdp);
        self.pc.set_remote_description(answer).await?;
        Ok(())
    }

    pub async fn accept_stream(
        &mut self,
    ) -> Result<(DuplexStream, tokio::task::JoinHandle<Result<()>>)> {
        let dc = tokio::time::timeout(OPEN_TIMEOUT, self.incoming.recv())
            .await?
            .context("P2P 通道已关闭")?;
        self.stream(dc).await
    }

    pub async fn stream(
        &self,
        dc: Arc<dyn DataChannel>,
    ) -> Result<(DuplexStream, tokio::task::JoinHandle<Result<()>>)> {
        if dc.label().await? != LABEL
            || !dc.ordered().await?
            || dc.max_retransmits().await?.is_some()
            || dc.max_packet_life_time().await?.is_some()
        {
            bail!("P2P 必须使用可靠有序的 texo 通道");
        }
        let mut dead = self.dead.clone();
        let opened = tokio::time::timeout(OPEN_TIMEOUT, async {
            loop {
                if *dead.borrow() {
                    bail!("P2P 连接失败");
                }
                tokio::select! {
                    _ = dead.changed() => bail!("P2P 连接失败"),
                    event = dc.poll() => match event {
                        Some(DataChannelEvent::OnOpen) => return Ok(()),
                        Some(DataChannelEvent::OnClose | DataChannelEvent::OnError) | None => bail!("P2P 通道未能建立"),
                        _ => {},
                    }
                }
            }
        })
        .await
        .context("P2P 打洞超时")
        .and_then(|r| r);
        if opened.is_err() && std::env::var_os("TEXO_P2P_TRACE").is_some() {
            if let Some(description) = self.pc.local_description().await {
                trace_candidates("final-local", &description.sdp);
            }
        }
        opened?;
        let (stream, wire) = tokio::io::duplex(256 * 1024);
        let (mut read, mut write) = tokio::io::split(wire);
        let task = tokio::spawn(async move {
            let incoming = async {
                while let Some(event) = dc.poll().await {
                    match event {
                        DataChannelEvent::OnMessage(message) => {
                            if message.is_string || message.data.len() > CHUNK {
                                bail!("P2P 数据帧不合法");
                            }
                            tokio::time::timeout(
                                Duration::from_secs(30),
                                write.write_all(&message.data),
                            )
                            .await
                            .context("P2P 客户端读取落后")??;
                        }
                        DataChannelEvent::OnClose => return Ok::<(), anyhow::Error>(()),
                        DataChannelEvent::OnError => bail!("P2P 数据通道失败"),
                        _ => {}
                    }
                }
                Ok(())
            };
            let outgoing = async {
                let mut bytes = vec![0; CHUNK];
                loop {
                    let n = read.read(&mut bytes).await?;
                    if n == 0 {
                        return Ok::<(), anyhow::Error>(());
                    }
                    tokio::time::timeout(
                        Duration::from_secs(30),
                        dc.send(BytesMut::from(&bytes[..n])),
                    )
                    .await
                    .context("P2P 写入超时")??;
                }
            };
            tokio::select! {
                result = incoming => result,
                result = outgoing => result,
                _ = dead.changed() => bail!("P2P 网络连接已断开"),
            }
        });
        Ok((stream, task))
    }
}

pub fn stun_servers(server: &str) -> Vec<String> {
    crate::route_policy::p2p_stun_servers(server, false)
}
