//! Platform integration is limited to proxy discovery and the texo-owned TUN.
//! Never change an INPUT/FORWARD chain, global routing, or another app's config.
use anyhow::{Context, Result, ensure};
#[cfg(any(target_os = "linux", test))]
use serde_json::{Value, json};
use std::{collections::BTreeMap, path::Path, time::Duration};

#[derive(Clone, Default, PartialEq, Eq)]
pub struct Proxy {
    pub environment: BTreeMap<String, String>,
    pub warning: Option<String>,
}

fn validated_proxy(value: &str) -> Result<String> {
    let url = reqwest::Url::parse(value).context("Invalid system proxy address")?;
    ensure!(
        matches!(url.scheme(), "http" | "https" | "socks5" | "socks5h")
            && url.host_str().is_some()
            && url.query().is_none()
            && url.fragment().is_none(),
        "Unsupported system proxy protocol or address"
    );
    Ok(url.to_string())
}

#[cfg(any(target_os = "macos", test))]
pub fn parse_system_proxy(text: &str) -> Result<Proxy> {
    let mut values = BTreeMap::new();
    let mut exceptions = Vec::new();
    let mut in_exceptions = false;
    for line in text.lines().map(str::trim) {
        if line.starts_with("ExceptionsList :") {
            in_exceptions = true;
            continue;
        }
        if in_exceptions {
            if line == "}" {
                in_exceptions = false;
            } else if let Some((_, value)) = line.split_once(" : ") {
                if value != "<local>" && !value.contains([',', '\n', '\r']) {
                    exceptions.push(value.trim_start_matches("*."));
                }
            }
            continue;
        }
        if let Some((key, value)) = line.split_once(" : ") {
            values.insert(key, value);
        }
    }
    let mut proxy = Proxy::default();
    for (prefix, variable) in [("HTTP", "HTTP_PROXY"), ("HTTPS", "HTTPS_PROXY")] {
        if values.get(format!("{prefix}Enable").as_str()) != Some(&"1") {
            continue;
        }
        let host = values
            .get(format!("{prefix}Proxy").as_str())
            .context("System proxy host missing")?;
        let port: u16 = values
            .get(format!("{prefix}Port").as_str())
            .context("System proxy port missing")?
            .parse()?;
        ensure!(
            port != 0 && !host.contains(['/', '@', '?', '#', ' ', '\t', '\n', '\r']),
            "Invalid system proxy host or port"
        );
        let host = if host.contains(':') && !host.starts_with('[') {
            format!("[{host}]")
        } else {
            host.to_string()
        };
        // The HTTPS setting names the proxy for HTTPS destinations. The proxy
        // itself normally speaks HTTP CONNECT, not TLS.
        proxy.environment.insert(
            variable.into(),
            validated_proxy(&format!("http://{host}:{port}"))?,
        );
    }
    if proxy.environment.is_empty() && values.get("SOCKSEnable") == Some(&"1") {
        let host = values
            .get("SOCKSProxy")
            .context("System SOCKS proxy host missing")?;
        let port: u16 = values
            .get("SOCKSPort")
            .context("System SOCKS proxy port missing")?
            .parse()?;
        ensure!(
            port != 0 && !host.contains(['/', '@', '?', '#', ' ', '\t', '\n', '\r']),
            "Invalid system proxy host or port"
        );
        let host = if host.contains(':') && !host.starts_with('[') {
            format!("[{host}]")
        } else {
            host.to_string()
        };
        let url = validated_proxy(&format!("socks5://{host}:{port}"))?;
        proxy.environment.insert("HTTP_PROXY".into(), url.clone());
        proxy.environment.insert("HTTPS_PROXY".into(), url);
    }
    if proxy.environment.is_empty() && values.get("ProxyAutoConfigEnable") == Some(&"1") {
        proxy.warning = Some(
            "Only a PAC proxy is configured; enable a system HTTP or SOCKS proxy for the background network service".into(),
        );
    }
    if !proxy.environment.is_empty() {
        exceptions.extend([
            "localhost",
            "127.0.0.1",
            "::1",
            "100.64.0.0/10",
            "fd7a:115c:a1e0::/48",
        ]);
        proxy
            .environment
            .insert("NO_PROXY".into(), exceptions.join(","));
    }
    Ok(proxy)
}

pub async fn output(program: &Path, args: &[&str]) -> Result<Vec<u8>> {
    let output = tokio::time::timeout(
        Duration::from_secs(8),
        tokio::process::Command::new(program)
            .args(args)
            .kill_on_drop(true)
            .output(),
    )
    .await
    .context("System network configuration query timed out")??;
    ensure!(output.status.success(), "System network configuration operation failed");
    Ok(output.stdout)
}

