//!
//!

use std::os::unix::process::CommandExt;
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::time::Duration;

use anyhow::{Context, Result, bail};
use texo_proto::broker::{Envelope, Request, Response};
use texo_proto::paths;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::UnixStream;

pub struct Client {
    lines: tokio::io::Lines<BufReader<tokio::net::unix::OwnedReadHalf>>,
    wr: tokio::net::unix::OwnedWriteHalf,
    seq: u64,
}

pub struct BrokerIdentity {
    pub build: String,
    pub pid: u32,
    pub exe: Option<String>,
}

impl Client {
    ///
    pub async fn connect() -> Result<Self> {
        let socket = paths::broker_socket();
        if let Ok(stream) = UnixStream::connect(&socket).await {
            let mut client = Self::wrap(stream);
            client.warn_if_stale().await;
            return Ok(client);
        }

        spawn_broker()?;

        for _ in 0..200 {
            if let Ok(stream) = UnixStream::connect(&socket).await {
                return Ok(Self::wrap(stream));
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        bail!(
            "Cannot connect to {} after waiting 2 seconds for broker startup. See {}",
            socket.display(),
            paths::log_dir().join("broker.log").display()
        )
    }

    ///
    ///
    pub async fn connect_remote(name: &str) -> Result<Self> {
        texo_proto::validate_remote_name(name).map_err(anyhow::Error::msg)?;
        let socket = paths::remote_socket(name);
        if let Ok(stream) = UnixStream::connect(&socket).await {
            let mut client = Self::wrap(stream);
            //
            if client.hello().await.is_some() {
                return Ok(client);
            }
        }

        let mut local = Self::connect()
            .await
            .context("Cannot connect to local broker to establish a tunnel")?;
        local
            .request(Request::ConnectRemote {
                name: name.to_string(),
            })
            .await
            .with_context(|| format!("Failed to connect to remote {name}"))?;

        Self::connect_socket(&socket).await
    }

    pub async fn connect_socket(socket: &std::path::Path) -> Result<Self> {
        let stream = UnixStream::connect(socket)
            .await
            .with_context(|| format!("Cannot connect to {}", socket.display()))?;
        Ok(Self::wrap(stream))
    }

    ///
    ///
    pub async fn connect_existing() -> Option<Self> {
        UnixStream::connect(paths::broker_socket())
            .await
            .ok()
            .map(Self::wrap)
    }

    ///
    pub async fn hello(&mut self) -> Option<BrokerIdentity> {
        match self.request(Request::Hello).await {
            Ok(Response::Hello {
                build, pid, exe, ..
            }) => Some(BrokerIdentity { build, pid, exe }),
            _ => None,
        }
    }

    ///
    ///
    async fn warn_if_stale(&mut self) {
        let Some(broker) = self.hello().await else {
            eprintln!(
                "[texo] The running broker cannot report its version and predates this texo ({}).\
                 Reopen Context to use the new version.",
                texo_proto::BUILD_SHA
            );
            return;
        };
        if !texo_proto::version::compatible(&broker.build, texo_proto::BUILD_SHA) {
            eprintln!(
                "[texo] Broker build {} differs from this texo build {}.\
                 Reopen Context to use the new version.",
                broker.build,
                texo_proto::BUILD_SHA
            );
        }
    }

    fn wrap(stream: UnixStream) -> Self {
        let (rd, wr) = stream.into_split();
        Self {
            lines: BufReader::new(rd).lines(),
            wr,
            seq: 0,
        }
    }

    pub async fn request(&mut self, req: Request) -> Result<Response> {
        let req = if let Request::CreateSession {
            kind,
            title,
            parent,
        } = req
        {
            let workspace = match &kind {
                texo_proto::SessionKind::Terminal { env, .. }
                | texo_proto::SessionKind::AgentStream { env, .. } => env
                    .iter()
                    .find(|(k, _)| k == "TEXO_WORKSPACE")
                    .map(|(_, v)| v.clone()),
                _ => None,
            };
            self.creation_request(
                kind,
                title,
                parent,
                texo_proto::creation::Intent::new(workspace, None),
            )
            .await?
        } else {
            req
        };
        if let Some(session) = texo_proto::broker::automated_target(&req)
            && !texo_proto::broker::has_subscription_guard(&self.exchange(Request::Hello).await?)
        {
            let observed = self.exchange(Request::AgentSession { session: session.clone(),
                control: texo_proto::agent_session::Action::Observe }).await?;
            anyhow::ensure!(texo_proto::broker::legacy_unrestricted_session(&observed),
                texo_proto::broker::LEGACY_SUBSCRIPTION_MESSAGE);
        }
        self.exchange(req).await
    }

    /// The authenticated remote updater must be able to bootstrap a Core that
    /// predates reliable creation. Its installer has its own durable receipt and
    /// target lock; an uncertain result is queried, never automatically relaunched.
    /// Business creation continues to require the reliable protocol.
    pub async fn request_update_bootstrap(&mut self, req: Request) -> Result<Response> {
        anyhow::ensure!(
            matches!(
                &req,
                Request::CreateSession {
                    kind: texo_proto::SessionKind::Terminal {
                        login: false,
                        tmux: false,
                        ..
                    },
                    ..
                }
            ),
            "Update bootstrap only accepts noninteractive terminal requests"
        );
        let Response::Hello { features, .. } = self.exchange(Request::Hello).await? else {
            bail!("Source Core did not confirm capabilities; update was not started");
        };
        if features.iter().any(|feature| feature == "creation_intent") {
            self.request(req).await
        } else {
            self.exchange(req).await
        }
    }
    pub async fn creation_request(
        &mut self,
        kind: texo_proto::SessionKind,
        title: Option<String>,
        parent: Option<texo_proto::SessionId>,
        creation: texo_proto::creation::Intent,
    ) -> Result<Request> {
        self.creation_request_with_spawn(kind, title, parent, creation, None).await
    }

    pub async fn creation_request_with_spawn(
        &mut self,
        kind: texo_proto::SessionKind,
        title: Option<String>,
        parent: Option<texo_proto::SessionId>,
        mut creation: texo_proto::creation::Intent,
        spawn_fingerprint: Option<String>,
    ) -> Result<Request> {
        anyhow::ensure!(creation.valid(), "Invalid creation request ID or target; request was not sent");
        let features = match self.exchange(Request::Hello).await? {
            Response::Hello { features, .. } => features,
            _ => vec![],
        };
        anyhow::ensure!(
            features.iter().any(|f| f == "creation_intent"),
            "Source Core does not support reliable creation; upgrade Core and retry; request was not sent"
        );
        let Response::CreationScope { scope } = self.exchange(Request::CreationScope).await? else {
            bail!("Source Core did not return a creation identity; request was not sent")
        };
        anyhow::ensure!(!scope.is_empty(), "Source Core returned an empty creation identity; request was not sent");
        anyhow::ensure!(
            creation.resource.as_ref().is_none_or(|old| *old == scope),
            "Creation source changed; request was not sent"
        );
        creation.resource = Some(scope);
        let directory = texo_proto::paths::root().join("creation-requests");
        std::fs::create_dir_all(&directory)?;
        use std::io::Write;
        use std::os::unix::fs::OpenOptionsExt;
        let file = directory.join(format!("{}.json", creation.request_id));
        let mut specification = serde_json::json!({"intent":creation,"kind":kind,"title":title,"parent":parent});
        if let Some(fingerprint) = &spawn_fingerprint {
            specification["spawn_fingerprint"] = serde_json::json!(fingerprint);
        }
        let specification = serde_json::to_vec(&specification)?;
        match std::fs::OpenOptions::new()
            .create_new(true)
            .write(true)
            .mode(0o600)
            .open(&file)
        {
            Ok(mut f) => {
                f.write_all(&specification)?;
                f.sync_all()?;
                std::fs::File::open(&directory)?.sync_all()?;
            }
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => anyhow::ensure!(
                std::fs::read(&file)? == specification,
                "Conflicting creation request ID content"
            ),
            Err(e) => return Err(e.into()),
        }
        eprintln!(
            "[texo] Creation request {}; query this ID if the result is unknown; do not restart",
            creation.request_id
        );
        Ok(Request::CreateSessionOnce {
            source: None,
            spawn_fingerprint,
            kind,
            title,
            parent,
            creation,
        })
    }
    async fn exchange(&mut self, req: Request) -> Result<Response> {
        self.seq += 1;
        let mut line =
            serde_json::to_string(&Envelope::new(self.seq, req)).context("Failed to serialize request")?;
        line.push('\n');
        self.wr
            .write_all(line.as_bytes())
            .await
            .context("Failed to write broker")?;

        let reply = self
            .lines
            .next_line()
            .await
            .context("Failed to read broker")?
            .context("Broker disconnected")?;
        let envelope: Envelope<Response> =
            serde_json::from_str(&reply).with_context(|| format!("Failed to parse response: {reply}"))?;

        match envelope.body {
            Response::Error { message } => bail!("{message}"),
            other => Ok(other),
        }
    }
}

fn spawn_broker() -> Result<()> {
    let log_dir = paths::log_dir();
    std::fs::create_dir_all(&log_dir)
        .with_context(|| format!("Failed to create directory {}", log_dir.display()))?;
    let log = std::fs::File::options()
        .create(true)
        .append(true)
        .open(log_dir.join("broker.log"))
        .context("Failed to create broker log")?;

    let mut cmd = broker_command();
    if let Some(home) = paths::propagated_home() {
        cmd.env("TEXO_HOME", home);
    }
    cmd.env_remove("TEXO_SESSION")
        .env_remove(paths::PROCESS_SCOPE_ENV)
        .env_remove(texo_proto::pane::PROCESS_SCOPE_ENV)
        .env_remove(paths::SESSION_TMPDIR_ENV)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::from(log));

    //
    unsafe {
        cmd.pre_exec(|| {
            rustix::process::setsid()
                .map(|_| ())
                .map_err(std::io::Error::from)
        });
    }
    cmd.spawn().context("Failed to start engine/broker")?;
    Ok(())
}

static UNIFIED_SELF: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

pub fn set_unified_self(enabled: bool) {
    UNIFIED_SELF.store(enabled, std::sync::atomic::Ordering::Relaxed);
}

pub fn is_unified_self() -> bool {
    UNIFIED_SELF.load(std::sync::atomic::Ordering::Relaxed)
}

fn broker_command() -> Command {
    let mut command = Command::new(std::env::current_exe().unwrap_or_else(|_| PathBuf::from("texo")));
    command.arg("engine");
    command
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{Value, json};

    fn bootstrap() -> Request {
        Request::CreateSession {
            kind: texo_proto::SessionKind::Terminal {
                command: vec!["/bin/sh".into(), "-c".into(), "exit 0".into()],
                cwd: PathBuf::from("/tmp"),
                env: Default::default(),
                login: false,
                tmux: false,
            },
            title: Some("update".into()),
            parent: None,
        }
    }
    fn hello(reliable: bool) -> Value {
        json!({"res":"hello","build":"fixture","pid":1,
            "features":if reliable {vec!["creation_intent"]} else {vec![]}})
    }
    async fn serve(stream: UnixStream, steps: Vec<(&str, Value)>) {
        let (rd, mut wr) = stream.into_split();
        let mut lines = BufReader::new(rd).lines();
        for (expected, mut response) in steps {
            let input: Value =
                serde_json::from_str(&lines.next_line().await.unwrap().unwrap()).unwrap();
            assert_eq!(input["req"], expected);
            response["seq"] = input["seq"].clone();
            wr.write_all(format!("{response}\n").as_bytes())
                .await
                .unwrap();
        }
        assert!(
            lines.next_line().await.unwrap().is_none(),
            "unexpected extra request"
        );
    }

    #[tokio::test]
    async fn legacy_subscription_target_never_receives_the_prompt() {
        let (client, server) = UnixStream::pair().unwrap();
        let mut client = Client::wrap(client);
        let remote = tokio::spawn(async move {
            let (rd, mut wr) = server.into_split();
            let mut lines = BufReader::new(rd).lines();
            for (expected, body) in [("hello", serde_json::json!({"res":"hello","build":"older","pid":1})),
                ("agent_session", serde_json::json!({"res":"agent_session","result":{"agent":"antigravity"}}))] {
                let raw = lines.next_line().await.unwrap().unwrap();
                let frame: serde_json::Value = serde_json::from_str(&raw).unwrap();
                assert_eq!(frame["req"], expected);
                if expected == "agent_session" { assert_eq!(frame["control"]["action"], "observe"); }
                let mut reply=body;
                reply["seq"]=frame["seq"].clone();
                wr.write_all(format!("{reply}\n").as_bytes()).await.unwrap();
            }
            assert!(lines.next_line().await.unwrap().is_none());
        });
        let request = Request::AgentSession {session: texo_proto::SessionId::from_raw("old"),
            control: texo_proto::agent_session::Action::Send {request_id:"x".into(), text:"task".into(), allow_quota_override:false}};
        assert!(client.request(request).await.unwrap_err().to_string().contains("upgrade"));
        drop(client);
        remote.await.unwrap();
    }

    #[tokio::test]
    async fn legacy_business_creation_is_refused_without_launching() {
        let (a, b) = UnixStream::pair().unwrap();
        let server = tokio::spawn(serve(b, vec![("hello", hello(false))]));
        let mut client = Client::wrap(a);
        assert!(
            client
                .request(bootstrap())
                .await
                .unwrap_err()
                .to_string()
                .contains("reliable creation")
        );
        drop(client);
        server.await.unwrap();
    }

    #[tokio::test]
    async fn legacy_updater_can_bootstrap_before_creation_capability_exists() {
        let (a, b) = UnixStream::pair().unwrap();
        let server = tokio::spawn(serve(
            b,
            vec![
                ("hello", hello(false)),
                ("create_session", json!({"res":"ok"})),
            ],
        ));
        let mut client = Client::wrap(a);
        assert!(matches!(
            client.request_update_bootstrap(bootstrap()).await.unwrap(),
            Response::Ok
        ));
        drop(client);
        server.await.unwrap();
    }

    #[tokio::test]
    async fn legacy_updater_retains_verified_cross_machine_parent() {
        let (a, b) = UnixStream::pair().unwrap();
        let server = tokio::spawn(async move {
            let (rd, mut wr) = b.into_split();
            let mut lines = BufReader::new(rd).lines();
            for name in ["hello", "create_session"] {
                let input: Value = serde_json::from_str(&lines.next_line().await.unwrap().unwrap()).unwrap();
                assert_eq!(input["req"], name);
                let mut response = if name == "hello" { hello(false) } else {
                    assert_eq!(input["parent"], "local/lead");
                    json!({"res":"ok"})
                };
                response["seq"] = input["seq"].clone();
                wr.write_all(format!("{response}\n").as_bytes()).await.unwrap();
            }
            assert!(lines.next_line().await.unwrap().is_none(), "update was replayed");
        });
        let mut client = Client::wrap(a);
        let mut request = bootstrap();
        if let Request::CreateSession { parent, .. } = &mut request {
            *parent = Some(texo_proto::SessionId::from_raw("local/lead"));
        }
        assert!(matches!(client.request_update_bootstrap(request).await.unwrap(), Response::Ok));
        drop(client);
        server.await.unwrap();
    }

    #[tokio::test]
    async fn modern_updater_still_uses_reliable_creation() {
        let (a, b) = UnixStream::pair().unwrap();
        let server = tokio::spawn(serve(
            b,
            vec![
                ("hello", hello(true)),
                ("hello", hello(true)),
                (
                    "creation_scope",
                    json!({"res":"error","message":"scope checkpoint"}),
                ),
            ],
        ));
        let mut client = Client::wrap(a);
        let mut request = bootstrap();
        if let Request::CreateSession { parent, .. } = &mut request {
            *parent = Some(texo_proto::SessionId::from_raw("local/lead"));
        }
        assert!(
            client
                .request_update_bootstrap(request)
                .await
                .unwrap_err()
                .to_string()
                .contains("scope checkpoint")
        );
        drop(client);
        server.await.unwrap();
    }

    #[tokio::test]
    async fn bootstrap_cannot_bypass_policy_for_unrelated_requests() {
        let (a, b) = UnixStream::pair().unwrap();
        let server = tokio::spawn(serve(b, vec![]));
        let mut client = Client::wrap(a);
        assert!(
            client
                .request_update_bootstrap(Request::ListRemotes)
                .await
                .is_err()
        );
        drop(client);
        server.await.unwrap();
    }
}
