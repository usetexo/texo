use super::*;
use crate::provider::Provider;

fn account(id: &str, priority: u32) -> GoAccount {
    GoAccount {
        profile_id: id.into(),
        label: String::new(),
        priority,
        enabled: true,
        pool: Some("team".into()),
    }
}

#[test]
fn saving_two_go_accounts_keeps_both_snapshots() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("config.json");
    for alias in ["primary", "backup"] {
        let mut p = Provider::new(
            format!("fixture-{alias}"),
            "http://localhost/v1".into(),
            "kimi-k2.6".into(),
        )
        .unwrap();
        p.kind = ProviderKind::OpencodeGo;
        p.account = Some(account(alias, 1));
        save_model(&path, &p, true).unwrap();
    }
    let saved = load(Some(path)).unwrap();
    assert_eq!(saved.provider_profiles.len(), 2);
    for alias in ["primary", "backup"] {
        let selected = saved.for_account(alias).unwrap();
        assert!(selected.api_key == Some(format!("fixture-{alias}")));
    }
    assert!(
        !crate::settings::metadata(&saved)
            .to_string()
            .contains("fixture-")
    );
}

async fn exercise_pool(statuses: &[(u16, bool)], pinned: bool) -> Vec<Result<String>> {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap());
    let steps = statuses.to_vec();
    let server = tokio::spawn(async move {
        for (status, backup) in steps {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut buf = Vec::new();
            while !buf.windows(4).any(|w| w == b"\r\n\r\n") {
                assert_ne!(socket.read_buf(&mut buf).await.unwrap(), 0);
            }
            assert_eq!(
                String::from_utf8_lossy(&buf).contains("fixture-backup"),
                backup
            );
            let body = match status {
                206 => {
                    "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"visible\"}}]}\n\ndata: {\"error\":{\"code\":\"rate_limit_error\"}}\n\n"
                }
                200 => r#"{"choices":[{"message":{"content":"ok"},"finish_reason":"stop"}]}"#,
                402 => r#"{"error":{"code":"insufficient_balance","message":"fixture-primary"}}"#,
                _ => r#"{"error":{"code":"invalid_request","message":"fixture-primary"}}"#,
            };
            let content_type = if status == 206 {
                "text/event-stream"
            } else {
                "application/json"
            };
            socket.write_all(format!("HTTP/1.1 {status} Test\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len()).as_bytes()).await.unwrap();
        }
    });
    let mut cfg = Config {
        provider: ProviderKind::OpencodeGo,
        account: Some(account("primary", 0)),
        api_key: Some("fixture-primary".into()),
        base_url: Some(url.clone()),
        ..Default::default()
    };
    cfg.provider_profiles.push(ProviderProfile {
        provider: cfg.provider,
        account: Some(account("backup", 1)),
        base_url: cfg.base_url.clone(),
        api_key: Some("fixture-backup".into()),
        ..Default::default()
    });
    if pinned {
        cfg.pin("primary").unwrap();
    }
    let mut p = Provider::new(cfg.credentials().0.unwrap(), url, "kimi-k2.6".into()).unwrap();
    p.kind = cfg.provider;
    p.configure_account(&cfg);
    // Snapshot queries do not consume even the first request in the fixture.
    for _ in 0..3 {
        let snapshot = p.pool_snapshot();
        assert!(snapshot["last_attempted"].is_null());
        assert_eq!(snapshot["members"].as_array().unwrap().len(), 2);
        assert!(!snapshot.to_string().contains("fixture"));
    }
    let mut results = Vec::new();
    let calls = if statuses.last() == Some(&(200, true)) {
        2
    } else {
        1
    };
    for _ in 0..calls {
        let mut output = String::new();
        results.push(
            p.respond_unretried(&[], &[], |s| {
                output.push_str(s);
                Ok(())
            })
            .await
            .map(|r| r.message.text),
        );
        if statuses[0].0 == 206 {
            assert_eq!(output, "visible");
            assert_eq!(
                p.pool_snapshot()["last_attempted"],
                Provider::profile_alias("primary")
            );
        }
    }
    tokio::time::timeout(std::time::Duration::from_secs(2), server)
        .await
        .unwrap()
        .unwrap();
    results
}

#[tokio::test]
async fn go_pool_retries_with_another_account_after_quota() {
    for status in [429, 402] {
        for response in exercise_pool(&[(status, false), (200, true), (200, true)], false).await {
            assert_eq!(response.unwrap(), "ok");
        }
    }
}

#[tokio::test]
async fn pinned_or_invalid_requests_never_rotate() {
    for (status, pinned) in [(429, true), (400, false)] {
        let error = exercise_pool(&[(status, false)], pinned)
            .await
            .pop()
            .unwrap()
            .unwrap_err()
            .to_string();
        assert!(error.contains(&status.to_string()));
        assert!(!error.contains("fixture"));
    }
}

#[tokio::test]
async fn visible_limit_never_replays_on_the_backup() {
    assert!(
        exercise_pool(&[(206, false)], false)
            .await
            .pop()
            .unwrap()
            .is_err()
    );
}

#[test]
fn failed_selection_keeps_original_config() {
    let mut cfg = Config {
        provider: ProviderKind::OpencodeGo,
        account: Some(account("primary", 0)),
        model: Some("kimi-k2.6".into()),
        ..Default::default()
    };
    let before = serde_json::to_value(&cfg).unwrap();
    assert!(cfg.pin("missing").is_err());
    assert_eq!(serde_json::to_value(&cfg).unwrap(), before);
}

#[tokio::test]
async fn exhausted_pool_reports_masked_accounts() {
    let error = exercise_pool(&[(402, false), (429, true)], false)
        .await
        .pop()
        .unwrap()
        .unwrap_err()
        .to_string();
    assert!(error.contains("冷却") && error.matches("套餐#").count() == 2);
    assert!(!error.contains("fixture") && !error.contains("primary") && !error.contains("backup"));
}

#[test]
fn legacy_go_id_survives_key_rotation_and_new_account() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("config.json");
    let go =
        serde_json::json!({"provider":"opencode-go","model":"kimi-k2.6","api_key":"fixture-old"});
    crate::workspace::save(&path, &go).unwrap();
    let legacy = load(Some(path.clone()))
        .unwrap()
        .account
        .unwrap()
        .profile_id;
    let mut p = Provider::new(
        "fixture-new".into(),
        crate::settings::default_url(ProviderKind::OpencodeGo).into(),
        "kimi-k2.6".into(),
    )
    .unwrap();
    p.kind = ProviderKind::OpencodeGo;
    save_model(&path, &p, true).unwrap();
    p.account = Some(account("another", 1));
    save_model(&path, &p, true).unwrap();
    let mut selected = load(Some(path)).unwrap();
    selected.pin(&legacy).unwrap();
    assert!(selected.api_key.as_deref() == Some("fixture-new"));
    assert_eq!(selected.provider_profiles.len(), 2);
}

#[tokio::test]
async fn fixed_account_reviewer_inherits_machine_route_and_keeps_account() {
    let base = "http://localhost:10/v1";
    let cfg = Config {
        account: Some(account("backup", 1)),
        pinned: true,
        provider: ProviderKind::OpencodeGo,
        base_url: Some(base.into()),
        model: Some("kimi-k2.6".into()),
        api_key: Some("fixture-backup".into()),
        global_permission_review: Some(PermissionReview {
            model: Some("kimi-k2.6".into()),
            provider: Some(ProviderKind::OpencodeGo),
            base_url: Some(base.into()),
            review_tokens: 4321,
            ..Default::default()
        }),
        ..Default::default()
    };
    let provider = crate::settings::saved_provider(&cfg).await.unwrap();
    assert_eq!(provider.permission_review.review_tokens, 4321);
    assert_eq!(provider.review_settings(), PermissionReview::default());
    assert_eq!(
        provider.review_provider.as_ref().unwrap().pool_snapshot()["fixed"],
        Provider::profile_alias("backup")
    );
}
