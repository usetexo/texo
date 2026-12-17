//!
//!

use std::os::fd::{AsFd, BorrowedFd};
use std::path::PathBuf;

use anyhow::{Context, Result, bail};
use texo_proto::attach::{ClientFrame, HostFrame};
use rustix::termios::{self, OptionalActions, Termios};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::UnixStream;
use tokio::signal::unix::{SignalKind, signal};

const DETACH_KEY: u8 = 0x1c;

pub struct Options {
    pub id_prefix: String,
    pub detach_key: bool,
    pub remote: Option<String>,
}

pub async fn run(opts: Options) -> Result<()> {
    let stream = match &opts.remote {
        Some(remote) => connect_via_remote(remote, &opts.id_prefix).await?,
        None => {
            let socket = resolve_socket(&opts.id_prefix)?;
            UnixStream::connect(&socket)
                .await
                .with_context(|| format!("Cannot connect to {}", socket.display()))?
        }
    };

    run_stream(stream, opts.detach_key).await
}

pub(crate) async fn run_socket(path: &std::path::Path) -> Result<()> {
    run_stream(UnixStream::connect(path).await?, true).await
}

async fn run_stream(stream: UnixStream, detach_key: bool) -> Result<()> {
    let stdin = std::io::stdin();
    if !termios::isatty(stdin.as_fd()) {
        bail!("texo attach requires a terminal");
    }

    let _raw = RawMode::enter(stdin.as_fd())?;

    let code = pump(stream, stdin.as_fd(), detach_key).await?;
    drop(_raw);

    if let Some(code) = code {
        std::process::exit(code);
    }
    Ok(())
}

///
///
async fn pump(stream: UnixStream, tty: BorrowedFd<'_>, detach_key: bool) -> Result<Option<i32>> {
    let (mut rd, mut wr) = stream.into_split();

    if let Ok(ws) = termios::tcgetwinsize(tty) {
        send(
            &mut wr,
            ClientFrame::Resize {
                cols: ws.ws_col,
                rows: ws.ws_row,
            },
        )
        .await?;
    }

    tokio::select! {
        result = host_to_screen(&mut rd) => result,
        result = keys_to_host(&mut wr, tty, detach_key) => result,
    }
}

async fn host_to_screen(rd: &mut tokio::net::unix::OwnedReadHalf) -> Result<Option<i32>> {
    let mut stdout = tokio::io::stdout();
    let mut pending = Vec::new();
    let mut buf = vec![0u8; 64 * 1024];

    loop {
        let n = rd.read(&mut buf).await.context("Failed to read session-host")?;
        if n == 0 {
            return Ok(None);
        }
        pending.extend_from_slice(&buf[..n]);
        if let Some(code) = drain_host(&mut pending, &mut stdout).await? {
            return Ok(Some(code));
        }
    }
}

async fn keys_to_host(
    wr: &mut tokio::net::unix::OwnedWriteHalf,
    tty: BorrowedFd<'_>,
    detach_key: bool,
) -> Result<Option<i32>> {
    let mut stdin = tokio::io::stdin();
    let mut winch = signal(SignalKind::window_change()).context("Failed to install SIGWINCH handler")?;
    let mut buf = vec![0u8; 4096];

    loop {
        tokio::select! {
            read = stdin.read(&mut buf) => {
                let n = read.context("Failed to read stdin")?;
                if n == 0 {
                    return Ok(None);
                }
                let bytes = &buf[..n];
                if detach_key && let Some(upto) = bytes.iter().position(|b| *b == DETACH_KEY) {
                    if upto > 0 {
                        send(wr, ClientFrame::Input(bytes[..upto].to_vec())).await?;
                    }
                    send(wr, ClientFrame::Detach).await?;
                    let _ = wr.flush().await;
                    return Ok(None);
                }
                send(wr, ClientFrame::Input(bytes.to_vec())).await?;
            }
            _ = winch.recv() => {
                if let Ok(ws) = termios::tcgetwinsize(tty) {
                    send(wr, ClientFrame::Resize { cols: ws.ws_col, rows: ws.ws_row }).await?;
                }
            }
        }
    }
}

