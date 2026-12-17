//! Read-only quota probes that invoke unmodified official provider CLIs.
//! Never reads or extracts OAuth tokens, refresh tokens, keychains or cookies.
use super::{Quota, Window, digest};
use anyhow::{Context, Result, bail, ensure};
use serde_json::{Value, json};
use std::{path::Path, process::Stdio, time::Duration};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};

const MAX_OUTPUT_BYTES: u64 = 256 * 1024;
const DEFAULT_FIVE_HOUR_SECS: u64 = 5 * 3600;

async fn read_bounded<R: tokio::io::AsyncRead + Unpin>(reader: R) -> Result<Vec<u8>> {
    let mut bytes = Vec::new();
    reader.take(MAX_OUTPUT_BYTES + 1).read_to_end(&mut bytes).await?;
    ensure!(
        bytes.len() as u64 <= MAX_OUTPUT_BYTES,
        "Provider quota output exceeded size limit"
    );
    Ok(bytes)
}

fn concise_error(bytes: &[u8]) -> String {
    let text = String::from_utf8_lossy(bytes);
    let line = text
        .lines()
        .map(str::trim)
        .filter(|line| !line.is_empty())
        .next_back()
        .unwrap_or_default();
    let trimmed: String = line.chars().take(180).collect();
    trimmed
}

fn group_matches_model(group: &Value, model: &str) -> bool {
    let needle = model.trim().to_ascii_lowercase();
    if needle.is_empty() {
        return true;
    }
    let name = group["name"].as_str().unwrap_or_default().to_ascii_lowercase();
    let desc = group["description"]
        .as_str()
        .unwrap_or_default()
        .to_ascii_lowercase();
    if name.contains(&needle) || desc.contains(&needle) {
        return true;
    }
    let has_third_party = needle.contains("claude")
        || needle.contains("opus")
        || needle.contains("sonnet")
        || needle.contains("haiku")
        || needle.contains("gpt")
        || needle.contains("openai");
    if (needle.contains("gemini") || (needle.contains("orchestrator") && !has_third_party))
        && name.contains("gemini")
    {
        return true;
    }
    if has_third_party && (name.contains("claude") || name.contains("gpt")) {
        return true;
    }
    false
}

fn short_group_name(name: &str) -> &str {
    let lower = name.to_ascii_lowercase();
    if lower.contains("gemini") {
        "Gemini"
    } else if lower.contains("claude") || lower.contains("gpt") {
        "Claude/GPT"
    } else {
        name.trim()
    }
}

pub(crate) fn parse_antigravity_usage(
    value: &Value,
    scope: &str,
    model: Option<&str>,
    time: u64,
) -> Result<Quota> {
    ensure!(
        value["status"] == "SUCCESS" && value["command"]["name"] == "usage",
        "Antigravity usage response status is unsuccessful"
    );
    let groups = value["command"]["data"]["groups"]
        .as_array()
        .context("Antigravity usage response is missing quota groups")?;
    let selected: Vec<&Value> = match model.map(str::trim).filter(|m| !m.is_empty()) {
        Some(target) => {
            let matched: Vec<&Value> = groups
                .iter()
                .filter(|g| group_matches_model(g, target))
                .collect();
            if matched.is_empty() {
                groups.iter().collect()
            } else {
                matched
            }
        }
        None => groups.iter().collect(),
    };

    let mut windows = Vec::new();
    for group in selected {
        let group_name = group["name"].as_str().unwrap_or("Antigravity").trim();
        let group_short = short_group_name(group_name);
        let Some(buckets) = group["buckets"].as_array() else {
            continue;
        };
        for bucket in buckets {
            if bucket["disabled"] == true {
                continue;
            }
            let bucket_id = bucket["id"]
                .as_str()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .context("Antigravity quota bucket is missing id")?;
            let fraction = bucket["remaining_fraction"]
                .as_f64()
                .filter(|v| v.is_finite() && (0.0..=1.0).contains(v))
                .context("Antigravity quota bucket has invalid remaining_fraction")?;
            let window_kind = bucket["window"].as_str().unwrap_or_default();
            let duration_minutes = match window_kind {
                "5h" => Some(300),
                "weekly" => Some(10080),
                _ => None,
            };
            let resets_at = if let Some(reset) =
                texo_proto::teams::quota_reset_seconds(&bucket["reset_time"])
            {
                ensure!(
                    reset > time,
                    "Antigravity quota window reset time has expired"
                );
                reset
            } else if window_kind == "5h"
                && (fraction - 1.0).abs() < f64::EPSILON
                && bucket["reset_time"].is_null()
            {
                time.saturating_add(DEFAULT_FIVE_HOUR_SECS)
            } else {
                bail!("Antigravity quota window is missing reset_time");
            };
            let period_label = match window_kind {
                "5h" => "5-Hour",
                "weekly" => "Weekly",
                _ => bucket["name"].as_str().unwrap_or(bucket_id),
            };
            windows.push(Window {
                id: format!("antigravity/{bucket_id}"),
                remaining: fraction * 100.0,
                resets_at,
                duration_minutes,
                label: Some(format!("{group_short} · {period_label}")),
            });
        }
    }
    ensure!(
        !windows.is_empty(),
        "Antigravity usage returned no active quota windows"
    );
    Ok(Quota {
        account: digest(format!("antigravity-scope:{scope}").as_bytes()),
        windows,
    })
}

