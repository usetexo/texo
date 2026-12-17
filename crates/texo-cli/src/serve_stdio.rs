//!
//!
//!
//!
//!
//!
//!
//!
//!
//! ```text
//! ```
//!
//!
//!
//!
//!
//!
//!

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use anyhow::{Context, Result, bail};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::net::UnixStream;
use tokio::sync::{Mutex, mpsc};

use crate::serve;

use texo_proto::stdio::*;

type Out = mpsc::Sender<Vec<u8>>;

#[derive(serde::Deserialize)]
struct Req {
    op: String,
    path: String,
    #[serde(default)]
    body: Option<String>,
}

#[derive(serde::Deserialize)]
struct Open {
    path: String,
    #[serde(default)] runtime:Option<texo_proto::runtime::Attach>,
    #[serde(default)]
    args: Vec<String>,
}

pub async fn run() -> Result<()> {
    crate::layout_sync::spawn_periodic_sync();
    serve(tokio::io::stdin(), tokio::io::stdout()).await
}

///
pub async fn serve<R, W>(input: R, output: W) -> Result<()>
where
    R: tokio::io::AsyncRead + Unpin + Send + 'static,
    W: tokio::io::AsyncWrite + Unpin + Send + 'static,
{
    serve_at(input, output, texo_proto::paths::run_dir()).await
}

pub(crate) async fn serve_at<R, W>(mut input: R, output: W, run_dir: PathBuf) -> Result<()>
where
    R: tokio::io::AsyncRead + Unpin + Send + 'static,
    W: tokio::io::AsyncWrite + Unpin + Send + 'static,
{
    let (tx, rx) = mpsc::channel::<Vec<u8>>(256);
    let uploads = Arc::new(crate::agent_input_upload::Uploads::new());
    let mut tasks = tokio::task::JoinSet::new();
    tasks.spawn(async move {
        let _ = texo_io::write_queued(output, rx).await;
    });

    let streams: Arc<Mutex<HashMap<u32, mpsc::Sender<Vec<u8>>>>> =
        Arc::new(Mutex::new(HashMap::new()));

    let mut streams_tasks = tokio::task::JoinSet::new();
    let mut buf: Vec<u8> = Vec::new();
    let mut chunk = vec![0u8; 64 * 1024];
    loop {
        let n = tokio::select! {
            n = input.read(&mut chunk) => n?,
            _ = tasks.join_next() => break,
            Some(_) = streams_tasks.join_next(), if !streams_tasks.is_empty() => continue,
        };
        if n == 0 {
            break;
        }
        buf.extend_from_slice(&chunk[..n]);
        while let Some((id, tag, payload, used)) = decode(&buf)? {
            buf.drain(..used);
            dispatch(
                id,
                tag,
                payload,
                &run_dir,
                &tx,
                &streams,
                &mut streams_tasks,
                uploads.clone(),
            )
            .await;
        }
    }

    streams_tasks.abort_all();
    tasks.abort_all();
    Ok(())
}

