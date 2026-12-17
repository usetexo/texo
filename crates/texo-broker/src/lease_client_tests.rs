use super::*;
use std::{
    collections::BTreeMap,
    sync::{Arc, Mutex},
};
#[derive(Default)]
pub(crate) struct State {
    pub time: i64,
    pub rows: BTreeMap<String, (String, i64, i64)>,
    pub requests: Vec<(String, Value)>,
    pub fail: bool,
}
#[derive(Clone, Default)]
pub(crate) struct Cloud(pub Arc<Mutex<State>>);
impl Cloud {
    pub fn client(&self) -> LeaseClient<Self> {
        LeaseClient::new(self.clone(), vec![7; 32])
    }
    pub fn advance(&self, seconds: i64) {
        self.0.lock().unwrap().time += seconds;
    }
}
impl LeaseTransport for Cloud {
    async fn post(&self, op: &str, b: Value) -> Result<(u16, Value)> {
        let mut s = self.0.lock().unwrap();
        s.requests.push((op.into(), b.clone()));
        if s.fail {
            return Err(LeaseError::Transport);
        }
        let time = s.time;
        if op == "status" {
            let leases:Vec<_>=b["lease_keys"].as_array().unwrap().iter().map(|key|{
                let row=s.rows.get(key.as_str().unwrap());
                json!({"lease_key":key,"active":row.is_some_and(|r|r.2>time),"holder_id":row.map(|r|&r.0),"fencing_token":row.map_or(0,|r|r.1),"expires_at":row.map_or(0,|r|r.2)})
            }).collect();
            return Ok((200, json!({"server_time":time,"leases":leases})));
        }
        let key = b["lease_key"].as_str().unwrap().to_owned();
        let holder = b["holder_id"].as_str().unwrap().to_owned();
        let old = s.rows.get(&key).cloned().unwrap_or((String::new(), 0, 0));
        let matches = old.0 == holder && old.1 == b["fencing_token"].as_i64().unwrap_or(0);
        if op == "release" {
            if matches {
                s.rows.get_mut(&key).unwrap().2 = 0;
            }
            return Ok((
                if matches { 200 } else { 409 },
                json!({"lease_key":key,"released":matches,"server_time":time,"fencing_token":old.1}),
            ));
        }
        let acquired = if op == "claim" {
            old.2 <= time || old.0 == holder
        } else {
            old.2 > time && matches
        };
        let row = if acquired {
            let fence = if op == "claim" && old.2 <= time {
                old.1 + 1
            } else {
                old.1
            };
            (holder, fence, time + b["ttl_secs"].as_i64().unwrap())
        } else {
            old
        };
        if acquired {
            s.rows.insert(key.clone(), row.clone());
        }
        Ok((
            if acquired { 200 } else { 409 },
            json!({"lease_key":key,"acquired":acquired,"holder_id":if row.0.is_empty(){None}else{Some(row.0)},"fencing_token":row.1,"expires_at":row.2,"server_time":time}),
        ))
    }
}
#[tokio::test]
async fn claim_renew_release_status_and_opaque_keys() {
    let cloud = Cloud::default();
    let c = cloud.client();
    assert!(matches!(
        c.claim("task_claim", "private-goal", "a", 60)
            .await
            .unwrap(),
        LeaseGrant::Acquired {
            fencing_token: 1,
            ..
        }
    ));
    assert!(matches!(
        c.claim("task_claim", "private-goal", "b", 60)
            .await
            .unwrap(),
        LeaseGrant::HeldByOther { .. }
    ));
    assert!(matches!(
        c.renew("task_claim", "private-goal", "a", 1, 60)
            .await
            .unwrap(),
        LeaseGrant::Acquired {
            fencing_token: 1,
            ..
        }
    ));
    assert!(
        !c.release("task_claim", "private-goal", "b", 1)
            .await
            .unwrap()
    );
    let keys = [
        c.key("task_claim", "private-goal"),
        c.key("task_claim", "missing"),
    ];
    let status = c.status(&keys).await.unwrap();
    assert!(status[0].active);
    assert!(!status[1].active);
    assert!(
        c.release("task_claim", "private-goal", "a", 1)
            .await
            .unwrap()
    );
    assert!(matches!(
        c.claim("task_claim", "private-goal", "b", 60)
            .await
            .unwrap(),
        LeaseGrant::Acquired {
            fencing_token: 2,
            ..
        }
    ));
    let requests = &cloud.0.lock().unwrap().requests;
    assert!(!format!("{requests:?}").contains("private-goal"));
    assert_eq!(
        keys[0],
        texo_layout::control_plane::derive_lease_key(&[7; 32], "task_claim", "private-goal")
    );
}
#[tokio::test]
async fn expired_renew_and_transport_failure_are_explicit() {
    let cloud = Cloud::default();
    let c = cloud.client();
    c.claim("ha_leader", "s", "a", 15).await.unwrap();
    cloud.advance(15);
    assert!(matches!(
        c.renew("ha_leader", "s", "a", 1, 15).await.unwrap(),
        LeaseGrant::ExpiredOrPreempted { .. }
    ));
    cloud.0.lock().unwrap().fail = true;
    assert!(matches!(
        c.claim("ha_leader", "s", "a", 15).await,
        Err(LeaseError::Transport)
    ));
}
#[test]
fn credentials_follow_sync_engine_conventions() {
    let t = tempfile::tempdir().unwrap();
    let root = t.path();
    assert!(matches!(
        LeaseClient::load(root),
        Err(LeaseError::NotLoggedIn)
    ));
    std::fs::write(
        root.join("sync-account.json"),
        r#"{"email":"test@example.test","token":"test-token"}"#,
    )
    .unwrap();
    std::fs::write(
        root.join("settings.json"),
        r#"{"syncServer":"https://example.test/"}"#,
    )
    .unwrap();
    std::fs::write(root.join("web-vault.key"), [1; 31]).unwrap();
    assert!(matches!(
        LeaseClient::load(root),
        Err(LeaseError::NotLoggedIn)
    ));
    std::fs::write(root.join("web-vault.key"), [1; 32]).unwrap();
    assert!(LeaseClient::load(root).is_ok());
}
struct Reply(u16, Value);
impl LeaseTransport for Reply {
    async fn post(&self, _: &str, _: Value) -> Result<(u16, Value)> {
        Ok((self.0, self.1.clone()))
    }
}
#[tokio::test]
async fn invalid_and_unauthorized_responses_never_acquire() {
    for (code, v) in [
        (401, json!({"token":"sensitive"})),
        (200, json!({"acquired":true})),
        (409, json!({})),
        (503, json!({})),
    ] {
        let c = LeaseClient::new(Reply(code, v), vec![1; 32]);
        assert!(c.claim("ha_leader", "s", "a", 60).await.is_err());
    }
    let c = Cloud::default().client();
    assert!(c.claim("n", "i", "a", 1).await.is_err());
    assert!(c.claim("n", "i", "bad holder", 60).await.is_err());
    assert!(c.status(&[]).await.is_err());
}

