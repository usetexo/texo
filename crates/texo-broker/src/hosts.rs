//!

use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

use anyhow::{Context, Result, bail};
use texo_proto::{Liveness, SessionId, SessionKind, paths};

use crate::login_env;

///
pub const DEFAULT_COLS: u16 = 120;
pub const DEFAULT_ROWS: u16 = 40;

pub fn spawn(
    id: &SessionId,
    kind: &SessionKind,
    size: (u16, u16),
    birth: texo_proto::runtime::Birth,
    restore: Option<String>,
) -> Result<Liveness> {
    let (command, cwd, env, login, stream, tmux) = match kind {
        SessionKind::Terminal {
            command,
            cwd,
            env,
            login,
            tmux,
        } => (command, cwd, env, *login, false, *tmux),
        SessionKind::AgentStream {
            command,
            cwd,
            env,
            login,
        } => (command, cwd, env, *login, true, false),
        _ => bail!("This session type does not need a host"),
    };
    if stream && command.is_empty() {
        bail!("agent_stream sessions require a command");
    }

    let cwd = &resolve_cwd(cwd)?;

    let socket = paths::session_socket(id);
    paths::check_socket_path(&socket).map_err(anyhow::Error::msg)?;

    let run_dir = paths::run_dir();
    std::fs::create_dir_all(&run_dir)
        .with_context(|| format!("Failed to create directory {}", run_dir.display()))?;
    let log_dir = paths::log_dir();
    std::fs::create_dir_all(&log_dir)
        .with_context(|| format!("Failed to create directory {}", log_dir.display()))?;

    //
    let hoisted = if login && !command.is_empty() {
        login_env::resolved().filter(|resolved| {
            let ok = resolved.can_run(&command[0], cwd);
            if !ok {
                tracing::debug!("{} not found in the login environment; using a shell wrapper", command[0]);
            }
            ok
        })
    } else {
        None
    };

    let admission = birth.host.clone();
    let mut cmd = session_command();
    cmd.env("TEXO_HOST_ADMISSION", serde_json::to_string(&birth)?);
    if let Some(resolved) = &hoisted {
        cmd.envs(resolved.vars().iter().map(|(k, v)| (k, v)));
    }
    if let Some(home) = paths::propagated_home() {
        cmd.env("TEXO_HOME", home);
    }
    cmd.env_remove("TEXO_SHELL_RESTART");
    if !stream {
        cmd.env("TEXO_SHELL_CREATED", birth.created.to_string());
        if let Some(payload) = restore {
            cmd.env("TEXO_SHELL_RESTART", payload);
        }
    }
    cmd.env_remove(paths::SESSION_TMPDIR_ENV)
        .env(paths::PROCESS_SCOPE_ENV, paths::process_scope(id.as_str()));
    cmd.arg("--id")
        .arg(id.as_str())
        .arg("--cols")
        .arg(size.0.to_string())
        .arg("--rows")
        .arg(size.1.to_string())
        .arg("--cwd")
        .arg(cwd);
    for (k, v) in env {
        if k.as_str() == paths::PROCESS_SCOPE_ENV {
            continue;
        }
        cmd.arg("--env").arg(format!("{k}={v}"));
    }
    if login && hoisted.is_none() {
        cmd.arg("--login");
    }
    if stream {
        cmd.arg("--stream");
    }
    cmd.env_remove(texo_proto::pane::PROCESS_SCOPE_ENV);
    // Only reconnect old hosted sessions. New hosts never start a multiplexer.
    if tmux { cmd.arg("--tmux"); }
    if !command.is_empty() {
        cmd.arg("--");
        cmd.args(command);
    }

    let log_path = log_dir.join(format!("s-{id}.log"));
    let log = std::fs::File::create(&log_path)
        .with_context(|| format!("Failed to create log file {}", log_path.display()))?;
    cmd.stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::from(log));

    unsafe {
        cmd.pre_exec(|| {
            rustix::process::setsid()
                .map(|_| ())
                .map_err(std::io::Error::from)
        });
    }

    let mut child = cmd.spawn().context("Failed to start texo-session")?;
    let pid = child.id();

    //
    //
    for _ in 0..200 {
        if admission_ready(&socket, &birth) {
            reap_in_background(child, id.clone(), admission.clone());
            return Ok(Liveness::Hosted {
                socket,
                pid,
                admission: Some(admission),
            });
        }
        if let Ok(Some(status)) = child.try_wait() {
            bail!(
                "texo-session exited immediately ({status}); see {}",
                log_path.display()
            );
        }
        std::thread::sleep(std::time::Duration::from_millis(10));
    }
    let _ = child.kill();
    let _ = child.wait(); // SIGKILL has already been sent, so this wait will not block.
    bail!("Could not connect to {} within 2 seconds", socket.display())
}

