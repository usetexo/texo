//!
//!
//! ```text
//! ```
//!
//!
//!

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use anyhow::{Context, Result, bail};
use texo_proto::broker::{Envelope, Event, Request, Response};
use texo_proto::paths;
use texo_proto::remote::{
    LocalIdentity, RemoteFile, RemoteInfo, RemoteLabels, RemoteSpec, RemoteState, RemoteStatus,
};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::UnixStream;

///
const PROBE_TIMEOUT: Duration = Duration::from_secs(30);

const BIND_TIMEOUT: Duration = Duration::from_secs(30);

///
const BACKOFF_MIN: Duration = Duration::from_secs(2);
const BACKOFF_MAX: Duration = Duration::from_secs(60);

pub struct Remotes {
    file: PathBuf,
    events: tokio::sync::broadcast::Sender<Event>,
    inner: Mutex<Inner>,
    ///
    gates: tokio::sync::Mutex<HashMap<String, Arc<tokio::sync::Mutex<()>>>>,
    me: Mutex<LocalIdentity>,
    relay_host: Mutex<Option<RelayHost>>,
    network_host: Mutex<Option<RelayHost>>,
    last_network_device: Mutex<Option<String>>,
    relay_access: Mutex<Vec<u8>>,
}

struct RelayHost {
    configuration: Vec<u8>,
    task: tokio::task::JoinHandle<()>,
}

#[derive(Default)]
struct Inner {
    specs: Vec<RemoteSpec>,
    states: HashMap<String, RemoteState>,
    running: HashMap<String, Running>,
    ///
    epochs: HashMap<String, u64>,
}

struct Running {
    pid: u32,
    supervisor: tokio::task::JoinHandle<()>,
}

impl Remotes {
    pub fn load(file: PathBuf, events: tokio::sync::broadcast::Sender<Event>) -> Arc<Self> {
        let specs = match std::fs::read(&file) {
            Ok(bytes) => match serde_json::from_slice::<RemoteFile>(&bytes) {
                Ok(parsed) => parsed.remotes,
                Err(e) => {
                    tracing::warn!("Failed to parse {} ({e}); treating remote list as empty", file.display());
                    Vec::new()
                }
            },
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Vec::new(),
            Err(e) => {
                tracing::warn!("Failed to read {}: {e}", file.display());
                Vec::new()
            }
        };
        let states = specs
            .iter()
            .map(|s| (s.name.clone(), RemoteState::Down))
            .collect();
        Arc::new(Self {
            file,
            events,
            inner: Mutex::new(Inner {
                specs,
                states,
                ..Default::default()
            }),
            gates: tokio::sync::Mutex::new(HashMap::new()),
            me: Mutex::new(local_identity()),
            relay_host: Mutex::new(None),
            network_host: Mutex::new(None),
            last_network_device: Mutex::new(None),
            relay_access: Mutex::new(Vec::new()),
        })
    }

    #[cfg(test)]
    fn set_identity(&self, me: LocalIdentity) {
        *self.me.lock().unwrap_or_else(|e| e.into_inner()) = me;
    }

    #[cfg(all(test, texo_internal))]
    pub(crate) fn insert_test_up_remote(&self, name: &str) {
        let mut inner = self.lock();
        inner.specs.push(RemoteSpec {
            name: name.into(),
            host: format!("relay:{name}"),
            texo_home: None,
            texo_bin: None,
            auto: false,
        });
        inner.states.insert(
            name.into(),
            RemoteState::Up {
                build: Some("test-build".into()),
                home: Some("/tmp".into()),
                machine: Some(name.into()),
            },
        );
    }

    fn is_self(&self, spec: &RemoteSpec) -> bool {
        self.me
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .is_self(spec)
    }

    fn labels(&self) -> RemoteLabels {
        self.file.parent().map(RemoteLabels::load_in).unwrap_or_default()
    }

    pub fn list(&self) -> Vec<RemoteStatus> {
        let labels = self.labels();
        let inner = self.lock();
        inner.specs.iter().map(|s| self.status(s, &inner, &labels)).collect()
    }

    pub fn get(&self, name: &str) -> Option<RemoteStatus> {
        let labels = self.labels();
        let inner = self.lock();
        inner
            .specs
            .iter()
            .find(|s| s.name == name)
            .map(|s| self.status(s, &inner, &labels))
    }

    fn status(&self, spec: &RemoteSpec, inner: &Inner, labels: &RemoteLabels) -> RemoteStatus {
        let mut status = status(spec, inner);
        status.is_self = self.is_self(spec);
        status.display_name = labels.for_spec(spec).map(str::to_owned);
        status
    }

