//! A per-user supervisor keeps the independent broker available without a GUI.
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::Duration;

use anyhow::{Context, Result, bail, ensure};
use clap::Subcommand;
use sha2::{Digest, Sha256};

#[derive(Subcommand)]
pub enum Action {
    /// Install and start the user background service (macOS launchd / Linux systemd)
    Install,
    /// Show background service status reported by the operating system
    Status,
    /// Disable automatic keepalive; use texo logout to stop remote access; existing sessions are retained
    Uninstall,
    #[command(hide = true)]
    Run,
}

fn label(root: &Path) -> String {
    let digest = Sha256::digest(root.as_os_str().as_encoded_bytes());
    format!(
        "com.proton.texo-core.{}",
        digest[..6]
            .iter()
            .map(|v| format!("{v:02x}"))
            .collect::<String>()
    )
}

fn xml(value: &str) -> String {
    value
        .replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
        .replace('"', "&quot;")
        .replace('\'', "&apos;")
}

fn plist(root: &Path, executable: &Path) -> String {
    let root = root.to_string_lossy();
    let log = format!("{root}/log/core-service.log");
    format!(
        r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>{}</string>
<key>ProgramArguments</key><array><string>{}</string><string>service</string><string>run</string></array>
<key>EnvironmentVariables</key><dict><key>TEXO_HOME</key><string>{}</string></dict>
<key>RunAtLoad</key><true/><key>KeepAlive</key><true/><key>ThrottleInterval</key><integer>10</integer>
<key>StandardOutPath</key><string>{}</string><key>StandardErrorPath</key><string>{}</string>
</dict></plist>
"#,
        label(Path::new(root.as_ref())),
        xml(&executable.to_string_lossy()),
        xml(&root),
        xml(&log),
        xml(&log)
    )
}

fn systemd_quote(value: &str) -> String {
    format!(
        "\"{}\"",
        value
            .replace('\\', "\\\\")
            .replace('"', "\\\"")
            .replace('%', "%%")
            .replace('$', "$$")
            .replace('\n', "\\n")
            .replace('\r', "\\r")
    )
}

fn unit(root: &Path, executable: &Path) -> String {
    // Environment values do not undergo ExecStart's $ expansion.
    let environment = format!("TEXO_HOME={}", root.display())
        .replace('\\', "\\\\")
        .replace('"', "\\\"")
        .replace('%', "%%")
        .replace('\n', "\\n")
        .replace('\r', "\\r");
    format!(
        "[Unit]\nDescription=Texo Core\nAfter=network.target\n\n[Service]\nType=simple\nEnvironment=\"{environment}\"\nExecStart={} service run\nRestart=always\nRestartSec=5\nKillMode=process\n\n[Install]\nWantedBy=default.target\n",
        systemd_quote(&executable.to_string_lossy())
    )
}

fn checked(command: &mut Command) -> Result<()> {
    let status = command.status().context("Failed to start service manager")?;
    ensure!(status.success(), "Service manager failed ({status})");
    Ok(())
}