/// A listener file/backlog is not readiness. The actual started host must
/// confirm its immutable birth; this never sends an Input frame.
fn admission_ready(socket: &Path, birth: &texo_proto::runtime::Birth) -> bool {
    use std::io::{Read, Write};
    let check = || -> Result<()> {
        let owner = std::fs::read_to_string(paths::run_dir().join("runtime-owner"))?;
        let request = texo_proto::runtime::Attach {
            protocol: 1,
            machine: "local".into(),
            source: texo_proto::broker::RuntimeSource {
                protocol: 1,
                resource: birth.resource.clone(),
                root: birth.root.clone(),
                incarnation: owner,
            },
            session: birth.session.clone(),
            created: birth.created,
            kind: birth.kind.clone(),
            host: birth.host.clone(),
        };
        let mut connection = std::os::unix::net::UnixStream::connect(socket.with_extension("a"))?;
        connection.set_read_timeout(Some(std::time::Duration::from_millis(30)))?;
        connection.set_write_timeout(Some(std::time::Duration::from_millis(30)))?;
        connection.write_all(format!("{}\n", serde_json::to_string(&request)?).as_bytes())?;
        let mut response = Vec::new();
        loop {
            let mut b = [0];
            anyhow::ensure!(connection.read(&mut b)? == 1, "host readiness disconnected");
            if b[0] == b'\n' {
                break;
            }
            response.push(b[0]);
            anyhow::ensure!(response.len() <= 16384, "host readiness metadata too large");
        }
        anyhow::ensure!(
            serde_json::from_slice::<texo_proto::runtime::Birth>(&response)? == *birth,
            "host readiness differs"
        );
        Ok(())
    };
    check().is_ok()
}

///
///
fn resolve_cwd(cwd: &std::path::Path) -> Result<PathBuf> {
    if cwd.as_os_str().is_empty() {
        return Ok(home_dir());
    }
    if !cwd.is_dir() {
        bail!(
            "{} is not a directory on this machine. Remote sessions require a path on the remote machine.\nOmit the directory to use that machine's home directory ({}).",
            cwd.display(),
            home_dir().display()
        );
    }
    Ok(cwd.to_path_buf())
}