async fn dispatch(
    id: u32,
    tag: u8,
    payload: Vec<u8>,
    run_dir: &Path,
    out: &Out,
    streams: &Arc<Mutex<HashMap<u32, mpsc::Sender<Vec<u8>>>>>,
    tasks: &mut tokio::task::JoinSet<()>,
    uploads: Arc<crate::agent_input_upload::Uploads>,
) {
    match tag {
        T_REQ => {
            let run_dir = run_dir.to_path_buf();
            let out = out.clone();
            tasks.spawn(async move {
                let (status, body) = match serde_json::from_slice::<Req>(&payload) {
                    Ok(req) if req.op=="get"&&req.path=="/runtime/v1/agent-input/capabilities"=>(200,serde_json::to_vec(&uploads.runtime_capabilities()).expect("strict input capabilities")),
                    Ok(req) if req.op=="post"&&req.path=="/runtime/v1/agent-input"=>uploads.handle_runtime(&run_dir,req.body.as_deref().unwrap_or("")).await,
                    Ok(req) if req.op == "get" && req.path == "/agent-input/capabilities" => (
                        200,
                        serde_json::to_vec(&uploads.capabilities()).expect("input capabilities"),
                    ),
                    Ok(req) if req.op == "post" && req.path == "/agent-input" => {
                        uploads
                            .handle(&run_dir, req.body.as_deref().unwrap_or(""))
                            .await
                    }
                    Ok(req) => answer(&run_dir, &req).await,
                    Err(e) => (400, format!("Failed to decode request: {e}").into_bytes()),
                };
                let mut frame = Vec::with_capacity(body.len() + 2);
                frame.extend_from_slice(&status.to_be_bytes());
                frame.extend_from_slice(&body);
                let _ = out.send(encode(id, T_RES, &frame)).await;
            });
        }
        T_OPEN => {
            let open = match serde_json::from_slice::<Open>(&payload) {
                Ok(o) => o,
                Err(e) => {
                    let _ = out
                        .send(encode(
                            id,
                            T_END,
                            format!("Failed to decode open request: {e}").as_bytes(),
                        ))
                        .await;
                    return;
                }
            };
            let (in_tx, in_rx) = mpsc::channel::<Vec<u8>>(64);
            let original_input = in_tx.downgrade();
            streams.lock().await.insert(id, in_tx);

            let run_dir = run_dir.to_path_buf();
            let out2 = out.clone();
            let streams2 = streams.clone();
            tasks.spawn(async move {
                let why =
                    match open_stream_bound(&run_dir, &open.path, &open.args, id, &out2, in_rx, open.runtime.as_ref())
                        .await
                    {
                        Ok(()) => String::new(),
                        Err(e) => format!("{e:#}"),
                    };
                let removed = {
                    let mut active = streams2.lock().await;
                    // A closed/replaced stream must not remove a newer stream with this id.
                    if original_input.upgrade().is_some_and(|original| {
                        active
                            .get(&id)
                            .is_some_and(|current| current.same_channel(&original))
                    }) {
                        active.remove(&id);
                        true
                    } else {
                        false
                    }
                };
                if removed {
                    let _ = out2.send(encode(id, T_END, why.as_bytes())).await;
                }
            });
        }
        T_DATA_IN => {
            let sender = streams.lock().await.get(&id).cloned();
            if let Some(sender) = sender {
                if sender.try_send(payload).is_err() {
                    streams.lock().await.remove(&id);
                    let _ = out
                        .send(encode(id, T_END, b"stream input queue full or closed"))
                        .await;
                }
            }
        }
        T_CLOSE => {
            streams.lock().await.remove(&id);
        }
        _ => {
            let _ = out
                .send(encode(
                    id,
                    T_END,
                    format!("Unknown frame type 0x{tag:02x}").as_bytes(),
                ))
                .await;
        }
    }
}

