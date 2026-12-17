//!

mod foreground;
mod admission;
mod host;
mod report;
mod recovery;
mod screen;
mod shell;
mod shell_integration;
mod cli_path;
mod agent_shell;
mod program_status;
mod pane_pty;
mod native_pane;
mod query_filter;
mod stream;
mod vt;

use std::ffi::OsString;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};

use anyhow::{Context, Result};
use clap::Parser;
use texo_proto::SessionId;
use texo_proto::paths;
use portable_pty::{CommandBuilder, PtySize};
use tokio::net::UnixListener;

use crate::host::{Host, ScreenFactory};
use crate::screen::{RawTail, ScreenState};
use crate::vt::GhosttyScreen;

/// True when invoked as `texo __session-host ...` (Plan A single binary).
static SUBCOMMAND_PREFIX: AtomicBool = AtomicBool::new(false);

fn subcommand_prefix() -> bool {
    SUBCOMMAND_PREFIX.load(Ordering::Relaxed)
}

#[derive(Parser)]
#[command(name = "texo-session", version, about = "Texo session host")]
struct Args {
    /// Internal exec handoff: environment and login shell have already run.
    #[arg(long, hide = true)]
    embedded_panel: bool,
    /// Session ID; determines the socket name.
    #[arg(long)]
    id: String,

    /// Override the listening address (default: `~/.texo/run/s-<id>.sock`).
    #[arg(long)]
    socket: Option<PathBuf>,

    #[arg(long, default_value_t = 80)]
    cols: u16,

    #[arg(long, default_value_t = 24)]
    rows: u16,

    /// Working directory for the child process.
    #[arg(long)]
    cwd: Option<PathBuf>,

    /// Additional environment variables in `K=V` form; repeatable.
    #[arg(long = "env", value_name = "K=V")]
    env: Vec<String>,

    /// Run the command through a login shell to initialize PATH. See `resolve_argv`.
    #[arg(long)]
    login: bool,

    /// Use an NDJSON event stream without a PTY (`SessionKind::AgentStream`).
    #[arg(long)]
    stream: bool,

    /// Legacy compatibility; the PTY is always held by the native Texo owner.
    #[arg(long = "tmux", hide = true)]
    _tmux: bool,

    /// Command to run; defaults to `$SHELL` when omitted.
    #[arg(last = true)]
    command: Vec<String>,
}

/// Entry point for standalone `texo-session` binary (or `texo-session` symlink).
pub fn run_session_host() -> Result<()> {
    SUBCOMMAND_PREFIX.store(false, Ordering::Relaxed);
    let argv: Vec<OsString> = std::env::args_os().collect();
    run_with_argv(argv)
}

/// Entry point for unified `texo __session-host ...` (Plan A).
/// Strips the `__session-host` token at argv[1] and preserves self-re-exec prefix.
pub fn run_session_host_subcommand() -> Result<()> {
    SUBCOMMAND_PREFIX.store(true, Ordering::Relaxed);
    let mut raw = std::env::args_os();
    let prog = raw.next().unwrap_or_else(|| OsString::from("texo"));
    let _sub = raw.next(); // "__session-host"
    let mut argv = Vec::new();
    argv.push(prog);
    argv.extend(raw);
    run_with_argv(argv)
}

