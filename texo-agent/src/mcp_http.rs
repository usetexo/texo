use crate::{config::McpConfig, oauth, provider::Sse};
use anyhow::{Context, Result, bail};
use serde_json::{Value, json};
use std::{collections::BTreeMap, time::Duration};

pub struct Client {
    http: reqwest::Client,
    config: McpConfig,
    session: Option<String>,
    version: String,
    next: u64,
    pub pending: bool,
    pub capabilities: Value,
}
impl Client {
    pub async fn start(config: &McpConfig) -> Result<Self> {
        oauth::endpoint(config.url.as_deref().context("Missing MCP URL")?)?;
        if !config.command.is_empty() || !config.args.is_empty() || !config.env.is_empty() {
            bail!("HTTP MCP configuration cannot contain a stdio command/environment");
        }
        if config.bearer_token.is_some() && config.oauth.is_some() {
            bail!("Choose MCP bearer_token or OAuth, not both");
        }
        for (name, value) in &config.headers {
            let name = reqwest::header::HeaderName::from_bytes(name.as_bytes())?;
            reqwest::header::HeaderValue::from_str(value)?;
            if matches!(
                name.as_str(),
                "host"
                    | "content-length"
                    | "content-type"
                    | "accept"
                    | "mcp-protocol-version"
                    | "mcp-session-id"
            ) || (name == "authorization"
                && (config.bearer_token.is_some() || config.oauth.is_some()))
            {
                bail!("MCP custom header conflicts with transport configuration");
            }
        }
        let mut client = Self {
            http: oauth::client()?,
            config: config.clone(),
            session: None,
            version: "2025-11-25".into(),
            next: 1,
            pending: false,
            capabilities: json!({}),
        };
        let hello=client.request("initialize",json!({"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"texo-agent","version":env!("CARGO_PKG_VERSION")}})).await?;
        let version = hello["protocolVersion"]
            .as_str()
            .context("Missing MCP protocol version")?;
        if !matches!(version, "2025-11-25" | "2025-06-18" | "2025-03-26") {
            bail!("Unsupported MCP HTTP protocol version");
        }
        client.version = version.into();
        client.capabilities = hello["capabilities"].clone();
        let token = client.token().await?;
        let response = client
            .post(
                &token,
                json!({"jsonrpc":"2.0","method":"notifications/initialized"}),
            )
            .send()
            .await?;
        if response.status() != 202 {
            bail!("MCP initialized notification was not accepted");
        }
        Ok(client)
    }
    async fn token(&self) -> Result<Option<String>> {
        if let Some(config) = &self.config.oauth {
            Ok(Some(
                oauth::access_token(self.config.url.as_deref().unwrap(), config).await?,
            ))
        } else {
            Ok(self.config.bearer_token.clone())
        }
    }
    fn post(&self, token: &Option<String>, body: Value) -> reqwest::RequestBuilder {
        request(
            &self.http,
            self.config.url.as_deref().unwrap(),
            &self.version,
            &self.session,
            token,
            &self.config.headers,
        )
        .json(&body)
    }
    pub async fn request(&mut self, method: &str, params: Value) -> Result<Value> {
        let id = self.next;
        self.next += 1;
        let token = self.token().await?;
        if let Some(trace) = crate::trace::current()
            && let Some(key) = &token
        {
            trace.secret(key);
        }
        self.pending = true;
        let mut cancel = Cancel {
            http: self.http.clone(),
            url: self.config.url.clone().unwrap(),
            version: self.version.clone(),
            session: self.session.clone(),
            token: token.clone(),
            headers: self.config.headers.clone(),
            id,
            armed: true,
        };
        let result=tokio::time::timeout(Duration::from_secs(60),async {
            let payload=json!({"jsonrpc":"2.0","id":id,"method":method,"params":params});
            crate::trace::rpc("mcp_http_send",&payload)?;
            let mut response=self.post(&token,payload).send().await?;
            if !response.status().is_success() {bail!("MCP HTTP returned {} (request not retried)",response.status());}
            if method=="initialize" && let Some(header)=response.headers().get("mcp-session-id") {
                let session=header.to_str()?;
                if session.is_empty() || session.len()>4096 || !session.bytes().all(|b|(0x21..=0x7e).contains(&b)) {bail!("Invalid MCP session ID");}
                self.session=Some(session.into());cancel.session=self.session.clone();
            }
            let content=response.headers().get("content-type").and_then(|h|h.to_str().ok()).unwrap_or("").to_owned();
            if content.starts_with("application/json") {
                let value:Value=serde_json::from_slice(&oauth::bytes(response,2*1024*1024).await?)?;
                crate::trace::rpc("mcp_http_receive",&value)?;
                return result(value,id)?.context("Expected MCP response");
            }
            if !content.starts_with("text/event-stream") {bail!("MCP HTTP expected JSON or SSE");}
            let mut parser=Sse::default();let mut total=0;
            while let Some(bytes)=response.chunk().await? {
                total+=bytes.len();if total>2*1024*1024 {bail!("MCP SSE response too large");}
                for data in parser.feed(&bytes)? {
                    if data.is_empty(){continue;}
                    let value:Value=serde_json::from_str(&data)?;
                    crate::trace::rpc("mcp_http_receive",&value)?;
                    if let Some(method)=value.get("method") {
                        if let Some(server_id)=value.get("id") {
                            let reply=if method=="ping"{json!({"jsonrpc":"2.0","id":server_id,"result":{}})}else{json!({"jsonrpc":"2.0","id":server_id,"error":{"code":-32601,"message":"Unsupported client method"}})};
                            let ack=self.post(&token,reply).send().await?;
                            if ack.status()!=202 {bail!("MCP server rejected client reply");}
                        }
                    } else if let Some(value)=result(value,id)? {return Ok(value);}
                }
            }
            bail!("MCP SSE disconnected before response; operation may have executed and was not retried")
        }).await.context("MCP HTTP timed out; operation was not retried")?;
        if result.is_ok() {
            self.pending = false;
            cancel.armed = false;
        }
        result
    }
}
fn result(value: Value, id: u64) -> Result<Option<Value>> {
    if value["jsonrpc"] != "2.0" {
        bail!("Invalid MCP JSON-RPC");
    }
    if value.get("method").is_some() {
        return Ok(None);
    }
    if value["id"] != id {
        bail!("MCP response ID mismatch");
    }
    if value.get("error").is_some() {
        bail!("MCP server returned an RPC error");
    }
    Ok(Some(
        value
            .get("result")
            .cloned()
            .context("MCP response has no result")?,
    ))
}
fn request(
    http: &reqwest::Client,
    url: &str,
    version: &str,
    session: &Option<String>,
    token: &Option<String>,
    headers: &BTreeMap<String, String>,
) -> reqwest::RequestBuilder {
    let mut request = http
        .post(url)
        .header("Accept", "application/json, text/event-stream")
        .header("MCP-Protocol-Version", version);
    for (name, value) in headers {
        request = request.header(name, value);
    }
    if let Some(session) = session {
        request = request.header("MCP-Session-Id", session);
    }
    if let Some(token) = token {
        request = request.bearer_auth(token);
    }
    request
}
struct Cancel {
    http: reqwest::Client,
    url: String,
    version: String,
    session: Option<String>,
    token: Option<String>,
    headers: BTreeMap<String, String>,
    id: u64,
    armed: bool,
}
impl Drop for Cancel {
    fn drop(&mut self) {
        if !self.armed {
            return;
        }
        let (http, url, version, session, token, id, headers) = (
            self.http.clone(),
            self.url.clone(),
            self.version.clone(),
            self.session.clone(),
            self.token.clone(),
            self.id,
            self.headers.clone(),
        );
        if let Ok(runtime) = tokio::runtime::Handle::try_current() {
            runtime.spawn(async move {
            // Best effort per protocol; HTTP cancellation cannot guarantee rollback.
            let _=request(&http,&url,&version,&session,&token,&headers).timeout(Duration::from_secs(3)).json(&json!({"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":id,"reason":"Client cancelled or disconnected"}})).send().await;
            if let Some(session)=session {
                let mut delete=http.delete(url).header("MCP-Session-Id",session).header("MCP-Protocol-Version",version).timeout(Duration::from_secs(3));
                for (name,value) in &headers {delete=delete.header(name,value);}
                if let Some(token)=token {delete=delete.bearer_auth(token);}
                let _=delete.send().await;
            }
        });
        }
    }
}
