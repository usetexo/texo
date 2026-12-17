//! texo-owned virtual network: account bootstrap + an embedded WireGuard engine.
use anyhow::{Context, Result, bail, ensure};
use base64::Engine as _;
use clap::Subcommand;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::{
    net::{IpAddr, SocketAddr},
    path::{Path, PathBuf},
    time::Duration,
};
use tokio::io::DuplexStream;

pub const PORT: u16 = 48771;
#[derive(Subcommand)]
pub enum Action {
    /// Show account virtual network status
    Status,
    /// Install the system virtual network service (administrator authorization required on first use)
    Install {
        #[arg(long)]
        operator: Option<String>,
    },
    #[command(hide = true)]
    Run,
    #[command(hide = true)]
    ServiceRun {
        #[arg(long)]
        operator: String,
    },
    #[command(hide = true)]
    Stop {
        #[arg(long)]
        device: Option<String>,
    },
    #[command(hide = true)]
    Logout,
    #[command(hide = true)]
    RevokePending,
}
#[derive(Clone, Deserialize, Serialize)]
pub struct Config {
    pub server: String,
    pub token: String,
    pub name: String,
    pub device: String,
    pub hostname: String,
    pub generation: String,
}
#[derive(Clone, Default, Deserialize, Serialize)]
pub struct Peer {
    pub name: String,
    pub device: String,
    pub node_id: String,
    pub addresses: Vec<IpAddr>,
    pub online: bool,
    #[serde(default)]
    pub client_only: bool,
}
#[derive(Clone, Default, Deserialize, Serialize)]
pub struct Status {
    pub phase: String,
    pub message: String,
    pub device: String,
    pub generation: String,
    pub addresses: Vec<IpAddr>,
    pub peers: Vec<Peer>,
    pub updated_at: u64,
    #[serde(default)]
    pub connectivity: Connectivity,
}
#[derive(Clone, Default, Deserialize, Serialize)]
pub struct Connectivity {
    pub peer: Option<String>,
    pub ipv4: Option<bool>,
    pub ipv6: Option<bool>,
    pub checked_at: u64,
}
impl Connectivity {
    fn failed(&self) -> bool {
        self.ipv4 == Some(false) || self.ipv6 == Some(false)
    }
}
#[derive(Default)]
struct ProbeCache {
    result: Connectivity,
    identity: Option<(String, String, String, Vec<IpAddr>)>,
}
impl ProbeCache {
    fn identity(peer: &Peer) -> (String, String, String, Vec<IpAddr>) {
        (
            peer.name.clone(),
            peer.device.clone(),
            peer.node_id.clone(),
            peer.addresses.clone(),
        )
    }
    fn refresh(&mut self, peers: &[Peer]) {
        if self.identity.as_ref().is_some_and(|identity| {
            !peers
                .iter()
                .any(|peer| peer.online && !peer.client_only && Self::identity(peer) == *identity)
        }) {
            *self = Self::default();
        }
    }
    fn due(&self, time: u64) -> bool {
        self.identity.is_none()
            || time.saturating_sub(self.result.checked_at)
                >= if self.result.failed() { 10 } else { 30 }
    }
    fn record(&mut self, peer: &Peer, result: Connectivity) {
        self.identity = Some(Self::identity(peer));
        self.result = result;
    }
}
pub fn config_path() -> PathBuf {
    texo_proto::paths::root().join("network.json")
}
fn directory() -> PathBuf {
    texo_proto::paths::root().join("network")
}
fn status_path() -> PathBuf {
    directory().join("status.json")
}
fn now() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}
pub fn virtual_ip(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(ip) => u32::from(ip) & 0xffc00000 == 0x64400000,
        IpAddr::V6(ip) => ip.octets()[..6] == [0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0],
    }
}
pub fn write_secure(path: &Path, bytes: &[u8]) -> Result<()> {
    use std::{io::Write, os::unix::fs::OpenOptionsExt};
    std::fs::create_dir_all(path.parent().context("Configuration directory missing")?)?;
    let tmp = path.with_extension(format!("{}.tmp", rand::random::<u64>()));
    let result = (|| {
        let mut file = std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&tmp)?;
        file.write_all(bytes)?;
        std::fs::rename(&tmp, path)?;
        Ok::<(), anyhow::Error>(())
    })();
    let _ = std::fs::remove_file(tmp);
    result
}
pub fn load() -> Result<Config> {
    let config: Config =
        serde_json::from_slice(&std::fs::read(config_path()).context("Not yet joined to the account virtual network")?)?;
    validate_config(&config)?;
    Ok(config)
}
pub fn save_config(config: &Config) -> Result<()> {
    validate_config(config)?;
    if let Ok(previous) = load() {
        if previous.server != config.server || previous.device != config.device {
            write_secure(
                &directory().join(format!("revoke-{}.json", previous.device)),
                &serde_json::to_vec(&previous)?,
            )?;
        }
    }
    write_secure(&config_path(), &serde_json::to_vec(config)?)
}
fn validate_config(c: &Config) -> Result<()> {
    texo_proto::validate_remote_name(&c.name).map_err(anyhow::Error::msg)?;
    ensure!(
        c.device.len() == 32
            && c.device.bytes().all(|b| b.is_ascii_hexdigit())
            && c.hostname == format!("texo-{}", c.device),
        "Invalid virtual network identity"
    );
    ensure!(
        !c.token.is_empty() && !c.generation.is_empty(),
        "Invalid virtual network credentials"
    );
    api_url(&c.server, "/v1/network/peers")?;
    Ok(())
}
fn api_url(server: &str, path: &str) -> Result<reqwest::Url> {
    let mut url = reqwest::Url::parse(server)?;
    let local = matches!(
        url.host_str(),
        Some("127.0.0.1" | "localhost" | "::1" | "[::1]")
    );
    ensure!(
        (url.scheme() == "https" || local && url.scheme() == "http")
            && url.username().is_empty()
            && url.password().is_none()
            && url.query().is_none()
            && url.fragment().is_none(),
        "Invalid virtual network service URL"
    );
    url.set_path(&format!("{}{path}", url.path().trim_end_matches('/')));
    Ok(url)
}
const AUTHORIZATION_EXPIRED: &str = "Virtual network authorization expired; sign in again";

