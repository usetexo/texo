//!
//!

mod agent_control;
#[cfg(texo_internal)]
mod lease_client;
#[cfg(texo_internal)]
mod control_plane;
mod agent_history;
mod agent_files;
mod agent_file_watch;
mod dirs;
mod file_read;
mod git;
mod git_session;
mod git_watch;
mod hosts;
mod layout_engine;
mod login_env;
mod process_scope;
mod remotes;
mod settings_engine;
mod ssh_stdio;
mod server;
mod state;
mod sync_engine;
mod title_gate;
mod team_store;
mod transcript;

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use anyhow::{Context, Result};
use texo_proto::paths;
use tokio::net::UnixListener;

use crate::server::Broker;
use crate::state::{Workspace, socket_is_live};

static UNIFIED_SELF: AtomicBool = AtomicBool::new(false);

/// Mark that this engine is running inside the unified `texo` binary so
/// child session hosts launch via `<current_exe> __session-host` (Plan A).
pub fn set_unified_self(enabled: bool) {
    UNIFIED_SELF.store(enabled, Ordering::Relaxed);
}

pub(crate) fn is_unified_self() -> bool {
    UNIFIED_SELF.load(Ordering::Relaxed)
}

pub fn run_broker() -> Result<()> {
    texo_storage::root_migration::prepare_environment()?;
    tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()?
        .block_on(run_broker_async())
}

async fn run_broker_async() -> Result<()> {
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_env("TEXO_LOG").unwrap_or_else(|_| "info".into()),
        )
        .with_writer(std::io::stderr)
        .init();

    let socket = paths::broker_socket();
    paths::check_socket_path(&socket).map_err(anyhow::Error::msg)?;
    if let Some(dir) = socket.parent().filter(|p| !p.as_os_str().is_empty()) {
        ensure_private_dir(dir)?;
    }

    let _lock = match acquire_singleton_lock(&socket) {
        Some(lock) => lock,
        None => {
            tracing::info!("Another broker is already running; exiting");
            return Ok(());
        }
    };

    if socket_is_live(&socket) {
        tracing::info!("Another broker is already running (socket active without lock); exiting");
        return Ok(());
    }
    let _ = std::fs::remove_file(&socket);

    login_env::warm();

    let state_path = paths::state_file();
    let mut workspace = Workspace::load(&state_path)?;

    let dead = workspace.reconcile(socket_is_live);
    if !dead.is_empty() {
        tracing::info!("Marked {} sessions as exited because their hosts are gone", dead.len());
    }

    let broker = Arc::new(
        Broker::new(workspace, state_path)
            .with_agent_archiver(Box::new(hosts::sync_agent_archive)),
    );
    let mut replayed = broker.replay_pending_hooks().await?;

    let listener = bind_private_listener(&socket)?;
    replayed += broker.replay_pending_hooks().await?;
    broker.persist_now().await?;
    tracing::info!(
        socket = %socket.display(),
        sessions = broker.session_count(),
        replayed_hooks = replayed,
        build = texo_proto::BUILD_SHA,
        unified = is_unified_self(),
        "Broker started"
    );

    broker.remotes().start_auto();
    broker.sync_engine().spawn_background();
    let cleanup = tokio::spawn({
        let broker = broker.clone();
        async move { broker.cleanup_loop(std::time::Duration::from_secs(6 * 60 * 60)).await }
    });

    tokio::select! {
        result = broker.clone().serve(listener) => result?,
        signal = terminated() => tracing::info!(%signal, "Received termination signal; shutting down"),
        () = broker.shutdown_requested() => tracing::info!("Shutting down as requested"),
    }

    cleanup.abort();
    broker.remotes().shutdown();
    let _ = std::fs::remove_file(&socket);
    Ok(())
}

fn acquire_singleton_lock(socket: &std::path::Path) -> Option<std::fs::File> {
    use rustix::fs::{FlockOperation, flock};

    let path = socket.with_extension("lock");
    let mut options = std::fs::File::options();
    options.create(true).write(true).truncate(false);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    let file = options
        .open(&path)
        .inspect_err(|e| tracing::warn!("Failed to open lock file {}: {e}", path.display()))
        .ok()?;

    match flock(&file, FlockOperation::NonBlockingLockExclusive) {
        Ok(()) => Some(file),
        Err(_) => None,
    }
}

