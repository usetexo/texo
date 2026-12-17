//!
//!
//!
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::time::Duration;

use anyhow::{Context, Result, bail};
use texo_proto::AgentTool;
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, BufReader};

use crate::codex_app;

const DEADLINE: Duration = Duration::from_secs(60);

pub async fn run(tool: &str, id: &str, cwd: &Path, undo: bool) -> Result<()> {
    let tool = AgentTool::parse(tool).with_context(|| format!("Unknown agent: {tool}"))?;
    let cwd = if cwd.is_dir() { cwd.to_path_buf() } else { home() };
    let work = async {
        match (tool, undo) {
            (AgentTool::Codex, _) => codex_app::set_thread_archived(id, &cwd, !undo).await,
            (AgentTool::OpenCode, false) => archive_opencode(id, &cwd).await,
            (AgentTool::OpenCode, true) => bail!("OpenCode API does not support unarchiving"),
            (other, _) => bail!("{} has no archive to synchronize", other.as_str()),
        }
    };
    tokio::time::timeout(DEADLINE, work)
        .await
        .with_context(|| format!("Did not finish within {}s", DEADLINE.as_secs()))?
}

fn home() -> PathBuf {
    std::env::var_os("HOME").map(PathBuf::from).unwrap_or_else(|| "/".into())
}

///
async fn archive_opencode(id: &str, cwd: &Path) -> Result<()> {
    let bin = std::env::var("TEXO_OPENCODE_BIN").unwrap_or_else(|_| "opencode".into());
    let version = tokio::process::Command::new(&bin)
        .arg("--version").stdin(Stdio::null()).stderr(Stdio::null()).kill_on_drop(true)
        .output().await.context("Failed to read OpenCode version")?;
    if !version.status.success() { bail!("Cannot verify OpenCode version; archive was not synchronized"); }
    let version = String::from_utf8_lossy(&version.stdout);
    let parsed = crate::agent_tools::version_in(&version);
    let major = parsed.as_deref().and_then(|v| v.split('.').next());
    match major {
        Some("1") => {}
        Some("2") => bail!("OpenCode 2 does not yet provide a session archive API; texo local archive is retained but cannot be synchronized to OpenCode"),
        _ => bail!("Unsupported OpenCode version: {}", version.trim()),
    }
    let password = format!("{:032x}", rand::random::<u128>());
    let mut child = tokio::process::Command::new(&bin)
        .args(["serve", "--hostname", "127.0.0.1", "--port", "0", "--pure"])
        .current_dir(cwd)
        .env_remove("TEXO_SESSION")
        .env("OPENCODE_SERVER_USERNAME", "opencode")
        .env("OPENCODE_SERVER_PASSWORD", &password)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .kill_on_drop(true)
        .spawn()
        .with_context(|| format!("Failed to start `{bin} serve`"))?;
    let stdout = child.stdout.take().context("Failed to obtain opencode stdout")?;
    let result = async {
        let mut lines = BufReader::new(stdout).lines();
        let base = loop {
            let line = lines
                .next_line()
                .await?
                .context("opencode serve exited without reporting a listening address")?;
            if let Some(url) = listening_url(&line) {
                break url;
            }
        };
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)?
            .as_millis() as u64;
        let response = reqwest::Client::builder()
            .no_proxy()
            .build()?
            .patch(format!("{base}/session/{id}"))
            .query(&[("directory", cwd.to_string_lossy())])
            .basic_auth("opencode", Some(&password))
            .json(&json!({ "time": { "archived": now } }))
            .send()
            .await?;
        let status = response.status();
        let body: Value = response.json().await.unwrap_or(Value::Null);
        if !status.is_success() {
            bail!("opencode returned {status}: {body}");
        }
        if body.pointer("/time/archived").is_none() {
            bail!("opencode response has no time.archived: {body}");
        }
        Ok(())
    }
    .await;
    let _ = child.start_kill();
    let _ = child.wait().await;
    result
}

/// `opencode server listening on http://127.0.0.1:4096` → `http://127.0.0.1:4096`
fn listening_url(line: &str) -> Option<String> {
    let (_, rest) = line.split_once("listening on ")?;
    let url = rest.split_whitespace().next()?.trim_end_matches('/');
    url.starts_with("http://").then(|| url.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn picks_the_url_out_of_the_banner() {
        assert_eq!(
            listening_url("opencode server listening on http://127.0.0.1:51234").as_deref(),
            Some("http://127.0.0.1:51234")
        );
        assert_eq!(listening_url("Warning: OPENCODE_SERVER_PASSWORD is not set"), None);
    }
}