async fn drain_host(
    buf: &mut Vec<u8>,
    stdout: &mut tokio::io::Stdout,
) -> Result<Option<i32>> {
    let mut consumed = 0;
    let mut exit = None;
    while let Some((frame, n)) = HostFrame::decode(&buf[consumed..])? {
        consumed += n;
        match frame {
            HostFrame::Output(bytes) | HostFrame::Restore(bytes) | HostFrame::History(bytes) => {
                stdout.write_all(&bytes).await.context("Failed to write stdout")?;
            }
            HostFrame::Size { .. } | HostFrame::ShellCommandPasted(_) => {}
            HostFrame::Exited { code } => {
                exit = Some(code);
                break;
            }
        }
    }
    buf.drain(..consumed);
    stdout.flush().await.context("Failed to flush stdout")?;
    Ok(exit)
}

async fn send(wr: &mut tokio::net::unix::OwnedWriteHalf, frame: ClientFrame) -> Result<()> {
    wr.write_all(&frame.to_bytes())
        .await
        .context("Failed to write session-host")
}

///
///
pub(crate) async fn connect_via_remote(remote: &str, prefix: &str) -> Result<UnixStream> {
    use texo_proto::broker::{Envelope, Request, Resolved, Response, resolve_prefix};

    let mut client = crate::client::Client::connect_remote(remote).await?;
    let Response::Sessions { sessions } = client.request(Request::ListSessions { include_archived: true }).await? else {
        bail!("Remote broker returned an unexpected response");
    };
    let id = match resolve_prefix(&sessions, prefix) {
        Resolved::One(s) => s.id.clone(),
        Resolved::None => bail!("No session on remote {remote} has an ID starting with {prefix:?}"),
        Resolved::Ambiguous(hits) => {
            let ids: Vec<String> = hits.iter().map(|s| s.id.to_string()).collect();
            bail!("{prefix:?} matches multiple sessions; enter more characters: {}", ids.join(" "))
        }
    };

    let socket = texo_proto::paths::remote_socket(remote);
    let mut stream = UnixStream::connect(&socket)
        .await
        .with_context(|| format!("Cannot connect to {}", socket.display()))?;
    let line = serde_json::to_string(&Envelope::new(1, Request::AttachSession { session: id,runtime:None }))
        .context("Failed to serialize attach request")?;
    stream
        .write_all(format!("{line}\n").as_bytes())
        .await
        .context("Failed to write remote broker")?;

    let reply = read_line(&mut stream).await?;
    let envelope: Envelope<Response> =
        serde_json::from_str(&reply).with_context(|| format!("Failed to parse response: {reply}"))?;
    match envelope.body {
        Response::Ok => Ok(stream),
        Response::Error { message } => bail!("{message}"),
        other => bail!("Remote broker returned an unexpected response: {other:?}"),
    }
}

async fn read_line(stream: &mut UnixStream) -> Result<String> {
    let mut line = Vec::new();
    let mut byte = [0u8; 1];
    loop {
        let n = stream.read(&mut byte).await.context("Failed to read remote broker")?;
        if n == 0 {
            bail!("Remote broker disconnected");
        }
        if byte[0] == b'\n' {
            return String::from_utf8(line).context("Response is not UTF-8");
        }
        line.push(byte[0]);
        if line.len() > 64 * 1024 {
            bail!("Remote broker response is too large");
        }
    }
}

///
fn resolve_socket(prefix: &str) -> Result<PathBuf> {
    if prefix.is_empty() {
        bail!("A session ID is required");
    }
    let prefix = prefix.to_ascii_lowercase();
    let mut hits: Vec<crate::discover::Live> = crate::discover::live_sessions()
        .into_iter()
        .filter(|s| s.id.starts_with(&prefix))
        .collect();

    match hits.len() {
        0 => bail!("No session has an ID starting with {prefix:?}"),
        1 => Ok(hits.remove(0).socket),
        _ => {
            let ids: Vec<&str> = hits.iter().map(|s| s.id.as_str()).collect();
            bail!("{prefix:?} matches multiple sessions; enter more characters: {}", ids.join(" "))
        }
    }
}

struct RawMode<'a> {
    fd: BorrowedFd<'a>,
    original: Termios,
}

impl<'a> RawMode<'a> {
    fn enter(fd: BorrowedFd<'a>) -> Result<Self> {
        let original = termios::tcgetattr(fd).context("Failed to read terminal attributes")?;
        let mut raw = original.clone();
        raw.make_raw();
        termios::tcsetattr(fd, OptionalActions::Now, &raw).context("Failed to set raw mode")?;
        Ok(Self { fd, original })
    }
}

impl Drop for RawMode<'_> {
    fn drop(&mut self) {
        let _ = termios::tcsetattr(self.fd, OptionalActions::Now, &self.original);
    }
}