    ///
    pub fn start_auto(self: &Arc<Self>) {
        if let Err(error) = self.reload_relay() {
            tracing::warn!("Failed to start account relay: {error:#}");
        }
        let auto: Vec<String> = self
            .lock()
            .specs
            .iter()
            .filter(|s| s.auto && s.host.starts_with("relay:") && !self.is_self(s))
            .map(|s| s.name.clone())
            .collect();
        for name in auto {
            let this = self.clone();
            tokio::spawn(async move {
                if let Err(e) = this.connect(&name).await {
                    tracing::info!("Failed to automatically connect to remote {name}: {e:#}");
                }
            });
        }
    }

    pub async fn add(self: &Arc<Self>, spec: RemoteSpec) -> Result<RemoteStatus> {
        texo_proto::validate_remote_name(&spec.name).map_err(anyhow::Error::msg)?;
        let socket = paths::remote_socket(&spec.name);
        paths::check_socket_path(&socket).map_err(anyhow::Error::msg)?;
        if spec.host.trim().is_empty() {
            bail!("Remote {} has no address", spec.name);
        }
        if !spec.host.starts_with("relay:") {
            bail!("Manual SSH remotes have been removed; sign in to the same sync account on the target machine to connect automatically");
        }

        let name = spec.name.clone();
        self.stop(&name);
        {
            let mut inner = self.lock();
            inner.specs.retain(|s| s.name != name);
            inner.specs.push(spec);
            inner.states.insert(name.clone(), RemoteState::Down);
        }
        self.save()?;
        self.broadcast(&name);

        if self.get(&name).is_some_and(|r| r.spec.auto) {
            self.connect(&name).await?;
        }
        self.get(&name).context("Remote disappeared immediately after being added")
    }

    pub fn remove(&self, name: &str) -> Result<()> {
        let existed = {
            let mut inner = self.lock();
            let before = inner.specs.len();
            inner.specs.retain(|s| s.name != name);
            inner.specs.len() != before
        };
        if !existed {
            bail!("Remote {name} not found");
        }
        self.stop(name);
        {
            let mut inner = self.lock();
            inner.states.remove(name);
            inner.epochs.remove(name);
        }
        self.save()?;
        let _ = self.events.send(Event::RemoteRemoved {
            remote: name.to_string(),
        });
        Ok(())
    }

    pub fn disconnect(&self, name: &str) -> Result<RemoteStatus> {
        if self.get(name).is_none() {
            bail!("Remote {name} not found");
        }
        self.stop(name);
        self.set_state(name, RemoteState::Down);
        self.get(name).context("Remote disappeared")
    }

    ///
    pub async fn connect(self: &Arc<Self>, name: &str) -> Result<RemoteStatus> {
        let gate = self.gate(name).await;
        let _held = gate.lock().await;

        let Some(spec) = self.spec(name) else {
            bail!("Remote {name} not found");
        };
        if self.is_self(&spec) {
            bail!("{name} is this machine; no connection is needed");
        }
        //
        //
        //
        if self.get(name).is_some_and(|r| r.state.is_up()) && self.tunnel_alive(name) {
            let socket = paths::remote_socket(name);
            let build = match hello(&socket).await {
                Some(build) => Some(build),
                // A live multipath tunnel transmitting a large snapshot or
                // switching carriers can stall >5s; give it one more bounded
                // probe while the tunnel process is still alive before tearing
                // down every open remote stream.
                None if self.tunnel_alive(name) => {
                    hello_with_timeout(&socket, Duration::from_secs(10)).await
                }
                None => None,
            };
            if let Some(build) = build {
                let (home, machine) = match self.get(name).map(|r| r.state) {
                    Some(RemoteState::Up { home, machine, .. }) => (home, machine),
                    _ => (None, None),
                };
                self.set_state(
                    name,
                    RemoteState::Up {
                        build,
                        home,
                        machine,
                    },
                );
                return self.get(name).context("Remote disappeared");
            }
        }
        self.stop(name);
        self.set_state(name, RemoteState::Connecting);

        match self.clone().dial(&spec).await {
            Ok((build, home, machine)) => {
                self.set_state(
                    name,
                    RemoteState::Up {
                        build,
                        home,
                        machine,
                    },
                );
                self.get(name).context("Remote disappeared")
            }
            Err(e) => {
                let message = format!("{e:#}");
                self.set_state(name, RemoteState::Failed { message });
                self.clone().supervise_retry(spec, BACKOFF_MIN);
                Err(e)
            }
        }
    }