async fn answer(run_dir: &Path, req: &Req) -> (u16, Vec<u8>) {
    let path = req.path.as_str();
    match (req.op.as_str(), path) {
        ("get", "/remote-info") => match crate::remote::snapshot(true).await {
            Ok(info) => match serde_json::to_vec(&info) {
                Ok(body) => (200, body),
                Err(error) => (500, error.to_string().into_bytes()),
            },
            Err(error) => (500, format!("{error:#}").into_bytes()),
        },
        ("get", "/v") => match serve::version_body(run_dir).await {
            Ok(b) => (200, b),
            Err(e) => (500, format!("{e:#}").into_bytes()),
        },
        ("get", "/ping") => (200, serve::ping_body()),
        ("get", "/view") => match serve::view_body(run_dir, serve::ViewOptions::default()).await {
            Ok(b) => (200, b),
            Err(e) => (500, format!("{e:#}").into_bytes()),
        },
        ("get", p) if p.starts_with("/view?") => {
            let query = &p["/view?".len()..];
            let options = serve::ViewOptions::from_query(query);
            match serve::query_value(query, "machine") {
                Some(machine) => serve::machine_view_body(run_dir, &machine, options).await,
                None => match serve::view_body(run_dir, options).await {
                    Ok(b) => (200, b),
                    Err(e) => (500, format!("{e:#}").into_bytes()),
                },
            }
        }
        ("get", "/layout") => match serve::layout_body() {
            Ok(b) => (200, b),
            Err(e) => (500, format!("{e:#}").into_bytes()),
        },
        ("get", "/layout/live") => match serve::live_layout_body().await {
            Ok(body) => (200, body),
            Err(error) => (503, error_json(&error)),
        },
        ("get", "/m") => match serde_json::to_vec(&serve::machines(run_dir)) {
            Ok(b) => (200, b),
            Err(e) => (500, e.to_string().into_bytes()),
        },
        ("get", p) if p.starts_with("/f/") => {
            let key = &p["/f/".len()..];
            if !serve::favicon_key_ok(key) {
                return (400, b"key \xe4\xb8\x8d\xe5\xaf\xb9".to_vec());
            }
            match serve::favicon_bytes(key) {
                Ok(b) => (200, b),
                Err(_) => (404, Vec::new()),
            }
        }
        ("get", "/schedules") => crate::schedule::api::read(false).await,
        ("get", "/schedules/timer") => crate::schedule::api::read(true).await,
        ("post", "/schedules") => crate::schedule::api::write(req.body.as_deref().unwrap_or("").as_bytes()).await,
        ("post", "/settings/transaction") => serve::settings_transaction_body(req.body.as_deref().unwrap_or("").as_bytes()),
        ("get", "/settings") => serve::settings_read_body(),
        ("post", "/settings") => {
            serve::settings_patch_body(req.body.as_deref().unwrap_or("").as_bytes())
        }
        ("get", p) if p.starts_with("/fs?") => {
            let path = serve::query_value(&p["/fs?".len()..], "path").unwrap_or_default();
            serve::fs_list_body(&path)
        }
        ("get", p) if p.starts_with("/fsread?") => {
            let path = serve::query_value(&p["/fsread?".len()..], "path").unwrap_or_default();
            serve::fs_read_body(&path)
        }
        ("get", p) if p.starts_with("/fsbytes?") => {
            serve::fs_bytes_query(&p["/fsbytes?".len()..])
        }
        ("post", "/archives") => crate::archive_api::call(run_dir,req.body.as_deref().unwrap_or("").as_bytes()).await,
        ("post", "/agent-resources/probe") => crate::agent_router::probe_body(req.body.as_deref().unwrap_or("").as_bytes()).await,
        ("post", "/browser/command") => crate::browser::remote_body(req.body.as_deref().unwrap_or("").as_bytes()).await,
        ("post", "/layout/transaction") => serve::layout_transaction_body(req.body.as_deref().unwrap_or("").as_bytes()).await,
        ("post", "/layout/op") => {
            serve::layout_op_body(req.body.as_deref().unwrap_or("").as_bytes())
        }
        ("post", p) if p.starts_with("/r/") => {
            let socket = match serve::socket_for(run_dir, &p[3..]) {
                Ok(s) => s,
                Err(e) => return (400, e.to_string().into_bytes()),
            };
            match serve::ask(&socket, req.body.as_deref().unwrap_or("").as_bytes()).await {
                Ok(reply) => (200, reply.into_bytes()),
                Err(e) => (503, error_json(&e)),
            }
        }
        ("get",p) if p.starts_with("/runtime/v1/read/")=>serve::runtime_read_body(run_dir,&p["/runtime/v1/read/".len()..]).await,
        ("post",p) if p.starts_with("/runtime/v1/write/")=>serve::runtime_input_body(run_dir,&p["/runtime/v1/write/".len()..],req.body.clone().unwrap_or_default().into_bytes()).await,
        ("post", p) if p.starts_with("/w/") => {
            let body = req.body.clone().unwrap_or_default().into_bytes();
            if body.is_empty() {
                return (400, error_json_msg("body must not be empty"));
            }
            match serve::write_agent_input(run_dir, &p[3..], body).await {
                Ok(()) => (200, b"{\"res\":\"ok\"}".to_vec()),
                Err(e) => (503, serve::agent_input_error_body(&e)),
            }
        }
        _ => (404, format!("Not found: {} {}", req.op, req.path).into_bytes()),
    }
}

fn error_json(e: &anyhow::Error) -> Vec<u8> {
    error_json_msg(&format!("{e:#}"))
}

pub(crate) fn error_json_msg(msg: &str) -> Vec<u8> {
    serde_json::to_vec(&serde_json::json!({"res": "error", "message": msg}))
        .unwrap_or_else(|_| b"{\"res\":\"error\"}".to_vec())
}

