//! Bounded LSP-style Content-Length JSON-RPC, including server requests.
use anyhow::{Context, Result, bail};
use serde_json::{Value, json};
use std::{
    collections::BTreeMap, os::unix::process::CommandExt, path::Path, process::Stdio,
    time::Duration,
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt, BufReader},
    process::{Child, ChildStdin, ChildStdout},
};
pub struct Process {
    child: Child,
    _group: crate::tools::ProcessGroup,
    input: ChildStdin,
    output: BufReader<ChildStdout>,
    next: u64,
    pub pending: bool,
    pub diagnostics: BTreeMap<String, Value>,
    _sandbox: crate::sandbox::Prepared,
}
impl Process {
    pub fn start(
        root: &Path,
        program: &str,
        args: &[String],
        sandbox: &crate::config::Sandbox,
    ) -> Result<Self> {
        let mut prepared = crate::sandbox::prepare(root, program, args, sandbox)?;
        let cmd = &mut prepared.command;
        cmd.stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true);
        cmd.as_std_mut().process_group(0);
        let mut child = cmd
            .spawn()
            .context("Cannot start configured language server")?;
        crate::trace::stderr(child.stderr.take().unwrap(), "lsp")?;
        Ok(Self {
            _group: crate::tools::ProcessGroup(child.id().context("Missing server PID")?),
            input: child.stdin.take().unwrap(),
            output: BufReader::new(child.stdout.take().unwrap()),
            child,
            next: 1,
            pending: false,
            diagnostics: BTreeMap::new(),
            _sandbox: prepared,
        })
    }
    async fn send(&mut self, value: Value) -> Result<()> {
        crate::trace::rpc("lsp_send", &value)?;
        let bytes = serde_json::to_vec(&value)?;
        self.input
            .write_all(format!("Content-Length: {}\r\n\r\n", bytes.len()).as_bytes())
            .await?;
        self.input.write_all(&bytes).await?;
        self.input.flush().await?;
        Ok(())
    }
    pub async fn notify(&mut self, method: &str, params: Value) -> Result<()> {
        self.send(json!({"jsonrpc":"2.0","method":method,"params":params}))
            .await
    }
    async fn read(&mut self) -> Result<Value> {
        let mut length = None;
        for _ in 0..16 {
            let line = crate::mcp::line(&mut self.output, 8192)
                .await?
                .context("Language server closed output")?;
            if line.trim().is_empty() {
                let len: usize = length.context("Missing Content-Length")?;
                if len > 4 * 1024 * 1024 {
                    bail!("Language server response too large");
                }
                let mut bytes = vec![0; len];
                self.output.read_exact(&mut bytes).await?;
                let value = serde_json::from_slice(&bytes)?;
                crate::trace::rpc("lsp_receive", &value)?;
                return Ok(value);
            }
            if let Some((key, value)) = line.split_once(':')
                && key.eq_ignore_ascii_case("Content-Length")
            {
                if length.is_some() {
                    bail!("Duplicate Content-Length");
                }
                length = Some(value.trim().parse::<usize>()?);
            }
        }
        bail!("Too many language server headers")
    }
    pub async fn request(&mut self, method: &str, params: Value) -> Result<Value> {
        let id = self.next;
        self.next += 1;
        self.pending = true;
        // Dropping a cancelled request destroys the subprocess immediately.
        let mut guard = Kill(self.child.id());
        let result = tokio::time::timeout(Duration::from_secs(30), async {
            self.send(json!({"jsonrpc":"2.0","id":id,"method":method,"params":params})).await?;
            for _ in 0..2000 {
                let message=self.read().await?;
                if message["jsonrpc"] != "2.0" { bail!("Invalid language server JSON-RPC"); }
                if message.get("method").is_some() {
                    if message["method"] == "textDocument/publishDiagnostics" && let Some(uri)=message["params"]["uri"].as_str() {
                        self.diagnostics.insert(uri.into(),message["params"]["diagnostics"].clone());
                    }
                    if let Some(request_id)=message.get("id") {
                        let response=match message["method"].as_str() {
                            Some("workspace/configuration") => json!({"jsonrpc":"2.0","id":request_id,"result":message["params"]["items"].as_array().map(|items|vec![Value::Null;items.len()]).unwrap_or_default()}),
                            Some("client/registerCapability" | "window/workDoneProgress/create") => json!({"jsonrpc":"2.0","id":request_id,"result":null}),
                            Some("workspace/applyEdit") => json!({"jsonrpc":"2.0","id":request_id,"result":{"applied":false,"failureReason":"Edits require texo agent file approval"}}),
                            _ => json!({"jsonrpc":"2.0","id":request_id,"error":{"code":-32601,"message":"Client method not supported"}}),
                        };
                        self.send(response).await?;
                    }
                } else if message["id"] == id {
                    if message.get("error").is_some() { bail!("Language server rejected method {method}"); }
                    return message.get("result").cloned().context("Missing language server result");
                } else { bail!("Language server response ID mismatch"); }
            }
            bail!("Too many language server notifications")
        }).await.context("Language server request timed out")?;
        if result.is_ok() {
            self.pending = false;
            guard.0 = None;
        }
        result
    }
}
struct Kill(Option<u32>);
impl Drop for Kill {
    fn drop(&mut self) {
        if let Some(pid) = self.0 {
            unsafe {
                libc::kill(-(pid as i32), libc::SIGKILL);
            }
        }
    }
}
impl Drop for Process {
    fn drop(&mut self) {
        let _ = self.child.start_kill();
    }
}