    async fn dial(
        self: Arc<Self>,
        spec: &RemoteSpec,
    ) -> Result<(Option<String>, Option<String>, Option<String>)> {
        let Some(relay_name) = spec.host.strip_prefix("relay:") else {
            bail!(
                "Manual SSH connections for remote {} have been removed; remove this entry and sign in to the same sync account on the target machine",
                spec.name
            );
        };
        let info = probe(spec).await?;
        if let Some(current) = self
            .lock()
            .specs
            .iter_mut()
            .find(|current| current.name == spec.name)
        {
            current.texo_bin = info.texo_bin.clone();
        }
        self.save()?;
        let local = paths::remote_socket(&spec.name);
        let epoch = self.bump_epoch(&spec.name);

        if crate::state::socket_is_live(&local) {
            if self.tunnel_alive(&spec.name) && hello(&local).await.is_some() {
                return Ok((info.broker_build, Some(info.home), info.machine));
            }
            bail!(
                "{} already has a listener. Is another broker connecting to the same remote?",
                local.display()
            );
        }
        let _ = std::fs::remove_file(&local);

        let log = paths::log_dir().join(format!("r-{}.log", spec.name));
        let mut tunnel = relay_stdio_tunnel(relay_name, &local, &log)?;
        let build = wait_for_tunnel(&mut tunnel, &local, &log).await?;
        let pid = tunnel.child.id().context("Remote channel disappeared immediately after starting")?;

        let this = self.clone();
        let owned = spec.clone();
        let name = spec.name.clone();
        let supervisor = tokio::spawn(async move {
            let spec = owned;
            let status = tunnel.wait().await;
            if !this.epoch_is_current(&name, epoch) {
                return; // A disconnect or reconnect invalidated this attempt.
            }
            let why = tail(&log).unwrap_or_default();
            let status = match status {
                Ok(s) => format!("Remote channel exited ({s})"),
                Err(e) => format!("Failed to wait for remote channel: {e}"),
            };
            let message = if why.is_empty() {
                status
            } else {
                format!("{status}：{why}")
            };
            tracing::info!("Tunnel to remote {name} disconnected: {message}");
            this.set_state(&name, RemoteState::Failed { message });
            this.clone().supervise_retry(spec, BACKOFF_MIN);
        });

        self.lock()
            .running
            .insert(spec.name.clone(), Running { pid, supervisor });
        Ok((build, Some(info.home), info.machine))
    }

    ///
    fn supervise_retry(self: Arc<Self>, spec: RemoteSpec, delay: Duration) {
        let name = spec.name.clone();
        let epoch = self.lock().epochs.get(&name).copied().unwrap_or(0);
        let this = self.clone();
        let task = tokio::spawn(async move {
            tokio::time::sleep(delay).await;
            let gate = this.gate(&spec.name).await;
            let _held = gate.lock().await;
            if !this.epoch_is_current(&spec.name, epoch) || this.spec(&spec.name).is_none() {
                return;
            }
            if this.get(&spec.name).is_some_and(|r| r.state.is_up()) {
                return;
            }
            this.set_state(&spec.name, RemoteState::Connecting);
            match this.clone().dial(&spec).await {
                Ok((build, home, machine)) => {
                    tracing::info!("Reconnected to remote {}", spec.name);
                    this.set_state(
                        &spec.name,
                        RemoteState::Up {
                            build,
                            home,
                            machine,
                        },
                    );
                }
                Err(e) => {
                    this.set_state(
                        &spec.name,
                        RemoteState::Failed {
                            message: format!("{e:#}"),
                        },
                    );
                    let next = (delay * 2).min(BACKOFF_MAX);
                    this.supervise_retry(spec, next);
                }
            }
        });
        self.lock().running.insert(
            name,
            Running {
                pid: 0,
                supervisor: task,
            },
        );
    }

    fn stop(&self, name: &str) {
        self.bump_epoch(name);
        let Some(running) = self.lock().running.remove(name) else {
            return;
        };
        running.supervisor.abort();
        if running.pid != 0
            && let Some(pid) = rustix::process::Pid::from_raw(running.pid as i32)
        {
            let _ = rustix::process::kill_process(pid, rustix::process::Signal::TERM);
        }
        let _ = std::fs::remove_file(paths::remote_socket(name));
        let _ = std::fs::remove_file(paths::remote_agent_socket(name));
        let _ = std::fs::remove_file(paths::remote_request_socket(name));
    }

    pub fn shutdown(&self) {
        if let Some(host) = self
            .network_host
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .take()
        {
            host.task.abort();
        }
        if let Some(host) = self
            .relay_host
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .take()
        {
            host.task.abort();
        }
        let names: Vec<String> = self.lock().running.keys().cloned().collect();
        for name in names {
            self.stop(&name);
        }
    }

