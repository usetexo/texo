//! Thin HTTP sync driver delegating crypto/codec/storage to shared `texo_layout::sync_codec`.
use anyhow::{Context, Result, ensure};
use serde_json::{Value, json};
use std::{fs, path::Path, time::Duration};
use zeroize::Zeroizing;

struct Credentials {
    server: String,
    token: String,
    master: Zeroizing<Vec<u8>>,
}

fn load_credentials(root: &Path) -> Option<Credentials> {
    let key_bytes = fs::read(root.join("web-vault.key")).ok()?;
    if key_bytes.len() != 32 {
        return None;
    }
    let account: Value = serde_json::from_slice(&fs::read(root.join("sync-account.json")).ok()?).ok()?;
    let token = account.get("token")?.as_str()?.trim().to_string();
    if token.is_empty() {
        return None;
    }
    let settings: Value = serde_json::from_slice(&fs::read(root.join("settings.json")).ok()?).ok()?;
    let server = settings
        .get("syncServer")?
        .as_str()?
        .trim()
        .trim_end_matches('/')
        .to_string();
    if server.is_empty() {
        return None;
    }
    Some(Credentials {
        server,
        token,
        master: Zeroizing::new(key_bytes),
    })
}

#[async_trait::async_trait]
trait ReplicaTransport: Send + Sync {
    async fn changes(&self, after: u64) -> Result<(u16, Value)>;
    async fn push(&self, epoch: i64, mutations: &[Value]) -> Result<(u16, Value)>;
    async fn state(&self) -> Result<(u16, Value)>;
}

struct HttpReplicaTransport {
    http: reqwest::Client,
    server: String,
    token: String,
}

#[async_trait::async_trait]
impl ReplicaTransport for HttpReplicaTransport {
    async fn changes(&self, after: u64) -> Result<(u16, Value)> {
        let resp = self
            .http
            .get(format!("{}/v2/replica/changes?after={after}", self.server))
            .bearer_auth(&self.token)
            .send()
            .await
            .context("Failed to pull remote layout changes")?;
        let status = resp.status().as_u16();
        let body: Value = resp.json().await.context("Invalid remote changes response format")?;
        Ok((status, body))
    }

    async fn push(&self, epoch: i64, mutations: &[Value]) -> Result<(u16, Value)> {
        let resp = self
            .http
            .post(format!("{}/v2/replica/push", self.server))
            .bearer_auth(&self.token)
            .header("x-texo-replica-epoch", epoch.to_string())
            .json(&json!({ "mutations": mutations }))
            .send()
            .await
            .context("Failed to push local layout changes")?;
        let status = resp.status().as_u16();
        let body: Value = resp.json().await.context("Invalid push receipt format")?;
        Ok((status, body))
    }

    async fn state(&self) -> Result<(u16, Value)> {
        let resp = self
            .http
            .get(format!("{}/v2/replica/state", self.server))
            .bearer_auth(&self.token)
            .send()
            .await?;
        let status = resp.status().as_u16();
        let body: Value = resp.json().await?;
        Ok((status, body))
    }
}

pub(crate) fn spawn_periodic_sync() {
    tokio::spawn(async {
        let mut interval = tokio::time::interval(Duration::from_secs(30));
        loop {
            interval.tick().await;
            if crate::layout_ops::uses_core_host() {
                let _ = sync_once(&texo_proto::paths::root()).await;
            }
        }
    });
}

pub(crate) async fn sync_once(root: &Path) -> Result<bool> {
    let Some(creds) = load_credentials(root) else {
        return Ok(false);
    };
    let http = reqwest::Client::builder()
        .timeout(Duration::from_secs(30))
        .redirect(reqwest::redirect::Policy::none())
        .build()?;
    let transport = HttpReplicaTransport {
        http,
        server: creds.server,
        token: creds.token,
    };
    sync_with_transport(root, &creds.master, &transport).await
}

