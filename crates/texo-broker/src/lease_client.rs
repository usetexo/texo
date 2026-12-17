//! Account-scoped thin leases. Business identifiers are HMACed before transport.
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{future::Future, path::Path, time::Duration};
pub use texo_layout::control_plane::derive_lease_key;

#[derive(Debug, thiserror::Error)]
pub enum LeaseError {
    #[error("sync account is not logged in")]
    NotLoggedIn,
    #[error("lease service returned HTTP {0}")]
    Http(u16),
    #[error("invalid lease response")]
    InvalidResponse,
    #[error("invalid lease request")]
    InvalidRequest,
    #[error("lease transport failed")]
    Transport,
}
pub type Result<T> = std::result::Result<T, LeaseError>;

pub trait LeaseTransport: Send + Sync {
    fn post(
        &self,
        endpoint: &str,
        body: Value,
    ) -> impl Future<Output = Result<(u16, Value)>> + Send;
}

/// No credentials in Debug or server response bodies in errors; no redirects/retries.
pub struct HttpLeaseTransport {
    http: reqwest::Client,
    server: String,
    token: String,
}
impl LeaseTransport for HttpLeaseTransport {
    async fn post(&self, endpoint: &str, body: Value) -> Result<(u16, Value)> {
        let mut response = self
            .http
            .post(format!("{}/v1/leases/{endpoint}", self.server))
            .bearer_auth(&self.token)
            .header("Content-Type", "application/json")
            .body(body.to_string())
            .send()
            .await
            .map_err(|_| LeaseError::Transport)?;
        let code = response.status().as_u16();
        if !matches!(code, 200 | 409) {
            return Err(LeaseError::Http(code));
        }
        let mut bytes = Vec::new();
        while let Some(chunk) = response.chunk().await.map_err(|_| LeaseError::Transport)? {
            if bytes.len() + chunk.len() > 64 * 1024 {
                return Err(LeaseError::InvalidResponse);
            }
            bytes.extend_from_slice(&chunk);
        }
        Ok((
            code,
            serde_json::from_slice(&bytes).map_err(|_| LeaseError::InvalidResponse)?,
        ))
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum LeaseGrant {
    Acquired {
        fencing_token: i64,
        expires_at: i64,
        server_time: i64,
    },
    HeldByOther {
        holder_id: String,
        fencing_token: i64,
        expires_at: i64,
        server_time: i64,
    },
    ExpiredOrPreempted {
        holder_id: Option<String>,
        fencing_token: i64,
        expires_at: i64,
        server_time: i64,
    },
}
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct LeaseStatus {
    pub lease_key: String,
    pub active: bool,
    pub holder_id: Option<String>,
    pub fencing_token: i64,
    pub expires_at: i64,
    #[serde(default)]
    pub server_time: i64,
}

pub struct LeaseClient<T> {
    transport: T,
    index_key: Vec<u8>,
}
impl LeaseClient<HttpLeaseTransport> {
    pub fn load(root: &Path) -> Result<Self> {
        let c = crate::sync_engine::load_credentials(root).ok_or(LeaseError::NotLoggedIn)?;
        let url = reqwest::Url::parse(&c.server).map_err(|_| LeaseError::InvalidRequest)?;
        if !(url.scheme() == "https"
            || (url.scheme() == "http"
                && matches!(
                    url.host_str(),
                    Some("localhost" | "127.0.0.1" | "[::1]" | "::1")
                )))
            || !url.username().is_empty()
            || url.password().is_some()
            || url.query().is_some()
            || url.fragment().is_some()
        {
            return Err(LeaseError::InvalidRequest);
        }
        let index = texo_crypto::index_key(&c.master_key).map_err(|_| LeaseError::NotLoggedIn)?;
        let http = reqwest::Client::builder()
            .timeout(Duration::from_secs(10))
            .redirect(reqwest::redirect::Policy::none())
            .build()
            .map_err(|_| LeaseError::Transport)?;
        Ok(Self::new(
            HttpLeaseTransport {
                http,
                server: c.server,
                token: c.token,
            },
            index.to_vec(),
        ))
    }
}
fn number(v: &Value, key: &str) -> Result<i64> {
    v[key]
        .as_i64()
        .filter(|n| *n >= 0)
        .ok_or(LeaseError::InvalidResponse)
}
impl<T: LeaseTransport> LeaseClient<T> {
    pub fn new(transport: T, index_key: Vec<u8>) -> Self {
        Self {
            transport,
            index_key,
        }
    }
    pub fn key(&self, namespace: &str, id: &str) -> String {
        derive_lease_key(&self.index_key, namespace, id)
    }
    fn identity(&self, namespace: &str, id: &str, holder: &str) -> Result<Value> {
        if namespace.is_empty()
            || id.trim().is_empty()
            || holder.is_empty()
            || holder.len() > 128
            || !holder
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"._:-".contains(&b))
        {
            return Err(LeaseError::InvalidRequest);
        }
        Ok(json!({"lease_key":self.key(namespace,id),"holder_id":holder}))
    }
    async fn grant(&self, endpoint: &str, body: Value) -> Result<LeaseGrant> {
        let (code, v) = self.transport.post(endpoint, body.clone()).await?;
        if !matches!(code, 200 | 409) {
            return Err(LeaseError::Http(code));
        }
        if v["lease_key"] != body["lease_key"] || v["acquired"].as_bool() != Some(code == 200) {
            return Err(LeaseError::InvalidResponse);
        }
        let fencing_token = number(&v, "fencing_token")?;
        let expires_at = number(&v, "expires_at")?;
        let server_time = number(&v, "server_time")?;
        if code == 200 {
            if fencing_token == 0
                || expires_at > i64::MAX / 1000
                || expires_at <= server_time
                || v["holder_id"] != body["holder_id"]
                || (endpoint == "renew" && v["fencing_token"] != body["fencing_token"])
            {
                return Err(LeaseError::InvalidResponse);
            }
            Ok(LeaseGrant::Acquired {
                fencing_token,
                expires_at,
                server_time,
            })
        } else if endpoint == "renew" {
            Ok(LeaseGrant::ExpiredOrPreempted {
                holder_id: v["holder_id"].as_str().map(str::to_owned),
                fencing_token,
                expires_at,
                server_time,
            })
        } else {
            let holder_id = v["holder_id"]
                .as_str()
                .filter(|s| !s.is_empty())
                .ok_or(LeaseError::InvalidResponse)?
                .to_owned();
            Ok(LeaseGrant::HeldByOther {
                holder_id,
                fencing_token,
                expires_at,
                server_time,
            })
        }
    }
    pub async fn claim(&self, ns: &str, id: &str, holder: &str, ttl: i64) -> Result<LeaseGrant> {
        if !(15..=600).contains(&ttl) {
            return Err(LeaseError::InvalidRequest);
        }
        let mut b = self.identity(ns, id, holder)?;
        b["ttl_secs"] = json!(ttl);
        self.grant("claim", b).await
    }
    pub async fn renew(
        &self,
        ns: &str,
        id: &str,
        holder: &str,
        fence: i64,
        ttl: i64,
    ) -> Result<LeaseGrant> {
        if fence <= 0 || !(15..=600).contains(&ttl) {
            return Err(LeaseError::InvalidRequest);
        }
        let mut b = self.identity(ns, id, holder)?;
        b["ttl_secs"] = json!(ttl);
        b["fencing_token"] = json!(fence);
        self.grant("renew", b).await
    }
    pub async fn release(&self, ns: &str, id: &str, holder: &str, fence: i64) -> Result<bool> {
        if fence <= 0 {
            return Err(LeaseError::InvalidRequest);
        }
        let mut b = self.identity(ns, id, holder)?;
        b["fencing_token"] = json!(fence);
        let (code, v) = self.transport.post("release", b.clone()).await?;
        if !matches!(code, 200 | 409) {
            return Err(LeaseError::Http(code));
        }
        if v["lease_key"] != b["lease_key"] || v["released"].as_bool() != Some(code == 200) {
            return Err(LeaseError::InvalidResponse);
        }
        if code == 200 && v["fencing_token"] != b["fencing_token"] {
            return Err(LeaseError::InvalidResponse);
        }
        Ok(code == 200)
    }
    /// Accepts only derived opaque keys. Preserves server order, including duplicates.
    pub async fn status(&self, keys: &[String]) -> Result<Vec<LeaseStatus>> {
        if keys.is_empty() || keys.len() > 64 {
            return Err(LeaseError::InvalidRequest);
        }
        let (code, v) = self
            .transport
            .post("status", json!({"lease_keys":keys}))
            .await?;
        if code != 200 {
            return Err(LeaseError::Http(code));
        }
        let time = number(&v, "server_time")?;
        let mut leases: Vec<LeaseStatus> =
            serde_json::from_value(v["leases"].clone()).map_err(|_| LeaseError::InvalidResponse)?;
        if leases.len() != keys.len() {
            return Err(LeaseError::InvalidResponse);
        }
        for (l, key) in leases.iter_mut().zip(keys) {
            if &l.lease_key != key
                || l.fencing_token < 0
                || l.expires_at < 0
                || l.expires_at > i64::MAX / 1000
                || l.active != (l.expires_at > time)
                || (l.active && (l.fencing_token == 0 || l.holder_id.is_none()))
            {
                return Err(LeaseError::InvalidResponse);
            }
            l.server_time = time;
        }
        Ok(leases)
    }
}

#[cfg(test)]
#[path = "lease_client_tests.rs"]
pub(crate) mod tests;