    fn reload_network(self: &Arc<Self>) -> Result<()> {
        let configuration = read_optional(&paths::root().join("network.json"))?;
        let current_device = serde_json::from_slice::<serde_json::Value>(&configuration)
            .ok()
            .and_then(|c| c["device"].as_str().map(str::to_owned));
        let mut host = self.network_host.lock().unwrap_or_else(|e| e.into_inner());
        if host
            .as_ref()
            .is_some_and(|h| h.configuration == configuration && !h.task.is_finished())
        {
            if let Some(device) = current_device {
                *self.last_network_device.lock().unwrap_or_else(|e| e.into_inner()) = Some(device);
            }
            return Ok(());
        }
        let previous = host.take();
        let old_device = previous
            .as_ref()
            .and_then(|p| serde_json::from_slice::<serde_json::Value>(&p.configuration).ok())
            .and_then(|c| c["device"].as_str().map(str::to_owned))
            .or_else(|| {
                self.last_network_device
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .take()
            });
        if let Some(previous) = previous {
            previous.task.abort();
        }
        let executable = std::env::current_exe()?;
        let cleanup = configuration.is_empty();
        if cleanup {
            if let Some(device) = old_device {
                let executable = executable.clone();
                tokio::spawn(async move {
                    let _ = tokio::process::Command::new(executable)
                        .args(["network", "stop", "--device", &device])
                        .kill_on_drop(true)
                        .output()
                        .await;
                });
            }
            let pending = std::fs::read_dir(paths::root().join("network"))
                .ok()
                .is_some_and(|entries| {
                    entries
                        .flatten()
                        .any(|entry| entry.file_name().to_string_lossy().starts_with("revoke-"))
                });
            if !pending {
                return Ok(());
            }
        } else if let Some(device) = current_device {
            *self.last_network_device.lock().unwrap_or_else(|e| e.into_inner()) = Some(device);
        }
        std::fs::create_dir_all(paths::log_dir())?;
        let log = paths::log_dir().join("network.log");
        let task = tokio::spawn(async move {
            loop {
                let result = async {
                    let output = std::fs::OpenOptions::new()
                        .create(true)
                        .append(true)
                        .open(&log)?;
                    let mut child = tokio::process::Command::new(&executable)
                        .args(["network", if cleanup { "revoke-pending" } else { "run" }])
                        .stdin(std::process::Stdio::null())
                        .stdout(std::process::Stdio::from(output.try_clone()?))
                        .stderr(std::process::Stdio::from(output))
                        .kill_on_drop(true)
                        .spawn()?;
                    child.wait().await.context("Virtual network process exited")
                }
                .await;
                if cleanup && result.as_ref().is_ok_and(|status| status.success()) {
                    return;
                }
                tracing::warn!("Account virtual network process exited: {result:?}");
                tokio::time::sleep(std::time::Duration::from_secs(5)).await;
            }
        });
        *host = Some(RelayHost {
            configuration,
            task,
        });
        Ok(())
    }

    /// The broker owns the host uplink so closing the app does not stop remote access.
    pub fn reload_relay(self: &Arc<Self>) -> Result<()> {
        let configuration = read_optional(&paths::root().join("relay.json"))?;
        // Desktop-generated credentials are managed here. A manually configured
        // relay.json without a generation remains owned by its existing service.
        let managed = serde_json::from_slice::<serde_json::Value>(&configuration)
            .ok()
            .and_then(|value| {
                value
                    .get("generation")
                    .and_then(|v| v.as_str())
                    .map(|v| !v.is_empty())
            })
            .unwrap_or(false);
        *self.me.lock().unwrap_or_else(|e| e.into_inner()) = local_identity();
        if managed {
            // In managed account mode, one unified host process owns both the
            // relay uplink and the virtual-network gateway so they share one
            // HostSessions registry. Stop any standalone network process first.
            if let Some(previous) = self
                .network_host
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .take()
            {
                if let Some(device) =
                    serde_json::from_slice::<serde_json::Value>(&previous.configuration)
                        .ok()
                        .and_then(|c| c["device"].as_str().map(str::to_owned))
                {
                    *self.last_network_device.lock().unwrap_or_else(|e| e.into_inner()) =
                        Some(device);
                }
                previous.task.abort();
            }
            let network_cfg = read_optional(&paths::root().join("network.json"))?;
            let current_device = serde_json::from_slice::<serde_json::Value>(&network_cfg)
                .ok()
                .and_then(|c| c["device"].as_str().map(str::to_owned));
            let mut last = self.last_network_device.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(device) = current_device {
                *last = Some(device);
            } else if let Some(old_device) = last.take() {
                drop(last);
                if let Ok(executable) = std::env::current_exe() {
                    tokio::spawn(async move {
                        let _ = tokio::process::Command::new(executable)
                            .args(["network", "stop", "--device", &old_device])
                            .kill_on_drop(true)
                            .output()
                            .await;
                    });
                }
            }
        }
        let mut host = self.relay_host.lock().unwrap_or_else(|e| e.into_inner());
        if host
            .as_ref()
            .is_none_or(|running| running.configuration != configuration)
        {
            if let Some(previous) = host.take() {
                previous.task.abort();
            }
            if managed {
                let executable = std::env::current_exe()?;
                std::fs::create_dir_all(paths::log_dir()).context("Failed to create relay log directory")?;
                disable_legacy_relay_service();
                let log = paths::log_dir().join("relay-host.log");
                let task = tokio::spawn(async move {
                    let mut delay = BACKOFF_MIN;
                    loop {
                        let result = async {
                            let output = std::fs::OpenOptions::new()
                                .create(true)
                                .append(true)
                                .open(&log)?;
                            let mut child = tokio::process::Command::new(&executable)
                                .args(["serve", "--relay", "--network"])
                                .stdin(std::process::Stdio::null())
                                .stdout(std::process::Stdio::from(output.try_clone()?))
                                .stderr(std::process::Stdio::from(output))
                                .kill_on_drop(true)
                                .spawn()?;
                            child.wait().await.context("Failed to wait for account gateway process")
                        }
                        .await;
                        tracing::warn!("Account gateway process exited: {result:?}");
                        tokio::time::sleep(delay).await;
                        delay = (delay * 2).min(BACKOFF_MAX);
                    }
                });
                *host = Some(RelayHost {
                    configuration,
                    task,
                });
            }
        }
        drop(host);
        if !managed {
            self.reload_network()?;
        }
        let access = read_optional(&paths::root().join("relay-client.json"))?;
        let changed = {
            let mut previous = self.relay_access.lock().unwrap_or_else(|e| e.into_inner());
            let changed = *previous != access;
            *previous = access.clone();
            changed
        };
        if changed {
            let specs: Vec<_> = self
                .lock()
                .specs
                .iter()
                .filter(|spec| spec.host.starts_with("relay:"))
                .cloned()
                .collect();
            for spec in specs {
                self.stop(&spec.name);
                self.set_state(&spec.name, RemoteState::Down);
                if spec.auto && !access.is_empty() {
                    let remotes = self.clone();
                    tokio::spawn(async move {
                        let _ = remotes.connect(&spec.name).await;
                    });
                }
            }
        }
        Ok(())
    }