async fn terminated() -> &'static str {
    use tokio::signal::unix::{SignalKind, signal};

    let (Ok(mut term), Ok(mut int)) = (
        signal(SignalKind::terminate()),
        signal(SignalKind::interrupt()),
    ) else {
        return std::future::pending().await;
    };
    tokio::select! {
        _ = term.recv() => "SIGTERM",
        _ = int.recv() => "SIGINT",
    }
}

pub(crate) fn ensure_private_dir(dir: &std::path::Path) -> Result<()> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::{DirBuilderExt, PermissionsExt};
        let mut builder = std::fs::DirBuilder::new();
        builder.recursive(true).mode(0o700);
        builder
            .create(dir)
            .with_context(|| format!("Failed to create directory {}", dir.display()))?;
        std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700))
            .with_context(|| format!("Failed to set permissions on directory {}", dir.display()))?;
    }
    #[cfg(not(unix))]
    {
        std::fs::create_dir_all(dir)
            .with_context(|| format!("Failed to create directory {}", dir.display()))?;
    }
    Ok(())
}

pub(crate) fn bind_private_listener(socket: &std::path::Path) -> Result<UnixListener> {
    if let Some(dir) = socket.parent().filter(|p| !p.as_os_str().is_empty()) {
        ensure_private_dir(dir)?;
    }
    let listener = UnixListener::bind(socket)
        .with_context(|| format!("Failed to listen on {}", socket.display()))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        if let Err(err) = std::fs::set_permissions(socket, std::fs::Permissions::from_mode(0o600)) {
            let _ = std::fs::remove_file(socket);
            return Err(err).with_context(|| {
                format!("Failed to set permissions on socket {}", socket.display())
            });
        }
    }
    Ok(listener)
}

#[cfg(unix)]
pub(crate) fn verify_peer_uid(stream: &tokio::net::UnixStream) -> Result<()> {
    let expected = rustix::process::getuid().as_raw();
    let actual = stream
        .peer_cred()
        .context("Failed to read peer credentials")?
        .uid();
    check_peer_uid(actual, expected)
}

#[cfg(unix)]
fn check_peer_uid(actual: u32, expected: u32) -> Result<()> {
    anyhow::ensure!(
        actual == expected,
        "Refusing Unix socket connection from peer UID {actual} (expected {expected})"
    );
    Ok(())
}

#[cfg(all(test, unix))]
mod socket_security_tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
    use tokio::net::UnixStream;

    #[tokio::test]
    async fn broker_socket_and_run_dir_have_private_permissions_and_accept_same_uid() {
        let root = tempfile::tempdir_in("/tmp").unwrap();
        let run_dir = root.path().join("run");
        std::fs::create_dir_all(&run_dir).unwrap();
        std::fs::set_permissions(&run_dir, std::fs::Permissions::from_mode(0o755)).unwrap();

        let socket = run_dir.join("broker.sock");
        let listener = bind_private_listener(&socket).unwrap();

        let dir_mode = std::fs::metadata(&run_dir).unwrap().permissions().mode() & 0o777;
        let sock_mode = std::fs::metadata(&socket).unwrap().permissions().mode() & 0o777;
        assert_eq!(dir_mode, 0o700, "run directory must be chmod 0o700");
        assert_eq!(sock_mode, 0o600, "broker socket must be chmod 0o600");

        let broker = Arc::new(Broker::new(Workspace::default(), root.path().join("state.json")));
        let serve = tokio::spawn(broker.clone().serve(listener));

        let mut client = UnixStream::connect(&socket).await.unwrap();
        client.write_all(b"{\"seq\":1,\"req\":\"hello\"}\n").await.unwrap();
        let mut line = String::new();
        BufReader::new(&mut client).read_line(&mut line).await.unwrap();
        assert!(line.contains("\"res\":\"hello\""), "same-UID client should succeed: {line}");

        serve.abort();
        let _ = serve.await;
    }

    #[tokio::test]
    async fn peer_uid_verification_accepts_current_uid_and_rejects_mismatch() {
        let root = tempfile::tempdir_in("/tmp").unwrap();
        let socket = root.path().join("run").join("peer.sock");
        let listener = bind_private_listener(&socket).unwrap();

        let accept = tokio::spawn(async move {
            let (stream, _) = listener.accept().await.unwrap();
            verify_peer_uid(&stream)
        });
        let _client = UnixStream::connect(&socket).await.unwrap();
        accept.await.unwrap().unwrap();

        let current = rustix::process::getuid().as_raw();
        assert!(check_peer_uid(current, current).is_ok());
        assert!(check_peer_uid(current.wrapping_add(1), current).is_err());
    }
}
