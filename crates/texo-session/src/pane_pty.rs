//! Inside a managed tmux pane, consume status before tmux interprets the bytes.
//! The relay and the foreground program survive an outer session-host restart together.
use anyhow::Result;
use texo_proto::SessionId;
use portable_pty::{CommandBuilder, PtySize, native_pty_system};
use rustix::termios;
use std::{
    io::{self, Read, Write},
    sync::{Arc, Mutex},
    thread,
};
use tokio::signal::unix::{SignalKind, signal};

struct Raw(termios::Termios);
impl Drop for Raw {
    fn drop(&mut self) {
        let _ = termios::tcsetattr(io::stdin(), termios::OptionalActions::Now, &self.0);
    }
}

fn size() -> Result<PtySize> {
    let w = termios::tcgetwinsize(io::stdin())?;
    Ok(PtySize {
        rows: w.ws_row,
        cols: w.ws_col,
        pixel_width: w.ws_xpixel,
        pixel_height: w.ws_ypixel,
    })
}

pub async fn run(argv: &[String], mut prompt: Option<String>) -> Result<i32> {
    if let Some(s) = &prompt {
        anyhow::ensure!(
            !s.chars()
                .any(|c| c.is_control() && !matches!(c, '\n' | '\t' | '\r')),
            "Initial message contains terminal control characters"
        );
    }
    let mut resize = signal(SignalKind::window_change())?;
    let tx = std::env::var("TEXO_SESSION")
        .ok()
        .map(|id| crate::report::spawn(SessionId::from_raw(id)));
    let pair = native_pty_system().openpty(size()?)?;
    anyhow::ensure!(!argv.is_empty(), "missing pane command");
    let argv = crate::agent_shell::argv(argv, false);
    let mut command = CommandBuilder::new(&argv[0]);
    command.cwd(std::env::current_dir()?);
    command.args(&argv[1..]);
    let mut child = pair.slave.spawn_command(command)?;
    drop(pair.slave);
    let pid = child.process_id().map(|p| p as i32);
    let original = termios::tcgetattr(io::stdin())?;
    let mut raw = original.clone();
    raw.make_raw();
    termios::tcsetattr(io::stdin(), termios::OptionalActions::Now, &raw)?;
    let _raw = Raw(original);

    let writer = Arc::new(Mutex::new(pair.master.take_writer()?));
    let mut reader = pair.master.try_clone_reader()?;
    let input = writer.clone();
    thread::spawn(move || {
        let mut buf = [0; 8192];
        let mut stdin = io::stdin().lock();
        while let Ok(n) = stdin.read(&mut buf) {
            if n == 0 || input.lock().unwrap().write_all(&buf[..n]).is_err() {
                break;
            }
        }
    });
    let reports = tx.clone();
    let (drained, eof) = tokio::sync::oneshot::channel();
    thread::spawn(move || -> io::Result<()> {
        let mut scanner = crate::shell::TerminalScanner::default();
        let mut buf = [0; 16384];
        let mut visible = Vec::new();
        let mut stdout = io::stdout().lock();
        loop {
            let n = match reader.read(&mut buf) {
                Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
                Ok(0) | Err(_) => break,
                Ok(n) => n,
            };
            visible.clear();
            scanner.process(
                &buf[..n],
                &mut visible,
                |event| {
                    if matches!(
                        event,
                        crate::shell::ShellEvent::Program {
                            active: true,
                            root_idle: true,
                            state: texo_proto::SessionState::Idle, ..
                        }
                    ) && let Some(text) = prompt.take()
                    {
                        // Kimi interprets a leading ! or / as a local command even when pasted.
                        let text = if text.trim_start().starts_with(['!', '/']) {
                            format!("User request:\n{text}")
                        } else {
                            text
                        };
                        let mut input = writer.lock().unwrap();
                        let _ = write!(input, "\x1b[200~{text}\x1b[201~\r");
                    }
                    if let Some(tx) = &reports {
                        let _ = tx.send(crate::report::Update::State(event));
                    }
                },
                || {
                    let _ = writer
                        .lock()
                        .unwrap()
                        .write_all(crate::program_status::REPLY);
                },
            );
            stdout.write_all(&visible)?;
            stdout.flush()?;
        }
        visible.clear();
        if let Some(tx) = &reports && scanner.reported_program() {
            if let Some(event) = scanner.process_exit() {
                let _ = tx.send(crate::report::Update::State(event));
            }
            crate::report::flush_program(tx);
        }
        scanner.finish(&mut visible);
        stdout.write_all(&visible)?;
        stdout.flush()?;
        let _ = drained.send(());
        Ok(())
    });
    let mut wait = tokio::task::spawn_blocking(move || child.wait());
    let mut tick = tokio::time::interval(crate::foreground::POLL_INTERVAL);
    let mut last = crate::host::Foreground::default();
    loop {
        tokio::select! {
            r = &mut wait => {
                let code = r??.exit_code() as i32;
                let _ = tokio::time::timeout(std::time::Duration::from_millis(500), eof).await;
                return Ok(code);
            }
            _ = resize.recv() => pair.master.resize(size()?)?,
            _ = tick.tick() => {
                let program = pair.master.process_group_leader().and_then(crate::foreground::program_name);
                let cwd = pid.and_then(crate::foreground::cwd);
                if let Some(tx) = &tx && program != last.program { let _ = tx.send(crate::report::Update::Foreground(program.clone())); }
                if let Some(tx) = &tx && let Some(dir) = &cwd && cwd != last.cwd { let _ = tx.send(crate::report::Update::Cwd(dir.clone())); }
                last = crate::host::Foreground { program, cwd };
            }
        }
    }
}
