//! Explicit, fail-closed OS sandbox. No automatic unsandboxed retry.
use crate::config::Sandbox;
use anyhow::{Context, Result, bail};
use std::path::Path;
use tokio::process::Command;

pub struct Prepared {
    pub command: Command,
    _scratch: Option<tempfile::TempDir>,
}
pub fn prepare(
    root: &Path,
    program: &str,
    args: &[String],
    settings: &Sandbox,
) -> Result<Prepared> {
    if !settings.enabled {
        let mut command = Command::new(program);
        command.args(args).current_dir(root).env("PATH", crate::tool_environment::path(root, settings));
        return Ok(Prepared {
            command,
            _scratch: None,
        });
    }
    let root = root.canonicalize()?;
    let scratch = tempfile::Builder::new().prefix("texo-sandbox-").tempdir()?;
    let temp = scratch.path().canonicalize()?;
    let reads = settings
        .read_paths
        .iter()
        .map(|p| p.canonicalize())
        .collect::<std::io::Result<Vec<_>>>()?;
    #[cfg(target_os = "macos")]
    let mut command = {
        if !Path::new("/usr/bin/sandbox-exec").is_file() {
            bail!("OS sandbox unavailable: sandbox-exec is missing");
        }
        let quote = |p: &Path| serde_json::to_string(&p.to_string_lossy()).unwrap();
        let mut profile = String::from(
            "(version 1) (deny default) (allow process*) (allow sysctl-read) (allow mach-lookup) (allow ipc-posix-shm*) (allow file-read-metadata)\n",
        );
        // dyld reads the root directory itself before loading a process. This
        // grants no recursive access to user directories.
        profile.push_str("(allow file-read* (literal \"/\"))\n");
        for path in [
            "/System",
            "/usr",
            "/bin",
            "/sbin",
            "/Library",
            "/opt/homebrew",
            "/dev",
            "/private/etc",
        ]
        .iter()
        .map(Path::new)
        .chain(reads.iter().map(|p| p.as_path()))
        {
            profile.push_str(&format!("(allow file-read* (subpath {}))\n", quote(path)));
        }
        for path in [&root, &temp] {
            profile.push_str(&format!(
                "(allow file-read* file-write* (subpath {}))\n",
                quote(path)
            ));
        }
        profile.push_str("(allow file-write* (literal \"/dev/null\") (literal \"/dev/tty\"))\n");
        if settings.network {
            profile.push_str("(allow network*)\n");
        }
        let mut command = Command::new("/usr/bin/sandbox-exec");
        command.args(["-p", &profile, program]).args(args);
        command
    };
    #[cfg(target_os = "linux")]
    let mut command = {
        let binary = ["/usr/bin/bwrap", "/bin/bwrap"]
            .into_iter()
            .find(|p| Path::new(p).is_file())
            .context("OS sandbox unavailable: install bubblewrap")?;
        let mut command = Command::new(binary);
        command.args(["--die-with-parent", "--new-session", "--unshare-all"]);
        if settings.network {
            command.arg("--share-net");
        }
        for path in ["/usr", "/bin", "/sbin", "/lib", "/lib64", "/etc"]
            .iter()
            .map(Path::new)
            .chain(reads.iter().map(|p| p.as_path()))
        {
            if path.exists() {
                command.arg("--ro-bind").arg(path).arg(path);
            }
        }
        command.args(["--proc", "/proc", "--dev", "/dev"]);
        command
            .arg("--bind")
            .arg(&root)
            .arg(&root)
            .arg("--bind")
            .arg(&temp)
            .arg(&temp);
        command
            .arg("--chdir")
            .arg(&root)
            .arg("--")
            .arg(program)
            .args(args);
        command
    };
    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    {
        bail!("OS sandbox is supported only on macOS and Linux");
    }
    // Generated commands do not inherit provider credentials or the user's HOME.
    let path = crate::tool_environment::path(root.as_path(), settings);
    command
        .env_clear()
        .env("PATH", path)
        .env("HOME", &temp)
        .env("TMPDIR", &temp)
        .env("LANG", "en_US.UTF-8")
        .current_dir(&root);
    Ok(Prepared {
        command,
        _scratch: Some(scratch),
    })
}

pub async fn credential(command: &str) -> Result<String> {
    use std::{os::unix::process::CommandExt, process::Stdio};
    use tokio::io::AsyncReadExt;
    let mut cmd = Command::new("/bin/sh");
    cmd.args(["-c", command])
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .kill_on_drop(true);
    cmd.as_std_mut().process_group(0);
    let mut child = cmd
        .spawn()
        .context("Cannot start configured credential helper")?;
    let _group = crate::tools::ProcessGroup(child.id().context("Missing helper PID")?);
    let mut output = child.stdout.take().unwrap().take(8193);
    let mut bytes = vec![];
    let status = tokio::time::timeout(std::time::Duration::from_secs(15), async {
        output.read_to_end(&mut bytes).await?;
        child.wait().await
    })
    .await
    .context("Credential helper timed out")??;
    if !status.success() || bytes.len() > 8192 {
        bail!("Credential helper failed or returned oversized output");
    }
    let token = String::from_utf8(bytes)
        .context("Credential helper returned non-UTF8 data")?
        .trim()
        .to_owned();
    if token.is_empty() || token.contains(['\n', '\r']) {
        bail!("Credential helper must return one nonempty token");
    }
    Ok(token)
}
