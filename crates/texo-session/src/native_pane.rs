//! Detached native PTY owner. The bridge may disappear without closing the PTY.
use anyhow::{Context, Result};
use portable_pty::{CommandBuilder, PtySize};
use std::path::PathBuf;
use std::sync::Arc;
use texo_proto::pane::{Reply, Request};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::{UnixListener, UnixStream};

const LIMIT: u64 = texo_proto::attach::MAX_INPUT_PAYLOAD as u64 + 1024;

#[derive(Default)]
struct SocketCleanup(Vec<(PathBuf, u64, u64)>);

impl SocketCleanup {
    fn track(&mut self, path: &std::path::Path) -> Result<()> {
        use std::os::unix::fs::MetadataExt;
        let metadata = std::fs::symlink_metadata(path)?;
        self.0.push((path.to_path_buf(), metadata.dev(), metadata.ino()));
        Ok(())
    }
}

impl Drop for SocketCleanup {
    fn drop(&mut self) {
        use std::os::unix::fs::MetadataExt;
        for (path, dev, ino) in &self.0 {
            if std::fs::symlink_metadata(path).ok().is_some_and(|m| (m.dev(), m.ino()) == (*dev, *ino)) {
                let _ = std::fs::remove_file(path);
            }
        }
    }
}

pub(crate) async fn run(socket: PathBuf, cwd: PathBuf, line: String) -> Result<()> {
    use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
    let control = socket.with_extension("ctl");
    texo_proto::paths::check_socket_path(&socket).map_err(anyhow::Error::msg)?;
    texo_proto::paths::check_socket_path(&control).map_err(anyhow::Error::msg)?;
    let lock = std::fs::OpenOptions::new()
        .create(true)
        .truncate(false)
        .read(true)
        .write(true)
        .mode(0o600)
        .open(socket.with_extension("lock"))?;
    rustix::fs::flock(&lock, rustix::fs::FlockOperation::NonBlockingLockExclusive)
        .context("The original Claude PTY is already held by another owner")?;
    for path in [&socket, &control] {
        let _ = std::fs::remove_file(path);
    }
    let mut cleanup = SocketCleanup::default();
    let attach = UnixListener::bind(&socket)?;
    cleanup.track(&socket)?;
    let listener = UnixListener::bind(&control)?;
    cleanup.track(&control)?;
    for path in [&socket, &control] {
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600))?;
    }
    let scope = format!(
        "pane:{}:{}:{}",
        std::process::id(),
        texo_proto::now_millis(),
        socket.display()
    );
    // The user shell owns the foreground Agent and exits with it. The inner
    // POSIX command is retained for old saved launch lines (including exec).
    let argv = crate::agent_shell::argv(&["/bin/sh".into(), "-c".into(), line], false);
    let mut command = CommandBuilder::new(&argv[0]);
    command.env(texo_proto::pane::PROCESS_SCOPE_ENV, &scope);
    command.args(&argv[1..]);
    command.cwd(&cwd);
    command.env("TERM", "xterm-256color");
    let host = Arc::new(
        crate::host::Host::spawn(
            command,
            PtySize {
                cols: 160,
                rows: 48,
                pixel_width: 0,
                pixel_height: 0,
            },
            Box::new(|| {
                Box::new(crate::vt::GhosttyScreen::answering(160, 48).expect("native PTY terminal"))
            }),
            None,
            None,
        )?
        .with_native_scope(scope),
    );
    let serve_host = host.clone();
    let mut terminal =
        tokio::spawn(async move { serve_host.serve_with_admission(attach, None).await });
    let mut clients = tokio::task::JoinSet::new();
    let mut terminal_done = false;
    loop {
        tokio::select! {
            accepted = listener.accept() => {
                let (stream, _) = accepted?;
                #[cfg(unix)]
                if let Err(e) = crate::verify_peer_uid(&stream) {
                    tracing::warn!("Rejected native pane control connection: {e:#}");
                    drop(stream);
                    continue;
                }
                let host = host.clone();
                if clients.len()<64 {
                    clients.spawn(async move { tokio::time::timeout(std::time::Duration::from_secs(10),respond(stream, host)).await? });
                }
            }
            Some(result) = clients.join_next(), if !clients.is_empty() => {
                if matches!(result, Ok(Ok(true))) { break; }
            }
            _ = &mut terminal, if !terminal_done => { terminal_done = true; }
            _ = crate::terminated() => { if host.stop_native().await.is_ok() { break; } }
        }
    }
    host.stop_native().await?;
    clients.abort_all();
    terminal.abort();
    drop(cleanup);
    drop(lock);
    Ok(())
}

