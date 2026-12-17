//! Select the CLI that owns this session, independently of the GUI/login PATH.
use std::ffi::{OsStr, OsString};
use std::path::{Path, PathBuf};

use anyhow::{Context, Result};

fn prepend(dir: &Path, inherited: Option<&OsStr>) -> Result<OsString> {
    let inherited = inherited.unwrap_or_else(|| OsStr::new("/usr/bin:/bin"));
    std::env::join_paths(
        std::iter::once(dir.to_owned())
            .chain(std::env::split_paths(inherited).filter(|p| p != dir)),
    )
    .context("Cannot add the Texo executable directory to PATH")
}

/// Called once, before starting any host threads (including special panel modes).
pub(super) fn configure_host() -> Result<Option<PathBuf>> {
    let executable = std::env::current_exe()?;
    let executable = executable.canonicalize().unwrap_or(executable);
    let Some(dir) = executable.parent() else {
        return Ok(None);
    };
    // A split development host may run without an accompanying CLI.
    if executable.file_name() != Some(OsStr::new("texo"))
        && !(executable.file_name() == Some(OsStr::new("texo-session"))
            && dir.join("texo").is_file())
    {
        return Ok(None);
    }
    let path = prepend(dir, std::env::var_os("PATH").as_deref())?;
    let home = texo_proto::paths::root();
    // SAFETY: run_with_argv enters from the single-threaded main function.
    unsafe {
        std::env::set_var("TEXO_BIN_DIR", dir);
        std::env::set_var("PATH", path);
        std::env::set_var("TEXO_HOME", home);
    }
    Ok(Some(dir.to_owned()))
}

pub(super) fn configure_overrides(dir: &Path, env: &mut Vec<String>) -> Result<()> {
    env.retain(|pair| !pair.starts_with("TEXO_BIN_DIR="));
    for pair in env {
        if let Some(path) = pair.strip_prefix("PATH=") {
            let value = prepend(dir, Some(OsStr::new(path)))?;
            *pair = format!(
                "PATH={}",
                value.to_str().context("Non-UTF-8 session PATH override")?
            );
        }
    }
    Ok(())
}

/// Reapply after macOS path_helper or a user profile reordered the search path.
pub(super) fn after_startup(shell: &str, script: &str) -> String {
    let prefix = match Path::new(shell).file_name().and_then(OsStr::to_str) {
        Some("fish") => {
            "if set -q TEXO_BIN_DIR; and test \"$PATH[1]\" != \"$TEXO_BIN_DIR\"; set -gx PATH \"$TEXO_BIN_DIR\" $PATH; end"
        }
        Some("sh" | "bash" | "dash" | "ksh" | "zsh") => {
            r#"if [ -n "${TEXO_BIN_DIR:-}" ] && [ "${PATH%%:*}" != "$TEXO_BIN_DIR" ]; then export PATH="$TEXO_BIN_DIR${PATH:+:$PATH}"; fi"#
        }
        _ => return script.to_owned(),
    };
    format!("{prefix}\n{script}")
}
