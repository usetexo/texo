//! Root supervisor: one OS authorization, automatic proxy discovery and ctxnet0
//! NAT exclusions. Account credentials stay in the unprivileged broker.
use anyhow::{Context, Result, ensure};
use serde::{Deserialize, Serialize};
use std::{path::Path, time::Duration};
pub const PROTOCOL: u32 = 1;
const RUNTIME: &str = "/var/run/texo-network";
#[cfg(target_os = "macos")]
const MANAGER: &str = "/Library/PrivilegedHelperTools/com.proton.texo-network-service";
#[cfg(target_os = "linux")]
const MANAGER: &str = "/usr/local/libexec/texo-network-service";
#[cfg(target_os = "macos")]
const ENGINE: &str = "/Library/PrivilegedHelperTools/com.proton.texo-netd";
#[cfg(target_os = "linux")]
const ENGINE: &str = "/usr/local/libexec/texo-netd";
#[cfg(target_os = "macos")]
const STATE: &str = "/Library/Application Support/texo-network";
#[cfg(target_os = "linux")]
const STATE: &str = "/var/lib/texo-network";

#[derive(Default, Deserialize, Serialize)]
pub struct ServiceStatus {
    pub protocol: u32,
    pub operator: String,
    pub updated_at: u64,
    pub engine_running: bool,
    pub uses_system_proxy: bool,
    pub compatibility_error: Option<String>,
}
fn now() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}
pub fn status() -> Option<ServiceStatus> {
    use std::os::unix::fs::MetadataExt;
    let path = Path::new(RUNTIME).join("service.json");
    let m = std::fs::symlink_metadata(&path).ok()?;
    if !m.is_file() || m.uid() != 0 || m.mode() & 0o022 != 0 {
        return None;
    }
    let s: ServiceStatus = serde_json::from_slice(&std::fs::read(path).ok()?).ok()?;
    (s.protocol == PROTOCOL && s.updated_at <= now() && now() - s.updated_at < 30).then_some(s)
}
pub fn ready() -> bool {
    status().is_some_and(|s| user().is_ok_and(|user| user == s.operator))
}
fn validate_operator(s: &str) -> Result<()> {
    ensure!(
        !s.is_empty()
            && s.len() <= 64
            && s.bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"_-".contains(&b)),
        "Invalid system user name"
    );
    Ok(())
}
fn user() -> Result<String> {
    let output = std::process::Command::new("/usr/bin/id")
        .arg("-un")
        .output()?;
    ensure!(output.status.success(), "Cannot determine system user");
    let user = String::from_utf8(output.stdout)?.trim().to_string();
    validate_operator(&user)?;
    Ok(user)
}
#[cfg(target_os = "macos")]
fn shell_quote(s: &str) -> String {
    format!("'{}'", s.replace('\'', "'\"'\"'"))
}