fn run_with_argv(argv: Vec<OsString>) -> Result<()> {
    let cli_dir = cli_path::configure_host()?;
    if argv.get(1).and_then(|s| s.to_str()) == Some("--native-pane") {
        anyhow::ensure!(argv.len() == 5, "Invalid native PTY startup arguments");
        return tokio::runtime::Builder::new_current_thread().enable_all().build()?.block_on(
            native_pane::run(PathBuf::from(&argv[2]), PathBuf::from(&argv[3]), argv[4].to_string_lossy().into_owned()));
    }
    if argv.get(1).and_then(|s| s.to_str()) == Some("--panel-child") {
        return texo_cli::panel_host::exec_child(&argv[2..]);
    }
    if argv.get(1).and_then(|s| s.to_str()) == Some("--retire-panel") {
        let id = argv
            .get(2)
            .and_then(|s| s.to_str())
            .context("Original session ID is missing")?
            .to_string();
        anyhow::ensure!(
            !id.is_empty()
                && id.len() <= 64
                && id.bytes().all(|c| c.is_ascii_alphanumeric() || c == b'-' || c == b'_'),
            "Invalid original session ID"
        );
        return tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()?
            .block_on(texo_cli::panel_host::retire_session(
                &paths::root().join("agents").join(id),
            ));
    }
    if matches!(
        argv.get(1).and_then(|s| s.to_str()),
        Some("--pane-pty" | "--kimi-pty")
    ) {
        let seeded = argv.get(1).and_then(|s| s.to_str()) == Some("--kimi-pty");
        let prompt = if seeded {
            Some(
                argv.get(2)
                    .and_then(|s| s.to_str())
                    .context("Initial message is missing")?
                    .to_string(),
            )
        } else {
            None
        };
        let child_argv = argv
            .iter()
            .skip(if seeded { 3 } else { 2 })
            .map(|s| s.to_string_lossy().into_owned())
            .collect::<Vec<_>>();
        let code = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()?
            .block_on(pane_pty::run(&child_argv, prompt))?;
        std::process::exit(code);
    }
    let mut args = Args::parse_from(&argv);
    if let Some(dir) = &cli_dir {
        cli_path::configure_overrides(dir, &mut args.env)?;
    }
    let embedded = embedded_panel(&args);
    if embedded.is_some() && !args.embedded_panel {
        // Exec, rather than mutate process-wide cwd/environment after Tokio has
        // started. A login shell also execs back into this same host PID.
        use std::os::unix::process::CommandExt;
        let executable = std::env::current_exe()?;
        let mut command = if args.login {
            let mut command = std::process::Command::new(texo_proto::login_shell());
            command
                .args(["-l", "-i", "-c", "exec \"$@\"", "texo-session"])
                .arg(&executable);
            command
        } else {
            std::process::Command::new(executable)
        };
        if subcommand_prefix() {
            command.arg("__session-host");
        }
        command.arg("--embedded-panel").args(argv.iter().skip(1));
        if let Some(cwd) = &args.cwd {
            command.current_dir(cwd);
        }
        stream_environment(&mut command, &SessionId::from_raw(args.id.clone()), &args.env)?;
        if let Some(birth) = std::env::var_os("TEXO_HOST_ADMISSION") {
            command.env("TEXO_HOST_ADMISSION", birth);
        }
        return Err(command.exec()).context("Failed to prepare built-in Agent session environment");
    }
    anyhow::ensure!(
        !args.embedded_panel || embedded.is_some(),
        "Built-in Agent command or installation identity changed"
    );
    let birth = std::env::var("TEXO_HOST_ADMISSION").ok();
    // SAFETY: main is still single-threaded; upstream programs must not inherit
    // the host's admission capability.
    unsafe {
        std::env::remove_var("TEXO_HOST_ADMISSION");
    }
    if embedded.is_some() {
        anyhow::ensure!(
            std::env::var("TEXO_SESSION").as_deref() == Ok(args.id.as_str()),
            "Built-in Agent session identity does not match"
        );
        texo_cli::panel_host::enable_process_scope(&paths::root().join("agents").join(&args.id))?;
    }
    let mut builder = tokio::runtime::Builder::new_multi_thread();
    if embedded.is_some() {
        builder.worker_threads(2);
    }
    let runtime = builder.enable_all().build()?;
    let result = runtime.block_on(run(args, embedded, birth));
    runtime.shutdown_timeout(std::time::Duration::from_millis(100));
    result
}

/// Only embed our own CLI (`texo` self or sibling `texo`/`texo`). A user executable,
/// another installed release, shell commands and standalone `texo-agent` keep their own launch.
fn embedded_panel(args: &Args) -> Option<texo_cli::panel_host::Panel> {
    if !args.stream {
        return None;
    }
    for value in &args.env {
        let (key, value) = value.split_once('=')?;
        if key == "TEXO_SESSION" && value != args.id {
            return None;
        }
        if key == "TEXO_HOME" && paths::root().as_os_str() != std::ffi::OsStr::new(value) {
            return None;
        }
    }
    let program = args.command.first()?;
    let current = std::env::current_exe().ok()?;
    let executable = current.canonicalize().ok()?;
    let target = if std::path::Path::new(program).components().count() > 1 {
        let path = PathBuf::from(program);
        if path.is_absolute() {
            path
        } else {
            args.cwd
                .as_deref()
                .unwrap_or(std::path::Path::new("."))
                .join(path)
        }
    } else {
        std::env::split_paths(&std::env::var_os("PATH")?)
            .map(|p| p.join(program))
            .find(|p| p.is_file())?
    };
    let canonical = target.canonicalize().ok()?;
    if canonical != executable {
        return None;
    }
    texo_cli::panel_host::Panel::parse(&args.command)
}