fn authorization_expired(error: &anyhow::Error) -> bool {
    let message = error.to_string();
    message.contains(AUTHORIZATION_EXPIRED) || message.contains("授权已失效")
}

async fn api(config: &Config, path: &str, post: bool) -> Result<Value> {
    let client = reqwest::Client::builder()
        .timeout(Duration::from_secs(10))
        .redirect(reqwest::redirect::Policy::none())
        .build()?;
    let url = api_url(&config.server, path)?;
    let request = if post {
        client.post(url)
    } else {
        client.get(url)
    };
    let response = request.bearer_auth(&config.token).send().await?;
    if response.status() == 401 {
        bail!(AUTHORIZATION_EXPIRED);
    }
    ensure!(
        response.status().is_success(),
        "Virtual network service temporarily unavailable ({})",
        response.status()
    );
    Ok(response.json().await?)
}
pub fn engine() -> Result<PathBuf> {
    if std::env::var_os("TEXO_NETWORK_TESTING").is_some() {
        if let Some(path) = std::env::var_os("TEXO_NETWORK_ENGINE_BIN") {
            return Ok(path.into());
        }
    }
    let path = std::env::current_exe()?.with_file_name("texo-netd");
    ensure!(path.is_file(), "This version does not include the virtual network component; update texo");
    Ok(path)
}
fn socket() -> PathBuf {
    if std::env::var_os("TEXO_NETWORK_TESTING").is_some() {
        if let Some(path) = std::env::var_os("TEXO_NETWORK_SOCKET") {
            return path.into();
        }
    }
    PathBuf::from("/var/run/texo-network/engine.sock")
}
async fn ctl(args: &[&str]) -> Result<Value> {
    let output = tokio::time::timeout(
        Duration::from_secs(15),
        tokio::process::Command::new(engine()?)
            .env("TS_BE_CLI", "1")
            .arg(format!("--socket={}", socket().display()))
            .args(args)
            .kill_on_drop(true)
            .output(),
    )
    .await
    .context("Virtual network component did not respond")??;
    // Do not include command arguments or raw stderr; they can contain enrollment keys.
    ensure!(
        output.status.success(),
        "Virtual network component operation failed ({})",
        args.first().copied().unwrap_or("unknown")
    );
    if output.stdout.is_empty() {
        Ok(Value::Null)
    } else {
        Ok(serde_json::from_slice(&output.stdout).unwrap_or(Value::Null))
    }
}
pub async fn stop_device(device: Option<&str>) -> Result<()> {
    let _mutation = mutation_lock().await?;
    stop_unlocked(device).await
}
async fn mutation_lock() -> Result<rustix::fd::OwnedFd> {
    use sha2::Digest as _;
    let id = sha2::Sha256::digest(socket().as_os_str().as_encoded_bytes());
    let path = std::env::temp_dir().join(format!(
        "texo-network-control-{}-{:x}.lock",
        rustix::process::geteuid().as_raw(),
        id
    ));
    let file = rustix::fs::open(
        path,
        rustix::fs::OFlags::CREATE
            | rustix::fs::OFlags::WRONLY
            | rustix::fs::OFlags::CLOEXEC
            | rustix::fs::OFlags::NOFOLLOW,
        rustix::fs::Mode::RUSR | rustix::fs::Mode::WUSR,
    )?;
    ensure!(
        rustix::fs::fstat(&file)?.st_uid == rustix::process::geteuid().as_raw(),
        "Invalid virtual network control lock owner"
    );
    for _ in 0..100 {
        match rustix::fs::flock(&file, rustix::fs::FlockOperation::NonBlockingLockExclusive) {
            Ok(()) => return Ok(file),
            Err(rustix::io::Errno::WOULDBLOCK) => {
                tokio::time::sleep(Duration::from_millis(200)).await
            }
            Err(error) => return Err(error.into()),
        }
    }
    bail!("Virtual network component is handling another account operation; retry later")
}
async fn stop_unlocked(device: Option<&str>) -> Result<()> {
    if !socket().exists() {
        return Ok(());
    }
    if let Some(device) = device {
        ensure!(
            device.len() == 32 && device.bytes().all(|b| b.is_ascii_hexdigit()),
            "Invalid network device identifier"
        );
        let state = ctl(&["status", "--json"]).await?;
        if state["Self"]["HostName"] != format!("texo-{device}") {
            return Ok(());
        }
    }
    ctl(&["down"]).await?;
    if let Err(error) = ctl(&["logout"]).await {
        // Logout marks the profile LoggedOut before contacting control. An
        // unreachable controller must not prevent a confirmed local sign-out.
        let prefs = ctl(&["debug", "prefs"]).await?;
        if prefs["WantRunning"] != false || prefs["LoggedOut"] != true {
            return Err(error);
        }
    }
    Ok(())
}
fn stopping(config: &Config) -> bool {
    std::fs::read(directory().join("logout.json"))
        .ok()
        .and_then(|b| serde_json::from_slice::<Value>(&b).ok())
        .is_some_and(|v| v["device"] == config.device && v["generation"] == config.generation)
}
pub async fn logout() -> Result<()> {
    let config = load().ok();
    if let Some(config) = &config {
        write_secure(
            &directory().join("logout.json"),
            &serde_json::to_vec(
                &serde_json::json!({"device":config.device,"generation":config.generation}),
            )?,
        )?;
    }
    let local = if let Some(config) = &config {
        stop_device(Some(&config.device)).await
    } else {
        Ok(())
    };
    local?;
    if let Some(config) = config {
        if api(&config, "/v1/network/leave", true).await.is_err() {
            write_secure(
                &directory().join(format!("revoke-{}.json", config.device)),
                &serde_json::to_vec(&config)?,
            )?;
        }
    }
    if config_path().exists() {
        std::fs::remove_file(config_path())?;
    }
    let _ = std::fs::remove_file(status_path());
    let _ = std::fs::remove_file(directory().join("logout.json"));
    Ok(())
}
async fn pending_revocations() {
    let Ok(entries) = std::fs::read_dir(directory()) else {
        return;
    };
    for entry in entries.flatten() {
        if !entry.file_name().to_string_lossy().starts_with("revoke-") {
            continue;
        }
        if let Ok(config) = std::fs::read(entry.path())
            .ok()
            .and_then(|b| serde_json::from_slice::<Config>(&b).ok())
            .ok_or(())
        {
            // Unauthorized means it was already revoked (for example after a password change).
            match api(&config, "/v1/network/leave", true).await {
                Ok(_) => {
                    let _ = std::fs::remove_file(entry.path());
                }
                Err(e) if authorization_expired(&e) => {
                    let _ = std::fs::remove_file(entry.path());
                }
                Err(_) => {}
            }
        }
    }
}
async fn revoke_pending() -> Result<()> {
    loop {
        pending_revocations().await;
        let pending = std::fs::read_dir(directory()).ok().is_some_and(|entries| {
            entries
                .flatten()
                .any(|entry| entry.file_name().to_string_lossy().starts_with("revoke-"))
        });
        if !pending {
            return Ok(());
        }
        tokio::time::sleep(Duration::from_secs(30)).await;
    }
}
fn save_status(mut status: Status) -> Result<()> {
    status.updated_at = now();
    write_secure(&status_path(), &serde_json::to_vec(&status)?)
}
pub fn status() -> Status {
    let Ok(config) = load() else {
        return Status {
            phase: "SignedOut".into(),
            message: "Sign in to join the virtual network automatically".into(),
            ..Default::default()
        };
    };
    let status: Option<Status> = std::fs::read(status_path())
        .ok()
        .and_then(|b| serde_json::from_slice(&b).ok());
    status
        .filter(|s| {
            s.device == config.device
                && s.generation == config.generation
                && s.updated_at <= now()
                && now() - s.updated_at < 45
        })
        .unwrap_or(Status {
            phase: "Connecting".into(),
            message: "Joining account virtual network".into(),
            device: config.device,
            generation: config.generation,
            ..Default::default()
        })
}
pub async fn action(action: Action) -> Result<()> {
    match action {
        Action::Status => {
            println!("{}", serde_json::to_string(&status())?);
            Ok(())
        }
        Action::Install { operator } => crate::network_service::install(operator).await,
        Action::Stop { device } => stop_device(device.as_deref()).await,
        Action::Logout => logout().await,
        Action::RevokePending => revoke_pending().await,
        Action::Run => run().await,
        Action::ServiceRun { operator } => crate::network_service::run(operator).await,
    }
}
async fn connect_engine(config: &Config) -> Result<()> {
    let response = api(config, "/v1/network/join", true).await?;
    let control = response["control_url"]
        .as_str()
        .context("Virtual network control URL missing")?;
    api_url(control, "")?;
    ensure!(
        response["hostname"] == config.hostname,
        "Virtual network device identity mismatch"
    );
    let key = response["auth_key"]
        .as_str()
        .filter(|s| !s.is_empty())
        .context("Network enrollment credentials missing")?;
    let _mutation = mutation_lock().await?;
    let current = load().ok().is_some_and(|c| {
        c.device == config.device && c.generation == config.generation && c.token == config.token
    });
    if !current || stopping(config) {
        bail!("Leaving virtual network");
    }
    let state = ctl(&["status", "--json"]).await?;
    if state["Self"]["HostName"] != config.hostname {
        stop_unlocked(None).await?;
    }
    ensure!(
        !stopping(config)
            && load().ok().is_some_and(|c| c.device == config.device
                && c.generation == config.generation
                && c.token == config.token),
        "Account changed; cancelling enrollment for the previous identity"
    );
    struct SecretFile(PathBuf);
    impl Drop for SecretFile {
        fn drop(&mut self) {
            let _ = std::fs::remove_file(&self.0);
        }
    }
    let path = SecretFile(directory().join(format!("enroll-{:016x}.key", rand::random::<u64>())));
    write_secure(&path.0, key.as_bytes())?;
    ctl(&[
        "up",
        "--reset",
        "--accept-dns=false",
        "--accept-routes=false",
        "--ssh=false",
        "--timeout=10s",
        &format!("--login-server={control}"),
        &format!("--hostname={}", config.hostname),
        &format!("--auth-key=file:{}", path.0.display()),
    ])
    .await?;
    Ok(())
}
pub async fn run() -> Result<()> {
    run_with_sessions(std::sync::Arc::new(crate::multipath::HostSessions::default())).await
}