async fn respond(stream: UnixStream, host: Arc<crate::host::Host>) -> Result<bool> {
    use tokio::io::AsyncReadExt;
    let (read, mut write) = stream.into_split();
    let mut line = String::new();
    BufReader::new(read.take(LIMIT + 1))
        .read_line(&mut line)
        .await?;
    anyhow::ensure!(
        line.len() as u64 <= LIMIT && line.ends_with('\n'),
        "PTY request is too large or incomplete"
    );
    let request: Request = serde_json::from_str(&line)?;
    let mut reply = Reply {
        pid: host.active_pid().unwrap_or(0),
        dead: host.dead(),
        cwd: host
            .child_pid
            .and_then(|p| crate::foreground::cwd(p as i32))
            .unwrap_or_default()
            .to_string_lossy()
            .into_owned(),
        ..Reply::default()
    };
    let stop = matches!(request, Request::Stop);
    let result = match request {
        Request::State => Ok(()),
        Request::Capture { styled, history } => match host.capture(styled, history).await {
            Ok((screen, cursor)) => {
                reply.screen = screen;
                reply.cursor = cursor;
                Ok(())
            }
            Err(e) => Err(e),
        },
        Request::Input { text, expected_pid } => {
            if expected_pid.is_some_and(|pid| pid != reply.pid) {
                Err(anyhow::anyhow!("Claude process identity changed; input was not sent"))
            } else if reply.dead {
                Err(anyhow::anyhow!("Claude process has exited"))
            } else if reply.pid == 0 {
                Err(anyhow::anyhow!("Claude is not ready for input"))
            } else {
                host.input(text.into_bytes());
                Ok(())
            }
        }
        Request::Stop => host.stop_native().await,
    };
    let stopped = stop && result.is_ok();
    reply.error = result.err().map(|e| e.to_string());
    let mut bytes = serde_json::to_vec(&reply)?;
    bytes.push(b'\n');
    let written = write.write_all(&bytes).await;
    if !stop {
        written?;
    }
    Ok(stopped)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test]
    async fn cleanup_preserves_a_replacement_socket_at_the_same_path() {
        let root = tempfile::tempdir_in("/tmp").unwrap();
        let path = root.path().join("replaced.sock");
        let original = UnixListener::bind(&path).unwrap();
        let mut cleanup = SocketCleanup::default();
        cleanup.track(&path).unwrap();
        std::fs::remove_file(&path).unwrap();
        let replacement = UnixListener::bind(&path).unwrap();
        drop(cleanup);
        assert!(path.exists());
        assert!(UnixStream::connect(&path).await.is_ok());
        drop((original, replacement));
    }

    #[tokio::test]
    async fn failed_child_spawn_retires_bound_sockets() {
        let root = tempfile::tempdir_in("/tmp").unwrap();
        let socket = root.path().join("failure.sock");
        let result = tokio::time::timeout(std::time::Duration::from_secs(2),
            run(socket.clone(), root.path().to_path_buf(), "\0".into())).await;
        assert!(result.expect("spawn failure must return promptly").is_err());
        assert!(!socket.exists(), "failed spawn left an attach socket");
        assert!(!socket.with_extension("ctl").exists(), "failed spawn left a control socket");
    }

    async fn ask(socket: &std::path::Path, request: Request) -> Reply {
        let mut stream = UnixStream::connect(socket.with_extension("ctl"))
            .await
            .unwrap();
        let mut bytes = serde_json::to_vec(&request).unwrap();
        bytes.push(b'\n');
        stream.write_all(&bytes).await.unwrap();
        let mut line = String::new();
        BufReader::new(stream).read_line(&mut line).await.unwrap();
        serde_json::from_str(&line).unwrap()
    }

    #[tokio::test]
    async fn native_identity_is_the_agent_not_its_hidden_shell() {
        let root = tempfile::tempdir_in("/tmp").unwrap();
        let socket = root.path().join("identity.sock");
        let record = root.path().join("identity");
        let line = format!("exec /bin/sh -c {}", texo_proto::sh_quote(&format!(
            "printf '%s %s' \"$$\" \"$PPID\" > {}; read -r reply; exit 17", texo_proto::sh_quote(&record.to_string_lossy()))));
        let owner = tokio::spawn(run(socket.clone(), root.path().to_path_buf(), line));
        let mut identity = None;
        for _ in 0..200 {
            if let Ok(raw) = tokio::fs::read_to_string(&record).await {
                let values: Vec<u32> = raw.split_whitespace().map(|s| s.parse().unwrap()).collect();
                if values.len() == 2 { identity = Some((values[0], values[1])); break; }
            }
            assert!(!owner.is_finished());
            tokio::time::sleep(std::time::Duration::from_millis(10)).await;
        }
        let (agent, shell) = identity.expect("Agent must start automatically");
        assert_ne!(agent, shell);
        let state = ask(&socket, Request::State).await;
        assert_eq!(state.pid, agent, "resume discovery and input target the Agent, not its shell");
        let capture = ask(&socket, Request::Capture { styled: false, history: false }).await;
        assert!(capture.screen.trim().is_empty(), "launcher must not expose a prompt or command: {}", capture.screen);
        let reply = ask(&socket, Request::Input { text: "quit\n".into(), expected_pid: Some(agent) }).await;
        assert!(reply.error.is_none());
        for _ in 0..200 {
            if ask(&socket, Request::State).await.dead { break; }
            tokio::time::sleep(std::time::Duration::from_millis(10)).await;
        }
        let exited = ask(&socket, Request::State).await;
        assert!(exited.dead, "Agent exit must also retire the hidden shell");
        assert_eq!(exited.pid, 0);
        assert!(ask(&socket, Request::Input { text: "ignored\n".into(), expected_pid: None }).await.error.is_some());
        assert!(texo_processes::process_identity(shell).is_none(), "no idle shell remains after Agent exit");
        ask(&socket, Request::Stop).await;
        tokio::time::timeout(std::time::Duration::from_secs(5), owner).await.unwrap().unwrap().unwrap();
    }

    #[tokio::test]
    async fn native_owner_keeps_one_child_across_disconnects_and_rejects_stale_input() {
        let root = tempfile::Builder::new()
            .prefix("np-")
            .tempdir_in("/tmp")
            .unwrap();
        let socket = root.path().join("p.sock");
        let cwd = root.path().to_path_buf();
        let owner=tokio::spawn(run(socket.clone(), cwd, r"stty raw -echo; printf '\033[2J\033[H\033[2mready\033[0m'; dd bs=1 count=3 2>/dev/null; sleep 20".into()));
        for _ in 0..200 {
            if owner.is_finished() {
                panic!("native owner exited during startup: {:?}", owner.await);
            }
            if UnixStream::connect(socket.with_extension("ctl")).await.is_ok()
                && ask(&socket, Request::State).await.pid > 0
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(10)).await;
        }
        let first = ask(&socket, Request::State).await;
        assert!(!first.dead && first.pid > 0);
        let mut ready = false;
        for _ in 0..200 {
            let capture = ask(
                &socket,
                Request::Capture {
                    styled: true,
                    history: false,
                },
            )
            .await;
            if capture.screen.contains("ready") {
                assert!(capture.screen.contains("\x1b["));
                ready = true;
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(10)).await;
        }
        assert!(ready);
        // A terminal viewer disconnecting must not terminate or replace Claude.
        let viewer = UnixStream::connect(&socket).await.unwrap();
        drop(viewer);
        assert_eq!(ask(&socket, Request::State).await.pid, first.pid);
        let rejected = ask(
            &socket,
            Request::Input {
                text: "BAD".into(),
                expected_pid: Some(first.pid + 1),
            },
        )
        .await;
        assert!(
            rejected
                .error
                .as_deref()
                .is_some_and(|e| e.contains("identity changed"))
        );
        let good = ask(
            &socket,
            Request::Input {
                text: "OK!".into(),
                expected_pid: Some(first.pid),
            },
        )
        .await;
        assert!(good.error.is_none());
        let mut received = false;
        for _ in 0..200 {
            let capture = ask(
                &socket,
                Request::Capture {
                    styled: false,
                    history: false,
                },
            )
            .await;
            assert!(!capture.screen.contains("BAD"));
            if capture.screen.contains("OK!") {
                received = true;
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(10)).await;
        }
        assert!(received, "accepted input must reach the original PTY");
        ask(&socket, Request::Stop).await;
        tokio::time::timeout(std::time::Duration::from_secs(5), owner)
            .await
            .unwrap()
            .unwrap()
            .unwrap();
        assert!(!socket.with_extension("ctl").exists());
    }
}