async fn sync_with_transport(root: &Path, master: &[u8], transport: &dyn ReplicaTransport) -> Result<bool> {
    let (mut cursor, mut saved_epoch) = texo_layout::host::sync_cursor(root)?;
    let mut pulled_any = false;

    for _ in 0..2 {
        let (status, body) = transport.changes(cursor).await?;
        ensure!((200..300).contains(&status), "Failed to pull remote layout changes (HTTP {status})");
        let epoch = body.get("epoch").and_then(Value::as_i64).unwrap_or(1);
        if saved_epoch != 0 && saved_epoch != epoch {
            cursor = 0;
            saved_epoch = epoch;
            continue;
        }
        saved_epoch = epoch;
        let changes = body.get("changes").and_then(Value::as_array).cloned().unwrap_or_default();
        let next_cursor = body
            .get("nextCursor")
            .or_else(|| body.get("cursor"))
            .and_then(Value::as_u64)
            .unwrap_or(cursor);
        let applied = texo_layout::sync_codec::apply_pull(root, master, &changes, next_cursor, epoch)?;
        pulled_any = applied["changed"].as_bool().unwrap_or(false);
        break;
    }

    for _ in 0..32 {
        let prepared = texo_layout::sync_codec::prepare_push(root, master, 64)?;
        let mutations = prepared["mutations"].as_array().cloned().unwrap_or_default();
        if mutations.is_empty() {
            break;
        }
        let (status, receipt) = transport.push(saved_epoch, &mutations).await?;
        if status == 412 {
            let (_, state_json) = transport.state().await?;
            saved_epoch = state_json["epoch"].as_i64().unwrap_or(saved_epoch);
            texo_layout::host::set_sync_cursor(root, 0, saved_epoch)?;
            continue;
        }
        ensure!((200..300).contains(&status), "Failed to push local layout changes (HTTP {status})");
        let acked: Vec<String> = receipt["acked"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(Value::as_str)
            .filter_map(|mid| prepared["mutationToOp"][mid].as_str().map(str::to_string))
            .collect();
        texo_layout::sync_codec::ack_push(root, &acked)?;
        if acked.len() < mutations.len() {
            break;
        }
    }

    Ok(pulled_any)
}

#[cfg(test)]
mod tests {
    use super::*;
    use base64::{Engine as _, engine::general_purpose::STANDARD as B64};
    use hkdf::Hkdf;
    use sha2::Sha256;
    use std::sync::atomic::{AtomicUsize, Ordering};

    struct MockTransport {
        rkey: String,
        rbox: String,
        pushed: AtomicUsize,
    }

    #[async_trait::async_trait]
    impl ReplicaTransport for MockTransport {
        async fn changes(&self, _after: u64) -> Result<(u16, Value)> {
            Ok((
                200,
                json!({
                    "epoch": 1,
                    "nextCursor": 1,
                    "changes": [{ "key": self.rkey, "box": self.rbox, "retired": false }],
                }),
            ))
        }

        async fn push(&self, _epoch: i64, mutations: &[Value]) -> Result<(u16, Value)> {
            let ids: Vec<String> = mutations
                .iter()
                .map(|m| m["id"].as_str().unwrap().to_string())
                .collect();
            self.pushed.fetch_add(ids.len(), Ordering::SeqCst);
            Ok((200, json!({ "acked": ids })))
        }

        async fn state(&self) -> Result<(u16, Value)> {
            Ok((200, json!({ "epoch": 1 })))
        }
    }

    #[tokio::test]
    async fn sync_once_pushes_pending_and_pulls_remote_operations() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let master = [7u8; 32];

        let mut index_key = [0u8; 32];
        let mut entry_key = [0u8; 32];
        Hkdf::<Sha256>::new(Some(b"coai-context/web-vault/v1"), &master)
            .expand(b"index", &mut index_key)
            .unwrap();
        Hkdf::<Sha256>::new(Some(b"coai-context/web-vault/v1"), &master)
            .expand(b"entry", &mut entry_key)
            .unwrap();

        let remote_op = json!({
            "kind": "workspace-operation-v1",
            "id": "remote-op-1",
            "actor": "peer-mac",
            "counter": 1,
            "intent": "edit",
            "changes": [
                { "path": ["folder", "f-remote", "workspace"], "value": B64.encode(br#""texo-shared-default""#) },
                { "path": ["folder", "f-remote", "name"], "value": B64.encode(br#""RemoteGroup""#) },
                { "path": ["folder", "f-remote", "order"], "value": B64.encode(b"0") },
            ],
        });
        let rkey = texo_layout::sync_codec::canonical_key(&index_key, "remote-op-1");
        let rbox = texo_layout::sync_codec::seal_box(&entry_key, &rkey, &serde_json::to_vec(&remote_op).unwrap()).unwrap();

        let cap = crate::layout_host::handle_at(root, &json!({ "op": "layout_transaction", "action": "capabilities" })).unwrap();
        let ws_id = cap["layout"]["currentID"].as_str().unwrap().to_string();
        let cmd = json!({ "op": "create_folder", "workspace": ws_id, "id": "f-local", "name": "LocalGroup", "parent": Value::Null });
        let _ = crate::layout_host::handle_at(root, &json!({
            "op": "layout_transaction",
            "action": "execute",
            "intent": {
                "requestID": "req-1",
                "identity": cap["authority"]["identity"],
                "base": cap["authority"]["version"],
                "commandJSON": serde_json::to_string(&cmd).unwrap(),
            },
        })).unwrap();

        let transport = MockTransport {
            rkey,
            rbox,
            pushed: AtomicUsize::new(0),
        };
        let pulled = sync_with_transport(root, &master, &transport).await.unwrap();
        assert!(pulled);
        assert!(transport.pushed.load(Ordering::SeqCst) >= 1);

        let after = crate::layout_host::handle_at(root, &json!({ "op": "layout_transaction", "action": "capabilities" })).unwrap();
        let names: Vec<&str> = after["layout"]["list"][0]["layout"]["folders"]
            .as_array()
            .unwrap()
            .iter()
            .filter_map(|f| f["name"].as_str())
            .collect();
        assert!(names.contains(&"LocalGroup"));
        assert!(names.contains(&"RemoteGroup"));
    }
}