async fn run(
    args: Args,
    embedded: Option<texo_cli::panel_host::Panel>,
    birth: Option<String>,
) -> Result<()> {
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_env("TEXO_LOG")
                .unwrap_or_else(|_| "info".into()),
        )
        .with_writer(std::io::stderr)
        .init();

    let id = SessionId::from_raw(args.id.clone());

    let socket = args.socket.unwrap_or_else(|| paths::session_socket(&id));
    paths::check_socket_path(&socket).map_err(anyhow::Error::msg)?;
    if let Some(dir) = socket.parent().filter(|p| !p.as_os_str().is_empty()) {
        ensure_private_dir(dir)?;
    }
    let _ = std::fs::remove_file(&socket);
    let exit_marker = socket.with_extension("exit");
    match std::fs::remove_file(&exit_marker) {
        Ok(()) => {}
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(e) => return Err(e).context("Failed to clean up previous host exit record"),
    }

    let listener = bind_private_listener(&socket)?;

    let birth = birth
        .map(|raw| serde_json::from_str::<texo_proto::runtime::Birth>(&raw))
        .transpose()?;
    let journal_generation = birth
        .as_ref()
        .map(|b| texo_proto::runtime::journal_generation(&b.host));
    let guard = if let Some(birth) = birth {
        let path = admission::socket(&socket);
        paths::check_socket_path(&path).map_err(anyhow::Error::msg)?;
        let _ = std::fs::remove_file(&path);
        let listener = bind_private_listener(&path)?;
        Some((
            listener,
            std::sync::Arc::new(admission::Admission::new(paths::root(), birth)?),
        ))
    } else {
        None
    };
    if let Some((_, owner)) = &guard {
        owner.check()?;
    }
    let code = if args.stream {
        let host = if let Some(panel) = embedded {
            stream::StreamHost::spawn_embedded(
                panel,
                Some(report::spawn(id.clone())),
                journal_generation,
            )?
        } else {
            stream::StreamHost::spawn_with_recovery(
                {
                    let mut command = build_std_command(
                        &id,
                        &args.command,
                        args.cwd.as_deref(),
                        &args.env,
                        args.login,
                    )?;
                    if let Some(generation) = journal_generation {
                        command.env(texo_proto::runtime::JOURNAL_GENERATION_ENV, generation);
                    } else {
                        command.env_remove(texo_proto::runtime::JOURNAL_GENERATION_ENV);
                    }
                    command
                },
                Some(report::spawn(id.clone())),
                recovery::supported(&args.command),
            )?
        };
        tracing::info!(session = %id, socket = %socket.display(), "Session host started (event stream)");
        tokio::select! {
            served = host.serve_with_admission(listener,guard) => {
                let code = served?;
                tracing::info!(session = %id, code, "Child process exited");
                if host.runtime_crashed() { anyhow::bail!("Agent host exited abnormally; waiting for broker to restore the original session"); }
                code
            }
            signal = terminated() => {
                tracing::info!(session = %id, %signal, "Termination signal received; shutting down");
                if args.command.get(1).is_some_and(|s| s == "claude-tmux-app") {
                    if let Some(ctx) = args.command.first() {
                        let result = tokio::time::timeout(std::time::Duration::from_secs(5), tokio::process::Command::new(ctx)
                            .args(["claude-tmux-app", "--stop"])
                            .env("TEXO_SESSION", &args.id)
                            .env("TEXO_HOME", paths::root())
                            .kill_on_drop(true)
                            .status()).await;
                        if !matches!(result, Ok(Ok(status)) if status.success()) {
                            tracing::warn!(?result, "Claude PTY cleanup failed");
                        }
                    }
                }
                host.terminate().await;
                128 + signal_number(signal)
            }
        }
    } else {
        let legacy=if args._tmux {texo_cli::legacy_terminal_argv(&args.id).await?} else {None};
        let command=legacy.as_deref().unwrap_or(&args.command);
        let mut command=build_command(&id,command,args.cwd.as_deref(),&args.env,legacy.is_none() && args.login)?;
        if legacy.is_some() {command.env("TERMINFO_DIRS","/usr/share/terminfo:");}
        let probe=legacy.clone().map(|argv|Box::new(move || {
            let out=std::process::Command::new(&argv[0]).args(&argv[1..5])
                .args(["list-panes","-t",argv.last().unwrap(),"-F","#{pane_active} #{pane_current_command} #{pane_current_path}"])
                .stdin(std::process::Stdio::null()).output();
            let output=out.ok().filter(|o|o.status.success()).map(|o|String::from_utf8_lossy(&o.stdout).into_owned()).unwrap_or_default();
            let active=output.lines().find_map(|line|line.strip_prefix("1 ")).unwrap_or_default();
            let (program,cwd)=active.split_once(' ').unwrap_or_default();
            host::Foreground { program:(!program.is_empty()).then(||program.to_owned()),cwd:(!cwd.is_empty()).then(||PathBuf::from(cwd)) }
        }) as host::ForegroundProbe);
        let host = Host::spawn(
            command,
            PtySize {
                rows: args.rows,
                cols: args.cols,
                pixel_width: 0,
                pixel_height: 0,
            },
            pick_screen(args.cols, args.rows),
            Some(report::spawn(id.clone())),
            probe,
        )?;
        tracing::info!(session = %id, socket = %socket.display(), "Session host started");
        tokio::select! {
            served = host.serve_with_admission(listener,guard) => {
                let code = served?;
                tracing::info!(session = %id, code, "Child process exited");
                code
            }
            signal = terminated() => {
                tracing::info!(session = %id, %signal, "Termination signal received; shutting down");
                if let Some(legacy)=&legacy {
                    if let Err(error) = texo_cli::stop_legacy_terminal(legacy).await {
                        tracing::warn!(%error, "Legacy terminal stop is unconfirmed; continuing local host cleanup");
                    }
                }
                if let Err(error) = host.stop_native().await {
                    tracing::warn!(%error, "PTY process cleanup is unconfirmed");
                }
                128 + signal_number(signal)
            }
        }
    };

    if !args.stream || recovery::supported(&args.command) {
        let value = serde_json::json!({"pid":std::process::id(),"code":code});
        if let Err(error) = std::fs::write(&exit_marker, value.to_string()) {
            tracing::warn!(%error, "Failed to record host exit");
        }
    }
    let _ = std::fs::remove_file(admission::socket(&socket));
    let _ = std::fs::remove_file(&socket);
    std::process::exit(code);
}