    fn tunnel_alive(&self, name: &str) -> bool {
        let Some(pid) = self.lock().running.get(name).map(|r| r.pid) else {
            return false;
        };
        pid != 0
            && rustix::process::Pid::from_raw(pid as i32)
                .is_some_and(|pid| rustix::process::test_kill_process(pid).is_ok())
    }

    fn spec(&self, name: &str) -> Option<RemoteSpec> {
        self.lock().specs.iter().find(|s| s.name == name).cloned()
    }

    async fn gate(&self, name: &str) -> Arc<tokio::sync::Mutex<()>> {
        let mut gates = self.gates.lock().await;
        gates.entry(name.to_string()).or_default().clone()
    }

    fn bump_epoch(&self, name: &str) -> u64 {
        let mut inner = self.lock();
        let epoch = inner.epochs.entry(name.to_string()).or_insert(0);
        *epoch += 1;
        *epoch
    }

    fn epoch_is_current(&self, name: &str, epoch: u64) -> bool {
        self.lock().epochs.get(name).copied() == Some(epoch)
    }

    fn set_state(&self, name: &str, state: RemoteState) {
        {
            let mut inner = self.lock();
            if inner.states.get(name) == Some(&state) {
                return;
            }
            inner.states.insert(name.to_string(), state);
        }
        self.broadcast(name);
    }

    fn broadcast(&self, name: &str) {
        if let Some(status) = self.get(name) {
            let _ = self.events.send(Event::RemoteChanged {
                remote: Box::new(status),
            });
        }
    }