pub async fn run(action: Action) -> Result<()> {
    let root = std::path::absolute(texo_proto::paths::root())?;
    if matches!(action, Action::Run) {
        let mut tick = tokio::time::interval(Duration::from_secs(5));
        loop {
            tick.tick().await;
            match crate::client::Client::connect().await {
                Ok(mut client) => {
                    if client.hello().await.is_none() {
                        eprintln!("Core broker did not respond; try again later");
                    }
                }
                Err(e) => eprintln!("Failed to start Core broker: {e:#}"),
            }
        }
    }
    let home = PathBuf::from(std::env::var_os("HOME").context("HOME is not set")?);
    let binary = std::env::current_exe()?;
    let executable = if std::fs::read_to_string(root.join("core-install"))
        .ok()
        .as_deref()
        == Some("texo-core/v1\n")
    {
        root.join("bin/texo")
    } else {
        binary.clone()
    };
    if matches!(action, Action::Install) {
        ensure!(
            root.join("core-account.json").is_file() && root.join("relay.json").is_file(),
            "Run texo login to join an account first"
        );
        ensure!(
            executable.is_file() && crate::client::is_unified_self(),
            "Core installation is incomplete: texo entry point is missing"
        );
        std::fs::create_dir_all(root.join("log"))?;
    }
    match std::env::consts::OS {
        "macos" => {
            let label = label(&root);
            let path = home
                .join("Library/LaunchAgents")
                .join(format!("{label}.plist"));
            let uid = rustix::process::getuid().as_raw();
            let gui = format!("gui/{uid}");
            let user = format!("user/{uid}");
            let domains = [&gui, &user];
            let domain = if Command::new("launchctl")
                .args(["print", &gui])
                .output()?
                .status
                .success()
            {
                gui.clone()
            } else {
                user.clone()
            };
            let target = format!("{domain}/{label}");
            match action {
                Action::Install => {
                    crate::core_account::secure_write(&path, plist(&root, &executable).as_bytes())?;
                    for domain in domains {
                        let old = format!("{domain}/{label}");
                        if Command::new("launchctl")
                            .args(["print", &old])
                            .output()?
                            .status
                            .success()
                        {
                            checked(Command::new("launchctl").args(["bootout", &old]))?;
                        }
                    }
                    checked(Command::new("launchctl").args(["enable", &target]))?;
                    checked(
                        Command::new("launchctl")
                            .args(["bootstrap", &domain])
                            .arg(&path),
                    )?;
                    println!("macOS user background service started; runs automatically after login without opening the desktop app.");
                }
                Action::Status => {
                    let running = domains
                        .iter()
                        .map(|domain| format!("{domain}/{label}"))
                        .find(|name| {
                            Command::new("launchctl")
                                .args(["print", name])
                                .output()
                                .is_ok_and(|o| o.status.success())
                        })
                        .unwrap_or(target);
                    checked(Command::new("launchctl").args(["print", &running]))?;
                }
                Action::Uninstall => {
                    for domain in domains {
                        let old = format!("{domain}/{label}");
                        if Command::new("launchctl")
                            .args(["print", &old])
                            .output()?
                            .status
                            .success()
                        {
                            checked(Command::new("launchctl").args(["bootout", &old]))?;
                        }
                    }
                    if path.exists() {
                        std::fs::remove_file(path)?;
                    }
                    println!("Automatic keepalive disabled. Run texo logout to stop relay access.");
                }
                Action::Run => unreachable!(),
            }
        }
        "linux" => {
            let name = format!("{}.service", label(&root));
            let config = std::env::var_os("XDG_CONFIG_HOME")
                .map(PathBuf::from)
                .filter(|p| p.is_absolute())
                .unwrap_or_else(|| home.join(".config"));
            let path = config.join("systemd/user").join(&name);
            match action {
                Action::Install => {
                    crate::core_account::secure_write(&path, unit(&root, &executable).as_bytes())?;
                    checked(Command::new("systemctl").args(["--user", "daemon-reload"]))?;
                    checked(Command::new("systemctl").args(["--user", "enable", "--now", &name]))?;
                    checked(Command::new("systemctl").args(["--user", "restart", &name]))?;
                    println!(
                        "Linux user background service started. To run without a logged-in user, run sudo loginctl enable-linger $(id -un)."
                    );
                }
                Action::Status => checked(Command::new("systemctl").args([
                    "--user",
                    "status",
                    "--no-pager",
                    &name,
                ]))?,
                Action::Uninstall => {
                    if path.exists() {
                        checked(
                            Command::new("systemctl").args(["--user", "disable", "--now", &name]),
                        )?;
                        std::fs::remove_file(path)?;
                        checked(Command::new("systemctl").args(["--user", "daemon-reload"]))?;
                    }
                    println!("Automatic keepalive disabled. Run texo logout to stop relay access.");
                }
                Action::Run => unreachable!(),
            }
        }
        other => bail!("No background service installer for {other}; use your process manager to run texo service run"),
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn service_names_isolate_roots_and_paths_are_escaped() {
        assert_ne!(label(Path::new("/tmp/one")), label(Path::new("/tmp/two")));
        let mac = plist(Path::new("/tmp/a & b"), Path::new("/tmp/a & b/texo"));
        assert!(mac.contains("/tmp/a &amp; b/texo"));
        assert!(mac.contains("<key>KeepAlive</key><true/>"));
        let linux = unit(Path::new("/tmp/a $b%"), Path::new("/tmp/a $b%/texo"));
        assert!(linux.contains("Environment=\"TEXO_HOME=/tmp/a $b%%\""));
        assert!(linux.contains("ExecStart=\"/tmp/a $$b%%/texo\" service run"));
        assert!(linux.contains("KillMode=process"));
    }
}
