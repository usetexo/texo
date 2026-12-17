//! MCP OAuth 2.1: discovery, PKCE, loopback callback, private refresh tokens.
use crate::config::OAuthConfig;
use anyhow::{Context, Result, bail};
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    io::Write,
    os::unix::fs::{OpenOptionsExt, PermissionsExt},
    path::PathBuf,
    time::{Duration, SystemTime, UNIX_EPOCH},
};

pub fn client() -> Result<reqwest::Client> {
    Ok(reqwest::Client::builder()
        .redirect(reqwest::redirect::Policy::none())
        .timeout(Duration::from_secs(30))
        .build()?)
}
pub fn endpoint(raw: &str) -> Result<reqwest::Url> {
    let url = reqwest::Url::parse(raw)?;
    let local = matches!(url.host_str(), Some("127.0.0.1" | "localhost" | "[::1]"));
    if !(url.scheme() == "https" || url.scheme() == "http" && local)
        || url.host_str().is_none()
        || !url.username().is_empty()
        || url.password().is_some()
        || url.fragment().is_some()
    {
        bail!(
            "Remote endpoints require HTTPS (HTTP is allowed only on loopback), without embedded credentials"
        );
    }
    Ok(url)
}
pub async fn bytes(mut response: reqwest::Response, limit: usize) -> Result<Vec<u8>> {
    let mut bytes = vec![];
    while let Some(chunk) = response.chunk().await? {
        if bytes.len() + chunk.len() > limit {
            bail!("HTTP response exceeds size limit");
        }
        bytes.extend_from_slice(&chunk);
    }
    Ok(bytes)
}
async fn get_json(http: &reqwest::Client, url: &str) -> Result<Value> {
    let response = http.get(endpoint(url)?).send().await?;
    if !response.status().is_success() {
        bail!("Metadata endpoint returned HTTP {}", response.status());
    }
    Ok(serde_json::from_slice(&bytes(response, 512 * 1024).await?)?)
}
fn now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}
fn token_path(resource: &str) -> Result<PathBuf> {
    let root = std::env::var_os("HOME").context("HOME required for OAuth token storage")?;
    Ok(PathBuf::from(root)
        .join(".config/texo-agent/auth")
        .join(format!("{:x}.json", Sha256::digest(resource.as_bytes()))))
}
#[derive(Serialize, Deserialize)]
struct Token {
    resource: String,
    issuer: String,
    token_endpoint: String,
    client_id: String,
    access_token: String,
    refresh_token: Option<String>,
    expires_at: u64,
}
fn save(path: &std::path::Path, value: &Token) -> Result<()> {
    let dir = path.parent().context("Invalid token path")?;
    std::fs::create_dir_all(dir)?;
    std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700))?;
    let temp = dir.join(crate::protocol::id(".token"));
    let result = (|| {
        let mut file = std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&temp)?;
        file.write_all(&serde_json::to_vec(value)?)?;
        file.sync_all()?;
        std::fs::rename(&temp, path)?;
        Ok::<_, anyhow::Error>(())
    })();
    if result.is_err() {
        let _ = std::fs::remove_file(temp);
    }
    result
}
async fn exchange(
    http: &reqwest::Client,
    url: &str,
    mut params: Vec<(&str, String)>,
    config: &OAuthConfig,
) -> Result<Value> {
    if let Some(secret) = &config.client_secret {
        params.push(("client_secret", secret.clone()));
    }
    let response = http.post(endpoint(url)?).form(&params).send().await?;
    if !response.status().is_success() {
        bail!("OAuth token endpoint returned HTTP {}", response.status());
    }
    let value: Value = serde_json::from_slice(&bytes(response, 128 * 1024).await?)?;
    if !value["token_type"]
        .as_str()
        .is_some_and(|s| s.eq_ignore_ascii_case("bearer"))
        || value["access_token"]
            .as_str()
            .is_none_or(|s| s.is_empty() || s.len() > 16384)
    {
        bail!("OAuth response is missing a valid bearer token");
    }
    Ok(value)
}
pub async fn access_token(resource: &str, config: &OAuthConfig) -> Result<String> {
    let path = token_path(resource)?;
    if !path.exists() {
        bail!("MCP OAuth login required: run texo-agent mcp login <server>");
    }
    if std::fs::metadata(&path)?.permissions().mode() & 0o077 != 0 {
        bail!("OAuth token file is not private");
    }
    let lock_path = path.with_extension("lock");
    let lock = std::fs::OpenOptions::new()
        .create(true)
        .truncate(false)
        .read(true)
        .write(true)
        .mode(0o600)
        .open(lock_path)?;
    lock.try_lock()
        .context("OAuth credentials are being refreshed by another process; retry shortly")?;
    let mut token: Token = serde_json::from_slice(&std::fs::read(&path)?)?;
    if token.resource != resource
        || config
            .client_id
            .as_ref()
            .is_some_and(|id| id != &token.client_id)
        || config
            .authorization_server
            .as_ref()
            .is_some_and(|issuer| issuer != &token.issuer)
    {
        bail!("OAuth configuration changed; login again");
    }
    if token.expires_at > now() + 60 {
        return Ok(token.access_token);
    }
    let refresh = token
        .refresh_token
        .clone()
        .context("OAuth token expired; login again")?;
    let result = exchange(
        &client()?,
        &token.token_endpoint,
        vec![
            ("grant_type", "refresh_token".into()),
            ("refresh_token", refresh),
            ("client_id", token.client_id.clone()),
            ("resource", resource.into()),
        ],
        config,
    )
    .await?;
    token.access_token = result["access_token"].as_str().unwrap().into();
    if let Some(refresh) = result["refresh_token"].as_str() {
        token.refresh_token = Some(refresh.into());
    }
    token.expires_at = now().saturating_add(result["expires_in"].as_u64().unwrap_or(3600));
    save(&path, &token)?;
    Ok(token.access_token)
}
fn challenge_attribute(header: &str, name: &str) -> Option<String> {
    // Quoted values are parsed without splitting commas inside a quoted string.
    let needle = format!("{name}=\"");
    let start = header.find(&needle)? + needle.len();
    let tail = &header[start..];
    let end = tail.find('"')?;
    Some(tail[..end].to_owned())
}
async fn discover(resource: &str, config: &OAuthConfig) -> Result<(Value, Vec<String>)> {
    let http = client()?;
    let parsed = endpoint(resource)?;
    let response = http
        .get(parsed.clone())
        .header("Accept", "application/json, text/event-stream")
        .send()
        .await?;
    let challenge = response
        .headers()
        .get("www-authenticate")
        .and_then(|s| s.to_str().ok())
        .unwrap_or("")
        .to_owned();
    drop(response);
    let mut urls = vec![];
    if let Some(url) = challenge_attribute(&challenge, "resource_metadata") {
        urls.push(url);
    } else {
        let mut url = parsed.clone();
        url.set_query(None);
        url.set_path(&format!(
            "/.well-known/oauth-protected-resource{}",
            parsed.path().trim_end_matches('/')
        ));
        urls.push(url.to_string());
        url.set_path("/.well-known/oauth-protected-resource");
        if !urls.contains(&url.to_string()) {
            urls.push(url.to_string());
        }
    }
    let mut resource_metadata = None;
    for url in urls {
        if let Ok(value) = get_json(&http, &url).await {
            resource_metadata = Some(value);
            break;
        }
    }
    let metadata = resource_metadata.context("MCP resource metadata discovery failed")?;
    if metadata["resource"] != resource {
        bail!("Protected resource metadata does not match configured MCP resource");
    }
    let issuers = metadata["authorization_servers"]
        .as_array()
        .context("Resource metadata has no authorization servers")?;
    let issuer = config
        .authorization_server
        .as_deref()
        .or_else(|| issuers.first().and_then(Value::as_str))
        .context("No authorization server")?;
    if !issuers.iter().any(|v| v == issuer) {
        bail!("Configured OAuth issuer is not advertised by resource");
    }
    if config.client_secret.is_some() && config.authorization_server.is_none() {
        bail!("A confidential OAuth client must pin authorization_server in configuration");
    }
    let parsed = endpoint(issuer)?;
    let path = parsed.path().trim_end_matches('/');
    let origin = parsed.origin().ascii_serialization();
    let mut candidates = vec![
        format!("{origin}/.well-known/oauth-authorization-server{path}"),
        format!("{origin}/.well-known/openid-configuration{path}"),
    ];
    if !path.is_empty() {
        candidates.push(format!("{issuer}/.well-known/openid-configuration"));
    }
    for candidate in candidates {
        if let Ok(value) = get_json(&http, &candidate).await {
            if value["issuer"] != issuer {
                bail!("OAuth metadata issuer mismatch");
            }
            if !value["code_challenge_methods_supported"]
                .as_array()
                .is_some_and(|a| a.iter().any(|v| v == "S256"))
            {
                bail!("OAuth server must support PKCE S256");
            }
            let scopes = if !config.scopes.is_empty() {
                config.scopes.clone()
            } else {
                challenge_attribute(&challenge, "scope")
                    .unwrap_or_default()
                    .split_whitespace()
                    .map(str::to_owned)
                    .collect()
            };
            return Ok((value, scopes));
        }
    }
    bail!("OAuth authorization server discovery failed")
}
pub async fn login(resource: &str, config: &OAuthConfig) -> Result<()> {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let (metadata, scopes) = discover(resource, config).await?;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
    let redirect = format!(
        "http://127.0.0.1:{}/callback",
        listener.local_addr()?.port()
    );
    let http = client()?;
    let client_id = if let Some(id) = &config.client_id {
        id.clone()
    } else {
        let registration = metadata["registration_endpoint"]
            .as_str()
            .context("Server requires a registered client_id in configuration")?;
        let response=http.post(endpoint(registration)?).json(&json!({"client_name":"texo agent","redirect_uris":[redirect],"grant_types":["authorization_code","refresh_token"],"response_types":["code"],"token_endpoint_auth_method":"none"})).send().await?;
        if !response.status().is_success() {
            bail!(
                "OAuth client registration returned HTTP {}",
                response.status()
            );
        }
        let value: Value = serde_json::from_slice(&bytes(response, 128 * 1024).await?)?;
        value["client_id"]
            .as_str()
            .context("Registration has no client_id")?
            .into()
    };
    let state = crate::protocol::id("oauth");
    let verifier =
        URL_SAFE_NO_PAD.encode([rand::random::<[u8; 16]>(), rand::random::<[u8; 16]>()].concat());
    let challenge = URL_SAFE_NO_PAD.encode(Sha256::digest(verifier.as_bytes()));
    let mut authorize = endpoint(
        metadata["authorization_endpoint"]
            .as_str()
            .context("Missing authorization endpoint")?,
    )?;
    authorize.query_pairs_mut().extend_pairs([
        ("response_type", "code"),
        ("client_id", &client_id),
        ("redirect_uri", &redirect),
        ("state", &state),
        ("code_challenge", &challenge),
        ("code_challenge_method", "S256"),
        ("resource", resource),
        ("scope", &scopes.join(" ")),
    ]);
    eprintln!("Open this URL to authorize texo agent:\n{authorize}");
    let code=tokio::time::timeout(Duration::from_secs(300),async {
        loop {
            let (mut socket,_)=listener.accept().await?;
            let mut raw=vec![]; let mut buf=[0;1024];
            while !raw.windows(4).any(|w|w==b"\r\n\r\n") {
                let n=tokio::time::timeout(Duration::from_secs(5),socket.read(&mut buf)).await??;
                if n==0 || raw.len()+n>8192 {break;} raw.extend_from_slice(&buf[..n]);
            }
            let request=String::from_utf8_lossy(&raw);
            let target=request.lines().next().and_then(|s|s.strip_prefix("GET ")).and_then(|s|s.split_once(' ')).map(|p|p.0).unwrap_or("");
            let url=reqwest::Url::parse(&format!("http://127.0.0.1{target}"))?;
            let query=url.query_pairs().collect::<std::collections::BTreeMap<_,_>>();
            let valid=url.path()=="/callback" && query.get("state").is_some_and(|v|v==&state);
            let body=if valid {"Authorization received. You can close this window."} else {"Invalid callback."};
            socket.write_all(format!("HTTP/1.1 {}\r\nContent-Type: text/plain\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",if valid{"200 OK"}else{"400 Bad Request"},body.len(),body).as_bytes()).await?;
            if valid {
                if query.contains_key("error") {bail!("OAuth authorization was denied");}
                return Ok::<String,anyhow::Error>(query.get("code").filter(|v|!v.is_empty()).context("Missing OAuth code")?.to_string());
            }
        }
    }).await.context("OAuth login timed out")??;
    let token_endpoint = metadata["token_endpoint"]
        .as_str()
        .context("Missing token endpoint")?;
    let value = exchange(
        &http,
        token_endpoint,
        vec![
            ("grant_type", "authorization_code".into()),
            ("code", code),
            ("redirect_uri", redirect),
            ("client_id", client_id.clone()),
            ("code_verifier", verifier),
            ("resource", resource.into()),
        ],
        config,
    )
    .await?;
    save(
        &token_path(resource)?,
        &Token {
            resource: resource.into(),
            issuer: metadata["issuer"]
                .as_str()
                .context("Missing issuer")?
                .into(),
            token_endpoint: token_endpoint.into(),
            client_id,
            access_token: value["access_token"].as_str().unwrap().into(),
            refresh_token: value["refresh_token"].as_str().map(str::to_owned),
            expires_at: now().saturating_add(value["expires_in"].as_u64().unwrap_or(3600)),
        },
    )?;
    eprintln!("OAuth login complete; credentials stored privately.");
    Ok(())
}
pub fn logout(resource: &str) -> Result<()> {
    let path = token_path(resource)?;
    if path.exists() {
        std::fs::remove_file(path)?;
    }
    Ok(())
}