    fn save(&self) -> Result<()> {
        let file = RemoteFile {
            remotes: self.lock().specs.clone(),
        };
        let json = serde_json::to_vec_pretty(&file).context("Failed to serialize remote list")?;
        if let Some(dir) = self.file.parent() {
            std::fs::create_dir_all(dir)
                .with_context(|| format!("Failed to create directory {}", dir.display()))?;
        }
        let tmp = self.file.with_extension("json.tmp");
        std::fs::write(&tmp, &json).with_context(|| format!("Failed to write {}", tmp.display()))?;
        std::fs::rename(&tmp, &self.file)
            .with_context(|| format!("Failed to rename to {}", self.file.display()))?;
        Ok(())
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, Inner> {
        self.inner.lock().unwrap_or_else(|e| e.into_inner())
    }
}

fn status(spec: &RemoteSpec, inner: &Inner) -> RemoteStatus {
    RemoteStatus {
        display_name: None,
        spec: spec.clone(),
        state: inner
            .states
            .get(&spec.name)
            .cloned()
            .unwrap_or(RemoteState::Down),
        socket: paths::remote_socket(&spec.name),
        is_self: false,
    }
}

fn local_identity() -> LocalIdentity {
    let relay_name = std::fs::read(paths::root().join("relay.json"))
        .ok()
        .and_then(|bytes| serde_json::from_slice::<serde_json::Value>(&bytes).ok())
        .and_then(|v| v.get("name")?.as_str().map(str::to_string))
        .filter(|n| !n.trim().is_empty());
    let hostname = rustix::system::uname()
        .nodename()
        .to_str()
        .ok()
        .map(str::to_string)
        .filter(|h| !h.is_empty());
    LocalIdentity {
        relay_name,
        hostname,
    }
}

async fn probe(spec: &RemoteSpec) -> Result<RemoteInfo> {
    let Some(name) = spec.host.strip_prefix("relay:") else {
        bail!(
            "Manual SSH connections for remote {} have been removed; remove this entry and sign in to the same sync account on the target machine",
            spec.name
        );
    };
    let mut cmd = relay_command(name)?;
    // Probe paths/build without establishing a disposable P2P channel. The
    // actual long-lived broker tunnel negotiates its own direct transport.
    cmd.args(["--info", "--probe"]);
    cmd.stdin(std::process::Stdio::null());

    let out = tokio::time::timeout(PROBE_TIMEOUT, cmd.output())
        .await
        .with_context(|| format!("Connection to remote {} timed out ({PROBE_TIMEOUT:?})", spec.name))?
        .context("Failed to start account remote probe")?;

    if !out.status.success() {
        let err = String::from_utf8_lossy(&out.stderr).trim().to_string();
        bail!(
            "Probe of remote {} failed ({}): {}",
            spec.name,
            out.status,
            if err.is_empty() {
                "(no output)".into()
            } else {
                err
            }
        );
    }
    let stdout = String::from_utf8_lossy(&out.stdout);
    let line = stdout
        .lines()
        .rev()
        .find(|l| l.trim_start().starts_with('{'))
        .with_context(|| {
            format!(
                "Information probe for remote {} did not return JSON. Run `texo remote update {}` to upgrade it. Output: {}",
                spec.name,
                spec.name,
                stdout.trim()
            )
        })?;
    serde_json::from_str(line).with_context(|| format!("Failed to parse remote information: {line}"))
}

struct Tunnel {
    child: tokio::process::Child,
    bridge: Option<tokio::task::JoinHandle<Result<()>>>,
}

impl Drop for Tunnel {
    fn drop(&mut self) {
        if let Some(task) = &self.bridge {
            task.abort();
        }
    }
}

impl Tunnel {
    async fn wait(&mut self) -> Result<std::process::ExitStatus> {
        if let Some(bridge) = &mut self.bridge {
            tokio::select! {
                status = self.child.wait() => Ok(status?),
                result = bridge => {
                    result.context("Remote channel forwarding task exited")??;
                    bail!("Remote channel forwarding ended");
                }
            }
        } else {
            Ok(self.child.wait().await?)
        }
    }
}

fn disable_legacy_relay_service() {
    #[cfg(target_os = "macos")]
    {
        // The old launchd job reads the same credentials once and can survive
        // sign-out. Retire it when the account-managed broker takes ownership.
        // Never touch the user's job from an isolated TEXO_HOME.
        let Some(home) = std::env::var_os("HOME") else {
            return;
        };
        if paths::root() != PathBuf::from(home).join(".texo") {
            return;
        }
        let uid = rustix::process::getuid().as_raw();
        for label in ["com.usetexo.app-relay"] {
            let service = format!("gui/{uid}/{label}");
            let _ = std::process::Command::new("/bin/launchctl")
                .args(["bootout", &service])
                .stdout(std::process::Stdio::null())
                .stderr(std::process::Stdio::null())
                .status();
        }
    }
}

fn read_optional(path: &Path) -> Result<Vec<u8>> {
    match std::fs::read(path) {
        Ok(bytes) => Ok(bytes),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(Vec::new()),
        Err(error) => Err(error).with_context(|| format!("Failed to read {}", path.display())),
    }
}

fn relay_command(name: &str) -> Result<tokio::process::Command> {
    texo_proto::validate_remote_name(name).map_err(anyhow::Error::msg)?;
    let mut command = tokio::process::Command::new(std::env::current_exe()?);
    command.args(["relay-connect", name]);
    Ok(command)
}

fn relay_stdio_tunnel(name: &str, local: &Path, log: &Path) -> Result<Tunnel> {
    stdio_tunnel(relay_command(name)?, local, log)
}

fn stdio_tunnel(mut cmd: tokio::process::Command, local: &Path, log: &Path) -> Result<Tunnel> {
    if let Some(parent) = log.parent() {
        std::fs::create_dir_all(parent)?;
    }
    let listener = crate::bind_private_listener(local)?;
    let agent_path = local.with_extension("agt");
    let _ = std::fs::remove_file(&agent_path);
    let agent_listener = crate::bind_private_listener(&agent_path)?;
    let request_path = local.with_extension("rpc");
    let _ = std::fs::remove_file(&request_path);
    let request_listener = crate::bind_private_listener(&request_path)?;
    let access = read_optional(&paths::root().join("relay-client.json"))?;
    let scope = texo_proto::stdio::access_scope(&access);
    // The child must authenticate with exactly the configuration this listener
    // represents. A login change between binding and spawn must fail closed.
    cmd.env("TEXO_RELAY_ACCESS_SCOPE", &scope);
    let log_file = std::fs::File::create(log)?;
    cmd.stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::from(log_file))
        .kill_on_drop(true);
    let mut child = cmd.spawn().context("Failed to start remote byte channel")?;
    let input = child.stdout.take().context("Remote stdout is not connected")?;
    let output = child.stdin.take().context("Remote stdin is not connected")?;
    let bridge = tokio::spawn(crate::ssh_stdio::run_with_requests(
        listener,
        Some(agent_listener),
        Some((request_listener, scope)),
        input,
        output,
    ));
    Ok(Tunnel {
        child,
        bridge: Some(bridge),
    })
}