pub(crate) async fn probe_antigravity(
    binary: &Path,
    environment: &[(String, String)],
    scope: &str,
    model: Option<&str>,
    time: u64,
) -> Result<Quota> {
    let mut cmd = crate::panel_host::command(binary);
    cmd.args(["usage", "--json"])
        .envs(environment.iter().map(|(k, v)| (k, v)))
        .env_remove("TEXO_SESSION")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);
    let mut child = crate::panel_host::spawn(&mut cmd)
        .context("Cannot start Antigravity CLI for quota check")?;
    let stdout = child.stdout.take().context("missing agy stdout")?;
    let stderr = child.stderr.take().context("missing agy stderr")?;
    let outcome = tokio::time::timeout(Duration::from_secs(20), async {
        let (out_res, err_res, status_res) =
            tokio::join!(read_bounded(stdout), read_bounded(stderr), child.wait());
        let out = out_res?;
        let err = err_res.unwrap_or_default();
        let status = status_res?;
        if !status.success() {
            let detail = concise_error(&err);
            let fallback = concise_error(&out);
            let msg = if !detail.is_empty() { detail } else { fallback };
            if msg.is_empty() {
                bail!("Antigravity quota check exited with status {}", status);
            } else {
                bail!("Antigravity quota check failed: {msg}");
            }
        }
        let value: Value = serde_json::from_slice(&out)
            .context("Invalid JSON returned by agy usage --json")?;
        parse_antigravity_usage(&value, scope, model, time)
    })
    .await;
    let _ = child.start_kill();
    let _ = child.wait().await;
    outcome.context("Antigravity quota query timed out")?
}

pub(crate) fn parse_grok_billing(result: &Value, scope: &str, time: u64) -> Result<Quota> {
    let config = &result["config"];
    let percent = config["creditUsagePercent"]
        .as_f64()
        .filter(|v| v.is_finite() && (0.0..=100.0).contains(v))
        .context("Grok billing response is missing creditUsagePercent")?;
    let period = &config["currentPeriod"];
    let (id, label, duration_minutes) = match period["type"].as_str() {
        Some("USAGE_PERIOD_TYPE_WEEKLY") => ("grok/weekly", "本周额度", Some(10080)),
        Some("USAGE_PERIOD_TYPE_MONTHLY") => ("grok/monthly", "本月额度", Some(43200)),
        _ => ("grok/credits", "套餐额度", None),
    };
    let reset_val = period
        .get("end")
        .filter(|v| !v.is_null())
        .or_else(|| config.get("billingPeriodEnd"));
    let resets_at = reset_val
        .and_then(texo_proto::teams::quota_reset_seconds)
        .filter(|t| *t > time)
        .context("Grok quota reset time is missing or expired")?;
    Ok(Quota {
        account: digest(format!("grok-scope:{scope}").as_bytes()),
        windows: vec![Window {
            id: id.into(),
            remaining: (100.0 - percent).clamp(0.0, 100.0),
            resets_at,
            duration_minutes,
            label: Some(label.into()),
        }],
    })
}