///
async fn open_stream_bound(
    run_dir: &Path,
    path: &str,
    args: &[String],
    id: u32,
    out: &Out,
    input: mpsc::Receiver<Vec<u8>>,
    runtime: Option<&texo_proto::runtime::Attach>,
) -> Result<()> {
    if path == "/agent-tools" {
        return agent_tools_stream(args, id, out).await;
    }
    if path == "/b/local" {
        let upstream = UnixStream::connect(run_dir.join("broker.sock")).await?;
        return terminal(upstream, id, out, input).await;
    }
    if let Some(machine) = path.strip_prefix("/e/") {
        let socket = serve::socket_for(run_dir, machine)?;
        return until_input_closed(input, broker_events(&socket, id, out)).await;
    }
    if path.starts_with("/runtime/v1/"){anyhow::ensure!(args.is_empty(),"strict runtime streams accept no command arguments");}
    if let Some(rest)=path.strip_prefix("/runtime/v1/agent/"){
        return until_input_closed(input,async{let upstream=serve::attach_runtime(run_dir,rest,runtime,"agent_stream").await?;agent_events(upstream,id,out).await}).await;
    }
    if let Some(rest)=path.strip_prefix("/runtime/v1/terminal/"){
        let upstream=serve::attach_runtime(run_dir,rest,runtime,"terminal").await?;return terminal(upstream,id,out,input).await;
    }
    anyhow::ensure!(runtime.is_none(),"runtime metadata requires the explicit versioned stream route");
    if let Some(rest) = path.strip_prefix("/a/") {
        return until_input_closed(input, async {
            let upstream = serve::attach_bound(run_dir, rest,runtime).await?;
            agent_events(upstream, id, out).await
        })
        .await;
    }
    if let Some(rest) = path.strip_prefix("/t/") {
        let upstream = serve::attach_bound(run_dir, rest,runtime).await?;
        return terminal(upstream, id, out, input).await;
    }
    bail!("Stream not found: {path}")
}

/// Read-only event streams still need to observe CLOSE. Otherwise switching tabs
/// leaves their upstream subscriptions and outbound traffic alive until the entire
/// SSH/P2P/relay connection ends. Dropping the stream detaches, not kills, the session.
async fn until_input_closed(
    mut input: mpsc::Receiver<Vec<u8>>,
    stream: impl std::future::Future<Output = Result<()>>,
) -> Result<()> {
    tokio::select! {
        result = stream => result,
        _ = async { while input.recv().await.is_some() {} } => Ok(()),
    }
}

/// Keep checks and installations on the target machine, including their live
/// output. No shell interpolation and no fallback to the caller's machine.
async fn agent_tools_stream(args: &[String], id: u32, out: &Out) -> Result<()> {
    if args.first().map(String::as_str) != Some("agent-tools") {
        bail!("This endpoint accepts agent-tools commands only");
    }
    let mut child = tokio::process::Command::new(std::env::current_exe()?)
        .args(args)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .kill_on_drop(true)
        .spawn()?;
    let mut stdout = child.stdout.take().context("Agent command stdout is not connected")?;
    let mut stderr = child.stderr.take().context("Agent command stderr is not connected")?;
    let forward = |bytes: Vec<u8>| async move {
        out.send(encode(id, T_DATA_OUT, &bytes))
            .await
            .map_err(|_| anyhow::anyhow!("Client disconnected"))
    };
    let stdout_stream = async {
        let mut bytes = vec![0; 32 * 1024];
        loop {
            let n = stdout.read(&mut bytes).await?;
            if n == 0 {
                return Ok::<(), anyhow::Error>(());
            }
            forward(bytes[..n].to_vec()).await?;
        }
    };
    let stderr_stream = async {
        let mut bytes = vec![0; 32 * 1024];
        loop {
            let n = stderr.read(&mut bytes).await?;
            if n == 0 {
                return Ok::<(), anyhow::Error>(());
            }
            forward(bytes[..n].to_vec()).await?;
        }
    };
    tokio::try_join!(stdout_stream, stderr_stream)?;
    let status = child.wait().await?;
    if !status.success() {
        bail!("Agent command exit status: {status}");
    }
    Ok(())
}

async fn broker_events(socket: &PathBuf, id: u32, out: &Out) -> Result<()> {
    let upstream = UnixStream::connect(socket)
        .await
        .with_context(|| format!("Failed to connect to {}", socket.display()))?;
    let (read, mut write) = upstream.into_split();
    write.write_all(b"{\"req\":\"subscribe\"}\n").await?;
    write.flush().await?;

    let mut reader = BufReader::new(read);
    let mut line = String::new();
    loop {
        line.clear();
        if reader.read_line(&mut line).await? == 0 {
            return Ok(());
        }
        out.send(encode(id, T_DATA_OUT, line.trim_end().as_bytes()))
            .await
            .map_err(|_| anyhow::anyhow!("Client disconnected"))?;
    }
}