fn pick_screen(cols: u16, rows: u16) -> ScreenFactory {
    Box::new(move || match GhosttyScreen::new(cols, rows) {
        Ok(screen) => Box::new(screen) as Box<dyn ScreenState>,
        Err(e) => {
            tracing::error!("Cannot start libghostty-vt; falling back to raw byte replay: {e:#}");
            Box::new(RawTail::default())
        }
    })
}

async fn terminated() -> &'static str {
    use tokio::signal::unix::{SignalKind, signal};

    let mut term = match signal(SignalKind::terminate()) {
        Ok(s) => s,
        Err(_) => return std::future::pending().await,
    };
    let mut int = match signal(SignalKind::interrupt()) {
        Ok(s) => s,
        Err(_) => return std::future::pending().await,
    };
    tokio::select! {
        _ = term.recv() => "SIGTERM",
        _ = int.recv() => "SIGINT",
    }
}

fn signal_number(name: &str) -> i32 {
    match name {
        "SIGINT" => 2,
        _ => 15,
    }
}

fn resolve_argv(command: &[String], login: bool) -> Vec<String> {
    if command.is_empty() {
        return vec![texo_proto::login_shell(), "-l".into()];
    }
    if login {
        let line = command
            .iter()
            .map(|a| texo_proto::sh_quote(a))
            .collect::<Vec<_>>()
            .join(" ");
        let shell = texo_proto::login_shell();
        let script = cli_path::after_startup(&shell, &format!("exec {line}"));
        return vec![
            shell,
            "-l".into(),
            "-i".into(),
            "-c".into(),
            script,
        ];
    }
    command.to_vec()
}

