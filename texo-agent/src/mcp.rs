//! MCP 2025-11-25 stdio client. Sessions persist across calls. Interrupted requests
//! invalidate the connection; an uncertain operation is never automatically retried.
use crate::{
    config::{McpConfig, Sandbox},
    protocol::Call,
    tools::ProcessGroup,
};
use anyhow::{Context, Result, bail};
use serde_json::{Value, json};
use std::os::unix::process::CommandExt;
use std::sync::Arc;
use std::{collections::BTreeMap, path::Path, process::Stdio, time::Duration};
use tokio::sync::Mutex;
use tokio::{
    io::{AsyncBufRead, AsyncBufReadExt, AsyncWriteExt, BufReader},
    process::{Child, ChildStdin, ChildStdout},
};

#[derive(Clone)]
pub struct RemoteTool {
    pub server: String,
    pub name: String,
    pub definition: Value,
}
#[derive(Clone, Default)]
pub struct Catalog {
    pub tools: BTreeMap<String, RemoteTool>,
    configs: BTreeMap<String, McpConfig>,
    sandbox: Sandbox,
    clients: BTreeMap<String, Arc<Mutex<Option<Client>>>>,
}
struct DiscoveredServer {
    tools: Vec<(String, String, Value)>,
    client: Arc<Mutex<Option<Client>>>,
}
impl Catalog {
    async fn discover_server(
        root: &Path,
        config: &McpConfig,
        sandbox: &Sandbox,
    ) -> Result<DiscoveredServer> {
        let mut process = Client::start(root, config, sandbox).await?;
        let mut tools = Vec::new();
        let mut cursor = None;
        for page in 0..20 {
            if process.capabilities().get("tools").is_none()
                && process
                    .capabilities()
                    .as_object()
                    .is_some_and(|v| !v.is_empty())
            {
                break;
            }
            let params = cursor
                .as_ref()
                .map(|v| json!({"cursor":v}))
                .unwrap_or(json!({}));
            let result = process.request("tools/list", params).await?;
            for tool in result["tools"]
                .as_array()
                .context("MCP tools/list missing tools")?
            {
                let name = tool["name"].as_str().context("MCP tool missing name")?;
                let parameters = &tool["inputSchema"];
                if parameters["type"] != "object" {
                    bail!("MCP tool inputSchema must be an object");
                }
                let description = tool["description"].as_str().unwrap_or("");
                tools.push((
                    name.to_owned(),
                    description.to_owned(),
                    parameters.clone(),
                ));
            }
            cursor = result["nextCursor"].as_str().map(str::to_owned);
            if cursor.is_none() {
                break;
            }
            if page == 19 {
                bail!("MCP pagination limit exceeded");
            }
        }
        Ok(DiscoveredServer {
            tools,
            client: Arc::new(Mutex::new(Some(process))),
        })
    }
    pub async fn discover(
        root: &Path,
        configs: &BTreeMap<String, McpConfig>,
        sandbox: &Sandbox,
    ) -> Result<Self> {
        let mut catalog = Self {
            tools: BTreeMap::new(),
            configs: configs.clone(),
            sandbox: sandbox.clone(),
            clients: BTreeMap::new(),
        };
        if configs.is_empty() {
            return Ok(catalog);
        }
        for server in configs.keys() {
            if !valid_name(server) {
                bail!(
                    "MCP server name must use ASCII letters, digits or underscores (1–24 characters)"
                );
            }
        }
        let trace = crate::trace::CURRENT.try_with(Clone::clone).ok();
        let mut set = tokio::task::JoinSet::new();
        for (server, config) in configs {
            let root = root.to_path_buf();
            let server = server.clone();
            let config = config.clone();
            let sandbox = sandbox.clone();
            let trace = trace.clone();
            set.spawn(async move {
                let fut = Self::discover_server(&root, &config, &sandbox);
                let result = match trace {
                    Some(trace) => crate::trace::CURRENT.scope(trace, fut).await,
                    None => fut.await,
                };
                result.map(|discovered| (server, discovered))
            });
        }
        let mut discovered = BTreeMap::new();
        while let Some(joined) = set.join_next().await {
            let (server, entry) = joined.context("MCP discovery task failed")??;
            discovered.insert(server, entry);
        }
        for (server, entry) in discovered {
            for (name, description, parameters) in entry.tools {
                // Names sent to model endpoints must satisfy the common function-name grammar.
                let wire = format!("mcp_{server}_{}", catalog.tools.len());
                catalog.tools.insert(wire.clone(), RemoteTool {
                    server: server.clone(), name: name.clone(),
                    definition: json!({"type":"function","function":{"name":wire,"description":format!("MCP {server}/{name}: {description}"),"parameters":parameters}}),
                });
                if catalog.tools.len() > 200 {
                    bail!("More than 200 MCP tools; configure fewer servers");
                }
            }
            catalog.clients.insert(server, entry.client);
        }
        Ok(catalog)
    }
    pub async fn content(&self, root: &Path, arguments: &Value) -> Result<Value> {
        let server = arguments["server"].as_str().context("Missing MCP server")?;
        let method = match arguments["action"].as_str().context("Missing action")? {
            "resources" => "resources/list",
            "templates" => "resources/templates/list",
            "read" => "resources/read",
            "prompts" => "prompts/list",
            "prompt" => "prompts/get",
            _ => bail!("Invalid MCP content action"),
        };
        let mut params = json!({});
        if method == "resources/read" {
            params["uri"] = arguments["uri"]
                .as_str()
                .context("Missing resource URI")?
                .into();
        }
        if method == "prompts/get" {
            params["name"] = arguments["name"]
                .as_str()
                .context("Missing prompt name")?
                .into();
            params["arguments"] = arguments.get("arguments").cloned().unwrap_or(json!({}));
        }
        if let Some(cursor) = arguments.get("cursor") {
            params["cursor"] = cursor.clone();
        }
        let mut slot = self
            .clients
            .get(server)
            .context("Unknown MCP server")?
            .lock()
            .await;
        if slot.as_ref().is_some_and(|client| client.pending()) {
            *slot = None;
        }
        if slot.is_none() {
            *slot = Some(Client::start(root, &self.configs[server], &self.sandbox).await?);
        }
        Ok(
            json!({"ok":true,"result":slot.as_mut().unwrap().request(method,params).await?,"untrusted":true}),
        )
    }
    pub async fn execute(&self, root: &Path, call: &Call) -> Result<Value> {
        let tool = self.tools.get(&call.name).context("Unknown MCP tool")?;
        let mut slot = self.clients[&tool.server].lock().await;
        if slot.as_ref().is_some_and(|client| client.pending()) {
            *slot = None;
        }
        if slot.is_none() {
            *slot = Some(Client::start(root, &self.configs[&tool.server], &self.sandbox).await?);
        }
        let process = slot.as_mut().unwrap();
        let result = process
            .request(
                "tools/call",
                json!({"name":tool.name,"arguments":call.arguments}),
            )
            .await?;
        Ok(json!({"ok":result["isError"] != true,"result":result}))
    }
}
enum Client {
    Stdio(StdioClient),
    Http(crate::mcp_http::Client),
}
impl Client {
    async fn start(root: &Path, config: &McpConfig, sandbox: &Sandbox) -> Result<Self> {
        if config.url.is_some() {
            Ok(Self::Http(crate::mcp_http::Client::start(config).await?))
        } else {
            Ok(Self::Stdio(
                StdioClient::start(root, config, sandbox).await?,
            ))
        }
    }
    fn pending(&self) -> bool {
        match self {
            Self::Stdio(c) => c.pending,
            Self::Http(c) => c.pending,
        }
    }
    fn capabilities(&self) -> &Value {
        match self {
            Self::Stdio(c) => &c.capabilities,
            Self::Http(c) => &c.capabilities,
        }
    }
    async fn request(&mut self, method: &str, params: Value) -> Result<Value> {
        match self {
            Self::Stdio(c) => c.request(method, params).await,
            Self::Http(c) => c.request(method, params).await,
        }
    }
}
fn valid_name(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 24
        && name.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_')
}
struct StdioClient {
    capabilities: Value,
    child: Child,
    _sandbox: crate::sandbox::Prepared,
    _group: ProcessGroup,
    input: ChildStdin,
    output: BufReader<ChildStdout>,
    next: u64,
    pending: bool,
}
impl StdioClient {
    async fn start(root: &Path, config: &McpConfig, sandbox: &Sandbox) -> Result<Self> {
        let mut prepared = crate::sandbox::prepare(root, &config.command, &config.args, sandbox)?;
        let command = &mut prepared.command;
        command
            .envs(&config.env)
            .current_dir(root)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true);
        command.as_std_mut().process_group(0);
        let mut child = command
            .spawn()
            .context("Cannot start configured MCP server")?;
        crate::trace::stderr(child.stderr.take().unwrap(), "mcp")?;
        let group = ProcessGroup(child.id().context("Missing MCP process id")?);
        let mut client = Self {
            capabilities: json!({}),
            input: child.stdin.take().unwrap(),
            output: BufReader::new(child.stdout.take().unwrap()),
            child,
            _sandbox: prepared,
            _group: group,
            next: 1,
            pending: false,
        };
        let hello = client.request("initialize", json!({"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"texo-agent","version":env!("CARGO_PKG_VERSION")}})).await?;
        if !matches!(
            hello["protocolVersion"].as_str(),
            Some("2025-11-25" | "2025-06-18" | "2025-03-26" | "2024-11-05")
        ) {
            bail!("Unsupported MCP protocol version");
        }
        client.capabilities = hello["capabilities"].clone();
        client
            .send(json!({"jsonrpc":"2.0","method":"notifications/initialized"}))
            .await?;
        Ok(client)
    }
    async fn send(&mut self, value: Value) -> Result<()> {
        crate::trace::rpc("mcp_send", &value)?;
        self.input
            .write_all(format!("{value}\n").as_bytes())
            .await?;
        self.input.flush().await?;
        Ok(())
    }
    async fn request(&mut self, method: &str, params: Value) -> Result<Value> {
        let id = self.next;
        self.next += 1;
        self.pending = true;
        let mut interrupt = InterruptedRequest(self.child.id());
        let result = tokio::time::timeout(Duration::from_secs(30), async {
            self.send(json!({"jsonrpc":"2.0","id":id,"method":method,"params":params})).await?;
            for _ in 0..1000 {
                let line = line(&mut self.output, 2 * 1024 * 1024).await?.context("MCP server closed stdout")?;
                let message: Value = serde_json::from_str(&line).context("Invalid MCP JSON-RPC")?;
                crate::trace::rpc("mcp_receive",&message)?;
                if message["jsonrpc"] != "2.0" { bail!("Invalid MCP JSON-RPC version"); }
                if message.get("method").is_some() {
                    if let Some(request_id) = message.get("id") {
                        let reply = if message["method"] == "ping" { json!({"jsonrpc":"2.0","id":request_id,"result":{}}) }
                        else { json!({"jsonrpc":"2.0","id":request_id,"error":{"code":-32601,"message":"Unsupported client method"}}) };
                        self.send(reply).await?;
                    }
                    continue;
                }
                if message["id"] != id { bail!("MCP response id mismatch"); }
                if message.get("error").is_some() { bail!("MCP server returned an RPC error"); }
                return message.get("result").cloned().context("MCP response has no result");
            }
            bail!("Too many MCP notifications")
        }).await.context("MCP request timed out")?;
        if result.is_ok() {
            self.pending = false;
            interrupt.0 = None;
        }
        result
    }
}
struct InterruptedRequest(Option<u32>);
impl Drop for InterruptedRequest {
    fn drop(&mut self) {
        if let Some(pid) = self.0 {
            unsafe {
                libc::kill(-(pid as i32), libc::SIGKILL);
            }
        }
    }
}
impl Drop for StdioClient {
    fn drop(&mut self) {
        let _ = self.child.start_kill();
    }
}
/// Bounded NDJSON, including streams that never send a newline.
pub async fn line(
    reader: &mut (impl AsyncBufRead + Unpin),
    limit: usize,
) -> Result<Option<String>> {
    let mut output = vec![];
    loop {
        let bytes = reader.fill_buf().await?;
        if bytes.is_empty() {
            return if output.is_empty() {
                Ok(None)
            } else {
                bail!("Truncated NDJSON line")
            };
        }
        let end = bytes.iter().position(|b| *b == b'\n');
        let count = end.map_or(bytes.len(), |n| n + 1);
        if output.len() + count > limit {
            bail!("Input line exceeds size limit");
        }
        output.extend_from_slice(&bytes[..count]);
        reader.consume(count);
        if end.is_some() {
            return Ok(Some(String::from_utf8(output)?));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Instant;

    #[tokio::test]
    async fn discover_runs_mcp_servers_concurrently_and_orders_tools_deterministically() {
        let dir = tempfile::tempdir().unwrap();
        let script = dir.path().join("slow_mcp.sh");
        std::fs::write(
            &script,
            r#"#!/bin/sh
sleep 0.35
while IFS= read -r line; do
  case "$line" in
    *'"initialize"'*)
      printf '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-11-25","capabilities":{"tools":{}}}}\n'
      ;;
    *'"tools/list"'*)
      printf '{"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"ping","description":"Ping","inputSchema":{"type":"object","properties":{}}}]}}\n'
      ;;
  esac
done
"#,
        )
        .unwrap();
        let mut configs = BTreeMap::new();
        for name in ["alpha", "beta"] {
            configs.insert(
                name.to_owned(),
                McpConfig {
                    command: "/bin/sh".into(),
                    args: vec![script.to_string_lossy().into_owned()],
                    env: BTreeMap::new(),
                    url: None,
                    bearer_token: None,
                    headers: BTreeMap::new(),
                    oauth: None,
                },
            );
        }
        let started = Instant::now();
        let catalog = Catalog::discover(dir.path(), &configs, &Sandbox::default())
            .await
            .unwrap();
        let elapsed = started.elapsed();
        assert!(
            elapsed < Duration::from_millis(650),
            "expected concurrent MCP discovery, took {elapsed:?}"
        );
        assert!(catalog.tools.contains_key("mcp_alpha_0"));
        assert!(catalog.tools.contains_key("mcp_beta_1"));
    }
}