///
pub(crate) fn home_dir() -> PathBuf {
    std::env::var_os("HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("/"))
}

///
///
static HOST_EXITS: std::sync::Mutex<Vec<(SessionId, u32, String)>> = std::sync::Mutex::new(Vec::new());
static HOST_EXIT_READY: tokio::sync::Notify = tokio::sync::Notify::const_new();

pub async fn next_host_exit() -> (SessionId, u32, String) {
    loop {
        let ready = HOST_EXIT_READY.notified();
        if let Some(exit) = HOST_EXITS.lock().unwrap_or_else(|e| e.into_inner()).pop() { return exit; }
        ready.await;
    }
}

fn reap_in_background(mut child: std::process::Child, id: SessionId, admission: String) {
    let _ = std::thread::Builder::new()
        .name("reap".into())
        .spawn(move || {
            let pid = child.id();
            if child.wait().is_ok() {
                // A killed host cannot clean its vendor group. This short-lived
                // helper takes the original runtime lease and validates births;
                // it never starts an Agent, even if the session was archived.
                cleanup_owned_panel(&id);
                HOST_EXITS.lock().unwrap_or_else(|e| e.into_inner()).push((id, pid, admission));
                HOST_EXIT_READY.notify_one();
            }
        });
}

pub fn cleanup_owned_panel(id: &SessionId) {
    let path = paths::root().join("agents").join(id.as_str()).join("host-processes.json");
    if let Ok(raw) = std::fs::read(&path)
        && raw != b"[]" {
        match session_command()
            .args(["--retire-panel", id.as_str()])
            .env_remove(paths::PROCESS_SCOPE_ENV)
            .env_remove(paths::SESSION_TMPDIR_ENV)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::inherit())
            .status() {
            Ok(status) if status.success() => {},
            result => tracing::warn!(?result, session = %id, "Cleanup of the original agent subprocess is not yet confirmed"),
        }
    }
}

/// The engine and session host are roles of the same executable.
fn session_command() -> Command {
    let mut command = Command::new(texo_binary());
    command.arg("__session-host");
    command
}

pub fn texo_binary() -> PathBuf {
    std::env::current_exe().unwrap_or_else(|_| PathBuf::from("texo"))
}

/// Independent Core sessions used to save the resolved release path. On an
/// explicit restart, reconnect Claude's detached tmux through this Core's bridge
/// instead of launching the obsolete release again. Leave arbitrary commands and
/// other installations alone; neither the session identity nor its data changes.
pub fn restart_stream_kind(kind: &SessionKind) -> SessionKind {
    let mut kind = refresh_claude_tmux_bridge(kind, &paths::root(), &texo_binary());
    if let SessionKind::AgentStream { command, env, .. } = &mut kind
        && texo_proto::agent_session::recoverable_command(command) {
        env.retain(|(key, _)| key != "TEXO_AGENT_RECOVERY");
        env.push(("TEXO_AGENT_RECOVERY".into(), "1".into()));
    }
    kind
}

fn refresh_claude_tmux_bridge(kind: &SessionKind, root: &Path, current: &Path) -> SessionKind {
    fn managed_release(path: &Path, root: &Path) -> bool {
        let Ok(relative) = path.strip_prefix(root) else {
            return false;
        };
        let parts: Vec<_> = relative.components().collect();
        let [std::path::Component::Normal(dir), std::path::Component::Normal(version),
            std::path::Component::Normal(binary)] = parts.as_slice() else { return false };
        let Some(version) = version.to_str() else { return false };
        *dir == "releases" && (*binary == "texo" || *binary == "texo-agent") && (7..=40).contains(&version.len())
            && version.bytes().all(|c| c.is_ascii_hexdigit())
    }

    let mut refreshed = kind.clone();
    if let SessionKind::AgentStream { command, .. } = &mut refreshed
        && texo_proto::agent_session::recoverable_command(command)
        && managed_release(Path::new(&command[0]), root)
        && managed_release(current, root)
    {
        let binary = Path::new(&command[0]).file_name().unwrap();
        command[0] = current.with_file_name(binary).to_string_lossy().into_owned();
    }
    refreshed
}