fn prepare_session_tmpdir(id: &SessionId) -> Option<PathBuf> {
    let dir = paths::session_tmp_dir(id.as_str());
    #[cfg(unix)]
    {
        use std::os::unix::fs::DirBuilderExt;
        if let Some(parent) = dir.parent() {
            let _ = std::fs::create_dir_all(parent);
        }
        let mut builder = std::fs::DirBuilder::new();
        builder.recursive(true).mode(0o700);
        if builder.create(&dir).is_err() && !dir.is_dir() {
            return None;
        }
    }
    #[cfg(not(unix))]
    {
        if std::fs::create_dir_all(&dir).is_err() {
            return None;
        }
    }
    Some(dir)
}

const CARGO_PROGRESS_ENV: &str = "CARGO_TERM_PROGRESS_TERM_INTEGRATION";

fn build_command(
    id: &SessionId,
    command: &[String],
    cwd: Option<&std::path::Path>,
    env: &[String],
    login: bool,
) -> Result<CommandBuilder> {
    let mut pairs = vec![
        ("TEXO_SESSION".to_string(), id.as_str().to_string()),
        (
            paths::PROCESS_SCOPE_ENV.to_string(),
            paths::process_scope(id.as_str()),
        ),
    ];
    let user_sets_tmpdir = env
        .iter()
        .any(|p| p.split_once('=').is_some_and(|(k, _)| k == "TMPDIR"));
    if let Some(tmp_dir) = prepare_session_tmpdir(id) {
        let tmp_str = tmp_dir.to_string_lossy().into_owned();
        pairs.push((paths::SESSION_TMPDIR_ENV.to_string(), tmp_str.clone()));
        // Only point TMPDIR into the session dir when the path stays safely below
        // macOS's 104-byte Unix socket sun_path limit.
        if !user_sets_tmpdir && tmp_str.len() <= 72 {
            pairs.push(("TMPDIR".to_string(), tmp_str));
        }
    }
    if let Some(home) = paths::propagated_home() {
        pairs.push(("TEXO_HOME".into(), home.to_string_lossy().into_owned()));
    }
    if std::env::var_os(CARGO_PROGRESS_ENV).is_none() {
        pairs.push((CARGO_PROGRESS_ENV.into(), "true".into()));
    }
    for pair in env {
        let (k, v) = pair
            .split_once('=')
            .with_context(|| format!("--env requires K=V; received {pair:?}"))?;
        // Reserved for the broker-to-host handoff, never session-supplied env.
        if !matches!(k, "TEXO_SHELL_CREATED" | "TEXO_SHELL_RESTART") {
            pairs.push((k.to_string(), v.to_string()));
        }
    }

    // The broker can outlive its launch directory. Resolve hook inputs in the
    // requested session directory, just as the PTY child does.
    let prepared = texo_cli::prepare_tui_hooks(
        command,
        &paths::session_tmp_dir(id.as_str()).join("agent-integration"),
        cwd.unwrap_or_else(|| std::path::Path::new(".")),
        &mut pairs,
    );
    let prepared = match prepared {
        Ok(command) => command,
        Err(error) => { tracing::warn!(%error, "Session integration unavailable; preserving the original Agent launch"); command.to_vec() }
    };
    let command = prepared.as_slice();
    let mut argv = if command.is_empty() || agent_shell::is_shell(&command[0]) {
        resolve_argv(command, login)
    } else {
        agent_shell::argv(command, login)
    };
    shell_integration::prepare(id, &mut argv, &mut pairs)?;

    let mut cmd = CommandBuilder::new(&argv[0]);
    for arg in &argv[1..] {
        cmd.arg(arg);
    }
    if let Some(dir) = cwd {
        cmd.cwd(dir);
    }

    cmd.env("TERM", "xterm-256color");


    for (k, v) in &pairs {
        cmd.env(k, v);
    }

    cmd.env_remove("TEXO_HOST_ADMISSION");
    cmd.env_remove("TEXO_SHELL_CREATED");
    cmd.env_remove("TEXO_SHELL_RESTART");
    Ok(cmd)
}