async fn read_rpc_reply(
    lines: &mut tokio::io::Lines<BufReader<tokio::process::ChildStdout>>,
    expected_id: u64,
) -> Result<Value> {
    while let Some(line) = lines.next_line().await? {
        if line.len() as u64 > MAX_OUTPUT_BYTES {
            bail!("Grok RPC response exceeded size limit");
        }
        let Ok(value) = serde_json::from_str::<Value>(&line) else {
            continue;
        };
        if value["id"].as_u64() != Some(expected_id) {
            continue;
        }
        if let Some(error) = value.get("error").filter(|v| !v.is_null()) {
            let msg = error["message"]
                .as_str()
                .unwrap_or("Grok RPC request rejected");
            bail!("{msg}");
        }
        return Ok(value["result"].clone());
    }
    bail!("Grok exited before replying to RPC {expected_id}")
}

pub(crate) async fn probe_grok(
    binary: &Path,
    environment: &[(String, String)],
    cwd: &Path,
    scope: &str,
    time: u64,
) -> Result<Quota> {
    let mut cmd = crate::panel_host::command(binary);
    cmd.args(["--no-auto-update", "agent", "--no-leader", "stdio"])
        .current_dir(cwd)
        .envs(environment.iter().map(|(k, v)| (k, v)))
        .env_remove("TEXO_SESSION")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);
    let mut child = crate::panel_host::spawn(&mut cmd)
        .context("Cannot start Grok CLI for quota check")?;
    let mut stdin = child.stdin.take().context("missing grok stdin")?;
    let stdout = child.stdout.take().context("missing grok stdout")?;
    let stderr = child.stderr.take();
    let mut lines = BufReader::new(stdout).lines();

    let result = tokio::time::timeout(Duration::from_secs(15), async {
        let init = json!({
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": {"protocolVersion": 1, "clientCapabilities": {}}
        });
        stdin
            .write_all(format!("{init}\n").as_bytes())
            .await?;
        stdin.flush().await?;
        read_rpc_reply(&mut lines, 1).await?;

        let billing = json!({
            "jsonrpc": "2.0",
            "id": 2,
            "method": "_x.ai/billing",
            "params": {}
        });
        stdin
            .write_all(format!("{billing}\n").as_bytes())
            .await?;
        stdin.flush().await?;
        let reply = read_rpc_reply(&mut lines, 2).await?;
        parse_grok_billing(&reply, scope, time)
    })
    .await;

    drop(stdin);
    let _ = child.start_kill();
    let _ = child.wait().await;
    let err_detail = if let Some(stderr) = stderr {
        read_bounded(stderr)
            .await
            .map(|b| concise_error(&b))
            .unwrap_or_default()
    } else {
        String::new()
    };
    match result {
        Ok(Ok(quota)) => Ok(quota),
        Ok(Err(err)) => {
            if !err_detail.is_empty() {
                bail!("{err} ({err_detail})")
            } else {
                Err(err)
            }
        }
        Err(_) => bail!("Grok quota query timed out"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    fn sample_agy_payload() -> Value {
        json!({
            "status": "SUCCESS",
            "command": {
                "name": "usage",
                "data": {
                    "groups": [
                        {
                            "name": "Gemini Models",
                            "description": "Models within this group: Gemini 4 Neon, Gemini 4 Carbon, Orchestrator (Neon)",
                            "buckets": [
                                {"id": "gemini-weekly", "name": "Weekly Limit Remaining", "window": "weekly", "remaining_fraction": 0.50945, "reset_time": "2099-12-13T04:33:13Z"},
                                {"id": "gemini-5h", "name": "Five Hour Limit Remaining", "window": "5h", "remaining_fraction": 0.97427, "reset_time": "2099-12-07T21:39:01Z"}
                            ]
                        },
                        {
                            "name": "Claude and GPT models",
                            "description": "Models within this group: Claude Opus 5.5, Claude Sonnet 5.5",
                            "buckets": [
                                {"id": "3p-weekly", "name": "Weekly Limit Remaining", "window": "weekly", "remaining_fraction": 0.0, "reset_time": "2099-12-08T04:02:26Z"},
                                {"id": "3p-5h", "name": "Five Hour Limit Remaining", "window": "5h", "disabled": true, "remaining_fraction": 1.0}
                            ]
                        }
                    ]
                }
            }
        })
    }

    #[test]
    fn parses_antigravity_groups_skips_disabled_and_filters_model() {
        let now = 1_800_000_000;
        let all = parse_antigravity_usage(&sample_agy_payload(), "scope-a", None, now).unwrap();
        assert_eq!(all.account, digest(b"antigravity-scope:scope-a"));
        // Disabled 3p-5h bucket must be omitted rather than misreported as 100% available.
        assert_eq!(all.windows.len(), 3);
        assert_eq!(all.windows[0].id, "antigravity/gemini-weekly");
        assert_eq!(all.windows[0].duration_minutes, Some(10080));
        assert_eq!(all.windows[0].label.as_deref(), Some("Gemini · Weekly"));
        assert!((all.windows[0].remaining - 50.945).abs() < 0.001);
        assert_eq!(all.windows[1].id, "antigravity/gemini-5h");
        assert_eq!(all.windows[1].duration_minutes, Some(300));
        assert_eq!(all.windows[2].id, "antigravity/3p-weekly");
        assert_eq!(all.windows[2].remaining, 0.0);

        let gemini_only =
            parse_antigravity_usage(&sample_agy_payload(), "scope-a", Some("gemini-4-neon"), now)
                .unwrap();
        assert_eq!(gemini_only.windows.len(), 2);
        assert!(gemini_only.windows.iter().all(|w| w.id.contains("gemini")));

        let mut bad = sample_agy_payload();
        bad["status"] = json!("ERROR");
        assert!(parse_antigravity_usage(&bad, "scope-a", None, now).is_err());
    }

    #[tokio::test]
    async fn probe_antigravity_and_grok_execute_isolated_binaries_without_secrets() {
        let dir = tempfile::tempdir().unwrap();
        let agy_bin = dir.path().join("mock-agy");
        let payload = sample_agy_payload();
        std::fs::write(
            &agy_bin,
            format!(
                "#!/bin/sh\nif [ \"$1\" = \"usage\" ] && [ \"$2\" = \"--json\" ]; then\n  cat <<'EOF'\n{payload}\nEOF\nelse\n  echo \"bad args: $*\" >&2; exit 2\nfi\n"
            ),
        )
        .unwrap();
        std::fs::set_permissions(&agy_bin, std::fs::Permissions::from_mode(0o700)).unwrap();

        let now = 1_800_000_000;
        let quota = probe_antigravity(&agy_bin, &[], "scope-local", None, now)
            .await
            .unwrap();
        assert_eq!(quota.windows.len(), 3);

        let grok_bin = dir.path().join("mock-grok");
        std::fs::write(
            &grok_bin,
            r#"#!/usr/bin/env python3
import sys, json
for line in sys.stdin:
    req = json.loads(line)
    m = req.get("method")
    if m == "initialize":
        res = {"protocolVersion": 1}
    elif m == "_x.ai/billing":
        res = {"config": {"creditUsagePercent": 32.5, "currentPeriod": {"type": "USAGE_PERIOD_TYPE_WEEKLY", "end": "2099-12-10T00:00:00Z"}}}
    else:
        raise RuntimeError(f"unexpected {m}")
    print(json.dumps({"jsonrpc": "2.0", "id": req["id"], "result": res}), flush=True)
"#,
        )
        .unwrap();
        std::fs::set_permissions(&grok_bin, std::fs::Permissions::from_mode(0o700)).unwrap();

        let grok_quota = probe_grok(&grok_bin, &[], dir.path(), "scope-local", now)
            .await
            .unwrap();
        assert_eq!(grok_quota.windows.len(), 1);
        assert_eq!(grok_quota.windows[0].id, "grok/weekly");
        assert!((grok_quota.windows[0].remaining - 67.5).abs() < 1e-6);
        assert_eq!(grok_quota.windows[0].duration_minutes, Some(10080));
        assert_eq!(grok_quota.windows[0].label.as_deref(), Some("本周额度"));
    }

    #[tokio::test]
    async fn probe_antigravity_surfaces_403_errors_for_circuit_breaker() {
        let dir = tempfile::tempdir().unwrap();
        let agy_bin = dir.path().join("fail-agy");
        std::fs::write(
            &agy_bin,
            "#!/bin/sh\necho 'HTTP 403 Forbidden: Terms of Service' >&2\nexit 1\n",
        )
        .unwrap();
        std::fs::set_permissions(&agy_bin, std::fs::Permissions::from_mode(0o700)).unwrap();

        let err = probe_antigravity(&agy_bin, &[], "scope-local", None, 1_800_000_000)
            .await
            .unwrap_err();
        assert!(err.to_string().contains("403"));
    }
}
