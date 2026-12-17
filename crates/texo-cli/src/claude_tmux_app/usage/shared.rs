//! One local file reader per Claude configuration/auth scope, shared across
//! panel processes. Followers only receive changed snapshots over a Unix socket.
use super::*;
use std::sync::Arc;
use tokio::net::{UnixListener, UnixStream};
use tokio::sync::{Notify, watch};
use tokio::task::{JoinHandle, JoinSet};

const REFRESH_MIN: Duration = Duration::from_millis(250);
const RECONNECT: Duration = Duration::from_millis(500);

#[derive(Clone)]
pub(super) struct Spec {
    config: PathBuf,
    metadata: PathBuf,
    root: PathBuf,
    native_allowed: bool,
    socket: PathBuf,
    #[cfg(test)]
    reads: Option<Arc<std::sync::atomic::AtomicUsize>>,
}

impl Spec {
    pub fn current() -> Self {
        let config = crate::claude_costs::config_dir();
        let metadata = metadata_path(&config);
        let root = texo_proto::paths::root();
        // The routing policy is fixed at subscription, like the environment
        // used to launch Claude. No panel periodically reads settings or quota.
        let native_allowed = !auth_overridden(&config, &std::env::current_dir().unwrap_or_default());
        Self::new(config, metadata, root, native_allowed)
    }

    #[cfg(test)]
    pub(super) fn isolated(root: &Path) -> Self {
        let config = root.join("claude");
        std::fs::create_dir_all(&config).unwrap();
        let metadata = config.join(".claude.json");
        Self::new(config, metadata, root.to_owned(), true)
    }

    fn new(config: PathBuf, metadata: PathBuf, root: PathBuf, native_allowed: bool) -> Self {
        let mut hash = Sha256::new();
        hash.update(b"claude-usage-subscription-v2\0");
        for path in [&config, &metadata] {
            hash.update(path.as_os_str().as_encoded_bytes());
            hash.update([0]);
        }
        hash.update([u8::from(native_allowed)]);
        for key in AUTH_SELECTORS {
            if let Some(value) = std::env::var_os(key) {
                hash.update(key);
                hash.update(value.as_encoded_bytes());
                hash.update([0]);
            }
        }
        // Account UUID is deliberately absent: the one reader observes account
        // changes and clears/repartitions its source for all subscribers.
        let key = format!("{:x}", hash.finalize());
        let socket = root.join("run").join(format!("cu-{}.sock", &key[..20]));
        Self {
            config,
            metadata,
            root,
            native_allowed,
            socket,
            #[cfg(test)]
            reads: None,
        }
    }

    async fn load(&self, source: &mut Source) -> Value {
        #[cfg(test)]
        if let Some(reads) = &self.reads {
            reads.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        }
        source
            .load(
                &self.config,
                &self.metadata,
                &self.root,
                self.native_allowed,
            )
            .await
    }
}

struct Task(JoinHandle<()>);
impl Drop for Task {
    fn drop(&mut self) {
        self.0.abort();
    }
}

pub(super) struct Client {
    state: watch::Receiver<Option<Value>>,
    refresh: Arc<Notify>,
    _task: Task,
}

impl Client {
    pub fn start(spec: Spec) -> Self {
        let (state_tx, state) = watch::channel(None);
        let refresh = Arc::new(Notify::new());
        let task = tokio::spawn(subscribe(spec, state_tx, refresh.clone()));
        Self {
            state,
            refresh,
            _task: Task(task),
        }
    }

    pub fn latest(&mut self) -> Option<Value> {
        if !self.state.has_changed().unwrap_or(false) {
            return None;
        }
        self.state.borrow_and_update().clone()
    }
    pub async fn next(&mut self) -> Value {
        loop {
            if self.state.changed().await.is_err() {
                // The subscription normally reconnects internally. A stopped task
                // must not wake a panel in a busy loop.
                return std::future::pending().await;
            }
            if let Some(snapshot) = self.state.borrow_and_update().clone() {
                return snapshot;
            }
        }
    }
    pub fn refresh(&self) {
        self.refresh.notify_one();
    }
}

async fn subscribe(spec: Spec, state: watch::Sender<Option<Value>>, refresh: Arc<Notify>) {
    let mut owner = None;
    loop {
        let result = match connect(&spec, &mut owner).await {
            Ok(stream) => receive(stream, &state, &refresh).await,
            Err(error) => Err(error),
        };
        if let Err(error) = result {
            tracing::debug!(%error, "Claude quota subscription disconnected; waiting for the shared reader");
        }
        let mut stale = state.borrow().clone().unwrap_or_else(empty);
        stale["message"] = json!("Quota sharing service is reconnecting; keeping previous results");
        state.send_if_modified(|value| {
            if value.as_ref() == Some(&stale) {
                return false;
            }
            *value = Some(stale);
            true
        });
        tokio::time::sleep(RECONNECT).await;
    }
}