pub(crate) async fn supervise_with_sessions(
    sessions: std::sync::Arc<crate::multipath::HostSessions>,
) {
    loop {
        if load().is_ok() {
            if let Err(error) = run_with_sessions(sessions.clone()).await {
                tracing::warn!("Account virtual network process exited: {error:#}");
                tokio::time::sleep(Duration::from_secs(5)).await;
            } else {
                tokio::time::sleep(Duration::from_secs(1)).await;
            }
        } else {
            pending_revocations().await;
            tokio::time::sleep(Duration::from_secs(2)).await;
        }
    }
}

pub(crate) async fn run_with_sessions(
    sessions: std::sync::Arc<crate::multipath::HostSessions>,
) -> Result<()> {
    let config = load()?;
    let _ = engine()?;
    std::fs::create_dir_all(directory())?;
    // All ctx profiles of one OS user share a single system engine. Prevent two
    // brokers from repeatedly replacing each other's account profile.
    let _owner = if std::env::var_os("TEXO_NETWORK_TESTING").is_none() {
        let path = std::env::temp_dir().join(format!(
            "texo-network-{}.lock",
            rustix::process::geteuid().as_raw()
        ));
        let file = rustix::fs::open(
            path,
            rustix::fs::OFlags::CREATE
                | rustix::fs::OFlags::WRONLY
                | rustix::fs::OFlags::CLOEXEC
                | rustix::fs::OFlags::NOFOLLOW,
            rustix::fs::Mode::RUSR | rustix::fs::Mode::WUSR,
        )?;
        ensure!(
            rustix::fs::fstat(&file)?.st_uid == rustix::process::geteuid().as_raw(),
            "Invalid virtual network management lock owner"
        );
        rustix::fs::flock(&file, rustix::fs::FlockOperation::NonBlockingLockExclusive)
            .context("Another texo instance is managing this user's system virtual network")?;
        Some(file)
    } else {
        None
    };
    let _revocations = crate::p2p::AbortTask(tokio::spawn(async {
        loop {
            pending_revocations().await;
            tokio::time::sleep(Duration::from_secs(30)).await;
        }
        #[allow(unreachable_code)]
        Ok(())
    }));
    let mut gateway: Option<(Vec<IpAddr>, Vec<crate::p2p::AbortTask>)> = None;
    let mut probe = ProbeCache::default();
    let mut probe_index: usize = 0;
    let mut first = true;
    loop {
        if stopping(&config) {
            stop_device(Some(&config.device)).await?;
            return Ok(());
        }
        match load() {
            Ok(current)
                if current.device == config.device && current.generation == config.generation => {}
            Ok(_) => return Ok(()),
            Err(_) => {
                let _ = stop_device(Some(&config.device)).await;
                return Ok(());
            }
        }
        let mut status = Status {
            device: config.device.clone(),
            generation: config.generation.clone(),
            phase: "Connecting".into(),
            message: "Joining account virtual network".into(),
            ..Default::default()
        };
        let result = async {
            if std::env::var_os("TEXO_NETWORK_TESTING").is_none() && !crate::network_service::ready()
            {
                if cfg!(target_os = "linux")
                    && rustix::process::geteuid().as_raw() == 0
                    && std::env::var_os("TEXO_NETWORK_TESTING").is_none()
                {
                    crate::network_service::install(None).await?;
                } else {
                    status.phase = "NeedsPermission".into();
                    status.message = "Authorize texo to create a virtual network".into();
                    return Ok::<(), anyhow::Error>(());
                }
            }
            if !socket().exists() {
                status.message = "System network service is restoring the connection automatically".into();
                return Ok::<(), anyhow::Error>(());
            }
            let engine = ctl(&["status", "--json"]).await?;
            if stopping(&config) {
                return Ok(());
            }
            let correct = engine["Self"]["HostName"] == config.hostname;
            if !correct
                || matches!(
                    engine["BackendState"].as_str(),
                    Some("NeedsLogin" | "Stopped" | "NoState")
                )
            {
                if !correct {
                    let current = load()?;
                    if current.device != config.device || current.generation != config.generation {
                        return Ok(());
                    }
                }
                connect_engine(&config).await?;
                return Ok(());
            }
            if engine["BackendState"] != "Running" {
                return Ok(());
            }
            let addresses: Vec<IpAddr> = serde_json::from_value(engine["TailscaleIPs"].clone())?;
            status.addresses = addresses.into_iter().filter(|ip| virtual_ip(*ip)).collect();
            ensure!(!status.addresses.is_empty(), "No virtual IP assigned yet");
            let degraded;
            status.peers = match api(&config, "/v1/network/peers", false).await {
                Ok(peers) => {
                    degraded = false;
                    serde_json::from_value(peers["peers"].clone())?
                }
                Err(error) if authorization_expired(&error) => return Err(error),
                Err(_) => {
                    degraded = true;
                    self::status().peers
                }
            };
            for peer in &mut status.peers {
                texo_proto::validate_remote_name(&peer.name).map_err(anyhow::Error::msg)?;
                peer.addresses.retain(|ip| virtual_ip(*ip));
            }
            let active = gateway.as_ref().is_some_and(|(ips, tasks)| {
                *ips == status.addresses && tasks.iter().all(|task| !task.0.is_finished())
            });
            if !active {
                gateway.take();
                let mut tasks = Vec::new();
                // Test-only netstack mode still uses the real engine; the production
                // listener binds exclusively to the assigned system TUN address.
                if std::env::var_os("TEXO_NETWORK_USERSPACE").is_some()
                    && std::env::var_os("TEXO_NETWORK_TESTING").is_some()
                {
                    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
                    let local = listener.local_addr()?;
                    ctl(&[
                        "serve",
                        "--bg",
                        &format!("--tcp={PORT}"),
                        &format!("tcp://{local}"),
                    ])
                    .await?;
                    tasks.push(crate::p2p::AbortTask(tokio::spawn(serve_gateway(
                        listener,
                        None,
                        sessions.clone(),
                    ))));
                } else {
                    for &address in &status.addresses {
                        let listener =
                            tokio::net::TcpListener::bind(SocketAddr::new(address, PORT)).await?;
                        tasks.push(crate::p2p::AbortTask(tokio::spawn(serve_gateway(
                            listener,
                            Some(address),
                            sessions.clone(),
                        ))));
                    }
                }
                gateway = Some((status.addresses.clone(), tasks));
            }
            status.phase = "Running".into();
            status.message = if degraded {
                "Control service temporarily unavailable; established virtual network connections are retained"
            } else {
                "Joined account virtual network"
            }
            .into();
            probe.refresh(&status.peers);
            if probe.due(now()) {
                let peers: Vec<_> = status
                    .peers
                    .iter()
                    .filter(|p| p.online && !p.client_only && p.device != config.device)
                    .collect();
                if !peers.is_empty() {
                    let peer = peers[probe_index % peers.len()];
                    probe.record(peer, probe_peer(peer).await);
                    probe_index = probe_index.wrapping_add(1);
                } else {
                    probe = ProbeCache::default();
                }
            }
            let connectivity = &probe.result;
            status.connectivity = connectivity.clone();
            if connectivity.failed() {
                status.phase = "Degraded".into();
                status.message =
                    "Joined the network, but some IPv4/IPv6 connectivity checks to same-account devices failed; retrying automatically".into();
            } else if connectivity.peer.is_some() && !degraded {
                status.message = "Joined account virtual network; connectivity checks to same-account devices passed".into();
            } else if !degraded {
                status.message = "Joined account virtual network; waiting for same-account devices to come online and verify connectivity".into();
            }
            if let Some(error) = std::env::var_os("TEXO_NETWORK_TESTING")
                .is_none()
                .then(crate::network_service::status)
                .flatten()
                .and_then(|s| s.compatibility_error)
            {
                status.phase = "Degraded".into();
                status.message = error;
            }
            Ok(())
        }
        .await;
        if let Err(error) = result {
            gateway.take();
            status.phase = if authorization_expired(&error) {
                let _ = stop_device(Some(&config.device)).await;
                "NeedsLogin"
            } else {
                "Offline"
            }
            .into();
            status.message = error.to_string();
        }
        save_status(status)?;
        tokio::time::sleep(Duration::from_secs(if first { 1 } else { 10 })).await;
        first = false;
    }
}
async fn probe_peer(peer: &Peer) -> Connectivity {
    let mut result = Connectivity {
        checked_at: now(),
        ..Default::default()
    };
    let key: Option<[u8; 32]> = crate::relay_client::load_access()
        .ok()
        .and_then(|access| access.keys.get(&peer.name).cloned())
        .and_then(|key| base64::engine::general_purpose::STANDARD.decode(key).ok())
        .and_then(|key| key.try_into().ok());
    result.peer = Some(peer.name.clone());
    let check = |address: Option<IpAddr>| async move {
        let Some(address) = address.filter(|ip| virtual_ip(*ip)) else {
            return None;
        };
        Some(probe_endpoint(SocketAddr::new(address, PORT), key).await)
    };
    (result.ipv4, result.ipv6) = tokio::join!(
        check(peer.addresses.iter().copied().find(IpAddr::is_ipv4)),
        check(peer.addresses.iter().copied().find(IpAddr::is_ipv6))
    );
    result
}
async fn probe_endpoint(address: SocketAddr, key: Option<[u8; 32]>) -> bool {
    tokio::time::timeout(Duration::from_secs(6), async {
        let mut socket = dial(address).await?;
        socket.set_nodelay(true)?;
        if let Some(key) = key {
            crate::network_stream::handshake(&mut socket, &key, true).await?;
        } else {
            // Host-only Core intentionally has no vault-derived keys for
            // other devices. Check the ctx endpoint over the authenticated
            // WireGuard peer without granting it application RPC access.
            use tokio::io::{AsyncReadExt, AsyncWriteExt};
            let mut hello = b"CTXNET1\0".to_vec();
            hello.extend(rand::random::<[u8; 16]>());
            socket.write_all(&hello).await?;
            let mut response = [0u8; 24];
            socket.read_exact(&mut response).await?;
            ensure!(&response[..8] == b"CTXNET1\0", "Peer not ready yet");
        }
        Ok::<(), anyhow::Error>(())
    })
    .await
    .is_ok_and(|r| r.is_ok())
}
async fn serve_gateway(
    listener: tokio::net::TcpListener,
    bind: Option<IpAddr>,
    sessions: std::sync::Arc<crate::multipath::HostSessions>,
) -> Result<()> {
    let host = crate::relay::load()?;
    let key: [u8; 32] = base64::engine::general_purpose::STANDARD
        .decode(&host.key)?
        .try_into()
        .map_err(|_| anyhow::anyhow!("Invalid virtual network application key"))?;
    let limit = std::sync::Arc::new(tokio::sync::Semaphore::new(64));
    let mut tasks = tokio::task::JoinSet::new();
    loop {
        tokio::select! {
            accepted=listener.accept()=>{let(socket,_)=accepted?;let Ok(permit)=limit.clone().try_acquire_owned()else{continue};
                let sessions = sessions.clone();
                tasks.spawn(async move{let _permit=permit;if let Err(error)=serve_connection(socket,key,bind,sessions).await{tracing::debug!("Virtual network application channel closed: {error:#}");}});
            },_ = tasks.join_next(),if !tasks.is_empty()=>{},
        }
    }
}