///
///
pub fn sync_agent_archive(agent: texo_proto::AgentSession, archived: bool, liveness: Liveness) {
    let spawned = std::thread::Builder::new()
        .name("agent-archive".into())
        .spawn(move || {
            if archived && let Liveness::Hosted { socket, .. } = &liveness {
                for _ in 0..50 {
                    if !crate::state::socket_is_live(socket) {
                        break;
                    }
                    std::thread::sleep(std::time::Duration::from_millis(100));
                }
            }
            let tool = agent.tool.as_str().to_string();
            let mut argv = vec![
                texo_binary().to_string_lossy().into_owned(),
                "agent-archive".into(),
                tool.clone(),
                agent.id.clone(),
                "--cwd".into(),
                agent.cwd.to_string_lossy().into_owned(),
            ];
            if !archived {
                argv.push("--undo".into());
            }
            let hoisted = login_env::resolved().filter(|env| env.can_run(&tool, &agent.cwd));
            let mut cmd = match &hoisted {
                Some(env) => {
                    let mut cmd = Command::new(&argv[0]);
                    cmd.args(&argv[1..]).envs(env.vars().iter().map(|(k, v)| (k, v)));
                    cmd
                }
                None => {
                    let line = argv.iter().map(|a| texo_proto::sh_quote(a)).collect::<Vec<_>>().join(" ");
                    let mut cmd = Command::new(texo_proto::login_shell());
                    cmd.args(["-l", "-i", "-c", &format!("exec {line}")]);
                    cmd
                }
            };
            cmd.env_remove("TEXO_SESSION")
                .env_remove(paths::PROCESS_SCOPE_ENV)
                .env_remove(paths::SESSION_TMPDIR_ENV)
                .stdin(Stdio::null());
            match cmd.output() {
                Ok(out) if out.status.success() => {
                    tracing::info!(tool, id = agent.id, archived, "Archive status synced to the agent");
                }
                Ok(out) => {
                    let stderr = String::from_utf8_lossy(&out.stderr);
                    let tail = stderr.lines().rev().find(|l| !l.trim().is_empty()).unwrap_or("");
                    tracing::warn!(tool, id = agent.id, archived, status = %out.status, "Failed to sync agent archive: {tail}");
                }
                Err(e) => tracing::warn!(tool, id = agent.id, archived, "Cannot start texo agent-archive: {e}"),
            }
        });
    if let Err(e) = spawned {
        tracing::warn!("Cannot start the agent archive sync thread: {e}");
    }
}

///
///
///
///
///
pub fn terminate(liveness: &Liveness) {
    let Liveness::Hosted { pid, socket, .. } = liveness else {
        return;
    };
    if !crate::state::socket_is_live(socket) {
        tracing::debug!(
            "Cannot connect to {}; host has exited, not signaling PID {pid}",
            socket.display()
        );
        return;
    }
    let Some(pid) = rustix::process::Pid::from_raw(*pid as i32) else {
        return;
    };
    if let Err(e) = rustix::process::kill_process(pid, rustix::process::Signal::TERM) {
        tracing::debug!("Failed to send SIGTERM to {}: {e}", socket.display());
    }
}

pub fn terminate_session(id: &SessionId, liveness: &Liveness) {
    let live = matches!(liveness, Liveness::Hosted { socket, .. } if crate::state::socket_is_live(socket));
    terminate(liveness);
    if !live {
        // The broker may have restarted since it launched this host, so its
        // wait() reaper is no longer available to retire an orphaned upstream.
        let id = id.clone();
        let _ = std::thread::Builder::new().name("retire-panel".into()).spawn(move || cleanup_owned_panel(&id));
    }
}