async fn receive(
    stream: UnixStream,
    state: &watch::Sender<Option<Value>>,
    refresh: &Notify,
) -> Result<()> {
    let (read, mut write) = stream.into_split();
    let mut read = BufReader::new(read);
    let mut pending = Vec::new();
    loop {
        tokio::select! {
            frame = read_frame(&mut read, &mut pending) => {
                let frame = frame?.context("Quota reader exited")?;
                let value: Value = serde_json::from_slice(&frame)?;
                let snapshot = value.get("snapshot").context("Quota subscription message is corrupt")?.clone();
                state.send_if_modified(|last| {
                    if last.as_ref() == Some(&snapshot) { return false; }
                    *last = Some(snapshot); true
                });
            }
            _ = refresh.notified() => write.write_all(b"r").await?,
        }
    }
}

/// Bounded, cancellation-safe NDJSON framing: partial bytes stay in the reader
/// when a refresh request wins select, rather than dropping half a snapshot.
async fn read_frame(
    read: &mut BufReader<tokio::net::unix::OwnedReadHalf>,
    pending: &mut Vec<u8>,
) -> Result<Option<Vec<u8>>> {
    loop {
        let bytes = read.fill_buf().await?;
        if bytes.is_empty() {
            if !pending.is_empty() {
                bail!("Quota subscription message is incomplete");
            }
            return Ok(None);
        }
        let end = bytes.iter().position(|byte| *byte == b'\n').map(|i| i + 1);
        let count = end.unwrap_or(bytes.len());
        if (pending.len() + count) as u64 > MAX_SNAPSHOT_BYTES {
            bail!("Quota subscription message is too large");
        }
        pending.extend_from_slice(&bytes[..count]);
        read.consume(count);
        if end.is_some() {
            return Ok(Some(std::mem::take(pending)));
        }
    }
}

/// The lease removes its socket while still holding the kernel lock. A killed
/// owner leaves a harmless stale socket, removed by the next lock winner.
struct Lease {
    _file: std::fs::File,
    socket: PathBuf,
}
impl Drop for Lease {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.socket);
    }
}

async fn connect(spec: &Spec, owner: &mut Option<Task>) -> Result<UnixStream> {
    if let Ok(stream) = UnixStream::connect(&spec.socket).await {
        return Ok(stream);
    }
    texo_proto::paths::check_socket_path(&spec.socket).map_err(anyhow::Error::msg)?;
    private_dir(spec.socket.parent().context("Quota socket directory")?)?;
    use std::os::unix::fs::OpenOptionsExt;
    let file = std::fs::OpenOptions::new()
        .create(true)
        .truncate(false)
        .write(true)
        .mode(0o600)
        .open(spec.socket.with_extension("lock"))?;
    rustix::fs::flock(&file, rustix::fs::FlockOperation::NonBlockingLockExclusive)?;
    let lease = Lease {
        _file: file,
        socket: spec.socket.clone(),
    };
    let _ = std::fs::remove_file(&spec.socket);
    let listener = UnixListener::bind(&spec.socket)?;
    std::fs::set_permissions(&spec.socket, std::fs::Permissions::from_mode(0o600))?;
    let server_spec = spec.clone();
    *owner = Some(Task(tokio::spawn(async move {
        if let Err(error) = serve(server_spec, listener, lease).await {
            tracing::debug!(%error, "Claude shared quota reader stopped");
        }
    })));
    Ok(UnixStream::connect(&spec.socket).await?)
}

fn encode(snapshot: &Value) -> Result<Arc<Vec<u8>>> {
    let mut bytes =
        serde_json::to_vec(&json!({"reader_pid":std::process::id(),"snapshot":snapshot}))?;
    bytes.push(b'\n');
    Ok(Arc::new(bytes))
}

async fn serve(spec: Spec, listener: UnixListener, _lease: Lease) -> Result<()> {
    let mut source = Source::default();
    let mut value = spec.load(&mut source).await;
    let (updates, _) = watch::channel(encode(&value)?);
    let refresh = Arc::new(Notify::new());
    let mut peers = JoinSet::new();
    let mut last_read = Instant::now();
    let mut due = last_read + FILE_INTERVAL;
    loop {
        tokio::select! {
            accepted = listener.accept() => {
                let (stream, _) = accepted?;
                let updates = updates.subscribe();
                let refresh = refresh.clone();
                peers.spawn(async move { let _ = peer(stream, updates, refresh).await; });
            }
            _ = peers.join_next(), if !peers.is_empty() => {}
            _ = refresh.notified() => { due = due.min((last_read + REFRESH_MIN).max(Instant::now())); }
            _ = tokio::time::sleep_until(due.into()) => {
                let latest = spec.load(&mut source).await;
                last_read = Instant::now();
                due = last_read + FILE_INTERVAL;
                if latest != value {
                    updates.send_replace(encode(&latest)?);
                    value = latest;
                }
            }
        }
    }
}

