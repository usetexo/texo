//! On-demand subscription probe. Only Claude Code performs its own /usage
//! operation. The panel monitor remains a passive reader of its native cache.
use super::*;
use crate::agent_router::{MAX_AGE, Quota, Window, digest, now};
use anyhow::ensure;

const REQUEST: &[u8] = b"{\"type\":\"control_request\",\"request_id\":\"texo-quota\",\"request\":{\"subtype\":\"get_usage\",\"skip_behaviors\":true}}\n";

async fn query(binary: &Path, cwd: &Path) -> Result<Value> {
    let mut child = Command::new(std::path::absolute(binary)?)
        .args([
            "-p",
            "--safe-mode",
            "--no-session-persistence",
            "--strict-mcp-config",
            "--tools",
            "",
            "--verbose",
            "--input-format",
            "stream-json",
            "--output-format",
            "stream-json",
        ])
        .current_dir(cwd)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .kill_on_drop(true)
        .spawn()
        .context("Cannot start Claude Code")?;
    child
        .stdin
        .take()
        .context("Claude stdin")?
        .write_all(REQUEST)
        .await?;
    let mut bytes = Vec::new();
    child
        .stdout
        .take()
        .context("Claude stdout")?
        .take(MAX_SNAPSHOT_BYTES + 1)
        .read_to_end(&mut bytes)
        .await?;
    ensure!(
        bytes.len() as u64 <= MAX_SNAPSHOT_BYTES,
        "Claude get_usage response is too large"
    );
    ensure!(
        child.wait().await?.success(),
        "Claude Code quota query exited unsuccessfully; check claude --version and claude auth status"
    );
    for line in bytes.split(|b| *b == b'\n').filter(|line| !line.is_empty()) {
        let frame: Value = serde_json::from_slice(line).context("Invalid Claude Code quota response format")?;
        let reply = &frame["response"];
        if frame["type"] != "control_response" || reply["request_id"] != "texo-quota" {
            continue;
        }
        ensure!(
            reply["subtype"] == "success",
            "Claude Code rejected get_usage; check version and login status and run /usage in its native terminal"
        );
        let usage = &reply["response"];
        ensure!(
            usage["rate_limits_available"] == true && usage["rate_limits"].is_object(),
            "Claude Code returned no plan windows; run claude auth status and /usage on the target machine to check subscription account and network"
        );
        return Ok(usage["rate_limits"].clone());
    }
    bail!("Claude Code did not respond to get_usage; check version and run /usage in its native terminal")
}

fn account(metadata: &Value) -> Result<&str> {
    metadata["oauthAccount"]["accountUuid"]
        .as_str()
        .filter(|s| !s.is_empty())
        .context(
            "claude_quota_unknown; run claude auth status on the execution machine, sign in to the subscription account and open /usage",
        )
}

fn reason(value: &Value, time: u64) -> Option<&'static str> {
    let reason = texo_proto::teams::claude_quota_reason(value, time);
    if value["checked_at"]
        .as_u64()
        .is_some_and(|t| time.saturating_sub(t) > MAX_AGE)
    {
        return Some("claude_quota_stale");
    }
    reason
}

pub(crate) async fn routing_quota(
    binary: &Path,
    cwd: &Path,
) -> Result<(Quota, u64, Option<String>)> {
    let config = crate::claude_costs::config_dir();
    let result = probe(
        binary,
        cwd,
        &config,
        &metadata_path(&config),
        &texo_proto::paths::root(),
    )
    .await?;
    ensure!(
        subscription_auth(cwd),
        "claude_quota_unknown; authentication configuration changed; verify the Claude account for the target directory"
    );
    Ok(result)
}