/// Wait briefly for a terminated session-host socket to close so agents finish
/// flushing transcripts before process-scope sweeping runs.
pub async fn wait_for_host_exit(liveness: &Liveness, timeout: std::time::Duration) {
    let Liveness::Hosted { socket, .. } = liveness else {
        return;
    };
    let deadline = tokio::time::Instant::now() + timeout;
    while tokio::time::Instant::now() < deadline {
        if !crate::state::socket_is_live(socket) {
            return;
        }
        tokio::time::sleep(std::time::Duration::from_millis(25)).await;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn restarting_an_old_core_bridge_keeps_the_session_and_uses_the_current_release() {
        let root = Path::new("/core");
        let current = root.join("releases/abcdef12/texo");
        let kind = SessionKind::AgentStream {
            command: vec![
                "/core/releases/12345678/texo".into(),
                "claude-tmux-app".into(),
                "prompt".into(),
            ],
            cwd: "/work".into(),
            env: vec![("CUSTOM".into(), "kept".into())],
            login: true,
        };
        let mut expected = kind.clone();
        if let SessionKind::AgentStream { command, .. } = &mut expected {
            command[0] = current.to_string_lossy().into_owned();
        }
        assert_eq!(refresh_claude_tmux_bridge(&kind, root, &current), expected);
        // The old package need not still exist, and the persisted launch record
        // remains untouched. Subsequent restarts resolve against their own Core.
        assert_eq!(
            refresh_claude_tmux_bridge(&expected, root, &current),
            expected
        );
    }

    #[test]
    fn managed_core_updates_recover_each_native_adapter_and_the_builtin_agent() {
        let root = Path::new("/core");
        let current = root.join("releases/abcdef12/texo");
        for argv in [vec!["/core/releases/12345678/texo", "codex-app"],
            vec!["/core/releases/12345678/texo", "kimi-app"],
            vec!["/core/releases/12345678/texo-agent", "--stdio"]] {
            let kind = SessionKind::AgentStream { command:argv.iter().map(|s| s.to_string()).collect(),
                cwd:"/work".into(), env:vec![], login:false };
            let SessionKind::AgentStream { command, .. } = refresh_claude_tmux_bridge(&kind, root, &current) else { panic!() };
            assert_eq!(command[0], current.with_file_name(Path::new(argv[0]).file_name().unwrap()).to_string_lossy());
            assert_eq!(command[1], argv[1]);
        }
    }

    #[test]
    fn core_bridge_restart_does_not_rewrite_custom_commands_or_other_installations() {
        let root = Path::new("/core");
        for (program, subcommand, current) in [
            ("/other/releases/12345678/texo", "claude-tmux-app", "/core/releases/abcdef12/texo"),
            ("/core/releases/custom/texo", "claude-tmux-app", "/core/releases/abcdef12/texo"),
            ("/core/releases/12345678/../texo", "claude-tmux-app", "/core/releases/abcdef12/texo"),
            ("/core/releases/12345678/texo", "claude-tmux-app", "/other/releases/abcdef12/texo"),
            ("/core/releases/12345678/texo", "claude-tmux-app", "texo"),
            ("texo", "claude-tmux-app", "/core/releases/abcdef12/texo"),
        ] {
            let kind = SessionKind::AgentStream {
                command: vec![program.into(), subcommand.into()],
                cwd: "/work".into(),
                env: vec![],
                login: false,
            };
            assert_eq!(
                refresh_claude_tmux_bridge(&kind, root, Path::new(current)),
                kind,
                "{program}"
            );
        }
        let empty = SessionKind::AgentStream {
            command: vec![],
            cwd: "/work".into(),
            env: vec![],
            login: false,
        };
        assert_eq!(
            refresh_claude_tmux_bridge(&empty, root, Path::new("/core/releases/abcdef12/texo")),
            empty
        );
    }

    #[test]
    fn an_empty_cwd_means_this_machines_home() {
        let home = home_dir();
        assert_eq!(resolve_cwd(std::path::Path::new("")).unwrap(), home);
    }

    #[test]
    fn a_directory_that_is_not_here_is_refused_instead_of_silently_swapped() {
        let err = resolve_cwd(std::path::Path::new("/definitely/not/here/texo-test"))
            .unwrap_err()
            .to_string();
        assert!(err.contains("not a directory on this machine"), "{err}");
        assert!(err.contains("home directory"), "{err}");
    }

    #[test]
    fn a_real_directory_passes_through_untouched() {
        let tmp = std::env::temp_dir();
        assert_eq!(resolve_cwd(&tmp).unwrap(), tmp);
    }

    #[test]
    fn a_file_is_not_a_directory() {
        let file = std::env::temp_dir().join(format!("texo-cwd-test-{}", std::process::id()));
        std::fs::write(&file, b"x").unwrap();
        assert!(resolve_cwd(&file).is_err());
        let _ = std::fs::remove_file(&file);
    }
}