async fn agent_events(upstream: UnixStream, id: u32, out: &Out) -> Result<()> {
    use texo_proto::attach::HostFrame;

    let (mut rd, _wr) = upstream.into_split();
    let mut frames = Vec::new();
    let mut lines: Vec<u8> = Vec::new();
    let mut chunk = vec![0u8; 16 * 1024];
    loop {
        let n = rd.read(&mut chunk).await?;
        if n == 0 {
            return Ok(());
        }
        frames.extend_from_slice(&chunk[..n]);
        while let Some((frame, used)) = HostFrame::decode(&frames)? {
            frames.drain(..used);
            match frame {
                HostFrame::Output(b) | HostFrame::History(b) | HostFrame::Restore(b) => {
                    lines.extend_from_slice(&b);
                    while let Some(i) = lines.iter().position(|&c| c == b'\n') {
                        let line: Vec<u8> = lines.drain(..=i).collect();
                        let text = &line[..line.len() - 1];
                        if text.iter().all(|c| c.is_ascii_whitespace()) {
                            continue;
                        }
                        out.send(encode(id, T_DATA_OUT, text))
                            .await
                            .map_err(|_| anyhow::anyhow!("Client disconnected"))?;
                    }
                }
                HostFrame::Size { .. } | HostFrame::ShellCommandPasted(_) => {}
                HostFrame::Exited { code } => {
                    let msg = format!("{{\"event\":\"exited\",\"code\":{code}}}");
                    let _ = out.send(encode(id, T_DATA_OUT, msg.as_bytes())).await;
                    return Ok(());
                }
            }
        }
    }
}

