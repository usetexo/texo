//! Claude terminal control over Texo's native PTY owner, with no external multiplexer.
use super::*;
use texo_proto::pane::{Reply, Request};

pub(super) async fn socket_live(path: &Path) -> Result<bool> {
    match tokio::time::timeout(Duration::from_secs(5),tokio::net::UnixStream::connect(path)).await {
        Ok(Ok(_))=>Ok(true),
        Ok(Err(error)) if matches!(error.kind(),std::io::ErrorKind::NotFound | std::io::ErrorKind::ConnectionRefused)=>Ok(false),
        Ok(Err(error))=>Err(error).context("Legacy terminal connection state is unconfirmed"),
        Err(error)=>Err(error).context("Legacy terminal connection state is unconfirmed"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn pane(root: &Path) -> Pane {
        Pane {
            socket: root.join("pane-recovery.sock"),
            legacy: Default::default(),
            bin: root.join("missing-helper"),
            config: root.join("unused.conf"),
        }
    }

    fn leave_stale_socket(path: &Path) {
        // Bind without listening so even a concurrently forked child holding
        // the descriptor cannot accept connections to this fixture.
        let socket = tokio::net::UnixSocket::new_stream().unwrap();
        socket.bind(path).unwrap();
    }

    #[tokio::test]
    async fn stale_native_socket_does_not_block_stop() {
        let root = tempfile::tempdir().unwrap();
        let pane = pane(root.path());
        for path in [&pane.socket, &pane.socket.with_extension("ctl")] {
            leave_stale_socket(path);
        }
        tokio::time::timeout(Duration::from_secs(1), pane.kill())
            .await.expect("a refused socket must not wait for a nonexistent owner").unwrap();
        assert!(!pane.socket.exists());
        assert!(!pane.socket.with_extension("ctl").exists());
    }

    #[tokio::test]
    async fn disappeared_legacy_socket_releases_cached_transport() {
        let root = tempfile::tempdir().unwrap();
        let pane = pane(root.path());
        let socket = pane.legacy_socket().unwrap();
        leave_stale_socket(&socket);
        *pane.legacy.lock().unwrap() = Some(Legacy {
            socket, bin: root.path().join("missing-tmux"), config: root.path().join("unused.conf"),
        });
        assert!(!pane.discover_legacy().await.unwrap());
        assert!(pane.legacy.lock().unwrap().is_none(), "dead legacy transport must not shadow a subsequent native owner");
    }

    #[tokio::test]
    async fn held_owner_lock_preserves_a_refused_socket_until_owner_releases_it() {
        let root = tempfile::tempdir().unwrap();
        let pane = pane(root.path());
        let control = pane.socket.with_extension("ctl");
        leave_stale_socket(&control);
        let lock = std::fs::File::create(pane.socket.with_extension("lock")).unwrap();
        rustix::fs::flock(&lock, rustix::fs::FlockOperation::NonBlockingLockExclusive).unwrap();
        assert!(tokio::time::timeout(Duration::from_millis(100), pane.kill()).await.is_err());
        assert!(control.exists(), "a starting/stopping owner's socket must remain protected");
        drop(lock);
        pane.kill().await.unwrap();
        assert!(!control.exists());
    }

    #[tokio::test]
    async fn confirmed_native_owner_supersedes_a_cached_legacy_transport() {
        let root = tempfile::tempdir().unwrap();
        let pane = pane(root.path());
        *pane.legacy.lock().unwrap() = Some(Legacy {
            socket: pane.legacy_socket().unwrap(), bin: root.path().join("missing-tmux"), config: root.path().join("unused.conf"),
        });
        let listener = tokio::net::UnixListener::bind(pane.socket.with_extension("ctl")).unwrap();
        let server = tokio::spawn(async move {
            let (stream, _) = listener.accept().await.unwrap();
            let (reader, mut writer) = stream.into_split();
            let mut line = String::new();
            BufReader::new(reader).read_line(&mut line).await.unwrap();
            assert!(matches!(serde_json::from_str::<Request>(&line).unwrap(), Request::State));
            let mut bytes = serde_json::to_vec(&Reply { pid: 123, ..Reply::default() }).unwrap();
            bytes.push(b'\n');
            writer.write_all(&bytes).await.unwrap();
        });
        assert!(pane.alive().await);
        assert!(pane.legacy.lock().unwrap().is_none());
        server.await.unwrap();
    }
}

/// Optional handoff for a process started by an older release. Never starts tmux
/// or Claude; new sessions always use the native owner. Helpers stay in the
/// private compatibility cache so rollback bundle rotation cannot break old panes.
#[derive(Clone)]
pub(super) struct Legacy {
    pub(super) bin: PathBuf,
    pub(super) socket: PathBuf,
    pub(super) config: PathBuf,
}

impl Legacy {
    pub(super) async fn call(&self, args: &[&str]) -> Result<String> {
        let out = tokio::time::timeout(
            Duration::from_secs(5),
            Command::new(&self.bin)
                .arg("-S")
                .arg(&self.socket)
                .arg("-f")
                .arg(&self.config)
                .args(args)
                .env("TERMINFO_DIRS", "/usr/share/terminfo:")
                .stdin(Stdio::null())
                .kill_on_drop(true)
                .output(),
        )
        .await
        .context("Legacy interactive process timed out; the operation outcome is unconfirmed")??;
        anyhow::ensure!(
            out.status.success(),
            "Legacy interactive process operation is unconfirmed: {}",
            String::from_utf8_lossy(&out.stderr)
        );
        Ok(String::from_utf8_lossy(&out.stdout).into_owned())
    }
    async fn paste(&self, value: &str) -> Result<()> {
        let mut child = Command::new(&self.bin)
            .arg("-S")
            .arg(&self.socket)
            .arg("-f")
            .arg(&self.config)
            .args(["load-buffer", "-b", "texo-prompt", "-"])
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            .spawn()?;
        child
            .stdin
            .take()
            .context("legacy paste stdin")?
            .write_all(value.as_bytes())
            .await?;
        anyhow::ensure!(child.wait().await?.success(), "Legacy interactive process did not receive input");
        self.call(&[
            "paste-buffer",
            "-p",
            "-r",
            "-d",
            "-b",
            "texo-prompt",
            "-t",
            "claude",
        ])
        .await?;
        Ok(())
    }
}

#[derive(Clone)]
pub(super) struct Pane {
    pub socket: PathBuf,
    pub legacy: std::sync::Arc<std::sync::Mutex<Option<Legacy>>>,
    // Old upper-layer fixtures remain useful for delivery/approval regressions.
    // Only tests can execute their fake terminal command scripts.
    #[cfg(test)]
    pub bin: PathBuf,
    #[cfg(test)]
    pub config: PathBuf,
}

impl Pane {
    fn legacy_socket(&self) -> Option<PathBuf> {
        let name = self.socket.file_name()?.to_str()?.strip_prefix("pane-")?;
        Some(self.socket.with_file_name(format!("panel-{name}")))
    }

    pub async fn ensure_no_legacy(&self) -> Result<()> {
        if let Some(socket) = self.legacy_socket() {
            if socket_live(&socket).await? {
                bail!("Original interactive owner is still running and legacy compatibility access is unavailable; the session was not changed or process restarted");
            }
        }
        Ok(())
    }

    async fn discover_legacy(&self) -> Result<bool> {
        let Some(socket) = self.legacy_socket() else {
            return Ok(false);
        };
        if !socket_live(&socket).await? {
            self.legacy.lock().unwrap().take();
            return Ok(false);
        }
        if self.legacy.lock().unwrap().is_some() {
            return Ok(true);
        }
        let bins = Self::legacy_bins()?;
        for bin in bins.into_iter().filter(|p| p.is_file()) {
            let mut legacy = Legacy {
                bin,
                socket: socket.clone(),
                config: socket.with_extension("conf"),
            };
            if matches!(
                tokio::time::timeout(
                    Duration::from_secs(3),
                    legacy.call(&["has-session", "-t", "claude"])
                )
                .await,
                Ok(Ok(_))
            ) {
                legacy.bin = Self::pin_legacy(&legacy.bin)?;
                *self.legacy.lock().unwrap() = Some(legacy);
                return Ok(true);
            }
        }
        Ok(false)
    }

    pub(super) fn legacy_bins() -> Result<Vec<PathBuf>> {
        let mut bins = vec![std::env::current_exe()?.with_file_name("tmux")];
        let root = texo_proto::paths::root();
        for directory in [root.join("legacy-pty"), root.join("backups")] {
            if let Ok(entries) = std::fs::read_dir(directory) {
                let mut paths = entries
                    .flatten()
                    .map(|e| e.path().join("Contents/MacOS/tmux"))
                    .collect::<Vec<_>>();
                paths.sort();
                paths.reverse();
                bins.extend(paths);
            }
        }
        // Linux upgrades never bundled tmux; an existing system installation may
        // finish an old pane, but is never used to create a new one.
        if let Some(path) = std::env::var_os("PATH") {
            bins.extend(std::env::split_paths(&path).map(|p| p.join("tmux")));
        }
        Ok(bins)
    }

    pub(super) fn pin_legacy(source: &Path) -> Result<PathBuf> {
        use sha2::{Digest, Sha256};
        let root = texo_proto::paths::root().join("legacy-pty");
        private_dir(&root)?;
        let mut dylibs = Vec::new();
        if let Some(contents) = source.parent().and_then(Path::parent) {
            if let Ok(entries) = std::fs::read_dir(contents.join("Frameworks")) {
                dylibs = entries
                    .flatten()
                    .map(|e| e.path())
                    .filter(|p| p.is_file() && p.extension().is_some_and(|e| e == "dylib"))
                    .collect();
                dylibs.sort();
            }
        }
        let mut hash = Sha256::new();
        hash.update(std::fs::read(source)?);
        for dylib in &dylibs {
            hash.update(dylib.file_name().unwrap().as_encoded_bytes());
            hash.update(std::fs::read(dylib)?);
        }
        let digest = format!("{:x}", hash.finalize());
        let destination = root.join(digest);
        let bin = destination.join("Contents/MacOS/tmux");
        if bin.is_file() {
            return Ok(bin);
        }
        let temporary = tempfile::tempdir_in(&root)?;
        private_dir(&temporary.path().join("Contents/MacOS"))?;
        std::fs::copy(source, temporary.path().join("Contents/MacOS/tmux"))?;
        for path in &dylibs {
            let frameworks = temporary.path().join("Contents/Frameworks");
            private_dir(&frameworks)?;
            std::fs::copy(path, frameworks.join(path.file_name().unwrap()))?;
        }
        if let Err(error) = std::fs::rename(temporary.path(), &destination) {
            if !bin.is_file() {
                return Err(error.into());
            }
        }
        Ok(bin)
    }

    pub async fn attach(&self) -> Result<()> {
        let legacy = self.legacy.lock().unwrap().clone();
        if let Some(legacy) = legacy {
            use std::os::unix::process::CommandExt;
            return Err(std::process::Command::new(legacy.bin)
                .arg("-S")
                .arg(legacy.socket)
                .arg("-f")
                .arg(legacy.config)
                .args(["attach-session", "-t", "claude"])
                .env("TERMINFO_DIRS", "/usr/share/terminfo:")
                .exec()
                .into());
        }
        crate::attach::run_socket(&self.socket).await
    }
    pub fn for_session(id: &str) -> Result<Self> {
        let socket = texo_proto::paths::root()
            .join("run")
            .join(format!("pane-{id}.sock"));
        texo_proto::paths::check_socket_path(&socket.with_extension("ctl"))
            .map_err(anyhow::Error::msg)?;
        private_dir(socket.parent().context("PTY socket parent")?)?;
        Ok(Self {
            socket,
            legacy: Default::default(),
            #[cfg(test)]
            bin: PathBuf::from("/nonexistent-native-pane-fixture"),
            #[cfg(test)]
            config: PathBuf::from("/nonexistent-native-pane-config"),
        })
    }

    async fn request(&self, request: Request) -> Result<Reply> {
        use tokio::net::UnixStream;
        let result = tokio::time::timeout(Duration::from_secs(5), async {
            let mut stream = UnixStream::connect(self.socket.with_extension("ctl")).await?;
            let mut bytes = serde_json::to_vec(&request)?;
            bytes.push(b'\n');
            stream.write_all(&bytes).await?;
            let mut line = String::new();
            BufReader::new(stream.take(4 * 1024 * 1024 + 1))
                .read_line(&mut line)
                .await?;
            anyhow::ensure!(
                line.len() <= 4 * 1024 * 1024 && line.ends_with('\n'),
                "PTY response is too large or incomplete"
            );
            let reply: Reply = serde_json::from_str(&line)?;
            if let Some(error) = &reply.error {
                bail!("{error}");
            }
            Ok::<_, anyhow::Error>(reply)
        })
        .await
        .context("Claude PTY timed out; the operation outcome is unconfirmed")?;
        result
    }

    pub async fn start(&self, cwd: &Path, line: &str) -> Result<()> {
        #[cfg(test)]
        if self.bin.is_file() {
            self.call(&[
                "new-session",
                "-d",
                "-s",
                "claude",
                "-x",
                "160",
                "-y",
                "48",
                "-c",
                &cwd.to_string_lossy(),
                line,
            ])
            .await?;
            return Ok(());
        }
        if self.request(Request::State).await.is_ok() {
            self.legacy.lock().unwrap().take();
            return Ok(());
        }
        self.ensure_no_legacy().await?;
        self.legacy.lock().unwrap().take();
        let executable = std::env::current_exe()?;
        let mut command = Command::new(if crate::is_unified_self() {
            executable.clone()
        } else {
            executable.with_file_name("texo-session")
        });
        if crate::is_unified_self() {
            command.arg("__session-host");
        }
        command
            .arg("--native-pane")
            .arg(&self.socket)
            .arg(cwd)
            .arg(line)
            .env_remove("TEXO_HOST_ADMISSION")
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null());
        // SAFETY: setsid is async-signal-safe and touches no Rust process state.
        unsafe {
            command.pre_exec(|| {
                if libc::setsid() < 0 {
                    return Err(std::io::Error::last_os_error());
                }
                Ok(())
            });
        }
        let mut child = command.spawn().context("Failed to start the native Claude PTY owner")?;
        let until = Instant::now() + Duration::from_secs(5);
        loop {
            if self.request(Request::State).await.is_ok() {
                tokio::spawn(async move {
                    let _ = child.wait().await;
                });
                return Ok(());
            }
            if let Some(status) = child.try_wait()? {
                bail!("Claude PTY owner startup failed: {status}");
            }
            if Instant::now() >= until {
                bail!("Claude PTY startup outcome is unconfirmed; reconnect to the original session to check");
            }
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
    }

    // This adapter keeps the bridge's existing input guards intact while the
    // transport is replaced. Every operation below uses the typed native API.
    pub async fn call(&self, args: &[&str]) -> Result<String> {
        #[cfg(test)]
        if self.bin.is_file() {
            let out = Command::new(&self.bin)
                .arg("-S")
                .arg(&self.socket)
                .arg("-f")
                .arg(&self.config)
                .args(args)
                .stdin(Stdio::null())
                .output()
                .await?;
            anyhow::ensure!(out.status.success(), "fixture terminal operation failed");
            return Ok(String::from_utf8_lossy(&out.stdout).into_owned());
        }
        let legacy = self.legacy.lock().unwrap().clone();
        if let Some(legacy) = legacy {
            return legacy.call(args).await;
        }
        match args.first().copied() {
            Some("has-session") => {
                self.request(Request::State).await?;
                Ok(String::new())
            }
            Some("display-message") => {
                let state = self.request(Request::State).await?;
                let dead = if state.dead { 1 } else { 0 };
                let format = args.last().copied().unwrap_or_default();
                Ok(if format.contains("pane_id") {
                    format!("%{}\t{}\t{}\t{dead}\n", state.pid, state.pid, state.cwd)
                } else if format.contains("pane_pid") {
                    format!("{dead} {}\n", state.pid)
                } else {
                    format!("{dead}\n")
                })
            }
            Some("capture-pane") => {
                let styled = args.contains(&"-e");
                let state = self
                    .request(Request::Capture {
                        styled,
                        history: args.contains(&"-S"),
                    })
                    .await?;
                if args.contains(&";") {
                    Ok(format!(
                        "{}\n{},{}\n",
                        state.screen, state.cursor.0, state.cursor.1
                    ))
                } else {
                    Ok(state.screen)
                }
            }
            Some("send-keys") => {
                let key = args.last().context("missing terminal key")?;
                let bytes = match *key {
                    "Enter" => b"\r".as_slice(),
                    "Escape" => b"\x1b",
                    "Right" => b"\x1b[C",
                    "Left" => b"\x1b[D",
                    "Up" => b"\x1b[A",
                    "Down" => b"\x1b[B",
                    "C-c" => b"\x03",
                    "C-u" => b"\x15",
                    "s" => b"s",
                    _ => bail!("unsupported terminal key {key}"),
                };
                let target = args
                    .iter()
                    .position(|arg| *arg == "-t")
                    .and_then(|i| args.get(i + 1));
                let expected_pid = target
                    .and_then(|t| t.strip_prefix('%'))
                    .map(str::parse)
                    .transpose()?;
                self.request(Request::Input {
                    text: std::str::from_utf8(bytes)?.into(),
                    expected_pid,
                })
                .await?;
                Ok(String::new())
            }
            Some("kill-session") => {
                self.request(Request::Stop).await?;
                Ok(String::new())
            }
            _ => bail!("unsupported native terminal operation"),
        }
    }

    pub async fn alive(&self) -> bool {
        #[cfg(test)]
        if self.bin.is_file() {
            return self.call(&["has-session", "-t", "claude"]).await.is_ok();
        }
        if self.request(Request::State).await.is_ok() {
            self.legacy.lock().unwrap().take();
            return true;
        }
        self.discover_legacy().await.unwrap_or(false)
    }
    pub async fn screen(&self) -> String {
        self.call(&["capture-pane", "-p", "-t", "claude"])
            .await
            .unwrap_or_default()
    }
    pub async fn exit_screen(&self) -> String {
        self.call(&["capture-pane", "-p", "-t", "claude", "-S", "-35"])
            .await
            .unwrap_or_default()
    }
    pub async fn paste(&self, value: &str) -> Result<()> {
        self.paste_text(value).await?;
        tokio::time::sleep(Duration::from_millis(120)).await;
        self.submit().await
    }
    pub async fn submit(&self) -> Result<()> {
        self.call(&["send-keys", "-t", "claude", "Enter"]).await?;
        Ok(())
    }
    pub async fn nudge_cursor_right(&self) -> Result<()> {
        self.call(&["send-keys", "-t", "claude", "Right"]).await?;
        Ok(())
    }
    pub async fn paste_text(&self, value: &str) -> Result<()> {
        let legacy = self.legacy.lock().unwrap().clone();
        if let Some(legacy) = legacy {
            return legacy.paste(value).await;
        }
        #[cfg(test)]
        if self.bin.is_file() {
            let mut child = Command::new(&self.bin)
                .arg("-S")
                .arg(&self.socket)
                .arg("-f")
                .arg(&self.config)
                .args(["load-buffer", "-b", "texo-prompt", "-"])
                .stdin(Stdio::piped())
                .stdout(Stdio::null())
                .spawn()?;
            child
                .stdin
                .take()
                .context("fixture stdin")?
                .write_all(value.as_bytes())
                .await?;
            anyhow::ensure!(child.wait().await?.success(), "fixture paste failed");
            self.call(&[
                "paste-buffer",
                "-p",
                "-r",
                "-d",
                "-b",
                "texo-prompt",
                "-t",
                "claude",
            ])
            .await?;
            return Ok(());
        }
        // Remove paste delimiters from user text: they must never break out of
        // the one bracketed-paste event and become live keystrokes.
        anyhow::ensure!(!value.contains('\x1b'), "Message contains terminal control characters and was not sent");
        let mut bytes = b"\x1b[200~".to_vec();
        bytes.extend_from_slice(value.as_bytes());
        bytes.extend_from_slice(b"\x1b[201~");
        self.request(Request::Input {
            text: String::from_utf8(bytes)?,
            expected_pid: None,
        })
        .await?;
        Ok(())
    }
    pub async fn kill(&self) -> Result<()> {
        if self.alive().await {
            self.call(&["kill-session", "-t", "claude"]).await?;
        }
        let old = self.legacy.lock().unwrap().clone();
        if let Some(old) = old {
            use std::os::unix::fs::MetadataExt;
            let inode = std::fs::symlink_metadata(&old.socket)
                .ok()
                .map(|m| (m.dev(), m.ino()));
            let until = Instant::now() + Duration::from_secs(5);
            while let Some(socket) = self.legacy_socket() {
                if !socket_live(&socket).await? {
                    break;
                }
                anyhow::ensure!(Instant::now() < until, "Legacy interactive owner exit is unconfirmed");
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
            if inode.is_some()
                && std::fs::symlink_metadata(&old.socket)
                    .ok()
                    .map(|m| (m.dev(), m.ino()))
                    == inode
            {
                let _ = std::fs::remove_file(&old.socket);
            }
        }
        self.legacy.lock().unwrap().take();
        self.ensure_no_legacy().await?;
        self.retire_native_sockets().await
    }

    async fn retire_native_sockets(&self) -> Result<()> {
        use std::os::unix::fs::{FileTypeExt, MetadataExt, OpenOptionsExt};
        // The same stable lock serializes owner startup and socket retirement.
        // A refused connection alone is insufficient while an owner is starting.
        let lock = std::fs::OpenOptions::new().create(true).truncate(false)
            .read(true).write(true).mode(0o600).open(self.socket.with_extension("lock"))?;
        let until = Instant::now() + Duration::from_secs(5);
        loop {
            match rustix::fs::flock(&lock, rustix::fs::FlockOperation::NonBlockingLockExclusive) {
                Ok(()) => break,
                Err(rustix::io::Errno::WOULDBLOCK) => {
                    anyhow::ensure!(Instant::now() < until, "Claude PTY has not exited");
                    tokio::time::sleep(Duration::from_millis(10)).await;
                }
                Err(error) => return Err(error.into()),
            }
        }
        let control = self.socket.with_extension("ctl");
        for path in [&control, &self.socket] {
            let metadata = match std::fs::symlink_metadata(path) {
                Ok(metadata) => metadata,
                Err(error) if error.kind() == std::io::ErrorKind::NotFound => continue,
                Err(error) => return Err(error.into()),
            };
            anyhow::ensure!(metadata.file_type().is_socket(), "PTY path is not a terminal socket and was not removed");
            anyhow::ensure!(!socket_live(path).await?, "PTY socket is still active and was not removed");
            if std::fs::symlink_metadata(path).ok().is_some_and(|current|
                (current.dev(), current.ino()) == (metadata.dev(), metadata.ino())) {
                std::fs::remove_file(path)?;
            }
        }
        drop(lock);
        Ok(())
    }
}