pub(crate) async fn serve_connection(
    mut socket: tokio::net::TcpStream,
    key: [u8; 32],
    bind: Option<IpAddr>,
    sessions: std::sync::Arc<crate::multipath::HostSessions>,
) -> Result<()> {
    socket.set_nodelay(true)?;
    let session = tokio::time::timeout(
        Duration::from_secs(5),
        crate::network_stream::handshake(&mut socket, &key, false),
    )
    .await??;
    let (stream, task) = crate::network_stream::bridge(socket, session);
    let mut bridge = crate::p2p::AbortTask(task);
    let (read, write) = tokio::io::split(stream);
    crate::p2p::serve_network_with_sessions(read, write, bind, sessions).await?;
    // Attaching a carrier transfers its IO to the host actor. The encrypted
    // record bridge must outlive that attach call and stay until TCP ends.
    (&mut bridge.0).await.context("Virtual network record task exited")??;
    Ok(())
}
async fn dial(address: SocketAddr) -> Result<tokio::net::TcpStream> {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    if std::env::var_os("TEXO_NETWORK_TESTING").is_some() {
        if let Ok(proxy) = std::env::var("TEXO_NETWORK_SOCKS") {
            let proxy: SocketAddr = proxy.parse()?;
            ensure!(proxy.ip().is_loopback(), "Test proxy must be local");
            let mut socket = tokio::net::TcpStream::connect(proxy).await?;
            socket.write_all(&[5, 1, 0]).await?;
            let mut hello = [0; 2];
            socket.read_exact(&mut hello).await?;
            ensure!(hello == [5, 0], "Test virtual network proxy does not support unauthenticated handshakes");
            let mut request = vec![5, 1, 0];
            match address.ip() {
                IpAddr::V4(ip) => {
                    request.push(1);
                    request.extend(ip.octets());
                }
                IpAddr::V6(ip) => {
                    request.push(4);
                    request.extend(ip.octets());
                }
            }
            request.extend(address.port().to_be_bytes());
            socket.write_all(&request).await?;
            let mut reply = [0; 4];
            socket.read_exact(&mut reply).await?;
            ensure!(reply[0] == 5 && reply[1] == 0, "Virtual network connection rejected");
            let len = match reply[3] {
                1 => 6,
                4 => 18,
                3 => socket.read_u8().await? as usize + 2,
                _ => anyhow::bail!("Test proxy returned an invalid address"),
            };
            let mut bound = vec![0; len];
            socket.read_exact(&mut bound).await?;
            return Ok(socket);
        }
    }
    Ok(tokio::net::TcpStream::connect(address).await?)
}
// A lost SYN or an authenticated handshake stalled on one IP family must not
// hold the other family behind its full connect/handshake timeout. Dropping the
// losing futures closes their sockets before any application bridge is started.
const ADDRESS_RACE_DELAY: Duration = Duration::from_millis(500);
async fn race_addresses<T, F, Fut>(addresses: &[IpAddr], attempt: F) -> Result<T>
where
    F: Fn(IpAddr) -> Fut,
    Fut: std::future::Future<Output = Result<T>>,
{
    use futures_util::{StreamExt, stream::FuturesUnordered};
    let mut addresses = addresses.iter().copied();
    let first = addresses.next().context("Virtual network peer has no available address yet")?;
    let mut pending = FuturesUnordered::new();
    pending.push(attempt(first));
    let delay = tokio::time::sleep(ADDRESS_RACE_DELAY);
    tokio::pin!(delay);
    let mut last_error = None;
    loop {
        tokio::select! {
            Some(result) = pending.next(), if !pending.is_empty() => {
                match result {
                    Ok(value) => return Ok(value),
                    Err(error) => last_error = Some(error),
                }
                // An explicit refusal should advance immediately, without
                // waiting out the stagger intended for a silent/slow path.
                if let Some(address) = addresses.next() {
                    pending.push(attempt(address));
                    delay.as_mut().reset(tokio::time::Instant::now() + ADDRESS_RACE_DELAY);
                }
            }
            _ = &mut delay, if addresses.len() != 0 => {
                pending.push(attempt(addresses.next().expect("remaining address")));
                delay.as_mut().reset(tokio::time::Instant::now() + ADDRESS_RACE_DELAY);
            }
        }
        if pending.is_empty() && addresses.len() == 0 {
            return Err(last_error.context("Virtual network peer has no available address yet")?);
        }
    }
}
pub async fn connect(
    name: &str,
    access: &crate::relay_client::Access,
) -> Result<Option<(DuplexStream, tokio::task::JoinHandle<Result<()>>)>> {
    if std::env::var_os("TEXO_NETWORK_DISABLED").is_some() {
        return Ok(None);
    }
    let state = status();
    if !matches!(state.phase.as_str(), "Running" | "Degraded") {
        return Ok(None);
    }
    let Some(peer) = state
        .peers
        .iter()
        .find(|peer| peer.name == name && peer.online && !peer.client_only)
    else {
        return Ok(None);
    };
    let mut addresses: Vec<_> = peer
        .addresses
        .iter()
        .copied()
        .filter(|ip| virtual_ip(*ip))
        .collect();
    addresses.sort_by_key(|ip| {
        let health = &state.connectivity;
        let failed = health.peer.as_deref() == Some(name)
            && (if ip.is_ipv4() {
                health.ipv4
            } else {
                health.ipv6
            }) == Some(false);
        (failed, !ip.is_ipv4())
    });
    if addresses.is_empty() {
        return Ok(None);
    }
    let key: [u8; 32] = base64::engine::general_purpose::STANDARD
        .decode(
            access
                .keys
                .get(name)
                .context("Application authorization for this device has not synced yet")?,
        )?
        .try_into()
        .map_err(|_| anyhow::anyhow!("Invalid application authorization"))?;
    let (socket, session) = race_addresses(&addresses, |address| async move {
        let mut socket =
            tokio::time::timeout(Duration::from_secs(3), dial(SocketAddr::new(address, PORT)))
                .await??;
        socket.set_nodelay(true)?;
        let session = tokio::time::timeout(
            Duration::from_secs(5),
            crate::network_stream::handshake(&mut socket, &key, true),
        )
        .await??;
        Ok((socket, session))
    })
    .await?;
    Ok(Some(crate::network_stream::bridge(socket, session)))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test(start_paused = true)]
    async fn alternate_address_bypasses_stalled_path_and_cancels_it() {
        use std::sync::{
            Arc,
            atomic::{AtomicBool, Ordering},
        };
        struct Dropped(Arc<AtomicBool>);
        impl Drop for Dropped {
            fn drop(&mut self) {
                self.0.store(true, Ordering::SeqCst);
            }
        }
        let addresses = [
            "100.64.0.1".parse().unwrap(),
            "fd7a:115c:a1e0::1".parse().unwrap(),
        ];
        let dropped = Arc::new(AtomicBool::new(false));
        let start = tokio::time::Instant::now();
        let winner = race_addresses(&addresses, |address| {
            let dropped = dropped.clone();
            async move {
                if address == addresses[0] {
                    let _cancelled = Dropped(dropped);
                    std::future::pending::<Result<IpAddr>>().await
                } else {
                    Ok(address)
                }
            }
        })
        .await
        .unwrap();
        assert_eq!(winner, addresses[1]);
        assert_eq!(start.elapsed(), ADDRESS_RACE_DELAY);
        assert!(
            dropped.load(Ordering::SeqCst),
            "the stalled socket future must be dropped"
        );
    }
    #[tokio::test(start_paused = true)]
    async fn fast_preferred_address_does_not_open_a_second_connection() {
        use std::sync::atomic::{AtomicUsize, Ordering};
        let addresses = [
            "100.64.0.1".parse().unwrap(),
            "fd7a:115c:a1e0::1".parse().unwrap(),
        ];
        let starts = AtomicUsize::new(0);
        let winner = race_addresses(&addresses, |address| {
            starts.fetch_add(1, Ordering::SeqCst);
            async move {
                tokio::time::sleep(Duration::from_millis(20)).await;
                Ok(address)
            }
        })
        .await
        .unwrap();
        assert_eq!(winner, addresses[0]);
        assert_eq!(starts.load(Ordering::SeqCst), 1);
    }
    #[tokio::test(start_paused = true)]
    async fn refused_address_advances_immediately_and_all_failures_are_reported() {
        let addresses = [
            "100.64.0.1".parse().unwrap(),
            "fd7a:115c:a1e0::1".parse().unwrap(),
        ];
        let start = tokio::time::Instant::now();
        let winner = race_addresses(&addresses, |address| async move {
            ensure!(address != addresses[0], "connection refused");
            Ok(address)
        })
        .await
        .unwrap();
        assert_eq!(winner, addresses[1]);
        assert_eq!(start.elapsed(), Duration::ZERO);
        let error = race_addresses::<(), _, _>(&addresses, |_| async { bail!("both failed") })
            .await
            .unwrap_err();
        assert!(error.to_string().contains("both failed"));
    }
    #[tokio::test]
    async fn address_race_requires_application_authentication_before_winning() {
        let addresses = [
            "100.64.0.1".parse().unwrap(),
            "fd7a:115c:a1e0::1".parse().unwrap(),
        ];
        let winner = tokio::time::timeout(
            Duration::from_secs(2),
            race_addresses(&addresses, |address| async move {
                let (mut client, mut server) = tokio::io::duplex(65536);
                let key = [11; 32];
                let host_key = if address == addresses[0] {
                    [12; 32]
                } else {
                    key
                };
                let host = async move {
                    crate::network_stream::handshake(&mut server, &host_key, false)
                        .await
                        .map(drop)
                };
                let client = async move {
                    crate::network_stream::handshake(&mut client, &key, true)
                        .await
                        .map(|_| address)
                };
                let (result, _) = tokio::join!(client, host);
                result
            }),
        )
        .await
        .unwrap()
        .unwrap();
        assert_eq!(
            winner, addresses[1],
            "a fast TCP connection with the wrong key cannot win"
        );
    }
    #[tokio::test]
    async fn stalled_tcp_handshake_does_not_block_other_address_and_socket_is_closed() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let stalled = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let ready = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let ports = [stalled.local_addr().unwrap(), ready.local_addr().unwrap()];
        let addresses = [
            "100.64.0.1".parse().unwrap(),
            "fd7a:115c:a1e0::1".parse().unwrap(),
        ];
        let key = [19; 32];
        let stalled_host = tokio::spawn(async move {
            let (mut socket, _) = stalled.accept().await.unwrap();
            let mut hello = [0; 24];
            socket.read_exact(&mut hello).await.unwrap();
            assert_eq!(&hello[..8], b"CTXNET1\0");
            // Complete TCP, then never answer the application challenge. A TCP
            // success alone cannot win, and cancelling must close this socket.
            let n = tokio::time::timeout(Duration::from_secs(3), socket.read_u8())
                .await
                .unwrap();
            assert_eq!(n.unwrap_err().kind(), std::io::ErrorKind::UnexpectedEof);
        });
        let good_host = tokio::spawn(async move {
            let (mut socket, _) = ready.accept().await.unwrap();
            socket.set_nodelay(true).unwrap();
            crate::network_stream::handshake(&mut socket, &key, false)
                .await
                .unwrap();
            socket.shutdown().await.unwrap();
        });
        let start = tokio::time::Instant::now();
        let winner = tokio::time::timeout(
            Duration::from_secs(3),
            race_addresses(&addresses, |address| async move {
                let target = ports[usize::from(address != addresses[0])];
                let mut socket = tokio::net::TcpStream::connect(target).await?;
                socket.set_nodelay(true)?;
                crate::network_stream::handshake(&mut socket, &key, true).await?;
                Ok(address)
            }),
        )
        .await
        .unwrap()
        .unwrap();
        assert_eq!(winner, addresses[1]);
        assert!(start.elapsed() < Duration::from_secs(2));
        stalled_host.await.unwrap();
        good_host.await.unwrap();
    }
    #[test]
    fn rejoined_or_offline_nodes_never_inherit_a_previous_failed_probe() {
        let mut peer = Peer {
            name: "core-a".into(),
            device: "old-device".into(),
            node_id: "2".into(),
            addresses: vec!["100.64.0.2".parse().unwrap()],
            online: true,
            client_only: false,
        };
        let mut cache = ProbeCache::default();
        cache.record(
            &peer,
            Connectivity {
                peer: Some(peer.name.clone()),
                ipv4: Some(false),
                ipv6: Some(false),
                checked_at: 1000,
            },
        );
        cache.refresh(&[peer.clone()]);
        assert!(!cache.due(1001));
        assert!(cache.due(1010));
        peer.node_id = "4".into();
        cache.refresh(&[peer.clone()]);
        assert!(cache.due(1001));
        assert!(!cache.result.failed());
        cache.record(
            &peer,
            Connectivity {
                peer: Some(peer.name.clone()),
                ipv4: Some(true),
                checked_at: 1001,
                ..Default::default()
            },
        );
        peer.online = false;
        cache.refresh(&[peer.clone()]);
        assert!(cache.result.peer.is_none());
        peer.online = true;
        cache.record(
            &peer,
            Connectivity {
                peer: Some(peer.name.clone()),
                ipv4: Some(false),
                ..Default::default()
            },
        );
        peer.client_only = true;
        cache.refresh(&[peer]);
        assert!(cache.result.peer.is_none());
    }
    #[tokio::test]
    async fn peer_probes_verify_real_protocol_and_available_application_keys() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        for (key, invalid, expected) in [
            (Some([7; 32]), false, true),
            (Some([9; 32]), false, false),
            (None, false, true),
            (None, true, false),
        ] {
            let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
            let address = listener.local_addr().unwrap();
            let server = tokio::spawn(async move {
                let (mut socket, _) = listener.accept().await.unwrap();
                if invalid {
                    let mut hello = [0; 24];
                    socket.read_exact(&mut hello).await.unwrap();
                    socket.write_all(&[0; 24]).await.unwrap();
                } else {
                    let _ = crate::network_stream::handshake(&mut socket, &[7; 32], false).await;
                }
            });
            assert_eq!(probe_endpoint(address, key).await, expected);
            server.await.unwrap();
        }
    }
    #[test]
    fn only_virtual_network_addresses_can_be_used_for_device_transport() {
        for ip in ["100.64.0.0", "100.127.255.255", "fd7a:115c:a1e0::1"] {
            assert!(virtual_ip(ip.parse().unwrap()));
        }
        for ip in [
            "100.63.255.255",
            "100.128.0.0",
            "127.0.0.1",
            "8.8.8.8",
            "198.51.100.1",
            "::1",
            "fd7a:115c:a1e1::1",
        ] {
            assert!(!virtual_ip(ip.parse().unwrap()));
        }
    }
    #[test]
    fn enrollment_rejects_invalid_device_and_insecure_service_addresses() {
        let mut config = Config {
            server: "https://sync.example/sync".into(),
            token: "scoped".into(),
            name: "mac-test".into(),
            device: "a".repeat(32),
            hostname: format!("texo-{}", "a".repeat(32)),
            generation: "generation".into(),
        };
        assert!(validate_config(&config).is_ok());
        config.server = "http://public.example".into();
        assert!(validate_config(&config).is_err());
        config.server = "https://sync.example/sync".into();
        config.hostname = "someone-else".into();
        assert!(validate_config(&config).is_err());
    }
}

#[cfg(test)]
mod authorization_message_tests {
    use super::*;
    #[test]
    fn recognizes_current_and_legacy_authorization_failures() {
        for message in [AUTHORIZATION_EXPIRED, "虚拟网络授权已失效，请重新登录"] {
            assert!(authorization_expired(&anyhow::anyhow!(message)));
        }
        assert!(!authorization_expired(&anyhow::anyhow!("connection timed out")));
    }
}