///
///
async fn terminal(
    upstream: UnixStream,
    id: u32,
    out: &Out,
    mut input: mpsc::Receiver<Vec<u8>>,
) -> Result<()> {
    let (mut rd, mut wr) = upstream.into_split();

    let to_client = async {
        let mut chunk = vec![0u8; 32 * 1024];
        loop {
            let n = rd.read(&mut chunk).await?;
            if n == 0 {
                return Ok::<(), anyhow::Error>(());
            }
            out.send(encode(id, T_DATA_OUT, &chunk[..n]))
                .await
                .map_err(|_| anyhow::anyhow!("Client disconnected"))?;
        }
    };

    let to_host = async {
        while let Some(bytes) = input.recv().await {
            wr.write_all(&bytes).await?;
            wr.flush().await?;
        }
        Ok::<(), anyhow::Error>(())
    };

    tokio::select! {
        r = to_client => r,
        r = to_host => r,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn strict_routes_reject_missing_metadata_without_an_upstream() {
        let root=tempfile::tempdir().unwrap();let (out,mut output)=mpsc::channel(16);
        for path in ["/runtime/v1/terminal/local/a123","/runtime/v1/agent/local/a123?sync=1"]{
            let (_tx,input)=mpsc::channel(4);
            let error=open_stream_bound(root.path(),path,&[],9,&out,input,None).await.unwrap_err();
            assert!(error.to_string().contains("metadata required"));assert!(output.try_recv().is_err());
        }
        let uploads=crate::agent_input_upload::Uploads::new();assert_eq!(uploads.runtime_capabilities()["runtime_attach"],1);
        for op in ["begin","part","commit","status","cancel"]{
            let (status,_)=uploads.handle_runtime(root.path(),&serde_json::json!({"op":op}).to_string()).await;assert_eq!(status,400);
        }
        let (status,body)=serve::runtime_input_body(root.path(),"local/a123",b"{}".to_vec()).await;assert_eq!(status,409);assert_eq!(serde_json::from_slice::<serde_json::Value>(&body).unwrap()["delivery"],"not_sent");
    }

    #[tokio::test]
    async fn input_staging_capability_and_bad_requests_do_not_end_the_stdio_connection() {
        let directory = tempfile::tempdir().unwrap();
        let (server, mut client) = tokio::io::duplex(4096);
        let (read, write) = tokio::io::split(server);
        let task = tokio::spawn(serve_at(read, write, directory.path().to_path_buf()));
        for (id, request) in [
            (
                11,
                serde_json::json!({"op":"get","path":"/agent-input/capabilities"}),
            ),
            (
                12,
                serde_json::json!({"op":"post","path":"/agent-input","body":"{}"}),
            ),
            (13, serde_json::json!({"op":"get","path":"/ping"})),
        ] {
            client
                .write_all(&encode(id, T_REQ, &serde_json::to_vec(&request).unwrap()))
                .await
                .unwrap();
        }
        let mut replies = HashMap::new();
        for _ in 0..3 {
            let mut header = [0; 9];
            tokio::time::timeout(
                std::time::Duration::from_secs(2),
                client.read_exact(&mut header),
            )
            .await
            .unwrap()
            .unwrap();
            assert_eq!(header[4], T_RES);
            let mut payload =
                vec![0; u32::from_be_bytes(header[5..9].try_into().unwrap()) as usize];
            client.read_exact(&mut payload).await.unwrap();
            replies.insert(
                u32::from_be_bytes(header[..4].try_into().unwrap()),
                (
                    u16::from_be_bytes(payload[..2].try_into().unwrap()),
                    serde_json::from_slice::<serde_json::Value>(&payload[2..]).unwrap(),
                ),
            );
        }
        assert_eq!(replies[&11].0, 200);
        assert_eq!(replies[&11].1["frame_bytes"], MAX_PAYLOAD);
        assert_eq!(
            replies[&11].1["max_input_bytes"],
            texo_proto::attach::MAX_INPUT_PAYLOAD
        );
        assert_eq!(replies[&12].0, 400);
        assert_eq!(replies[&13].0, 200);
        drop(client);
        task.await.unwrap().unwrap();
    }

    #[tokio::test]
    async fn browser_stream_open_is_rejected_after_remote_browser_removal() {
        let directory = tempfile::tempdir().unwrap();
        let (server, mut client) = tokio::io::duplex(4096);
        let (read, write) = tokio::io::split(server);
        let task = tokio::spawn(serve_at(read, write, directory.path().to_path_buf()));
        client
            .write_all(&encode(
                1,
                T_OPEN,
                br#"{"path":"/browser","args":["https://example.com"]}"#,
            ))
            .await
            .unwrap();
        let mut header = [0; 9];
        tokio::time::timeout(
            std::time::Duration::from_secs(1),
            client.read_exact(&mut header),
        )
        .await
        .unwrap()
        .unwrap();
        assert_eq!(header[4], T_END);
        let mut body = vec![0; u32::from_be_bytes(header[5..].try_into().unwrap()) as usize];
        client.read_exact(&mut body).await.unwrap();
        assert!(String::from_utf8(body).unwrap().contains("Stream not found: /browser"));
        drop(client);
        task.await.unwrap().unwrap();
    }

    #[tokio::test]
    async fn closing_an_event_stream_unsubscribes_without_closing_the_connection() {
        use std::time::Duration;
        use tokio::net::UnixListener;
        let dir = tempfile::tempdir().unwrap();
        let listener = UnixListener::bind(dir.path().join("broker.sock")).unwrap();
        let (transport, mut client) = tokio::io::duplex(1024);
        let (rd, wr) = tokio::io::split(transport);
        let server = tokio::spawn(serve_at(rd, wr, dir.path().to_path_buf()));
        client
            .write_all(&encode(11, T_OPEN, br#"{"path":"/e/local"}"#))
            .await
            .unwrap();
        let (events, _) = listener.accept().await.unwrap();
        let mut events = BufReader::new(events);
        let mut request = String::new();
        events.read_line(&mut request).await.unwrap();
        assert!(request.contains("subscribe"));
        // Another stream must survive closing this subscription.
        client
            .write_all(&encode(22, T_OPEN, br#"{"path":"/b/local"}"#))
            .await
            .unwrap();
        let (mut active, _) = listener.accept().await.unwrap();
        client.write_all(&encode(11, T_CLOSE, &[])).await.unwrap();
        let mut byte = [0u8; 1];
        let closed = tokio::time::timeout(Duration::from_secs(1), events.read(&mut byte)).await;
        // Always clean up the test's task, including the failing pre-fix case.
        client
            .write_all(&encode(22, T_DATA_IN, b"x"))
            .await
            .unwrap();
        active.read_exact(&mut byte).await.unwrap();
        assert_eq!(&byte, b"x");
        drop(client);
        server.await.unwrap().unwrap();
        assert_eq!(
            closed
                .expect("closed tab left a live broker subscription")
                .unwrap(),
            0
        );
    }

    #[tokio::test]
    async fn replacing_an_event_stream_keeps_the_new_stream_with_the_same_id() {
        use std::time::Duration;
        use tokio::net::UnixListener;
        tokio::time::timeout(Duration::from_secs(5), async {
            let dir = tempfile::tempdir().unwrap();
            let listener = UnixListener::bind(dir.path().join("broker.sock")).unwrap();
            let (transport, mut client) = tokio::io::duplex(1024);
            let (rd, wr) = tokio::io::split(transport);
            let server = tokio::spawn(serve_at(rd, wr, dir.path().to_path_buf()));
            client
                .write_all(&encode(11, T_OPEN, br#"{"path":"/e/local"}"#))
                .await
                .unwrap();
            let (old, _) = listener.accept().await.unwrap();
            let mut old = BufReader::new(old);
            let mut request = String::new();
            old.read_line(&mut request).await.unwrap();
            client
                .write_all(&encode(11, T_OPEN, br#"{"path":"/b/local"}"#))
                .await
                .unwrap();
            let (mut new, _) = listener.accept().await.unwrap();
            let mut byte = [0u8; 1];
            assert_eq!(old.read(&mut byte).await.unwrap(), 0);
            client
                .write_all(&encode(11, T_DATA_IN, b"x"))
                .await
                .unwrap();
            new.read_exact(&mut byte).await.unwrap();
            assert_eq!(&byte, b"x");
            drop(client);
            server.await.unwrap().unwrap();
        })
        .await
        .unwrap();
    }

    #[tokio::test]
    async fn closing_a_read_only_agent_stream_drops_its_upstream_socket() {
        use std::time::Duration;
        let (upstream, mut host) = UnixStream::pair().unwrap();
        let (input, receive) = mpsc::channel(1);
        let (out, _frames) = mpsc::channel(1);
        let task = tokio::spawn(async move {
            until_input_closed(receive, agent_events(upstream, 1, &out)).await
        });
        drop(input);
        tokio::time::timeout(Duration::from_secs(1), task)
            .await
            .unwrap()
            .unwrap()
            .unwrap();
        let mut byte = [0u8; 1];
        assert_eq!(host.read(&mut byte).await.unwrap(), 0);
    }

    #[tokio::test]
    async fn raw_broker_streams_preserve_bytes_and_close_on_ssh_eof() {
        use std::time::Duration;
        use tokio::net::UnixListener;
        tokio::time::timeout(Duration::from_secs(5), async {
            let dir = std::env::temp_dir().join(format!("texo-raw-{}", std::process::id()));
            std::fs::create_dir_all(&dir).unwrap();
            let path = dir.join("broker.sock");
            let _ = std::fs::remove_file(&path);
            let listener = UnixListener::bind(&path).unwrap();
            let (ssh, mut client) = tokio::io::duplex(128);
            let (rd, wr) = tokio::io::split(ssh);
            let server = tokio::spawn(serve_at(rd, wr, dir.clone()));
            client
                .write_all(&encode(11, T_OPEN, br#"{"path":"/b/local"}"#))
                .await
                .unwrap();
            let (mut a, _) = listener.accept().await.unwrap();
            client
                .write_all(&encode(22, T_OPEN, br#"{"path":"/b/local"}"#))
                .await
                .unwrap();
            let (mut b, _) = listener.accept().await.unwrap();
            client
                .write_all(&encode(11, T_DATA_IN, b"hello\n\0\xff"))
                .await
                .unwrap();
            client
                .write_all(&encode(22, T_DATA_IN, b"B\0"))
                .await
                .unwrap();
            let mut buf = [0; 8];
            a.read_exact(&mut buf).await.unwrap();
            assert_eq!(&buf, b"hello\n\0\xff");
            b.read_exact(&mut buf[..2]).await.unwrap();
            assert_eq!(&buf[..2], b"B\0");
            b.write_all(b"\xffreply\n").await.unwrap();
            let mut header = [0; 9];
            client.read_exact(&mut header).await.unwrap();
            assert_eq!(u32::from_be_bytes(header[..4].try_into().unwrap()), 22);
            assert_eq!(header[4], T_DATA_OUT);
            assert_eq!(u32::from_be_bytes(header[5..].try_into().unwrap()), 7);
            client.read_exact(&mut buf[..7]).await.unwrap();
            assert_eq!(&buf[..7], b"\xffreply\n");
            client.write_all(&encode(11, T_CLOSE, &[])).await.unwrap();
            assert_eq!(a.read(&mut buf).await.unwrap(), 0);
            drop(client);
            server.await.unwrap().unwrap();
            assert_eq!(b.read(&mut buf).await.unwrap(), 0);
            let _ = std::fs::remove_dir_all(dir);
        })
        .await
        .unwrap();
    }

    #[test]
    fn a_frame_round_trips() {
        let bytes = encode(7, T_DATA_OUT, b"hello");
        let (id, tag, payload, used) = decode(&bytes).unwrap().unwrap();
        assert_eq!(
            (id, tag, payload.as_slice()),
            (7, T_DATA_OUT, b"hello".as_slice())
        );
        assert_eq!(used, bytes.len());
    }

    #[test]
    fn a_partial_frame_asks_for_more_instead_of_failing() {
        let bytes = encode(1, T_REQ, b"{\"op\":\"get\",\"path\":\"/v\"}");
        for cut in 0..bytes.len() {
            assert!(
                decode(&bytes[..cut]).unwrap().is_none(),
                "截断到 {cut} 字节时不该解出帧"
            );
        }
    }

    #[test]
    fn several_frames_come_out_one_by_one() {
        let mut stream = Vec::new();
        stream.extend_from_slice(&encode(1, T_REQ, b"a"));
        stream.extend_from_slice(&encode(2, T_OPEN, b"bb"));
        stream.extend_from_slice(&encode(2, T_DATA_IN, b"ccc"));
        let mut rest = &stream[..];
        let mut got = Vec::new();
        while let Some((id, tag, payload, used)) = decode(rest).unwrap() {
            got.push((id, tag, payload.len()));
            rest = &rest[used..];
        }
        assert!(rest.is_empty());
        assert_eq!(got, vec![(1, T_REQ, 1), (2, T_OPEN, 2), (2, T_DATA_IN, 3)]);
    }

    #[test]
    fn a_bogus_length_is_refused_before_we_allocate() {
        let mut bytes = 9u32.to_be_bytes().to_vec();
        bytes.push(T_DATA_IN);
        bytes.extend_from_slice(&u32::MAX.to_be_bytes());
        assert!(decode(&bytes).is_err());
    }

    #[test]
    fn the_two_directions_do_not_share_tag_numbers() {
        let client = [T_REQ, T_OPEN, T_DATA_IN, T_CLOSE];
        let server = [T_RES, T_DATA_OUT, T_END];
        for c in client {
            assert!(!server.contains(&c), "tag 0x{c:02x} 两边都用了");
        }
    }

    #[test]
    fn stdio_advertises_the_same_feature_table_as_http() {
        assert!(serve::SERVE_FEATURES.contains(&"stdio"));
        assert!(serve::SERVE_FEATURES.contains(&"terminal"));
    }

    #[tokio::test]
    async fn an_unknown_path_is_a_404_not_a_hang() {
        let (status, _) = answer(
            Path::new("/tmp"),
            &Req {
                op: "get".into(),
                path: "/nope".into(),
                body: None,
            },
        )
        .await;
        assert_eq!(status, 404);
    }

    ///
    #[tokio::test]
    async fn a_percent_encoded_path_is_decoded_on_stdio_too() {
        let dir = std::env::temp_dir().join(format!("texo-stdio-fs-{}", std::process::id()));
        std::fs::create_dir_all(dir.join("带 空格的 目录")).unwrap();
        let encoded: String = dir
            .to_string_lossy()
            .bytes()
            .flat_map(|b| {
                if b.is_ascii_alphanumeric() || b"-_.~".contains(&b) {
                    vec![b as char]
                } else {
                    format!("%{b:02X}").chars().collect()
                }
            })
            .collect();

        let (status, out) = answer(
            Path::new("/tmp"),
            &Req {
                op: "get".into(),
                path: format!("/fs?path={encoded}"),
                body: None,
            },
        )
        .await;
        assert_eq!(status, 200, "{}", String::from_utf8_lossy(&out));
        let v: serde_json::Value = serde_json::from_slice(&out).unwrap();
        let real = std::fs::canonicalize(&dir).unwrap();
        assert_eq!(v["path"], real.to_string_lossy().as_ref());
        let names: Vec<&str> = v["entries"]
            .as_array()
            .unwrap()
            .iter()
            .map(|e| e["name"].as_str().unwrap())
            .collect();
        assert!(names.contains(&"带 空格的 目录"), "{names:?}");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn ping_is_answered_on_stdio_too() {
        let (status, out) = answer(
            Path::new("/nonexistent/texo-run"),
            &Req {
                op: "get".into(),
                path: "/ping".into(),
                body: None,
            },
        )
        .await;
        assert_eq!(status, 200);
        let v: serde_json::Value = serde_json::from_slice(&out).unwrap();
        assert_eq!(v["serve"], texo_proto::BUILD_SHA);
        assert!(serve::SERVE_FEATURES.contains(&"ping"));
    }

    #[tokio::test]
    async fn a_traversing_favicon_key_is_refused_on_stdio_too() {
        for bad in ["../../etc/passwd", "a/b", "..", ""] {
            let (status, _) = answer(
                Path::new("/tmp"),
                &Req {
                    op: "get".into(),
                    path: format!("/f/{bad}"),
                    body: None,
                },
            )
            .await;
            assert_eq!(status, 400, "{bad} 该被挡住");
        }
    }
}