async fn wait_for_tunnel(tunnel: &mut Tunnel, local: &Path, log: &Path) -> Result<Option<String>> {
    let deadline = tokio::time::Instant::now() + BIND_TIMEOUT;
    loop {
        if let Some(status) = tunnel.child.try_wait()? {
            bail!("Remote channel exited ({status}): {}", tail(log).unwrap_or_default());
        }
        if tunnel.bridge.as_ref().is_some_and(|b| b.is_finished()) {
            let result = tunnel.bridge.take().unwrap().await?;
            result.with_context(|| {
                format!("Remote channel forwarding failed: {}", tail(log).unwrap_or_default())
            })?;
            bail!("Remote channel forwarding ended");
        }
        if let Some(build) = hello(local).await {
            return Ok(build);
        }
        if tokio::time::Instant::now() >= deadline {
            let why = tail(log).unwrap_or_default();
            bail!(
                "No broker response from {} after {} seconds: {}",
                local.display(),
                BIND_TIMEOUT.as_secs(),
                why
            );
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
}

///
async fn hello(socket: &Path) -> Option<Option<String>> {
    hello_with_timeout(socket, Duration::from_secs(5)).await
}

async fn hello_with_timeout(socket: &Path, wait: Duration) -> Option<Option<String>> {
    let stream = UnixStream::connect(socket).await.ok()?;
    let (rd, mut wr) = stream.into_split();
    let mut lines = BufReader::new(rd).lines();
    let line = serde_json::to_string(&Envelope::new(1, Request::Hello)).ok()? + "\n";
    wr.write_all(line.as_bytes()).await.ok()?;
    let reply = tokio::time::timeout(wait, lines.next_line())
        .await
        .ok()?
        .ok()??;
    let envelope: Envelope<Response> = serde_json::from_str(&reply).ok()?;
    Some(match envelope.body {
        Response::Hello { build, .. } => Some(build),
        _ => None,
    })
}

fn tail(log: &Path) -> Option<String> {
    let text = std::fs::read_to_string(log).ok()?;
    Some(
        text.lines()
            .rev()
            .find(|l| !l.trim().is_empty())?
            .trim()
            .to_string(),
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    fn remotes() -> (Arc<Remotes>, PathBuf) {
        use std::sync::atomic::{AtomicU64, Ordering};
        static SEQ: AtomicU64 = AtomicU64::new(0);
        let dir = std::env::temp_dir().join(format!(
            "texo-remotes-test-{}-{}",
            std::process::id(),
            SEQ.fetch_add(1, Ordering::Relaxed)
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let file = dir.join("remotes.json");
        let (events, _) = tokio::sync::broadcast::channel(16);
        (Remotes::load(file.clone(), events), file)
    }

    #[test]
    fn renamed_remote_updates_without_changing_the_connection_key() {
        let (remotes, file) = remotes();
        remotes.lock().specs.push(spec("dev"));
        let labels = file.with_file_name("remote-labels.json");
        std::fs::write(&labels, r#"{"dev":"  书房  "}"#).unwrap();
        let value = serde_json::to_value(remotes.list()).unwrap();
        assert_eq!(value[0]["name"], "dev");
        assert_eq!(value[0]["display_name"], "书房");
        assert!(remotes.get("书房").is_none());
        std::fs::write(&labels, "{}").unwrap();
        assert!(serde_json::to_value(remotes.get("dev")).unwrap()["display_name"].is_null());
        std::fs::remove_dir_all(file.parent().unwrap()).unwrap();
    }

    fn spec(name: &str) -> RemoteSpec {
        RemoteSpec {
            name: name.into(),
            host: format!("relay:{name}"),
            texo_home: None,
            texo_bin: None,
            auto: false,
        }
    }

    #[tokio::test]
    async fn manual_ssh_remote_is_rejected() {
        let (remotes, file) = remotes();
        let mut bad = spec("dev");
        bad.host = "me@192.0.2.9".into();
        let err = remotes.add(bad).await.unwrap_err();
        assert!(format!("{err:#}").contains("Manual SSH remotes have been removed"), "{err:#}");
        assert!(remotes.list().is_empty());
        assert!(!file.exists(), "被拒的远端不该在盘上留下任何东西");
    }

    #[tokio::test]
    async fn the_entry_that_points_at_this_machine_is_marked_and_never_dialled() {
        let (remotes, _) = remotes();
        remotes.set_identity(LocalIdentity {
            relay_name: Some("demo-laptop".into()),
            hostname: Some("Demo-Laptop.local".into()),
        });
        remotes.add(spec("demo-laptop")).await.unwrap();
        let mut by_host = spec("laptop");
        by_host.host = "relay:demo-laptop".into();
        remotes.add(by_host).await.unwrap();
        remotes.add(spec("dev")).await.unwrap();

        let marked: Vec<(String, bool)> = remotes
            .list()
            .into_iter()
            .map(|r| (r.spec.name, r.is_self))
            .collect();
        assert_eq!(
            marked,
            [
                ("demo-laptop".into(), true),
                ("laptop".into(), true),
                ("dev".into(), false)
            ]
        );
        let err = remotes.connect("demo-laptop").await.unwrap_err();
        assert!(format!("{err:#}").contains("is this machine"), "{err:#}");
        assert_eq!(remotes.get("demo-laptop").unwrap().state, RemoteState::Down);
        let json = serde_json::to_value(remotes.get("laptop").unwrap()).unwrap();
        assert_eq!(json["is_self"], true);
        let json = serde_json::to_value(remotes.get("dev").unwrap()).unwrap();
        assert!(json.get("is_self").is_none());
    }

    #[test]
    fn host_matching_ignores_user_case_and_dot_local() {
        let me = LocalIdentity {
            relay_name: None,
            hostname: Some("Demo-Laptop.local".into()),
        };
        let with = |host: &str| RemoteSpec {
            host: host.into(),
            ..spec("x")
        };
        assert!(me.is_self(&with("demo-laptop")));
        assert!(me.is_self(&with("me@DEMO-LAPTOP.local.")));
        assert!(me.is_self(&with("localhost")));
        assert!(!me.is_self(&with("build-host")));
        assert!(!me.is_self(&with("demo-laptop-2.local")));
        let nobody = LocalIdentity::default();
        assert!(!nobody.is_self(&with("demo-laptop")));
    }

    #[tokio::test]
    async fn a_remote_survives_a_restart_of_the_broker() {
        let (remotes, file) = remotes();
        remotes.add(spec("dev")).await.unwrap();
        assert_eq!(remotes.list().len(), 1);

        let (events, _) = tokio::sync::broadcast::channel(16);
        let reloaded = Remotes::load(file, events);
        let list = reloaded.list();
        assert_eq!(list.len(), 1);
        assert_eq!(list[0].spec.host, "relay:dev");
        assert_eq!(
            list[0].state,
            RemoteState::Down,
            "刚起来时谁都还没连上，状态不该从盘上读出来"
        );
    }

    #[tokio::test]
    async fn adding_the_same_name_again_replaces_the_address() {
        let (remotes, _) = remotes();
        remotes.add(spec("dev")).await.unwrap();
        let mut moved = spec("dev");
        moved.host = "relay:core-new".into();
        remotes.add(moved).await.unwrap();

        let list = remotes.list();
        assert_eq!(list.len(), 1);
        assert_eq!(list[0].spec.host, "relay:core-new");
    }

    #[tokio::test]
    async fn a_name_that_would_not_fit_in_a_socket_path_is_refused_before_anything_is_written() {
        let (remotes, file) = remotes();
        let mut bad = spec("Dev Machine");
        bad.host = "relay:x".into();
        assert!(remotes.add(bad).await.is_err());
        assert!(remotes.list().is_empty());
        assert!(!file.exists(), "被拒的远端不该在盘上留下任何东西");
    }

    #[tokio::test]
    async fn removing_something_that_is_not_there_says_so() {
        let (remotes, _) = remotes();
        let err = remotes.remove("nope").unwrap_err();
        assert!(err.to_string().contains("nope"), "{err}");
    }

    #[tokio::test]
    async fn a_broken_remotes_file_does_not_take_the_broker_down_with_it() {
        let dir = std::env::temp_dir().join(format!("texo-remotes-bad-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let file = dir.join("remotes.json");
        std::fs::write(&file, b"{ this is not json").unwrap();

        let (events, _) = tokio::sync::broadcast::channel(16);
        let remotes = Remotes::load(file, events);
        assert!(remotes.list().is_empty());
        let _ = std::fs::remove_dir_all(dir);
    }

    #[tokio::test]
    async fn disconnecting_a_remote_that_never_connected_is_not_an_error() {
        let (remotes, _) = remotes();
        remotes.add(spec("dev")).await.unwrap();
        let status = remotes.disconnect("dev").unwrap();
        assert_eq!(status.state, RemoteState::Down);
    }
}
