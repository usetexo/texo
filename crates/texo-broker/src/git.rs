//!
//!

use std::path::Path;

use anyhow::{Context, Result, bail};
use tokio::process::Command;

///
const MAX_STDOUT: usize = 2 * 1024 * 1024;

///
pub async fn run(cwd: &Path, args: &[String]) -> Result<(String, String, i32, bool)> {
    let cwd = if cwd.as_os_str().is_empty() {
        crate::hosts::home_dir()
    } else {
        cwd.to_path_buf()
    };

    let cwd = cwd
        .canonicalize()
        .with_context(|| format!("Cannot open {} on this machine", cwd.display()))?;
    if !cwd.is_dir() {
        bail!("{} is not a directory", cwd.display());
    }

    let mut command = Command::new("git");
    command
        .args(args)
        .current_dir(&cwd)
        .env("GIT_PAGER", "cat")
        .env("GIT_TERMINAL_PROMPT", "0")
        .env("NO_COLOR", "1")
        .env("GIT_OPTIONAL_LOCKS", "0")
        .kill_on_drop(true);
    // A loader/security-service stall must not block all repository refreshes.
    let out = tokio::time::timeout(std::time::Duration::from_secs(15), command.output())
        .await
        .context("Git did not finish within 15 seconds; query terminated")?
        .with_context(|| format!("Failed to run Git in {}", cwd.display()))?;

    let truncated = out.stdout.len() > MAX_STDOUT;
    let stdout = if truncated {
        &out.stdout[..MAX_STDOUT]
    } else {
        &out.stdout[..]
    };

    Ok((
        String::from_utf8_lossy(stdout).into_owned(),
        String::from_utf8_lossy(&out.stderr).into_owned(),
        out.status.code().unwrap_or(-1),
        truncated,
    ))
}