pub async fn proxy() -> Result<Proxy> {
    #[cfg(target_os = "macos")]
    {
        let bytes = output(Path::new("/usr/sbin/scutil"), &["--proxy"]).await?;
        parse_system_proxy(std::str::from_utf8(&bytes)?)
    }
    #[cfg(target_os = "linux")]
    {
        let mut proxy = Proxy::default();
        let file = std::fs::read_to_string("/etc/environment").unwrap_or_default();
        let from_file: BTreeMap<_, _> = file
            .lines()
            .filter_map(|line| {
                let (key, value) = line
                    .trim()
                    .strip_prefix("export ")
                    .unwrap_or(line.trim())
                    .split_once('=')?;
                Some((
                    key.trim().to_string(),
                    value.trim().trim_matches(['\'', '"']).to_string(),
                ))
            })
            .collect();
        for key in ["HTTP_PROXY", "HTTPS_PROXY", "NO_PROXY"] {
            let value = std::env::var(key)
                .ok()
                .or_else(|| std::env::var(key.to_lowercase()).ok())
                .or_else(|| {
                    from_file
                        .get(key)
                        .or_else(|| from_file.get(&key.to_lowercase()))
                        .cloned()
                });
            if let Some(value) = value.filter(|v| !v.is_empty()) {
                proxy.environment.insert(
                    key.into(),
                    if key == "NO_PROXY" {
                        value
                    } else {
                        validated_proxy(&value)?
                    },
                );
            }
        }
        Ok(proxy)
    }
}

#[cfg(any(target_os = "linux", test))]
const RULE_COMMENT: &str = "texo-account-network";
#[cfg(any(target_os = "linux", test))]
fn proxy_table(name: &str) -> bool {
    matches!(name, "mihomo" | "clash" | "sing-box")
}
#[cfg(any(target_os = "linux", test))]
fn identifier(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 64
        && name
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || b"_-".contains(&c))
}
#[cfg(any(target_os = "linux", test))]
fn proxy_prerouting(chain: &Value) -> bool {
    proxy_table(chain["table"].as_str().unwrap_or_default())
        && identifier(chain["name"].as_str().unwrap_or_default())
        && matches!(chain["family"].as_str(), Some("inet" | "ip" | "ip6"))
        && chain["hook"] == "prerouting"
        && chain["type"] == "nat"
}

/// nft JSON transactions are constructed structurally; no shell or config paths.
#[cfg(any(target_os = "linux", test))]
pub fn exclusions(ruleset: &Value) -> Result<Vec<Value>> {
    let items = ruleset["nftables"]
        .as_array()
        .context("Cannot read system proxy rules")?;
    let mut changes = Vec::new();
    for chain in items.iter().filter_map(|v| v.get("chain")) {
        let table = chain["table"].as_str().unwrap_or_default();
        let name = chain["name"].as_str().unwrap_or_default();
        let family = chain["family"].as_str().unwrap_or_default();
        if !proxy_prerouting(chain) {
            continue;
        }
        let rules: Vec<_> = items
            .iter()
            .filter_map(|v| v.get("rule"))
            .filter(|r| r["family"] == family && r["table"] == table && r["chain"] == name)
            .collect();
        let owned = |r: &&Value| r["comment"] == RULE_COMMENT && owned_expression(&r["expr"]);
        if rules.first().is_some_and(owned) && rules.iter().filter(|r| owned(r)).count() == 1 {
            continue;
        }
        // This rule can only skip the transparent proxy's NAT chain. The host's
        // filter hooks and WireGuard/account ACLs are independent and still run.
        changes.push(
            json!({"insert":{"rule":{"family":family,"table":table,"chain":name,
            "comment":RULE_COMMENT,"expr":[
                {"match":{"op":"==","left":{"meta":{"key":"iifname"}},"right":"ctxnet0"}},
                {"counter":null},{"return":null}]}}}),
        );
        for rule in rules.iter().filter(|r| owned(r)) {
            if let Some(handle) = rule["handle"].as_u64() {
                changes.push(json!({"delete":{"rule":{"family":family,"table":table,"chain":name,"handle":handle}}}));
            }
        }
    }
    Ok(changes)
}
#[cfg(any(target_os = "linux", test))]
fn owned_expression(expr: &Value) -> bool {
    let Some(expr) = expr.as_array() else {
        return false;
    };
    let meaningful: Vec<_> = expr.iter().filter(|e| e.get("counter").is_none()).collect();
    meaningful
        == [
            &json!({"match":{"op":"==","left":{"meta":{"key":"iifname"}},"right":"ctxnet0"}}),
            &json!({"return":null}),
        ]
}