#[tokio::test]
async fn http_adapter_posts_bearer_and_frozen_wire_fields() {
    use tokio::{
        io::{AsyncReadExt, AsyncWriteExt},
        net::TcpListener,
    };
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let server = format!("http://{}", listener.local_addr().unwrap());
    let key = texo_layout::control_plane::derive_lease_key(&[7; 32], "ha_leader", "s");
    let expected = key.clone();
    let handler = tokio::spawn(async move {
        let (mut socket, _) = listener.accept().await.unwrap();
        let mut request = Vec::new();
        let mut chunk = [0u8; 2048];
        loop {
            let n = socket.read(&mut chunk).await.unwrap();
            assert!(n > 0);
            request.extend_from_slice(&chunk[..n]);
            if let Some(pos) = request.windows(4).position(|s| s == b"\r\n\r\n") {
                let headers = String::from_utf8_lossy(&request[..pos]);
                let length = headers
                    .lines()
                    .find_map(|l| {
                        l.to_lowercase()
                            .strip_prefix("content-length:")
                            .map(|v| v.trim().parse::<usize>().unwrap())
                    })
                    .unwrap();
                if request.len() < pos + 4 + length {
                    continue;
                }
                assert!(headers.starts_with("POST /v1/leases/claim HTTP/1.1"));
                assert!(
                    headers
                        .to_lowercase()
                        .contains("authorization: bearer fixture-token")
                );
                let body: Value = serde_json::from_slice(&request[pos + 4..]).unwrap();
                assert_eq!(
                    body,
                    json!({"lease_key":expected,"holder_id":"a","ttl_secs":60})
                );
                break;
            }
        }
        let body=json!({"acquired":true,"lease_key":expected,"holder_id":"a","fencing_token":1,"expires_at":120,"server_time":60}).to_string();
        socket
            .write_all(
                format!(
                    "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                    body.len(),
                    body
                )
                .as_bytes(),
            )
            .await
            .unwrap();
    });
    let c = LeaseClient::new(
        HttpLeaseTransport {
            http: reqwest::Client::builder().no_proxy().build().unwrap(),
            server,
            token: "fixture-token".into(),
        },
        vec![7; 32],
    );
    assert!(matches!(
        c.claim("ha_leader", "s", "a", 60).await.unwrap(),
        LeaseGrant::Acquired {
            fencing_token: 1,
            ..
        }
    ));
    handler.await.unwrap();
}

#[tokio::test]
async fn http_rejects_insecure_urls_redirects_and_oversized_bodies() {
    let root = tempfile::tempdir().unwrap();
    std::fs::write(
        root.path().join("sync-account.json"),
        br#"{"email":"test@example.test","token":"fixture"}"#,
    )
    .unwrap();
    std::fs::write(root.path().join("web-vault.key"), [1; 32]).unwrap();
    for server in [
        "http://example.test",
        "https://user:pass@example.test",
        "https://example.test/?token=secret",
    ] {
        std::fs::write(
            root.path().join("settings.json"),
            json!({"syncServer":server}).to_string(),
        )
        .unwrap();
        assert!(matches!(
            LeaseClient::load(root.path()),
            Err(LeaseError::InvalidRequest)
        ));
    }
    for oversized in [false, true] {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let server = format!("http://{}", listener.local_addr().unwrap());
        std::fs::write(
            root.path().join("settings.json"),
            json!({"syncServer":server}).to_string(),
        )
        .unwrap();
        let c = LeaseClient::load(root.path()).unwrap();
        let worker = tokio::spawn(async move {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut buf = [0; 4096];
            let _ = socket.read(&mut buf).await.unwrap();
            let response = if oversized {
                format!(
                    "HTTP/1.1 200 OK\r\nContent-Length: 65537\r\nConnection: close\r\n\r\n{}",
                    "x".repeat(65537)
                )
            } else {
                "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:1/forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".into()
            };
            let _ = socket.write_all(response.as_bytes()).await;
        });
        let result = c.claim("task_claim", "id", "a", 15).await;
        if oversized {
            assert!(matches!(result, Err(LeaseError::InvalidResponse)));
        } else {
            assert!(matches!(result, Err(LeaseError::Http(302))));
        }
        worker.await.unwrap();
    }
}