fn build_std_command(
    id: &SessionId,
    command: &[String],
    cwd: Option<&std::path::Path>,
    env: &[String],
    login: bool,
) -> Result<std::process::Command> {
    let argv = resolve_argv(command, login);

    let mut cmd = std::process::Command::new(&argv[0]);
    cmd.args(&argv[1..]);
    if let Some(dir) = cwd {
        cmd.current_dir(dir);
    }
    stream_environment(&mut cmd, id, env)?;
    Ok(cmd)
}

fn stream_environment(
    cmd: &mut std::process::Command,
    id: &SessionId,
    env: &[String],
) -> Result<()> {
    cmd.env("TEXO_SESSION", id.as_str());
    cmd.env(paths::PROCESS_SCOPE_ENV, paths::process_scope(id.as_str()));
    let user_sets_tmpdir = env
        .iter()
        .any(|p| p.split_once('=').is_some_and(|(k, _)| k == "TMPDIR"));
    if let Some(tmp_dir) = prepare_session_tmpdir(id) {
        let tmp_str = tmp_dir.to_string_lossy().into_owned();
        cmd.env(paths::SESSION_TMPDIR_ENV, &tmp_str);
        if !user_sets_tmpdir && tmp_str.len() <= 72 {
            cmd.env("TMPDIR", &tmp_str);
        }
    }
    if let Some(home) = paths::propagated_home() {
        cmd.env("TEXO_HOME", home);
    }
    for pair in env {
        let (k, v) = pair
            .split_once('=')
            .with_context(|| format!("--env requires K=V; received {pair:?}"))?;
        cmd.env(k, v);
    }

    cmd.env_remove("TEXO_HOST_ADMISSION");
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn id() -> SessionId {
        // Shell startup creates exclusive per-session files. Parallel tests
        // need their own session, including when they share a TEXO_HOME.
        thread_local! {
            static SESSION: tempfile::TempDir = {
                let root = paths::session_tmp_dir("");
                std::fs::create_dir_all(&root).unwrap();
                tempfile::tempdir_in(root).unwrap()
            };
        }
        SESSION.with(|dir| SessionId::from_raw(dir.path().file_name().unwrap().to_str().unwrap()))
    }

    #[test]
    fn an_empty_command_falls_back_to_a_shell() {
        let cmd = build_command(&id(), &[], None, &[], false).unwrap();
        drop(cmd);
    }

    #[test]
    fn the_fallback_shell_is_a_login_shell() {
        let argv = resolve_argv(&[], false);
        assert_eq!(argv.len(), 2, "该是 $SHELL 加一个 -l：{argv:?}");
        assert_eq!(argv[1], "-l");
    }

    #[test]
    fn an_explicit_command_is_run_exactly_as_given() {
        assert_eq!(resolve_argv(&["zsh".into()], false), vec!["zsh".to_string()]);
        assert_eq!(
            resolve_argv(&["claude".into(), "--resume".into()], false),
            vec!["claude".to_string(), "--resume".to_string()]
        );
    }

    #[test]
    fn login_hands_the_command_to_an_interactive_login_shell() {
        let argv = resolve_argv(&["claude".into()], true);
        assert_eq!(argv.len(), 5, "该是 $SHELL -l -i -c <一行>：{argv:?}");
        assert_eq!(&argv[1..4], &["-l", "-i", "-c"]);
        assert_eq!(argv[4].lines().last(), Some("exec 'claude'"));
    }

    #[test]
    fn login_execs_so_no_shell_is_left_in_the_way() {
        let argv = resolve_argv(&["claude".into()], true);
        assert!(argv[4].lines().last().unwrap().starts_with("exec "), "得 exec 掉自己：{argv:?}");
    }

    #[test]
    fn login_quotes_every_argument() {
        let argv = resolve_argv(&["claude".into(), "--add-dir".into(), "/a b/c".into()], true);
        assert_eq!(argv[4].lines().last().unwrap(), r"exec 'claude' '--add-dir' '/a b/c'");
    }

    #[test]
    fn login_survives_a_single_quote_in_an_argument() {
        assert_eq!(texo_proto::sh_quote("it's"), r"'it'\''s'");
        let argv = resolve_argv(&["echo".into(), "it's".into()], true);
        assert_eq!(argv[4].lines().last().unwrap(), r"exec 'echo' 'it'\''s'");
    }

    #[test]
    fn login_is_meaningless_for_an_empty_command() {
        assert_eq!(resolve_argv(&[], true), resolve_argv(&[], false));
    }

    #[test]
    fn env_pairs_must_be_key_equals_value() {
        let err = build_command(&id(), &["zsh".into()], None, &["NOPE".into()], false)
            .unwrap_err();
        assert!(err.to_string().contains("K=V"), "错误信息要说清格式：{err}");
    }

    #[test]
    fn an_env_value_may_itself_contain_equals_signs() {
        build_command(&id(), &["zsh".into()], None, &["FOO=a=b".into()], false).unwrap();
    }

    #[test]
    fn the_session_id_is_injected_so_hooks_can_find_their_way_home() {
        let cmd = build_command(&id(), &["zsh".into()], None, &[], false).unwrap();
        let injected = cmd
            .iter_full_env_as_str()
            .find(|(k, _)| *k == "TEXO_SESSION")
            .map(|(_, v)| v.to_string());
        assert_eq!(injected.as_deref(), Some(id().as_str()));
    }

    #[test]
    fn user_env_can_override_the_defaults() {
        let cmd = build_command(
            &id(),
            &["zsh".into()],
            None,
            &["TERM=dumb".into()],
            false,
        )
        .unwrap();
        let term = cmd
            .iter_full_env_as_str()
            .find(|(k, _)| *k == "TERM")
            .map(|(_, v)| v.to_string());
        assert_eq!(term.as_deref(), Some("dumb"), "用户的 --env 该赢");
    }

    #[test]
    fn cargo_is_asked_to_report_progress_unless_the_user_decided_otherwise() {
        let value = |env: &[String]| {
            build_command(&id(), &["zsh".into()], None, env, false)
                .unwrap()
                .iter_full_env_as_str()
                .filter(|(k, _)| *k == CARGO_PROGRESS_ENV)
                .map(|(_, v)| v.to_string())
                .last()
        };
        if std::env::var_os(CARGO_PROGRESS_ENV).is_none() {
            assert_eq!(value(&[]).as_deref(), Some("true"));
        }
        assert_eq!(value(&[format!("{CARGO_PROGRESS_ENV}=false")]).as_deref(), Some("false"), "用户的 --env 该赢");
    }

    #[test]
    fn process_scope_and_session_tmpdir_are_injected() {
        let cmd = build_command(&id(), &["zsh".into()], None, &[], false).unwrap();
        let scope = cmd
            .iter_full_env_as_str()
            .find(|(k, _)| *k == paths::PROCESS_SCOPE_ENV)
            .map(|(_, v)| v.to_string());
        assert_eq!(scope.as_deref(), Some(paths::process_scope(id().as_str()).as_str()));
        let tmp = cmd
            .iter_full_env_as_str()
            .find(|(k, _)| *k == paths::SESSION_TMPDIR_ENV)
            .map(|(_, v)| v.to_string());
        assert!(tmp.is_some(), "expected TEXO_SESSION_TMPDIR to be injected");
    }

    #[test]
    fn stream_environment_propagates_home_and_respects_explicit_override() {
        let mut cmd = std::process::Command::new("texo-agent");
        stream_environment(&mut cmd, &id(), &[]).unwrap();
        let propagated = paths::propagated_home();
        let actual = cmd
            .get_envs()
            .find(|(k, _)| *k == std::ffi::OsStr::new("TEXO_HOME"))
            .and_then(|(_, v)| v.map(std::ffi::OsStr::to_os_string));
        assert_eq!(
            actual,
            propagated.map(|p| p.into_os_string()),
            "stream_environment must match paths::propagated_home()"
        );

        let mut overridden = std::process::Command::new("texo-agent");
        stream_environment(&mut overridden, &id(), &["TEXO_HOME=/override".into()]).unwrap();
        let actual_override = overridden
            .get_envs()
            .filter(|(k, _)| *k == std::ffi::OsStr::new("TEXO_HOME"))
            .last()
            .and_then(|(_, v)| v.map(std::ffi::OsStr::to_os_string));
        assert_eq!(actual_override, Some(std::ffi::OsString::from("/override")));
    }

    #[test]
    fn build_command_respects_explicit_texo_home_override() {
        let cmd = build_command(
            &id(),
            &["zsh".into()],
            None,
            &["TEXO_HOME=/override".into()],
            false,
        )
        .unwrap();
        let actual = cmd
            .iter_full_env_as_str()
            .filter(|(k, _)| *k == "TEXO_HOME")
            .map(|(_, v)| v.to_string())
            .last();
        assert_eq!(actual.as_deref(), Some("/override"));
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn session_socket_dir_and_file_permissions_and_same_uid_connect() {
        use std::os::unix::fs::PermissionsExt;
        use tokio::io::AsyncReadExt;
        use tokio::net::UnixStream;

        let root = tempfile::tempdir_in("/tmp").unwrap();
        let run_dir = root.path().join("run");
        std::fs::create_dir_all(&run_dir).unwrap();
        std::fs::set_permissions(&run_dir, std::fs::Permissions::from_mode(0o755)).unwrap();

        // Verify PTY Host socket hardening + same-UID client attach.
        let pty_socket = run_dir.join("s-pty.sock");
        let pty_listener = bind_private_listener(&pty_socket).unwrap();
        assert_eq!(
            std::fs::metadata(&run_dir).unwrap().permissions().mode() & 0o777,
            0o700,
            "session socket parent directory must be chmod 0o700"
        );
        assert_eq!(
            std::fs::metadata(&pty_socket).unwrap().permissions().mode() & 0o777,
            0o600,
            "session socket must be chmod 0o600"
        );

        let mut pty_cmd = CommandBuilder::new("/bin/sleep");
        pty_cmd.arg("30");
        let pty_host = std::sync::Arc::new(
            host::Host::spawn(
                pty_cmd,
                PtySize {
                    cols: 80,
                    rows: 24,
                    pixel_width: 0,
                    pixel_height: 0,
                },
                Box::new(|| Box::new(vt::GhosttyScreen::new(80, 24).unwrap())),
                None,
                None,
            )
            .unwrap(),
        );
        let serving_pty = pty_host.clone();
        let pty_task = tokio::spawn(async move {
            serving_pty.serve_with_admission(pty_listener, None).await
        });

        let mut pty_client = UnixStream::connect(&pty_socket).await.unwrap();
        let mut header = [0u8; 5];
        tokio::time::timeout(std::time::Duration::from_secs(3), pty_client.read_exact(&mut header))
            .await
            .expect("same-UID client should receive initial host frame")
            .unwrap();
        drop(pty_client);
        pty_task.abort();
        let _ = pty_task.await;
        let _ = pty_host.stop_native().await;

        // Verify StreamHost socket hardening + same-UID client attach.
        let stream_socket = run_dir.join("s-stream.sock");
        let stream_listener = bind_private_listener(&stream_socket).unwrap();
        assert_eq!(
            std::fs::metadata(&stream_socket).unwrap().permissions().mode() & 0o777,
            0o600,
            "stream session socket must be chmod 0o600"
        );

        let mut stream_cmd = std::process::Command::new("/bin/sh");
        stream_cmd.args(["-c", "echo '{\"type\":\"ready\"}'; exec /bin/sleep 30"]);
        let stream_host = std::sync::Arc::new(stream::StreamHost::spawn(stream_cmd, None).unwrap());
        let serving_stream = stream_host.clone();
        let stream_task = tokio::spawn(async move {
            serving_stream.serve_with_admission(stream_listener, None).await
        });

        let mut stream_client = UnixStream::connect(&stream_socket).await.unwrap();
        let mut buf = [0u8; 64];
        let n = tokio::time::timeout(std::time::Duration::from_secs(3), stream_client.read(&mut buf))
            .await
            .expect("same-UID client should receive stream event")
            .unwrap();
        assert!(n > 0, "same-UID client should receive non-empty stream payload");
        drop(stream_client);
        stream_task.abort();
        let _ = stream_task.await;
        stream_host.terminate().await;

        // Verify UID mismatch check rejects different UIDs.
        let current = rustix::process::getuid().as_raw();
        assert!(check_peer_uid(current, current).is_ok());
        assert!(check_peer_uid(current.wrapping_add(1), current).is_err());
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