pub async fn maintain_exclusions() -> Result<()> {
    #[cfg(target_os = "linux")]
    {
        let nft = ["/usr/sbin/nft", "/sbin/nft", "/usr/bin/nft"]
            .into_iter()
            .map(Path::new)
            .find(|p| p.is_file());
        let Some(nft) = nft else {
            return Ok(());
        };
        // Inspect only chain metadata and known proxy NAT chains. Do not dump
        // unrelated host filter rules or potentially huge geographic IP sets.
        let chains: Value = serde_json::from_slice(&output(nft, &["-j", "list", "chains"]).await?)?;
        let mut changes = Vec::new();
        for chain in chains["nftables"]
            .as_array()
            .context("Cannot read system chain directory")?
            .iter()
            .filter_map(|v| v.get("chain"))
            .filter(|chain| proxy_prerouting(chain))
        {
            let args = [
                "-j",
                "list",
                "chain",
                chain["family"].as_str().unwrap(),
                chain["table"].as_str().unwrap(),
                chain["name"].as_str().unwrap(),
            ];
            let rules: Value = serde_json::from_slice(&output(nft, &args).await?)?;
            changes.extend(exclusions(&rules)?);
        }
        if !changes.is_empty() {
            use std::io::Write;
            let mut file = tempfile::NamedTempFile::new()?;
            file.write_all(&serde_json::to_vec(&json!({"nftables":changes}))?)?;
            let path = file.path().to_str().context("Invalid temporary system rule path")?;
            // A single checked nft transaction: concurrent proxy reloads either
            // apply atomically or are retried on the next tick.
            output(nft, &["-c", "-j", "-f", path]).await?;
            output(nft, &["-j", "-f", path]).await?;
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn system_proxy_tracks_enabled_settings_and_clears_disabled_values() {
        let p = parse_system_proxy("HTTPEnable : 1\nHTTPProxy : 127.0.0.1\nHTTPPort : 7897\nHTTPSEnable : 1\nHTTPSProxy : ::1\nHTTPSPort : 7898\nExceptionsList : <array> {\n0 : *.local\n}\n").unwrap();
        assert_eq!(p.environment["HTTP_PROXY"], "http://127.0.0.1:7897/");
        assert_eq!(p.environment["HTTPS_PROXY"], "http://[::1]:7898/");
        assert!(p.environment["NO_PROXY"].contains("local"));
        assert!(
            parse_system_proxy("HTTPEnable : 0\nHTTPProxy : stale\nHTTPPort : 7897")
                .unwrap()
                .environment
                .is_empty()
        );
        assert!(
            parse_system_proxy("HTTPEnable : 1\nHTTPProxy : user@host\nHTTPPort : 7897").is_err()
        );
    }
    #[test]
    fn exclusions_are_scoped_idempotent_and_ignore_host_filter_chains() {
        let chain = json!({"chain":{"family":"inet","table":"mihomo","name":"prerouting","hook":"prerouting","type":"nat"}});
        let mut ruleset = json!({"nftables":[chain.clone(),{"chain":{"family":"inet","table":"filter","name":"INPUT","type":"filter","hook":"input"}}]});
        let changes = exclusions(&ruleset).unwrap();
        assert_eq!(changes.len(), 1);
        let mut rule = changes[0]["insert"]["rule"].clone();
        rule["handle"] = json!(46);
        ruleset["nftables"]
            .as_array_mut()
            .unwrap()
            .push(json!({"rule":rule}));
        assert!(exclusions(&ruleset).unwrap().is_empty());
        ruleset["nftables"].as_array_mut().unwrap().insert(1,json!({"rule":{"family":"inet","table":"mihomo","chain":"prerouting","handle":99,"expr":[{"reject":null}]}}));
        let moved = exclusions(&ruleset).unwrap();
        assert_eq!(moved.len(), 2);
        assert_eq!(moved[1]["delete"]["rule"]["handle"], 46);
        // Losing a proxy-owned table on reload must recreate only our rule.
        assert_eq!(exclusions(&json!({"nftables":[chain]})).unwrap().len(), 1);
        // A matching comment on a different expression is never deleted.
        ruleset["nftables"][3]["rule"]["expr"] = json!([{"accept":null}]);
        assert_eq!(exclusions(&ruleset).unwrap().len(), 1);
    }
}