/// Elevation is requested only on login/explicit retry, never by a background loop.
pub async fn install(operator: Option<String>) -> Result<()> {
    if rustix::process::geteuid().as_raw() == 0 {
        return install_root(operator).await;
    }
    let operator = operator.unwrap_or(user()?);
    validate_operator(&operator)?;
    let executable = std::env::current_exe()?;
    #[cfg(target_os = "macos")]
    let mut command = {
        let shell = [
            executable.to_string_lossy().as_ref(),
            "network",
            "install",
            "--operator",
            &operator,
        ]
        .map(shell_quote)
        .join(" ");
        let mut command = std::process::Command::new("/usr/bin/osascript");
        command.args([
            "-e",
            &format!(
                "do shell script {} with administrator privileges",
                serde_json::to_string(&shell)?
            ),
        ]);
        command
    };
    #[cfg(target_os = "linux")]
    let mut command = {
        let mut command = std::process::Command::new("/usr/bin/sudo");
        // sudo reads /dev/tty, including when the account password arrived on a
        // pipe. Without a controlling terminal it must fail promptly, not hang.
        if std::fs::File::open("/dev/tty").is_err() {
            command.arg("-n");
        }
        command
            .arg("--")
            .arg(executable)
            .args(["network", "install", "--operator", &operator]);
        command
    };
    ensure!(
        command
            .status()
            .context("Cannot start system authorization; run texo network install")?
            .success(),
        "Administrator authorization not completed; run texo network install to retry"
    );
    Ok(())
}
fn checked(program: &str, args: &[&str]) -> Result<()> {
    // Authorization Services can inherit blocked SIGCHLD. Reap synchronously.
    let output = std::process::Command::new(program).args(args).output()?;
    ensure!(
        output.status.success(),
        "System virtual network service configuration failed: {program} ({})",
        output.status
    );
    Ok(())
}
fn copy_engine(source: &Path, target: &Path) -> Result<()> {
    use std::os::unix::fs::PermissionsExt;
    let mut next = tempfile::NamedTempFile::new_in(target.parent().context("Invalid system component path")?)?;
    // A fresh inode is root-owned; clonefile can preserve the source owner.
    std::io::copy(&mut std::fs::File::open(source)?, next.as_file_mut())?;
    next.as_file()
        .set_permissions(std::fs::Permissions::from_mode(0o755))?;
    next.as_file().sync_all()?;
    next.persist(target).map_err(|e| e.error)?;
    Ok(())
}
fn directory(path: &Path, mode: u32) -> Result<()> {
    use std::os::unix::fs::{MetadataExt, PermissionsExt};
    std::fs::create_dir_all(path)?;
    let m = std::fs::symlink_metadata(path)?;
    ensure!(
        m.is_dir() && m.uid() == 0 && m.mode() & 0o022 == 0,
        "Unsafe system network directory permissions"
    );
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(mode))?;
    Ok(())
}
#[cfg(target_os = "macos")]
fn xml(s: &str) -> String {
    s.replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
        .replace('"', "&quot;")
}
async fn install_root(operator: Option<String>) -> Result<()> {
    #[cfg(target_os = "macos")]
    use std::os::unix::fs::PermissionsExt;
    let operator = operator
        .or_else(|| std::env::var("SUDO_USER").ok())
        .unwrap_or_else(|| "root".into());
    validate_operator(&operator)?;
    checked("/usr/bin/id", &[&operator])?;
    let source = crate::network::engine()?;
    #[cfg(target_os = "linux")]
    {
        ensure!(
            Path::new("/run/systemd/system").is_dir(),
            "systemd is not running on this Linux system; cannot install the system virtual network service automatically"
        );
        ensure!(
            Path::new("/dev/net/tun").exists(),
            "TUN is unavailable; containers require /dev/net/tun and NET_ADMIN enabled by the host"
        );
    }
    directory(
        Path::new(ENGINE).parent().context("Invalid system component directory")?,
        0o755,
    )?;
    directory(Path::new(STATE), 0o700)?;
    directory(Path::new(RUNTIME), 0o755)?;
    copy_engine(&source, Path::new(ENGINE))?;
    copy_engine(&std::env::current_exe()?, Path::new(MANAGER))?;
    #[cfg(target_os = "macos")]
    {
        let plist = format!(
            r#"<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd"><plist version="1.0"><dict><key>Label</key><string>com.proton.texo.network</string><key>ProgramArguments</key><array><string>{}</string><string>network</string><string>service-run</string><string>--operator</string><string>{}</string></array><key>RunAtLoad</key><true/><key>KeepAlive</key><true/><key>ThrottleInterval</key><integer>2</integer><key>StandardOutPath</key><string>{}/engine.log</string><key>StandardErrorPath</key><string>{}/engine.log</string></dict></plist>"#,
            xml(MANAGER),
            xml(&operator),
            xml(STATE),
            xml(STATE)
        );
        let path = "/Library/LaunchDaemons/com.proton.texo.network.plist";
        std::fs::write(path, plist)?;
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o644))?;
        let _ = checked(
            "/bin/launchctl",
            &["bootout", "system/com.proton.texo.network"],
        );
        let mut started = false;
        // launchd can finish removing a job after bootout returns. Retry within
        // the same authorization instead of asking the user to authenticate again.
        for _ in 0..30 {
            if checked("/bin/launchctl", &["bootstrap", "system", path]).is_ok() {
                started = true;
                break;
            }
            tokio::time::sleep(Duration::from_millis(200)).await;
        }
        ensure!(started, "System network service did not start; check launchd status");
    }
    #[cfg(target_os = "linux")]
    {
        let unit = format!(
            "[Unit]\nDescription=Texo account virtual network\nAfter=network.target\n[Service]\nExecStartPre=/usr/bin/install -d -m 0755 /run/texo-network\nExecStart={MANAGER} network service-run --operator {operator}\nRestart=always\nRestartSec=2\nKillMode=mixed\nTimeoutStopSec=12\n[Install]\nWantedBy=multi-user.target\n"
        );
        std::fs::write("/etc/systemd/system/texo-network.service", unit)?;
        checked("/bin/systemctl", &["daemon-reload"])?;
        checked("/bin/loginctl", &["enable-linger", &operator])?;
        checked("/bin/systemctl", &["enable", "texo-network.service"])?;
        checked("/bin/systemctl", &["restart", "texo-network.service"])?;
    }
    for _ in 0..60 {
        if status().is_some_and(|s| s.engine_running && s.operator == operator) {
            let result = std::process::Command::new(ENGINE)
                .env("TS_BE_CLI", "1")
                .args([
                    "--socket=/var/run/texo-network/engine.sock",
                    "set",
                    &format!("--operator={operator}"),
                ])
                .output()?;
            if result.status.success() {
                println!("texo system virtual network service is ready; it will connect automatically and follow system proxy settings");
                return Ok(());
            }
        }
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
    anyhow::bail!("Virtual network service not ready; check system service status")
}
fn publish(status: &ServiceStatus) -> Result<()> {
    use std::{io::Write, os::unix::fs::PermissionsExt};
    let mut file = tempfile::NamedTempFile::new_in(RUNTIME)?;
    file.write_all(&serde_json::to_vec(status)?)?;
    file.as_file()
        .set_permissions(std::fs::Permissions::from_mode(0o644))?;
    file.persist(Path::new(RUNTIME).join("service.json"))
        .map_err(|e| e.error)?;
    Ok(())
}
async fn stop(child: &mut tokio::process::Child) {
    if let Some(pid) = child
        .id()
        .and_then(|pid| rustix::process::Pid::from_raw(pid as i32))
    {
        let _ = rustix::process::kill_process(pid, rustix::process::Signal::TERM);
    }
    if tokio::time::timeout(Duration::from_secs(8), child.wait())
        .await
        .is_err()
    {
        let _ = child.kill().await;
        let _ = child.wait().await;
    }
}
pub async fn run(operator: String) -> Result<()> {
    ensure!(
        rustix::process::geteuid().as_raw() == 0,
        "System network service must be started by the system service manager"
    );
    validate_operator(&operator)?;
    directory(Path::new(RUNTIME), 0o755)?;
    directory(Path::new(STATE), 0o700)?;
    let lock = rustix::fs::open(
        Path::new(STATE).join("supervisor.lock"),
        rustix::fs::OFlags::CREATE
            | rustix::fs::OFlags::WRONLY
            | rustix::fs::OFlags::CLOEXEC
            | rustix::fs::OFlags::NOFOLLOW,
        rustix::fs::Mode::RUSR | rustix::fs::Mode::WUSR,
    )?;
    rustix::fs::flock(&lock, rustix::fs::FlockOperation::NonBlockingLockExclusive)
        .context("System network service is already running")?;
    let mut terminate = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())?;
    let mut interrupt = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::interrupt())?;
    let mut state = ServiceStatus {
        protocol: PROTOCOL,
        operator: operator.clone(),
        ..Default::default()
    };
    let mut proxy = crate::network_platform::proxy().await.unwrap_or_default();
    loop {
        let mut command = tokio::process::Command::new(ENGINE);
        command
            .env_clear()
            .env("PATH", "/usr/sbin:/usr/bin:/sbin:/bin")
            .env("TEXO_NETWORK_OPERATOR", &operator)
            .envs(&proxy.environment)
            .arg(format!("--state={STATE}/engine.state"))
            .args([
                "--socket=/var/run/texo-network/engine.sock",
                if cfg!(target_os = "macos") {
                    "--tun=utun"
                } else {
                    "--tun=ctxnet0"
                },
                "--port=0",
                "--no-logs-no-support",
            ])
            .kill_on_drop(true);
        let mut child = command.spawn().context("Cannot start the built-in networking engine")?;
        let mut tick = tokio::time::interval(Duration::from_secs(5));
        loop {
            tokio::select! {
                _ = terminate.recv() => { stop(&mut child).await; let _ = std::fs::remove_file(Path::new(RUNTIME).join("service.json")); return Ok(()); }
                _ = interrupt.recv() => { stop(&mut child).await; let _ = std::fs::remove_file(Path::new(RUNTIME).join("service.json")); return Ok(()); }
                _ = child.wait() => { state.engine_running = false; state.updated_at = now(); publish(&state)?; tokio::time::sleep(Duration::from_secs(1)).await; break; }
                _ = tick.tick() => {
                    state.compatibility_error = None;
                    match crate::network_platform::proxy().await {
                        Ok(current) if current.environment != proxy.environment => { proxy = current; stop(&mut child).await; break; }
                        Ok(current) => { proxy.warning = current.warning; }
                        Err(_) => { state.compatibility_error = Some("System proxy settings temporarily unreadable; keeping previous configuration and retrying automatically".into()); }
                    }
                    if crate::network_platform::maintain_exclusions().await.is_err() { state.compatibility_error = Some("ctxnet0 transparent proxy exclusion not ready; retrying automatically. Host firewall rules are unchanged".into()); }
                    if state.compatibility_error.is_none() { state.compatibility_error = proxy.warning.clone(); }
                    state.engine_running = child.try_wait()?.is_none(); state.uses_system_proxy = !proxy.environment.is_empty(); state.updated_at = now(); publish(&state)?;
                }
            }
        }
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::{MetadataExt, PermissionsExt, symlink};

    #[test]
    fn installed_engine_replaces_links_and_keeps_installer_ownership() {
        let dir = tempfile::tempdir().unwrap();
        let source = dir.path().join("bundled-engine");
        let unrelated = dir.path().join("unrelated");
        let target = dir.path().join("installed-engine");
        std::fs::write(&source, b"engine").unwrap();
        std::fs::set_permissions(&source, std::fs::Permissions::from_mode(0o777)).unwrap();
        std::fs::write(&unrelated, b"untouched").unwrap();
        symlink(&unrelated, &target).unwrap();
        copy_engine(&source, &target).unwrap();
        let installed = std::fs::symlink_metadata(&target).unwrap();
        assert!(installed.is_file());
        assert_eq!(installed.uid(), rustix::process::geteuid().as_raw());
        assert_eq!(installed.mode() & 0o7777, 0o755);
        assert_eq!(std::fs::read(target).unwrap(), b"engine");
        assert_eq!(std::fs::read(unrelated).unwrap(), b"untouched");
    }
}