async fn probe(
    binary: &Path,
    cwd: &Path,
    config: &Path,
    meta_path: &Path,
    root: &Path,
) -> Result<(Quota, u64, Option<String>)> {
    let read_meta = || async {
        read_json(meta_path)
            .await
            .context("claude_quota_unknown; Claude account metadata is unreadable")?
            .context("claude_quota_unknown; run claude auth status on the execution machine, then open /usage")
    };
    let before = read_meta().await?;
    let identity = account(&before)?;
    let path = cache_path_for(config, root, Some(&before));
    let mut source = Source::default();
    let mut value = source
        .load_at(&path, claude_snapshot(&before, wall_time_ms()))
        .await;
    if let Some(denial) = reason(&value, now()).filter(|r| *r != "claude_quota_stop_line") {
        let limits = tokio::time::timeout(Duration::from_secs(12), query(binary, cwd))
            .await
            .context("Claude Code get_usage timed out; check login and network on the execution machine")
            .and_then(|r| r)
            .with_context(|| denial)?;
        let after = read_meta().await?;
        ensure!(
            path == cache_path_for(config, root, Some(&after)) && account(&after)? == identity,
            "claude_quota_unknown; account changed during collection; verify and refresh again"
        );
        // A successful control response has no collection timestamp. Corroborate
        // it against Claude's account-bound, timestamped native record. Never
        // timestamp a response, partial window or cache read with our clock.
        let native = claude_snapshot(&after, wall_time_ms()).context(
            "claude_quota_stale; Claude has not written a recent quota report for this account; open /usage in its native terminal and retry",
        )?;
        let checked = native["checked_at"]
            .as_u64()
            .context("claude_quota_unknown")?;
        let observed = native_windows(&limits, checked)
            .context("claude_quota_unknown; Claude returned incomplete plan windows")?;
        ensure!(
            native == observed,
            "claude_quota_unknown; quota returned by Claude does not match the account cache; verify /usage in its native terminal and retry"
        );
        ensure!(
            reason(&native, now()) != Some("claude_quota_stale"),
            "claude_quota_stale; Claude's original collection time is still stale; open /usage in its native terminal and retry"
        );
        value = source.load_at(&path, Some(native)).await;
    }
    ensure!(
        cache_path_for(config, root, Some(&read_meta().await?)) == path,
        "claude_quota_unknown; account changed; verify /usage on the target machine and retry"
    );
    let time = now();
    let reason = reason(&value, time).map(str::to_owned);
    let checked = value["checked_at"]
        .as_u64()
        .context("claude_quota_unknown")?;
    let windows = value["windows"]
        .as_array()
        .context("claude_quota_unknown")?
        .iter()
        .map(|w| {
            let id = w["id"].as_str().context("claude_quota_unknown")?;
            let used = w["utilization"]
                .as_f64()
                .filter(|u| (0.0..=1.0).contains(u))
                .context("claude_quota_unknown")?;
            let resets_at =
                texo_proto::teams::quota_reset_seconds(&w["resets_at"]).unwrap_or_else(|| {
                    if id == "five_hour" && used == 0.0 && w["resets_at"].is_null() {
                        checked.saturating_add(5 * 3600)
                    } else {
                        0
                    }
                });
            Ok(Window {
                id: id.into(),
                remaining: 100.0 * (1.0 - used),
                resets_at,
                duration_minutes: match id {
                    "five_hour" => Some(300),
                    id if id.starts_with("seven_day") => Some(10080),
                    _ => None,
                },
                label: None,
            })
        })
        .collect::<Result<Vec<_>>>()?;
    Ok((
        Quota {
            account: digest(format!("claude-account:{identity}").as_bytes()),
            windows,
        },
        checked,
        reason,
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn metadata(account: &str, checked: u64, percent: u8) -> Value {
        let reset = now() + 3600;
        json!({"oauthAccount":{"accountUuid":account},
            "cachedUsageUtilization":{"accountUuid":account,"fetchedAtMs":checked*1000,
            "utilization":{"five_hour":{"utilization":6,"resets_at":reset},
                "seven_day":{"utilization":28,"resets_at":reset},
                "limits":[{"kind":"weekly_scoped","percent":percent,"resets_at":reset,
                           "scope":{"model":{"display_name":"Fable"}}}]}}})
    }

    struct Fixture {
        dir: tempfile::TempDir,
        cli: PathBuf,
        meta: PathBuf,
    }
    impl Fixture {
        fn new(after: &Value) -> Self {
            let dir = tempfile::tempdir().unwrap();
            let root = dir.path();
            let cli = root.join("claude");
            let meta = root.join(".claude.json");
            write_json(&meta, &metadata("a", now() - 301, 5)).unwrap();
            write_json(&root.join("after"), after).unwrap();
            let limits = &after["cachedUsageUtilization"]["utilization"];
            let response = json!({"type":"control_response","response":{
                "subtype":"success","request_id":"texo-quota","response":{
                    "rate_limits_available":true,"rate_limits":limits}}});
            write_json(&root.join("response"), &response).unwrap();
            // The fake provider implements exactly one read-only operation.
            std::fs::write(&cli, r#"#!/bin/sh
set -eu
test "$*" = "-p --safe-mode --no-session-persistence --strict-mcp-config --tools  --verbose --input-format stream-json --output-format stream-json"
cat > received
cp after .claude.json
cat response
"#).unwrap();
            std::fs::set_permissions(&cli, std::fs::Permissions::from_mode(0o700)).unwrap();
            Self { dir, cli, meta }
        }
        async fn run(&self) -> Result<(Quota, u64, Option<String>)> {
            let root = self.dir.path();
            probe(&self.cli, root, root, &self.meta, root).await
        }
    }

    #[tokio::test]
    async fn stale_probe_reaches_panel_admission_with_only_a_usage_control_request() {
        for (percent, denial) in [
            (59, None),
            (60, Some("claude_quota_stop_line")),
            (70, Some("claude_quota_stop_line")),
        ] {
            let checked = now() - 3;
            let f = Fixture::new(&metadata("a", checked, percent));
            let (quota, stamp, reason) = f.run().await.unwrap();
            assert_eq!(stamp, checked);
            assert_eq!(reason.as_deref(), denial);
            assert_eq!(quota.windows.len(), 3);
            let root = f.dir.path();
            let request: Value =
                serde_json::from_slice(&std::fs::read(root.join("received")).unwrap()).unwrap();
            assert_eq!(
                request,
                json!({"type":"control_request","request_id":"texo-quota",
                "request":{"subtype":"get_usage","skip_behaviors":true}})
            );
            let panel = Source::default().load(root, &f.meta, root, true).await;
            assert_eq!(panel["checked_at"], checked);
            assert_eq!(texo_proto::teams::claude_quota_reason(&panel, now()), denial);
            std::fs::remove_file(&f.cli).unwrap();
            assert_eq!(
                f.run().await.unwrap().1,
                checked,
                "fresh observations need no child"
            );
        }
    }

    #[tokio::test]
    async fn unchanged_unreadable_switched_or_unconfirmed_measurements_fail_closed() {
        let stale = Fixture::new(&metadata("a", now() - 301, 5));
        assert!(
            stale
                .run()
                .await
                .unwrap_err()
                .to_string()
                .contains("claude_quota_stale")
        );
        let changed = Fixture::new(&metadata("b", now() - 1, 5));
        assert!(
            changed
                .run()
                .await
                .unwrap_err()
                .to_string()
                .contains("claude_quota_unknown")
        );
        let f = Fixture::new(&metadata("a", now(), 5));
        let before = std::fs::read(&f.meta).unwrap();
        std::fs::remove_file(&f.cli).unwrap();
        assert!(
            f.run()
                .await
                .unwrap_err()
                .to_string()
                .contains("claude_quota_stale")
        );
        assert_eq!(std::fs::read(&f.meta).unwrap(), before);
        let f = Fixture::new(&metadata("a", now(), 5));
        write_json(&f.dir.path().join("response"),&json!({"type":"control_response","response":{
            "subtype":"success","request_id":"another-request","response":{"rate_limits_available":true}}})).unwrap();
        assert!(f.run().await.is_err());
        std::fs::write(&f.meta, b"unreadable").unwrap();
        assert!(
            f.run()
                .await
                .unwrap_err()
                .to_string()
                .contains("claude_quota_unknown")
        );
    }

    #[tokio::test]
    async fn credentials_are_never_an_identity_or_quota_fallback() {
        let f = Fixture::new(&metadata("a", now(), 5));
        std::fs::remove_file(&f.meta).unwrap();
        let root = f.dir.path();
        write_json(
            &root.join(".credentials.json"),
            &json!({"oauthAccount":{"accountUuid":"a"},"claudeAiOauth":{}}),
        )
        .unwrap();
        assert!(
            f.run()
                .await
                .unwrap_err()
                .to_string()
                .contains("claude_quota_unknown")
        );
        assert!(!root.join("received").exists());
    }

    #[tokio::test]
    async fn refresh_requires_both_windows_valid_resets_and_matching_provider_data() {
        let mut missing = metadata("a", now() - 1, 5);
        missing["cachedUsageUtilization"]["utilization"]["seven_day"] = Value::Null;
        assert_eq!(
            Fixture::new(&missing).run().await.unwrap().2.as_deref(),
            Some("claude_quota_unknown")
        );
        let mut expired = metadata("a", now() - 1, 5);
        expired["cachedUsageUtilization"]["utilization"]["five_hour"]["resets_at"] =
            json!(now() - 1);
        assert_eq!(
            Fixture::new(&expired).run().await.unwrap().2.as_deref(),
            Some("claude_quota_reset_unknown")
        );
        let f = Fixture::new(&metadata("a", now() - 1, 65));
        write_json(&f.dir.path().join("after"), &metadata("a", now() - 1, 5)).unwrap();
        assert!(
            f.run()
                .await
                .unwrap_err()
                .to_string()
                .contains("claude_quota_unknown")
        );
    }
}