async fn peer(
    stream: UnixStream,
    mut updates: watch::Receiver<Arc<Vec<u8>>>,
    refresh: Arc<Notify>,
) -> Result<()> {
    let (mut read, mut write) = stream.into_split();
    loop {
        let bytes = updates.borrow_and_update().clone();
        write.write_all(&bytes).await?;
        loop {
            tokio::select! {
                changed = updates.changed() => { changed?; break; }
                command = read.read_u8() => {
                    if command? != b'r' { bail!("Unknown quota subscription command"); }
                    refresh.notify_one();
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering};

    fn fixture(root: &Path) -> Spec {
        let config = root.join("claude");
        std::fs::create_dir_all(&config).unwrap();
        let metadata = config.join(".claude.json");
        let mut spec = Spec::new(config, metadata, root.to_owned(), true);
        spec.reads = Some(Arc::new(AtomicUsize::new(0)));
        spec
    }

    fn native(spec: &Spec, percent: f64) {
        write_json(
            &spec.metadata,
            &json!({"oauthAccount":{"accountUuid":"account-a"},
            "cachedUsageUtilization":{"accountUuid":"account-a","fetchedAtMs":wall_time_ms(),
                "utilization":{"five_hour":{"utilization":percent,"resets_at":null}}}}),
        )
        .unwrap();
    }

    async fn until(client: &mut Client, percent: f64) -> Value {
        tokio::time::timeout(Duration::from_secs(4), async {
            loop {
                if let Some(value) = client.latest() {
                    if value["windows"][0]["utilization"].as_f64() == Some(percent) {
                        return value;
                    }
                }
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
        })
        .await
        .expect("subscriber receives the shared snapshot")
    }

    #[tokio::test]
    async fn many_independent_subscribers_share_one_read_and_coalesce_refreshes() {
        let temp = tempfile::Builder::new()
            .prefix("cu-")
            .tempdir_in("/tmp")
            .unwrap();
        let spec = fixture(temp.path());
        native(&spec, 43.0);
        let mut clients: Vec<_> = (0..32).map(|_| Client::start(spec.clone())).collect();
        for client in &mut clients {
            until(client, 0.43).await;
        }
        assert_eq!(
            spec.reads.as_ref().unwrap().load(Ordering::SeqCst),
            1,
            "opening 32 subscriptions performs only the elected reader's initial file pass"
        );
        native(&spec, 44.0);
        for client in &clients {
            for _ in 0..10 {
                client.refresh();
            }
        }
        for client in &mut clients {
            until(client, 0.44).await;
        }
        assert_eq!(
            spec.reads.as_ref().unwrap().load(Ordering::SeqCst),
            2,
            "320 concurrent refresh clicks share one file pass"
        );
        for client in &mut clients {
            assert!(client.latest().is_none(), "unchanged data is not resent");
        }
    }

    #[tokio::test]
    async fn follower_takes_over_after_the_owning_panel_exits() {
        let temp = tempfile::Builder::new()
            .prefix("cu-")
            .tempdir_in("/tmp")
            .unwrap();
        let spec = fixture(temp.path());
        native(&spec, 43.0);
        let mut leader = Client::start(spec.clone());
        until(&mut leader, 0.43).await;
        let mut follower = Client::start(spec.clone());
        until(&mut follower, 0.43).await;
        assert_eq!(spec.reads.as_ref().unwrap().load(Ordering::SeqCst), 1);
        drop(leader);
        native(&spec, 45.0);
        until(&mut follower, 0.45).await;
        assert_eq!(
            spec.reads.as_ref().unwrap().load(Ordering::SeqCst),
            2,
            "one successor starts and reads the files once"
        );
    }

    #[tokio::test]
    async fn stale_socket_is_replaced_and_configuration_scopes_remain_separate() {
        let temp = tempfile::Builder::new()
            .prefix("cu-")
            .tempdir_in("/tmp")
            .unwrap();
        let spec = fixture(temp.path());
        private_dir(spec.socket.parent().unwrap()).unwrap();
        let stale = std::os::unix::net::UnixListener::bind(&spec.socket).unwrap();
        drop(stale);
        native(&spec, 43.0);
        let mut client = Client::start(spec.clone());
        until(&mut client, 0.43).await;
        let other = fixture(&temp.path().join("other"));
        assert_ne!(spec.socket, other.socket);
        native(&other, 77.0);
        let mut other_client = Client::start(other.clone());
        until(&mut other_client, 0.77).await;
        assert_eq!(spec.reads.as_ref().unwrap().load(Ordering::SeqCst), 1);
        assert_eq!(other.reads.as_ref().unwrap().load(Ordering::SeqCst), 1);
    }

    #[tokio::test]
    async fn a_refresh_during_a_partial_frame_keeps_the_received_bytes() {
        let (client, mut server) = UnixStream::pair().unwrap();
        let (read, _) = client.into_split();
        let mut read = BufReader::new(read);
        let mut pending = Vec::new();
        server.write_all(b"{\"snapshot\":").await.unwrap();
        assert!(
            tokio::time::timeout(
                Duration::from_millis(20),
                read_frame(&mut read, &mut pending)
            )
            .await
            .is_err()
        );
        assert_eq!(pending, b"{\"snapshot\":");
        server.write_all(b"{}}\n").await.unwrap();
        let frame = read_frame(&mut read, &mut pending).await.unwrap().unwrap();
        assert_eq!(
            serde_json::from_slice::<Value>(&frame).unwrap(),
            json!({"snapshot":{}})
        );
    }
}
